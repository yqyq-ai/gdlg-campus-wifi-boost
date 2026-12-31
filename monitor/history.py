"""把每次轮询结果追加进本地 JSONL 历史日志。只追加，不覆写、不轮转。"""
import json
import os
import time

BASE = os.path.dirname(os.path.abspath(__file__))
LOG_DIR = os.path.join(BASE, "logs")
LOG_PATH = os.path.join(LOG_DIR, "history.jsonl")

_CODE = {"ok": "G", "escort": "E", "bad": "R", "unknown": "?", "gray": "-"}


def append(state, now=None):
    now = time.time() if now is None else now
    ts = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now))
    os.makedirs(LOG_DIR, exist_ok=True)

    rows = []
    if not state.get("ok"):
        rows.append({"t": ts, "error": state.get("error")})
    else:
        for l in state["lines"]:
            rows.append({
                "t": ts,
                "dev": l["dev"],
                "acct": l["acct"],
                "ip": l["ip"],
                "layers": "".join(_CODE.get(s, "?") for s in l["display"]),
                "ping": l["ping"],
                "auth": l["auth_code"],
                "checkp": l["checkp"],
                "in_ecmp": int(bool(l["in_ecmp"])),
                "excluded": int(bool(l["excluded"])),
                "wall": l["wall"]["group"],
            })

    with open(LOG_PATH, "a", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    return len(rows)


def recent(n_polls=60, nbytes=512 * 1024):
    """读日志尾部，返回最近 n_polls 次轮询的时间与每条线的五层状态串。"""
    if not os.path.exists(LOG_PATH):
        return {"times": [], "devices": {}}
    with open(LOG_PATH, "rb") as f:
        f.seek(0, os.SEEK_END)
        size = f.tell()
        f.seek(max(0, size - nbytes))
        data = f.read()
    lines = data.split(b"\n")
    if size > nbytes:
        lines = lines[1:]

    rows = []
    for raw in lines:
        raw = raw.strip()
        if not raw:
            continue
        try:
            r = json.loads(raw)
        except ValueError:
            continue
        t, dev = r.get("t"), r.get("dev")
        if t and dev and "layers" in r:
            rows.append((t, dev, r["layers"]))

    times, seen = [], set()
    for t, _, _ in rows:
        if t not in seen:
            seen.add(t)
            times.append(t)
    keep = times[-n_polls:]
    index = {t: i for i, t in enumerate(keep)}

    devices = {}
    for t, dev, layers in rows:
        i = index.get(t)
        if i is not None:
            devices.setdefault(dev, [None] * len(keep))[i] = layers
    return {"times": keep, "devices": devices}
