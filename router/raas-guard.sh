#!/bin/sh
# ============================================================
#  校园网认证守护 v4（QWRT / OpenWrt 23.05）—— 排除机制按设备粒度
#  v4 = 2026-12-13 修复「四线退化两线、25 小时未自愈」事故
#
#  v4 相对 v3 的唯一改动（只动排除粒度，不动认证/退避/安全阀逻辑）：
#    1. ★ 排除从「按账号整组」改为「按设备」：
#       v3 的 exclude_acct() 把该账号名下**所有**设备写进 exclude —— 一条坏，
#       健康的同账号线被连坐踢出 ECMP。实测事故：eth0.3b 掉线 → eth1b（curl 200、
#       网关通、外网通）一起被排除 → 4 线退化 2 线，25 小时未恢复。
#       v4 只排除**确实检测到掉线**的那一条（exclude_dev），探测为 OK 的设备
#       若仍在排除表则单独解除（restore_dev）。
#    2. ★ 探测通路建成后做存在性校验，建不成写日志（v3 静默跳过 → 死锁无痕迹）。
#    3. ★ checkp 无输出（探测失败）时本轮不动排除状态，避免误解除。
#
#  保留 v3 全部设计：pidfile 单实例、enabled 开关、按账号隔离退避、
#  同账号多线同掉只救第一条（名额安全阀）、table 200 的 oif 限定探测通路、
#  每 300s 补跑 ECMP、目标周期睡眠、日志不截断。
#
#  ★ 已知未做（等加第三条线时一起处理）：DEVSACCT 的正则与 for acct in A B
#    只认 A/B 两个账号，接账号 C 前需扩成 [A-Z]。
# ============================================================

LOG=/tmp/raas_guard.log
ENABLE=/etc/raas-guard.enabled
PIDFILE=/var/run/raas-guard.pid
CHECK=60        # 目标检查间隔（秒）
BACKOFF=300     # 单账号连续失败后的退避时间（秒）
MAXFAIL=3       # 连续失败几次进入退避
ECMP_EVERY=300  # 补跑 mwan-ecmp.sh 的周期（秒）
EXCLUDE=/var/run/mwan-ecmp.exclude

DEVSACCT=$(sh /root/raas.sh devsacct 2>/dev/null | grep -E '^[a-z0-9.]+:[A-Z]$' | tr '\n' ' ')
[ -n "$DEVSACCT" ] || DEVSACCT="eth1:A eth0.3:A"

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

[ -f "$ENABLE" ] || { log "未启用（缺 $ENABLE），退出"; exit 0; }
[ -f /root/raas.sh ] || { log "找不到 /root/raas.sh，退出"; exit 0; }

# ---------- 单实例保护（pidfile + /proc cmdline 校验）----------
if [ -f "$PIDFILE" ]; then
    OLD=$(cat "$PIDFILE" 2>/dev/null)
    if [ -n "$OLD" ] && [ -d "/proc/$OLD" ]; then
        OLDC=$(tr '\0' ' ' < "/proc/$OLD/cmdline" 2>/dev/null)
        case "$OLDC" in
            *raas-guard.sh*)
                log "已有守护在运行（PID $OLD），本实例退出"
                exit 0
                ;;
        esac
    fi
fi
echo $$ > "$PIDFILE"
sleep 1
if [ "$(cat "$PIDFILE" 2>/dev/null)" != "$$" ]; then
    log "另一实例抢先注册（PID $(cat "$PIDFILE" 2>/dev/null)），本实例退出"
    exit 0
fi

# ---------- 版本检查（零网络开销；单实例检查之后）----------
grep -q 'checkp)' /root/raas.sh || { log "raas.sh 缺 checkp（旧版）——先部署新版 raas.sh 再启用本守护，退出"; exit 1; }

