#!/bin/sh
# /usr/local/bin/game-escort.sh -- OpenWrt 游戏物理隔离护航引擎（全内存态，断联自愈）
# 职责：
#   1. 为主力 PC 独占指定物理线路 (table 101)，按位 fwmark 0x200/0x200 (pref 90)
#   2. 自动绕过内网 / 组播 / 可选外部中继网段
#   3. 防断网安全阀：其余线路至少 1 条在线才允许将独占口移出全局 ECMP
#   4. 15 分钟心跳租约：超时由 raas-guard.sh 巡检自动释放并回 ECMP
#   5. 幂等+原子规则更新：renew 时规则完整则零改动不清空链，消除续期断流空窗

CONF_FILE="/etc/game-escort.conf"
PC_IP="192.168.1.100"
ESCORT_DEV="eth1"
ESCORT_TABLE="101"
RULE_PREF="90"
MARK_VAL="0x200"
LEASE_SEC=900
EXTRA_BYPASS_CIDRS=""

[ -f "$CONF_FILE" ] && . "$CONF_FILE" 2>/dev/null || true

EXCLUDE="/var/run/mwan-ecmp.exclude"
STATE_FILE="/var/run/game-escort.state"
GUARD_LOG="/tmp/raas_guard.log"

sanitize_reason() {
    printf '%s' "${1:-manual}" | tr -cd 'a-zA-Z0-9._:-' | cut -c1-64
}

load_state() {
    ACTIVE=0
    SINCE=0
    EXPIRES=0
    REASON=""
    [ -f "$STATE_FILE" ] && . "$STATE_FILE" 2>/dev/null || true
}

save_state() {
    cat > "$STATE_FILE" <<EOF
ACTIVE=$1
DEV=$ESCORT_DEV
PC_IP=$PC_IP
SINCE=$2
EXPIRES=$3
REASON=$4
EOF
}

is_active_valid() {
    load_state
    _now=$(date +%s)
    [ "${ACTIVE:-0}" = "1" ] && [ "${EXPIRES:-0}" -gt "$_now" ]
}

