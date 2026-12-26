#!/bin/sh
# ============================================================
#  校园网多线账号池管理器 v2（QWRT / OpenWrt 23.05 原生版）
#  核心原则：
#    1. 零顶号红线 + 灵活自动踢池：
#       上号/重登/体检前走 Panabit 观察者接口只读查在线设备数，
#       扣除本路由器自身 MAC 后：
#         others < EVICT_OTHERS_THRESHOLD (默认 2) → 安全（最多占 1 槽，不顶号主）
#         others >= EVICT_OTHERS_THRESHOLD (默认 2) → 号主占满，绝不登录！
#           - AUTO_EVICT_ON_BUSY=1（默认）：直接移出活跃池并归档至 retired.tsv
#           - AUTO_EVICT_ON_BUSY=0：进入冷却避让
#         账号已到期/认证 ret=4（AUTO_EVICT_ON_EXPIRED=1）→ 直接移出并归档
#         查询失败（网络瞬断）→ 仅保守冷却，绝不误踢账号池
#    2. AB 死保、C 及后续池线解耦：池线凭据通过 /etc/raas-pool/bind-<dev>.conf 绑定
#    3. 灵活池管理：支持 add / remove / retired / restore，供 CLI 与后续监控面板调用
#
#  子命令：
#    status [--json]                     查看全部活跃池账号与槽位绑定状态
#    check <Pxx|all> [--auto-release]    观察者只读查在线设备数（>=阈值自动移出）
#    recheck-cooldown                    对已到期的冷却号做只读复查
#    handle-drop <dev>                   供 raas-guard 调用：掉线判定→安全重登或移出换号
#    reauth <dev> [--force]              手动复查并重连该线当前账号
#    swap <dev> [Pxx]                    手动给该线换下一个（或指定）干净备用号
#    release <Pxx|all> [--force]         人工复查并解锁冷却账号
#    bind <dev> <Pxx>                    将指定池账号绑定到设备（不发登录）
#    assign-free <dev>                   给新线自动挑一个最干净的 idle 号绑定并认证
#    remove <Pxx> [reason] [--swap|--force] 将指定号移出活跃池并归档到 retired.tsv
#    add <user> <pass> [note]            向账号池新增一个备用账号（自动分配下一个 Pxx）
#    retired                             查看已移出归档的账号列表（不回显密码）
#    restore <Pxx>                       将已归档账号恢复回活跃池（状态 idle）
# ============================================================

POOL_DIR=/etc/raas-pool
ACCTS_FILE="$POOL_DIR/accounts.tsv"
STATE_FILE="$POOL_DIR/state.tsv"
RETIRED_FILE="$POOL_DIR/retired.tsv"
RETIRED_BINDS_DIR="$POOL_DIR/retired-binds"
CONF_FILE="$POOL_DIR/config.conf"
LOG_FILE=/tmp/raas-pool.log
LOCK_DIR=/var/lock/raas-pool.lockdir

PORTAL_CONF="/etc/raas-portal.conf"
PORTAL_HOST="10.0.0.10"
PORTAL_KEY_HEX="00112233445566778899aabbccddeeff"
PROBE_URL="http://mirrors.tuna.tsinghua.edu.cn/"
[ -f "$PORTAL_CONF" ] && . "$PORTAL_CONF" 2>/dev/null
PORTAL="$PORTAL_HOST"
KEY_HEX="$PORTAL_KEY_HEX"
PROBE="$PROBE_URL"
EXCLUDE=/var/run/mwan-ecmp.exclude

# 默认配置（可被 config.conf 覆盖）
AUTO_SWAP=1
AUTO_EVICT_ON_BUSY=1
EVICT_OTHERS_THRESHOLD=2
AUTO_EVICT_ON_EXPIRED=1
PROACTIVE_YIELD=1
PATROL_INTERVAL=300
COOLDOWN_SEC=3600
MAX_OTHERS_FOR_SPARE=0
QUERY_DEV=eth1
KEEPALIVE_ACCTS="A B"

[ -f "$CONF_FILE" ] && . "$CONF_FILE" 2>/dev/null

log() {
    _t=$(date '+%F %T')
    echo "[$_t] $*" >> "$LOG_FILE" 2>/dev/null
}

# ---------- 简易并发锁（写状态/换号路径加锁）----------
acquire_lock() {
    _w=0
    while ! mkdir "$LOCK_DIR" 2>/dev/null; do
        _lp=$(cat "$LOCK_DIR/pid" 2>/dev/null)
        if [ -n "$_lp" ] && [ ! -d "/proc/$_lp" ]; then
            rm -f "$LOCK_DIR/pid" 2>/dev/null
            rmdir "$LOCK_DIR" 2>/dev/null
            continue
        fi
        sleep 1
        _w=$((_w + 1))
        [ "$_w" -ge 30 ] && { log "获取锁超时"; return 1; }
    done
    echo $$ > "$LOCK_DIR/pid"
    trap 'release_lock' EXIT INT TERM
    return 0
}

release_lock() {
    _lp=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ "$_lp" = "$$" ]; then
        rm -f "$LOCK_DIR/pid" 2>/dev/null
        rmdir "$LOCK_DIR" 2>/dev/null
    fi
}

