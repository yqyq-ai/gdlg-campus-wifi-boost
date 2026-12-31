#!/bin/sh
# /usr/local/bin/glorytun-ctl.sh -- OpenWrt 多线池 Glorytun UDP 单流聚合控制器
# 铁律：绝不修改 main 默认路由与 /etc/config/network；支持热换号零断流与每日流量水位统计。

CONF_FILE="/etc/glorytun/bonding.conf"
PEER_IP="203.0.113.10"
PEER_PORT="5000"
LOCAL_PORT="5001"
LOCAL_PORT_AUTO_ROTATE="1"
LOCAL_PORT_MIN="5001"
LOCAL_PORT_MAX="5099"
LOCAL_PORT_FILE="/tmp/glorytun-local-port"
DEV="gt0"
TUN_IP="10.99.0.2/30"
PEER_TUN_NET="10.99.0.0/30"
KEYFILE="/etc/glorytun/key"
GT_BIN="/usr/local/bin/glorytun"
POOL_DEVS="eth0.4 eth0.4b eth0.4c eth0.4d eth0.4e eth0.4f"
RATE_TX="2800000"
RATE_RX="3500000"
SHAPE_MBPS=85
WARN_GB=8
HARD_LIMIT_GB=12

[ -f "$CONF_FILE" ] && . "$CONF_FILE" 2>/dev/null || true

EXCLUDE="/var/run/mwan-ecmp.exclude"
PIDFILE="/var/run/glorytun-gt0.pid"
LOGFILE="/var/log/glorytun-gt0.log"
STATE_DIR="/var/run/glorytun-paths"
TRAFFIC_RAM="/tmp/glorytun-traffic.state"
TRAFFIC_FLASH="/etc/glorytun/traffic-daily.state"

pick_local_port() {
    if [ "${LOCAL_PORT_AUTO_ROTATE:-1}" != "1" ]; then
        echo "$LOCAL_PORT"
        return 0
    fi
    _min="${LOCAL_PORT_MIN:-5001}"
    _max="${LOCAL_PORT_MAX:-5099}"
    _p=$(cat "$LOCAL_PORT_FILE" 2>/dev/null || echo $((_min - 1)))
    case "$_p" in *[!0-9]*|"") _p=$((_min - 1)) ;; esac
    _p=$((_p + 1))
    [ "$_p" -gt "$_max" ] && _p="$_min"
    [ "$_p" -lt "$_min" ] && _p="$_min"
    echo "$_p" > "$LOCAL_PORT_FILE"
    echo "$_p"
}

is_pool_dev() {
    case " $POOL_DEVS " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

get_dev_ip() {
    ip -4 -o addr show dev "$1" 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}'
}

