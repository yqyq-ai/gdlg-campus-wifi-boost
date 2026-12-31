"""通过受限专用 SSH 密钥调用路由器 /root/pool-rpc.sh 执行账号池操作。"""
import json
import os
import re
import subprocess
import threading

import config

DEV_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9._-]{0,20}$")
PID_RE = re.compile(r"^P[0-9]{1,4}$")
USER_RE = re.compile(r"^[0-9A-Za-z._-]{4,32}$")

_LOCK = threading.Lock()


def _exec(remote_cmd, stdin_text=None, timeout=60):
    cfg = config.load()
    if not os.path.isfile(cfg["pool_key"]):
        raise RuntimeError("找不到账号池专用密钥：%s" % cfg["pool_key"])
    cmd = [
        cfg["ssh_bin"], "-T", "-i", cfg["pool_key"],
        "-o", "BatchMode=yes",
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=yes",
        "-o", "UserKnownHostsFile=" + cfg["known_hosts"],
        "-o", "ConnectTimeout=10",
        cfg["host"],
        remote_cmd,
    ]
    kw = {}
    if hasattr(subprocess, "CREATE_NO_WINDOW"):
        kw["creationflags"] = subprocess.CREATE_NO_WINDOW
    p = subprocess.run(
        cmd,
        input=stdin_text.encode("utf-8") if stdin_text is not None else None,
        stdin=subprocess.DEVNULL if stdin_text is None else None,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
        **kw,
    )
    out = p.stdout.decode("utf-8", "replace").strip()
    err = p.stderr.decode("utf-8", "replace").strip()
    return p.returncode, out, err


def fetch_status(timeout=15):
    rc, out, err = _exec("status", timeout=timeout)
    if rc != 0 or not out:
        raise RuntimeError(err or out or ("status 返回码 %d" % rc))
    return json.loads(out)


def fetch_retired(timeout=15):
    rc, out, err = _exec("retired", timeout=timeout)
    if rc != 0 or not out:
        raise RuntimeError(err or out or ("retired 返回码 %d" % rc))
    return json.loads(out)


def game_escort(cmd, reason="", timeout=25):
    """调用受限 RPC /root/pool-rpc.sh game-escort on|off|renew|status [reason]。"""
    if cmd not in ("on", "off", "renew", "status"):
        raise ValueError("无效的 game-escort 指令")
    remote = ("game-escort %s %s" % (cmd, reason)).strip()
    with _LOCK:
        rc, out, err = _exec(remote, timeout=timeout)
    if rc != 0:
        msg = err or out or ("game-escort 返回码 %d" % rc)
        if "escort_not_installed" in msg or "forbidden" in msg:
            raise RuntimeError("路由器尚未安装游戏护航插件（详见 docs/05-plugin-game-escort.md）")
        if "no_other_wan_online" in msg:
            raise RuntimeError("安全阀拦截：其余线路无在线备用，拒绝独占护航线以防全屋断网")
        if "escort_dev_no_ip" in msg or "eth1_no_ip" in msg or "escort_table_missing" in msg or "table101_missing" in msg:
            raise RuntimeError("护航线路当前未就绪（无 IP 或缺少对应源路由表）")
        raise RuntimeError(msg)
    return json.loads(out) if out else {"active": cmd in ("on", "renew")}


def bond_switch(cmd, timeout=25):
    """调用受限 RPC /root/pool-rpc.sh bond-switch on|off|status。"""
    if cmd not in ("on", "off", "status"):
        raise ValueError("无效的 bond-switch 指令")
    with _LOCK:
        rc, out, err = _exec("bond-switch " + cmd, timeout=timeout)
    if rc != 0:
        msg = err or out or ("bond-switch 返回码 %d" % rc)
        if "bond_not_installed" in msg or "forbidden" in msg:
            raise RuntimeError("路由器尚未安装国内单流聚合插件（详见 docs/04-plugin-cloud-bonding.md）")
        raise RuntimeError(msg)
    return json.loads(out) if out else {"running": cmd == "on"}


