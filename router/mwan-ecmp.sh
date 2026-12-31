#!/bin/sh
# ============================================================
#  多线 ECMP 分流 v4 —— 配置驱动版（2026-12-11）
#
#  相对 v3(new5) 的变化：
#    ★ 线路清单不再硬编码 IF1..IF4，改为从 /etc/mwan-lines.conf 读取：
#        LINE1=eth1:10.10.0.1     ← 设备:网关
#        LINE2=eth0.3:10.10.0.1
#        LINE3=eth0.4:10.10.0.1
#        LINE4=eth1b:10.10.0.1
#        LINE5=eth1c:10.10.0.1
#        ...
#      加线只需在 conf 追加一行，无需改脚本。
#      兼容旧 conf：若无 LINE<n>，则回退到旧的 IF1/GW1..IF4/GW4 写法。
#
#    其余逻辑（锁、dry-run、排除机制、N 态决策、lastok 回落）完全沿用 v3。
#
#  回滚：cp /etc/mwan-ecmp.sh.bak-20261211 /etc/mwan-ecmp.sh 后跑一次
# ============================================================

LOG=/tmp/mwan-ecmp.log
ENABLE=/etc/mwan-ecmp.enabled
LOCKDIR=/var/lock/mwan-ecmp.lockdir
LASTOK=/var/run/mwan-ecmp.lastok
RERUN=/var/run/mwan-ecmp.rerun
EXCLUDE=/var/run/mwan-ecmp.exclude
CONF=/etc/mwan-lines.conf

# ---------- dry-run 开关 ----------
#   执行包原写法用 sed 's|^ip route replace default|echo DRYRUN ...|' 做预演，
#   但 ip route replace 全带前导空格，^ 锚定永不命中 → 实为真跑。
#   用法：MWAN_DRYRUN=1 sh /etc/mwan-ecmp.sh
MWAN_DRYRUN=${MWAN_DRYRUN:-0}
if [ "$MWAN_DRYRUN" = "1" ]; then
    ipr()  { echo "DRYRUN ip route $*"; }
    ipru() { echo "DRYRUN ip rule $*"; }
else
    ipr()  { ip route "$@"; }
    ipru() { ip rule "$@"; }
fi

# ---------- 线路清单（配置驱动）----------
# CONFLINES: 形如 "eth1:10.10.0.1 eth0.3:10.10.0.1 ..."
CONFLINES=""
BINDING=untested

[ -f "$CONF" ] && . "$CONF" 2>/dev/null

# 优先用 LINE<n> 形式（新）
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    eval "_ln=\${LINE$i:-}"
    [ -n "$_ln" ] && CONFLINES="$CONFLINES $_ln"
done

# 回退：旧 IF/GW 形式
if [ -z "$CONFLINES" ]; then
    for i in 1 2 3 4; do
        eval "_if=\${IF$i:-}"; eval "_gw=\${GW$i:-}"
        [ -n "$_if" ] && CONFLINES="$CONFLINES ${_if}:${_gw:-10.10.0.1}"
    done
fi

# 最终兜底：硬编码两条主力线（保证脚本永远不会"一条线都没有"）
[ -z "$CONFLINES" ] && CONFLINES="eth1:10.10.0.1 eth0.3:10.10.0.1"

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }
ip4() { ip -4 addr show "$1" 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}'; }
excluded() { [ -f "$EXCLUDE" ] && grep -qxF "$1" "$EXCLUDE" 2>/dev/null; }

gw_of() {
    _d="$1"; _c="$2"
    [ -n "$_c" ] && { echo "$_c"; return; }
    ip route show default 2>/dev/null | awk -v d="$_d" \
        '{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1)==d) for(j=1;j<=NF;j++) if($j=="via"){print $(j+1); exit}}'
}

cleanup() {
    rm -f "$LOCKDIR/pid" 2>/dev/null
    rmdir "$LOCKDIR" 2>/dev/null
}
trap 'cleanup; exit 0' INT TERM
trap cleanup EXIT

# ---------- kill-switch ----------
[ -f "$ENABLE" ] || { log "kill-switch 未启用（缺 $ENABLE），退出"; exit 0; }

# ---------- 并发锁 ----------
if [ "$MWAN_DRYRUN" = "1" ]; then
    :
