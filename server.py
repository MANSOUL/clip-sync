#!/usr/bin/env python3
"""clip-sync 服务器：四端剪切板同步（文字，v1 明文 + v2 端到端加密）。

只用标准库，零依赖。跑在 8.148.235.80:8899（Docker，见 Dockerfile）。

协议（health、request-token 除外，都要带 Authorization: Bearer <token>）：
- POST /clip {"text": "...", "device": "mac"}
  -> {"id", "hash", "text", "device", "ts", "changed": true}
  与当前同一 hash 时不重复记，返回当前那条（changed: false）。
  v1 明文写入：该用户已迁移到 v2 时返回 409 {"error": "migrated to v2"}。
- POST /clip {"v": 2, "cipher": "base64(nonce‖密文‖tag)",
              "hash": "<HMAC-SHA256(主密钥, 明文) hex>", "kid": "...",
              "device": "mac"}
  -> {"id", "hash", "cipher", "kid", "v": 2, "device", "ts", "changed": true}
  v2 密文写入：服务端只校验信封格式（base64 / 64 位 hex 指纹 /
  kid），不解密、不记内容。密文上限 300000 字符（200KB 明文约
  273KB base64），超了返回 413。
- POST /migrate {"clips": [{cipher, hash, kid, device, ts}, ...]}
  -> {"migrated": n, "crypto_version": 2, "kid": "..."}
  客户端迁移：用一批 v2 密文整体替换历史并标记该用户为 v2；已用
  另一把密钥迁移过返回 409。
- GET /clip[?since=<hash>]
  -> 最新一条；since 命中时返回 {"changed": false}，客户端轮询省流量。
  还没有任何内容时返回 204。v2 条目没有 text 字段，只有 cipher。
- GET /history?limit=20 -> 最近的若干条，新在前（恢复旧剪切内容用）。
- GET /health -> {"ok": true}（不鉴权，不泄露内容，只报存活）。
- GET /me -> {"user_id", "name"}（鉴权；客户端用它校验手动粘贴的
  token 属于谁，token 无效时 401）。
- POST /request-token {"name": "昵称（可选）", "device": "mac"}
  -> {"user_id", "token", "name"}（不鉴权，自动发 token；限速防滥用）。

v2（端到端加密）：客户端本地加密后上传，服务端只存密文，是哑中继。
每用户一把 256 位主密钥（XChaCha20-Poly1305，24 字节随机 nonce），
密钥只走扫码分发、只存设备本地安全存储，永不上传。去重指纹是客户
端算好的 HMAC-SHA256(主密钥, 明文)，服务端只把它当不透明的去重键。
服务端代码零密码学、日志零内容。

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
# v2 ciphertext cap: 200KB plaintext -> ~273KB base64 (nonce 24B + tag
# 16B + ~37% base64 expansion). 300KB leaves headroom for the envelope.
MAX_CIPHER = 300000
MAX_BODY = 1_000_000  # 请求体上限 1MB，防滥用
# /migrate may carry a whole history at once (100 items x ~270KB):
# only that endpoint gets the bigger cap, and only for authed users.
MAX_MIGRATE_BODY = 40_000_000
MAX_USERS = 200  # 用户总数上限，满了 /request-token 返回 429
MAX_NAME = 30  # 昵称最长字符数
RATE_LIMIT = 5  # 每个 IP 每小时最多申请几个 token
RATE_WINDOW = 3600  # 限速窗口（秒）


def _now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def _hash(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


class MigratedError(Exception):
    """v1 明文写入被拒：该用户存储已迁移到 v2 密文。"""


class MigrateConflict(Exception):
    """该用户已用另一把密钥迁移过，换密钥迁移会被拒。"""


def _is_hex64(s) -> bool:
    return (isinstance(s, str) and len(s) == 64
            and all(c in "0123456789abcdef" for c in s.lower()))


def _is_b64(s) -> bool:
    if not isinstance(s, str) or not s:
        return False
    try:
        import base64
        base64.b64decode(s, validate=True)
        return True
    except Exception:
        return False


class Store:
    """最新一条 + 历史，内存 + 落盘，锁保护。

    v2（端到端加密）：密文条目只有 cipher/hash/kid，没有 text 字段。
    服务端不理解内容，只按 hash 去重——v1 明文 hash 是 sha256(明文)，
    v2 指纹是客户端算好的 HMAC-SHA256(主密钥, 明文)，服务端只当它
    是个不透明的去重键。crypto_version 由 /migrate 写进 meta.json：
    一旦标记为 2，该用户的 v1 明文写入就被拒（409）。
    """

    def __init__(self, data_dir: Path):
        self.dir = data_dir
        self.dir.mkdir(parents=True, exist_ok=True)
        self.lock = threading.Lock()
        self.current = None  # dict | None
        self.history = []  # 新在前
        self.crypto_version = 1  # 1 = 明文时代，2 = 已迁移到密文
        self.kid = None  # v2 密钥指纹（kid），迁移时写入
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
        meta = self.dir / "meta.json"
        if meta.exists():
            try:
                m = json.loads(meta.read_text(encoding="utf-8"))
                if m.get("crypto_version") == 2:
                    self.crypto_version = 2
                    self.kid = m.get("kid")
            except (OSError, ValueError):
                pass

    def _save_meta(self):
        meta = self.dir / "meta.json"
        meta.write_text(json.dumps(
            {"crypto_version": self.crypto_version, "kid": self.kid},
            ensure_ascii=False), encoding="utf-8")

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
        已迁移到 v2 的用户不再接受明文写入（MigratedError -> 409）。
        """
        h = _hash(text)
        with self.lock:
            if self.crypto_version == 2:
                raise MigratedError()
            if self.current and self.current["hash"] == h:
                return dict(self.current, changed=False)
            clip = {"id": uuid.uuid4().hex[:12], "hash": h, "text": text,
                    "device": device, "ts": _now(), "changed": True}
            self.current = clip
            self.history = [clip] + [c for c in self.history
                                     if c["hash"] != h][:MAX_HISTORY - 1]
            self._save()
            return dict(clip)

    def push_v2(self, cipher: str, fingerprint: str, kid: str,
                device: str) -> dict:
        """存一条 v2 密文；去重逻辑与 v1 完全相同，只是 hash 是客户端
        算好的 HMAC 指纹、内容是密文。v2 写入在迁移前后都接受（过渡
        窗口内 v1/v2 混存可读）。"""
        with self.lock:
            if self.current and self.current.get("hash") == fingerprint:
                return dict(self.current, changed=False)
            clip = {"id": uuid.uuid4().hex[:12], "hash": fingerprint,
                    "cipher": cipher, "kid": kid, "v": 2,
                    "device": device, "ts": _now(), "changed": True}
            self.current = clip
            self.history = [clip] + [
                c for c in self.history
                if c.get("hash") != fingerprint][:MAX_HISTORY - 1]
            self._save()
            return dict(clip)

    def migrate(self, clips, kid: str) -> int:
        """客户端迁移：用一批 v2 密文整体替换历史，并标记该用户为 v2。

        clips 是新在前的密文条目（每条含 cipher/hash/kid/device/ts，
        调用方已校验）。原子性：先全量校验，再一次性替换；中途失败
        不动现有数据。已用另一把密钥迁移过时抛 MigrateConflict。
        返回写入的条数。
        """
        with self.lock:
            if self.crypto_version == 2 and self.kid != kid:
                raise MigrateConflict()
            seen = set()
            fresh = []
            for c in clips:
                h = c["hash"]
                if h in seen:
                    continue
                seen.add(h)
                fresh.append({
                    "id": uuid.uuid4().hex[:12], "hash": h,
                    "cipher": c["cipher"], "kid": kid, "v": 2,
                    "device": c.get("device") or "unknown",
                    "ts": c.get("ts") or _now(), "changed": True,
                })
            self.history = fresh[:MAX_HISTORY]
            self.current = dict(self.history[0]) if self.history else None
            self.crypto_version = 2
            self.kid = kid
            self._save()
            self._save_meta()
            return len(self.history)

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

    def _read_json(self, limit=MAX_BODY):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return None
        if n <= 0 or n > limit:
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
        if parsed.path == "/migrate":
            return self._migrate()
        if parsed.path != "/clip":
            return self._send(404, {"error": "not found"})
        user = self._authed_user()
        if user is None:
            return self._send(401, {"error": "unauthorized"})
        payload = self._read_json()
        if not isinstance(payload, dict):
            return self._send(400, {"error": "bad json"})
        store = MANAGER.store_for(user["user_id"])
        if "cipher" in payload:
            return self._push_v2(store, payload)
        text = payload.get("text")
        if not isinstance(text, str) or not text.strip():
            return self._send(400, {"error": "text required"})
        if len(text) > MAX_TEXT:
            return self._send(413, {"error": "text too long"})
        device = payload.get("device")
        device = device if isinstance(device, str) and device else "unknown"
        try:
            return self._send(200, store.push(text, device[:32]))
        except MigratedError:
            # 该用户已迁移到 v2：明文写入被拒，客户端应提示重新扫码配对。
            return self._send(409, {"error": "migrated to v2"})

    def _push_v2(self, store, payload):
        """v2 密文写入：服务端只校验信封格式，不解密、不记内容。"""
        if payload.get("v") not in (None, 2):
            return self._send(400, {"error": "bad version"})
        cipher = payload.get("cipher")
        if not _is_b64(cipher):
            return self._send(400, {"error": "bad cipher"})
        if len(cipher) > MAX_CIPHER:
            return self._send(413, {"error": "cipher too long"})
        fingerprint = payload.get("hash")
        if not _is_hex64(fingerprint):
            return self._send(400, {"error": "bad hash"})
        kid = payload.get("kid")
        if not isinstance(kid, str) or not kid or len(kid) > 64:
            return self._send(400, {"error": "bad kid"})
        device = payload.get("device")
        device = device if isinstance(device, str) and device else "unknown"
        return self._send(200, store.push_v2(
            cipher, fingerprint.lower(), kid, device[:32]))

    def _migrate(self):
        """客户端迁移：用一批 v2 密文整体替换该用户的历史，并标记 v2。

        请求体 {"clips": [{cipher, hash, kid, device, ts}, ...]}，
        新在前。全部校验通过才替换；已用另一把密钥迁移过返回 409，
        客户端应丢弃本地密钥并提示重新扫码配对。
        """
        user = self._authed_user()
        if user is None:
            return self._send(401, {"error": "unauthorized"})
        payload = self._read_json(limit=MAX_MIGRATE_BODY)
        if not isinstance(payload, dict):
            return self._send(400, {"error": "bad json"})
        clips = payload.get("clips")
        if not isinstance(clips, list) or not clips:
            return self._send(400, {"error": "clips required"})
        if len(clips) > MAX_HISTORY:
            return self._send(400, {"error": "too many clips"})
        kid = None
        for c in clips:
            if not isinstance(c, dict):
                return self._send(400, {"error": "bad clip"})
            if not _is_b64(c.get("cipher")):
                return self._send(400, {"error": "bad cipher"})
            if len(c["cipher"]) > MAX_CIPHER:
                return self._send(413, {"error": "cipher too long"})
            if not _is_hex64(c.get("hash")):
                return self._send(400, {"error": "bad hash"})
            k = c.get("kid")
            if not isinstance(k, str) or not k or len(k) > 64:
                return self._send(400, {"error": "bad kid"})
            if kid is None:
                kid = k
            elif k != kid:
                return self._send(400, {"error": "mixed kid"})
            d = c.get("device")
            if d is not None and not isinstance(d, str):
                return self._send(400, {"error": "bad device"})
            t = c.get("ts")
            if t is not None and not isinstance(t, str):
                return self._send(400, {"error": "bad ts"})
        store = MANAGER.store_for(user["user_id"])
        try:
            n = store.migrate(clips, kid)
        except MigrateConflict:
            return self._send(409, {"error": "already migrated"})
        return self._send(200, {"migrated": n, "crypto_version": 2,
                                "kid": kid})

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
