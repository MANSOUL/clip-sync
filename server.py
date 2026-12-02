#!/usr/bin/env python3
"""clip-sync 服务器：四端剪切板同步（文字，v1）。

只用标准库，零依赖。跑在 8.148.235.80:8899（Docker，见 Dockerfile）。

协议（health、request-token 除外，都要带 Authorization: Bearer <token>）：
- POST /clip {"text": "...", "device": "mac"}
  -> {"id", "hash", "text", "device", "ts", "changed": true}
  与当前同一 hash 时不重复记，返回当前那条（changed: false）。
- GET /clip[?since=<hash>]
  -> 最新一条；since 命中时返回 {"changed": false}，客户端轮询省流量。
  还没有任何内容时返回 204。
- GET /history?limit=20 -> 最近的若干条，新在前（恢复旧剪切内容用）。
- GET /health -> {"ok": true}（不鉴权，不泄露内容，只报存活）。
- GET /me -> {"user_id", "name"}（鉴权；客户端用它校验手动粘贴的
  token 属于谁，token 无效时 401）。
- POST /request-token {"name": "昵称（可选）", "device": "mac"}
  -> {"user_id", "token", "name"}（不鉴权，自动发 token；限速防滥用）。

多用户：token 认人。每个 token 对应一个用户，每人有自己独立的
current.json + history.jsonl，互相看不见。环境变量里的 CLIP_TOKEN
是主人的 token，对应 user_id "owner"。
主人的旧数据（顶层 current.json / history.jsonl）启动时自动迁移
到 data/users/owner/，已迁移过就不再动。

存储：data/users.json（token -> {user_id, name, created_at}）、
data/users/<user_id>/current.json + history.jsonl（每人最多 100 条），
重启不丢。

防回环：每条有 id + sha256 hash，客户端只在本地 hash 与“上次同步
的 hash”不同时才推，拉到不同的 hash 才写剪贴板——A 推给 B，B 不会
再原样推回来。

存储：data/current.json + data/history.jsonl（最多 100 条），重启不丢。
（多用户之后见上：顶层这两个文件只在迁移前存在。）
环境变量：CLIP_TOKEN（必填，没有就拒绝启动）、PORT（默认 8899）、
DATA_DIR（默认 ./data）、CLIP_MAX_TEXT（默认 200000 字符）。
"""
import hashlib
import hmac
import json
import os
import secrets
import string
import sys
import threading
import time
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
MAX_USERS = 200  # 用户总数上限，满了 /request-token 返回 429
MAX_NAME = 30  # 昵称最长字符数
RATE_LIMIT = 5  # 每个 IP 每小时最多申请几个 token
RATE_WINDOW = 3600  # 限速窗口（秒）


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


def _sanitize_name(name) -> str:
    """昵称清洗：只要纯文本，去掉路径分隔符和控制字符，最长 30 字。"""
    if not isinstance(name, str):
        return ""
    cleaned = "".join(
        ch for ch in name.strip() if ch not in "/\\"
        and (ch.isprintable() or ch == " "))
    return " ".join(cleaned.split())[:MAX_NAME]


class UserRegistry:
    """token -> 用户记录，存在 data/users.json 里，锁保护。

    记录：{user_id, name, created_at}。环境变量里的 CLIP_TOKEN 是
    主人的 token，固定对应 user_id "owner"。
    """

    def __init__(self, data_dir: Path, owner_token: str):
        self.dir = data_dir
        self.file = data_dir / "users.json"
        self.lock = threading.Lock()
        self.users = {}  # token -> {user_id, name, created_at}
        self._load()
        if owner_token and owner_token not in self.users:
            self.users[owner_token] = {
                "user_id": "owner", "name": "", "created_at": _now()}
            self._save()

    def _load(self):
        if not self.file.exists():
            return
        try:
            data = json.loads(self.file.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                self.users = {k: v for k, v in data.items()
                              if isinstance(v, dict)
                              and isinstance(v.get("user_id"), str)}
        except (OSError, ValueError):
            self.users = {}

    def _save(self):
        tmp = self.file.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(self.users, ensure_ascii=False),
                       encoding="utf-8")
        os.replace(tmp, self.file)

    def lookup(self, token: str):
        with self.lock:
            user = self.users.get(token)
            return dict(user) if user else None

    def user_ids(self):
        with self.lock:
            return {u["user_id"] for u in self.users.values()}

    def create(self, name: str):
        """建一个用户并落盘；调用方先检查人数上限。返回完整记录（含 token）。"""
        with self.lock:
            taken = {u["user_id"] for u in self.users.values()}
            alphabet = string.ascii_lowercase + string.digits
            while True:
                user_id = "u_" + "".join(
                    secrets.choice(alphabet) for _ in range(8))
                if user_id not in taken:
                    break
            token = secrets.token_urlsafe(32)
            user = {"user_id": user_id, "name": _sanitize_name(name),
                    "created_at": _now()}
            self.users[token] = user
            self._save()
            return dict(user, token=token)

    def count(self):
        with self.lock:
            return len(self.users)