elif ! mkdir "$LOCKDIR" 2>/dev/null; then
    _lp=$(cat "$LOCKDIR/pid" 2>/dev/null)
    if [ -z "$_lp" ]; then sleep 2; _lp=$(cat "$LOCKDIR/pid" 2>/dev/null); fi
    if [ -n "$_lp" ] && [ -d "/proc/$_lp" ]; then
        touch "$RERUN" 2>/dev/null
        log "已有实例在跑（PID $_lp），已登记重跑标记，退出"
        exit 0
    fi
    rm -f "$LOCKDIR/pid" 2>/dev/null
    rmdir "$LOCKDIR" 2>/dev/null
    mkdir "$LOCKDIR" 2>/dev/null || { log "锁状态异常，退出"; exit 0; }
    log "清掉残留锁（原持有 PID ${_lp:-空} 已死或未登记），接管"
fi
[ "$MWAN_DRYRUN" = "1" ] || echo $$ > "$LOCKDIR/pid"

# ---------- 把线路名拆成并行数组 ----------
# 用空格分隔的两个列表：DEVS / GWS（下标同步）
DEVS=""; GWS=""
for pair in $CONFLINES; do
    DEVS="$DEVS ${pair%%:*}"
    GWS="$GWS ${pair##*:}"
done

# ---------- ARP / rp_filter / 多路径哈希 ----------
if [ "$MWAN_DRYRUN" != "1" ]; then
    sysctl -w net.ipv4.fib_multipath_hash_policy=1 >/dev/null 2>&1
    for i in all $DEVS; do
        [ -d "/proc/sys/net/ipv4/conf/$i" ] || continue
        echo 0 > "/proc/sys/net/ipv4/conf/$i/arp_filter"   2>/dev/null
        echo 1 > "/proc/sys/net/ipv4/conf/$i/arp_ignore"   2>/dev/null
        echo 2 > "/proc/sys/net/ipv4/conf/$i/arp_announce" 2>/dev/null
        echo 2 > "/proc/sys/net/ipv4/conf/$i/rp_filter"    2>/dev/null
    done
fi