def _format_summary(action, rc, out, err):
    text = out or err or ""
    last = text.splitlines()[-1] if text else ""
    if rc == 0:
        if action == "set-mode":
            return "已切换为：自动换号模式" if "auto" in last else "已切换为：手动换号模式"
        if action == "patrol":
            return "主动巡检完成：%s" % last
        if action == "check":
            lines = [l for l in text.splitlines() if l.strip()]
            retired_n = sum(1 for l in lines if "status=retired" in l)
            if retired_n:
                return "体检完成（共 %d 条，自动移出 %d 个占满账号）" % (len(lines), retired_n)
            return "体检完成（共 %d 条，均正常）" % len(lines)
        if action == "reauth":
            return "安全重连成功：%s" % last
        if action == "swap":
            return "换号成功：%s" % last
        if action == "release":
            return "复查解锁完成：%s" % (last or "已更新")
        if action == "remove":
            return "已移出活跃池并归档：%s" % last
        if action == "restore":
            return "已从归档恢复回活跃池：%s" % last
        if action == "add":
            return "新增账号成功：%s" % last
        return last or "操作成功"

    if "keepalive_protected" in text:
        return "已拦截：主力死保线路（A/B）不允许通过账号池操作"
    if "POOL_RETIRED" in text:
        return "检测到号主占满或账号已到期，已自动移出账号池（%s）" % last
    if "POOL_BUSY" in text:
        return "号主两台设备在线，已礼让拒绝登录（%s）" % last
    if "POOL_EMPTY" in text:
        return "账号池中暂无可用干净备用号（%s）" % last
    if "already_in_pool" in text:
        return "该学号已在活跃账号池中"
    if "active_on_" in text:
        return "该账号正在线路上使用，请先换号或使用「换号移出」"
    return last or ("操作失败（退出码 %d）" % rc)


def run_action(action, params):
    params = params or {}
    stdin_text = None
    timeout = 45

    if action == "set-mode":
        mode = str(params.get("mode", "")).strip()
        if mode not in ("auto", "manual"):
            raise ValueError("无效的换号模式（仅支持 auto / manual）")
        remote = "set-mode " + mode
        timeout = 15
    elif action == "patrol":
        remote = "patrol"
        timeout = 90
    elif action == "check":
        target = str(params.get("target", "all")).strip()
        if target != "all" and not PID_RE.match(target):
            raise ValueError("无效的体检目标")
        remote = "check " + target
        timeout = 90 if target == "all" else 25
    elif action == "reauth":
        dev = str(params.get("dev", "")).strip()
        if not DEV_RE.match(dev):
            raise ValueError("无效的设备名")
        remote = "reauth " + dev
        timeout = 40
    elif action == "swap":
        dev = str(params.get("dev", "")).strip()
        target = str(params.get("target", "")).strip()
        if not DEV_RE.match(dev):
            raise ValueError("无效的设备名")
        if target and not PID_RE.match(target):
            raise ValueError("无效的目标账号 ID")
        remote = ("swap %s %s" % (dev, target)).strip()
        timeout = 60
    elif action == "release":
        target = str(params.get("target", "all")).strip()
        if target != "all" and not PID_RE.match(target):
            raise ValueError("无效的解锁目标")
        remote = "release " + target
        timeout = 45
    elif action == "remove":
        pid = str(params.get("id", "")).strip()
        mode = str(params.get("mode", "")).strip()
        if not PID_RE.match(pid):
            raise ValueError("无效的账号 ID")
        if mode not in ("", "swap", "force"):
            raise ValueError("无效的移除模式")
        remote = ("remove %s %s" % (pid, mode)).strip()
        timeout = 60 if mode == "swap" else 25
    elif action == "restore":
        pid = str(params.get("id", "")).strip()
        if not PID_RE.match(pid):
            raise ValueError("无效的账号 ID")
        remote = "restore " + pid
        timeout = 20
    elif action == "add":
        user = str(params.get("user", "")).strip()
        password = str(params.get("password", "")).replace("\t", "").replace("\r", "").replace("\n", "")
        note = str(params.get("note", "面板新增")).replace("\t", " ").replace("\r", "").replace("\n", "").strip() or "面板新增"
        if not USER_RE.match(user):
            raise ValueError("学号格式不正确（需 4~32 位字母数字）")
        if not password or len(password) > 64:
            raise ValueError("密码不能为空且不超过 64 位")
        remote = "add"
        stdin_text = "%s\t%s\t%s\n" % (user, password, note)
        timeout = 20
    else:
        raise ValueError("不支持的操作：%s" % action)

    with _LOCK:
        rc, out, err = _exec(remote, stdin_text=stdin_text, timeout=timeout)
        fresh_pool = None
        try:
            fresh_pool = fetch_status(timeout=15)
        except Exception:
            fresh_pool = None

    return {
        "ok": rc == 0,
        "code": rc,
        "action": action,
        "message": _format_summary(action, rc, out, err),
        "output": out or err,
        "pool": fresh_pool,
    }