mangle_rules_intact() {
    _dump=$(iptables-save -t mangle 2>/dev/null) || return 1
    _first=$(printf '%s\n' "$_dump" | grep '^-A PREROUTING ' | head -n 1)
    [ "$_first" = "-A PREROUTING -s ${PC_IP}/32 -i br-lan -j GAME_ESCORT" ] || return 1
    _jump_cnt=$(printf '%s\n' "$_dump" | grep -c "^-A PREROUTING -s ${PC_IP}/32 -i br-lan -j GAME_ESCORT\$")
    [ "$_jump_cnt" = "1" ] || return 1
    _cur=$(printf '%s\n' "$_dump" | grep '^-A GAME_ESCORT ')
    _exp=$(
        printf '%s\n' \
            "-A GAME_ESCORT -d 192.168.0.0/16 -j RETURN" \
            "-A GAME_ESCORT -d 10.0.0.0/8 -j RETURN" \
            "-A GAME_ESCORT -d 172.16.0.0/12 -j RETURN" \
            "-A GAME_ESCORT -d 224.0.0.0/4 -j RETURN" \
            "-A GAME_ESCORT -d 198.18.0.0/15 -j RETURN"
        for _cidr in $EXTRA_BYPASS_CIDRS; do
            case "$_cidr" in
                */*) printf '%s\n' "-A GAME_ESCORT -d ${_cidr} -j RETURN" ;;
                *)   printf '%s\n' "-A GAME_ESCORT -d ${_cidr}/32 -j RETURN" ;;
            esac
        done
        printf '%s\n' "-A GAME_ESCORT -j MARK --set-xmark ${MARK_VAL}/${MARK_VAL}"
    )
    [ "$_cur" = "$_exp" ]
}

ensure_mangle() {
    if mangle_rules_intact; then
        return 0
    fi
    if command -v iptables-restore >/dev/null 2>&1; then
        (
            printf '%s\n' \
                "*mangle" \
                ":GAME_ESCORT - [0:0]" \
                "-F GAME_ESCORT" \
                "-A GAME_ESCORT -d 192.168.0.0/16 -j RETURN" \
                "-A GAME_ESCORT -d 10.0.0.0/8 -j RETURN" \
                "-A GAME_ESCORT -d 172.16.0.0/12 -j RETURN" \
                "-A GAME_ESCORT -d 224.0.0.0/4 -j RETURN" \
                "-A GAME_ESCORT -d 198.18.0.0/15 -j RETURN"
            for _cidr in $EXTRA_BYPASS_CIDRS; do
                printf '%s\n' "-A GAME_ESCORT -d ${_cidr} -j RETURN"
            done
            printf '%s\n' \
                "-A GAME_ESCORT -j MARK --or-mark ${MARK_VAL}" \
                "COMMIT"
        ) | iptables-restore --noflush
    else
        iptables -t mangle -N GAME_ESCORT 2>/dev/null || true
        iptables -t mangle -F GAME_ESCORT
        iptables -t mangle -A GAME_ESCORT -d 192.168.0.0/16 -j RETURN
        iptables -t mangle -A GAME_ESCORT -d 10.0.0.0/8 -j RETURN
        iptables -t mangle -A GAME_ESCORT -d 172.16.0.0/12 -j RETURN
        iptables -t mangle -A GAME_ESCORT -d 224.0.0.0/4 -j RETURN
        iptables -t mangle -A GAME_ESCORT -d 198.18.0.0/15 -j RETURN
        for _cidr in $EXTRA_BYPASS_CIDRS; do
            iptables -t mangle -A GAME_ESCORT -d "$_cidr" -j RETURN
        done
        iptables -t mangle -A GAME_ESCORT -j MARK --or-mark "$MARK_VAL"
    fi
    _first=$(iptables-save -t mangle 2>/dev/null | grep '^-A PREROUTING ' | head -n 1)
    if [ "$_first" != "-A PREROUTING -s ${PC_IP}/32 -i br-lan -j GAME_ESCORT" ]; then
        iptables -t mangle -I PREROUTING 1 -i br-lan -s "$PC_IP" -j GAME_ESCORT
        for _ln in $(iptables -t mangle -L PREROUTING -n --line-numbers 2>/dev/null | awk '$2=="GAME_ESCORT" && $1>1 {print $1}' | sort -rn); do
            iptables -t mangle -D PREROUTING "$_ln" 2>/dev/null || true
        done
    fi
}

remove_mangle() {
    while iptables -t mangle -C PREROUTING -i br-lan -s "$PC_IP" -j GAME_ESCORT 2>/dev/null; do
        iptables -t mangle -D PREROUTING -i br-lan -s "$PC_IP" -j GAME_ESCORT 2>/dev/null || break
    done
    iptables -t mangle -F GAME_ESCORT 2>/dev/null || true
    iptables -t mangle -X GAME_ESCORT 2>/dev/null || true
}

ensure_rule() {
    ip rule list 2>/dev/null | grep -q "fwmark ${MARK_VAL}/${MARK_VAL} lookup ${ESCORT_TABLE}" \
        || ip rule add pref "$RULE_PREF" fwmark "${MARK_VAL}/${MARK_VAL}" lookup "$ESCORT_TABLE"
}

remove_rule() {
    while ip rule list 2>/dev/null | grep -q "fwmark ${MARK_VAL}/${MARK_VAL} lookup ${ESCORT_TABLE}"; do
        ip rule del pref "$RULE_PREF" fwmark "${MARK_VAL}/${MARK_VAL}" lookup "$ESCORT_TABLE" 2>/dev/null || break
    done
}

ensure_probe_path() {
    # 独占口移出 main ECMP 后，确保 raas/mon 的 oif 探测仍畅通
    ip rule list 2>/dev/null | grep -qF "oif $ESCORT_DEV lookup 200" \
        || ip rule add pref 300 oif "$ESCORT_DEV" lookup 200 2>/dev/null || true
    _gw=$(sh /root/raas.sh gwof "$ESCORT_DEV" 2>/dev/null)
    if [ -n "$_gw" ]; then
        if ! ip route show table 200 dev "$ESCORT_DEV" 2>/dev/null | grep -q "^default via ${_gw} "; then
            ip route replace default via "$_gw" dev "$ESCORT_DEV" table 200 metric 201 2>/dev/null || true
        fi
    fi
}

remove_probe_path() {
    ip route del default table 200 dev "$ESCORT_DEV" 2>/dev/null || true
    ip rule del pref 300 oif "$ESCORT_DEV" lookup 200 2>/dev/null || true
}

count_other_ready_wans() {
    _cnt=0
    for _d in $(sh /root/raas.sh devs 2>/dev/null); do
        [ "$_d" = "$ESCORT_DEV" ] && continue
        if [ -f "$EXCLUDE" ] && grep -qxF "$_d" "$EXCLUDE" 2>/dev/null; then
            continue
        fi
        if ip -4 -o addr show dev "$_d" 2>/dev/null | grep -q "inet "; then
            _cnt=$((_cnt + 1))
        fi
    done
    echo "$_cnt"
}

print_status_json() {
    load_state
    _now=$(date +%s)
    _act="false"
    _ttl=0
    if [ "${ACTIVE:-0}" = "1" ]; then
        _act="true"
        _ttl=$(( EXPIRES - _now ))
        [ "$_ttl" -lt 0 ] && _ttl=0
    fi
    _rule_ok="false"
    ip rule list 2>/dev/null | grep -q "fwmark ${MARK_VAL}/${MARK_VAL} lookup ${ESCORT_TABLE}" && _rule_ok="true"
    _mangle_ok="false"
    iptables -t mangle -C PREROUTING -i br-lan -s "$PC_IP" -j GAME_ESCORT 2>/dev/null && _mangle_ok="true"
    _in_ex="false"
    [ -f "$EXCLUDE" ] && grep -qxF "$ESCORT_DEV" "$EXCLUDE" 2>/dev/null && _in_ex="true"
    printf '{"active":%s,"dev":"%s","pc_ip":"%s","since":%s,"expires":%s,"ttl_sec":%s,"reason":"%s","rule_ok":%s,"mangle_ok":%s,"in_exclude":%s}\n' \
        "$_act" "$ESCORT_DEV" "$PC_IP" "${SINCE:-0}" "${EXPIRES:-0}" "$_ttl" "${REASON:-}" "$_rule_ok" "$_mangle_ok" "$_in_ex"
}

cmd_on() {
    _r=$(sanitize_reason "${1:-manual}")
    [ -n "$_r" ] || _r="manual"
    if ! ip -4 -o addr show dev "$ESCORT_DEV" 2>/dev/null | grep -q "inet "; then
        echo "ESCORT_ERR escort_dev_no_ip" >&2
        exit 1
    fi
    if ! ip route show table "$ESCORT_TABLE" 2>/dev/null | grep -q "^default "; then
        echo "ESCORT_ERR escort_table_missing" >&2
        exit 1
    fi
    _others=$(count_other_ready_wans)
    if [ "$_others" -lt 1 ]; then
        echo "ESCORT_ERR no_other_wan_online" >&2
        exit 1
    fi

    _now=$(date +%s)
    load_state
    _since="$_now"
    [ "${ACTIVE:-0}" = "1" ] && [ "${SINCE:-0}" -gt 0 ] && _since="$SINCE"
    _exp=$(( _now + LEASE_SEC ))
    save_state 1 "$_since" "$_exp" "$_r"

    ensure_rule
    ensure_mangle
    ensure_probe_path
    grep -qxF "$ESCORT_DEV" "$EXCLUDE" 2>/dev/null || echo "$ESCORT_DEV" >> "$EXCLUDE"
    /etc/mwan-ecmp.sh >/dev/null 2>&1 || true
    print_status_json
}

cmd_renew() {
    load_state
    if [ "${ACTIVE:-0}" != "1" ]; then
        print_status_json
        return 0
    fi
    _now=$(date +%s)
    _r=$(sanitize_reason "${1:-$REASON}")
    [ -n "$_r" ] || _r="${REASON:-auto}"
    _exp=$(( _now + LEASE_SEC ))
    save_state 1 "${SINCE:-$_now}" "$_exp" "$_r"
    ensure_rule
    ensure_mangle
    ensure_probe_path
    grep -qxF "$ESCORT_DEV" "$EXCLUDE" 2>/dev/null || { echo "$ESCORT_DEV" >> "$EXCLUDE"; /etc/mwan-ecmp.sh >/dev/null 2>&1 || true; }
    print_status_json
}

cmd_off() {
    _r=$(sanitize_reason "${1:-off}")
    load_state
    _was="${ACTIVE:-0}"
    save_state 0 0 0 "$_r"
    remove_mangle
    remove_rule
    if [ "$_was" = "1" ] || [ -f "$EXCLUDE" ]; then
        if [ -f "$EXCLUDE" ] && grep -qxF "$ESCORT_DEV" "$EXCLUDE" 2>/dev/null; then
            sed -i "\|^${ESCORT_DEV}\$|d" "$EXCLUDE" 2>/dev/null || true
            remove_probe_path
            /etc/mwan-ecmp.sh >/dev/null 2>&1 || true
        fi
    fi
    print_status_json
}

cmd_check_lease() {
    load_state
    [ "${ACTIVE:-0}" = "1" ] || return 0
    _now=$(date +%s)
    if [ "$_now" -ge "${EXPIRES:-0}" ]; then
        echo "[$(date '+%F %T')] [game-escort] 心跳租约已过期，自动关闭护航并放回 $ESCORT_DEV" >> "$GUARD_LOG"
        cmd_off "lease_expired" >/dev/null
    fi
}

cmd_firewall() {
    if is_active_valid; then
        ensure_rule
        ensure_mangle
    fi
}

case "${1:-status}" in
    on)          cmd_on "$2" ;;
    renew)       cmd_renew "$2" ;;
    off)         cmd_off "$2" ;;
    status)      print_status_json ;;
    check-lease) cmd_check_lease ;;
    firewall)    cmd_firewall ;;
    is-active)   is_active_valid ;;
    *)
        echo "Usage: $0 {on|renew|off|status|check-lease|firewall|is-active}" >&2
        exit 1
        ;;
esac