# ---------- 每线独立源路由表（表 101+序号 / 规则 111+序号）----------
#  目的：让路由器自身从某条线地址发出的流量固定走该线，避免 ECMP 哈希把
#        「出口」和「源地址」拆散（arp_announce=2 依赖二者一致）。
#  边界：本段只建表 + 建规则；arp_filter 全口保持 0，不在此处开启。
#  网段：按本口实际地址用 ipcalc.sh 推导，不写死前缀（eth0.3 无 proto kernel 路由）。
#  幂等：表与规则均已就位则跳过写入；规则冲突用「先加新、再按精确 from 删旧」。
_k=0
for _d in $DEVS; do
    _k=$((_k + 1))
    _gw=$(echo "$GWS" | awk -v k="$_k" '{print $k}')
    _ip=$(ip4 "$_d")
    _tbl=$((100 + _k))
    _pref=$((110 + _k))

    if [ ! -d "/sys/class/net/$_d" ]; then
        log "源路由：line$_k $_d 接口不存在，跳过"
        continue
    fi
    if [ -z "$_ip" ] || [ -z "$_gw" ]; then
        log "源路由：line$_k $_d 缺 IP('$_ip') 或网关('$_gw')，跳过"
        continue
    fi

    # 网段推导：用本口地址的掩码长度交给 ipcalc.sh 算网络号
    _cidr=$(ip -4 addr show "$_d" 2>/dev/null | awk '/inet /{print $2; exit}')
    _pfx=""
    case "$_cidr" in
        */*) _pfx=$(/bin/ipcalc.sh "$_ip" "${_cidr#*/}" 2>/dev/null \
                     | awk -F= '/^NETWORK=/{n=$2} /^PREFIX=/{p=$2} END{if (n != "" && p != "") print n"/"p}') ;;
    esac
    if [ -z "$_pfx" ]; then
        log "源路由：line$_k $_d 网段推导失败（cidr='$_cidr'），跳过"
        continue
    fi

    # 幂等判断：只有正式执行时才比对现状
    # 注意：ip rule show 显示主机前缀时省略 /32，故用 (/32)? 兼容两种写法
    _need=1
    if [ "$MWAN_DRYRUN" != "1" ]; then
        _need=0
        ip route show table "$_tbl" 2>/dev/null | grep -qF "$_pfx dev $_d" || _need=1
        ip route show table "$_tbl" 2>/dev/null | grep -qF "default via $_gw dev $_d" || _need=1
        ip rule show | grep -qE "^$_pref:[[:space:]]+from $_ip(/32)? lookup $_tbl\$" || _need=1
    fi

    if [ "$_need" = "0" ]; then
        log "源路由：line$_k $_d 已幂等就位（table $_tbl / pref $_pref），跳过写入"
    else
        ipr replace "$_pfx" dev "$_d" src "$_ip" table "$_tbl"
        ipr replace default via "$_gw" dev "$_d" table "$_tbl"

        if [ "$MWAN_DRYRUN" = "1" ]; then
            ipru add from "$_ip/32" table "$_tbl" pref "$_pref"
        else
            if ip rule show | grep -qE "^$_pref:[[:space:]]+from $_ip(/32)? lookup $_tbl\$"; then
                log "源路由：line$_k $_d 规则已就位（pref $_pref），不重复添加"
            else
                ipru add from "$_ip/32" table "$_tbl" pref "$_pref"
            fi
            # 同 pref 但指向别处的残留按「精确 from」清掉（不碰本次目标规则）
            ip rule show | grep -E "^$_pref:" \
                | grep -vE "from $_ip(/32)? lookup $_tbl\$" \
                | while read -r _rl; do
                    _oldf=$(printf '%s\n' "$_rl" | awk '{print $3}')
                    if [ -n "$_oldf" ] && [ "$_oldf" != "all" ] \
                       && ip rule del from "$_oldf" pref "$_pref" 2>/dev/null; then
                        log "源路由：line$_k $_d 清掉 pref $_pref 残留（from $_oldf）"
                    fi
                done
        fi
        log "源路由：line$_k $_d 写入 table $_tbl（$_pfx via $_gw，src $_ip）/ pref $_pref"
    fi

    # 自校验：出口必须回到本口，且必须命中本线表（防止主表巧合造成的假阳性）
    _rg=$(ip route get "$_gw" from "$_ip" 2>/dev/null)
    _out=$(printf '%s\n' "$_rg" | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1)
    _tblout=$(printf '%s\n' "$_rg" | sed -n 's/.* table \([0-9][0-9]*\).*/\1/p' | head -n 1)
    if [ "$MWAN_DRYRUN" = "1" ]; then
        echo "[DRYRUN 自检] $_d：ip=$_ip pfx=$_pfx gw=$_gw table=$_tbl pref=$_pref 当前出口=${_out:-未知} 当前表=${_tblout:-main}（正式执行后应为 $_d / table $_tbl）"
    elif [ "$_out" = "$_d" ] && [ "$_tblout" = "$_tbl" ]; then
        log "源路由：line$_k $_d 自检 OK（$_ip → table $_tbl via $_gw dev $_out）"
    else
        log "源路由：line$_k $_d 自检未通过（期望 $_d/table $_tbl，实际 ${_out:-未知}/${_tblout:-main}）——仅影响本机源地址流量"
    fi
done

# ---------- 就绪等待：前两条线最多 40s；其余已存在但无 IP 的再等 10s ----------
_n=0
while [ "$_n" -lt 20 ]; do
    _ok=1
    for d in $DEVS; do
        [ -d "/sys/class/net/$d" ] || continue
        [ -n "$(ip4 "$d")" ] || _ok=0
    done
    [ "$_ok" = "1" ] && break
    sleep 2
    _n=$((_n + 1))
done
for d in $DEVS; do
    [ -d "/sys/class/net/$d" ] || continue
    [ -n "$(ip4 "$d")" ] && continue
    _m=0
    while [ "$_m" -lt 5 ]; do
        [ -n "$(ip4 "$d")" ] && break
        sleep 2
        _m=$((_m + 1))
    done
done

# ---------- 逐口探活 ----------
alive() {
    [ -n "$(ip4 "$1")" ] || return 1
    _g=$(gw_of "$1" "$2")
    [ -n "$_g" ] || return 1
    ping -I "$1" -c 2 -W 2 "$_g" >/dev/null 2>&1
}

