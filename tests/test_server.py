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


if __name__ == "__main__":
    unittest.main()
