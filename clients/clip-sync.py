#!/usr/bin/env python3
"""clip-sync 客户端：Mac / 安卓 Termux 通用（文字同步，v1）。

原理：本地剪切板变了 -> 推给服务器；服务器有新内容 -> 写回本地剪切板。
防回环：只认 hash——本地 hash 与“上次同步的 hash”不同才推，拉到不同
的 hash 才写；A 推给 B，B 不会再原样推回来。

配置（按优先级）：命令行参数 > 环境变量 > ~/.config/clip-sync/config.json
  CLIP_SERVER  如 http://8.148.235.80:8899
  CLIP_TOKEN   与服务器 CLIP_TOKEN 相同
  CLIP_DEVICE  默认按后端自动取 mac / android

Mac：用 pbpaste/pbcopy（系统自带），常驻用 launchd（见 README）。
安卓：Termux 里跑，需装 termux-api（pkg install termux-api）；
  安卓 10+ 后台读剪切板受系统限制，最稳的是点 Termux 小部件手动跑
  一次，开着 Termux 时轮询也工作。
"""
import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

LOCAL_CHECK_INTERVAL = 0.5   # 本地剪切板检查间隔（秒）
SERVER_POLL_EVERY = 4        # 每 4 次本地检查拉一次服务器（约 2 秒）


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", file=sys.stderr,
          flush=True)


def sha(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


class MacBackend:
    name = "mac"

    @staticmethod
    def get():
        r = subprocess.run(["pbpaste"], capture_output=True, text=True,
                           timeout=5)
        return r.stdout if r.returncode == 0 else ""

    @staticmethod
    def set(text):
        subprocess.run(["pbcopy"], input=text, text=True, timeout=5,
                       check=True)


class TermuxBackend:
    name = "android"

    @staticmethod
    def get():
        r = subprocess.run(["termux-clipboard-get"], capture_output=True,
                           text=True, timeout=5)
        return r.stdout if r.returncode == 0 else ""

    @staticmethod
    def set(text):
        subprocess.run(["termux-clipboard-set"], input=text, text=True,
                       timeout=5, check=True)


def detect_backend():
    if shutil.which("pbpaste"):
        return MacBackend()
    if shutil.which("termux-clipboard-get"):
        return TermuxBackend()
    raise SystemExit("找不到 pbpaste（Mac）或 termux-clipboard-get"
                     "（Termux）：请在 Mac 或 Termux 里跑")


def load_config(args):
    cfg = {}
    path = Path("~/.config/clip-sync/config.json").expanduser()
    if path.exists():
        try:
            cfg = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            pass
    server = (args.server or os.environ.get("CLIP_SERVER")
              or cfg.get("server", ""))
    token = (args.token or os.environ.get("CLIP_TOKEN")
             or cfg.get("token", ""))
    device = (args.device or os.environ.get("CLIP_DEVICE")
              or cfg.get("device", ""))
    if not server or not token:
        raise SystemExit("缺配置：用 --server/--token，或写 "
                         "~/.config/clip-sync/config.json，"
                         "或设 CLIP_SERVER/CLIP_TOKEN 环境变量")
    return server.rstrip("/"), token, device


class Client:
    def __init__(self, server, token, backend, device=""):
        self.server = server
        self.token = token
        self.backend = backend
        self.device = device or backend.name
        self.last_hash = ""  # 上次同步的 hash（推过或拉过的）

    def _req(self, method, path, body=None):
        url = self.server + path
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        with urllib.request.urlopen(req, timeout=5) as r:
            raw = r.read().decode()
            return r.status, json.loads(raw) if raw else None

    def push(self, text):
        try:
            _, clip = self._req("POST", "/clip",
                                {"text": text, "device": self.device})
            self.last_hash = clip["hash"]
            log(f"推了一条（{len(text)} 字）")
        except Exception as e:  # noqa: BLE001 - 网络抖动只记日志，不退出
            log(f"推送失败：{e}")

    def poll(self):
        try:
            code, body = self._req(
                "GET", f"/clip?since={self.last_hash}")
        except urllib.error.HTTPError as e:
            if e.code == 204:
                return  # 服务器还是空的
            log(f"拉取失败 HTTP {e.code}")
            return
        except Exception as e:  # noqa: BLE001 - 网络抖动只记日志
            log(f"拉取失败：{e}")
            return
        if code == 204 or not body or not body.get("changed"):
            return
        text = body.get("text") or ""
        if not text or sha(text) == self.last_hash:
            return
        try:
            self.backend.set(text)
            self.last_hash = body["hash"]
            log(f"拉了一条（{len(text)} 字，来自 {body.get('device')}）")
        except Exception as e:  # noqa: BLE001 - 写剪切板失败只记日志
            log(f"写剪切板失败：{e}")

    def run(self):
        log(f"启动：{self.device} -> {self.server}")
        tick = 0
        while True:
            try:
                cur = self.backend.get()
            except Exception as e:  # noqa: BLE001
                log(f"读剪切板失败：{e}")
                cur = ""
            if cur and sha(cur) != self.last_hash:
                self.push(cur)
            tick += 1
            if tick >= SERVER_POLL_EVERY:
                tick = 0
                self.poll()
            time.sleep(LOCAL_CHECK_INTERVAL)


def main():
    ap = argparse.ArgumentParser(description="clip-sync 客户端")
    ap.add_argument("--server")
    ap.add_argument("--token")
    ap.add_argument("--device")
    ap.add_argument("--backend", choices=["mac", "termux"])
    args = ap.parse_args()
    if args.backend == "mac":
        backend = MacBackend()
    elif args.backend == "termux":
        backend = TermuxBackend()
    else:
        backend = detect_backend()
    server, token, device = load_config(args)
    Client(server, token, backend, device).run()


if __name__ == "__main__":
    main()
