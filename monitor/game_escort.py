"""游戏护航自动识别与租约控制器（零侵入只读检测，无插件时自动静默降级）。

识别策略（Windows 平台）：
  1. Steam 全量游戏自动识别：只读注册表 HKCU\\Software\\Valve\\Steam\\RunningAppID，
     自动覆盖所有 Steam 游戏与联机小游戏，不接触游戏进程。
  2. 非 Steam 网游识别：仅调用 CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
     遍历进程快照的 szExeFile 名称，绝不调用 OpenProcess。
  3. 三态显式控制：auto（默认）/ force_on / force_off，防抖（2 次命中开启、退出 90 秒关闭）
     + 每 5 分钟心跳续期（对齐路由器端 15 分钟自动过期自愈）。

非 Windows 平台（macOS / Linux）：跳过自动游戏检测，仍支持手动「强制开启 / 强制关闭」。
"""
import json
import os
import re
import threading
import time

import pool_rpc

BASE = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(BASE, "games.json")
EXAMPLE_CONFIG_PATH = os.path.join(BASE, "games.example.json")

DEFAULT_CONFIG = {
    "escort_mode": "auto",
    "escort_dev": "eth1",
    "ignore_steam_appids": [431960, 993090, 250820, 388080, 1366540],
    "process_names": [
        "VALORANT-Win64-Shipping.exe",
        "League of Legends.exe",
        "CrossFire.exe",
        "NarakaBladepoint.exe",
        "DeltaForceClient-Win64-Shipping.exe",
        "5EClient.exe",
        "PerfectWorldArena.exe",
    ],
    "hit_threshold": 2,
    "exit_cooldown_sec": 90,
    "renew_interval_sec": 300,
    "poll_interval_sec": 4,
    "eth1_warn_mbps": 16.0,
    "eth1_tx_warn_mbps": 12.0,
    "eth1_warn_hits": 2,
}

_WIN_DETECT_READY = False
if os.name == "nt":
    try:
        import ctypes
        import winreg
        from ctypes import wintypes

        TH32CS_SNAPPROCESS = 0x00000002
        INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
        MAX_PATH = 260

        class PROCESSENTRY32W(ctypes.Structure):
            _fields_ = [
                ("dwSize", wintypes.DWORD),
                ("cntUsage", wintypes.DWORD),
                ("th32ProcessID", wintypes.DWORD),
                ("th32DefaultHeapID", ctypes.c_size_t),
                ("th32ModuleID", wintypes.DWORD),
                ("cntThreads", wintypes.DWORD),
                ("th32ParentProcessID", wintypes.DWORD),
                ("pcPriClassBase", ctypes.c_long),
                ("dwFlags", wintypes.DWORD),
                ("szExeFile", wintypes.WCHAR * MAX_PATH),
            ]

        _k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        _k32.CreateToolhelp32Snapshot.argtypes = [wintypes.DWORD, wintypes.DWORD]
        _k32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
        _k32.Process32FirstW.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W)]
        _k32.Process32FirstW.restype = wintypes.BOOL
        _k32.Process32NextW.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W)]
        _k32.Process32NextW.restype = wintypes.BOOL
        _k32.CloseHandle.argtypes = [wintypes.HANDLE]
        _k32.CloseHandle.restype = wintypes.BOOL
        _WIN_DETECT_READY = True
    except Exception:
        _WIN_DETECT_READY = False


def _safe_reason(text):
    s = re.sub(r"[^a-zA-Z0-9._:-]+", "_", str(text or ""))[:64].strip("_")
    return s or "auto"


def detect_steam_game(ignore_appids):
    """只读 Steam 注册表 RunningAppID；返回 (显示名, 安全 reason) 或 None。"""
    if not _WIN_DETECT_READY:
        return None
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam") as key:
            val, _ = winreg.QueryValueEx(key, "RunningAppID")
        appid = int(val)
    except Exception:
        return None
    if appid <= 0 or appid in ignore_appids:
        return None
    name = "Steam #%d" % appid
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam\Apps\%d" % appid) as akey:
            n, _ = winreg.QueryValueEx(akey, "Name")
            if isinstance(n, str) and n.strip():
                name = n.strip()
    except Exception:
        pass
    return name, "steam:%d" % appid


def snapshot_process_names():
    """只读枚举当前系统 .exe 名称集合（严禁调用 OpenProcess）。"""
    if not _WIN_DETECT_READY:
        return set()
    snap = _k32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    if not snap or snap == INVALID_HANDLE_VALUE:
        return set()
    names = set()
    try:
        pe = PROCESSENTRY32W()
        pe.dwSize = ctypes.sizeof(PROCESSENTRY32W)
        if _k32.Process32FirstW(snap, ctypes.byref(pe)):
            while True:
                if pe.szExeFile:
                    names.add(pe.szExeFile.lower())
                if not _k32.Process32NextW(snap, ctypes.byref(pe)):
                    break
    finally:
        _k32.CloseHandle(snap)
    return names