is_running() {
    [ -f "$PIDFILE" ] || return 1
    _pid=$(cat "$PIDFILE" 2>/dev/null)
    [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && ip link show "$DEV" >/dev/null 2>&1
}

update_daily_traffic() {
    _force_flush="${1:-0}"
    _today=$(date +%Y-%m-%d)
    _now=$(date +%s)
    _cur_rx=0
    _cur_tx=0
    if [ -r "/sys/class/net/$DEV/statistics/rx_bytes" ]; then
        _cur_rx=$(cat "/sys/class/net/$DEV/statistics/rx_bytes" 2>/dev/null || echo 0)
        _cur_tx=$(cat "/sys/class/net/$DEV/statistics/tx_bytes" 2>/dev/null || echo 0)
    fi
    DAY_DATE=""
    DAY_RX=0
    DAY_TX=0
    LAST_RX=0
    LAST_TX=0
    LAST_SAVE=0
    if [ -f "$TRAFFIC_RAM" ]; then
        . "$TRAFFIC_RAM" 2>/dev/null || true
    elif [ -f "$TRAFFIC_FLASH" ]; then
        . "$TRAFFIC_FLASH" 2>/dev/null || true
    fi

    if [ "$DAY_DATE" != "$_today" ]; then
        DAY_DATE="$_today"
        DAY_RX=0
        DAY_TX=0
        LAST_RX="$_cur_rx"
        LAST_TX="$_cur_tx"
        _force_flush=1
    else
        _res=$(awk -v dr="$DAY_RX" -v dt="$DAY_TX" -v lr="$LAST_RX" -v lt="$LAST_TX" -v cr="$_cur_rx" -v ct="$_cur_tx" 'BEGIN{
            if (cr > 0 || ct > 0) {
                d_r = (cr >= lr) ? (cr - lr) : cr;
                d_t = (ct >= lt) ? (ct - lt) : ct;
                dr += d_r; dt += d_t; lr = cr; lt = ct;
            }
            printf "%.0f %.0f %.0f %.0f", dr, dt, lr, lt;
        }')
        set -- $_res
        DAY_RX="${1:-0}"
        DAY_TX="${2:-0}"
        LAST_RX="${3:-0}"
        LAST_TX="${4:-0}"
    fi

    _need_save=0
    if [ "$_force_flush" = "1" ] || [ $((_now - ${LAST_SAVE:-0})) -ge 600 ]; then
        LAST_SAVE="$_now"
        _need_save=1
    fi

    cat > "$TRAFFIC_RAM.tmp" <<EOF
DAY_DATE=$DAY_DATE
DAY_RX=$DAY_RX
DAY_TX=$DAY_TX
LAST_RX=$LAST_RX
LAST_TX=$LAST_TX
LAST_SAVE=$LAST_SAVE
EOF
    mv -f "$TRAFFIC_RAM.tmp" "$TRAFFIC_RAM"
    if [ "$_need_save" = "1" ]; then
        mkdir -p /etc/glorytun
        cp -f "$TRAFFIC_RAM" "$TRAFFIC_FLASH" 2>/dev/null || true
    fi
    DAY_USER_BYTES=$(awk -v r="$DAY_RX" -v t="$DAY_TX" 'BEGIN{printf "%.0f", r + t}')
    DAY_CLOUD_BYTES=$(awk -v u="$DAY_USER_BYTES" 'BEGIN{printf "%.0f", u * 2.125}')
}

apply_sysctl() {
    sysctl -w net.core.rmem_max=4194304 >/dev/null 2>&1 || true
    sysctl -w net.core.wmem_max=4194304 >/dev/null 2>&1 || true
    sysctl -w net.core.rmem_default=1048576 >/dev/null 2>&1 || true
    sysctl -w net.core.wmem_default=1048576 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.default.rp_filter=2 >/dev/null 2>&1 || true
    for _d in $POOL_DEVS; do
        [ -f "/proc/sys/net/ipv4/conf/$_d/rp_filter" ] && echo 2 > "/proc/sys/net/ipv4/conf/$_d/rp_filter" 2>/dev/null || true
    done
    [ -f "/proc/sys/net/ipv4/conf/$DEV/rp_filter" ] && echo 2 > "/proc/sys/net/ipv4/conf/$DEV/rp_filter" 2>/dev/null || true
}

apply_firewall() {
    iptables -C forwarding_rule -i br-lan -o "$DEV" -d "$PEER_TUN_NET" -j ACCEPT 2>/dev/null \
        || iptables -A forwarding_rule -i br-lan -o "$DEV" -d "$PEER_TUN_NET" -j ACCEPT
    iptables -t nat -C postrouting_rule -o "$DEV" -j MASQUERADE 2>/dev/null \
        || iptables -t nat -A postrouting_rule -o "$DEV" -j MASQUERADE
    iptables -t mangle -C POSTROUTING -o "$DEV" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1320 2>/dev/null \
        || iptables -t mangle -A POSTROUTING -o "$DEV" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1320
}

path_down_dev() {
    _dev="$1"
    is_pool_dev "$_dev" || return 0
    is_running || return 0
    mkdir -p "$STATE_DIR"
    _cur=$(get_dev_ip "$_dev")
    _old=$(cat "$STATE_DIR/$_dev.ip" 2>/dev/null || true)
    [ -n "$_old" ] && "$GT_BIN" path down "$_old" dev "$DEV" >/dev/null 2>&1 || true
    [ -n "$_cur" ] && [ "$_cur" != "$_old" ] && "$GT_BIN" path down "$_cur" dev "$DEV" >/dev/null 2>&1 || true
    : > "$STATE_DIR/$_dev.ip"
}

path_up_dev() {
    _dev="$1"
    is_pool_dev "$_dev" || return 0
    is_running || return 0
    if [ -f "$EXCLUDE" ] && grep -qxF "$_dev" "$EXCLUDE" 2>/dev/null; then
        path_down_dev "$_dev"
        return 0
    fi
    mkdir -p "$STATE_DIR"
    _cur=$(get_dev_ip "$_dev")
    [ -n "$_cur" ] || return 0
    _old=$(cat "$STATE_DIR/$_dev.ip" 2>/dev/null || true)
    [ -n "$_old" ] && [ "$_old" != "$_cur" ] && "$GT_BIN" path down "$_old" dev "$DEV" >/dev/null 2>&1 || true
    [ -f "/proc/sys/net/ipv4/conf/$_dev/rp_filter" ] && echo 2 > "/proc/sys/net/ipv4/conf/$_dev/rp_filter" 2>/dev/null || true
    "$GT_BIN" path up "$_cur" dev "$DEV" rate tx "$RATE_TX" rx "$RATE_RX" >/dev/null 2>&1
    echo "$_cur" > "$STATE_DIR/$_dev.ip"
}

sync_paths() {
    is_running || return 0
    _active_ips=""
    for _d in $POOL_DEVS; do
        if [ -f "$EXCLUDE" ] && grep -qxF "$_d" "$EXCLUDE" 2>/dev/null; then
            path_down_dev "$_d"
        else
            _ip=$(get_dev_ip "$_d")
            if [ -n "$_ip" ]; then
                path_up_dev "$_d"
                _active_ips="$_active_ips $_ip "
            else
                path_down_dev "$_d"
            fi
        fi
    done
    "$GT_BIN" path dev "$DEV" 2>/dev/null | awk '$1=="path" && $2=="UP" {print $4}' | while read -r _pip; do
        case "$_active_ips" in
            *" $_pip "*) ;;
            *) "$GT_BIN" path down "$_pip" dev "$DEV" >/dev/null 2>&1 || true ;;
        esac
    done
}

