#!/bin/sh
# ============================================================
#  多线软路由常驻 DHCP 启动器（单实例幂等，供现有手建线与未来新线共用）
#
#  用法：
#    /etc/mwan-dhcp-start.sh <dev> [--wait <秒>] [--request-current] [--no-posthook] [--restart]
#
#  示例：
#    /etc/mwan-dhcp-start.sh eth1b --wait 15                  # 拿全新 IP 并常驻续租
#    /etc/mwan-dhcp-start.sh eth0.3b --request-current --wait 15  # 尝试保留当前健康 IP 并常驻续租
#    /etc/mwan-dhcp-start.sh eth1c --wait 15 --no-posthook    # 加线脚本自管认证时使用
# ============================================================

DEV="$1"
shift 2>/dev/null || true

WAIT_SEC=15
REQ_CUR=0
NO_POST=0
RESTART=0

while [ $# -gt 0 ]; do
    case "$1" in
        --wait) WAIT_SEC="$2"; shift 2 ;;
        --request-current) REQ_CUR=1; shift ;;
        --no-posthook) NO_POST=1; shift ;;
        --restart) RESTART=1; shift ;;
        *) shift ;;
    esac
done

[ -n "$DEV" ] || { echo "用法: $0 <dev> [--wait N] [--request-current] [--no-posthook] [--restart]" >&2; exit 1; }
case "$DEV" in
    lo|br-*|lan|lan[0-9]*)
        echo "错误: 拒绝操作管理网桥或 LAN/回环接口 ($DEV)，防止管理失联" >&2
        exit 1
        ;;
esac
[ -d "/sys/class/net/$DEV" ] || { echo "错误: 接口 $DEV 不存在" >&2; exit 1; }

LEASE_SCRIPT=/etc/mwan-dhcp-lease.sh
PIDFILE="/var/run/udhcpc-${DEV}.pid"
LEASEFILE="/var/run/mwan-dhcp-${DEV}.lease"
UDHCPC_LOG="/tmp/udhcpc-${DEV}.log"

[ -x "$LEASE_SCRIPT" ] || { echo "错误: 缺少可执行脚本 $LEASE_SCRIPT" >&2; exit 1; }

# 检查是否已有活着的 udhcpc 实例
is_running() {
    [ -f "$PIDFILE" ] || return 1
    _p=$(cat "$PIDFILE" 2>/dev/null)
    [ -n "$_p" ] && [ -d "/proc/$_p" ] || return 1
    tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q "udhcpc.*-i $DEV"
}

if is_running; then
    _p=$(cat "$PIDFILE" 2>/dev/null)
    if [ "$RESTART" = "1" ]; then
        kill "$_p" 2>/dev/null
        sleep 1
    else
        echo "OK $DEV udhcpc 已在运行 (PID $_p)"
        exit 0
    fi
fi

ip link set "$DEV" up 2>/dev/null

REQ_OPT=""
if [ "$REQ_CUR" = "1" ]; then
    _cur=$(ip -4 addr show dev "$DEV" 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
    [ -n "$_cur" ] && REQ_OPT="-r $_cur"
fi

# 记下旧租约更新时间，用来判断本次是否拿到新事件
_before=""
[ -f "$LEASEFILE" ] && _before=$(cat "$LEASEFILE" 2>/dev/null)

# 启动常驻 udhcpc（不带 -q、不带 -R，-t 0 无限重试，后台每 30 分钟自动续租）
nohup udhcpc -f -t 0 -T 2 -A 10 \
    -i "$DEV" \
    -p "$PIDFILE" \
    -s "$LEASE_SCRIPT" \
    -x "hostname:$DEV" \
    $REQ_OPT \
    >> "$UDHCPC_LOG" 2>&1 </dev/null &

# 等进程登记 pidfile 与拿到租约
_i=0
while [ "$_i" -lt "$WAIT_SEC" ]; do
    if [ -f "$LEASEFILE" ]; then
        _now=$(cat "$LEASEFILE" 2>/dev/null)
        if [ -n "$_now" ] && [ "$_now" != "$_before" ]; then
            _ip=$(awk -F= '/^IP=/{print $2; exit}' "$LEASEFILE")
            _lease=$(awk -F= '/^LEASE=/{print $2; exit}' "$LEASEFILE")
            _pid=$(cat "$PIDFILE" 2>/dev/null)
            echo "OK $DEV PID=${_pid:-?} IP=${_ip:-?} LEASE=${_lease:-?}s"
            exit 0
        fi
    fi
    sleep 1
    _i=$((_i + 1))
done

_pid=$(cat "$PIDFILE" 2>/dev/null)
_ip=$(ip -4 addr show dev "$DEV" 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
echo "WARN $DEV 等待 ${WAIT_SEC}s 内未见新租约事件 (PID=${_pid:-?} 当前IP=${_ip:-无}，常驻 udhcpc 仍在后台重试)"
exit 0
