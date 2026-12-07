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
- POST /clip/image {"v": 2, "cipher": "base64(nonce‖密文‖tag)",
              "hash": "<HMAC-SHA256(主密钥, 图片字节) hex>", "kid": "...",
              "device": "mac", "format": "png|jpeg|webp",
              "width": 800, "height": 600, "size": 123456,
              "thumb": "base64(缩略图密文，可选）"}
  -> {"id", "hash", "kind": "image", "format", "width", "height",
      "size", "thumb", "kid", "v": 2, "device", "ts", "changed": true}
  阶段 5 图片写入：只接受 v2 密文（图片没有明文时代）。单张明文
  上限 5MB（客户端先压缩到长边 2048 再加密），密文上限约 7MB
  base64；请求体上限 8MB，与文字通道分开限速（每 IP 每小时
  30 次）。图片密文不进 history.jsonl，存在独立文件
  data/users/<id>/blobs/<hash>；历史里只存引用与缩略图密文。
  图片历史单独计数：最近 20 张，同样 30 天过期。
- GET /blob/<hash> -> {"hash", "cipher", "kid", "v": 2, "format",
  "width", "height", "size"}（鉴权；取一条图片的完整密文）。
- GET /images?limit=20 -> {"clips": [...]}（鉴权；只返回图片条目，
  新在前；条目只有引用与缩略图密文，没有完整密文）。
- POST /migrate {"clips": [{cipher, hash, kid, device, ts}, ...]}
  -> {"migrated": n, "crypto_version": 2, "kid": "..."}
  客户端迁移：用一批 v2 密文整体替换历史并标记该用户为 v2；已用
  另一把密钥迁移过返回 409。
- GET /clip[?since=<hash>]
  -> 最新一条；since 命中时返回 {"changed": false}，客户端轮询省流量。
  还没有任何内容时返回 204。v2 条目没有 text 字段，只有 cipher；
  图片条目是引用（kind: "image"，没有 cipher），完整密文走
  GET /blob/<hash> 取。
- GET /history?limit=20 -> 最近的若干条，新在前（恢复旧剪切内容用；
  文字与图片混排，图片条目只有引用与缩略图密文）。
- GET /health -> {"ok": true}（不鉴权，不泄露内容，只报存活）。
- GET /me -> {"user_id", "name"}（鉴权；客户端用它校验手动粘贴的
  token 属于谁，token 无效时 401）。
- GET /devices -> {"devices": [{device_id, device, created_at,
  last_seen, is_current}]}（鉴权，阶段 3 设备列表；绝不返回 token）。
- POST /token/device {"device": "mac"} -> 201 {"token", "device_id",
  "user_id"}（鉴权，阶段 3：给已有用户再发一个设备 Token；扫码
  加入时换发，避免多台设备共用一个 token）。
- POST /token/revoke {"device_id": "..."} -> 200 {"revoked": ...}
  （鉴权，阶段 3：吊销指定设备，自己的当前设备不能吊销）。
- POST /token/rotate -> 200 {"token", "device_id"}（鉴权，阶段 3：
  轮换当前设备 Token，旧的立即失效）。
- DELETE /history -> 200 {"deleted": n}（鉴权，阶段 3：清空历史与
  current；迁移标记不动）。
- DELETE /account {"name": "昵称"} -> 200 {"deleted": user_id}
  （鉴权，阶段 3：注销，删全部数据目录与注册记录；昵称须与注册
  一致，未设昵称的账号可填 user_id；不可恢复）。
  写操作（发设备 token / 吊销 / 轮换 / 清空 / 注销）单独限速
  （每 IP 每小时 30 次），并记审计日志 data/audit.jsonl（只记
  动作、用户 id、IP，不记内容）。
- POST /request-token {"name": "昵称（可选）", "device": "mac"}
  -> {"user_id", "token", "name", "device_id"}（不鉴权，自动发 token；限速防滥用）。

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

存储：data/users.json（token -> {user_id, name, created_at,
device, device_id, last_seen}；阶段 3 起按设备发 Token）、
data/users/<user_id>/current.json + history.jsonl（每人最多 100 条，
且不超过 30 天——过期条目在每次写入时顺手清掉；图片条目也在
history.jsonl 里，但只有引用与缩略图密文，完整密文存在
blobs/<hash>，图片单独计数最近 20 张）、
data/audit.jsonl（写操作审计日志，只记动作与用户 id）、
重启不丢。

防回环：每条有 id + sha256 hash，客户端只在本地 hash 与“上次同步
的 hash”不同时才推，拉到不同的 hash 才写剪贴板——A 推给 B，B 不会
再原样推回来。

