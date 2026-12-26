#!/bin/sh
# ============================================================
#  多线软路由安全 DHCP lease 脚本（常驻 udhcpc 专用）
#  适用于所有手建线路：eth1b / eth0.3b / eth0.4 及后续第 6~10 条线
#
#  铁律（血泪教训，绝不可违背）：
#    1. 绝不执行 ip route add/replace default（默认路由统一由 /etc/mwan-ecmp.sh 管）
#    2. 绝不改 /etc/resolv.conf（DNS 统一由主口/路由器管）
#    3. deconfig 绝不 flush 现有 IP（避免重启守护时打断健康线路）
#    4. 拒绝写入本机其他接口已占用的重复 IP
#    5. IP 未变（正常 30 分钟 renew）时零扰动，仅刷新租约记录
#    6. IP 新增或变更时：先加新 IP 再删旧 IP，后台安全完成「源路由→认证→入池」
# ============================================================

LOG=/tmp/mwan-dhcp.log
EXCLUDE=/var/run/mwan-ecmp.exclude
CONF=/etc/mwan-lines.conf
EVENT="${1:-unknown}"

log() { echo "[$(date '+%F %T')] [dhcp:$interface] $*" >> "$LOG"; }

mask2prefix() {
    _m="$1"
    [ -z "$_m" ] && { echo 22; return; }
    echo "$_m" | awk -F. '
    NF==4 {
        p=0
        for(i=1;i<=4;i++){
            v=$i+0
            for(b=128;b>=1;b=int(b/2)){
                if(v>=b){ p++; v-=b }
            }
        }
        print p
        exit
    }
    { print 22 }'
}

ip4_of() {
    ip -4 addr show dev "$1" 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}'
}

in_conf() {
    [ -f "$CONF" ] && grep -qE "^LINE[0-9]+=${1}:" "$CONF" 2>/dev/null
}

case "$EVENT" in
    deconfig)
        log "deconfig（保留现网地址不中断）"
        exit 0
        ;;
    leasefail|nak)
        log "事件=$EVENT msg=${message:-无}"
        exit 0
        ;;
    bound|renew)
        ;;
    *)
        exit 0
        ;;
esac

[ -n "$interface" ] && [ -n "$ip" ] || { log "参数缺失 event=$EVENT if=$interface ip=$ip"; exit 1; }

_pfx=$(mask2prefix "$subnet")
[ -n "$_pfx" ] || _pfx=22

# 防冲突：若本机已有其他接口持有相同 IP，坚决拒写
if ip -4 -o addr show 2>/dev/null | awk -v ip="$ip" -v d="$interface" \
    '$2 != d { sub(/\/.*/,"",$4); if ($4 == ip) found=1 } END { exit !found }'; then
    log "❌ 拒绝重复 IP：$ip 已被本机其他接口占用"
    exit 1
fi

_old_ip=$(ip4_of "$interface")

# 写入租约状态文件（供排障/监控查询）
mkdir -p /var/run
cat > "/var/run/mwan-dhcp-${interface}.lease" <<EOF
EVENT=$EVENT
DEV=$interface
IP=$ip
PREFIX=$_pfx
ROUTER=${router:-10.10.0.1}
LEASE=${lease:-unknown}
SERVER=${serverid:-unknown}
UPDATED=$(date '+%F %T')
EOF

# 情况 1：IP 未变化（正常 30 分钟 renew 或重启守护拿回原 IP）→ 零扰动直接结束
if [ "$_old_ip" = "$ip" ]; then
    log "✅ $EVENT 续租成功（IP 未变）：$ip/$_pfx lease=${lease:-?}s server=${serverid:-?}"
    exit 0
fi

# 情况 2：首次拿地址或 DHCP 换了新 IP → 先加新再删旧，避免空窗
ip -4 addr replace "$ip/$_pfx" brd + dev "$interface" 2>>"$LOG" || {
    log "❌ ip addr replace $ip/$_pfx dev $interface 失败"
    exit 1
}

# 清理该接口上除新 IP 外的旧 IPv4 地址
ip -4 -o addr show dev "$interface" 2>/dev/null | awk -v keep="$ip" '
{
    cidr=$4
    addr=cidr; sub(/\/.*/,"",addr)
    if (addr != keep) print cidr
}' | while read -r _oldcidr; do
    [ -n "$_oldcidr" ] && ip -4 addr del "$_oldcidr" dev "$interface" 2>/dev/null
done

# 补齐 ARP 隔离与松散 rp_filter
echo 0 > "/proc/sys/net/ipv4/conf/$interface/arp_filter"   2>/dev/null
echo 1 > "/proc/sys/net/ipv4/conf/$interface/arp_ignore"   2>/dev/null
echo 2 > "/proc/sys/net/ipv4/conf/$interface/arp_announce" 2>/dev/null
echo 2 > "/proc/sys/net/ipv4/conf/$interface/rp_filter"    2>/dev/null

log "✅ $EVENT 地址变更：${_old_ip:-无} → $ip/$_pfx lease=${lease:-?}s server=${serverid:-?}"

# 若调用方显式禁止自动后置钩子（或设备尚未登记到 mwan-lines.conf），此处结束
if [ "${MWAN_NO_POSTHOOK:-0}" = "1" ] || ! in_conf "$interface"; then
    exit 0
fi

# 后台异步完成：先排除并刷新源路由表 → 等源路由就位 → 校园网认证 → 实测 200/301/403 后放回 ECMP
(
    sleep 1
    grep -qxF "$interface" "$EXCLUDE" 2>/dev/null || echo "$interface" >> "$EXCLUDE"
    /etc/mwan-ecmp.sh >/dev/null 2>&1

    # 若 mwan-ecmp.sh 刚好撞锁延迟补跑，等本线新 IP 的源路由规则就位（最多 30s）
    _w=0
    while [ "$_w" -lt 30 ]; do
        ip rule show 2>/dev/null | grep -qE "from ${ip}(/32)? lookup 1[0-9][0-9]\$" && break
        sleep 1
        _w=$((_w + 1))
    done

    if [ -f /root/raas.sh ]; then
        _auth_out=$(sh /root/raas.sh auth "$interface" 2>&1 | tail -n 1)
        log "新 IP 自动认证：$_auth_out"
    fi

    _code=$(curl -s -o /dev/null --interface "if!$interface" --max-time 8 \
            -w '%{http_code}' http://mirrors.tuna.tsinghua.edu.cn/ 2>/dev/null)
    case "$_code" in
        200|301|403)
            sed -i "\|^${interface}\$|d" "$EXCLUDE" 2>/dev/null
            /etc/mwan-ecmp.sh >/dev/null 2>&1
            log "✅ 新 IP ($ip) 校验 code=$_code → 已解除排除并入池 ECMP"
            ;;
        *)
            log "⚠ 新 IP ($ip) 校验 code=${_code:-空} → 暂留排除表交由 raas-guard 后续重试"
            ;;
    esac
) </dev/null >/dev/null 2>&1 &

exit 0
