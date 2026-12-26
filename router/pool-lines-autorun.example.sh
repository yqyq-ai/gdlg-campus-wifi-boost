#!/bin/sh
# ============================================================
#  账号池专用线路统一开机自愈脚本（全部挂在墙口③ eth0.4 下）
#  特点：
#    1. 物理隔离：只动 eth0.4 下的池线，绝不碰墙口①/②的 A/B 主力线
#    2. 常驻 DHCP 续租：统一调用 /etc/mwan-dhcp-start.sh（绝不 -q 退出，绝不写默认路由）
#    3. 零顶号认证：统一走 /root/raas-pool.sh（上号前观察者复查 others）
#    4. 铁律兜底：trap EXIT 无条件确保 main 表有默认路由
# ============================================================

PARENT=eth0.4
GW=10.10.0.1
LOG=/tmp/pool-lines-autorun.log
EXCLUDE=/var/run/mwan-ecmp.exclude

# 池子 macvlan 清单（全部挂在墙口③ eth0.4 下，共 6 条池线）
POOL_LINES="
eth0.4b:02:00:00:00:03:02
eth0.4c:02:00:00:00:03:03
eth0.4d:02:00:00:00:03:04
eth0.4e:02:00:00:00:03:05
eth0.4f:02:00:00:00:03:06
"

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

ensure_default_route() {
    _n=$(ip route show default 2>/dev/null | grep -c '^default')
    if [ "$_n" -ge 1 ]; then
        return 0
    fi
    log "★ 默认路由缺失（条数=$_n），执行应急恢复"
    /etc/mwan-ecmp.sh
    _n=$(ip route show default 2>/dev/null | grep -c '^default')
    if [ "$_n" -lt 1 ]; then
        _d=""
        for c in eth1 eth0.3; do
            [ -n "$(ip -4 addr show dev "$c" 2>/dev/null | awk '/inet /{print $2; exit}')" ] || continue
            ping -I "$c" -c 1 -W 2 "$GW" >/dev/null 2>&1 && { _d=$c; break; }
        done
        [ -n "$_d" ] || _d=eth1
        log "★ 硬兜底：单线 via $GW dev $_d"
        ip route replace default via "$GW" dev "$_d" 2>>"$LOG"
    fi
}
trap ensure_default_route EXIT INT TERM

if ! lsmod | grep -q '^macvlan'; then
    modprobe macvlan 2>/dev/null
    lsmod | grep -q '^macvlan' || { log "macvlan 模块加载失败，退出"; exit 0; }
fi

# 1. 等待父口 eth0.4 就绪（最多 90s，给 eth04-autorun.sh 留足时间）
_n=0
while [ "$_n" -lt 45 ]; do
    ip -4 addr show dev "$PARENT" 2>/dev/null | grep -q 'inet ' && break
    sleep 2
    _n=$((_n + 1))
done
if ! ip -4 addr show dev "$PARENT" 2>/dev/null | grep -q 'inet '; then
    log "$PARENT 90s 无 IPv4，放弃启动池线（主力线照常）"
    exit 0
fi

# 2. 逐条建口 + 常驻 DHCP + 零顶号认证
for entry in $POOL_LINES; do
    DEV="${entry%%:*}"
    MAC="${entry#*:}"
    [ -n "$DEV" ] && [ -n "$MAC" ] || continue

    if [ ! -d "/sys/class/net/$DEV" ]; then
        if ! ip link add link "$PARENT" name "$DEV" type macvlan mode bridge 2>>"$LOG"; then
            log "[$DEV] 创建 macvlan 失败，跳过"
            continue
        fi
        ip link set "$DEV" address "$MAC" 2>>"$LOG"
        ip link set "$DEV" up 2>>"$LOG"
        log "[$DEV] 已创建 ($MAC)"
    else
        ip link set "$DEV" up 2>>"$LOG"
    fi

    echo 0 > "/proc/sys/net/ipv4/conf/$DEV/arp_filter"   2>/dev/null
    echo 1 > "/proc/sys/net/ipv4/conf/$DEV/arp_ignore"   2>/dev/null
    echo 2 > "/proc/sys/net/ipv4/conf/$DEV/arp_announce" 2>/dev/null
    echo 2 > "/proc/sys/net/ipv4/conf/$DEV/rp_filter"    2>/dev/null

    # 先写排除避免未认证流量进入 ECMP
    grep -qxF "$DEV" "$EXCLUDE" 2>/dev/null || { mkdir -p /var/run; echo "$DEV" >> "$EXCLUDE"; }

    if [ -x /etc/mwan-dhcp-start.sh ]; then
        _dh=$(/etc/mwan-dhcp-start.sh "$DEV" --request-current --wait 20 2>&1)
        log "[$DEV] DHCP: $_dh"
    fi

    if ! ip -4 addr show dev "$DEV" 2>/dev/null | grep -q 'inet '; then
        log "[$DEV] DHCP 无地址，暂留排除"
        continue
    fi

    # 刷新源路由表（此时仍在 exclude 中，不影响主 ECMP）
    /etc/mwan-ecmp.sh >/dev/null 2>&1

    # 零顶号认证（已绑定则走 handle-drop 复查，未绑定则自动挑纯空号）
    if [ -x /root/raas-pool.sh ]; then
        if [ -f "/etc/raas-pool/bind-${DEV}.conf" ]; then
            _pr=$(/root/raas-pool.sh handle-drop "$DEV" 2>&1 | tail -n 1)
        else
            _pr=$(/root/raas-pool.sh assign-free "$DEV" 2>&1 | tail -n 1)
        fi
        log "[$DEV] 池认证：$_pr"
    fi
done

/etc/mwan-ecmp.sh >/dev/null 2>&1
log "=== 池线开机自愈完成：$(ip route show default | tr '\n' ' ') ==="
exit 0