NH=""
N=0
_REPORT=""
_i=0
for d in $DEVS; do
    _i=$((_i + 1))
    _gw=$(echo "$GWS" | awk -v k="$_i" '{print $k}')
    if [ ! -d "/sys/class/net/$d" ]; then
        _REPORT="$_REPORT ${d}=0(不存在)"
        continue
    fi
    _p=0; _x=""
    if excluded "$d"; then
        _x="[排除]"
    else
        alive "$d" "$_gw" && _p=1
    fi
    _REPORT="$_REPORT ${d}=$_p$_x"
    if [ "$_p" = "1" ]; then
        NH="${NH:+$NH }nexthop via $(gw_of "$d" "$_gw") dev $d weight 1"
        N=$((N + 1))
    fi
done

log "探活(绑定=$BINDING)：$_REPORT"

# ---------- 动态拼 nexthop ----------
ecmp_sig_current() {
    ip route show default 2>/dev/null | awk '/via/{gw="";dev="";for(i=1;i<=NF;i++){if($i=="via")gw=$(i+1);if($i=="dev")dev=$(i+1);} if(gw!="" && dev!="") print gw, dev}' | sort
}
ecmp_sig_target() {
    printf '%s\n' "$1" | awk '{for(i=1;i<=NF;i++){if($i=="via")gw=$(i+1);if($i=="dev"){dev=$(i+1); if(gw!="" && dev!="") print gw, dev; gw=""; dev=""}}}' | sort
}
_CUR_SIG=$(ecmp_sig_current)
_TGT_SIG=$(ecmp_sig_target "$NH")

if [ "$N" -ge 2 ]; then
    if [ -n "$_CUR_SIG" ] && [ "$_CUR_SIG" = "$_TGT_SIG" ] && [ "$MWAN_DRYRUN" != "1" ]; then
        _first=$(echo "$NH" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
        echo "$_first" > "$LASTOK"
        log "✅ ECMP $N 线无变化，跳过路由刷新"
    elif ipr replace default $NH 2>>"$LOG"; then
        _first=$(echo "$NH" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
        [ "$MWAN_DRYRUN" = "1" ] || echo "$_first" > "$LASTOK"
        log "✅ ECMP $N 线已生效（$NH）"
    else
        log "❌ ECMP 设置失败（$NH）"
    fi
elif [ "$N" = "1" ]; then
    _dev=$(echo "$NH" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    _gw=$(echo "$NH"  | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')
    if [ -n "$_CUR_SIG" ] && [ "$_CUR_SIG" = "$_gw $_dev" ] && [ "$MWAN_DRYRUN" != "1" ]; then
        echo "$_dev" > "$LASTOK"
        log "⚠ 仅 $_dev 可用（单线无变化，跳过路由刷新）"
    else
        ipr replace default via "$_gw" dev "$_dev" 2>>"$LOG" \
            && { [ "$MWAN_DRYRUN" = "1" ] || echo "$_dev" > "$LASTOK"; log "⚠ 仅 $_dev 可用，单线"; }
    fi
else
    _ld=$(cat "$LASTOK" 2>/dev/null)
    if [ -n "$_ld" ] && [ -n "$(ip4 "$_ld")" ]; then
        _lg=""
        _j=0
        for d in $DEVS; do
            _j=$((_j + 1))
            [ "$d" = "$_ld" ] && _lg=$(echo "$GWS" | awk -v k="$_j" '{print $k}')
        done
        _kg=$(ip route show dev "$_ld" 2>/dev/null | awk '/via/ {print $3; exit}')
        _lg=${_kg:-$_lg}
        ipr replace default via "$_lg" dev "$_ld" 2>>"$LOG" \
            && log "⚠ 全部线路不可用/被排除：回落上次出口 $_ld"
    else
        log "⚠ 全部线路不可用且无历史出口，保持现状"
    fi
fi

cleanup

# ---------- dry-run 判据汇总 ----------
if [ "$MWAN_DRYRUN" = "1" ]; then
    echo "--- DRYRUN 判据 ---"
    echo "线路清单：$CONFLINES"
    echo "探活：$_REPORT"
    echo "将执行：ip route replace default ${NH:-（空）}   [N=$N]"
    echo "--- 现网实际 ---"
    ip route show default
fi

# ---------- 撞锁登记的重跑标记 ----------
if [ -f "$RERUN" ] && [ -z "$MWAN_RERUNNING" ] && [ "$MWAN_DRYRUN" != "1" ]; then
    rm -f "$RERUN" 2>/dev/null
    log "撞锁登记的重跑标记触发，补跑一轮"
    MWAN_RERUNNING=1 exec /etc/mwan-ecmp.sh
fi
exit 0