def detect_process_game(target_exes):
    """按 games.json 中的非 Steam 进程名做只读快照匹配。"""
    if not _WIN_DETECT_READY or not target_exes:
        return None
    running = snapshot_process_names()
    for exe in target_exes:
        if exe.lower() in running:
            return exe, _safe_reason("proc:" + exe.rsplit(".", 1)[0])
    return None


class EscortController:
    """管理游戏护航三态开关、防抖检测、5 分钟续期与专线抢网防呆提醒。"""

    def __init__(self, log_fn, notify_fn=None, on_change_fn=None):
        self.log = log_fn
        self.notify = notify_fn or (lambda title, msg, warn=False: None)
        self.on_change = on_change_fn or (lambda: None)
        self.lock = threading.Lock()
        self.stop_evt = threading.Event()
        self.wake_evt = threading.Event()

        self.cfg = self._load_config()
        self.mode = self.cfg.get("escort_mode", "auto")
        if self.mode not in ("auto", "force_on", "force_off"):
            self.mode = "auto"

        self.available = None  # None=未确认，True=路由器已装插件，False=未安装
        self.router_active = False
        self.router_status = None
        self.detected_game = None
        self.detected_reason = None
        self.hit_count = 0
        self.exit_since = None
        self.last_renew = 0.0
        self.last_error = None
        self.eth1_high_hits = 0
        self.eth1_last_warn = 0.0
        self.eth1_warn_active = False
        self.eth1_warn_dir = None
        self.eth1_last_mbps = 0.0
        self.eth1_last_tx_mbps = 0.0

    def _load_config(self):
        cfg = dict(DEFAULT_CONFIG)
        for path in (CONFIG_PATH, EXAMPLE_CONFIG_PATH):
            if os.path.isfile(path):
                try:
                    with open(path, encoding="utf-8") as f:
                        data = json.load(f)
                    if isinstance(data, dict):
                        cfg.update(data)
                    break
                except Exception as e:
                    self.log("读取 %s 失败：%s" % (os.path.basename(path), e))
        return cfg

    def _save_mode(self, mode):
        try:
            cfg = self._load_config()
            cfg["escort_mode"] = mode
            with open(CONFIG_PATH, "w", encoding="utf-8", newline="\n") as f:
                json.dump(cfg, f, ensure_ascii=False, indent=2)
                f.write("\n")
            self.cfg = cfg
        except Exception as e:
            self.log("保存 games.json 模式失败：%s" % e)

    def _escort_dev_name(self):
        if isinstance(self.router_status, dict) and self.router_status.get("dev"):
            return str(self.router_status["dev"])
        return str(self.cfg.get("escort_dev") or "eth1")

    def start(self):
        threading.Thread(target=self._loop, name="GameEscort", daemon=True).start()

    def stop(self):
        self.stop_evt.set()
        self.wake_evt.set()

    def set_mode(self, mode):
        if mode not in ("auto", "force_on", "force_off"):
            raise ValueError("无效的护航模式（仅支持 auto / force_on / force_off）")
        with self.lock:
            self.mode = mode
            self.hit_count = 0
            self.exit_since = None
            self.last_error = None
        self._save_mode(mode)
        self.log("游戏护航模式切换为：%s" % mode)
        res = self._apply_immediate(mode)
        self.wake_evt.set()
        self.on_change()
        return res

    def _apply_immediate(self, mode):
        dev = self._escort_dev_name()
        if mode == "force_on":
            return self._rpc_on("manual_force_on", "已强制开启游戏护航（%s 独占）" % dev)
        if mode == "force_off":
            return self._rpc_off("manual_force_off", "已强制关闭游戏护航（%s 放回 ECMP）" % dev)
        hit = self._detect_once()
        if hit:
            return self._rpc_on(hit[1], "自动护航：检测到 %s，开启 %s 独占" % (hit[0], dev))
        if self.router_active:
            return self._rpc_off("auto_idle", "自动护航：当前未检测到游戏，%s 已放回 ECMP" % dev)
        return {"ok": True, "active": False, "mode": mode, "message": "已切换为自动护航（待机监听中）"}

    def _detect_once(self):
        if not _WIN_DETECT_READY:
            return None
        ignore = set(int(x) for x in (self.cfg.get("ignore_steam_appids") or []) if str(x).isdigit())
        st = detect_steam_game(ignore)
        if st:
            return st
        return detect_process_game(self.cfg.get("process_names") or [])

    def _mark_error(self, err):
        msg = str(err)
        not_installed = ("escort_not_installed" in msg) or ("未安装游戏护航插件" in msg)
        with self.lock:
            if not_installed:
                self.available = False
            self.last_error = msg

    def _rpc_on(self, reason, notice_text=None):
        try:
            st = pool_rpc.game_escort("on", _safe_reason(reason))
            was_active = self.router_active
            with self.lock:
                self.available = True
                self.router_active = bool(st.get("active"))
                self.router_status = st
                self.last_renew = time.time()
                self.last_error = None
            if notice_text and not was_active:
                self.notify("游戏护航已开启", notice_text)
            self.log("游戏护航 ON (%s) -> active=%s ttl=%s" % (reason, st.get("active"), st.get("ttl_sec")))
            return {"ok": True, "active": True, "status": st, "message": notice_text or "游戏护航已开启"}
        except Exception as e:
            self._mark_error(e)
            self.log("游戏护航 ON 失败：%s" % e)
            return {"ok": False, "active": self.router_active, "error": str(e), "message": "开启护航失败：" + str(e)}

    def _rpc_renew(self, reason):
        try:
            st = pool_rpc.game_escort("renew", _safe_reason(reason))
            with self.lock:
                self.available = True
                self.router_active = bool(st.get("active"))
                self.router_status = st
                self.last_renew = time.time()
                self.last_error = None
            return st
        except Exception as e:
            self._mark_error(e)
            self.log("游戏护航续期失败：%s" % e)
            return None

    def _rpc_off(self, reason, notice_text=None):
        try:
            st = pool_rpc.game_escort("off", _safe_reason(reason))
            was_active = self.router_active
            with self.lock:
                self.available = True
                self.router_active = bool(st.get("active"))
                self.router_status = st
                self.eth1_high_hits = 0
                self.eth1_warn_active = False
                self.eth1_warn_dir = None
                self.last_error = None
            if notice_text and was_active:
                self.notify("游戏护航已关闭", notice_text)
            self.log("游戏护航 OFF (%s) -> active=%s" % (reason, st.get("active")))
            return {"ok": True, "active": False, "status": st, "message": notice_text or "游戏护航已关闭"}
        except Exception as e:
            self._mark_error(e)
            self.log("游戏护航 OFF 失败：%s" % e)
            return {"ok": False, "active": self.router_active, "error": str(e), "message": "关闭护航失败：" + str(e)}

    def check_eth1_bandwidth(self, state):
        """护航期间监控独占线路实时下行/上行速率，持续偏高时弹窗提醒本机后台抢网。"""
        if not state or not state.get("ok"):
            return
        r_esc = state.get("escort")
        if isinstance(r_esc, dict):
            with self.lock:
                self.available = True
                self.router_active = bool(r_esc.get("active"))
                self.router_status = r_esc
        elif self.available is None:
            with self.lock:
                self.available = False

        if not self.router_active:
            with self.lock:
                self.eth1_high_hits = 0
                self.eth1_warn_active = False
                self.eth1_warn_dir = None
            return

        dev_name = self._escort_dev_name()
        escort_line = None
        for l in state.get("lines") or []:
            if l.get("dev") == dev_name:
                escort_line = l
                break
        if not escort_line or not escort_line.get("rate"):
            return
        rx_bps = escort_line["rate"].get("rx_bps") or 0
        tx_bps = escort_line["rate"].get("tx_bps") or 0
        rx_mbps = rx_bps / 1_000_000.0
        tx_mbps = tx_bps / 1_000_000.0
        warn_mbps = float(self.cfg.get("eth1_warn_mbps", 16.0))
        tx_warn_mbps = float(self.cfg.get("eth1_tx_warn_mbps", 12.0))
        warn_hits = int(self.cfg.get("eth1_warn_hits", 2))

        rx_high = rx_mbps >= warn_mbps
        tx_high = tx_mbps >= tx_warn_mbps
        rx_burst = rx_mbps >= warn_mbps * 1.4
        tx_burst = tx_mbps >= tx_warn_mbps * 1.4

        now = time.time()
        should_notify = False
        warn_dir = None
        with self.lock:
            self.eth1_last_mbps = round(rx_mbps, 2)
            self.eth1_last_tx_mbps = round(tx_mbps, 2)
            if rx_high or tx_high:
                warn_dir = "both" if (rx_high and tx_high) else ("rx" if rx_high else "tx")
                self.eth1_high_hits += 1
                if self.eth1_high_hits >= warn_hits or rx_burst or tx_burst:
                    self.eth1_warn_active = True
                    self.eth1_warn_dir = warn_dir
                    if now - self.eth1_last_warn >= 300:
                        self.eth1_last_warn = now
                        should_notify = True
            else:
                self.eth1_high_hits = 0
                self.eth1_warn_active = False
                self.eth1_warn_dir = None

        if should_notify:
            if warn_dir == "both":
                msg = "游戏专线 %s 当前下行 %.1f MB/s（%.1f Mbps）、上行 %.1f MB/s（%.1f Mbps），请检查本机后台下载/上传或云同步抢网！" % (
                    dev_name, rx_mbps / 8.0, rx_mbps, tx_mbps / 8.0, tx_mbps
                )
            elif warn_dir == "tx":
                msg = "游戏专线 %s 当前上行 %.1f MB/s（%.1f Mbps），请检查本机网盘同步 / 录屏上传 / 聊天传文件后台抢占上行！" % (
                    dev_name, tx_mbps / 8.0, tx_mbps
                )
            else:
                msg = "游戏专线 %s 当前下行 %.1f MB/s（%.1f Mbps），请检查本机 Steam / 网盘 / 系统更新是否在后台抢网！" % (
                    dev_name, rx_mbps / 8.0, rx_mbps
                )
            self.log("⚠ 护航抢网提醒：%s" % msg)
            self.notify("游戏护航 · 后台抢网提醒", msg, warn=True)

    def snapshot(self):
        with self.lock:
            cd_left = 0
            if self.mode == "auto" and self.router_active and self.exit_since:
                cd = int(self.cfg.get("exit_cooldown_sec", 90))
                cd_left = max(0, int(cd - (time.time() - self.exit_since)))
            return {
                "available": self.available,
                "auto_detect_supported": _WIN_DETECT_READY,
                "dev": self._escort_dev_name(),
                "mode": self.mode,
                "active": self.router_active,
                "detected_game": self.detected_game,
                "detected_reason": self.detected_reason,
                "cooldown_left": cd_left,
                "router": self.router_status,
                "eth1_warn": self.eth1_warn_active,
                "eth1_warn_dir": self.eth1_warn_dir,
                "eth1_mbps": self.eth1_last_mbps,
                "eth1_tx_mbps": self.eth1_last_tx_mbps,
                "last_error": self.last_error,
            }

    def _sync_startup(self):
        try:
            st = pool_rpc.game_escort("status")
            with self.lock:
                self.available = True
                self.router_active = bool(st.get("active"))
                self.router_status = st
            if self.mode == "force_on" and not self.router_active:
                self._rpc_on("manual_force_on")
            elif self.mode == "force_off" and self.router_active:
                self._rpc_off("manual_force_off")
        except Exception as e:
            self._mark_error(e)
            if self.available is False:
                self.log("路由器未安装游戏护航插件（plugins/game-escort），自动检测已静默待机")
            else:
                self.log("启动同步游戏护航状态失败：%s" % e)

    def _loop(self):
        self._sync_startup()
        while not self.stop_evt.is_set():
            poll_sec = max(2, int(self.cfg.get("poll_interval_sec", 4)))
            renew_sec = max(60, int(self.cfg.get("renew_interval_sec", 300)))
            hit_need = max(1, int(self.cfg.get("hit_threshold", 2)))
            exit_cd = max(10, int(self.cfg.get("exit_cooldown_sec", 90)))

            with self.lock:
                avail = self.available
            if avail is False:
                self.wake_evt.wait(30)
                self.wake_evt.clear()
                continue

            try:
                hit = self._detect_once()
                now = time.time()
                dev = self._escort_dev_name()
                with self.lock:
                    mode = self.mode
                    self.detected_game = hit[0] if hit else None
                    self.detected_reason = hit[1] if hit else None

                if mode == "force_on":
                    if not self.router_active:
                        self._rpc_on("manual_force_on")
                        self.on_change()
                    elif now - self.last_renew >= renew_sec:
                        self._rpc_renew("manual_force_on")
                elif mode == "force_off":
                    if self.router_active:
                        self._rpc_off("manual_force_off")
                        self.on_change()
                else:
                    if hit:
                        with self.lock:
                            self.hit_count += 1
                            self.exit_since = None
                            hits = self.hit_count
                        if not self.router_active and hits >= hit_need:
                            self._rpc_on(hit[1], "检测到 %s，已独占 %s 物理线" % (hit[0], dev))
                            self.on_change()
                        elif self.router_active and now - self.last_renew >= renew_sec:
                            self._rpc_renew(hit[1])
                    else:
                        with self.lock:
                            self.hit_count = 0
                            if self.router_active and self.exit_since is None:
                                self.exit_since = now
                            es = self.exit_since
                        if self.router_active and es is not None:
                            if now - es >= exit_cd:
                                self._rpc_off("auto_exit", "游戏退出满 %d 秒，%s 已放回全局 ECMP" % (exit_cd, dev))
                                with self.lock:
                                    self.exit_since = None
                                self.on_change()
                            elif now - self.last_renew >= renew_sec:
                                self._rpc_renew("auto_cooldown")
            except Exception as e:
                self.log("游戏护航轮询异常：%s" % e)

            self.wake_evt.wait(poll_sec)
            self.wake_evt.clear()
