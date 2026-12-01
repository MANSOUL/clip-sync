#!/usr/bin/env python3
"""clip-sync 服务器：四端剪切板同步（文字，v1）。

只用标准库，零依赖。跑在 8.148.235.80:8899（Docker，见 Dockerfile）。

协议（health 除外，都要带 Authorization: Bearer <token>）：
- POST /clip {"text": "...", "device": "mac"}
  -> {"id", "hash", "text", "device", "ts", "changed": true}
  与当前同一 hash 时不重复记，返回当前那条（changed: false）。
- GET /clip[?since=<hash>]
  -> 最新一条；since 命中时返回 {"changed": false}，客户端轮询省流量。
  还没有任何内容时返回 204。
- GET /history?limit=20 -> 最近的若干条，新在前（恢复旧剪切内容用）。
- GET /health -> {"ok": true}（不鉴权，不泄露内容，只报存活）。

防回环：每条有 id + sha256 hash，客户端只在本地 hash 与“上次同步
的 hash”不同时才推，拉到不同的 hash 才写剪贴板——A 推给 B，B 不会
再原样推回来。

存储：data/current.json + data/history.jsonl（最多 100 条），重启不丢。
环境变量：CLIP_TOKEN（必填，没有就拒绝启动）、PORT（默认 8899）、
DATA_DIR（默认 ./data）、CLIP_MAX_TEXT（默认 200000 字符）。
"""
import hashlib
import hmac
import json
import os
import sys
import threading
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

TOKEN = os.environ.get("CLIP_TOKEN", "")
PORT = int(os.environ.get("PORT", "8899"))
DATA_DIR = Path(os.environ.get("DATA_DIR", "./data"))
MAX_TEXT = int(os.environ.get("CLIP_MAX_TEXT", "200000"))
MAX_HISTORY = 100
MAX_BODY = 1_000_000  # 请求体上限 1MB，防滥用


def _now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def _hash(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


class Store:
    """最新一条 + 历史，内存 + 落盘，锁保护。"""

    def __init__(self, data_dir: Path):
        self.dir = data_dir
        self.dir.mkdir(parents=True, exist_ok=True)
        self.lock = threading.Lock()
        self.current = None  # dict | None
        self.history = []  # 新在前
        self._load()

    def _load(self):
        cur = self.dir / "current.json"
        if cur.exists():
            try:
                self.current = json.loads(cur.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                self.current = None
        hist = self.dir / "history.jsonl"
        if hist.exists():
            try:
                rows = [json.loads(line) for line in
                        hist.read_text(encoding="utf-8").splitlines()
                        if line.strip()]
                seen = set()
                deduped = []
                for r in rows:
                    h = r.get("hash")
                    if h is not None and h in seen:
                        continue
                    if h is not None:
                        seen.add(h)
                    deduped.append(r)
                self.history = deduped[:MAX_HISTORY]
            except (OSError, ValueError):
                self.history = []

    def _save(self):
        cur = self.dir / "current.json"
        hist = self.dir / "history.jsonl"
        if self.current is None:
            cur.write_text("null", encoding="utf-8")
        else:
            cur.write_text(json.dumps(self.current, ensure_ascii=False),
                           encoding="utf-8")
        hist.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n"
                                for r in self.history), encoding="utf-8")

    def push(self, text: str, device: str) -> dict:
        """存一条；与当前相同 hash 时返回当前那条，不重复记。

        同一文本在历史里只留一条：重新推上来（比如点了历史里的旧
        记录复制）就挪到最前面，不再留一份旧的。
        """
        h = _hash(text)
        with self.lock:
            if self.current and self.current["hash"] == h:
                return dict(self.current, changed=False)
            clip = {"id": uuid.uuid4().hex[:12], "hash": h, "text": text,
                    "device": device, "ts": _now(), "changed": True}
            self.current = clip
            self.history = [clip] + [c for c in self.history
                                     if c["hash"] != h][:MAX_HISTORY - 1]
            self._save()
            return dict(clip)

    def latest(self):
        with self.lock:
            return dict(self.current) if self.current else None

    def recent(self, limit: int):
        with self.lock:
            return [dict(c) for c in self.history[:limit]]


STORE = None  # main() 里建，测试直接替换


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):  # 不把请求体/剪切内容写进日志
        sys.stderr.write("%s %s %s\n" % (self.address_string(),
                                         self.command, self.path))

    def _send(self, code: int, obj=None):
        body = b"" if obj is None else json.dumps(
            obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _auth(self) -> bool:
        got = (self.headers.get("Authorization") or "")
        if not got.startswith("Bearer "):
            return False
        return hmac.compare_digest(got[7:].strip(), TOKEN)

    def _read_json(self):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return None
        if n <= 0 or n > MAX_BODY:
            return None
        try:
            return json.loads(self.rfile.read(n).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return None

    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path == "/health":
            return self._send(200, {"ok": True})
        if not self._auth():
            return self._send(401, {"error": "unauthorized"})
        if parsed.path == "/clip":
            cur = STORE.latest()
            if cur is None:
                return self._send(204)
            since = parse_qs(parsed.query).get("since", [""])[0]
            if since and since == cur["hash"]:
                return self._send(200, {"changed": False})
            return self._send(200, dict(cur, changed=True))
        if parsed.path == "/history":
            try:
                limit = int(parse_qs(parsed.query).get("limit", ["20"])[0])
            except ValueError:
                limit = 20
            limit = max(1, min(limit, MAX_HISTORY))
            return self._send(200, {"clips": STORE.recent(limit)})
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        parsed = urlparse(self.path)
        if parsed.path != "/clip":
            return self._send(404, {"error": "not found"})
        if not self._auth():
            return self._send(401, {"error": "unauthorized"})
        payload = self._read_json()
        if not isinstance(payload, dict):
            return self._send(400, {"error": "bad json"})
        text = payload.get("text")
        if not isinstance(text, str) or not text.strip():
            return self._send(400, {"error": "text required"})
        if len(text) > MAX_TEXT:
            return self._send(413, {"error": "text too long"})
        device = payload.get("device")
        device = device if isinstance(device, str) and device else "unknown"
        return self._send(200, STORE.push(text, device[:32]))


def main():
    global STORE
    if not TOKEN:
        print("CLIP_TOKEN 未设置，拒绝启动", file=sys.stderr)
        sys.exit(2)
    STORE = Store(DATA_DIR)
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"clip-sync listening on 0.0.0.0:{PORT}, data={DATA_DIR}",
          file=sys.stderr)
    server.serve_forever()


if __name__ == "__main__":
    main()
