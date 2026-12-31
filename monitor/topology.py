"""把 mon.sh 的解析结果推导成拓扑树与五层健康状态。

拓扑全部自动推导：线路集合来自 devsacct，墙口来自父链 + VLAN id + 交换机端口表。
设备名、墙口名、账号字母一律不写死。
"""
import json
import re
import time

HEAD = re.compile(r"^\d+:\s+(\S+):\s+<([^>]*)>(.*)$")
STATE = re.compile(r"\bstate\s+(\S+)")
KIND = re.compile(r"^\s*(macvlan|vlan|bridge|veth|tun|tap)\b")
VLAN_ID = re.compile(r"vlan protocol 802\.1Q id (\d+)")
ETHER = re.compile(r"link/ether (\S+)")
INET = re.compile(r"^\s*inet (\d+\.\d+\.\d+\.\d+)")
PORT_HEAD = re.compile(r"^Port (\d+):")
VLAN_HEAD = re.compile(r"^VLAN (\d+):")
LINK_LINE = re.compile(r"^link: port:(\d+) link:(\S+)(?:\s+speed:(\S+))?")
PVID = re.compile(r"^pvid: (\d+)")
ENABLE_VLAN = re.compile(r"^enable_vlan: (\d+)")
VID = re.compile(r"^vid: (\d+)")
PORTS = re.compile(r"^ports: (.*)$")
MIB = re.compile(r"^(RxCRC|RxDrop|TxDrop|RxAlignErr|RxFragment|RxOverSize|RxJabber)\s*:\s*(\d+)$")
ROUTE_DEV = re.compile(r"dev\s+(\S+)")

LAYER_NAMES = ["物理", "接口", "网关", "认证", "路由"]
VIRTUAL_KINDS = {"macvlan", "veth", "bridge", "tun", "tap"}


def _parse_switch(text):
    ports, vlans = {}, {}
    enable_vlan = None
    cur_port = cur_vlan = None
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            continue
        m = ENABLE_VLAN.match(line)
        if m:
            enable_vlan = int(m.group(1))
            continue
        m = PORT_HEAD.match(line)
        if m:
            cur_port, cur_vlan = int(m.group(1)), None
            ports.setdefault(cur_port, {"n": cur_port, "link": None, "speed": None,
                                        "pvid": None, "mib": {}})
            continue
        m = VLAN_HEAD.match(line)
        if m:
            cur_vlan, cur_port = int(m.group(1)), None
            vlans.setdefault(cur_vlan, {"vid": cur_vlan, "ports": []})
            continue
        if cur_port is not None:
            m = PVID.match(line)
            if m:
                ports[cur_port]["pvid"] = int(m.group(1))
                continue
            m = MIB.match(line)
            if m:
                ports[cur_port]["mib"][m.group(1)] = int(m.group(2))
                continue
            m = LINK_LINE.match(line)
            if m:
                ports[cur_port]["link"] = m.group(2)
                ports[cur_port]["speed"] = m.group(3)
                continue
        if cur_vlan is not None:
            m = VID.match(line)
            if m:
                vlans[cur_vlan]["vid"] = int(m.group(1))
                continue
            m = PORTS.match(line)
            if m:
                items = []
                for tok in m.group(1).split():
                    tagged = tok.endswith("t")
                    num = tok[:-1] if tagged else tok
                    if num.isdigit():
                        items.append((int(num), tagged))
                vlans[cur_vlan]["ports"] = items
    return enable_vlan, ports, vlans