# ---------- 排除机制 helper ----------
# ★★ 2026-12-11 现场实测修正（阻断级）★★
#   rule 必须按**出接口**限定（oif），只影响绑定该设备的流量（curl --interface /
#   ping -I 都是 SO_BINDTODEVICE，会命中）；转发流量无 oif，仍走 main 的 ECMP。
#   实测（修法后）：
#       from all oif eth1 lookup 200
#       ip route get 8.8.8.8                      → dev eth1            （main，ECMP 正常）
#       ip route get 8.8.8.8 oif eth1             → dev eth1 table 200  （命中）
#       ip route get 8.8.8.8 from 192.168.1.100 iif br-lan → dev eth0.3 （未被抢）
#   另：同 pref 多条 oif 规则可共存，但 `ip rule del pref 300` 只删一条 → 必须带 oif 精确删。
RULE_PREF=300
dev_metric() {
    # 同设备稳定 metric（table 200 里多设备默认路由必须并存，不能互相 replace 掉）
    _i=0
    for da in $DEVSACCT; do
        _i=$(( _i + 1 ))
        [ "${da%%:*}" = "$1" ] && { echo $(( 200 + _i )); return; }
    done
    echo 200
}
ensure_rule() {
    _d="$1"
    [ -d "/sys/class/net/$_d" ] || return 0
    ip rule list 2>/dev/null | grep -qF "oif $_d lookup 200" && return 0
    ip rule add pref "$RULE_PREF" oif "$_d" lookup 200 2>/dev/null
    return 0
}
drop_rule() {
    _d="$1"
    ip rule del pref "$RULE_PREF" oif "$_d" lookup 200 2>/dev/null
    # 兜底：清掉可能残留的旧式 from-all 规则（v3 缺陷遗留，会让全屋走单线）
    ip rule list 2>/dev/null | grep -q 'from all lookup 200' && ip rule del pref "$RULE_PREF" lookup 200 2>/dev/null
    return 0
}
acct_devs() {
    for da in $DEVSACCT; do
        [ "${da##*:}" = "$1" ] && echo "${da%%:*}"
    done
}

# ---------- ★ v4：排除 / 解除 —— 单设备粒度 ----------
#   用法：exclude_dev <设备> <账号>   只排除这一条
#         restore_dev <设备>          只解除这一条
#   ★ 排除的线必须同时建好 table 200 的探测/认证通路，否则它永远无法重新认证
#     （业务流量走 main 已排除，认证流量靠 oif rule 命中 table 200）。
#     v3 在网关查不到时静默跳过 → 死锁且无痕迹；v4 建完必须校验，不成则写日志。
exclude_dev() {
    _d="$1"; _a="$2"
    [ -n "$_d" ] || return 0
    _chg=0
    grep -qxF "$_d" "$EXCLUDE" 2>/dev/null || { echo "$_d" >> "$EXCLUDE"; _chg=1; }
    # ★ 顺序要紧：先建 rule 再建路由（rule 先到不会误伤，路由先到而 rule 未到则无用）
    ensure_rule "$_d"
    _g=$(sh /root/raas.sh gwof "$_d" 2>/dev/null)
    if [ -z "$_g" ]; then
        log "★ [账号$_a][$_d] gwof 查不到网关 → 探测/认证通路建不出来，该线将无法自愈（检查 raas.sh dev_gw 与 mwan-lines.conf 的 LINE<n>）"
    else
        # ★ metric 保证多设备默认路由在 table 200 并存（不带 metric 会 replace 掉别的线）
        ip route replace default via "$_g" dev "$_d" \
            table 200 metric "$(dev_metric "$_d")" 2>/dev/null
        if ip route show table 200 2>/dev/null | grep -q "dev $_d"; then
            [ "$_chg" = "1" ] && log "[账号$_a][$_d] 排除 → 探测/认证通路已建（via $_g table 200）"
        else
            log "★ [账号$_a][$_d] 探测/认证通路写入失败（via $_g dev $_d table 200），该线可能无法自愈"
        fi
    fi
    [ "$_chg" = "1" ] && { log "[账号$_a][$_d] 认证失败 → 本线移出 ECMP（同账号其它线不受影响），触发重算"; /etc/mwan-ecmp.sh; }
    return 0
}
restore_dev() {
    _d="$1"
    [ -n "$_d" ] || return 0
    [ -f "$EXCLUDE" ] || return 0
    grep -qxF "$_d" "$EXCLUDE" 2>/dev/null || return 0
    sed -i "\|^$_d\$|d" "$EXCLUDE" 2>/dev/null
    ip route del default table 200 dev "$_d" 2>/dev/null
    drop_rule "$_d"
    log "[$_d] 探测为在线 → 解除排除，触发重算"
    /etc/mwan-ecmp.sh
    return 0
}