# ---------- AES-128-ECB ZeroPadding（与 raas.sh 完全一致）----------
aes_encrypt() {
    _p="$1"
    _l=${#_p}
    _pad=$(( (16 - _l % 16) % 16 ))
    { printf '%s' "$_p"; [ "$_pad" -gt 0 ] && dd if=/dev/zero bs=1 count="$_pad" 2>/dev/null; } \
        | openssl enc -aes-128-ecb -K "$KEY_HEX" -nopad 2>/dev/null \
        | busybox hexdump -v -e '/1 "%02x"'
}

rand4() {
    tr -dc 'a-zA-Z0-9' </dev/urandom 2>/dev/null | head -c 4
}

# ---------- 选择查询用的健康出口（优先 QUERY_DEV，回退其他有 IP 的 WAN）----------
pick_query_dev() {
    for _c in "$QUERY_DEV" eth1 eth0.3 eth1b eth0.3b eth0.4; do
        [ -n "$_c" ] || continue
        ip -4 addr show dev "$_c" 2>/dev/null | grep -q 'inet ' && { echo "$_c"; return 0; }
    done
    echo ""
    return 1
}

# ---------- 本机所有网卡 MAC 列表（小写冒号格式，用于扣除自身会话）----------
our_macs_csv() {
    ip -o link show 2>/dev/null \
        | awk '/link\/ether/{for(i=1;i<=NF;i++) if($i=="link/ether") print tolower($(i+1))}' \
        | sort -u | tr '\n' ','
}

# ---------- 读取账号清单 ----------
get_acct_row() {
    awk -F'\t' -v id="$1" '$1==id {print; exit}' "$ACCTS_FILE" 2>/dev/null
}

all_acct_ids() {
    awk -F'\t' '$1 ~ /^P[0-9]+$/ {print $1}' "$ACCTS_FILE" 2>/dev/null
}

# ---------- 状态表维护（state.tsv）----------
# 字段：id  status  dev  last_total  last_others  last_check_ts  cooldown_until  reason
init_state_if_needed() {
    [ -f "$STATE_FILE" ] || : > "$STATE_FILE"
    chmod 600 "$STATE_FILE" 2>/dev/null
    for _init_id in $(all_acct_ids); do
        if ! awk -F'\t' -v id="$_init_id" '$1==id{f=1} END{exit !f}' "$STATE_FILE" 2>/dev/null; then
            printf '%s\tidle\t-\t-1\t-1\t0\t0\tinit\n' "$_init_id" >> "$STATE_FILE"
        fi
    done
}

get_state_field() {
    # $1=id, $2=col(2..8)
    awk -F'\t' -v id="$1" -v c="$2" '$1==id {print $c; exit}' "$STATE_FILE" 2>/dev/null
}

set_state_row() {
    # $1=id $2=status $3=dev $4=total $5=others $6=check_ts $7=cd_until $8=reason
    _tmp="$STATE_FILE.tmp.$$"
    awk -F'\t' -v OFS='\t' \
        -v id="$1" -v st="$2" -v dv="$3" -v tt="$4" -v ot="$5" -v ct="$6" -v cu="$7" -v rs="$8" '
        $1==id { print id,st,dv,tt,ot,ct,cu,rs; found=1; next }
        { print }
        END { if(!found) print id,st,dv,tt,ot,ct,cu,rs }
    ' "$STATE_FILE" > "$_tmp" && chmod 600 "$_tmp" && mv "$_tmp" "$STATE_FILE"
}

id_bound_to_dev() {
    _dev="$1"
    _bf="$POOL_DIR/bind-${_dev}.conf"
    if [ -f "$_bf" ]; then
        _pid=$(sed -n 's/^POOL_ID="\([^"]*\)".*/\1/p' "$_bf" | head -n 1)
        [ -n "$_pid" ] && { echo "$_pid"; return 0; }
    fi
    awk -F'\t' -v d="$_dev" '$2=="active" && $3==d {print $1; exit}' "$STATE_FILE" 2>/dev/null
}

write_bind_file() {
    _dev="$1"; _id="$2"
    _row=$(get_acct_row "$_id")
    [ -n "$_row" ] || return 1
    _u=$(printf '%s\n' "$_row" | awk -F'\t' '{print $2}')
    _p=$(printf '%s\n' "$_row" | awk -F'\t' '{print $3}')
    _bf="$POOL_DIR/bind-${_dev}.conf"
    _tmp="${_bf}.tmp.$$"
    {
        printf 'POOL_ID="%s"\n' "$_id"
        printf 'USER_NAME="%s"\n' "$_u"
        printf 'PASS_WORD="%s"\n' "$_p"
    } > "$_tmp" && chmod 600 "$_tmp" && mv "$_tmp" "$_bf"
}

# ---------- 将账号移出活跃池并无损归档至 retired.tsv ----------
# 用法：retire_acct <Pxx> <reason> [dev]
# 所有局部变量均带 _ra_ 前缀，避免与外层 POSIX shell 变量冲突
retire_acct() {
    _ra_id="$1"
    _ra_rs="${2:-manual_remove}"
    _ra_dev="${3:-}"
    _ra_row=$(get_acct_row "$_ra_id")
    [ -n "$_ra_row" ] || return 1

    _ra_u=$(printf '%s\n' "$_ra_row" | awk -F'\t' '{print $2}')
    _ra_p=$(printf '%s\n' "$_ra_row" | awk -F'\t' '{print $3}')
    _ra_n=$(printf '%s\n' "$_ra_row" | awk -F'\t' '{print $4}')
    _ra_ts=$(date '+%F %T')
    _ra_ep=$(date +%s)

    # 1) 追加归档到 retired.tsv（绝不硬删凭据，随时可 restore）
    [ -f "$RETIRED_FILE" ] || : > "$RETIRED_FILE"
    chmod 600 "$RETIRED_FILE" 2>/dev/null
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$_ra_id" "$_ra_u" "$_ra_p" "$_ra_n" "$_ra_ts" "$_ra_rs" >> "$RETIRED_FILE"

    # 2) 从活跃 accounts.tsv 原子移除
    _ra_tmp="$ACCTS_FILE.tmp.$$"
    awk -F'\t' -v id="$_ra_id" '$1!=id {print}' "$ACCTS_FILE" > "$_ra_tmp" \
        && chmod 600 "$_ra_tmp" && mv "$_ra_tmp" "$ACCTS_FILE"

    # 3) 从活跃 state.tsv 原子移除
    _ra_tmp="$STATE_FILE.tmp.$$"
    awk -F'\t' -v id="$_ra_id" '$1!=id {print}' "$STATE_FILE" > "$_ra_tmp" \
        && chmod 600 "$_ra_tmp" && mv "$_ra_tmp" "$STATE_FILE"

    # 4) 若指定设备当前仍绑着此号，将 bind-<dev>.conf 移入 retired-binds 留档（防下轮误用）
    if [ -n "$_ra_dev" ] && [ "$_ra_dev" != "-" ]; then
        _ra_bf="$POOL_DIR/bind-${_ra_dev}.conf"
        if [ -f "$_ra_bf" ]; then
            _ra_bp=$(sed -n 's/^POOL_ID="\([^"]*\)".*/\1/p' "$_ra_bf" | head -n 1)
            if [ "$_ra_bp" = "$_ra_id" ]; then
                mkdir -p "$RETIRED_BINDS_DIR" 2>/dev/null
                chmod 700 "$RETIRED_BINDS_DIR" 2>/dev/null
                mv "$_ra_bf" "$RETIRED_BINDS_DIR/bind-${_ra_dev}.${_ra_id}.${_ra_ep}.conf" 2>/dev/null
            fi
        fi
    fi

    log "[$_ra_id]($_ra_u) 已移出活跃账号池并归档至 retired.tsv（原因：$_ra_rs）"
    return 0
}

# ---------- 核心：Panabit 观察者只读查询（不占槽、不顶号、<100ms）----------
# 输出一行：OK|<total>|<ours>|<others>|<macs_summary>  或  ERR|<reason>
query_observer() {
    _id="$1"
    _row=$(get_acct_row "$_id")
    [ -n "$_row" ] || { echo "ERR|no_acct"; return 1; }
    _u=$(printf '%s\n' "$_row" | awk -F'\t' '{print $2}')
    _p=$(printf '%s\n' "$_row" | awk -F'\t' '{print $3}')

    _qdev=$(pick_query_dev)
    [ -n "$_qdev" ] || { echo "ERR|no_query_dev"; return 1; }

    _salt=$(rand4)
    [ ${#_salt} -eq 4 ] || _salt="abcd"
    _enc=$(aes_encrypt "${_salt}${_p}")
    [ -n "$_enc" ] || { echo "ERR|aes_fail"; return 1; }

    _ck="/tmp/raas-obs.ck"
    _r1=$(curl -s --interface "if!$_qdev" --max-time 6 -b "" -c "$_ck" \
          -d "username=${_u}&password=${_enc}&domain=&verify=" \
          "http://${PORTAL}/admin/api.php?r=user@login" 2>/dev/null)
    if ! printf '%s' "$_r1" | grep -q '"ret":0'; then
        echo "ERR|login_fail"
        return 1
    fi

    _r2=$(curl -s --interface "if!$_qdev" --max-time 6 -b "$_ck" \
          "http://${PORTAL}/admin/api.php?r=user@online-list&d%5Bdraw%5D=1&d%5Bstart%5D=0&d%5Blength%5D=50&d%5Bsearch%5D%5Bvalue%5D=&d%5Bsearch%5D%5Bregex%5D=false" 2>/dev/null)

    if ! printf '%s' "$_r2" | grep -q '"ret":0'; then
        echo "ERR|list_fail"
        return 1
    fi

    _ours_csv=$(our_macs_csv)
    OURS_CSV="$_ours_csv" printf '%s' "$_r2" | OURS_CSV="$_ours_csv" lua -e '
        local s = io.read("*a") or ""
        local ours_csv = os.getenv("OURS_CSV") or ""
        local ours_set = {}
        for m in ours_csv:gmatch("[^,]+") do
            ours_set[m:lower():gsub("-", ":")] = true
        end
        local total_s = s:match("\"total\"%s*:%s*(%d+)")
        local total = tonumber(total_s) or 0
        local ours, cnt = 0, 0
        local macs = {}
        for mac in s:gmatch("\"mac\"%s*:%s*\"([^\"]+)\"") do
            local nm = mac:lower():gsub("-", ":")
            cnt = cnt + 1
            if ours_set[nm] then
                ours = ours + 1
                macs[#macs+1] = nm .. "(self)"
            else
                macs[#macs+1] = nm .. "(other)"
            end
        end
        if cnt > total then total = cnt end
        local others = total - ours
        if others < 0 then others = 0 end
        io.write(string.format("OK|%d|%d|%d|%s\n", total, ours, others, (#macs>0 and table.concat(macs, ",") or "-")))
    '
}

# ---------- 探测某设备当前外网 HTTP 码 ----------
probe_http_code() {
    curl -s -o /dev/null --interface "if!$1" --max-time 8 \
         -w '%{http_code}' "$PROBE" 2>/dev/null
}

# ---------- 平滑摘除某设备出 ECMP，并建好 table 200 认证通路（不中断其他 9 线）----------
drain_dev() {
    _dd="$1"
    [ -n "$_dd" ] || return 0
    grep -qxF "$_dd" "$EXCLUDE" 2>/dev/null || echo "$_dd" >> "$EXCLUDE"
    ip rule list 2>/dev/null | grep -qF "oif $_dd lookup 200" \
        || ip rule add pref 300 oif "$_dd" lookup 200 2>/dev/null
    _dgw=$(sh /root/raas.sh gwof "$_dd" 2>/dev/null)
    if [ -n "$_dgw" ]; then
        _dmet=$(sh /root/raas.sh devs 2>/dev/null | awk -v d="$_dd" '$0==d {print 200+NR; exit}')
        [ -n "$_dmet" ] || _dmet=250
        ip route replace default via "$_dgw" dev "$_dd" metric "$_dmet" table 200 2>/dev/null
    fi
    /etc/mwan-ecmp.sh >/dev/null 2>&1
    return 0
}

# ---------- 校验某设备已通并解除排除（给 ret=3 "正在认证..." 留最多 3 次校验，间隔 2s）----------
promote_dev() {
    _dev="$1"
    for _try in 1 2 3; do
        _code=$(probe_http_code "$_dev")
        case "$_code" in
            200|301|403)
                sed -i "\|^${_dev}\$|d" "$EXCLUDE" 2>/dev/null
                ip route del default table 200 dev "$_dev" 2>/dev/null
                ip rule del pref 300 oif "$_dev" lookup 200 2>/dev/null
                /etc/mwan-ecmp.sh >/dev/null 2>&1
                return 0
                ;;
        esac
        [ "$_try" -lt 3 ] && sleep 2
    done
    return 1
}

# ---------- 强行发一次 RAAS 登录（$2=force 时跳过 is_offline，用于换号覆盖当前会话）----------
# 返回码：0=认证并入池成功，2=账号到期/无效（永久失败），1=其他失败
auth_dev_now() {
    _dev="$1"; _f="${2:-0}"
    if [ "$_f" = "1" ]; then
        _all_out=$(RAAS_FORCE=1 sh /root/raas.sh auth "$_dev" 2>&1)
    else
        _all_out=$(sh /root/raas.sh auth "$_dev" 2>&1)
    fi
    _out=$(printf '%s\n' "$_all_out" | tail -n 1)
    case "$_out" in
        "AUTH $_dev OK"|"AUTH $_dev SKIP")
            promote_dev "$_dev" && return 0
            return 1
            ;;
    esac
    case "$_all_out" in
        *'"ret":4'*|*已到期*|*账号或密码不正确*)
            return 2
            ;;
    esac
    return 1
}

# ---------- 单个账号观察者复查并写状态 ----------
check_one() {
    _id="$1"; _auto_rel="${2:-0}"
    _now=$(date +%s)
    _st=$(get_state_field "$_id" 2)
    _dv=$(get_state_field "$_id" 3)
    _cu=$(get_state_field "$_id" 7)
    _rs=$(get_state_field "$_id" 8)
    _u=$(get_acct_row "$_id" | awk -F'\t' '{print $2}')

    _q=$(query_observer "$_id")
    case "$_q" in
        OK\|*)
            _rest="${_q#OK|}"
            _tot="${_rest%%|*}"; _rest="${_rest#*|}"
            _our="${_rest%%|*}"; _rest="${_rest#*|}"
            _oth="${_rest%%|*}"; _macs="${_rest#*|}"

            # 检测到他人在线 >= 阈值：直接移出活跃池并归档（或按开关进入冷却）
            if [ "$_oth" -ge "${EVICT_OTHERS_THRESHOLD:-2}" ]; then
                if [ "${AUTO_EVICT_ON_BUSY:-1}" = "1" ]; then
                    retire_acct "$_id" "check_busy(others=$_oth)" "$_dv"
                    printf '%s\t%s\tstatus=retired\tdev=-\ttotal=%s\tours=%s\tothers=%s\tmacs=%s\n' \
                        "$_id" "$_u" "$_tot" "$_our" "$_oth" "$_macs"
                    return 0
                fi
                _new_st="cooldown"; _new_cu=$(( _now + COOLDOWN_SEC )); _new_rs="check_busy(others=$_oth)"
                log "[$_id] 体检发现他人在线=$_oth (>=${EVICT_OTHERS_THRESHOLD:-2}) → 标记冷却避让 ${COOLDOWN_SEC}s"
                set_state_row "$_id" "$_new_st" "$_dv" "$_tot" "$_oth" "$_now" "$_new_cu" "$_new_rs"
                printf '%s\t%s\tstatus=%s\tdev=%s\ttotal=%s\tours=%s\tothers=%s\tmacs=%s\n' \
                    "$_id" "$_u" "$_new_st" "$_dv" "$_tot" "$_our" "$_oth" "$_macs"
                return 0
            fi

            _new_st="$_st"; _new_cu="$_cu"; _new_rs="check_ok(others=$_oth)"
            if [ "$_st" = "cooldown" ] && [ "$_auto_rel" = "1" ]; then
                _new_st="idle"; _new_cu=0; _new_rs="recheck_free(others=$_oth)"
                log "[$_id] 复查空闲（others=$_oth）→ 自动解除冷却回到 idle"
            fi
            set_state_row "$_id" "$_new_st" "$_dv" "$_tot" "$_oth" "$_now" "$_new_cu" "$_new_rs"
            printf '%s\t%s\tstatus=%s\tdev=%s\ttotal=%s\tours=%s\tothers=%s\tmacs=%s\n' \
                "$_id" "$_u" "$_new_st" "$_dv" "$_tot" "$_our" "$_oth" "$_macs"
            return 0
            ;;
        *)
            _err="${_q#ERR|}"
            set_state_row "$_id" "$_st" "$_dv" "-1" "-1" "$_now" "$_cu" "query_err($_err)"
            printf '%s\t%s\tstatus=%s\tdev=%s\tERR=%s\n' "$_id" "$_u" "$_st" "$_dv" "$_err"
            return 1
            ;;
    esac
}

# ---------- 挑一个最干净的 idle 账号（优先 others=0；遇到 >= 阈值直接移出池）----------
# 成功输出选中的 Pxx 并返回 0；无可用返回 1
pick_clean_spare() {
    _now=$(date +%s)
    # 1) 先复查已到期的冷却号（如瞬断冷却）
    for _id in $(all_acct_ids); do
        _st=$(get_state_field "$_id" 2)
        _cu=$(get_state_field "$_id" 7)
        if [ "$_st" = "cooldown" ] && [ "${_cu:-0}" -le "$_now" ]; then
            check_one "$_id" 1 >/dev/null 2>&1
        fi
    done

    # 2) 扫描全部 idle 号（按上次 others 升序：优先 0 和 -1）
    _cand_order=$(awk -F'\t' '$2=="idle" {o=$5+0; if(o<0) o=0; print o "\t" $1}' "$STATE_FILE" | sort -n | awk '{print $2}')
    _fallback_one=""

    for _cid in $_cand_order; do
        _q=$(query_observer "$_cid")
        case "$_q" in
            OK\|*)
                _rest="${_q#OK|}"
                _tot="${_rest%%|*}"; _rest="${_rest#*|}"
                _our="${_rest%%|*}"; _rest="${_rest#*|}"
                _oth="${_rest%%|*}"
                if [ "$_oth" -eq 0 ]; then
                    set_state_row "$_cid" "idle" "-" "$_tot" "$_oth" "$_now" "0" "precheck_clean(0)"
                    echo "$_cid"
                    return 0
                elif [ "$_oth" -ge "${EVICT_OTHERS_THRESHOLD:-2}" ]; then
                    if [ "${AUTO_EVICT_ON_BUSY:-1}" = "1" ]; then
                        retire_acct "$_cid" "precheck_busy(others=$_oth)"
                    else
                        _cu=$(( _now + COOLDOWN_SEC ))
                        set_state_row "$_cid" "cooldown" "-" "$_tot" "$_oth" "$_now" "$_cu" "precheck_busy(others=$_oth)"
                        log "[$_cid] 上号前复查：他人在线=$_oth (>=${EVICT_OTHERS_THRESHOLD:-2}) → 跳过并进入冷却 ${COOLDOWN_SEC}s"
                    fi
                elif [ "$_oth" -le "${MAX_OTHERS_FOR_SPARE:-0}" ]; then
                    set_state_row "$_cid" "idle" "-" "$_tot" "$_oth" "$_now" "0" "precheck_ok($_oth)"
                    [ -z "$_fallback_one" ] && _fallback_one="$_cid"
                else
                    set_state_row "$_cid" "idle" "-" "$_tot" "$_oth" "$_now" "0" "skip_owner_$_oth"
                    log "[$_cid] 上号前复查：他人在线=$_oth（策略 MAX_OTHERS_FOR_SPARE=${MAX_OTHERS_FOR_SPARE:-0}）→ 暂不启用"
                fi
                ;;
            *)
                log "[$_cid] 上号前复查失败（$_q）→ 保守跳过"
                ;;
        esac
    done

    if [ -n "$_fallback_one" ]; then
        echo "$_fallback_one"
        return 0
    fi
    return 1
}

# ---------- 执行换号到指定设备 ----------
do_swap_dev() {
    _dev="$1"; _target="${2:-}"
    _attempt=0
    _max_attempts=3
    [ -n "$_target" ] && _max_attempts=1

    while [ "$_attempt" -lt "$_max_attempts" ]; do
        _attempt=$(( _attempt + 1 ))
        _now=$(date +%s)
        _old_id=$(id_bound_to_dev "$_dev")

        if [ -n "$_target" ]; then
            # 指定目标号：仍然先做观察者复查，>= 阈值拒绝（防误顶）
            _q=$(query_observer "$_target")
            case "$_q" in
                OK\|*)
                    _rest="${_q#OK|}"; _tot="${_rest%%|*}"; _rest="${_rest#*|}"
                    _our="${_rest%%|*}"; _rest="${_rest#*|}"
                    _oth="${_rest%%|*}"
                    if [ "$_oth" -ge "${EVICT_OTHERS_THRESHOLD:-2}" ]; then
                        if [ "${AUTO_EVICT_ON_BUSY:-1}" = "1" ]; then
                            retire_acct "$_target" "manual_swap_busy(others=$_oth)"
                            echo "POOL_RETIRED $_dev $_target others=$_oth"
                        else
                            _cu=$(( _now + COOLDOWN_SEC ))
                            set_state_row "$_target" "cooldown" "-" "$_tot" "$_oth" "$_now" "$_cu" "manual_swap_busy(others=$_oth)"
                            echo "POOL_BUSY $_dev $_target others=$_oth"
                        fi
                        return 1
                    fi
                    _new_id="$_target"
                    ;;
                *)
                    echo "POOL_ERR $_dev $_target query_fail"
                    return 1
                    ;;
            esac
        else
            _new_id=$(pick_clean_spare) || {
                log "[$_dev] 池中暂无可用闲置号 → 保持排除等待"
                echo "POOL_EMPTY $_dev"
                return 1
            }
        fi

        # 已确认有可用目标号后，再平滑摘除当前线出 ECMP（确保无备用号时不误摘现役线）
        drain_dev "$_dev"

        # 释放原绑定（若原号仍在活跃池且不是 cooldown 则标 idle；保留 yield_ 原因与最新设备数）
        if [ -n "$_old_id" ] && [ "$_old_id" != "$_new_id" ] && [ -n "$(get_acct_row "$_old_id")" ]; then
            _ost=$(get_state_field "$_old_id" 2)
            _ott=$(get_state_field "$_old_id" 4)
            _oot=$(get_state_field "$_old_id" 5)
            _oct=$(get_state_field "$_old_id" 6)
            _ocu=$(get_state_field "$_old_id" 7)
            _ors=$(get_state_field "$_old_id" 8)
            if [ "$_ost" = "active" ]; then
                case "$_ors" in
                    yield_*) _new_ors="$_ors" ;;
                    *)       _new_ors="swapped_out" ;;
                esac
                # 换下后本机会话已释放，total 归为 others（ours=0），避免界面误显示「己 1」
                _new_ott="${_oot:-0}"
                set_state_row "$_old_id" "idle" "-" "$_new_ott" "${_oot:-0}" "${_oct:-$_now}" "0" "$_new_ors"
            else
                set_state_row "$_old_id" "$_ost" "-" "${_ott:-0}" "${_oot:-0}" "${_oct:-$_now}" "${_ocu:-0}" "$_ors"
            fi
        fi

        write_bind_file "$_dev" "$_new_id" || { echo "POOL_ERR $_dev $_new_id bind_fail"; return 1; }
        set_state_row "$_new_id" "active" "$_dev" "1" "0" "$_now" "0" "bound_to_$_dev"
        log "[$_dev] 平滑切号：${_old_id:-无} → $_new_id（已先出 ECMP），开始认证"

        auth_dev_now "$_dev" 1
        _arc=$?
        if [ "$_arc" -eq 0 ]; then
            log "[$_dev][$_new_id] ✅ 换号认证成功并已入池 ECMP"
            echo "POOL_OK $_dev $_new_id swapped"
            return 0
        elif [ "$_arc" -eq 2 ] && [ "${AUTO_EVICT_ON_EXPIRED:-1}" = "1" ]; then
            retire_acct "$_new_id" "auth_expired_or_invalid" "$_dev"
            log "[$_dev][$_new_id] 🛑 账号已到期或凭据无效 → 自动移出账号池，继续尝试下一备用号"
            [ -n "$_target" ] && { echo "POOL_RETIRED $_dev $_new_id expired_or_invalid"; return 1; }
            continue
        else
            _cu=$(( _now + COOLDOWN_SEC ))
            set_state_row "$_new_id" "cooldown" "-" "-1" "-1" "$_now" "$_cu" "auth_fail_on_$_dev"
            log "[$_dev][$_new_id] ❌ 换号认证失败（瞬态）→ 标记冷却"
            echo "POOL_FAIL $_dev $_new_id auth_fail"
            return 1
        fi
    done

    echo "POOL_EMPTY $_dev"
    return 1
}