def _parse_links(text):
    links, cur = {}, None
    for raw in text.splitlines():
        m = HEAD.match(raw)
        if m:
            head = m.group(1)
            name, _, parent = head.partition("@")
            if parent in ("NONE", ""):
                parent = None
            st = STATE.search(m.group(3))
            cur = name
            links[name] = {
                "name": name,
                "parent": parent,
                "flags": [f for f in m.group(2).split(",") if f],
                "state": st.group(1) if st else None,
                "vlan_id": None,
                "mac": None,
                "kind": None,
            }
            continue
        if cur is None:
            continue
        line = raw.strip()
        m = KIND.match(raw)
        if m:
            links[cur]["kind"] = m.group(1)
        m = VLAN_ID.search(line)
        if m:
            links[cur]["vlan_id"] = int(m.group(1))
            continue
        m = ETHER.search(line)
        if m:
            links[cur]["mac"] = m.group(1)
    return links


def _parse_ip4(text):
    addrs, cur = {}, None
    for raw in text.splitlines():
        m = HEAD.match(raw)
        if m:
            cur = m.group(1).partition("@")[0]
            continue
        m = INET.match(raw)
        if m and cur:
            addrs.setdefault(cur, []).append(m.group(1))
    return addrs


def _parse_route(text):
    devs, count = [], 0
    for raw in text.splitlines():
        if "nexthop" in raw:
            count += 1
            m = ROUTE_DEV.search(raw)
            if m:
                devs.append(m.group(1))
    if count == 0:
        m = ROUTE_DEV.search(text)
        if m:
            devs, count = [m.group(1)], 1
    return devs, count


def _resolve_wall(dev, links, vlans, cpu_ports):
    """沿父链上溯找第一个带 VLAN id 的设备，再查该 VLAN 的非 CPU 物理口。"""
    if dev not in links:
        return {"kind": "unknown", "reason": "设备不在 ip -d link 输出里"}
    chain, d = [], dev
    while d is not None and d in links and len(chain) < 16:
        chain.append(d)
        d = links[d]["parent"]
    for name in chain:
        vid = links[name]["vlan_id"]
        if vid is None:
            continue
        vlan = vlans.get(vid)
        if vlan is None:
            return {"kind": "unknown", "reason": "VLAN %d 不在交换机里" % vid}
        wall = [n for n, tagged in vlan["ports"] if not tagged and n not in cpu_ports]
        if len(wall) == 1:
            return {"kind": "port", "port": wall[0], "vlan": vid, "via": name}
        if not wall:
            return {"kind": "unknown", "reason": "VLAN %d 里没有可用物理口" % vid}
        return {"kind": "ambiguous", "ports": sorted(wall), "vlan": vid, "via": name}
    root = chain[-1]
    if links[root]["parent"] is None and links[root]["vlan_id"] is None:
        return {"kind": "physwan", "dev": root}
    return {"kind": "unknown", "reason": "父链走不通"}


def _layer_display(layers):
    """坏在第几层：第一个坏层标红，其后的层标灰。"""
    out = list(layers)
    for i, s in enumerate(layers):
        if s == "bad":
            for j in range(i + 1, len(out)):
                out[j] = "gray"
            break
    return out


