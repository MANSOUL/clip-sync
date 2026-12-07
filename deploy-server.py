#!/usr/bin/env python3
"""Deploy clip-sync to 8.148.235.80 and rebuild the container.

Uploads server.py, the Dockerfile, and the Flutter Web build
(app/build/web -> ./web in the image, served at / same-origin).
Build the web client first:  cd app && flutter build web --release

Usage: ~/workspace/tools/sshvenv/bin/python ~/workspace/clip-sync/deploy-server.py
Reads the token from ~/workspace/clip-sync/.token (for the live check only).
"""
import sys
import tarfile
import tempfile
from pathlib import Path

sys.path.insert(0, "/home/hatch/workspace/tools")
import paramiko  # noqa: E402

HOST = "8.148.235.80"
LOCAL = Path("/home/hatch/workspace/clip-sync/server.py")
DOCKERFILE = Path("/home/hatch/workspace/clip-sync/Dockerfile")
WEB_BUILD = Path("/home/hatch/workspace/clip-sync/app/build/web")
REMOTE_DIR = "/opt/clip-sync"
TOKEN = Path("/home/hatch/workspace/clip-sync/.token").read_text().strip()


def run(ssh, cmd):
    print(f"$ {cmd}")
    _, out, err = ssh.exec_command(cmd)
    rc = out.channel.recv_exit_status()
    o, e = out.read().decode(), err.read().decode()
    if o:
        print(o, end="")
    if e:
        print(e, end="", file=sys.stderr)
    if rc != 0:
        raise SystemExit(f"command failed ({rc}): {cmd}")
    return o


def _web_tarball() -> Path:
    if not (WEB_BUILD / "index.html").exists():
        raise SystemExit(
            "app/build/web missing — run: cd app && flutter build web --release")
    fd, name = tempfile.mkstemp(suffix="-clip-web.tar.gz")
    with tarfile.open(name, "w:gz") as tar:
        tar.add(WEB_BUILD, arcname="web")
    return Path(name)


def main():
    key = paramiko.Ed25519Key.from_private_key_file(
        "/home/hatch/.ssh/id_ed25519")
    ssh = paramiko.SSHClient()
    ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    ssh.connect(HOST, username="root", pkey=key, timeout=30)
    try:
        tarball = _web_tarball()
        sftp = ssh.open_sftp()
        sftp.put(str(LOCAL), f"{REMOTE_DIR}/server.py")
        sftp.put(str(DOCKERFILE), f"{REMOTE_DIR}/Dockerfile")
        sftp.put(str(tarball), f"{REMOTE_DIR}/web.tar.gz")
        sftp.close()
        tarball.unlink(missing_ok=True)
        print("server.py + Dockerfile + web build uploaded")
        run(ssh, f"cd {REMOTE_DIR} && rm -rf web && tar xzf web.tar.gz "
                 f"&& rm web.tar.gz && ls web | head -5")
        run(ssh, f"cd {REMOTE_DIR} && docker compose up -d --build")
        run(ssh, "sleep 2; curl -s http://127.0.0.1:8899/health; echo")
        run(ssh, "curl -s -o /dev/null -w 'GET / -> %{http_code} %{content_type}\\n' "
                 "http://127.0.0.1:8899/; "
                 "curl -s -o /dev/null -w 'GET /main.dart.js -> %{http_code} %{content_type}\\n' "
                 "-H 'Accept-Encoding: gzip' http://127.0.0.1:8899/main.dart.js; "
                 "curl -s -o /dev/null -w 'GET /clip no auth -> %{http_code}\\n' "
                 "http://127.0.0.1:8899/clip")
        # Live check: owner's token still works, then a throwaway token
        # proves isolation (its clips must stay invisible to the owner).
        script = (
            "T=$(cat /opt/clip-sync/.env | sed -n 's/^CLIP_TOKEN=//p' | tr -d ' \\r\\n'); "
            "echo 'owner history lines:'; "
            "curl -s http://127.0.0.1:8899/history?limit=100 -H \"Authorization: Bearer $T\" "
            "| python3 -c \"import json,sys; print(len(json.load(sys.stdin)['clips']))\"; "
            "NT=$(curl -s -X POST http://127.0.0.1:8899/request-token "
            "-H 'Content-Type: application/json' -d '{\"name\": \"deploy-check\", \"device\": \"verify\"}' "
            "| python3 -c \"import json,sys; print(json.load(sys.stdin)['token'])\"); "
            "curl -s -X POST http://127.0.0.1:8899/clip -H \"Authorization: Bearer $NT\" "
            "-H 'Content-Type: application/json' -d '{\"text\": \"去重验证A\", \"device\": \"verify\"}' > /dev/null; "
            "curl -s -X POST http://127.0.0.1:8899/clip -H \"Authorization: Bearer $NT\" "
            "-H 'Content-Type: application/json' -d '{\"text\": \"去重验证B\", \"device\": \"verify\"}' > /dev/null; "
            "curl -s -X POST http://127.0.0.1:8899/clip -H \"Authorization: Bearer $NT\" "
            "-H 'Content-Type: application/json' -d '{\"text\": \"去重验证A\", \"device\": \"verify\"}' > /dev/null; "
            "echo 'throwaway history:'; "
            "curl -s http://127.0.0.1:8899/history?limit=100 -H \"Authorization: Bearer $NT\" "
            "| python3 -c \"import json,sys; ts=[c['text'] for c in json.load(sys.stdin)['clips']]; "
            "print('A count:', ts.count('去重验证A'), '| first 3:', ts[:3])\"; "
            "echo 'owner history after (must not contain the test clips):'; "
            "curl -s http://127.0.0.1:8899/history?limit=100 -H \"Authorization: Bearer $T\" "
            "| python3 -c \"import json,sys; ts=[c['text'] for c in json.load(sys.stdin)['clips']]; "
            "print('A in owner history:', '去重验证A' in ts)\""
        )
        run(ssh, script)
    finally:
        ssh.close()
    print("deploy OK")


if __name__ == "__main__":
    main()
