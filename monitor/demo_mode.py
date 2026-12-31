"""离线交互演示引擎（--demo 模式）：无需软路由即可完整体验 10 线光纤拓扑、拖拽换号与插件一键控制。"""
import copy
import random
import threading
import time

import topology


class DemoEngine:
    def __init__(self):
        self._lock = threading.Lock()
        self._now = time.time()
        self._auto_swap = 1
        self._rx = {
            "eth1": 8_200_000_000, "eth1b": 5_100_000_000,
            "eth0.3": 7_400_000_000, "eth0.3b": 4_900_000_000,
            "eth0.4": 6_300_000_000, "eth0.4b": 3_800_000_000,
            "eth0.4c": 3_600_000_000, "eth0.4d": 3_500_000_000,
            "eth0.4e": 3_400_000_000, "eth0.4f": 3_300_000_000,
        }
        self._tx = {k: v // 10 for k, v in self._rx.items()}
        ts = int(self._now) - 90
        self._accounts = [
            {"id": "P01", "user": "20240003", "status": "active", "dev": "eth0.4", "total": 1, "others": 0, "last_check": ts, "cooldown_left": 0, "reason": "patrol_ok(others=0)", "note": "室友1空位"},
            {"id": "P02", "user": "20240004", "status": "active", "dev": "eth0.4b", "total": 1, "others": 0, "last_check": ts, "cooldown_left": 0, "reason": "patrol_ok(others=0)", "note": "室友2空位"},
            {"id": "P03", "user": "20240005", "status": "active", "dev": "eth0.4c", "total": 1, "others": 0, "last_check": ts, "cooldown_left": 0, "reason": "patrol_ok(others=0)", "note": "合宿备用"},
            {"id": "P04", "user": "20240006", "status": "active", "dev": "eth0.4d", "total": 1, "others": 0, "last_check": ts, "cooldown_left": 0, "reason": "patrol_ok(others=0)", "note": "合宿备用"},
            {"id": "P05", "user": "20240007", "status": "active", "dev": "eth0.4e", "total": 1, "others": 0, "last_check": ts, "cooldown_left": 0, "reason": "patrol_ok(others=0)", "note": "合宿备用"},
            {"id": "P06", "user": "20240008", "status": "active", "dev": "eth0.4f", "total": 1, "others": 0, "last_check": ts, "cooldown_left": 0, "reason": "patrol_ok(others=0)", "note": "合宿备用"},
            {"id": "P07", "user": "20240009", "status": "idle", "dev": "-", "total": 0, "others": 0, "last_check": ts, "cooldown_left": 0, "reason": "check_ok(others=0)", "note": "干净热备"},
            {"id": "P08", "user": "20240010", "status": "idle", "dev": "-", "total": 0, "others": 0, "last_check": ts, "cooldown_left": 0, "reason": "check_ok(others=0)", "note": "干净热备"},
            {"id": "P09", "user": "20240011", "status": "idle", "dev": "-", "total": 1, "others": 1, "last_check": ts, "cooldown_left": 0, "reason": "check_ok(others=1)", "note": "室友手机在线"},
        ]
        self._retired = [
            {"id": "P10", "user": "20240012", "note": "已到期示例", "retired_at": "2026-12-14 23:05:00", "reason": "expired_acct"},
            {"id": "P11", "user": "20240013", "note": "占满避让示例", "retired_at": "2026-12-14 23:05:00", "reason": "owner_busy(others=2)"},
        ]
        self._next_id = 12

        # 演示模式内置进阶插件（游戏护航 + 国内云单流聚合）交互状态
        self._escort_mode = "auto"
        self._escort_active = False
        self._escort_since = 0
        self._escort_reason = ""
        self._bond_running = True
        self._bond_day_user_bytes = int(2.85 * 1073741824)
        self._bond_warn_gb = 8
        self._bond_crit_gb = 12
        self._bond_shape_mbps = 85

        # 预生成 60 轮历史时间线（含 eth0.4b 演练红点 + eth1 几格历史护航蓝点）
        self._devs = ["eth1", "eth1b", "eth0.3", "eth0.3b", "eth0.4", "eth0.4b", "eth0.4c", "eth0.4d", "eth0.4e", "eth0.4f"]
        now_i = int(self._now)
        self._hist_times = [time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now_i - (59 - i) * 30)) for i in range(60)]
        self._hist_devs = {d: ["GGGGG"] * 60 for d in self._devs}
        self._hist_devs["eth0.4b"][18] = "GGGR-"
        for i in range(36, 44):
            self._hist_devs["eth1"][i] = "GGGGE"

    def _pool_snapshot_unlocked(self):
        act = sum(1 for a in self._accounts if a["status"] == "active")
        idl = sum(1 for a in self._accounts if a["status"] == "idle")
        cd = sum(1 for a in self._accounts if a["status"] == "cooldown")
        return {
            "auto_swap": self._auto_swap,
            "auto_evict": 1,
            "evict_threshold": 2,
            "proactive_yield": 1,
            "patrol_interval": 300,
            "cooldown_sec": 3600,
            "summary": {"active": act, "idle": idl, "cooldown": cd, "retired": len(self._retired)},
            "accounts": copy.deepcopy(self._accounts),
        }

    def _escort_snapshot_unlocked(self, now):
        now_i = int(now)
        ttl = 900 if self._escort_active else 0
        router = {
            "active": self._escort_active,
            "dev": "eth1",
            "pc_ip": "192.168.1.100",
            "since": self._escort_since if self._escort_active else 0,
            "expires": (now_i + ttl) if self._escort_active else 0,
            "ttl_sec": ttl,
            "reason": self._escort_reason if self._escort_active else "",
            "rule_ok": self._escort_active,
            "mangle_ok": self._escort_active,
            "in_exclude": self._escort_active,
        }
        ctrl = {
            "available": True,
            "auto_detect_supported": True,
            "dev": "eth1",
            "mode": self._escort_mode,
            "active": self._escort_active,
            "detected_game": "示例游戏（演示模式）" if (self._escort_active and self._escort_mode == "auto") else None,
            "detected_reason": self._escort_reason or None,
            "cooldown_left": 0,
            "router": router,
            "eth1_warn": False,
            "eth1_warn_dir": None,
            "eth1_mbps": 1.2 if self._escort_active else 0.0,
            "eth1_tx_mbps": 0.4 if self._escort_active else 0.0,
            "last_error": None,
        }
        return router, ctrl

    def _bond_snapshot_unlocked(self, now):
        day_date = time.strftime("%Y-%m-%d", time.localtime(now))
        cloud_bytes = int(self._bond_day_user_bytes * 2.125)
        return {
            "running": self._bond_running,
            "dev": "gt0",
            "peer": "203.0.113.10",
            "up_ok": 6 if self._bond_running else 0,
            "total": 6,
            "day_date": day_date,
            "day_user_bytes": self._bond_day_user_bytes,
            "day_cloud_bytes": cloud_bytes,
            "warn_gb": self._bond_warn_gb,
            "crit_gb": self._bond_crit_gb,
            "shape_mbps": self._bond_shape_mbps,
        }

    def set_escort_mode(self, mode):
        if mode not in ("auto", "force_on", "force_off"):
            raise ValueError("无效的护航模式（仅支持 auto / force_on / force_off）")
        with self._lock:
            now = time.time()
            self._escort_mode = mode
            if mode == "force_on":
                self._escort_active = True
                self._escort_since = int(now)
                self._escort_reason = "manual_force_on"
                self._hist_devs["eth1"][-1] = "GGGGE"
                msg = "【演示模式】已强制开启游戏护航（eth1 物理独占，其余 9 线继续 ECMP）"
            elif mode == "force_off":
                self._escort_active = False
                self._escort_since = 0
                self._escort_reason = "manual_force_off"
                self._hist_devs["eth1"][-1] = "GGGGG"
                msg = "【演示模式】已强制关闭游戏护航（eth1 已放回 10 线 ECMP）"
            else:
                self._escort_active = False
                self._escort_since = 0
                self._escort_reason = ""
                self._hist_devs["eth1"][-1] = "GGGGG"
                msg = "【演示模式】已切换为自动护航（待机监听中，点击「强制开启」可立即体验蓝态独占）"
            router, ctrl = self._escort_snapshot_unlocked(now)
            return {"ok": True, "active": self._escort_active, "status": router, "escort_ctrl": ctrl, "message": msg}

    def set_bond_enabled(self, enabled):
        with self._lock:
            now = time.time()
            self._bond_running = bool(enabled)
            bond = self._bond_snapshot_unlocked(now)
            msg = (
                "【演示模式】国内单流聚合已开启（gt0 6/6 UP OK）"
                if self._bond_running
                else "【演示模式】国内单流聚合已关闭（已退回免费 10 线 ECMP）"
            )
            return {"ok": True, "bond": bond, "message": msg}

    def snapshot(self):
        with self._lock:
            now = time.time()
            if self._bond_running:
                self._bond_day_user_bytes += 256 * 1024
            pool = self._pool_snapshot_unlocked()
            escort, escort_ctrl = self._escort_snapshot_unlocked(now)
            bond = self._bond_snapshot_unlocked(now)
            by_dev = {a["dev"]: a for a in pool["accounts"] if a["status"] == "active" and a["dev"] != "-"}
            meta = [
                ("eth1", "A", "10.10.1.21", "02:00:00:00:01:01", False, None, None, {"kind": "physwan", "port": None, "group": "physwan", "label": "墙口①（物理 WAN）", "note": "约定，非推导结果"}),
                ("eth1b", "B", "10.10.1.22", "02:00:00:00:01:02", True, "macvlan", "eth1", {"kind": "physwan", "port": None, "group": "physwan", "label": "墙口①（物理 WAN）", "note": "约定，非推导结果"}),
                ("eth0.3", "A", "10.10.1.23", "02:00:00:00:02:01", False, "vlan", "eth0", {"kind": "port", "port": 1, "group": "port1", "label": "墙口②（LAN1）", "note": "VLAN 3"}),
                ("eth0.3b", "B", "10.10.1.24", "02:00:00:00:02:02", True, "macvlan", "eth0.3", {"kind": "port", "port": 1, "group": "port1", "label": "墙口②（LAN1）", "note": "VLAN 3"}),
                ("eth0.4", "C", "10.10.1.25", "02:00:00:00:03:01", False, "vlan", "eth0", {"kind": "port", "port": 2, "group": "port2", "label": "墙口③（LAN2）", "note": "VLAN 4"}),
                ("eth0.4b", "D", "10.10.1.26", "02:00:00:00:03:02", True, "macvlan", "eth0.4", {"kind": "port", "port": 2, "group": "port2", "label": "墙口③（LAN2）", "note": "VLAN 4"}),
                ("eth0.4c", "E", "10.10.1.27", "02:00:00:00:03:03", True, "macvlan", "eth0.4", {"kind": "port", "port": 2, "group": "port2", "label": "墙口③（LAN2）", "note": "VLAN 4"}),
                ("eth0.4d", "F", "10.10.1.28", "02:00:00:00:03:04", True, "macvlan", "eth0.4", {"kind": "port", "port": 2, "group": "port2", "label": "墙口③（LAN2）", "note": "VLAN 4"}),
                ("eth0.4e", "G", "10.10.1.29", "02:00:00:00:03:05", True, "macvlan", "eth0.4", {"kind": "port", "port": 2, "group": "port2", "label": "墙口③（LAN2）", "note": "VLAN 4"}),
                ("eth0.4f", "H", "10.10.1.30", "02:00:00:00:03:06", True, "macvlan", "eth0.4", {"kind": "port", "port": 2, "group": "port2", "label": "墙口③（LAN2）", "note": "VLAN 4"}),
            ]
            lines = []
            ecmp_devs = []
            for dev, acct, ip, mac, virt, kind, parent, wall in meta:
                is_esc = bool(self._escort_active and dev == "eth1")
                if is_esc:
                    rx_bps = random.randint(600_000, 1_800_000)
                    tx_bps = random.randint(200_000, 700_000)
                else:
                    rx_bps = random.randint(18_000_000, 29_000_000)
                    tx_bps = random.randint(800_000, 3_500_000)
                self._rx[dev] += rx_bps // 8
                self._tx[dev] += tx_bps // 8
                pa = by_dev.get(dev)
                is_pool = acct not in ("A", "B")
                if not is_esc:
                    ecmp_devs.append(dev)
                layers = ["ok", "ok", "ok", "ok", "escort" if is_esc else "ok"]
                route_detail = "🎮 游戏护航独占（主力 PC 专享，已移出全屋 ECMP）" if is_esc else "在默认路由 nexthop 中"
                lines.append({
                    "dev": dev, "acct": acct, "exists": True, "ip": ip, "mac": mac, "gw": "10.10.0.1",
                    "wall": wall,
                    "layers": layers, "display": list(layers),
                    "detail": [
                        "port%d link:up 1000baseT" % wall["port"] if wall["port"] is not None else "设备载波 LOWER_UP（物理 WAN）",
                        "IPv4 %s" % ip, "ping 10.10.0.1 通", "HTTP 200 · 24ms", route_detail,
                    ],
                    "state": "escort" if is_esc else "online", "virtual": virt, "kind": kind, "parent": parent,
                    "ping": "ok", "auth_code": 200, "auth_ms": 24.0,
                    "in_ecmp": not is_esc, "excluded": is_esc, "escorted": is_esc, "checkp": "OK",
                    "is_pool": is_pool, "pool_acct": pa,
                    "rx_bytes": self._rx[dev], "tx_bytes": self._tx[dev],
                    "rx_errors": 0, "tx_errors": 0, "rx_dropped": 0, "tx_dropped": 0,
                    "rate": {"rx_bps": rx_bps, "tx_bps": tx_bps},
                })

            tree = [
                {"key": "physwan", "label": "墙口①（物理 WAN）", "note": "演示数据 · 约定", "port": None, "kind": "physwan", "lines": ["eth1", "eth1b"]},
                {"key": "port1", "label": "墙口②（LAN1）", "note": "VLAN 3", "port": 1, "kind": "port", "lines": ["eth0.3", "eth0.3b"]},
                {"key": "port2", "label": "墙口③（LAN2）", "note": "VLAN 4", "port": 2, "kind": "port", "lines": ["eth0.4", "eth0.4b", "eth0.4c", "eth0.4d", "eth0.4e", "eth0.4f"]},
            ]
            ports = [
                {"n": 0, "link": "up", "speed": "1000baseT", "pvid": 2, "mib": {}, "label": "墙口①", "used": False, "cpu": False},
                {"n": 1, "link": "up", "speed": "1000baseT", "pvid": 3, "mib": {}, "label": "墙口②（LAN1）", "used": True, "cpu": False},
                {"n": 2, "link": "up", "speed": "1000baseT", "pvid": 4, "mib": {}, "label": "墙口③（LAN2）", "used": True, "cpu": False},
                {"n": 3, "link": "up", "speed": "1000baseT", "pvid": 1, "mib": {}, "label": "PC（管理通道）", "used": False, "cpu": False},
                {"n": 4, "link": "down", "speed": None, "pvid": 0, "mib": {}, "label": "空口", "used": False, "cpu": False},
                {"n": 5, "link": "up", "speed": "2500baseT", "pvid": 2, "mib": {}, "label": "内部通道（CPU2 → eth1）", "used": False, "cpu": True},
                {"n": 6, "link": "up", "speed": "2500baseT", "pvid": 1, "mib": {}, "label": "内部通道（CPU1 → eth0）", "used": False, "cpu": True},
            ]
            return {
                "ok": True, "error": None,
                "ts": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now)),
                "ts_epoch": now, "age": 0, "stale": False,
                "router": {"uptime_sec": 345600, "guard_pid": "1024", "guard_alive": True},
                "switch": {"known": True, "enable_vlan": 1, "ports": ports},
                "lines": lines, "tree": tree,
                "summary": {
                    "total": 10,
                    "online": 10,
                    "escort": 1 if self._escort_active else 0,
                    "bad": 0,
                    "unknown": 0,
                    "ecmp": len(ecmp_devs),
                },
                "ecmp_devs": ecmp_devs,
                "pool": pool,
                "escort": escort,
                "escort_ctrl": escort_ctrl,
                "bond": bond,
                "poll": {"interval": 3, "count": 1, "last_error": None},
            }

    def history(self):
        with self._lock:
            return {"times": list(self._hist_times), "devices": {k: list(v) for k, v in self._hist_devs.items()}}

    def retired(self):
        with self._lock:
            return {"ok": True, "retired": copy.deepcopy(self._retired)}

    def action(self, act, params):
        params = params or {}
        with self._lock:
            now = int(time.time())
            if act == "set-mode":
                mode = params.get("mode")
                self._auto_swap = 1 if mode == "auto" else 0
                msg = "【演示模式】已切换为：自动换号模式" if self._auto_swap else "【演示模式】已切换为：手动换号模式"
                return {"ok": True, "message": msg, "output": "MODE_OK", "pool": self._pool_snapshot_unlocked()}

            if act == "check":
                target = params.get("target", "all")
                cnt = 0
                for a in self._accounts:
                    if target == "all" or a["id"] == target:
                        a["last_check"] = now
                        cnt += 1
                return {"ok": True, "message": "【演示模式】体检完成（共 %d 条，均正常）" % cnt, "output": "OK", "pool": self._pool_snapshot_unlocked()}

            if act == "reauth":
                dev = params.get("dev", "")
                if dev in ("eth1", "eth1b", "eth0.3", "eth0.3b"):
                    return {"ok": False, "message": "已拦截：主力死保线路（A/B）不允许通过账号池操作", "output": "RPC_ERR keepalive_protected", "pool": self._pool_snapshot_unlocked()}
                return {"ok": True, "message": "【演示模式】安全重连成功：%s" % dev, "output": "POOL_OK", "pool": self._pool_snapshot_unlocked()}

            if act == "swap":
                dev = params.get("dev", "")
                target = params.get("target", "")
                if dev in ("eth1", "eth1b", "eth0.3", "eth0.3b"):
                    return {"ok": False, "message": "已拦截：主力死保线路（A/B）不允许通过账号池操作", "output": "RPC_ERR keepalive_protected", "pool": self._pool_snapshot_unlocked()}
                cand = None
                if target:
                    cand = next((a for a in self._accounts if a["id"] == target and a["status"] == "idle"), None)
                else:
                    cand = next((a for a in self._accounts if a["status"] == "idle" and a["others"] == 0), None)
                if not cand:
                    return {"ok": False, "message": "【演示模式】暂无可用干净备用号", "output": "POOL_EMPTY", "pool": self._pool_snapshot_unlocked()}
                for a in self._accounts:
                    if a["status"] == "active" and a["dev"] == dev:
                        a["status"] = "idle"
                        a["dev"] = "-"
                        a["total"] = a["others"]
                        a["last_check"] = now
                        a["reason"] = "swapped_out"
                cand["status"] = "active"
                cand["dev"] = dev
                cand["total"] = 1 + cand["others"]
                cand["last_check"] = now
                cand["reason"] = "bound_to_" + dev
                return {"ok": True, "message": "【演示模式】平滑换号成功：%s → %s" % (dev, cand["id"]), "output": "POOL_OK", "pool": self._pool_snapshot_unlocked()}

            if act == "remove":
                pid = params.get("id", "")
                mode = params.get("mode", "")
                a = next((x for x in self._accounts if x["id"] == pid), None)
                if not a:
                    return {"ok": False, "message": "找不到账号 %s" % pid, "output": "NOT_FOUND", "pool": self._pool_snapshot_unlocked()}
                if a["status"] == "active" and mode == "swap":
                    dev = a["dev"]
                    spare = next((x for x in self._accounts if x["status"] == "idle" and x["others"] == 0), None)
                    if not spare:
                        return {"ok": False, "message": "【演示模式】无可用干净热备，取消换号移出", "output": "POOL_EMPTY", "pool": self._pool_snapshot_unlocked()}
                    spare["status"] = "active"
                    spare["dev"] = dev
                    spare["total"] = 1
                    spare["last_check"] = now
                    spare["reason"] = "bound_to_" + dev
                self._accounts = [x for x in self._accounts if x["id"] != pid]
                self._retired.append({
                    "id": a["id"], "user": a["user"], "note": a.get("note", ""),
                    "retired_at": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now)),
                    "reason": "ui_remove",
                })
                return {"ok": True, "message": "【演示模式】已将 %s 移出活跃池并归档" % pid, "output": "REMOVED", "pool": self._pool_snapshot_unlocked()}

            if act == "restore":
                pid = params.get("id", "")
                r = next((x for x in self._retired if x["id"] == pid), None)
                if not r:
                    return {"ok": False, "message": "归档中找不到 %s" % pid, "output": "NOT_FOUND", "pool": self._pool_snapshot_unlocked()}
                self._retired = [x for x in self._retired if x["id"] != pid]
                self._accounts.append({
                    "id": r["id"], "user": r["user"], "status": "idle", "dev": "-",
                    "total": 0, "others": 0, "last_check": now, "cooldown_left": 0,
                    "reason": "restored_from_retired", "note": r.get("note", ""),
                })
                return {"ok": True, "message": "【演示模式】已将 %s 恢复回活跃池" % pid, "output": "RESTORED", "pool": self._pool_snapshot_unlocked()}

            if act == "add":
                user = str(params.get("user", "")).strip()
                note = str(params.get("note", "")).strip() or "演示新增"
                if not user:
                    return {"ok": False, "message": "学号不能为空", "output": "ERR", "pool": self._pool_snapshot_unlocked()}
                pid = "P%02d" % self._next_id
                self._next_id += 1
                self._accounts.append({
                    "id": pid, "user": user, "status": "idle", "dev": "-",
                    "total": 0, "others": 0, "last_check": now, "cooldown_left": 0,
                    "reason": "added_demo", "note": note,
                })
                return {"ok": True, "message": "【演示模式】新增账号成功：%s (%s)" % (pid, user), "output": "ADDED", "pool": self._pool_snapshot_unlocked()}

            return {"ok": False, "message": "不支持的操作：%s" % act, "output": "ERR", "pool": self._pool_snapshot_unlocked()}