def build(scalars, blocks, labels=None, prev=None, now=None):
    labels = labels or {}
    port_labels = labels.get("ports", {})
    phys_wan_label = labels.get("phys_wan", "墙口①（物理 WAN）")
    now = time.time() if now is None else now

    pairs = []
    for line in blocks.get("devsacct", "").splitlines():
        line = line.strip()
        if not line:
            continue
        dev, _, acct = line.partition(":")
        dev = dev.strip()
        if dev:
            pairs.append((dev, acct.strip()))
    if not pairs:
        return {
            "ok": False,
            "error": "线路清单读取失败（devsacct 返回空）",
            "ts": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now)),
            "ts_epoch": now,
            "lines": [],
            "tree": [],
            "summary": {"total": 0, "online": 0, "escort": 0, "bad": 0, "unknown": 0, "ecmp": 0},
            "switch": {"known": False, "ports": []},
            "router": {},
            "escort": None,
            "bond": None,
        }

    netlist = set(blocks.get("netlist", "").split())
    sw_text = blocks.get("switch", "")
    switch_known = bool(sw_text.strip())
    if switch_known:
        enable_vlan, ports, vlans = _parse_switch(sw_text)
    else:
        enable_vlan, ports, vlans = None, {}, {}
    links = _parse_links(blocks.get("links", ""))
    addrs = _parse_ip4(blocks.get("ip4", ""))
    route_devs, nexthop_count = _parse_route(blocks.get("route", ""))
    excluded = {l.strip() for l in blocks.get("exclude", "").splitlines() if l.strip()}
    checkp = {}
    for line in blocks.get("checkp", "").splitlines():
        parts = line.split()
        if len(parts) == 2:
            checkp[parts[1]] = parts[0]

    pool_raw = blocks.get("pool", "").strip()
    pool = None
    if pool_raw:
        try:
            pool = json.loads(pool_raw)
        except Exception:
            pool = None

    escort_raw = blocks.get("escort", "").strip()
    escort = None
    if escort_raw:
        try:
            escort = json.loads(escort_raw)
        except Exception:
            escort = None
    escort_dev = escort.get("dev") if (isinstance(escort, dict) and escort.get("active")) else None

    bond_raw = blocks.get("bond", "").strip()
    bond = None
    if bond_raw:
        try:
            bond = json.loads(bond_raw)
        except Exception:
            bond = None

    pool_by_dev = {}
    if isinstance(pool, dict):
        for a in pool.get("accounts") or []:
            dv = a.get("dev")
            if a.get("status") == "active" and dv and dv != "-":
                pool_by_dev[dv] = a

    cpu_ports = set()
    for v in vlans.values():
        for num, tagged in v["ports"]:
            if tagged:
                cpu_ports.add(num)

    dev_scalars = {}
    for k, v in scalars.items():
        if k.startswith("dev."):
            base, field = k.rsplit(".", 1)
            dev_scalars.setdefault(base[4:], {})[field] = v

    walls = {dev: _resolve_wall(dev, links, vlans, cpu_ports) for dev, _ in pairs}
    physwan_devs = {w["dev"] for w in walls.values() if w["kind"] == "physwan"}
    single_physwan = len(physwan_devs) == 1

    prev_lines = {}
    prev_epoch = None
    if prev and prev.get("ok"):
        prev_epoch = prev.get("ts_epoch")
        for l in prev.get("lines", []):
            prev_lines[l["dev"]] = l

    lines_out = []
    line_devs = {d for d, _ in pairs}
    for dev, acct in pairs:
        ds = dev_scalars.get(dev, {})
        info = links.get(dev)
        exists = dev in netlist
        ip = (addrs.get(dev) or [None])[0]
        wall = walls[dev]
        kind = info["kind"] if info else None
        parent = info["parent"] if info else None
        virtual = bool(kind in VIRTUAL_KINDS or (parent and parent in line_devs))

        if wall["kind"] == "port":
            p = wall["port"]
            wall_out = {
                "kind": "port", "port": p, "group": "port%d" % p,
                "label": port_labels.get(str(p), "port%d" % p),
                "note": "VLAN %d" % wall["vlan"],
            }
        elif wall["kind"] == "physwan":
            if single_physwan:
                wall_out = {"kind": "physwan", "port": None, "group": "physwan",
                            "label": phys_wan_label, "note": "约定，非推导结果"}
            else:
                wall_out = {"kind": "physwan", "port": None, "group": "physwan-" + dev,
                            "label": "物理 WAN（%s）· 墙口未知" % dev, "note": "多个物理 WAN 口，无法推导"}
        elif wall["kind"] == "ambiguous":
            wall_out = {"kind": "ambiguous", "port": None, "group": "ambiguous-" + dev,
                        "label": "墙口待定（port %s）" % "/".join(str(x) for x in wall["ports"]),
                        "note": wall["reason"] if "reason" in wall else "VLAN %d 有多个物理口" % wall["vlan"]}
        else:
            wall_out = {"kind": "unknown", "port": None, "group": "unknown",
                        "label": "未知墙口", "note": wall.get("reason", "")}

        layers, detail = [], []

        # 第 1 层 物理
        if not switch_known:
            layers.append("unknown")
            detail.append("交换机状态未知（swconfig 无输出）")
        elif wall["kind"] == "port":
            p = wall["port"]
            pinfo = ports.get(p)
            if pinfo is None or pinfo["link"] is None:
                layers.append("unknown")
                detail.append("port%d 状态未知" % p)
            elif pinfo["link"] == "up":
                layers.append("ok")
                detail.append("port%d link:up %s" % (p, pinfo["speed"] or ""))
            else:
                layers.append("bad")
                detail.append("port%d link:down" % p)
        elif info is None:
            layers.append("unknown")
            detail.append("设备不存在，无载波信息")
        else:
            reason = {
                "physwan": "物理 WAN 口无对应交换机端口，改用设备载波判定",
                "ambiguous": "墙口待定，改用设备载波判定",
                "unknown": "墙口未知，改用设备载波判定",
            }.get(wall["kind"], "改用设备载波判定")
            if "LOWER_UP" in info["flags"]:
                layers.append("ok")
                detail.append("设备载波 LOWER_UP（%s）" % reason)
            else:
                layers.append("bad")
                detail.append("设备载波未就绪（%s）" % reason)

        # 第 2 层 接口
        if not exists:
            layers.append("bad")
            detail.append("设备不存在（/sys/class/net 里没有）")
        elif not ip:
            layers.append("bad")
            detail.append("无 IPv4 地址")
        else:
            layers.append("ok")
            detail.append("IPv4 %s" % ip)

        # 第 3 层 网关
        gw = ds.get("gw", "")
        ping = ds.get("ping", "skip")
        if ping == "ok":
            layers.append("ok")
            detail.append("ping %s 通" % gw)
        elif ping == "fail":
            layers.append("bad")
            detail.append("ping %s 不通" % gw)
        else:
            layers.append("unknown")
            detail.append("无网关，未测")

        # 第 4 层 认证
        auth_raw = ds.get("auth", "skip")
        auth_code, auth_ms = None, None
        if auth_raw and auth_raw != "skip":
            parts = auth_raw.split()
            if parts and parts[0].isdigit():
                auth_code = int(parts[0])
            if len(parts) > 1:
                try:
                    auth_ms = round(float(parts[1]) * 1000, 1)
                except ValueError:
                    auth_ms = None
        if auth_raw == "skip" or auth_code is None:
            layers.append("unknown")
            detail.append("未测")
        elif auth_code == 200:
            layers.append("ok")
            detail.append("HTTP 200%s" % (" · %.0fms" % auth_ms if auth_ms is not None else ""))
        else:
            layers.append("bad")
            detail.append("HTTP %03d" % auth_code)

        # 第 5 层 路由
        in_ecmp = dev in route_devs
        is_excluded = dev in excluded
        is_escorted = bool(escort_dev and dev == escort_dev)
        if is_escorted and is_excluded and not in_ecmp:
            layers.append("escort")
            detail.append("🎮 游戏护航独占（主力 PC 专享，已移出全屋 ECMP）")
        elif in_ecmp and not is_excluded:
            layers.append("ok")
            detail.append("在默认路由 nexthop 中")
        elif in_ecmp and is_excluded:
            layers.append("bad")
            detail.append("在 nexthop 中但已被排除")
        else:
            layers.append("bad")
            detail.append("不在默认路由 nexthop 里")

        display = _layer_display(layers)
        if any(s == "bad" for s in layers):
            line_state = "bad"
        elif any(s == "unknown" for s in layers):
            line_state = "unknown"
        elif any(s == "escort" for s in layers):
            line_state = "escort"
        else:
            line_state = "online"

        def _num(name):
            v = ds.get(name, "")
            return int(v) if v.isdigit() else None

        rx, tx = _num("rx_bytes"), _num("tx_bytes")
        rate = None
        pl = prev_lines.get(dev)
        if pl and prev_epoch and now - prev_epoch > 0.5 and rx is not None and tx is not None:
            prx, ptx = pl.get("rx_bytes"), pl.get("tx_bytes")
            if prx is not None and ptx is not None and rx >= prx and tx >= ptx:
                dt = now - prev_epoch
                rate = {"rx_bps": int((rx - prx) * 8 / dt), "tx_bps": int((tx - ptx) * 8 / dt)}

        pa = pool_by_dev.get(dev)
        acct_val = acct or ds.get("acct", "")
        is_pool = bool(pa) or (acct_val not in ("A", "B", ""))

        lines_out.append({
            "dev": dev, "acct": acct_val, "exists": exists,
            "ip": ip, "mac": info["mac"] if info else None, "gw": gw,
            "wall": wall_out,
            "layers": layers, "display": display, "detail": detail,
            "state": line_state,
            "virtual": virtual, "kind": kind, "parent": parent,
            "ping": ping, "auth_code": auth_code, "auth_ms": auth_ms,
            "in_ecmp": in_ecmp, "excluded": is_excluded, "escorted": is_escorted,
            "checkp": checkp.get(dev),
            "is_pool": is_pool, "pool_acct": pa,
            "rx_bytes": rx, "tx_bytes": tx,
            "rx_errors": _num("rx_errors"), "tx_errors": _num("tx_errors"),
            "rx_dropped": _num("rx_dropped"), "tx_dropped": _num("tx_dropped"),
            "rate": rate,
        })

    groups = {}
    for l in lines_out:
        groups.setdefault(l["wall"]["group"], []).append(l)
    order = {"physwan": (0, 0)}
    tree = []
    for gkey, items in groups.items():
        w = items[0]["wall"]
        if gkey == "physwan":
            sk = (0, 0)
        elif w["kind"] == "port":
            sk = (1, w["port"])
        else:
            sk = (2, 0)
        tree.append({"key": gkey, "label": w["label"], "note": w["note"],
                     "port": w["port"], "kind": w["kind"],
                     "lines": [i["dev"] for i in items], "sort": sk})
    tree.sort(key=lambda g: g["sort"])
    for g in tree:
        g.pop("sort")

    uptime_raw = blocks.get("uptime", "").split()
    uptime_sec = int(float(uptime_raw[0])) if uptime_raw else None
    guard_pid = scalars.get("guard.pid", "")
    guard_alive = bool(blocks.get("guard.cmdline", "").strip())

    summary = {
        "total": len(lines_out),
        "online": sum(1 for l in lines_out if l["state"] in ("online", "escort")),
        "escort": sum(1 for l in lines_out if l["state"] == "escort"),
        "bad": sum(1 for l in lines_out if l["state"] == "bad"),
        "unknown": sum(1 for l in lines_out if l["state"] == "unknown"),
        "ecmp": nexthop_count,
    }

    port_list = []
    for n in sorted(ports):
        p = ports[n]
        port_list.append({
            "n": n, "link": p["link"], "speed": p["speed"], "pvid": p["pvid"],
            "mib": p["mib"],
            "label": port_labels.get(str(n), ""),
            "used": any(l["wall"]["port"] == n for l in lines_out),
            "cpu": n in cpu_ports,
        })

    return {
        "ok": True,
        "error": None,
        "ts": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now)),
        "ts_epoch": now,
        "router": {"uptime_sec": uptime_sec, "guard_pid": guard_pid, "guard_alive": guard_alive},
        "switch": {"known": switch_known, "enable_vlan": enable_vlan, "ports": port_list},
        "lines": lines_out,
        "tree": tree,
        "summary": summary,
        "ecmp_devs": route_devs,
        "pool": pool,
        "escort": escort,
        "bond": bond,
    }
