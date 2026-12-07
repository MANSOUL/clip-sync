"""clip-sync 服务端测试（标准库 unittest）。

起真服务器（临时端口 + 临时数据目录 + 测试 token），测协议：
鉴权、推拉往返、去重、since 轮询、历史、非法输入、空态，
以及多用户：token 隔离、自动发 token、限速、人数上限、主人数据迁移。
"""
import base64
import hashlib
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


class TestPrivacyPhase3(unittest.TestCase):
    """阶段 3 隐私闭环：多设备 Token、吊销/轮换、清空、注销、30 天保留、
    审计日志、写操作限速。

    独立服务器 + 独立数据目录；类内共享一个 manager（/request-token
    限速放宽到 100/小时，写操作限速放宽到 1000/小时，免得测试之间
    互相挤占额度——限速本身由单独的测试用小额度 manager 覆盖）。
    """

    @classmethod
    def setUpClass(cls):
        tmp = tempfile.mkdtemp(prefix="clip-sync-test-p3-")
        srv.MANAGER = srv.StoreManager(
            Path(tmp), owner_token="test-token",
            rate_limit=100, mutation_rate_limit=1000)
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

    def _request_token(self, name="隐私用户", device="phone"):
        code, body = self.req("POST", "/request-token",
                              {"name": name, "device": device}, token=None)
        self.assertEqual(code, 201, body)
        self.assertTrue(body["user_id"].startswith("u_"))
        self.assertTrue(len(body["token"]) >= 32)
        self.assertEqual(body["name"], name)
        self.assertTrue(body.get("device_id", "").startswith("dev_"))
        return body

    def _device_token(self, token, device="mac"):
        code, body = self.req("POST", "/token/device",
                              {"device": device}, token=token)
        self.assertEqual(code, 201, body)
        self.assertTrue(body["token"] != token)
        self.assertTrue(body["device_id"].startswith("dev_"))
        return body

    def test_devices_lists_devices_and_marks_current(self):
        grant = self._request_token("设备列表", device="phone")
        tok1 = grant["token"]
        dev = self._device_token(tok1, device="mac")
        tok2 = dev["token"]
        code, body = self.req("GET", "/devices", token=tok1)
        self.assertEqual(code, 200)
        devices = body["devices"]
        self.assertEqual(len(devices), 2)
        mine = [d for d in devices if d["is_current"]]
        self.assertEqual(len(mine), 1)
        self.assertEqual(mine[0]["device"], "phone")
        self.assertEqual({d["device"] for d in devices}, {"phone", "mac"})
        # 设备列表里绝不能出现 token 本身。
        dumped = json.dumps(body)
        self.assertNotIn(tok1, dumped)
        self.assertNotIn(tok2, dumped)
        # 另一台设备看自己是本机。
        code, body = self.req("GET", "/devices", token=tok2)
        mine = [d for d in body["devices"] if d["is_current"]]
        self.assertEqual(len(mine), 1)
        self.assertEqual(mine[0]["device"], "mac")
        self.assertEqual(self.req("GET", "/devices", token=None)[0], 401)

    def test_device_token_shares_the_same_user(self):
        grant = self._request_token("同用户", device="phone")
        tok1 = grant["token"]
        dev = self._device_token(tok1, device="mac")
        tok2 = dev["token"]
        self.req("POST", "/clip", {"text": "设备二写的"}, token=tok2)
        _, got = self.req("GET", "/clip", token=tok1)
        self.assertEqual(got["text"], "设备二写的")
        # 别的用户看不到。
        other = self._request_token("别人", device="win")
        _, body = self.req("GET", "/history?limit=100",
                           token=other["token"])
        self.assertEqual(body["clips"], [])

    def test_revoke_kills_only_that_device(self):
        grant = self._request_token("吊销", device="phone")
        tok1 = grant["token"]
        dev = self._device_token(tok1, device="mac")
        tok2, dev2 = dev["token"], dev["device_id"]
        # 不存在的设备 -> 404；自己的当前设备 -> 400；不鉴权 -> 401。
        self.assertEqual(self.req(
            "POST", "/token/revoke", {"device_id": "dev_nope"},
            token=tok1)[0], 404)
        _, body = self.req("GET", "/devices", token=tok1)
        mine = [d for d in body["devices"] if d["is_current"]][0]
        self.assertEqual(self.req(
            "POST", "/token/revoke", {"device_id": mine["device_id"]},
            token=tok1)[0], 400)
        self.assertEqual(self.req(
            "POST", "/token/revoke", {"device_id": dev2},
            token=None)[0], 401)
        # 吊销第二台：它立刻 401，第一台不受影响。
        code, body = self.req("POST", "/token/revoke",
                              {"device_id": dev2}, token=tok1)
        self.assertEqual(code, 200, body)
        self.assertEqual(body["revoked"], dev2)
        self.assertEqual(self.req("GET", "/me", token=tok2)[0], 401)
        self.assertEqual(self.req("GET", "/me", token=tok1)[0], 200)
        # 再吊一次 -> 404。
        self.assertEqual(self.req(
            "POST", "/token/revoke", {"device_id": dev2},
            token=tok1)[0], 404)

    def test_rotate_invalidates_old_token(self):
        grant = self._request_token("轮换", device="phone")
        tok1 = grant["token"]
        code, body = self.req("POST", "/token/rotate", {}, token=tok1)
        self.assertEqual(code, 200, body)
        tok2 = body["token"]
        self.assertNotEqual(tok2, tok1)
        self.assertEqual(body["device_id"], grant["device_id"])
        self.assertEqual(self.req("GET", "/me", token=tok1)[0], 401)
        code, body = self.req("GET", "/me", token=tok2)
        self.assertEqual(code, 200)
        self.assertEqual(body["user_id"], grant["user_id"])
        # 再轮换一次：新 token 继续可用。
        code, body = self.req("POST", "/token/rotate", {}, token=tok2)
        self.assertEqual(code, 200, body)
        self.assertEqual(self.req("GET", "/me", token=tok2)[0], 401)
        self.assertEqual(self.req("GET", "/me", token=body["token"])[0],
                         200)
        self.assertEqual(
            self.req("POST", "/token/rotate", {}, token=None)[0], 401)

    def test_clear_history_empties_and_counts(self):
        grant = self._request_token("清空", device="phone")
        tok = grant["token"]
        for text in ("一", "二", "三"):
            self.req("POST", "/clip", {"text": text}, token=tok)
        code, body = self.req("DELETE", "/history", token=tok)
        self.assertEqual(code, 200, body)
        self.assertEqual(body["deleted"], 3)
        self.assertEqual(self.req("GET", "/clip", token=tok)[0], 204)
        _, hist = self.req("GET", "/history?limit=100", token=tok)
        self.assertEqual(hist["clips"], [])
        code, body = self.req("DELETE", "/history", token=tok)
        self.assertEqual(body["deleted"], 0)
        self.assertEqual(self.req("DELETE", "/history", token=None)[0],
                         401)
        # 清空不动迁移标记：v2 用户清空后仍拒绝 v1 写入。
        env = TestClipSyncV2._envelope("clr")
        self.req("POST", "/clip", env, token=tok)
        code, body = self.req("POST", "/migrate",
                              {"clips": [env]}, token=tok)
        self.assertEqual(code, 200, body)
        self.req("DELETE", "/history", token=tok)
        self.assertEqual(self.req(
            "POST", "/clip", {"text": "还想写明文"}, token=tok)[0], 409)

    def test_delete_account_removes_everything(self):
        grant = self._request_token("注销我", device="phone")
        tok = grant["token"]
        uid = grant["user_id"]
        self.req("POST", "/clip", {"text": "待删"}, token=tok)
        # 昵称不对：400，数据原样不动。
        self.assertEqual(self.req(
            "DELETE", "/account", {"name": "不对"}, token=tok)[0], 400)
        self.assertEqual(self.req("GET", "/clip", token=tok)[0], 200)
        # 昵称对上：200，数据目录与注册记录全消失。
        code, body = self.req("DELETE", "/account",
                              {"name": "注销我"}, token=tok)
        self.assertEqual(code, 200, body)
        self.assertEqual(body["deleted"], uid)
        self.assertFalse((srv.MANAGER.dir / "users" / uid).exists())
        self.assertNotIn(uid, srv.MANAGER.registry.user_ids())
        self.assertEqual(self.req("GET", "/me", token=tok)[0], 401)
        self.assertEqual(self.req(
            "DELETE", "/account", {"name": "注销我"}, token=tok)[0], 401)

    def test_delete_account_accepts_user_id_as_confirmation(self):
        # 未设昵称的账号：填 user_id 也能确认注销。
        grant = self._request_token("", device="phone")
        tok = grant["token"]
        code, body = self.req("DELETE", "/account",
                              {"name": grant["user_id"]}, token=tok)
        self.assertEqual(code, 200, body)
        self.assertEqual(body["deleted"], grant["user_id"])

    def test_retention_drops_items_older_than_30_days(self):
        from datetime import datetime, timedelta, timezone
        tmp = Path(tempfile.mkdtemp(prefix="clip-sync-test-ttl-"))
        old_ts = (datetime.now(timezone.utc)
                  - timedelta(days=40)).isoformat(timespec="seconds")
        fresh_ts = (datetime.now(timezone.utc)
                    - timedelta(days=2)).isoformat(timespec="seconds")
        rows = [
            {"id": "old1", "hash": "h-old", "text": "old text",
             "device": "a", "ts": old_ts},
            {"id": "new1", "hash": "h-new", "text": "fresh text",
             "device": "a", "ts": fresh_ts},
        ]
        (tmp / "history.jsonl").write_text(
            "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows),
            encoding="utf-8")
        (tmp / "current.json").write_text(
            json.dumps(rows[0], ensure_ascii=False), encoding="utf-8")
        store = srv.Store(tmp)
        self.assertEqual(len(store.history), 2)  # 加载时不过期
        store.push("brand new", "a")  # 写入时顺手清掉过期的
        texts = [c["text"] for c in store.history]
        self.assertNotIn("old text", texts)
        self.assertIn("fresh text", texts)
        self.assertIn("brand new", texts)
        # current 本来是那条过期旧记录：退到剩下最新的一条。
        self.assertEqual(store.latest()["text"], "brand new")

    def test_retention_keeps_unparseable_timestamps(self):
        tmp = Path(tempfile.mkdtemp(prefix="clip-sync-test-ttl2-"))
        row = {"id": "u1", "hash": "h-u", "text": "怪时间",
               "device": "a", "ts": "not-a-date"}
        (tmp / "history.jsonl").write_text(
            json.dumps(row, ensure_ascii=False) + "\n", encoding="utf-8")
        (tmp / "current.json").write_text(
            json.dumps(row, ensure_ascii=False), encoding="utf-8")
        store = srv.Store(tmp)
        store.push("new one", "a")
        texts = [c["text"] for c in store.history]
        self.assertIn("怪时间", texts)

    def test_audit_log_records_writes_without_content(self):
        grant = self._request_token("审计", device="phone")
        tok1 = grant["token"]
        uid = grant["user_id"]
        dev = self._device_token(tok1, device="mac")
        self.req("POST", "/token/revoke",
                 {"device_id": dev["device_id"]}, token=tok1)
        code, body = self.req("POST", "/token/rotate", {}, token=tok1)
        tok1 = body["token"]
        self.req("POST", "/clip", {"text": "审计内容绝不能进日志"},
                 token=tok1)
        self.req("DELETE", "/history", token=tok1)
        self.req("DELETE", "/account", {"name": "审计"}, token=tok1)
        audit = srv.MANAGER.dir / "audit.jsonl"
        self.assertTrue(audit.exists())
        lines = [json.loads(x) for x in
                 audit.read_text(encoding="utf-8").splitlines()
                 if x.strip()]
        actions = [x["action"] for x in lines
                   if x["user_id"] == uid]
        self.assertEqual(actions, [
            "token_device_issued", "token_revoke", "token_rotate",
            "history_clear", "account_delete"])
        dumped = audit.read_text(encoding="utf-8")
        self.assertNotIn("审计内容绝不能进日志", dumped)
        self.assertNotIn("cipher", dumped)

    def test_mutation_rate_limit(self):
        old = srv.MANAGER
        srv.MANAGER = _fresh_manager(mutation_rate_limit=2)
        try:
            tok = "test-token"
            for _ in range(2):
                code, body = self.req("POST", "/token/rotate", {},
                                      token=tok)
                self.assertEqual(code, 200, body)
                tok = body["token"]
            code, body = self.req("POST", "/token/rotate", {}, token=tok)
            self.assertEqual(code, 429)
        finally:
            srv.MANAGER = old

    def test_owner_token_no_resurrection(self):
        # 主人轮换 Token 后重启：旧的 env token 不复活，新 token
        # 继续可用（阶段 3 注册表改动的核心回归）。
        old = srv.MANAGER
        tmp = tempfile.mkdtemp(prefix="clip-sync-test-owner-rot-")
        try:
            srv.MANAGER = srv.StoreManager(Path(tmp),
                                           owner_token="test-token")
            code, body = self.req("POST", "/token/rotate", {})
            self.assertEqual(code, 200, body)
            new_token = body["token"]
            self.assertNotEqual(new_token, "test-token")
            # 模拟重启：同一数据目录再建一个 manager。
            srv.MANAGER = srv.StoreManager(Path(tmp),
                                           owner_token="test-token")
            self.assertEqual(
                self.req("GET", "/me", token="test-token")[0], 401)
            code, body = self.req("GET", "/me", token=new_token)
            self.assertEqual(code, 200)
            self.assertEqual(body["user_id"], "owner")
        finally:
            srv.MANAGER = old