# ---------- 掉线处理入口（由 raas-guard 调用）----------
cmd_handle_drop() {
    _dev="$1"
    [ -n "$_dev" ] || { echo "POOL_ERR missing_dev"; return 1; }
    acquire_lock || { echo "POOL_ERR lock_busy"; return 1; }
    init_state_if_needed

    _now=$(date +%s)
    _id=$(id_bound_to_dev "$_dev")

    # 0) 防止与后台 patrol 并发竞争：拿锁后若该线已恢复在线，直接恢复入池即可
    case "$(probe_http_code "$_dev")" in
        200|301|403)
            promote_dev "$_dev"
            echo "POOL_OK $_dev ${_id:-unknown} already_online"
            return 0
            ;;
    esac

    # 1) 若当前设备绑着活跃池内账号，先只读查后台设备数决定「安全重登」还是「移出换号」
    if [ -n "$_id" ] && [ -n "$(get_acct_row "$_id")" ]; then
        _q=$(query_observer "$_id")
        case "$_q" in
            OK\|*)
                _rest="${_q#OK|}"
                _tot="${_rest%%|*}"; _rest="${_rest#*|}"
                _our="${_rest%%|*}"; _rest="${_rest#*|}"
                _oth="${_rest%%|*}"
                if [ "$_oth" -lt "${EVICT_OTHERS_THRESHOLD:-2}" ]; then
                    set_state_row "$_id" "active" "$_dev" "$_tot" "$_oth" "$_now" "0" "drop_reauth(others=$_oth)"
                    log "[$_dev][$_id] 后台复查：他人在线=$_oth (<${EVICT_OTHERS_THRESHOLD:-2}) → 判定校园网正常踢线，安全原地重登"
                    auth_dev_now "$_dev"
                    _arc=$?
                    if [ "$_arc" -eq 0 ]; then
                        log "[$_dev][$_id] ✅ 原地重登成功并恢复 ECMP"
                        echo "POOL_OK $_dev $_id reauth"
                        return 0
                    elif [ "$_arc" -eq 2 ] && [ "${AUTO_EVICT_ON_EXPIRED:-1}" = "1" ]; then
                        retire_acct "$_id" "reauth_expired_or_invalid" "$_dev"
                        log "[$_dev][$_id] 🛑 原地重登返回账号到期/无效 → 直接移出账号池并换号"
                    else
                        _cu=$(( _now + COOLDOWN_SEC ))
                        set_state_row "$_id" "cooldown" "-" "$_tot" "$_oth" "$_now" "$_cu" "reauth_fail"
                        log "[$_dev][$_id] ⚠ 原地重登失败 → 冷却并尝试换号"
                    fi
                else
                    if [ "${AUTO_EVICT_ON_BUSY:-1}" = "1" ]; then
                        retire_acct "$_id" "owner_busy(others=$_oth)" "$_dev"
                        log "[$_dev][$_id] 🛑 后台复查：他人在线=$_oth (>=${EVICT_OTHERS_THRESHOLD:-2}) → 判定被号主挤下，绝不重登！直接移出账号池并换号"
                    else
                        _cu=$(( _now + COOLDOWN_SEC ))
                        set_state_row "$_id" "cooldown" "-" "$_tot" "$_oth" "$_now" "$_cu" "owner_busy(others=$_oth)"
                        log "[$_dev][$_id] 🛑 后台复查：他人在线=$_oth (>=${EVICT_OTHERS_THRESHOLD:-2}) → 判定被号主挤下，绝不重登！进入避让冷却 ${COOLDOWN_SEC}s"
                    fi
                fi
                ;;
            *)
                _cu=$(( _now + COOLDOWN_SEC ))
                set_state_row "$_id" "cooldown" "-" "-1" "-1" "$_now" "$_cu" "query_err($_q)"
                log "[$_dev][$_id] ⚠ 后台复查失败（$_q）→ 保守礼让冷却（不移出池）"
                ;;
        esac
    fi

    # 2) 若开启自动轮换，则挑下一个干净备用号顶上
    if [ "$AUTO_SWAP" = "1" ]; then
        do_swap_dev "$_dev"
        return $?
    else
        log "[$_dev] AUTO_SWAP=0（纯手动模式）→ 暂留排除表等待人工操作"
        echo "POOL_WAIT $_dev manual_mode"
        return 1
    fi
}