FAIL_A=0; UNTIL_A=0
FAIL_B=0; UNTIL_B=0
ECMP_TICK=0
POOL_TICK=0
POOL_RECHECK_EVERY=600
PATROL_TICK=0
PATROL_INTERVAL=300

# ---------- ★ v5（2026-12-14）：分级保活（A/B 死保 + 其余账号交由账号池礼让轮换）----------
KEEPALIVE_ACCTS="A B"
[ -f /etc/raas-pool/config.conf ] && . /etc/raas-pool/config.conf 2>/dev/null
is_keepalive_acct() {
    case " $KEEPALIVE_ACCTS " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

# ---------- ★ 2026-12-13：账号清单动态化（原只循环 A B，账号 C 静默漏管）----------
#   从 DEVSACCT 里取出出现过的账号字母（去重、保序），为每个账号初始化
#   退避计数变量。FAIL_<字母> / UNTIL_<字母> 供主循环 eval 读写。
ACCTS=""
for da in $DEVSACCT; do
    _a="${da##*:}"
    case "$_a" in
        [A-Z]) ;;
        *) continue ;;
    esac
    case " $ACCTS " in
        *" $_a "*) ;;
        *) ACCTS="$ACCTS $_a" ;;
    esac
done
ACCTS=$(echo "$ACCTS" | sed 's/^ *//')
for _a in $ACCTS; do
    eval "FAIL_$_a=0"
    eval "UNTIL_$_a=0"
done
[ -n "$ACCTS" ] || ACCTS="A"

log "=== 守护启动 v4：目标周期 ${CHECK}s / 退避 ${BACKOFF}s×${MAXFAIL}（按账号）/ 排除按设备 / 线路：$DEVSACCT ==="

