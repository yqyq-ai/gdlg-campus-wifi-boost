"""从路由器拉取 /root/mon.sh 的输出并解析成结构化数据。"""
import subprocess

import config

FETCH_TIMEOUT = 90


def fetch(timeout=FETCH_TIMEOUT):
    """用受限只读密钥跑一次 /root/mon.sh。"""
    cfg = config.load()
    cmd = [
        cfg["ssh_bin"], "-T", "-i", cfg["mon_key"],
        "-o", "BatchMode=yes",
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=yes",
        "-o", "UserKnownHostsFile=" + cfg["known_hosts"],
        "-o", "ConnectTimeout=10",
        cfg["host"],
    ]
    kw = {}
    if hasattr(subprocess, "CREATE_NO_WINDOW"):
        kw["creationflags"] = subprocess.CREATE_NO_WINDOW
    p = subprocess.run(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
        **kw,
    )
    out = p.stdout.decode("utf-8", "replace").replace("\x00", " ")
    err = p.stderr.decode("utf-8", "replace").strip()
    if p.returncode != 0:
        raise RuntimeError("ssh 退出码 %d：%s" % (p.returncode, err or "无 stderr"))
    return out


def parse(text):
    """把 mon.sh 的输出拆成 (标量字典, 原始块字典)。"""
    scalars = {}
    blocks = {}
    cur = None
    for line in text.splitlines():
        if line.startswith("BEGIN "):
            cur = line[6:].strip()
            blocks[cur] = []
        elif line.startswith("END "):
            cur = None
        elif cur is not None:
            blocks[cur].append(line)
        elif "=" in line:
            key, value = line.split("=", 1)
            scalars[key] = value
    return scalars, {k: "\n".join(v) for k, v in blocks.items()}