# ---------- 定时主动巡检（默认 5 分钟一次）：查在用池线号主是否上线，有干净热备则平滑让位 ----------
cmd_patrol() {
    acquire_lock || { echo "PATROL_ERR lock_busy"; return 1; }
    init_state_if_needed
    _p_checked=0; _p_yielded=0; _p_evicted=0

    # 先快照当前所有 active 且绑在设备上的池账号（避免巡检过程中修改 state.tsv 影响遍历）
    _active_pairs=$(awk -F'\t' '$2=="active" && $3!="-" && $3!="" {print $1 ":" $3}' "$STATE_FILE" 2>/dev/null)
    for _pair in $_active_pairs; do
        _pid="${_pair%%:*}"
        _pdev="${_pair#*:}"
        [ -n "$(get_acct_row "$_pid")" ] || continue
        _p_checked=$(( _p_checked + 1 ))
        _pnow=$(date +%s)

        _pq=$(query_observer "$_pid")
        case "$_pq" in
            OK\|*)
                _pr="${_pq#OK|}"
                _ptot="${_pr%%|*}"; _pr="${_pr#*|}"
                _pour="${_pr%%|*}"; _pr="${_pr#*|}"
                _poth="${_pr%%|*}"

                if [ "$_poth" -ge "${EVICT_OTHERS_THRESHOLD:-2}" ]; then
                    if [ "${AUTO_EVICT_ON_BUSY:-1}" = "1" ]; then
                        retire_acct "$_pid" "patrol_busy(others=$_poth)" "$_pdev"
                        log "[$_pdev][$_pid] 巡检发现他人在线=$_poth (>=${EVICT_OTHERS_THRESHOLD:-2}) → 直接移出账号池并平滑换号"
                    else
                        _pcu=$(( _pnow + COOLDOWN_SEC ))
                        set_state_row "$_pid" "cooldown" "-" "$_ptot" "$_poth" "$_pnow" "$_pcu" "patrol_busy(others=$_poth)"
                    fi
                    _p_evicted=$(( _p_evicted + 1 ))
                    if [ "$AUTO_SWAP" = "1" ]; then
                        do_swap_dev "$_pdev" >/dev/null
                    fi
                elif [ "$_poth" -ge 1 ]; then
                    if [ "${PROACTIVE_YIELD:-1}" = "1" ] && [ "$AUTO_SWAP" = "1" ]; then
                        # 记录最新在线数与礼让原因；do_swap_dev 会先确认存在 others=0 干净热备，再平滑摘除换号
                        set_state_row "$_pid" "active" "$_pdev" "$_ptot" "$_poth" "$_pnow" "0" "yield_owner(others=$_poth)"
                        _sw_out=$(do_swap_dev "$_pdev" 2>&1 | tail -n 1)
                        case "$_sw_out" in
                            POOL_OK\ *)
                                _p_yielded=$(( _p_yielded + 1 ))
                                log "[$_pdev][$_pid] 巡检发现号主上线（others=$_poth）→ 已平滑让位（$_sw_out），原号回闲置避让"
                                ;;
                            *)
                                set_state_row "$_pid" "active" "$_pdev" "$_ptot" "$_poth" "$_pnow" "0" "coexist_no_spare(others=$_poth)"
                                log "[$_pdev][$_pid] 巡检发现号主上线（others=$_poth），暂无干净热备 → 保持共存不中断"
                                ;;
                        esac
                    else
                        set_state_row "$_pid" "active" "$_pdev" "$_ptot" "$_poth" "$_pnow" "0" "patrol_ok(others=$_poth)"
                    fi
                else
                    set_state_row "$_pid" "active" "$_pdev" "$_ptot" "$_poth" "$_pnow" "0" "patrol_ok(others=0)"
                fi
                ;;
            *)
                log "[$_pdev][$_pid] 主动巡检查询失败（$_pq）→ 跳过不动现役线"
                ;;
        esac
    done

    echo "PATROL_OK checked=$_p_checked yielded=$_p_yielded evicted=$_p_evicted"
    return 0
}

