#!/bin/sh
# /usr/local/bin/bond-quota-guard.sh -- 国内单流聚合双水位自动换挡守护
# 0 <= bidir < MEDIA_LIMIT_GB              -> tier=boost     (弹性影音 + 核心单流全走聚合)
# MEDIA_LIMIT_GB <= bidir < HARD_LIMIT_GB  -> tier=media_off (影音回退本地多线直连，保留核心单流)
# bidir >= HARD_LIMIT_GB                   -> tier=all_off   (全线回退直连，防云厂商 FUP 限速)
# 次日 00:00 自动归零恢复极速档；同一档位内不覆盖用户手动切换。

set -u

CONF_FILE="/etc/glorytun/bonding.conf"
API_BASE="http://127.0.0.1:9090"
MEDIA_LIMIT_GB="10"
HARD_LIMIT_GB="12"
GRP_MEDIA_ENC="DomesticMedia"
GRP_BOND_ENC="SingleStreamBond"
TARGET_BOND_AUTO="AutoBond"
TARGET_MEDIA_BOND="SingleStreamBond"

[ -f "$CONF_FILE" ] && . "$CONF_FILE" 2>/dev/null || true

TRAFFIC_RAM="/tmp/glorytun-traffic.state"
STATE_FILE="/tmp/bond-quota-guard.state"
LOG_FILE="/tmp/bond-quota-guard.log"

log_msg() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE"
}

calc_tier() {
    awk -v g="$1" -v m="$MEDIA_LIMIT_GB" -v h="$HARD_LIMIT_GB" 'BEGIN{
        if (g + 0 >= h + 0) print "all_off";
        else if (g + 0 >= m + 0) print "media_off";
        else print "boost";
    }'
}

set_proxy() {
    _enc="$1"
    _target="$2"
    _code=$(curl -sS --max-time 3 -o /dev/null -w "%{http_code}" \
        -X PUT "${API_BASE}/proxies/${_enc}" \
        -H "Content-Type: application/json" \
        -d "{\"name\":\"${_target}\"}" 2>/dev/null || echo "000")
    [ "$_code" = "204" ]
}

read_traffic() {
    /usr/local/bin/glorytun-ctl.sh status-json >/dev/null 2>&1 || true
    DAY_DATE=""
    DAY_RX=0
    DAY_TX=0
    [ -f "$TRAFFIC_RAM" ] && . "$TRAFFIC_RAM" 2>/dev/null || true
    [ -z "$DAY_DATE" ] && DAY_DATE=$(date +%Y-%m-%d)
    BIDIR_GB=$(awk -v r="${DAY_RX:-0}" -v t="${DAY_TX:-0}" 'BEGIN{printf "%.3f", ((r + t) * 2.125) / 1073741824}')
    USER_GB=$(awk -v r="${DAY_RX:-0}" -v t="${DAY_TX:-0}" 'BEGIN{printf "%.3f", (r + t) / 1073741824}')
}

cmd="${1:-run}"

case "$cmd" in
    test)
        sim_gb="${2:-0}"
        tier=$(calc_tier "$sim_gb")
        echo "sim_bidir_gb=${sim_gb} -> tier=${tier} (media_limit=${MEDIA_LIMIT_GB}GB, hard_limit=${HARD_LIMIT_GB}GB)"
        exit 0
        ;;
    status)
        read_traffic
        tier=$(calc_tier "$BIDIR_GB")
        LAST_DATE=""
        LAST_TIER=""
        [ -f "$STATE_FILE" ] && . "$STATE_FILE" 2>/dev/null || true
        echo "date=${DAY_DATE} user_gb=${USER_GB} bidir_gb=${BIDIR_GB} calc_tier=${tier} saved_date=${LAST_DATE:-none} saved_tier=${LAST_TIER:-none}"
        echo "limits: media_off=${MEDIA_LIMIT_GB}GB all_off=${HARD_LIMIT_GB}GB"
        exit 0
        ;;
esac

read_traffic
CUR_TIER=$(calc_tier "$BIDIR_GB")

LAST_DATE=""
LAST_TIER=""
[ -f "$STATE_FILE" ] && . "$STATE_FILE" 2>/dev/null || true

if [ "$DAY_DATE" = "$LAST_DATE" ] && [ "$CUR_TIER" = "$LAST_TIER" ]; then
    exit 0
fi

_ver=$(curl -sS --max-time 2 "${API_BASE}/version" 2>/dev/null || true)
[ -z "$_ver" ] && exit 0

ok=1
case "$CUR_TIER" in
    boost)
        set_proxy "$GRP_BOND_ENC" "$TARGET_BOND_AUTO" || ok=0
        set_proxy "$GRP_MEDIA_ENC" "$TARGET_MEDIA_BOND" || ok=0
        ;;
    media_off)
        set_proxy "$GRP_BOND_ENC" "$TARGET_BOND_AUTO" || ok=0
        set_proxy "$GRP_MEDIA_ENC" "DIRECT" || ok=0
        ;;
    all_off)
        set_proxy "$GRP_MEDIA_ENC" "DIRECT" || ok=0
        set_proxy "$GRP_BOND_ENC" "DIRECT" || ok=0
        ;;
esac

if [ "$ok" = "1" ]; then
    cat > "${STATE_FILE}.tmp" <<EOF
LAST_DATE=${DAY_DATE}
LAST_TIER=${CUR_TIER}
EOF
    mv -f "${STATE_FILE}.tmp" "$STATE_FILE"
    log_msg "SWITCH date=${DAY_DATE} bidir=${BIDIR_GB}GB (user=${USER_GB}GB) ${LAST_TIER:-init} -> ${CUR_TIER}"
else
    log_msg "WARN switch failed for tier=${CUR_TIER} bidir=${BIDIR_GB}GB"
fi
