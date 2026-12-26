"""软路由线路监控 —— 入口：托盘图标 + 本地服务 + 定时轮询（支持 --demo 离线体验）。

用法：
  python main.py                        # 正常模式（Windows 托盘 + 定时 SSH 轮询）
  python main.py --demo --open          # 离线演示模式（无需软路由，直接浏览器体验 10 线拓扑与拖拽换号）
  python main.py --demo --no-tray       # 无托盘模式（适合 macOS / Linux 或命令行测试）
"""
import sys

sys.dont_write_bytecode = True

import argparse
import json
import os
import subprocess
import threading
import time
import webbrowser

import collect
import config
import demo_mode
import history
import server
import topology

BASE = os.path.dirname(os.path.abspath(__file__))
LABELS_PATH = os.path.join(BASE, "labels.json")
LABELS_EXAMPLE_PATH = os.path.join(BASE, "labels.example.json")
LOG_PATH = os.path.join(BASE, "logs", "app.log")
ICONS = {
    "ok": os.path.join(BASE, "tray_ok.ico"),
    "warn": os.path.join(BASE, "tray_warn.ico"),
    "bad": os.path.join(BASE, "tray_bad.ico"),
}
EDGE = r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"
WINDOW_TITLE = "软路由线路监控"
STALE_AFTER = 90
MUTEX_NAME = "Local\\SoftRouterLineMonitor"
ERROR_ALREADY_EXISTS = 183