class TestImageSync(unittest.TestCase):
    """阶段 5 图片同步：v2 密文图片上传、blob 独立存储、缩略图引用、
    图片单独计数（最近 20 张）、30 天过期、清空/注销删 blob、
    图片单独限速。

    独立服务器 + 独立数据目录；类内共享一个 manager（限速放宽，
    限速本身由单独的测试用小额度 manager 覆盖）。
    """

    @classmethod
    def setUpClass(cls):
        tmp = tempfile.mkdtemp(prefix="clip-sync-test-img-")
        srv.MANAGER = srv.StoreManager(
            Path(tmp), owner_token="test-token",
            rate_limit=100, mutation_rate_limit=1000,
            image_rate_limit=1000)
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

    def _request_token(self, name="图片用户", device="mac"):
        code, body = self.req("POST", "/request-token",
                              {"name": name, "device": device}, token=None)
        self.assertEqual(code, 201, body)
        return body

    def _image(self, n, fmt="png", kid="abcd1234abcd1234",
               with_thumb=True):
        """造一条假图片密文：信封 = base64(24 字节 nonce‖图片字节‖
        16 字节 tag)，服务端不解密，所以内容用固定模式代替；hash
        是图片字节的 sha256（格式与客户端 HMAC 指纹相同，都是
        64 位 hex，服务端只当它是不透明的去重键）。"""
        raw = b"FAKEIMG-%d-" % n + bytes(range(256)) * 4
        env = b"\x00" * 24 + raw + b"\x00" * 16
        payload = {
            "v": 2,
            "cipher": base64.b64encode(env).decode(),
            "hash": hashlib.sha256(raw).hexdigest(),
            "kid": kid,
            "device": "mac",
            "format": fmt,
            "width": 800, "height": 600, "size": len(raw),
        }
        if with_thumb:
            tenv = b"\x00" * 24 + b"THUMB%d" % n + b"\x00" * 16
            payload["thumb"] = base64.b64encode(tenv).decode()
        return payload, raw

    def _push_image(self, token, n, **kw):
        payload, raw = self._image(n, **kw)
        code, body = self.req("POST", "/clip/image", payload, token=token)
        self.assertEqual(code, 200, body)
        return body, payload, raw

    def _blob_path(self, user_id, fingerprint):
        return (srv.MANAGER.dir / "users" / user_id / "blobs"
                / fingerprint)

    def test_image_roundtrip_stores_ciphertext_only(self):
        grant = self._request_token("图片往返")
        tok = grant["token"]
        body, payload, raw = self._push_image(tok, 1)
        self.assertEqual(body["kind"], "image")
        self.assertEqual(body["format"], "png")
        self.assertEqual(body["width"], 800)
        self.assertEqual(body["size"], len(raw))
        self.assertEqual(body["hash"], payload["hash"])
        self.assertTrue(body["changed"])
        # 历史条目与当前条目里都没有完整密文，只有引用与缩略图。
        self.assertNotIn("cipher", body)
        self.assertEqual(body["thumb"], payload["thumb"])
        code, clip = self.req("GET", "/clip", token=tok)
        self.assertEqual(code, 200)
        self.assertEqual(clip["kind"], "image")
        self.assertNotIn("cipher", clip)
        self.assertNotIn("text", clip)
        code, hist = self.req("GET", "/history?limit=20", token=tok)
        self.assertEqual(code, 200)
        self.assertEqual(len(hist["clips"]), 1)
        self.assertNotIn("cipher", hist["clips"][0])
        # 任何一处响应里都不能出现图片原始字节。
        for dumped in (json.dumps(clip), json.dumps(hist),
                       json.dumps(body)):
            self.assertNotIn(raw.decode("latin1"), dumped)
        # blob 文件在磁盘上，内容就是推上去的密文。
        blob = self._blob_path(grant["user_id"], payload["hash"])
        self.assertTrue(blob.exists())
        self.assertEqual(blob.read_text(encoding="utf-8"),
                         payload["cipher"])
        # GET /blob 取回的密文一字不差。
        code, got = self.req("GET", "/blob/" + payload["hash"], token=tok)
        self.assertEqual(code, 200, got)
        self.assertEqual(got["cipher"], payload["cipher"])
        self.assertEqual(got["format"], "png")
        self.assertEqual(got["size"], len(raw))

    def test_image_dedupes_by_fingerprint(self):
        grant = self._request_token("图片去重")
        tok = grant["token"]
        body1, payload, _ = self._push_image(tok, 2)
        body2, _, _ = self._push_image(tok, 2)
        self.assertFalse(body2["changed"])
        self.assertEqual(body2["hash"], body1["hash"])
        _, hist = self.req("GET", "/history?limit=20", token=tok)
        self.assertEqual(len(hist["clips"]), 1)
        blobs = list((srv.MANAGER.dir / "users" / grant["user_id"]
                      / "blobs").iterdir())
        self.assertEqual(len(blobs), 1)

    def test_image_rejects_bad_input(self):
        grant = self._request_token("图片非法输入")
        tok = grant["token"]
        payload, _ = self._image(3)
        # 格式不在白名单。
        bad = dict(payload, format="gif")
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 400)
        # hash 不是 64 位 hex。
        bad = dict(payload, hash="xyz")
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 400)
        # kid 为空。
        bad = dict(payload, kid="")
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 400)
        # 尺寸与信封长度对不上（size 谎报）。
        bad = dict(payload, size=payload["size"] + 1)
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 400)
        # 尺寸超 5MB。
        bad = dict(payload, size=srv.MAX_IMAGE_BYTES + 1)
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 400)
        # 密文超 7MB。
        bad = dict(payload, cipher="A" * (srv.MAX_IMAGE_CIPHER + 4))
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 413)
        # 缩略图超限。
        bad = dict(payload, thumb="A" * (srv.MAX_THUMB_CIPHER + 4))
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 413)
        # 宽高缺失 / 布尔值（JSON true 是 int 的子类，必须拒）。
        bad = dict(payload)
        del bad["width"]
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 400)
        bad = dict(payload, width=True)
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 400)
        # 不鉴权 401；v 字段不对 400。
        self.assertEqual(
            self.req("POST", "/clip/image", payload, token=None)[0], 401)
        bad = dict(payload, v=3)
        self.assertEqual(
            self.req("POST", "/clip/image", bad, token=tok)[0], 400)

    def test_mixed_history_and_images_endpoint(self):
        grant = self._request_token("图文混排")
        tok = grant["token"]
        self.req("POST", "/clip", {"text": "先来一行字"}, token=tok)
        self._push_image(tok, 4)
        self.req("POST", "/clip", {"text": "再来一行字"}, token=tok)
        _, hist = self.req("GET", "/history?limit=20", token=tok)
        self.assertEqual(len(hist["clips"]), 3)
        kinds = [c.get("kind", "text") for c in hist["clips"]]
        self.assertEqual(kinds, ["text", "image", "text"])
        # /images 只返回图片条目。
        _, imgs = self.req("GET", "/images?limit=20", token=tok)
        self.assertEqual(len(imgs["clips"]), 1)
        self.assertEqual(imgs["clips"][0]["kind"], "image")
        # 当前条目是最后那行字；再推一张图，当前就变成图片。
        _, clip = self.req("GET", "/clip", token=tok)
        self.assertEqual(clip.get("kind", "text"), "text")
        self._push_image(tok, 5)
        _, clip = self.req("GET", "/clip", token=tok)
        self.assertEqual(clip["kind"], "image")

    def test_image_cap_keeps_latest_20_and_deletes_blobs(self):
        grant = self._request_token("图片上限")
        tok = grant["token"]
        uid = grant["user_id"]
        first_hash = None
        for n in range(21):
            _, payload, _ = self._push_image(tok, 100 + n)
            if n == 0:
                first_hash = payload["hash"]
        _, imgs = self.req("GET", "/images?limit=20", token=tok)
        self.assertEqual(len(imgs["clips"]), 20)
        hashes = {c["hash"] for c in imgs["clips"]}
        self.assertNotIn(first_hash, hashes)
        # 最旧那张的 blob 文件已从磁盘删掉，最新的还在。
        self.assertFalse(self._blob_path(uid, first_hash).exists())
        _, last = self.req("GET", "/images?limit=1", token=tok)
        self.assertTrue(
            self._blob_path(uid, last["clips"][0]["hash"]).exists())
        # 文字历史不受图片上限影响。
        self.req("POST", "/clip", {"text": "上限之后的字"}, token=tok)
        _, hist = self.req("GET", "/history?limit=100", token=tok)
        self.assertIn("上限之后的字",
                      [c.get("text") for c in hist["clips"]])

    def test_image_expiry_purges_blob(self):
        from datetime import datetime, timedelta, timezone
        tmp = Path(tempfile.mkdtemp(prefix="clip-sync-test-imgttl-"))
        old_ts = (datetime.now(timezone.utc)
                  - timedelta(days=40)).isoformat(timespec="seconds")
        payload, raw = self._image(6)
        entry = {"id": "img-old", "hash": payload["hash"],
                 "kind": "image", "format": "png", "width": 800,
                 "height": 600, "size": len(raw),
                 "thumb": payload["thumb"], "kid": payload["kid"],
                 "v": 2, "device": "mac", "ts": old_ts}
        (tmp / "history.jsonl").write_text(
            json.dumps(entry, ensure_ascii=False) + "\n",
            encoding="utf-8")
        (tmp / "current.json").write_text(
            json.dumps(entry, ensure_ascii=False), encoding="utf-8")
        blobs = tmp / "blobs"
        blobs.mkdir(parents=True, exist_ok=True)
        (blobs / payload["hash"]).write_text(
            payload["cipher"], encoding="utf-8")
        store = srv.Store(tmp)
        self.assertEqual(len(store.history), 1)  # 加载时不过期
        self.assertTrue((blobs / payload["hash"]).exists())
        store.push("brand new", "a")  # 写入时顺手清掉过期的图片
        kinds = [c.get("kind", "text") for c in store.history]
        self.assertNotIn("image", kinds)
        self.assertEqual([c["text"] for c in store.history
                          if c.get("kind", "text") == "text"],
                         ["brand new"])
        self.assertEqual(store.latest()["text"], "brand new")
        self.assertFalse((blobs / payload["hash"]).exists())

    def test_clear_history_deletes_blobs(self):
        grant = self._request_token("清空删图")
        tok = grant["token"]
        _, payload, _ = self._push_image(tok, 7)
        self.assertTrue(
            self._blob_path(grant["user_id"], payload["hash"]).exists())
        code, body = self.req("DELETE", "/history", token=tok)
        self.assertEqual(code, 200, body)
        self.assertEqual(body["deleted"], 1)
        self.assertFalse(
            self._blob_path(grant["user_id"], payload["hash"]).exists())
        self.assertEqual(
            self.req("GET", "/blob/" + payload["hash"], token=tok)[0],
            404)

    def test_delete_account_deletes_blobs(self):
        grant = self._request_token("注销删图")
        tok = grant["token"]
        self._push_image(tok, 8)
        code, body = self.req("DELETE", "/account",
                              {"name": "注销删图"}, token=tok)
        self.assertEqual(code, 200, body)
        self.assertFalse(
            (srv.MANAGER.dir / "users" / grant["user_id"]).exists())

    def test_blob_isolation_and_errors(self):
        grant = self._request_token("blob 隔离")
        tok = grant["token"]
        _, payload, _ = self._push_image(tok, 9)
        other = self._request_token("别人看不到图")
        # 别人的 token 取我的 blob：404（不泄露存在性）。
        self.assertEqual(
            self.req("GET", "/blob/" + payload["hash"],
                     token=other["token"])[0], 404)
        # 不存在的 hash：404；hash 格式不对：400；不鉴权：401。
        unknown = "0" * 64
        self.assertEqual(
            self.req("GET", "/blob/" + unknown, token=tok)[0], 404)
        self.assertEqual(
            self.req("GET", "/blob/not-a-hash", token=tok)[0], 400)
        self.assertEqual(
            self.req("GET", "/blob/" + payload["hash"],
                     token=None)[0], 401)

    def test_image_rate_limit(self):
        old = srv.MANAGER
        srv.MANAGER = _fresh_manager(image_rate_limit=2)
        try:
            tok = "test-token"
            for n in range(2):
                payload, _ = self._image(200 + n)
                code, body = self.req("POST", "/clip/image", payload,
                                      token=tok)
                self.assertEqual(code, 200, body)
            payload, _ = self._image(202)
            code, _ = self.req("POST", "/clip/image", payload, token=tok)
            self.assertEqual(code, 429)
        finally:
            srv.MANAGER = old

    def test_migrate_preserves_images_with_same_kid(self):
        grant = self._request_token("迁移保图")
        tok = grant["token"]
        kid = "abcd1234abcd1234"
        _, payload, _ = self._push_image(tok, 10, kid=kid)
        # 先推一行 v1 文字，再用同一把密钥迁移：图片留着，文字换成密文。
        self.req("POST", "/clip", {"text": "待迁移的文字"}, token=tok)
        clips = [{
            "cipher": payload["cipher"],  # 内容不重要，格式对就行
            "hash": "e" * 64, "kid": kid,
            "device": "mac", "ts": "2026-12-04T00:00:00+00:00",
        }]
        code, body = self.req("POST", "/migrate", {"clips": clips},
                              token=tok)
        self.assertEqual(code, 200, body)
        self.assertEqual(body["migrated"], 1)
        _, imgs = self.req("GET", "/images?limit=20", token=tok)
        self.assertEqual(len(imgs["clips"]), 1)
        self.assertEqual(imgs["clips"][0]["hash"], payload["hash"])
        self.assertTrue(
            self._blob_path(grant["user_id"], payload["hash"]).exists())
        # 另一把密钥的图片已在库里时，迁移直接 409。
        grant2 = self._request_token("迁移撞密钥")
        tok2 = grant2["token"]
        self._push_image(tok2, 11, kid="1111111111111111")
        clips2 = [{
            "cipher": payload["cipher"], "hash": "f" * 64,
            "kid": "2222222222222222",
            "device": "mac", "ts": "2026-12-04T00:00:00+00:00",
        }]
        code, _ = self.req("POST", "/migrate", {"clips": clips2},
                           token=tok2)
        self.assertEqual(code, 409)


