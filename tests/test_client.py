"""clip-sync 客户端测试（标准库 unittest）。

用假的 pbpaste/pbcopy（读写一个临时文件）冒充 Mac 剪切板，起真服务器，
验证客户端整条回路：本地变了就推、服务器变了就拉回本地并写剪切板。
"""
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
os.environ["CLIP_TOKEN"] = "test-token"

import server as srv

CLIENT = Path(__file__).resolve().parents[1] / "clients" / "clip-sync.py"


def _req(port, method, path, body=None):
    url = f"http://127.0.0.1:{port}{path}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer test-token")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=5) as r:
        raw = r.read().decode()
        return r.status, json.loads(raw) if raw else None


class TestClientLoop(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.mkdtemp(prefix="clip-sync-client-test-")
        cls.clipfile = Path(tmp) / "clipboard.txt"
        cls.clipfile.write_text("from-mac", encoding="utf-8")
        bindir = Path(tmp) / "bin"
        bindir.mkdir()
        (bindir / "pbpaste").write_text(
            f"#!/bin/sh\ncat {cls.clipfile}\n", encoding="utf-8")
        (bindir / "pbcopy").write_text(
            f"#!/bin/sh\ncat > {cls.clipfile}\n", encoding="utf-8")
        (bindir / "pbpaste").chmod(0o755)
        (bindir / "pbcopy").chmod(0o755)
        cls.bindir = bindir
        srv.MANAGER = srv.StoreManager(Path(tmp) / "data",
                                       owner_token="test-token")
        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), srv.Handler)
        cls.port = cls.httpd.server_address[1]
        threading.Thread(target=cls.httpd.serve_forever,
                         daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def test_push_then_pull(self):
        env = dict(os.environ)
        env["PATH"] = f"{self.bindir}:{env['PATH']}"
        env["CLIP_SERVER"] = f"http://127.0.0.1:{self.port}"
        env["CLIP_TOKEN"] = "test-token"
        proc = subprocess.Popen(
            [sys.executable, str(CLIENT)], env=env,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            # 第一阶段：客户端应把本地剪切板推上服务器。
            deadline = time.time() + 8
            got = None
            while time.time() < deadline:
                _, got = _req(self.port, "GET", "/clip")
                if got and got.get("text") == "from-mac":
                    break
                time.sleep(0.3)
            self.assertEqual(got["text"], "from-mac")
            # 第二阶段：另一端推一条新的，客户端应拉回并写本地剪切板。
            _req(self.port, "POST", "/clip",
                 {"text": "from-phone", "device": "android"})
            deadline = time.time() + 8
            while time.time() < deadline:
                if self.clipfile.read_text(encoding="utf-8") == "from-phone":
                    break
                time.sleep(0.3)
            self.assertEqual(
                self.clipfile.read_text(encoding="utf-8"), "from-phone")
            # 第三阶段：回环检查——本地被写回后，客户端不应再原样推一次
            # （推了也是同一 hash，服务器 id 不变；这里只确认进程还活着）。
            self.assertIsNone(proc.poll())
        finally:
            proc.terminate()
            proc.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
