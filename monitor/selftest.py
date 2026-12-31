"""4.4 加线适配性自测：用假数据在 PC 端验证，不碰路由器。

跑法：python selftest.py
"""
import json
import os
import sys

import collect
import topology

BASE = os.path.dirname(os.path.abspath(__file__))


def switch_block(port_links, vlans):
    out = ["Global attributes:", "\tenable_vlan: 1"]
    for n in sorted(port_links):
        pvid, link, speed = port_links[n]
        out.append("Port %d:" % n)
        out.append("\tmib: Port %d MIB counters" % n)
        out.append("TxByte     : 1")
        out.append("\tpvid: %d" % pvid)
        if link == "up":
            out.append("\tlink: port:%d link:up speed:%s full-duplex" % (n, speed))
        else:
            out.append("\tlink: port:%d link:down" % n)
    for vid in sorted(vlans):
        out.append("VLAN %d:" % vid)
        out.append("\tvid: %d" % vid)
        out.append("\tports: %s" % vlans[vid])
    return out


def make_mon(lines, port_links, vlans, *, netlist=None, route=None,
             exclude=(), devsacct=None):
    """按规格拼一份假的 mon.sh 输出。lines 里每项是 dict。"""
    out = ["ver=1"]
    out += ["BEGIN uptime", "123456.78 234567.89", "END uptime"]

    out.append("BEGIN netlist")
    out += (netlist if netlist is not None else [l["dev"] for l in lines])
    out.append("END netlist")

    out.append("BEGIN switch")
    out += switch_block(port_links, vlans)
    out.append("END switch")

    out.append("BEGIN links")
    for i, l in enumerate(lines, 1):
        if l.get("no_link"):
            continue
        head = l["dev"] + ("@" + l["parent"] if l.get("parent") else "")
        out.append("%d: %s: <%s> mtu 1500 qdisc noqueue state %s mode DEFAULT group default qlen 1000"
                   % (i, head, l.get("flags", "BROADCAST,MULTICAST,UP,LOWER_UP"), l.get("state", "UP")))
        if l.get("mac"):
            out.append("    link/ether %s brd ff:ff:ff:ff:ff:ff promiscuity 0 minmtu 68 maxmtu 1500" % l["mac"])
        if l.get("vlan_id"):
            out.append("    vlan protocol 802.1Q id %d <REORDER_HDR> addrgenmode eui64" % l["vlan_id"])
        if l.get("kind") == "macvlan":
            out.append("    macvlan mode bridge addrgenmode eui64")
    out.append("END links")

    out.append("BEGIN ip4")
    for i, l in enumerate(lines, 1):
        if not l.get("ip"):
            continue
        head = l["dev"] + ("@" + l["parent"] if l.get("parent") else "")
        out.append("%d: %s: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP group default qlen 1000"
                   % (i, head))
        out.append("    inet %s/22 brd 10.10.3.255 scope global %s" % (l["ip"], l["dev"]))
    out.append("END ip4")

    out.append("BEGIN route")
    out += ["\tnexthop via 10.10.0.1 dev %s weight 1" % d
            for d in (route if route is not None else [l["dev"] for l in lines])]
    out.append("END route")

    out.append("BEGIN exclude")
    out += list(exclude)
    out.append("END exclude")

    out += ["guard.pid=18705", "BEGIN guard.cmdline", "/bin/sh /etc/raas-guard.sh ", "END guard.cmdline"]

    out.append("BEGIN checkp")
    out += ["OK %s" % l["dev"] for l in lines if not l.get("no_link")]
    out.append("END checkp")

    out.append("BEGIN devsacct")
    src = devsacct if devsacct is not None else lines
    out += ["%s:%s" % (l["dev"], l["acct"]) for l in src]
    out.append("END devsacct")

    for l in lines:
        d = l["dev"]
        out.append("dev.%s.acct=%s" % (d, l["acct"]))
        out.append("dev.%s.gw=%s" % (d, l.get("gw", "10.10.0.1")))
        out.append("dev.%s.ping=%s" % (d, l.get("ping", "ok")))
        out.append("dev.%s.auth=%s" % (d, l.get("auth", "200 0.150000")))
        for k, v in (("rx_bytes", 1000), ("tx_bytes", 2000), ("rx_errors", 0),
                     ("tx_errors", 0), ("rx_dropped", 0), ("tx_dropped", 0)):
            out.append("dev.%s.%s=%s" % (d, k, v))
    return "\n".join(out) + "\n"


def run(text, labels):
    sc, bl = collect.parse(text)
    return topology.build(sc, bl, labels)


def base_ports(extra_up=()):
    ports = {
        0: (2, "up", "1000baseT"),
        1: (3, "up", "1000baseT"),
        2: (4, "up", "1000baseT"),
        3: (1, "up", "1000baseT"),
        4: (0, "down", None),
        5: (2, "up", "2500baseT"),
        6: (1, "up", "2500baseT"),
    }
    for n in extra_up:
        pvid, _, _ = ports[n]
        ports[n] = (pvid, "up", "1000baseT")
    return ports