class TestStaticWeb(unittest.TestCase):
    """Flutter Web shell served at / from the same origin as the API."""

    @classmethod
    def setUpClass(cls):
        tmp = tempfile.mkdtemp(prefix="clip-sync-test-")
        srv.MANAGER = srv.StoreManager(Path(tmp), owner_token="test-token")
        cls.web = Path(tempfile.mkdtemp(prefix="clip-sync-web-"))
        (cls.web / "index.html").write_text(
            "<html><title>ClipPup</title></html>", encoding="utf-8")
        (cls.web / "main.dart.js").write_text(
            "x" * 20000, encoding="utf-8")
        (cls.web / "canvaskit").mkdir()
        (cls.web / "canvaskit" / "canvaskit.wasm").write_bytes(
            b"\x00asm" + b"\x00" * 20000)
        (cls.web / "manifest.json").write_text("{}", encoding="utf-8")
        cls._old_web_dir = srv.WEB_DIR
        srv.WEB_DIR = cls.web
        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.Handler)
        cls.port = cls.httpd.server_address[1]
        threading.Thread(target=cls.httpd.serve_forever,
                         daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        srv.WEB_DIR = cls._old_web_dir

    def raw(self, path, headers=None, method="GET"):
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}{path}", method=method)
        for k, v in (headers or {}).items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=5) as r:
                return r.status, dict(r.headers), r.read()
        except urllib.error.HTTPError as e:
            return e.code, dict(e.headers), e.read()

    def test_root_serves_index_without_auth(self):
        code, headers, body = self.raw("/")
        self.assertEqual(code, 200)
        self.assertIn("text/html", headers["Content-Type"])
        self.assertIn(b"ClipPup", body)
        self.assertEqual(headers.get("Cache-Control"), "no-cache")

    def test_js_and_wasm_mime_and_gzip(self):
        code, headers, body = self.raw(
            "/main.dart.js", {"Accept-Encoding": "gzip"})
        self.assertEqual(code, 200)
        self.assertIn("text/javascript", headers["Content-Type"])
        self.assertEqual(headers.get("Content-Encoding"), "gzip")
        self.assertLess(len(body), 20000)
        code, headers, _ = self.raw("/canvaskit/canvaskit.wasm")
        self.assertEqual(code, 200)
        self.assertEqual(headers["Content-Type"], "application/wasm")

    def test_spa_fallback_and_missing_file_404(self):
        code, _, body = self.raw("/some/app/route")
        self.assertEqual(code, 200)
        self.assertIn(b"ClipPup", body)
        code, _, _ = self.raw("/nope.js")
        self.assertEqual(code, 404)

    def test_traversal_never_escapes_web_dir(self):
        code, _, body = self.raw("/../server.py")
        self.assertNotIn(b"StoreManager", body)
        code, _, body = self.raw("/%2e%2e/%2e%2e/etc/passwd")
        self.assertNotIn(b"root:", body)

    def test_api_routes_still_win_and_still_need_auth(self):
        code, _, _ = self.raw("/clip")
        self.assertEqual(code, 401)
        code, _, body = self.raw("/health")
        self.assertEqual((code, json.loads(body)), (200, {"ok": True}))
        code, _, _ = self.raw("/history")
        self.assertEqual(code, 401)

    def test_head_static(self):
        code, headers, body = self.raw("/", method="HEAD")
        self.assertEqual(code, 200)
        self.assertEqual(body, b"")
        self.assertGreater(int(headers["Content-Length"]), 0)