# ---------- 状态输出（支持表格与 --json，给后续监控面板直接调用；只读不写文件）----------
cmd_status() {
    _json=0
    [ "$1" = "--json" ] && _json=1
    [ -s "$STATE_FILE" ] || init_state_if_needed
    _now=$(date +%s)
    _ret_cnt=0
    [ -f "$RETIRED_FILE" ] && _ret_cnt=$(awk -F'\t' '$1 ~ /^P[0-9]+$/ {c++} END{print c+0}' "$RETIRED_FILE" 2>/dev/null)

    if [ "$_json" = "1" ]; then
        P_ACCTS="$ACCTS_FILE" P_STATE="$STATE_FILE" P_NOW="$_now" \
        P_SWAP="$AUTO_SWAP" P_CD="$COOLDOWN_SEC" P_EVICT="${AUTO_EVICT_ON_BUSY:-1}" \
        P_ETHR="${EVICT_OTHERS_THRESHOLD:-2}" P_YIELD="${PROACTIVE_YIELD:-1}" \
        P_PATROL="${PATROL_INTERVAL:-300}" P_RETCNT="$_ret_cnt" lua -e '
            local accts = {}
            for l in io.lines(os.getenv("P_ACCTS")) do
                local id, u, p, note = l:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t?(.*)$")
                if id then accts[id] = {user=u, note=note or ""} end
            end
            local now = tonumber(os.getenv("P_NOW")) or 0
            local items = {}
            local c_act, c_idle, c_cd = 0, 0, 0
            for l in io.lines(os.getenv("P_STATE")) do
                local id, st, dv, tt, ot, ct, cu, rs = l:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t?(.*)$")
                if id and accts[id] then
                    if st == "active" then c_act = c_act + 1
                    elseif st == "idle" then c_idle = c_idle + 1
                    elseif st == "cooldown" then c_cd = c_cd + 1 end
                    local rem = (tonumber(cu) or 0) - now
                    if rem < 0 then rem = 0 end
                    local function esc(x) return (x or ""):gsub("\\","\\\\"):gsub("\"","\\\"") end
                    items[#items+1] = string.format(
                        "{\"id\":\"%s\",\"user\":\"%s\",\"status\":\"%s\",\"dev\":\"%s\",\"total\":%d,\"others\":%d,\"last_check\":%d,\"cooldown_left\":%d,\"reason\":\"%s\",\"note\":\"%s\"}",
                        id, esc(accts[id].user), esc(st), esc(dv), tonumber(tt) or -1, tonumber(ot) or -1,
                        tonumber(ct) or 0, rem, esc(rs), esc(accts[id].note)
                    )
                end
            end
            io.write(string.format("{\"auto_swap\":%d,\"auto_evict\":%d,\"evict_threshold\":%d,\"proactive_yield\":%d,\"patrol_interval\":%d,\"cooldown_sec\":%d,\"summary\":{\"active\":%d,\"idle\":%d,\"cooldown\":%d,\"retired\":%d},\"accounts\":[%s]}\n",
                tonumber(os.getenv("P_SWAP")) or 1, tonumber(os.getenv("P_EVICT")) or 1,
                tonumber(os.getenv("P_ETHR")) or 2, tonumber(os.getenv("P_YIELD")) or 1,
                tonumber(os.getenv("P_PATROL")) or 300, tonumber(os.getenv("P_CD")) or 3600,
                c_act, c_idle, c_cd, tonumber(os.getenv("P_RETCNT")) or 0, table.concat(items, ",")))
        '
    else
        printf '=== 账号池状态（AUTO_SWAP=%s / AUTO_EVICT=%s(>=%s) / 已归档=%s）===\n' \
            "$AUTO_SWAP" "${AUTO_EVICT_ON_BUSY:-1}" "${EVICT_OTHERS_THRESHOLD:-2}" "$_ret_cnt"
        printf '%-4s %-15s %-9s %-8s %-6s %-6s %-8s %s\n' "ID" "学号" "状态" "绑定口" "总数" "他人" "剩余冷却" "原因"
        while IFS='	' read -r _id _st _dv _tt _ot _ct _cu _rs; do
            [ -n "$_id" ] || continue
            _u=$(get_acct_row "$_id" | awk -F'\t' '{print $2}')
            [ -n "$_u" ] || continue
            _rem=$(( ${_cu:-0} - _now ))
            [ "$_rem" -lt 0 ] && _rem=0
            printf '%-4s %-15s %-9s %-8s %-6s %-6s %-8s %s\n' "$_id" "$_u" "$_st" "$_dv" "$_tt" "$_ot" "${_rem}s" "$_rs"
        done < "$STATE_FILE"
    fi
}