def log(msg):
    try:
        os.makedirs(os.path.dirname(LOG_PATH), exist_ok=True)
        with open(LOG_PATH, "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + msg + "\n")
    except Exception:
        pass


class App:
    def __init__(self, port, poll_interval=30, demo=False):
        self.port = port
        self.poll_interval = poll_interval
        self.demo = demo_mode.DemoEngine() if demo else None
        self.lock = threading.Lock()
        self.state = None
        self.last_error = None
        self.poll_count = 0
        self.stop = False
        self.refresh = threading.Event()
        self.labels = self._load_labels()
        self.tray = None

    @staticmethod
    def _load_labels():
        for p in (LABELS_PATH, LABELS_EXAMPLE_PATH):
            if os.path.isfile(p):
                try:
                    with open(p, encoding="utf-8") as f:
                        return json.load(f)
                except Exception as e:
                    log("读取 %s 失败：%s" % (p, e))
        return {}

    def snapshot(self):
        if self.demo:
            return self.demo.snapshot()
        with self.lock:
            st, err = self.state, self.last_error
        poll = {"interval": self.poll_interval, "count": self.poll_count, "last_error": err}
        if st is None:
            return {
                "ok": False, "error": err or "尚未完成首次轮询", "ts": None,
                "age": None, "stale": True, "lines": [], "tree": [], "router": {},
                "summary": {"total": 0, "online": 0, "bad": 0, "unknown": 0, "ecmp": 0},
                "switch": {"known": False, "ports": []},
                "pool": None,
                "poll": poll,
            }
        out = dict(st)
        out["age"] = int(time.time() - st["ts_epoch"])
        out["stale"] = out["age"] > STALE_AFTER
        out["poll"] = poll
        return out

    def request_refresh(self):
        self.refresh.set()

    def update_pool_cache(self, pool_data):
        if not isinstance(pool_data, dict):
            return
        pool_by_dev = {}
        for a in pool_data.get("accounts") or []:
            dv = a.get("dev")
            if a.get("status") == "active" and dv and dv != "-":
                pool_by_dev[dv] = a
        with self.lock:
            if self.state is not None:
                self.state["pool"] = pool_data
                for l in self.state.get("lines") or []:
                    pa = pool_by_dev.get(l["dev"])
                    l["pool_acct"] = pa
                    l["is_pool"] = bool(pa) or (l.get("acct", "") not in ("A", "B", ""))

    def log_event(self, msg):
        log(msg)

    def _poll_loop(self):
        prev = None
        while not self.stop:
            t0 = time.time()
            try:
                sc, bl = collect.parse(collect.fetch())
                st = topology.build(sc, bl, self.labels, prev=prev)
                prev = st
                with self.lock:
                    self.state, self.last_error = st, None
                history.append(st)
            except Exception as e:
                msg = "轮询失败：%s" % e
                with self.lock:
                    self.last_error = msg
                history.append({"ok": False, "error": msg})
                log(msg)
            self.poll_count += 1
            self._update_tray()
            self.refresh.wait(max(0.0, self.poll_interval - (time.time() - t0)))
            self.refresh.clear()

    def _update_tray(self):
        if self.tray is None:
            return
        with self.lock:
            st, err = self.state, self.last_error
        if err or st is None:
            self.tray.set_state("bad", "线路监控 · 轮询失败")
            return
        s = st["summary"]
        level = "warn" if (s["bad"] or s["unknown"]) else "ok"
        self.tray.set_state(level, "线路监控 · %d线 %d在线 %d异常 · %s"
                            % (s["total"], s["online"], s["bad"], st["ts"][11:]))

    def open_window(self):
        url = "http://127.0.0.1:%d/" % self.port
        if os.name == "nt" and os.path.isfile(EDGE):
            subprocess.Popen(
                [EDGE, "--app=" + url, "--window-size=1320,900"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
        else:
            webbrowser.open(url)

    def on_quit(self):
        self.stop = True
        if self.tray:
            self.tray.quit()
        log("收到退出指令")


def main():
    parser = argparse.ArgumentParser(description="校园网多线软路由监控面板")
    parser.add_argument("--demo", action="store_true", help="离线演示模式（使用模拟 10 线与假账号池数据）")
    parser.add_argument("--port", type=int, default=0, help="监听端口（默认读取 config.json；demo 默认 18766）")
    parser.add_argument("--no-tray", action="store_true", help="不启动系统托盘，仅运行本地 HTTP 服务")
    parser.add_argument("--open", action="store_true", help="启动后自动打开监控窗口")
    args = parser.parse_args()

    cfg = config.load()
    port = args.port or (18766 if args.demo else cfg["port"])
    use_tray = (not args.no_tray) and (os.name == "nt") and (not args.demo)

    mutex = None
    if use_tray:
        import ctypes
        from ctypes import wintypes
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.CreateMutexW.argtypes = [wintypes.LPVOID, wintypes.BOOL, wintypes.LPCWSTR]
        kernel32.CreateMutexW.restype = wintypes.HANDLE
        mutex = kernel32.CreateMutexW(None, False, MUTEX_NAME)
        if ctypes.get_last_error() == ERROR_ALREADY_EXISTS:
            log("已有实例在运行，本次退出")
            return 0

    app = App(port=port, poll_interval=cfg["poll_interval"], demo=args.demo)
    try:
        srv = server.make_server(app, port=port)
    except OSError as e:
        print("监听 127.0.0.1:%d 失败：%s" % (port, e), file=sys.stderr)
        return 1

    threading.Thread(target=srv.serve_forever, daemon=True).start()
    if not args.demo:
        threading.Thread(target=app._poll_loop, daemon=True).start()

    if args.open:
        threading.Timer(0.4, app.open_window).start()

    if use_tray:
        import tray
        app.tray = tray.Tray(ICONS, WINDOW_TITLE, app.open_window, app.request_refresh, app.on_quit)
        log("启动完成，监听 127.0.0.1:%d，轮询间隔 %d 秒" % (port, cfg["poll_interval"]))
        app.tray.run()
        srv.shutdown()
        log("已退出")
    else:
        mode = "演示模式" if args.demo else "无托盘模式"
        print("软路由线路监控（%s）已启动：http://127.0.0.1:%d/ （Ctrl+C 退出）" % (mode, port), flush=True)
        try:
            while not app.stop:
                time.sleep(0.5)
        except KeyboardInterrupt:
            pass
        finally:
            app.stop = True
            srv.shutdown()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
