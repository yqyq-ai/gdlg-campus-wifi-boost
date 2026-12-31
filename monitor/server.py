"""本地小服务：只监听 127.0.0.1，提供页面与 /api/state、/api/history、/api/refresh、/api/escort、/api/bond、/api/pool/*。"""
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import history
import pool_rpc

BASE = os.path.dirname(os.path.abspath(__file__))
WEB = os.path.join(BASE, "web")
PORT = 18765

_CTYPE = {
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
}


class Handler(BaseHTTPRequestHandler):
    server_version = "LineMonitor/2.1"

    def log_message(self, fmt, *args):
        pass

    def _send(self, code, body, ctype):
        data = body if isinstance(body, bytes) else body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _is_local_request(self):
        port = self.server.server_address[1]
        host = (self.headers.get("Host") or "").strip().lower()
        allowed_hosts = ("127.0.0.1:%d" % port, "localhost:%d" % port)
        if host and host not in allowed_hosts:
            return False
        origin = (self.headers.get("Origin") or "").strip().lower()
        if origin and origin not in ("http://" + h for h in allowed_hosts):
            return False
        return True

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/api/state":
            self._send(200, json.dumps(self.server.app.snapshot(), ensure_ascii=False),
                       "application/json; charset=utf-8")
            return
        if path == "/api/history":
            data = self.server.app.demo.history() if self.server.app.demo else history.recent()
            self._send(200, json.dumps(data, ensure_ascii=False),
                       "application/json; charset=utf-8")
            return
        if path == "/api/pool/retired":
            if self.server.app.demo:
                self._send(200, json.dumps(self.server.app.demo.retired(), ensure_ascii=False),
                           "application/json; charset=utf-8")
                return
            try:
                data = pool_rpc.fetch_retired()
                self._send(200, json.dumps({"ok": True, "retired": data.get("retired", [])}, ensure_ascii=False),
                           "application/json; charset=utf-8")
            except Exception as e:
                self._send(500, json.dumps({"ok": False, "error": str(e)}, ensure_ascii=False),
                           "application/json; charset=utf-8")
            return
        name = "index.html" if path in ("/", "/index.html") else path.lstrip("/")
        if "/" in name or "\\" in name or name.startswith("."):
            self._send(404, "not found", "text/plain; charset=utf-8")
            return
        fp = os.path.join(WEB, name)
        if not os.path.isfile(fp):
            self._send(404, "not found", "text/plain; charset=utf-8")
            return
        with open(fp, "rb") as f:
            body = f.read()
        self._send(200, body, _CTYPE.get(os.path.splitext(name)[1], "application/octet-stream"))

    def do_POST(self):
        if not self._is_local_request():
            self._send(403, '{"ok":false,"error":"forbidden origin"}', "application/json; charset=utf-8")
            return
        path = self.path.split("?", 1)[0]
        if path == "/api/refresh":
            self.server.app.request_refresh()
            self._send(200, '{"ok":true}', "application/json; charset=utf-8")
            return
        if path == "/api/escort":
            try:
                n = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(n).decode("utf-8", "replace")) if 0 < n <= 4096 else {}
                mode = str(body.get("mode") or "").strip()
                res = self.server.app.set_escort_mode(mode)
                self._send(200, json.dumps(res, ensure_ascii=False), "application/json; charset=utf-8")
            except ValueError as e:
                self._send(400, json.dumps({"ok": False, "error": str(e), "message": str(e)}, ensure_ascii=False),
                           "application/json; charset=utf-8")
            except Exception as e:
                self._send(500, json.dumps({"ok": False, "error": str(e), "message": "切换游戏护航失败：" + str(e)}, ensure_ascii=False),
                           "application/json; charset=utf-8")
            return
        if path == "/api/bond":
            try:
                n = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(n).decode("utf-8", "replace")) if 0 < n <= 4096 else {}
                if "enabled" not in body:
                    raise ValueError("缺少 enabled 参数")
                res = self.server.app.set_bond_enabled(bool(body["enabled"]))
                self._send(200, json.dumps(res, ensure_ascii=False), "application/json; charset=utf-8")
            except ValueError as e:
                self._send(400, json.dumps({"ok": False, "error": str(e), "message": str(e)}, ensure_ascii=False),
                           "application/json; charset=utf-8")
            except Exception as e:
                self._send(500, json.dumps({"ok": False, "error": str(e), "message": "切换单流聚合失败：" + str(e)}, ensure_ascii=False),
                           "application/json; charset=utf-8")
            return
        if path == "/api/pool/action":
            try:
                n = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                n = 0
            if n <= 0 or n > 4096:
                self._send(400, '{"ok":false,"error":"请求体无效"}', "application/json; charset=utf-8")
                return
            try:
                raw = self.rfile.read(n).decode("utf-8", "replace")
                body = json.loads(raw)
                action = str(body.get("action") or "").strip()
                if self.server.app.demo:
                    res = self.server.app.demo.action(action, body)
                else:
                    res = pool_rpc.run_action(action, body)
            except ValueError as e:
                self._send(400, json.dumps({"ok": False, "error": str(e), "message": str(e)}, ensure_ascii=False),
                           "application/json; charset=utf-8")
                return
            except Exception as e:
                self._send(500, json.dumps({"ok": False, "error": str(e), "message": "执行异常：" + str(e)}, ensure_ascii=False),
                           "application/json; charset=utf-8")
                return
            if not self.server.app.demo:
                if res.get("pool"):
                    self.server.app.update_pool_cache(res["pool"])
                if action in ("reauth", "swap", "remove", "restore", "add", "release", "set-mode", "patrol"):
                    self.server.app.request_refresh()
                if hasattr(self.server.app, "log_event"):
                    self.server.app.log_event("账号池操作[%s] ok=%s: %s" % (action, res["ok"], res["message"]))
            self._send(200, json.dumps(res, ensure_ascii=False), "application/json; charset=utf-8")
            return
        self._send(404, "not found", "text/plain; charset=utf-8")


def make_server(app, port=PORT):
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    srv.app = app
    return srv
