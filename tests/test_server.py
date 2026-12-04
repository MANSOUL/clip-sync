"""clip-sync 服务端测试（标准库 unittest）。

起真服务器（临时端口 + 临时数据目录 + 测试 token），测协议：
鉴权、推拉往返、去重、since 轮询、历史、非法输入、空态，
以及多用户：token 隔离、自动发 token、限速、人数上限、主人数据迁移。
"""
import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
os.environ["CLIP_TOKEN"] = "test-token"

import server as srv


def _req(port, method, path, body=None, token="test-token"):
    url = f"http://127.0.0.1:{port}{path}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    if token is not None:
        req.add_header("Authorization", f"Bearer {token}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            raw = r.read().decode()
            return r.status, json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raw = e.read().decode()
        return e.code, json.loads(raw) if raw else None


def _fresh_manager(**kwargs):
    tmp = tempfile.mkdtemp(prefix="clip-sync-test-")
    kwargs.setdefault("owner_token", "test-token")
    return srv.StoreManager(Path(tmp), **kwargs)


class TestClipSync(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.mkdtemp(prefix="clip-sync-test-")
        srv.MANAGER = srv.StoreManager(Path(tmp), owner_token="test-token")
        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.Handler)
        cls.port = cls.httpd.server_address[1]
        threading.Thread(target=cls.httpd.serve_forever,
                         daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def req(self, method, path, body=None, token="test-token"):
        return _req(self.port, method, path, body, token)

    def test_health_needs_no_auth(self):
        code, body = self.req("GET", "/health", token=None)
        self.assertEqual((code, body), (200, {"ok": True}))

    def test_no_token_is_401(self):
        self.assertEqual(self.req("GET", "/clip", token=None)[0], 401)
        self.assertEqual(
            self.req("POST", "/clip", {"text": "x"}, token=None)[0], 401)

    def test_me_returns_identity(self):
        code, body = self.req("GET", "/me")
        self.assertEqual(code, 200)
        self.assertEqual(body["user_id"], "owner")
        grant = self._request_token("查身份")
        code, body = self.req("GET", "/me", token=grant["token"])
        self.assertEqual(code, 200)
        self.assertEqual(body["user_id"], grant["user_id"])
        self.assertEqual(body["name"], "查身份")

    def test_me_401_without_token(self):
        self.assertEqual(self.req("GET", "/me", token=None)[0], 401)
        self.assertEqual(self.req("GET", "/me", token="nope")[0], 401)

    def test_wrong_token_is_401(self):
        self.assertEqual(self.req("GET", "/clip", token="nope")[0], 401)

    def test_empty_clip_is_204(self):
        # 空态用独立服务器测，不依赖测试执行顺序。
        old = srv.MANAGER
        srv.MANAGER = _fresh_manager()
        try:
            code, _ = self.req("GET", "/clip")
            self.assertEqual(code, 204)
        finally:
            srv.MANAGER = old

    def test_push_and_pull_roundtrip(self):
        code, clip = self.req("POST", "/clip",
                              {"text": "hello 同步", "device": "mac"})
        self.assertEqual(code, 200)
        self.assertEqual(clip["text"], "hello 同步")
        self.assertEqual(clip["device"], "mac")
        self.assertTrue(clip["changed"])
        code, got = self.req("GET", "/clip")
        self.assertEqual(code, 200)
        self.assertEqual(got["text"], "hello 同步")
        self.assertEqual(got["hash"], clip["hash"])

    def test_same_text_dedupes(self):
        _, c1 = self.req("POST", "/clip", {"text": "去重", "device": "win"})
        _, c2 = self.req("POST", "/clip", {"text": "去重", "device": "win"})
        self.assertEqual(c1["id"], c2["id"])
        self.assertFalse(c2["changed"])

    def test_repush_old_text_moves_to_front_without_duplicate(self):
        # 复现：点历史里的一条旧记录复制，客户端会把它重新推上来。
        self.req("POST", "/clip", {"text": "旧记录", "device": "a"})
        self.req("POST", "/clip", {"text": "新记录", "device": "b"})
        _, c = self.req("POST", "/clip", {"text": "旧记录", "device": "a"})
        self.assertTrue(c["changed"])
        _, body = self.req("GET", "/history?limit=100")
        texts = [x["text"] for x in body["clips"]]
        self.assertEqual(texts.count("旧记录"), 1)
        self.assertEqual(texts[0], "旧记录")
        self.assertIn("新记录", texts)

    def test_load_dedupes_history(self):
        tmp = tempfile.mkdtemp(prefix="clip-sync-test-load-")
        d = Path(tmp)
        row = {"id": "a1", "hash": "h1", "text": "重复",
               "device": "a", "ts": "2026-12-01T00:00:00+00:00"}
        (d / "history.jsonl").write_text(
            json.dumps(row, ensure_ascii=False) + "\n" +
            json.dumps(row, ensure_ascii=False) + "\n", encoding="utf-8")
        store = srv.Store(d)
        self.assertEqual([c["text"] for c in store.history], ["重复"])

    def test_since_returns_unchanged(self):
        _, clip = self.req("POST", "/clip",
                           {"text": "轮询", "device": "ios"})
        code, body = self.req("GET", f"/clip?since={clip['hash']}")
        self.assertEqual((code, body), (200, {"changed": False}))
        code, body = self.req("GET", "/clip?since=deadbeef")
        self.assertTrue(body["changed"])

    def test_history_newest_first(self):
        self.req("POST", "/clip", {"text": "第一条", "device": "a"})
        self.req("POST", "/clip", {"text": "第二条", "device": "b"})
        code, body = self.req("GET", "/history?limit=2")
        self.assertEqual(code, 200)
        self.assertEqual([c["text"] for c in body["clips"]],
                         ["第二条", "第一条"])

    def test_bad_input(self):
        self.assertEqual(self.req("POST", "/clip", {"text": "  "})[0], 400)
        self.assertEqual(self.req("POST", "/clip", {})[0], 400)
        self.assertEqual(
            self.req("POST", "/clip", {"text": "x" * 300000})[0], 413)
        self.assertEqual(self.req("GET", "/nope")[0], 404)

    # ---- 多用户 ----

    def _request_token(self, name="测试用户"):
        code, body = self.req("POST", "/request-token",
                              {"name": name, "device": "test"}, token=None)
        self.assertEqual(code, 201, body)
        self.assertTrue(body["user_id"].startswith("u_"))
        self.assertTrue(len(body["token"]) >= 32)
        self.assertEqual(body["name"], name)
        return body

    def test_request_token_issues_working_token(self):
        grant = self._request_token()
        code, clip = self.req("POST", "/clip", {"text": "新用户第一条"},
                              token=grant["token"])
        self.assertEqual(code, 200)
        self.assertEqual(clip["text"], "新用户第一条")
        code, got = self.req("GET", "/clip", token=grant["token"])
        self.assertEqual(got["text"], "新用户第一条")

    def test_users_are_isolated(self):
        grant = self._request_token("隔离用户")
        self.req("POST", "/clip", {"text": "只属于新用户的秘密"},
                 token=grant["token"])
        # 主人看不到新用户的内容。
        _, body = self.req("GET", "/history?limit=100")
        texts = [c["text"] for c in body["clips"]]
        self.assertNotIn("只属于新用户的秘密", texts)
        # 新用户也看不到主人的历史。
        _, body = self.req("GET", "/history?limit=100",
                           token=grant["token"])
        texts = [c["text"] for c in body["clips"]]
        self.assertEqual(texts, ["只属于新用户的秘密"])

    def test_request_token_name_sanitized(self):
        code, body = self.req("POST", "/request-token",
                              {"name": "  a/b\\c  " * 10, "device": "test"},
                              token=None)
        self.assertEqual(code, 201, body)
        self.assertNotIn("/", body["name"])
        self.assertNotIn("\\", body["name"])
        self.assertLessEqual(len(body["name"]), srv.MAX_NAME)

    def test_request_token_empty_body_ok(self):
        # 不填昵称也能申请。
        code, body = self.req("POST", "/request-token", token=None)
        self.assertEqual(code, 201, body)
        self.assertEqual(body["name"], "")

    def test_rate_limit_after_five(self):
        # 独立 manager 测，避免与其他测试共用同一 IP 的额度。
        old = srv.MANAGER
        srv.MANAGER = _fresh_manager()
        try:
            for i in range(5):
                code, _ = self.req("POST", "/request-token",
                                   {"name": f"u{i}"}, token=None)
                self.assertEqual(code, 201)
            code, body = self.req("POST", "/request-token",
                                  {"name": "第六个"}, token=None)
            self.assertEqual(code, 429)
            self.assertEqual(body["error"], "too many requests")
        finally:
            srv.MANAGER = old

    def test_user_cap_enforced(self):
        # max_users=2：主人占 1 个名额，再申请 1 个就满。
        old = srv.MANAGER
        srv.MANAGER = _fresh_manager(max_users=2)
        try:
            code, _ = self.req("POST", "/request-token",
                               {"name": "第一个"}, token=None)
            self.assertEqual(code, 201)
            code, body = self.req("POST", "/request-token",
                                  {"name": "第二个"}, token=None)
            self.assertEqual(code, 429)
            self.assertEqual(body["error"], "server full")
        finally:
            srv.MANAGER = old

    def test_owner_migration_preserves_data(self):
        # 单用户时代的顶层文件，启动时挪进 users/owner/，内容不变。
        tmp = Path(tempfile.mkdtemp(prefix="clip-sync-test-mig-"))
        row = {"id": "m1", "hash": "mh1", "text": "主人旧数据",
               "device": "mac", "ts": "2026-12-01T00:00:00+00:00"}
        (tmp / "current.json").write_text(
            json.dumps(row, ensure_ascii=False), encoding="utf-8")
        (tmp / "history.jsonl").write_text(
            json.dumps(row, ensure_ascii=False) + "\n", encoding="utf-8")
        mgr = srv.StoreManager(tmp, owner_token="test-token")
        self.assertFalse((tmp / "current.json").exists())
        self.assertFalse((tmp / "history.jsonl").exists())
        self.assertEqual(
            mgr.store_for("owner").latest()["text"], "主人旧数据")
        # 再建一个 manager（模拟重启）：已迁移过，不动已有数据。
        mgr2 = srv.StoreManager(tmp, owner_token="test-token")
        self.assertEqual(
            mgr2.store_for("owner").latest()["text"], "主人旧数据")


class TestClipSyncV2(unittest.TestCase):
    """v2 端到端加密：密文写入、/migrate、迁移后 v1 写入被拒。

    独立服务器 + 独立数据目录，避免迁移标记污染 v1 测试。
    密文是测试用的假信封（服务端只校验格式，从不解密）。
    """

    @classmethod
    def setUpClass(cls):
        tmp = tempfile.mkdtemp(prefix="clip-sync-test-v2-")
        srv.MANAGER = srv.StoreManager(Path(tmp), owner_token="test-token")
        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.Handler)
        cls.port = cls.httpd.server_address[1]
        threading.Thread(target=cls.httpd.serve_forever,
                         daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def req(self, method, path, body=None, token="test-token"):
        return _req(self.port, method, path, body, token)

    @staticmethod
    def _envelope(tag, kid="kid-test-001"):
        """假 v2 信封：24 字节 nonce + 密文 + 16 字节 tag，全 base64。
        hash 用 tag 的 sha256，保证每个 tag 的指纹都不同。"""
        import base64
        import hashlib
        raw = b"\x00" * 24 + ("cipher-" + tag).encode() + b"\x00" * 16
        return {
            "v": 2,
            "cipher": base64.b64encode(raw).decode(),
            "hash": hashlib.sha256(tag.encode()).hexdigest(),
            "kid": kid,
            "device": "mac",
        }

    def test_v2_push_stores_ciphertext_only(self):
        code, clip = self.req("POST", "/clip", self._envelope("a"))
        self.assertEqual(code, 200, clip)
        self.assertEqual(clip["v"], 2)
        self.assertIn("cipher", clip)
        self.assertNotIn("text", clip)
        self.assertEqual(clip["kid"], "kid-test-001")
        self.assertTrue(clip["changed"])
        code, got = self.req("GET", "/clip")
        self.assertEqual(got["cipher"], clip["cipher"])
        self.assertNotIn("text", got)
        # since 用 HMAC 指纹比对，命中返回 unchanged。
        code, body = self.req("GET", f"/clip?since={clip['hash']}")
        self.assertEqual((code, body), (200, {"changed": False}))

    def test_v2_push_dedupes_by_fingerprint(self):
        _, c1 = self.req("POST", "/clip", self._envelope("dup"))
        _, c2 = self.req("POST", "/clip", self._envelope("dup"))
        self.assertEqual(c1["id"], c2["id"])
        self.assertFalse(c2["changed"])

    def test_v2_push_rejects_bad_envelope(self):
        bad = self._envelope("x")
        bad["cipher"] = "!!!not-base64!!!"
        self.assertEqual(self.req("POST", "/clip", bad)[0], 400)
        bad = self._envelope("x")
        bad["hash"] = "xyz"
        self.assertEqual(self.req("POST", "/clip", bad)[0], 400)
        bad = self._envelope("x")
        del bad["kid"]
        self.assertEqual(self.req("POST", "/clip", bad)[0], 400)
        bad = self._envelope("x")
        bad["v"] = 3
        self.assertEqual(self.req("POST", "/clip", bad)[0], 400)
        bad = self._envelope("x")
        bad["cipher"] = "QQEB" * 100000  # 合法 base64，超 300KB 密文上限
        self.assertEqual(self.req("POST", "/clip", bad)[0], 413)
        self.assertEqual(
            self.req("POST", "/clip", self._envelope("x"),
                     token=None)[0], 401)

    def test_v1_and_v2_mix_before_migration(self):
        # 过渡窗口：v1/v2 混存都可读写。
        self.req("POST", "/clip", {"text": "窗口期明文", "device": "a"})
        code, _ = self.req("POST", "/clip", self._envelope("mix"))
        self.assertEqual(code, 200)
        code, _ = self.req("POST", "/clip",
                           {"text": "窗口期明文2", "device": "a"})
        self.assertEqual(code, 200)

    def test_migrate_replaces_history_and_blocks_v1(self):
        # 先用独立用户测，避免污染类里其他测试的 owner 数据。
        _, grant = self.req("POST", "/request-token",
                            {"name": "迁移用户"}, token=None)
        tok = grant["token"]
        self.req("POST", "/clip", {"text": "旧明文一"}, token=tok)
        self.req("POST", "/clip", {"text": "旧明文二"}, token=tok)
        env_new = self._envelope("new")
        env_old = self._envelope("old")
        env_new["ts"] = "2026-12-04T10:00:00+00:00"
        env_old["ts"] = "2026-12-04T09:00:00+00:00"
        code, body = self.req("POST", "/migrate",
                              {"clips": [env_new, env_old]}, token=tok)
        self.assertEqual(code, 200, body)
        self.assertEqual(body["migrated"], 2)
        self.assertEqual(body["crypto_version"], 2)
        _, hist = self.req("GET", "/history?limit=100", token=tok)
        self.assertEqual(len(hist["clips"]), 2)
        for c in hist["clips"]:
            self.assertNotIn("text", c)
            self.assertEqual(c["v"], 2)
        self.assertEqual(hist["clips"][0]["hash"], env_new["hash"])
        # current 也是最新的那条密文。
        _, cur = self.req("GET", "/clip", token=tok)
        self.assertEqual(cur["hash"], env_new["hash"])
        # 迁移后 v1 明文写入被拒，v2 写入仍可。
        code, body = self.req("POST", "/clip",
                              {"text": "还想写明文"}, token=tok)
        self.assertEqual(code, 409)
        code, _ = self.req("POST", "/clip", self._envelope("after"),
                           token=tok)
        self.assertEqual(code, 200)
        # meta 落盘：重启后标记还在。
        store = srv.MANAGER.store_for(grant["user_id"])
        self.assertEqual(store.crypto_version, 2)
        self.assertEqual(store.kid, "kid-test-001")
        mgr2 = srv.StoreManager(
            srv.MANAGER.dir, owner_token="test-token")
        self.assertEqual(
            mgr2.store_for(grant["user_id"]).crypto_version, 2)

    def test_migrate_rejects_wrong_kid_and_bad_items(self):
        _, grant = self.req("POST", "/request-token",
                            {"name": "迁移冲突"}, token=None)
        tok = grant["token"]
        env = self._envelope("one")
        self.assertEqual(
            self.req("POST", "/migrate", {"clips": [env]},
                     token=tok)[0], 200)
        # 同一把密钥重迁是幂等的（重试不报错）。
        self.assertEqual(
            self.req("POST", "/migrate", {"clips": [env]},
                     token=tok)[0], 200)
        # 另一把密钥迁移被拒。
        other = self._envelope("two", kid="kid-other-002")
        code, body = self.req("POST", "/migrate", {"clips": [other]},
                              token=tok)
        self.assertEqual(code, 409)
        # 坏条目：400，且历史原样不动。
        _, before = self.req("GET", "/history?limit=100", token=tok)
        bad = self._envelope("bad")
        bad["cipher"] = "!!!not-base64!!!"
        self.assertEqual(
            self.req("POST", "/migrate", {"clips": [bad]},
                     token=tok)[0], 400)
        mixed = [self._envelope("m1"), self._envelope("m2", kid="kid-x")]
        self.assertEqual(
            self.req("POST", "/migrate", {"clips": mixed},
                     token=tok)[0], 400)
        self.assertEqual(
            self.req("POST", "/migrate", {"clips": []}, token=tok)[0],
            400)
        self.assertEqual(
            self.req("POST", "/migrate", {"clips": [env]},
                     token=None)[0], 401)
        _, after = self.req("GET", "/history?limit=100", token=tok)
        self.assertEqual(before, after)

    def test_v2_isolated_between_users(self):
        _, grant = self.req("POST", "/request-token",
                            {"name": "隔离密文"}, token=None)
        tok = grant["token"]
        env = self._envelope("secret")
        self.req("POST", "/clip", env, token=tok)
        _, body = self.req("GET", "/history?limit=100")
        hashes = [c.get("hash") for c in body["clips"]]
        self.assertNotIn(env["hash"], hashes)


if __name__ == "__main__":
    unittest.main()