存储：data/current.json + data/history.jsonl（最多 100 条），重启不丢。
（多用户之后见上：顶层这两个文件只在迁移前存在。）
环境变量：CLIP_TOKEN（必填，没有就拒绝启动）、PORT（默认 8899）、
DATA_DIR（默认 ./data）、CLIP_MAX_TEXT（默认 200000 字符）、
WEB_DIR（默认 ./web，Flutter Web 构建产物；GET / 打开网页版，
与 API 同源免 CORS，静态文件不鉴权、API 照旧鉴权）。
"""
import base64
import gzip
import hashlib
import json
import os
import secrets
import shutil
import string
import sys
import threading
import time
import uuid
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

TOKEN = os.environ.get("CLIP_TOKEN", "")
PORT = int(os.environ.get("PORT", "8899"))
DATA_DIR = Path(os.environ.get("DATA_DIR", "./data"))
# Flutter Web build output, served at / from the same origin as the
# API (no CORS). Static shell is public; every API route still
# requires the bearer token exactly as before.
WEB_DIR = Path(os.environ.get(
    "WEB_DIR", str(Path(__file__).resolve().parent / "web")))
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
HISTORY_TTL_DAYS = 30  # 历史最长保留天数（阶段 3 隐私闭环）
MUTATION_RATE_LIMIT = 30  # 写操作（发设备 token / 吊销 / 轮换 /
# 清空 / 注销）每 IP 每小时上限，沿用 /request-token 的限速思路
MUTATION_RATE_WINDOW = 3600
# 阶段 5 图片同步：单张明文上限 5MB（客户端先压缩到长边 2048、
# 转 JPEG/PNG 再加密）；信封是 base64(nonce 24B‖密文‖tag)，5MB
# 明文约 6.7MB 字符，7MB 留余量。请求体 8MB，图片上传单独限速
# （与文字通道分开的桶）。
MAX_IMAGE_BYTES = 5_000_000
MAX_IMAGE_CIPHER = 7_000_000
MAX_THUMB_CIPHER = 200_000
MAX_IMAGE_BODY = 8_000_000
MAX_IMAGES = 20  # 图片历史单独计数：最近 20 张
IMAGE_RATE_LIMIT = 30
IMAGE_RATE_WINDOW = 3600
IMAGE_FORMATS = ("png", "jpeg", "webp")
LAST_SEEN_THROTTLE = 300  # 设备“最近活跃”每 5 分钟最多落盘一次
AUDIT_MAX_BYTES = 1_000_000  # 审计日志超 1MB 时只留最近 1000 行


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


def _ts_expired(ts) -> bool:
    """阶段 3 历史保留策略：超过 HISTORY_TTL_DAYS 的条目算过期。

    时间戳解析不出来时算不过期——宁可多留一条，也不在猜测上
    删用户数据。"""
    if not isinstance(ts, str) or not ts:
        return False
    try:
        t = datetime.fromisoformat(ts)
    except ValueError:
        return False
    if t.tzinfo is None:
        t = t.replace(tzinfo=timezone.utc)
    return (datetime.now(timezone.utc) - t >
            timedelta(days=HISTORY_TTL_DAYS))


def _is_b64(s) -> bool:
    if not isinstance(s, str) or not s:
        return False
    try:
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
        # 阶段 5：图片完整密文按条目存独立文件 blobs/<hash>，历史里
        # 只留引用与缩略图密文。
        self.blobs_dir = self.dir / "blobs"
        self.blobs_dir.mkdir(parents=True, exist_ok=True)
        self.lock = threading.Lock()
        self.current = None  # dict | None
        self.history = []  # 新在前；文字与图片条目混排（图片无 cipher）
        self.crypto_version = 1  # 1 = 明文时代，2 = 已迁移到密文
        self.kid = None  # v2 密钥指纹（kid），迁移时写入
        self._load()
        self._prune_blobs()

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
        # 保留策略（阶段 3）：历史最多 100 条且不超过 30 天。过期
        # 的在每次写入时顺手清掉；current 过期了就退到剩下最新的
        # 一条（current 平时就是 history[0]）。
        if self.history:
            self.history = [c for c in self.history
                            if not _ts_expired(c.get("ts"))]
            if (self.current is not None
                    and _ts_expired(self.current.get("ts"))):
                self.current = (dict(self.history[0])
                                if self.history else None)
        cur = self.dir / "current.json"
        hist = self.dir / "history.jsonl"
        if self.current is None:
            cur.write_text("null", encoding="utf-8")
        else:
            cur.write_text(json.dumps(self.current, ensure_ascii=False),
                           encoding="utf-8")
        hist.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n"
                                for r in self.history), encoding="utf-8")
        # 阶段 5：历史里没了引用的 blob 文件顺手删掉（过期、超 20
        # 张、清空都走这里），避免图片密文在磁盘上越积越多。
        self._prune_blobs()

    def _save_blob(self, fingerprint: str, cipher: str):
        """图片完整密文存 blobs/<hash>（文件内容就是 base64 信封）。"""
        self.blobs_dir.mkdir(parents=True, exist_ok=True)
        (self.blobs_dir / fingerprint).write_text(cipher, encoding="utf-8")

    def _blob_cipher(self, fingerprint: str):
        """取一条图片的完整密文；没有返回 None（调用方回 404）。"""
        try:
            return (self.blobs_dir / fingerprint).read_text(
                encoding="utf-8")
        except (OSError, ValueError):
            return None

    def _prune_blobs(self):
        """删掉历史与 current 都不再引用的 blob 文件。只删本用户
        blobs 目录里的文件，且文件名必须是 64 位 hex（防误删）。"""
        try:
            referenced = {c.get("hash") for c in self.history}
            if self.current is not None:
                referenced.add(self.current.get("hash"))
            for path in self.blobs_dir.iterdir():
                if (len(path.name) == 64
                        and all(ch in "0123456789abcdef"
                                for ch in path.name.lower())
                        and path.name not in referenced):
                    try:
                        path.unlink()
                    except OSError:
                        pass
        except OSError:
            pass

    def clear(self) -> int:
        """清空历史与 current（DELETE /history）。返回删除的条数。

        不动 meta.json：迁移标记与 kid 留着，清空后新内容仍按
        v2 走、v1 写入仍被拒。"""
        with self.lock:
            n = len(self.history)
            self.history = []
            self.current = None
            self._save()
            return n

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

    def push_image(self, cipher: str, fingerprint: str, kid: str,
                   device: str, fmt: str, width: int, height: int,
                   size: int, thumb: str) -> dict:
        """存一条 v2 图片：完整密文进 blobs/<hash>，历史里只留引用
        与缩略图密文（调用方已校验信封与尺寸）。去重逻辑与文字相
        同，只是 hash 是客户端算好的 HMAC 指纹。图片历史单独计数
        （最近 20 张），总条数仍受 100 条上限约束。"""
        with self.lock:
            if self.current and self.current.get("hash") == fingerprint:
                return dict(self.current, changed=False)
            clip = {"id": uuid.uuid4().hex[:12], "hash": fingerprint,
                    "kind": "image", "format": fmt, "width": width,
                    "height": height, "size": size, "thumb": thumb or "",
                    "kid": kid, "v": 2, "device": device, "ts": _now(),
                    "changed": True}
            self.current = clip
            rest = [c for c in self.history
                    if c.get("hash") != fingerprint][:MAX_HISTORY - 1]
            self.history = [clip] + rest
            # 图片单独计数：超过 20 张时删最旧的图片条目（文字不受影响）。
            seen_images = 0
            kept = []
            for c in self.history:
                if c.get("kind") == "image":
                    seen_images += 1
                    if seen_images > MAX_IMAGES:
                        continue
                kept.append(c)
            self.history = kept
            self._save_blob(fingerprint, cipher)
            self._save()
            return dict(clip)

    def blob_entry(self, fingerprint: str):
        """找一条图片的历史条目（current 里也找）；没有返回 None。"""
        with self.lock:
            if (self.current is not None
                    and self.current.get("hash") == fingerprint
                    and self.current.get("kind") == "image"):
                return dict(self.current)
            for c in self.history:
                if (c.get("hash") == fingerprint
                        and c.get("kind") == "image"):
                    return dict(c)
            return None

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
            # 阶段 5：已有的图片条目是 v2 密文引用，迁移时保留（只换
            # 文字部分）。图片 kid 必须与迁移 kid 一致，否则说明另
            # 一把密钥的图片已在库里——拒绝，避免两把密钥混存。
            images = [c for c in self.history
                      if c.get("kind") == "image"]
            for im in images:
                if im.get("kid") and im.get("kid") != kid:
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
            merged = sorted(fresh + images,
                            key=lambda c: c.get("ts", ""), reverse=True)
            self.history = merged[:MAX_HISTORY]
            self.current = dict(self.history[0]) if self.history else None
            self.crypto_version = 2
            self.kid = kid
            self._save()
            self._save_meta()
            return len(fresh)

    def latest(self):
        with self.lock:
            return dict(self.current) if self.current else None

    def recent(self, limit: int):
        with self.lock:
            return [dict(c) for c in self.history[:limit]]

    def recent_images(self, limit: int):
        """只返回图片条目（引用与缩略图密文），新在前。"""
        with self.lock:
            return [dict(c) for c in self.history
                    if c.get("kind") == "image"][:limit]


def _sanitize_name(name) -> str:
    """昵称清洗：只要纯文本，去掉路径分隔符和控制字符，最长 30 字。"""
    if not isinstance(name, str):
        return ""
    cleaned = "".join(
        ch for ch in name.strip() if ch not in "/\\"
        and (ch.isprintable() or ch == " "))
    return " ".join(cleaned.split())[:MAX_NAME]


def _new_device_id() -> str:
    alphabet = string.ascii_lowercase + string.digits
    return "dev_" + "".join(secrets.choice(alphabet) for _ in range(8))


def _sanitize_device(device) -> str:
    """设备名清洗：与昵称同一套规则，最长 30 字；空的算默认设备。"""
    name = _sanitize_name(device)
    return name if name else "默认设备"


class UserRegistry:
    """token -> 用户记录，存在 data/users.json 里，锁保护。

    阶段 3：Token 模型从「每用户一个」升级为「每用户多设备
    Token」——每条记录就是一台设备：
    {user_id, name, created_at, device, device_id, last_seen}。
    只有按设备发 Token，吊销才能只断一台设备（丢手机时用）。
    旧的单 Token 记录缺 device/device_id/last_seen 字段，加载时
    补默认值，平滑视为「默认设备」。

    环境变量里的 CLIP_TOKEN 是主人的 token：启动时只有在还没有
    任何 owner 记录时才把它注册进来（种子行为）。一旦主人轮换过
    Token，旧的 env token 不再复活——否则吊销就形同虚设。换言
    之：env token 只负责冷启动，之后 Token 全走 API 管理。
    """

    def __init__(self, data_dir: Path, owner_token: str):
        self.dir = data_dir
        self.file = data_dir / "users.json"
        self.lock = threading.Lock()
        self.users = {}  # token -> {user_id, name, created_at,
        # device, device_id, last_seen}
        self._load()
        if owner_token and not any(
                u.get("user_id") == "owner"
                for u in self.users.values()):
            self.users[owner_token] = {
                "user_id": "owner", "name": "", "created_at": _now(),
                "device": "默认设备", "device_id": _new_device_id(),
                "last_seen": ""}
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
        # 老记录补字段（阶段 3 之前只有 user_id/name/created_at）。
        changed = False
        for rec in self.users.values():
            if "device" not in rec:
                rec["device"] = "默认设备"
                changed = True
            if not rec.get("device_id"):
                rec["device_id"] = _new_device_id()
                changed = True
            if "last_seen" not in rec:
                rec["last_seen"] = ""
                changed = True
        if changed:
            self._save()

    def _save(self):
        tmp = self.file.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(self.users, ensure_ascii=False),
                       encoding="utf-8")
        os.replace(tmp, self.file)

    def lookup(self, token: str):
        with self.lock:
            user = self.users.get(token)
            return dict(user) if user else None

    def set_last_seen(self, token: str, ts: str):
        with self.lock:
            rec = self.users.get(token)
            if rec is not None:
                rec["last_seen"] = ts
                self._save()

    def user_ids(self):
        with self.lock:
            return {u["user_id"] for u in self.users.values()}

    def devices_for_user(self, user_id: str):
        """该用户的所有设备记录（每条附带它的 token），按创建时间排。
        调用方负责在返回前去掉 token——设备列表绝不能泄露 token。"""
        with self.lock:
            return sorted(
                [(t, dict(u)) for t, u in self.users.items()
                 if u.get("user_id") == user_id],
                key=lambda pair: pair[1].get("created_at", ""))

    def _fresh_token(self) -> str:
        token = secrets.token_urlsafe(32)
        while token in self.users:
            token = secrets.token_urlsafe(32)
        return token

    def create(self, name: str, device: str = ""):
        """建一个用户并落盘；调用方先检查人数上限。返回完整记录（含 token）。"""
        with self.lock:
            taken = {u["user_id"] for u in self.users.values()}
            alphabet = string.ascii_lowercase + string.digits
            while True:
                user_id = "u_" + "".join(
                    secrets.choice(alphabet) for _ in range(8))
                if user_id not in taken:
                    break
            token = self._fresh_token()
            user = {"user_id": user_id, "name": _sanitize_name(name),
                    "created_at": _now(),
                    "device": _sanitize_device(device),
                    "device_id": _new_device_id(), "last_seen": ""}
            self.users[token] = user
            self._save()
            return dict(user, token=token)

    def create_device_token(self, user_id: str, name: str, device: str):
        """给已有用户再发一个设备 Token（扫码加入时换发，避免多台
        设备共用同一个 token 导致吊销一台等于吊销全部）。"""
        with self.lock:
            token = self._fresh_token()
            rec = {"user_id": user_id, "name": _sanitize_name(name),
                   "created_at": _now(),
                   "device": _sanitize_device(device),
                   "device_id": _new_device_id(), "last_seen": ""}
            self.users[token] = rec
            self._save()
            return dict(rec, token=token)

    def revoke_device(self, user_id: str, device_id: str) -> bool:
        """删掉该用户指定设备的 Token。找到返回 True，否则 False。"""
        with self.lock:
            for token, rec in list(self.users.items()):
                if (rec.get("user_id") == user_id
                        and rec.get("device_id") == device_id):
                    del self.users[token]
                    self._save()
                    return True
            return False

    def rotate_token(self, token: str):
        """轮换一台设备的 Token：旧的立即失效，设备记录（device_id、
        设备名、创建时间）原样保留。返回 (新 token, 记录)，找不到
        返回 None。"""
        with self.lock:
            rec = self.users.get(token)
            if rec is None:
                return None
            new_token = self._fresh_token()
            rec = dict(rec)
            rec["last_seen"] = _now()
            del self.users[token]
            self.users[new_token] = rec
            self._save()
            return new_token, rec

    def delete_user(self, user_id: str) -> int:
        """删掉该用户全部 Token。返回删除的条数。"""
        with self.lock:
            doomed = [t for t, u in self.users.items()
                      if u.get("user_id") == user_id]
            for t in doomed:
                del self.users[t]
            if doomed:
                self._save()
            return len(doomed)

    def count(self):
        with self.lock:
            return len(self.users)


class StoreManager:
    """每人一个 Store，按 token 分流；启动时把主人旧数据迁进 owner 目录。"""

    def __init__(self, data_dir: Path, owner_token: str = TOKEN,
                 max_users: int = MAX_USERS, rate_limit: int = RATE_LIMIT,
                 rate_window: int = RATE_WINDOW,
                 mutation_rate_limit: int = MUTATION_RATE_LIMIT,
                 mutation_rate_window: int = MUTATION_RATE_WINDOW,
                 image_rate_limit: int = IMAGE_RATE_LIMIT,
                 image_rate_window: int = IMAGE_RATE_WINDOW):
        self.dir = data_dir
        self.dir.mkdir(parents=True, exist_ok=True)
        self.users_dir = self.dir / "users"
        self.users_dir.mkdir(parents=True, exist_ok=True)
        self.owner_token = owner_token
        self.max_users = max_users
        self.rate_limit = rate_limit
        self.rate_window = rate_window
        self.mutation_rate_limit = mutation_rate_limit
        self.mutation_rate_window = mutation_rate_window
        self.image_rate_limit = image_rate_limit
        self.image_rate_window = image_rate_window
        self.lock = threading.Lock()
        self._stores = {}  # user_id -> Store
        self._rate = {}  # ip -> [timestamp, ...]
        self._mutation_rate = {}  # ip -> [timestamp, ...]
        self._image_rate = {}  # ip -> [timestamp, ...]（阶段 5：图片上传
        # 单独的桶，与文字通道分开限流）
        self._touch_at = {}  # token -> 上次落盘 last_seen 的时间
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
        """token 唯一的真相来源就是 users.json 的注册表。以前这里
        对 env token 有个兜底（注册表里找不到也认作 owner），那会
        让吊销/轮换对主人失效——删掉的 token 一重启就复活。现在
        去掉：env token 只在冷启动时由注册表播种一次。"""
        return self.registry.lookup(token)

    def touch(self, token: str):
        """记一台设备的最近活跃（GET /devices 用）。每 token 每 5
        分钟最多落盘一次——轮询每 2 秒一次，不能每次都写文件。"""
        now = time.time()
        with self.lock:
            if now - self._touch_at.get(token, 0) < LAST_SEEN_THROTTLE:
                return
            self._touch_at[token] = now
        self.registry.set_last_seen(token, _now())

    def audit(self, action: str, user_id: str, ip: str):
        """审计日志（阶段 3）：只记动作、用户 id、IP，不记内容——
        加密后本来也记不了。写失败绝不能影响请求本身。超 1MB 时
        只留最近 1000 行。"""
        line = json.dumps(
            {"ts": _now(), "action": action, "user_id": user_id,
             "ip": ip}, ensure_ascii=False) + "\n"
        try:
            f = self.dir / "audit.jsonl"
            if f.exists() and f.stat().st_size > AUDIT_MAX_BYTES:
                kept = f.read_text(encoding="utf-8").splitlines()[-1000:]
                f.write_text("\n".join(kept) + "\n", encoding="utf-8")
            with open(f, "a", encoding="utf-8") as fh:
                fh.write(line)
        except OSError:
            pass

    def store_for(self, user_id: str) -> Store:
        with self.lock:
            store = self._stores.get(user_id)
            if store is None:
                store = Store(self.users_dir / user_id)
                self._stores[user_id] = store
            return store

    def create_user(self, name: str, device: str = ""):
        """返回 (status, payload)：满员时 (429, {'error': ...})。"""
        if self.registry.count() >= self.max_users:
            return 429, {"error": "server full"}
        user = self.registry.create(name, device)
        self.store_for(user["user_id"])  # 建好目录，之后读写就绪
        return 201, {"user_id": user["user_id"], "token": user["token"],
                     "name": user["name"],
                     "device_id": user["device_id"]}

    def delete_user_data(self, user_id: str):
        """注销（DELETE /account）：删该用户的全部数据目录、内存
        Store 缓存与全部 Token。"""
        with self.lock:
            self._stores.pop(user_id, None)
        shutil.rmtree(self.users_dir / user_id, ignore_errors=True)
        self.registry.delete_user(user_id)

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

    def check_mutation_rate(self, ip: str) -> bool:
        """写操作（发设备 token / 吊销 / 轮换 / 清空 / 注销）限速：
        与 /request-token 分开的桶，防止拿吊销接口搞破坏。"""
        now = time.time()
        with self.lock:
            hits = [t for t in self._mutation_rate.get(ip, [])
                    if now - t < self.mutation_rate_window]
            if len(hits) >= self.mutation_rate_limit:
                self._mutation_rate[ip] = hits
                return False
            hits.append(now)
            self._mutation_rate[ip] = hits
            return True

    def check_image_rate(self, ip: str) -> bool:
        """图片上传限速（阶段 5）：与文字通道分开的桶——一张图片
        是文字的几十倍体积，刷图片接口的成本另算。"""
        now = time.time()
        with self.lock:
            hits = [t for t in self._image_rate.get(ip, [])
                    if now - t < self.image_rate_window]
            if len(hits) >= self.image_rate_limit:
                self._image_rate[ip] = hits
                return False
            hits.append(now)
            self._image_rate[ip] = hits
            return True


MANAGER = None  # main() 里建，测试直接替换



# --- Flutter Web static shell -------------------------------------------
# GET paths that belong to the API (auth required, JSON answers).
# Everything else GET is a static file from WEB_DIR or, for
# extensionless paths, the SPA index. API routes always win.
API_GET_PATHS = {"/health", "/me", "/devices", "/clip", "/history",
                 "/images"}

STATIC_MIME = {
    ".html": "text/html; charset=utf-8",
    ".js": "text/javascript; charset=utf-8",
    ".mjs": "text/javascript; charset=utf-8",
    ".wasm": "application/wasm",
    ".json": "application/json; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".webp": "image/webp",
    ".svg": "image/svg+xml",
    ".ico": "image/x-icon",
    ".ttf": "font/ttf",
    ".otf": "font/otf",
    ".woff": "font/woff",
    ".woff2": "font/woff2",
    ".txt": "text/plain; charset=utf-8",
    ".map": "application/json; charset=utf-8",
}
# Same-name files that change every build must revalidate; the rest
# (canvaskit, fonts, icons, puppy art) can sit in cache for a day.
STATIC_NO_CACHE = {".html", ".js", ".mjs", ".json"}
STATIC_GZIP_TYPES = {".html", ".js", ".mjs", ".wasm", ".json", ".css",
                     ".svg", ".txt", ".map"}
_gzip_cache = {}
_gzip_lock = threading.Lock()


def _static_file_for(url_path):
    """Resolve a URL path to a file inside WEB_DIR, or None.

    Extensionless unknown paths fall back to index.html (SPA routing);
    missing files with an extension are a real 404. Traversal outside
    WEB_DIR never resolves."""
    rel = unquote(url_path).lstrip("/")
    if not rel:
        rel = "index.html"
    root = WEB_DIR.resolve()
    candidate = (root / rel).resolve()
    if candidate.is_file() and candidate.is_relative_to(root):
        return candidate
    if "." not in rel.rsplit("/", 1)[-1]:
        index = root / "index.html"
        if index.is_file():
            return index
    return None


def _gzipped(path, raw):
    """gzip bytes for a static file, cached by path+mtime+size."""
    stat = path.stat()
    key = (str(path), stat.st_mtime_ns, stat.st_size)
    with _gzip_lock:
        hit = _gzip_cache.get(key)
        if hit is not None:
            return hit
    body = gzip.compress(raw, compresslevel=6)
    with _gzip_lock:
        if len(_gzip_cache) > 64:
            _gzip_cache.clear()
        _gzip_cache[key] = body
    return body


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
        """返回 token 对应的用户记录，鉴权失败返回 None。成功时顺手
        记一次最近活跃（节流 5 分钟，见 touch）。"""
        got = (self.headers.get("Authorization") or "")
        if not got.startswith("Bearer "):
            return None
        token = got[7:].strip()
        user = MANAGER.user_for_token(token)
        if user is not None:
            MANAGER.touch(token)
        return user

    def _bearer_token(self) -> str:
        got = (self.headers.get("Authorization") or "")
        if not got.startswith("Bearer "):
            return ""
        return got[7:].strip()

    def _check_mutation_rate(self) -> bool:
        """写操作限速（阶段 3）：超了返回 False，调用方回 429。"""
        return MANAGER.check_mutation_rate(self.client_address[0])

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

    def _serve_static(self, parsed, head_only=False):
        path = _static_file_for(parsed.path)
        if path is None:
            return self._send(404, {"error": "not found"})
        suffix = path.suffix.lower()
        mime = STATIC_MIME.get(suffix, "application/octet-stream")
        try:
            raw = path.read_bytes()
        except OSError:
            return self._send(404, {"error": "not found"})
        body = raw
        gzipped = False
        if (suffix in STATIC_GZIP_TYPES and len(raw) > 8192
                and "gzip" in (self.headers.get("Accept-Encoding") or "")):
            body = _gzipped(path, raw)
            gzipped = True
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        if suffix in STATIC_NO_CACHE:
            self.send_header("Cache-Control", "no-cache")
        else:
            self.send_header("Cache-Control", "public, max-age=86400")
        if gzipped:
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Vary", "Accept-Encoding")
        self.end_headers()
        if body and not head_only:
            self.wfile.write(body)

    def do_HEAD(self):
        parsed = urlparse(self.path)
        if parsed.path in API_GET_PATHS or parsed.path.startswith("/blob/"):
            return self._send(404, {"error": "not found"})
        return self._serve_static(parsed, head_only=True)

    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path == "/health":
            return self._send(200, {"ok": True})
        if (parsed.path not in API_GET_PATHS
                and not parsed.path.startswith("/blob/")):
            # Web shell + assets: public, same origin as the API.
            return self._serve_static(parsed)
        user = self._authed_user()
        if user is None:
            return self._send(401, {"error": "unauthorized"})
        if parsed.path == "/me":
            return self._send(200, {"user_id": user["user_id"],
                                    "name": user["name"]})
        if parsed.path == "/devices":
            # 设备列表（阶段 3）：只给设备名/时间/是不是本机，绝不
            # 返回 token 本身。is_current 靠调用方 token 的设备记录认。
            token = self._bearer_token()
            devices = []
            for tok, rec in MANAGER.registry.devices_for_user(
                    user["user_id"]):
                devices.append({
                    "device_id": rec.get("device_id", ""),
                    "device": rec.get("device") or "默认设备",
                    "created_at": rec.get("created_at", ""),
                    "last_seen": rec.get("last_seen", ""),
                    "is_current": tok == token,
                })
            return self._send(200, {"devices": devices})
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
        if parsed.path == "/images":
            # 阶段 5：只返回图片条目（引用与缩略图密文），新在前。
            try:
                limit = int(parse_qs(parsed.query).get("limit", ["20"])[0])
            except ValueError:
                limit = 20
            limit = max(1, min(limit, MAX_IMAGES))
            return self._send(200, {"clips": store.recent_images(limit)})
        if parsed.path.startswith("/blob/"):
            return self._get_blob(store, parsed.path[6:])
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        parsed = urlparse(self.path)
        if parsed.path == "/request-token":
            return self._request_token()
        if parsed.path == "/migrate":
            return self._migrate()
        if parsed.path == "/token/device":
            return self._token_device()
        if parsed.path == "/token/revoke":
            return self._token_revoke()
        if parsed.path == "/token/rotate":
            return self._token_rotate()
        if parsed.path == "/clip/image":
            return self._push_image()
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

    def _get_blob(self, store, fingerprint):
        """取一条图片的完整密文（阶段 5）。hash 不是 64 位 hex 回
        400；条目或 blob 文件不存在回 404。blob 按用户目录隔离，
        只能取到本用户的。"""
        if not _is_hex64(fingerprint):
            return self._send(400, {"error": "bad hash"})
        entry = store.blob_entry(fingerprint.lower())
        if entry is None:
            return self._send(404, {"error": "not found"})
        cipher = store._blob_cipher(fingerprint.lower())
        if cipher is None:
            return self._send(404, {"error": "not found"})
        return self._send(200, {
            "hash": fingerprint.lower(), "cipher": cipher,
            "kid": entry.get("kid", ""), "v": 2,
            "format": entry.get("format", ""),
            "width": entry.get("width", 0),
            "height": entry.get("height", 0),
            "size": entry.get("size", 0),
        })

    def _push_image(self):
        """图片写入（阶段 5）：只接受 v2 密文。服务端校验信封格式、
        尺寸与明文大小的一致性（解码后长度必须等于 size + 40，即
        nonce 24B + tag 16B），不解密、不记内容。"""
        user = self._authed_user()
        if user is None:
            return self._send(401, {"error": "unauthorized"})
        if not MANAGER.check_image_rate(self.client_address[0]):
            return self._send(429, {"error": "too many requests"})
        payload = self._read_json(limit=MAX_IMAGE_BODY)
        if not isinstance(payload, dict):
            return self._send(400, {"error": "bad json"})
        if payload.get("v") not in (None, 2):
            return self._send(400, {"error": "bad version"})
        cipher = payload.get("cipher")
        if not _is_b64(cipher):
            return self._send(400, {"error": "bad cipher"})
        if len(cipher) > MAX_IMAGE_CIPHER:
            return self._send(413, {"error": "cipher too long"})
        fingerprint = payload.get("hash")
        if not _is_hex64(fingerprint):
            return self._send(400, {"error": "bad hash"})
        kid = payload.get("kid")
        if not isinstance(kid, str) or not kid or len(kid) > 64:
            return self._send(400, {"error": "bad kid"})
        fmt = payload.get("format")
        if fmt not in IMAGE_FORMATS:
            return self._send(400, {"error": "bad format"})
        width = payload.get("width")
        height = payload.get("height")
        size = payload.get("size")
        # bool 是 int 的子类，JSON 的 true/false 必须先排除。
        if (not isinstance(width, int) or isinstance(width, bool)
                or not 1 <= width <= 10000
                or not isinstance(height, int) or isinstance(height, bool)
                or not 1 <= height <= 10000
                or not isinstance(size, int) or isinstance(size, bool)
                or not 1 <= size <= MAX_IMAGE_BYTES):
            return self._send(400, {"error": "bad dimensions"})
        thumb = payload.get("thumb", "")
        if thumb is None:
            thumb = ""
        if not isinstance(thumb, str):
            return self._send(400, {"error": "bad thumb"})
        if thumb and (not _is_b64(thumb)
                      or len(thumb) > MAX_THUMB_CIPHER):
            return self._send(413, {"error": "thumb too long"})
        try:
            raw = base64.b64decode(cipher, validate=True)
        except Exception:
            return self._send(400, {"error": "bad cipher"})
        if len(raw) != size + 40:
            return self._send(400, {"error": "size mismatch"})
        device = payload.get("device")
        device = device if isinstance(device, str) and device else "unknown"
        store = MANAGER.store_for(user["user_id"])
        return self._send(200, store.push_image(
            cipher, fingerprint.lower(), kid, device[:32], fmt,
            width, height, size, thumb))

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

    def _token_device(self):
        """给已有用户再发一个设备 Token（阶段 3）：扫码加入时换发，
        避免多台设备共用同一个 token——否则吊销一台等于吊销全部。
        201：{token, device_id, user_id}。"""
        user = self._authed_user()
        if user is None:
            return self._send(401, {"error": "unauthorized"})
        if not self._check_mutation_rate():
            return self._send(429, {"error": "too many requests"})
        payload = self._read_json()
        if payload is None:
            payload = {}
        if not isinstance(payload, dict):
            return self._send(400, {"error": "bad json"})
        device = payload.get("device")
        device = device if isinstance(device, str) else ""
        rec = MANAGER.registry.create_device_token(
            user["user_id"], user.get("name", ""), device)
        MANAGER.audit("token_device_issued", user["user_id"],
                      self.client_address[0])
        return self._send(201, {"token": rec["token"],
                                "device_id": rec["device_id"],
                                "user_id": rec["user_id"]})

    def _token_revoke(self):
        """吊销指定设备的 Token（阶段 3）：那台设备立刻 401，其他
        设备不受影响。自己的当前设备不能吊销（否则当场把自己锁在
        门外）。200：{revoked: device_id}。"""
        user = self._authed_user()
        if user is None:
            return self._send(401, {"error": "unauthorized"})
        if not self._check_mutation_rate():
            return self._send(429, {"error": "too many requests"})
        payload = self._read_json()
        if not isinstance(payload, dict):
            return self._send(400, {"error": "bad json"})
        device_id = payload.get("device_id")
        if not isinstance(device_id, str) or not device_id:
            return self._send(400, {"error": "device_id required"})
        mine = MANAGER.registry.lookup(self._bearer_token())
        if mine is not None and mine.get("device_id") == device_id:
            return self._send(400, {"error": "cannot revoke current device"})
        if not MANAGER.registry.revoke_device(user["user_id"], device_id):
            return self._send(404, {"error": "device not found"})
        MANAGER.audit("token_revoke", user["user_id"],
                      self.client_address[0])
        return self._send(200, {"revoked": device_id})

    def _token_rotate(self):
        """轮换当前设备的 Token（阶段 3）：旧的立即失效，响应拿新
        Token，客户端无感续期写回安全存储。设备记录原样保留。
        注意：主人轮换后 .env 里的旧 token 即失效，部署脚本的活
        检用 .env token，轮换后需同步更新 .env。"""
        user = self._authed_user()
        if user is None:
            return self._send(401, {"error": "unauthorized"})
        if not self._check_mutation_rate():
            return self._send(429, {"error": "too many requests"})
        rotated = MANAGER.registry.rotate_token(self._bearer_token())
        if rotated is None:
            return self._send(401, {"error": "unauthorized"})
        new_token, rec = rotated
        MANAGER.audit("token_rotate", user["user_id"],
                      self.client_address[0])
        return self._send(200, {"token": new_token,
                                "device_id": rec.get("device_id", "")})

    def do_DELETE(self):
        parsed = urlparse(self.path)
        if parsed.path not in ("/history", "/account"):
            return self._send(404, {"error": "not found"})
        user = self._authed_user()
        if user is None:
            return self._send(401, {"error": "unauthorized"})
        if not self._check_mutation_rate():
            return self._send(429, {"error": "too many requests"})
        if parsed.path == "/history":
            return self._clear_history(user)
        return self._delete_account(user)

    def _clear_history(self, user):
        """清空当前用户的服务端历史与 current（阶段 3）。返回删除
        条数。迁移标记与 kid 不动：清空后新内容仍按 v2 走。"""
        store = MANAGER.store_for(user["user_id"])
        n = store.clear()
        MANAGER.audit("history_clear", user["user_id"],
                      self.client_address[0])
        return self._send(200, {"deleted": n})

    def _delete_account(self, user):
        """注销（阶段 3）：删该用户的全部数据目录与注册记录，不可
        恢复。请求体 {"name": "昵称"} 必须与注册昵称一致（未设昵
        称的账号也可填 user_id）；对不上返回 400，数据原样不动。"""
        payload = self._read_json()
        if not isinstance(payload, dict):
            return self._send(400, {"error": "bad json"})
        name = _sanitize_name(payload.get("name", ""))
        if name != user.get("name", "") and name != user["user_id"]:
            return self._send(400, {"error": "name does not match"})
        uid = user["user_id"]
        MANAGER.delete_user_data(uid)
        MANAGER.audit("account_delete", uid, self.client_address[0])
        return self._send(200, {"deleted": uid})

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
        code, body = MANAGER.create_user(name, device)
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