class StoreManager:
    """每人一个 Store，按 token 分流；启动时把主人旧数据迁进 owner 目录。"""

    def __init__(self, data_dir: Path, owner_token: str = TOKEN,
                 max_users: int = MAX_USERS, rate_limit: int = RATE_LIMIT,
                 rate_window: int = RATE_WINDOW):
        self.dir = data_dir
        self.dir.mkdir(parents=True, exist_ok=True)
        self.users_dir = self.dir / "users"
        self.users_dir.mkdir(parents=True, exist_ok=True)
        self.owner_token = owner_token
        self.max_users = max_users
        self.rate_limit = rate_limit
        self.rate_window = rate_window
        self.lock = threading.Lock()
        self._stores = {}  # user_id -> Store
        self._rate = {}  # ip -> [timestamp, ...]
        self.registry = UserRegistry(data_dir, owner_token)
        self._migrate_owner_data()

    def _migrate_owner_data(self):
        """顶层 current.json / history.jsonl 是单用户时代主人的数据，
        挪进 users/owner/。目标已存在说明迁过，什么都不做。"""
        owner_dir = self.users_dir / "owner"
        owner_dir.mkdir(parents=True, exist_ok=True)
        for name in ("current.json", "history.jsonl"):
            src = self.dir / name
            dst = owner_dir / name
            if src.exists() and not dst.exists():
                os.replace(src, dst)

    def user_for_token(self, token: str):
        if token and self.owner_token and hmac.compare_digest(
                token, self.owner_token):
            rec = self.registry.lookup(token)
            return rec if rec else {"user_id": "owner", "name": "",
                                    "created_at": ""}
        return self.registry.lookup(token)

    def store_for(self, user_id: str) -> Store:
        with self.lock:
            store = self._stores.get(user_id)
            if store is None:
                store = Store(self.users_dir / user_id)
                self._stores[user_id] = store
            return store

    def create_user(self, name: str):
        """返回 (status, payload)：满员时 (429, {'error': ...})。"""
        if self.registry.count() >= self.max_users:
            return 429, {"error": "server full"}
        user = self.registry.create(name)
        self.store_for(user["user_id"])  # 建好目录，之后读写就绪
        return 201, {"user_id": user["user_id"], "token": user["token"],
                     "name": user["name"]}

    def check_rate(self, ip: str) -> bool:
        """同一 IP 一小时内最多申请 rate_limit 个 token，超了返回 False。"""
        now = time.time()
        with self.lock:
            hits = [t for t in self._rate.get(ip, [])
                    if now - t < self.rate_window]
            if len(hits) >= self.rate_limit:
                self._rate[ip] = hits
                return False
            hits.append(now)
            self._rate[ip] = hits
            return True


MANAGER = None  # main() 里建，测试直接替换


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

    def _authed_user(self):
        """返回 token 对应的用户记录，鉴权失败返回 None。"""
        got = (self.headers.get("Authorization") or "")
        if not got.startswith("Bearer "):
            return None
        return MANAGER.user_for_token(got[7:].strip())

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
        user = self._authed_user()
        if user is None:
            return self._send(401, {"error": "unauthorized"})
        if parsed.path == "/me":
            return self._send(200, {"user_id": user["user_id"],
                                    "name": user["name"]})
        store = MANAGER.store_for(user["user_id"])
        if parsed.path == "/clip":
            cur = store.latest()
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
            return self._send(200, {"clips": store.recent(limit)})
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        parsed = urlparse(self.path)
        if parsed.path == "/request-token":
            return self._request_token()
        if parsed.path != "/clip":
            return self._send(404, {"error": "not found"})
        user = self._authed_user()
        if user is None:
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
        store = MANAGER.store_for(user["user_id"])
        return self._send(200, store.push(text, device[:32]))

    def _request_token(self):
        """自动发 token：不鉴权，但限速（每 IP 每小时 5 个）+ 总数上限。"""
        ip = self.client_address[0]
        if not MANAGER.check_rate(ip):
            return self._send(429, {"error": "too many requests"})
        payload = self._read_json()
        if payload is None:
            payload = {}
        if not isinstance(payload, dict):
            return self._send(400, {"error": "bad json"})
        name = _sanitize_name(payload.get("name", ""))
        device = payload.get("device")
        device = device if isinstance(device, str) and device else "unknown"
        code, body = MANAGER.create_user(name)
        return self._send(code, body)


def main():
    global MANAGER
    if not TOKEN:
        print("CLIP_TOKEN 未设置，拒绝启动", file=sys.stderr)
        sys.exit(2)
    MANAGER = StoreManager(DATA_DIR)
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"clip-sync listening on 0.0.0.0:{PORT}, data={DATA_DIR}",
          file=sys.stderr)
    server.serve_forever()


if __name__ == "__main__":
    main()