# ---------- 主分发 ----------
SUB="${1:-status}"
shift 2>/dev/null || true

case "$SUB" in
    status)
        cmd_status "$@"
        ;;
    check)
        _t="${1:-all}"; _ar=0
        [ "$2" = "--auto-release" ] && _ar=1
        acquire_lock || exit 1
        init_state_if_needed
        if [ "$_t" = "all" ]; then
            for _id in $(all_acct_ids); do
                check_one "$_id" "$_ar"
            done
        else
            check_one "$_t" "$_ar"
        fi
        ;;
    recheck-cooldown)
        acquire_lock || exit 1
        init_state_if_needed
        _now=$(date +%s)
        for _id in $(all_acct_ids); do
            _st=$(get_state_field "$_id" 2)
            _cu=$(get_state_field "$_id" 7)
            if [ "$_st" = "cooldown" ] && [ "${_cu:-0}" -le "$_now" ]; then
                check_one "$_id" 1
            fi
        done
        ;;
    patrol)
        cmd_patrol
        ;;
    set-mode)
        _sm="$1"
        case "$_sm" in
            auto)   _sv=1 ;;
            manual) _sv=0 ;;
            *)      echo "用法: $0 set-mode <auto|manual>" >&2; exit 1 ;;
        esac
        acquire_lock || exit 1
        [ -f "$CONF_FILE" ] || : > "$CONF_FILE"
        _ctmp="$CONF_FILE.tmp.$$"
        if grep -q '^AUTO_SWAP=' "$CONF_FILE" 2>/dev/null; then
            sed "s/^AUTO_SWAP=.*/AUTO_SWAP=$_sv/" "$CONF_FILE" > "$_ctmp"
        else
            { cat "$CONF_FILE" 2>/dev/null; printf 'AUTO_SWAP=%s\n' "$_sv"; } > "$_ctmp"
        fi
        chmod 600 "$_ctmp" && mv "$_ctmp" "$CONF_FILE"
        log "[配置] 换号模式切换为：$_sm (AUTO_SWAP=$_sv)"
        echo "MODE_OK $_sm AUTO_SWAP=$_sv"
        ;;
    handle-drop)
        cmd_handle_drop "$@"
        ;;
    reauth)
        _dev="$1"; _force=0
        [ "$2" = "--force" ] && _force=1
        [ -n "$_dev" ] || { echo "用法: $0 reauth <dev> [--force]" >&2; exit 1; }
        acquire_lock || exit 1
        init_state_if_needed
        _id=$(id_bound_to_dev "$_dev")
        [ -n "$_id" ] || { echo "POOL_ERR $_dev unbound"; exit 1; }
        if [ "$_force" != "1" ]; then
            _q=$(query_observer "$_id")
            case "$_q" in
                OK\|*)
                    _rest="${_q#OK|}"; _tot="${_rest%%|*}"; _rest="${_rest#*|}"
                    _our="${_rest%%|*}"; _rest="${_rest#*|}"
                    _oth="${_rest%%|*}"
                    if [ "$_oth" -ge "${EVICT_OTHERS_THRESHOLD:-2}" ]; then
                        if [ "${AUTO_EVICT_ON_BUSY:-1}" = "1" ]; then
                            retire_acct "$_id" "manual_reauth_busy(others=$_oth)" "$_dev"
                            echo "POOL_RETIRED $_dev $_id others=$_oth"
                        else
                            echo "POOL_BUSY $_dev $_id others=$_oth (加 --force 可强制)"
                        fi
                        exit 1
                    fi
                    ;;
                *)
                    echo "POOL_ERR $_dev $_id query_fail"
                    exit 1
                    ;;
            esac
        fi
        auth_dev_now "$_dev" "$_force"
        _arc=$?
        if [ "$_arc" -eq 0 ]; then
            set_state_row "$_id" "active" "$_dev" "1" "0" "$(date +%s)" "0" "manual_reauth_ok"
            echo "POOL_OK $_dev $_id reauth"
            exit 0
        elif [ "$_arc" -eq 2 ] && [ "${AUTO_EVICT_ON_EXPIRED:-1}" = "1" ]; then
            retire_acct "$_id" "manual_reauth_expired" "$_dev"
            echo "POOL_RETIRED $_dev $_id expired_or_invalid"
            exit 1
        else
            echo "POOL_FAIL $_dev $_id reauth_fail"
            exit 1
        fi
        ;;
    swap)
        _dev="$1"; _target="$2"
        [ -n "$_dev" ] || { echo "用法: $0 swap <dev> [Pxx]" >&2; exit 1; }
        acquire_lock || exit 1
        init_state_if_needed
        do_swap_dev "$_dev" "$_target"
        ;;
    release)
        _t="${1:-all}"; _force=0
        [ "$2" = "--force" ] && _force=1
        acquire_lock || exit 1
        init_state_if_needed
        _ids="$_t"
        [ "$_t" = "all" ] && _ids=$(all_acct_ids)
        for _id in $_ids; do
            _st=$(get_state_field "$_id" 2)
            [ "$_st" = "cooldown" ] || [ "$_force" = "1" ] || continue
            if [ "$_force" = "1" ]; then
                [ "$_st" = "active" ] || set_state_row "$_id" "idle" "-" "0" "0" "$(date +%s)" "0" "manual_force_release"
                echo "RELEASED $_id (force)"
            else
                check_one "$_id" 1
            fi
        done
        ;;
    bind)
        _bdev="$1"; _bid="$2"
        [ -n "$_bdev" ] && [ -n "$_bid" ] || { echo "用法: $0 bind <dev> <Pxx>" >&2; exit 1; }
        acquire_lock || exit 1
        init_state_if_needed
        write_bind_file "$_bdev" "$_bid" || { echo "BIND_FAIL $_bdev $_bid"; exit 1; }
        set_state_row "$_bid" "active" "$_bdev" "0" "0" "$(date +%s)" "0" "manual_bind"
        echo "BOUND $_bdev $_bid"
        ;;
    assign-free)
        _dev="$1"
        [ -n "$_dev" ] || { echo "用法: $0 assign-free <dev>" >&2; exit 1; }
        acquire_lock || exit 1
        init_state_if_needed
        do_swap_dev "$_dev"
        ;;
    remove|retire)
        _rm_id="$1"; shift 2>/dev/null || true
        _rm_rs="manual_remove"; _rm_mode=""
        for _arg in "$@"; do
            case "$_arg" in
                --swap)  _rm_mode="swap" ;;
                --force) _rm_mode="force" ;;
                *)       _rm_rs="$_arg" ;;
            esac
        done
        [ -n "$_rm_id" ] || { echo "用法: $0 remove <Pxx> [reason] [--swap|--force]" >&2; exit 1; }
        acquire_lock || exit 1
        init_state_if_needed
        [ -n "$(get_acct_row "$_rm_id")" ] || { echo "REMOVE_ERR $_rm_id not_found"; exit 1; }
        _rm_st=$(get_state_field "$_rm_id" 2)
        _rm_dv=$(get_state_field "$_rm_id" 3)
        if [ "$_rm_st" = "active" ] && [ -n "$_rm_dv" ] && [ "$_rm_dv" != "-" ]; then
            if [ "$_rm_mode" = "swap" ]; then
                do_swap_dev "$_rm_dv" || { echo "REMOVE_ERR $_rm_id swap_failed_on_$_rm_dv"; exit 1; }
                _rm_dv="-"
            elif [ "$_rm_mode" != "force" ]; then
                echo "REMOVE_ERR $_rm_id active_on_$_rm_dv (加 --swap 先换号再移除，或 --force 直接解绑移除)"
                exit 1
            fi
        fi
        retire_acct "$_rm_id" "$_rm_rs" "$_rm_dv" && echo "REMOVED $_rm_id ($_rm_rs)"
        ;;
    add)
        _au="$1"; _ap="$2"; _an="${3:-新增备用}"
        [ -n "$_au" ] && [ -n "$_ap" ] || { echo "用法: $0 add <学号> <密码> [备注]" >&2; exit 1; }
        acquire_lock || exit 1
        init_state_if_needed
        if awk -F'\t' -v u="$_au" '$2==u{f=1} END{exit !f}' "$ACCTS_FILE" 2>/dev/null; then
            echo "ADD_ERR $_au already_in_pool"
            exit 1
        fi
        _max_num=$( { cat "$ACCTS_FILE" 2>/dev/null; cat "$RETIRED_FILE" 2>/dev/null; } \
            | awk -F'\t' '$1 ~ /^P[0-9]+$/ {n=substr($1,2)+0; if(n>m) m=n} END{print m+0}' )
        _next_id=$(printf 'P%02d' $(( _max_num + 1 )))
        printf '%s\t%s\t%s\t%s\n' "$_next_id" "$_au" "$_ap" "$_an" >> "$ACCTS_FILE"
        chmod 600 "$ACCTS_FILE" 2>/dev/null
        set_state_row "$_next_id" "idle" "-" "-1" "-1" "0" "0" "added_manual"
        log "[$_next_id]($_au) 手动加入活跃账号池（备注：$_an）"
        echo "ADDED $_next_id $_au"
        ;;
    retired)
        if [ "$1" = "--json" ]; then
            P_RET="$RETIRED_FILE" lua -e '
                local f = io.open(os.getenv("P_RET") or "", "r")
                local items = {}
                local function esc(x) return (x or ""):gsub("\\","\\\\"):gsub("\"","\\\"") end
                if f then
                    for l in f:lines() do
                        local id, u, p, note, ts, rs = l:match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]*)\t?(.*)$")
                        if id and id:match("^P%d+$") then
                            items[#items+1] = string.format(
                                "{\"id\":\"%s\",\"user\":\"%s\",\"note\":\"%s\",\"retired_at\":\"%s\",\"reason\":\"%s\"}",
                                esc(id), esc(u), esc(note), esc(ts), esc(rs)
                            )
                        end
                    end
                    f:close()
                end
                io.write(string.format("{\"retired\":[%s]}\n", table.concat(items, ",")))
            '
            exit 0
        fi
        if [ ! -f "$RETIRED_FILE" ] || [ ! -s "$RETIRED_FILE" ]; then
            echo "=== 已归档移出账号：无 ==="
            exit 0
        fi
        echo "=== 已移出归档账号（$RETIRED_FILE）==="
        printf '%-4s %-15s %-19s %-24s %s\n' "ID" "学号" "移出时间" "原因" "备注"
        awk -F'\t' '$1 ~ /^P[0-9]+$/ { printf "%-4s %-15s %-19s %-24s %s\n", $1, $2, $5, $6, $4 }' "$RETIRED_FILE"
        ;;
    restore)
        _rs_id="$1"
        [ -n "$_rs_id" ] || { echo "用法: $0 restore <Pxx>" >&2; exit 1; }
        acquire_lock || exit 1
        init_state_if_needed
        [ -f "$RETIRED_FILE" ] || { echo "RESTORE_ERR no_retired_file"; exit 1; }
        _rs_row=$(awk -F'\t' -v id="$_rs_id" '$1==id {row=$0} END{print row}' "$RETIRED_FILE")
        [ -n "$_rs_row" ] || { echo "RESTORE_ERR $_rs_id not_found"; exit 1; }
        if [ -n "$(get_acct_row "$_rs_id")" ]; then
            echo "RESTORE_ERR $_rs_id already_active"
            exit 1
        fi
        _rs_u=$(printf '%s\n' "$_rs_row" | awk -F'\t' '{print $2}')
        _rs_p=$(printf '%s\n' "$_rs_row" | awk -F'\t' '{print $3}')
        _rs_n=$(printf '%s\n' "$_rs_row" | awk -F'\t' '{print $4}')
        printf '%s\t%s\t%s\t%s\n' "$_rs_id" "$_rs_u" "$_rs_p" "$_rs_n" >> "$ACCTS_FILE"
        chmod 600 "$ACCTS_FILE" 2>/dev/null
        _rs_tmp="$RETIRED_FILE.tmp.$$"
        awk -F'\t' -v id="$_rs_id" '$1!=id {print}' "$RETIRED_FILE" > "$_rs_tmp" \
            && chmod 600 "$_rs_tmp" && mv "$_rs_tmp" "$RETIRED_FILE"
        set_state_row "$_rs_id" "idle" "-" "-1" "-1" "0" "0" "restored_from_retired"
        log "[$_rs_id]($_rs_u) 已从 retired.tsv 恢复回活跃池（idle）"
        echo "RESTORED $_rs_id $_rs_u"
        ;;
    *)
        echo "未知子命令: $SUB（支持: status|check|recheck-cooldown|handle-drop|reauth|swap|release|bind|assign-free|remove|add|retired|restore）" >&2
        exit 1
        ;;
esac