BASE_VLANS = {1: "3 6", 2: "0 5", 3: "1 6t", 4: "2 6t"}


def line(dev, acct, ip, *, parent=None, vlan_id=None, kind=None, mac=None):
    return {"dev": dev, "acct": acct, "ip": ip, "parent": parent,
            "vlan_id": vlan_id, "kind": kind, "mac": mac}


def main():
    labels = json.load(open(os.path.join(BASE, "labels.example.json"), encoding="utf-8"))
    results = []

    def check(name, cond, extra=""):
        results.append((name, bool(cond), extra))

    # ---- 1. 七条线，含 eth1c / eth0.5 / 账号 D / E ----
    vlans = dict(BASE_VLANS)
    vlans[5] = "4 6t"
    lines = [
        line("eth1", "A", "10.10.1.37", mac="02:00:00:00:01:01"),
        line("eth1b", "B", "10.10.1.59", parent="eth1", kind="macvlan", mac="02:00:00:00:01:02"),
        line("eth1c", "D", "10.10.1.60", parent="eth1", kind="macvlan", mac="02:00:00:00:01:03"),
        line("eth0.3", "A", "10.10.1.28", parent="eth0", vlan_id=3, mac="02:00:00:00:02:01"),
        line("eth0.3b", "B", "10.10.1.84", parent="eth0.3", kind="macvlan", mac="02:00:00:00:02:02"),
        line("eth0.4", "C", "10.10.1.68", parent="eth0", vlan_id=4, mac="02:00:00:00:03:01"),
        line("eth0.5", "E", "10.10.1.70", parent="eth0", vlan_id=5, mac="02:00:00:00:03:02"),
    ]
    st = run(make_mon(lines, base_ports(extra_up=(4,)), vlans), labels)
    check("1 七条线：ok", st["ok"])
    check("1 七条线：7 个节点", len(st["lines"]) == 7, "实际 %d" % len(st["lines"]))
    groups = {g["key"]: sorted(g["lines"]) for g in st["tree"]}
    check("1 七条线：墙口分组", groups == {
        "physwan": ["eth1", "eth1b", "eth1c"],
        "port1": ["eth0.3", "eth0.3b"],
        "port2": ["eth0.4"],
        "port4": ["eth0.5"],
    }, json.dumps(groups, ensure_ascii=False))
    accts = sorted({l["acct"] for l in st["lines"]})
    check("1 七条线：账号 A/B/C/D/E", accts == ["A", "B", "C", "D", "E"], str(accts))
    check("1 七条线：全部在线", st["summary"]["online"] == 7, json.dumps(st["summary"]))

    # ---- 2. 编号跳号（VLAN 9 / 20，设备名带数字也不参与推导）----
    vlans = dict(BASE_VLANS)
    vlans[9] = "1 6t"
    vlans[20] = "2 6t"
    lines = [
        line("eth0.20", "B", "10.10.1.90", parent="eth0", vlan_id=20),
        line("eth1", "A", "10.10.1.37"),
        line("eth0.9", "C", "10.10.1.91", parent="eth0", vlan_id=9),
    ]
    st = run(make_mon(lines, base_ports(), vlans), labels)
    groups = {g["key"]: sorted(g["lines"]) for g in st["tree"]}
    check("2 跳号：3 条线都在", len(st["lines"]) == 3, "实际 %d" % len(st["lines"]))
    check("2 跳号：按 VLAN id 推导而非设备名", groups == {
        "physwan": ["eth1"], "port1": ["eth0.9"], "port2": ["eth0.20"],
    }, json.dumps(groups, ensure_ascii=False))

    # ---- 3. conf 里有但设备不存在 ----
    lines = [
        line("eth1", "A", "10.10.1.37"),
        line("eth1c", "B", None, parent="eth1", kind="macvlan"),
    ]
    lines[1]["no_link"] = True
    lines[1]["ping"] = "fail"
    lines[1]["auth"] = "000 0.000000"
    text = make_mon(lines, base_ports(), BASE_VLANS, netlist=["eth1"], route=["eth1"])
    st = run(text, labels)
    by = {l["dev"]: l for l in st["lines"]}
    check("3 设备不存在：程序没崩", st["ok"] and len(st["lines"]) == 2)
    check("3 设备不存在：接口层红", by["eth1c"]["layers"][1] == "bad"
          and by["eth1c"]["display"][1] == "bad", str(by["eth1c"]["display"]))
    check("3 设备不存在：其后各层标灰",
          by["eth1c"]["display"][2:] == ["gray", "gray", "gray"], str(by["eth1c"]["display"]))
    check("3 设备不存在：该线判为异常", by["eth1c"]["state"] == "bad")
    check("3 设备不存在：墙口标未知", by["eth1c"]["wall"]["kind"] == "unknown"
          and by["eth1c"]["wall"]["label"] == "未知墙口", by["eth1c"]["wall"]["label"])
    check("3 设备不存在：另一条线照常", by["eth1"]["state"] == "online")

    # ---- 4. devsacct 为空 ----
    st = run(make_mon([], base_ports(), BASE_VLANS), labels)
    check("4 空清单：判为读取失败", st["ok"] is False and "读取失败" in (st["error"] or ""), str(st.get("error")))
    check("4 空清单：不是「0 条线全部正常」", st["lines"] == [] and st["summary"]["online"] == 0)
    check("4 空清单：树为空", st["tree"] == [])

    # ---- 5. 账号池 BEGIN pool 解析与缺失兼容 ----
    pool_lines = [
        line("eth1", "A", "10.10.1.37"),
        line("eth0.4", "C", "10.10.1.70", parent="eth0", vlan_id=4),
        line("eth0.4b", "D", "10.10.1.91", parent="eth0.4", kind="macvlan"),
    ]
    raw_with_pool = make_mon(pool_lines, base_ports(), BASE_VLANS) + (
        "BEGIN pool\n"
        + json.dumps({
            "auto_swap": 1, "auto_evict": 1, "evict_threshold": 2,
            "summary": {"active": 2, "idle": 1, "cooldown": 0, "retired": 3},
            "accounts": [
                {"id": "P01", "user": "20240003", "status": "active", "dev": "eth0.4", "total": 1, "others": 0},
                {"id": "P02", "user": "20240004", "status": "active", "dev": "eth0.4b", "total": 2, "others": 1},
                {"id": "P08", "user": "20240009", "status": "idle", "dev": "-", "total": 0, "others": 0},
            ],
        }, ensure_ascii=False)
        + "\nEND pool\n"
    )
    st = run(raw_with_pool, labels)
    by = {l["dev"]: l for l in st["lines"]}
    check("5 账号池：正确解析 pool 汇总", st["pool"] is not None and st["pool"]["summary"]["idle"] == 1)
    check("5 账号池：主力线 eth1 不进池", by["eth1"]["is_pool"] is False and by["eth1"]["pool_acct"] is None)
    check("5 账号池：池线 eth0.4b 绑定到 P02", by["eth0.4b"]["is_pool"] is True
          and by["eth0.4b"]["pool_acct"]["id"] == "P02" and by["eth0.4b"]["pool_acct"]["others"] == 1)

    # ---- 6. 游戏护航 BEGIN escort 解析与蓝态独占判定 ----
    escort_lines = [
        line("eth1", "A", "10.10.1.37"),
        line("eth1b", "B", "10.10.1.59", parent="eth1", kind="macvlan"),
        line("eth0.4", "C", "10.10.1.70", parent="eth0", vlan_id=4),
    ]
    raw_escort = make_mon(escort_lines, base_ports(), BASE_VLANS, route=["eth1b", "eth0.4"], exclude=("eth1",)) + (
        "BEGIN escort\n"
        + json.dumps({
            "active": True, "dev": "eth1", "pc_ip": "192.168.1.100",
            "since": 1700000000, "expires": 1700000900, "ttl_sec": 850,
            "reason": "steam:730", "rule_ok": True, "mangle_ok": True, "in_exclude": True,
        }, ensure_ascii=False)
        + "\nEND escort\n"
    )
    st = run(raw_escort, labels)
    by = {l["dev"]: l for l in st["lines"]}
    check("6 游戏护航：eth1 判为 escort 蓝态且不报异常", by["eth1"]["state"] == "escort"
          and by["eth1"]["display"][4] == "escort" and by["eth1"]["escorted"] is True)
    check("6 游戏护航：summary 计入 online 且 bad=0", st["summary"]["online"] == 3
          and st["summary"]["escort"] == 1 and st["summary"]["bad"] == 0 and st["summary"]["ecmp"] == 2,
          json.dumps(st["summary"]))

    # ---- 7. 国内单流聚合 BEGIN bond 解析与未安装兼容 ----
    raw_bond = make_mon(escort_lines, base_ports(), BASE_VLANS) + (
        "BEGIN bond\n"
        + json.dumps({
            "running": True, "dev": "gt0", "peer": "203.0.113.10",
            "up_ok": 6, "total": 6, "day_date": "2026-12-31",
            "day_user_bytes": 3221225472, "day_cloud_bytes": 6845104128,
            "warn_gb": 8, "crit_gb": 12, "shape_mbps": 85,
        }, ensure_ascii=False)
        + "\nEND bond\n"
    )
    st_b = run(raw_bond, labels)
    check("7 单流聚合：正确解析 bond 状态与每日流量字段", st_b["bond"] is not None
          and st_b["bond"]["running"] is True and st_b["bond"]["up_ok"] == 6
          and st_b["bond"]["day_cloud_bytes"] == 6845104128)
    check("7 未装插件兼容：缺失 escort 块返回 None 不报错", st_b["escort"] is None)

    bad = [r for r in results if not r[1]]
    for name, ok, extra in results:
        print("%s  %s%s" % ("PASS" if ok else "FAIL", name, ("  -> " + extra) if extra and not ok else ""))
    print("\n%d/%d 通过" % (len(results) - len(bad), len(results)))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