while :; do
    _t0=$(date +%s)

    OUT=$(sh /root/raas.sh checkp 2>/dev/null)

    # ★ v4 新增：checkp 无输出 = 探测本身失败（缺工具等）。此时不知道谁在线，
    #   绝不能据此解除任何排除（v3 的空 _off 会把整账号全部解除）。
    if [ -z "$OUT" ]; then
        log "checkp 无输出（探测失败），本轮不动排除状态"
    else
        for acct in $ACCTS; do
            _off=""
            for da in $DEVSACCT; do
                [ "${da##*:}" = "$acct" ] || continue
                _d=${da%%:*}
                echo "$OUT" | grep -qxF "OFF $_d" && _off="$_off $_d"
            done

            # ★ v4：先按设备恢复 —— 本账号下「探测明确为 OK」的线若仍在排除表，单独解除
            for da in $DEVSACCT; do
                [ "${da##*:}" = "$acct" ] || continue
                _d=${da%%:*}
                echo "$OUT" | grep -qxF "OK $_d" && restore_dev "$_d"
            done

            eval _fail=\$FAIL_$acct
            eval _until=\$UNTIL_$acct

            if [ -z "$(echo $_off)" ]; then
                [ "$_fail" -gt 0 ] && { log "[账号$acct] 全部在线，失败计数归零"; eval FAIL_$acct=0; }
                continue
            fi

            if [ "$_t0" -lt "$_until" ]; then
                log "[账号$acct] 退避中（线路已在 ECMP 之外），跳过 $_off"
                continue
            fi

            # ★ v5 分流：非 A/B 账号走账号池（先排除 → 观察者查在线设备数 → <=1 安全重登 / >=2 礼让换号）
            if ! is_keepalive_acct "$acct" && [ -x /root/raas-pool.sh ]; then
                _any_fail=0
                for _pd in $_off; do
                    log "[池线][账号$acct][$_pd] 检测到掉线 → 先移出 ECMP，交由账号池判定（<=1重登 / >=2礼让换号）"
                    exclude_dev "$_pd" "$acct"
                    _pres=$(/root/raas-pool.sh handle-drop "$_pd" 2>&1 | tail -n 1)
                    case "$_pres" in
                        POOL_OK\ *)
                            log "[池线][$_pd] 恢复成功（$_pres）"
                            restore_dev "$_pd"
                            ;;
                        *)
                            log "[池线][$_pd] 暂未恢复（$_pres）→ 保持排除等待冷却/手动处理"
                            _any_fail=1
                            ;;
                    esac
                done
                if [ "$_any_fail" = "0" ]; then
                    eval FAIL_$acct=0
                else
                    eval FAIL_$acct=$(( _fail + 1 ))
                    eval UNTIL_$acct=$(( _t0 + BACKOFF ))
                    log "[池线][账号$acct] 暂留排除，${BACKOFF}s 后再试（随时可用 raas-pool.sh 手动处理）"
                fi
                continue
            fi

            _first=$(echo $_off | awk '{print $1}')
            _n=$(echo $_off | wc -w)
            [ "$_n" -gt 1 ] && log "[账号$acct] 多条同时掉线（$_off）：本轮只救 $_first（安全阀）"
            log "[账号$acct] 检测到掉线：$_first —— 尝试认证"

            _res=$(sh /root/raas.sh auth "$_first" 2>&1 | tail -n 1)
            case "$_res" in
                "AUTH $_first OK")
                    log "[账号$acct][$_first] 认证成功"
                    eval FAIL_$acct=0
                    restore_dev "$_first"
                    ;;
                "AUTH $_first SKIP")
                    log "[账号$acct][$_first] 掉线状态已自行恢复（SKIP），不计数"
                    eval FAIL_$acct=0
                    restore_dev "$_first"
                    ;;
                *)
                    eval FAIL_$acct=$(( _fail + 1 ))
                    log "[账号$acct][$_first] 认证未成功（连续 $(( _fail + 1 )) 次）"
                    exclude_dev "$_first" "$acct"
                    if [ "$(( _fail + 1 ))" -ge "$MAXFAIL" ]; then
                        eval UNTIL_$acct=$(( _t0 + BACKOFF ))
                        eval FAIL_$acct=0
                        log "[账号$acct] 连续 ${MAXFAIL} 次失败 → 本账号退避 ${BACKOFF}s（另一账号不受影响）"
                    fi
                    ;;
            esac
        done
    fi

    # 周期补跑 ECMP：探活偶发丢包被踢出的线最长 5 分钟回池
    ECMP_TICK=$((ECMP_TICK + 1))
    [ "$(( ECMP_TICK * CHECK ))" -ge "$ECMP_EVERY" ] && { ECMP_TICK=0; /etc/mwan-ecmp.sh; }

    # 周期只读复查已到期的冷却池账号（每 10 分钟一次，不占槽、不顶号）
    POOL_TICK=$((POOL_TICK + 1))
    if [ "$(( POOL_TICK * CHECK ))" -ge "$POOL_RECHECK_EVERY" ]; then
        POOL_TICK=0
        [ -x /root/raas-pool.sh ] && /root/raas-pool.sh recheck-cooldown >/dev/null 2>&1 &
    fi

    # 周期主动巡检在用池线（默认 5 分钟一次）：发现号主上线且有干净热备时平滑让位，>=2 直接移出
    PATROL_TICK=$((PATROL_TICK + 1))
    if [ "${PATROL_INTERVAL:-300}" -gt 0 ] && [ "$(( PATROL_TICK * CHECK ))" -ge "${PATROL_INTERVAL:-300}" ]; then
        PATROL_TICK=0
        [ -x /root/raas-pool.sh ] && /root/raas-pool.sh patrol >/dev/null 2>&1 &
    fi

    _d=$(( _t0 + CHECK - $(date +%s) ))
    [ "$_d" -gt 0 ] && sleep "$_d"
done