cmd_start() {
    [ -x "$GT_BIN" ] || { echo "ERROR: $GT_BIN missing" >&2; exit 1; }
    [ -f "$KEYFILE" ] || { echo "ERROR: $KEYFILE missing" >&2; exit 1; }
    mkdir -p /var/log "$STATE_DIR"
    apply_sysctl
    if ! is_running; then
        if [ -f "$PIDFILE" ]; then
            _oldpid=$(cat "$PIDFILE" 2>/dev/null)
            [ -n "$_oldpid" ] && kill "$_oldpid" 2>/dev/null || true
        fi
        LOCAL_PORT=$(pick_local_port)
        "$GT_BIN" bind 0.0.0.0 "$LOCAL_PORT" to "$PEER_IP" "$PEER_PORT" dev "$DEV" keyfile "$KEYFILE" >>"$LOGFILE" 2>&1 &
        echo $! > "$PIDFILE"
        _i=0
        while [ "$_i" -lt 30 ]; do
            ip link show "$DEV" >/dev/null 2>&1 && break
            sleep 1
            _i=$((_i + 1))
        done
    fi
    ip addr replace "$TUN_IP" dev "$DEV"
    ip link set dev "$DEV" mtu 1360 up
    [ -f "/proc/sys/net/ipv4/conf/$DEV/rp_filter" ] && echo 2 > "/proc/sys/net/ipv4/conf/$DEV/rp_filter" 2>/dev/null || true
    apply_firewall
    sync_paths
    update_daily_traffic 0
}

cmd_stop() {
    update_daily_traffic 1
    if [ -f "$PIDFILE" ]; then
        _pid=$(cat "$PIDFILE" 2>/dev/null)
        [ -n "$_pid" ] && kill "$_pid" 2>/dev/null || true
        : > "$PIDFILE"
    fi
}

cmd_status_json() {
    update_daily_traffic 0
    if ! is_running; then
        printf '{"running":false,"dev":"%s","peer":"%s","up_ok":0,"total":0,"day_date":"%s","day_user_bytes":%s,"day_cloud_bytes":%s,"warn_gb":%s,"crit_gb":%s,"shape_mbps":%s}\n' \
            "$DEV" "$PEER_IP" "$DAY_DATE" "$DAY_USER_BYTES" "$DAY_CLOUD_BYTES" "$WARN_GB" "$HARD_LIMIT_GB" "$SHAPE_MBPS"
        return 0
    fi
    _ok=$("$GT_BIN" path dev "$DEV" 2>/dev/null | grep -c '^path UP OK ' || true)
    _all=$("$GT_BIN" path dev "$DEV" 2>/dev/null | grep -c '^path UP ' || true)
    printf '{"running":true,"dev":"%s","peer":"%s","up_ok":%s,"total":%s,"day_date":"%s","day_user_bytes":%s,"day_cloud_bytes":%s,"warn_gb":%s,"crit_gb":%s,"shape_mbps":%s}\n' \
        "$DEV" "$PEER_IP" "${_ok:-0}" "${_all:-0}" "$DAY_DATE" "$DAY_USER_BYTES" "$DAY_CLOUD_BYTES" "$WARN_GB" "$HARD_LIMIT_GB" "$SHAPE_MBPS"
}

cmd_status() {
    update_daily_traffic 0
    if ! is_running; then
        echo "glorytun($DEV): STOPPED (today ${DAY_DATE}: user=${DAY_USER_BYTES}B cloud_est=${DAY_CLOUD_BYTES}B)"
        return 1
    fi
    echo "=== SHOW ==="
    "$GT_BIN" show dev "$DEV"
    echo "=== PATHS ==="
    "$GT_BIN" path dev "$DEV"
    echo "=== DAILY TRAFFIC ($DAY_DATE) ==="
    awk -v u="$DAY_USER_BYTES" -v c="$DAY_CLOUD_BYTES" -v w="$WARN_GB" -v h="$HARD_LIMIT_GB" \
        'BEGIN{printf "user=%.3f GB  cloud_bidir_est=%.3f GB (warn=%sGB crit=%sGB)\n", u/1073741824, c/1073741824, w, h}'
}

case "${1:-status}" in
    start)       cmd_start ;;
    stop)        cmd_stop ;;
    restart)     cmd_stop; sleep 1; cmd_start ;;
    firewall)    apply_firewall ;;
    sync)        sync_paths ;;
    path-up)     path_up_dev "$2" ;;
    path-down)   path_down_dev "$2" ;;
    status)      cmd_status ;;
    status-json) cmd_status_json ;;
    *)
        echo "Usage: $0 {start|stop|restart|sync|firewall|path-up <dev>|path-down <dev>|status|status-json}" >&2
        exit 1
        ;;
esac
