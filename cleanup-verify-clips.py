#!/usr/bin/env python3
"""Remove the two '去重验证' test clips from the live server and restore
the previous current clip, then restart the container so it reloads.

Aborts without touching anything if current is no longer my test entry
(i.e. the user pushed something new in the meantime).
"""
import sys

sys.path.insert(0, "/home/hatch/workspace/tools")
import paramiko  # noqa: E402

HOST = "8.148.235.80"

FIX = r"""
docker exec clip-sync python3 - <<'EOF'
import json
from pathlib import Path
d = Path("/data/users/owner")  # 多用户之后主人的数据在这里
cur = json.loads((d / "current.json").read_text())
hist = [json.loads(l) for l in (d / "history.jsonl").read_text().splitlines() if l.strip()]
print("current before:", cur["text"])
assert cur["text"] == "去重验证A", "current changed, abort"
keep = [c for c in hist if c["text"] not in ("去重验证A", "去重验证B")]
new_cur = keep[0]
(d / "history.jsonl").write_text("".join(json.dumps(c, ensure_ascii=False) + "\n" for c in keep))
(d / "current.json").write_text(json.dumps(new_cur, ensure_ascii=False))
print("restored current to:", new_cur["text"], "| history entries:", len(keep))
EOF
"""

VERIFY = (
    "cd /opt/clip-sync && docker compose restart clip-sync && sleep 2 && "
    "curl -s http://127.0.0.1:8899/health; echo; "
    "T=$(sed -n 's/^CLIP_TOKEN=//p' /opt/clip-sync/.env | tr -d ' \\r\\n'); "
    "curl -s http://127.0.0.1:8899/clip -H \"Authorization: Bearer $T\"; echo; "
    "curl -s 'http://127.0.0.1:8899/history?limit=3' -H \"Authorization: Bearer $T\"; echo"
)


def run(ssh, cmd):
    print(f"$ {cmd[:120]}...")
    _, out, err = ssh.exec_command(cmd)
    rc = out.channel.recv_exit_status()
    o, e = out.read().decode(), err.read().decode()
    if o:
        print(o, end="")
    if e:
        print(e, end="", file=sys.stderr)
    if rc != 0:
        raise SystemExit(f"command failed ({rc})")
    return o


def main():
    key = paramiko.Ed25519Key.from_private_key_file(
        "/home/hatch/.ssh/id_ed25519")
    ssh = paramiko.SSHClient()
    ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    ssh.connect(HOST, username="root", pkey=key, timeout=30)
    try:
        run(ssh, FIX)
        run(ssh, VERIFY)
    finally:
        ssh.close()
    print("cleanup OK")


if __name__ == "__main__":
    main()
