"""加载 PC 端监控配置（优先 config.json，不存在则使用跨用户默认路径）。"""
import json
import os
import shutil

BASE = os.path.dirname(os.path.abspath(__file__))
CONF_PATH = os.path.join(BASE, "config.json")


def _expand(p, default_rel=None):
    if not p and default_rel:
        return os.path.join(BASE, default_rel)
    p = os.path.expanduser(p)
    if not os.path.isabs(p):
        p = os.path.normpath(os.path.join(BASE, p))
    return p


def load():
    raw = {}
    if os.path.isfile(CONF_PATH):
        try:
            with open(CONF_PATH, encoding="utf-8") as f:
                raw = json.load(f)
        except Exception:
            raw = {}

    default_ssh = r"C:\Windows\System32\OpenSSH\ssh.exe" if os.name == "nt" else (shutil.which("ssh") or "ssh")
    ssh_bin = raw.get("ssh_bin") or default_ssh
    if ssh_bin == "ssh":
        ssh_bin = default_ssh if os.path.isfile(default_ssh) else (shutil.which("ssh") or "ssh")

    return {
        "host": raw.get("host") or "root@192.168.1.1",
        "port": int(raw.get("port") or 18765),
        "poll_interval": int(raw.get("poll_interval") or 30),
        "mon_key": _expand(raw.get("mon_key") or "~/.ssh/mon_ed25519"),
        "pool_key": _expand(raw.get("pool_key") or "~/.ssh/pool_ed25519"),
        "known_hosts": _expand(raw.get("known_hosts") or "./known_hosts_mon"),
        "ssh_bin": ssh_bin,
    }
