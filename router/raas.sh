#!/bin/sh
# ============================================================
#  OpenWrt 校园网自动认证脚本（多线通用版）
#
#  核心特性：
#    1. 线路与账号映射统一读取 /etc/mwan-lines.conf（与 mwan-ecmp.sh 共用真源）
#    2. 账号凭据使用安全字段解析（不直接 source 账号文件，防止配置内容被当命令执行）
#    3. 提供机器可读输出（checkp / devsacct / auth 末行），便于守护进程与监控面板对接
#    4. 加密方式默认按 AES-128-ECB + ZeroPadding 实现（门户参数统一由 /etc/raas-portal.conf 提供）
#
#  ★★ 安全铁律 ★★
#     一 IP 一会话，重复登录可能触发顶号。仅在探到 302 跳转门户时才发起认证；
#     超时 / 无 IP / 账号文件缺失 一律只告警，不发登录请求。
#
#  用法：
#     sh raas.sh test           ① 加密自检
#     sh raas.sh probe          ② 链路层逐口探测（不用 curl）
#     sh raas.sh check          ③ 人读版：每条线在线/掉线
#     sh raas.sh checkp         ③' 机器版：每行 "OFF <dev>" / "OK <dev>"
#     sh raas.sh devs           ④' 线路清单（纯设备名，兼容旧守护）
#     sh raas.sh devsacct       ④'' 设备:账号 清单（供新版守护按账号隔离退避）
#     sh raas.sh auth <dev>     ⑤ 认证指定线路（自动选账号；末行 AUTH <dev> OK|FAIL）
#     sh raas.sh fixroute <dev> ⑥ 手动补默认路由（仅 ECMP 全灭时用）
#     sh raas.sh daemon         ⑦ 备用守护（正式用 /etc/raas-guard.sh）
#
#  账号文件：/etc/raas.conf（A）/ /etc/raas-b.conf（B），格式：
#     USER_NAME="学号"
#     PASS_WORD="密码"
# ============================================================

PORTAL_CONF="/etc/raas-portal.conf"
PORTAL_HOST="10.0.0.10"
BRAS_NAME="campus_bras"
PORTAL_KEY_HEX="$PORTAL_KEY_HEX"
DEFAULT_GW="10.10.0.1"
PROBE_URL="http://mirrors.tuna.tsinghua.edu.cn/"
[ -f "$PORTAL_CONF" ] && . "$PORTAL_CONF" 2>/dev/null
PORTAL="$PORTAL_HOST"
BRAS="$BRAS_NAME"
LOG_FILE="/tmp/raas_auth.log"
PROBE="$PROBE_URL"
INTERVAL=60

# ---- 线路与网关（缺省值；/etc/mwan-lines.conf 可覆盖 GW3/GW4 等）----
DEV_WAN="eth1"
GW_WAN="10.10.0.1"
DEV_WAN2="eth0.3"
GW_WAN2="10.10.0.1"
DEV_WAN3="eth0.4"          # LAN2=VLAN4（舍友墙口），S3 预演后以 conf/实测为准
GW_WAN3="10.10.0.1"
DEV_WAN4="eth1b"           # macvlan@eth1（MAC 02:00:00:00:01:02）
GW_WAN4="10.10.0.1"
DEV_WWAN="apcli0"          # 历史失败口（AP+STA 抢信道），保留定义不参与巡检
GW_WWAN="10.0.0.10"

IF3=""; GW3=""; IF4=""; GW4=""
[ -f /etc/mwan-lines.conf ] && . /etc/mwan-lines.conf 2>/dev/null
[ -n "$IF3" ] && DEV_WAN3="$IF3"
[ -n "$GW3" ] && GW_WAN3="$GW3"
[ -n "$IF4" ] && DEV_WAN4="$IF4"
[ -n "$GW4" ] && GW_WAN4="$GW4"

# ---- 第 5 条线（2026-12-11 追加，conf 驱动：有 IF5 才启用）----
DEV_WAN5=""; GW_WAN5=""; ACCT5=""
[ -f /etc/mwan-lines.conf ] && . /etc/mwan-lines.conf 2>/dev/null
if [ -n "${IF5:-}" ]; then
    DEV_WAN5="$IF5"
    GW_WAN5="${GW5:-10.10.0.1}"
    ACCT5="${ACCT5:-B}"
fi

# ---- N 线动态清单（2026-12-11：由 conf 的 LINE<n> 驱动）----
_check_devs=""
_ln=1
while [ "$_ln" -le 32 ]; do
    eval "_d=\${LINE${_ln}:-}"
    if [ -z "$_d" ]; then _ln=$((_ln + 1)); continue; fi
    _check_devs="$_check_devs ${_d%%:*}"
    _ln=$((_ln + 1))
done
if [ -n "$_check_devs" ]; then
    CHECK_DEVS="$_check_devs"
else
    CHECK_DEVS="$DEV_WAN $DEV_WAN2 $DEV_WAN3 $DEV_WAN4${DEV_WAN5:+ $DEV_WAN5}"
fi

KEY_HEX="$PORTAL_KEY_HEX"
EXPECT="REPLACE_WITH_EXPECTED_CIPHER"

log() {
    _t=$(date '+%F %T')
    echo "[$_t] $*"
    echo "[$_t] $*" >> "$LOG_FILE" 2>/dev/null
}

need_tools() {
    _miss=""
    command -v curl >/dev/null 2>&1 || _miss="$_miss curl"
    command -v openssl >/dev/null 2>&1 || _miss="$_miss openssl"
    command -v ip >/dev/null 2>&1 || _miss="$_miss ip"
    [ -z "$_miss" ] && return 0
    log "缺少依赖：$_miss"
    return 1
}

hexify() {
    if printf 'A' | busybox hexdump -v -e '/1 "%02x"' 2>/dev/null | grep -q '41'; then
        busybox hexdump -v -e '/1 "%02x"'
    else
        od -An -tx1 | tr -d ' \n'
    fi
}

aes_encrypt() {
    _p="$1"
    _l=${#_p}
    _pad=$(( (16 - _l % 16) % 16 ))
    { printf '%s' "$_p"; [ "$_pad" -gt 0 ] && dd if=/dev/zero bs=1 count="$_pad" 2>/dev/null; } \
        | openssl enc -aes-128-ecb -K "$KEY_HEX" -nopad 2>/dev/null \
        | hexify
}

# ---------- 设备信息（可用性只看「有无 IPv4」，不看 UP/DOWN）----------
dev_exists() { ip link show "$1" >/dev/null 2>&1; }
dev_ready()  { [ -n "$(dev_ip "$1")" ]; }
dev_ip()     { ip -4 addr show dev "$1" 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}'; }
dev_mac()    { ip link show "$1" 2>/dev/null | awk '/link\/ether/{print $2; exit}'; }
dev_gw() {
    # ★ 2026-12-13 修复（事故：四线退化两线，25 小时未自愈）
    #   原实现只认 DEV_WAN..DEV_WAN5 六个硬编码槽位，而 CHECK_DEVS 已改成由
    #   conf 的 LINE<n> 驱动。eth0.3b 在 conf 里是 LINE6，不在任何槽位里
    #   → gwof 返回空 → 守护 exclude_acct 拿不到网关 → table 200 的探测/认证
    #   通路建不出来 → 被排除的线永远发不出登录请求（死锁）。
    #   修法：先按 conf 的 LINE<n>=<dev>:<gw> 查，查不到才回退旧槽位。
    _dev="$1"
    _i=1
    while [ "$_i" -le 32 ]; do
        eval "_ln=\${LINE${_i}:-}"
        if [ -z "$_ln" ]; then _i=$((_i + 1)); continue; fi
        case "$_ln" in
            *:*) ;;
            *)   _i=$((_i + 1)); continue ;;
        esac
        if [ "${_ln%%:*}" = "$_dev" ]; then
            _g="${_ln#*:}"
            [ -n "$_g" ] && { echo "$_g"; return; }
            break
        fi
        _i=$((_i + 1))
    done
    case "$1" in
        "$DEV_WAN")  echo "$GW_WAN" ;;
        "$DEV_WAN2") echo "$GW_WAN2" ;;
        "$DEV_WAN3") echo "$GW_WAN3" ;;
        "$DEV_WAN4") echo "$GW_WAN4" ;;
        "$DEV_WAN5") echo "$GW_WAN5" ;;
        "$DEV_WWAN") echo "$GW_WWAN" ;;
        *)           echo "" ;;
    esac
}

# ---------- ★ 按线路选账号（A=raas.conf / B=raas-b.conf）----------
# ---- N 线账号映射（LINE<n> 与 ACCT<n> 配对；缺省按老口径回退）----
acct_letter_for() {
    _dev="$1"
    _i=1
    while [ "$_i" -le 32 ]; do
        eval "_ln=\${LINE${_i}:-}"
        eval "_ac=\${ACCT${_i}:-}"
        if [ -z "$_ln" ]; then _i=$((_i + 1)); continue; fi
        if [ "${_ln%%:*}" = "$_dev" ]; then
            [ -n "$_ac" ] && { echo "$_ac"; return; }
            break
        fi
        _i=$((_i + 1))
    done
    case "$_dev" in
        "$DEV_WAN"|"$DEV_WAN2")  echo "A" ;;
        "$DEV_WAN3"|"$DEV_WAN4") echo "B" ;;
        "$DEV_WAN5") echo "${ACCT5:-B}" ;;
        *) echo "?" ;;
    esac
}

acct_file_for() {
    # ★ 2026-12-14 账号池支持：若设备存在池绑定文件，优先读取（A/B 主力线无此文件，完全不受影响）
    [ -f "/etc/raas-pool/bind-${1}.conf" ] && { echo "/etc/raas-pool/bind-${1}.conf"; return; }
    # ★ 2026-12-13 扩展：支持任意大写字母账号（原只认 A/B，账号 C 取不到凭据）
    #   A → /etc/raas.conf（历史约定）；B..Z → /etc/raas-<小写>.conf
    _l=$(acct_letter_for "$1")
    case "$_l" in
        A) echo "/etc/raas.conf" ;;
        [B-Z])
            # 二次校验必须是单个大写字母，防路径穿越/注入
            if [ ${#_l} -eq 1 ]; then
                echo "/etc/raas-$(echo "$_l" | tr 'A-Z' 'a-z').conf"
            else
                echo ""
            fi
            ;;
        *) echo "" ;;
    esac
}

# 读账号：输出 "user|pass"；缺失/不全 → 空串（调用方拒绝登录）
# ★ 容错（C2）：行首空格、CRLF、行尾备注；tr -d '\r' 双保险
load_acct() {
    _f=$(acct_file_for "$1")
    [ -n "$_f" ] && [ -f "$_f" ] || { echo ""; return; }
    _u=$(sed -n 's/^[[:space:]]*USER_NAME="\([^"]*\)".*$/\1/p' "$_f" | head -n 1 | tr -d '\r')
    _p=$(sed -n 's/^[[:space:]]*PASS_WORD="\([^"]*\)".*$/\1/p' "$_f" | head -n 1 | tr -d '\r')
    # 无引号写法兜底（NENO #10；标准格式仍为 USER_NAME="值"）
    [ -n "$_u" ] || _u=$(sed -n 's/^[[:space:]]*USER_NAME=\([^[:space:]#]*\).*$/\1/p' "$_f" | head -n 1 | tr -d '\r')
    [ -n "$_p" ] || _p=$(sed -n 's/^[[:space:]]*PASS_WORD=\([^[:space:]#]*\).*$/\1/p' "$_f" | head -n 1 | tr -d '\r')
    [ -n "$_u" ] && [ -n "$_p" ] && echo "${_u}|${_p}" || echo ""
}

# ---------- 绑定出接口的 curl 参数（能力探测只看退出码 45）----------
# ★ 启动时探测一次 if! 支持并缓存（NENO #10：v2 在 $( ) 子 shell 里赋值缓存，
#   永远传不回父 shell，每次调用都白发一发探测请求）
CURL_BIND="plain"
curl -s -o /dev/null --interface "if!lo" --max-time 3 \
     "http://127.0.0.1/" >/dev/null 2>&1
[ "$?" -eq 45 ] || CURL_BIND="if!"
curl_bind_arg() {
    if [ "$CURL_BIND" = "if!" ]; then
        echo "if!$1"
    else
        echo "$1"
    fi
}

# ---------- 链路层探测 ----------
# ★ ping -I 用设备名（SO_BINDTODEVICE）。绑定语义以 S2 A/B 实测为准；
#   本机对同一 /22 只有一条直连路由，故不把 ip route get 当门卫（会误杀同子网口），
#   只作人工诊断命令使用。
probe_one() {
    _dev="$1"; _gw="$2"
    _ip=$(dev_ip "$_dev")
    if [ -z "$_ip" ]; then
        log "[$_dev] 没有 IPv4 地址 —— 链路没起来"
        return 1
    fi
    if [ -n "$_gw" ]; then
        if ping -I "$_dev" -c 2 -W 2 "$_gw" >/dev/null 2>&1; then
            log "[$_dev] 网关 $_gw 通 ✓"
        else
            log "[$_dev] 网关 $_gw 不通 ✗"
        fi
    fi
    if ping -I "$_dev" -c 2 -W 2 223.5.5.5 >/dev/null 2>&1; then
        log "[$_dev] 外网 223.5.5.5 通 ✓（已认证或无需认证）"
    else
        log "[$_dev] 外网 223.5.5.5 不通 ✗（可能未认证 / 无默认路由）"
    fi
}

# ---------- 掉线检测（302→门户=掉线；探测异常按「在线」处理，绝不误发登录）----------
is_offline() {
    _dev="$1"
    if ! dev_exists "$_dev"; then
        log "[$_dev] 设备不存在"
        return 1
    fi
    if ! dev_ready "$_dev"; then
        log "[$_dev] 没有 IPv4 地址（链路没起来）"
        return 1
    fi
    # ★ 2026-12-14 故障自诊断：捕获 curl 的真实退出码与 stderr 原因
    #   目的：区分「无路由 / 真超时 / DNS失败 / 绑定失败」，下次故障时无需盲猜。
    #   仅新增变量与日志，**不改变任何判定逻辑**（_r / _code / _url 语义完全不变）。
    #   退出码含义：0=成功 6=DNS解析失败 7=无法连接 28=超时 45=接口绑定失败 52=空响应
    #   注意：仍然只发「一次」探测请求，stderr 落临时文件，不重复探测。
    _errf="/tmp/raas-curlerr-$$"
    _r=$(curl -s -o /dev/null --interface "$(curl_bind_arg "$_dev")" --max-time 8 \
            -w '%{http_code}|%{redirect_url}' "$PROBE" 2>"$_errf")
    _rc=$?
    _code=${_r%%|*}
    _url=${_r#*|}
    # 仅在异常返回时落诊断日志，避免日志膨胀
    case "$_code" in
        000|500|502|503|504|"")
            _err=$(tr -d '\r\n' < "$_errf" 2>/dev/null | head -c 160)
            log "[$_dev] 诊断 rc=$_rc code=${_code:-空} err=[${_err:-无}]"
            ;;
    esac
    rm -f "$_errf" 2>/dev/null
    case "$_url" in
        *"$PORTAL"*) return 0 ;;
    esac
    case "$_code" in
        200|301|403)
            # 200/301=正常跳转；403=已认证但源站拒绝（本项目实测的正常表现）
            rm -f "/var/run/raas-offcnt-$_dev" 2>/dev/null
            return 1
            ;;
        000|500|502|503|504)
            # 网络层异常：连续 3 次才判掉线，避免偶发超时误发登录（防顶号）
            _cf="/var/run/raas-offcnt-$_dev"
            _n=$(cat "$_cf" 2>/dev/null); _n=${_n:-0}; _n=$((_n + 1)); echo "$_n" > "$_cf"
            if [ "$_n" -ge 3 ]; then
                log "[$_dev] 探测异常（code=$_code）连续 $_n 次 → 判掉线，尝试认证"
                return 0
            fi
            log "[$_dev] 探测异常（code=$_code）第 $_n 次，暂不动作"
            return 1
            ;;
        *)
            log "[$_dev] 未知返回码（code=$_code），保守判在线"
            return 1
            ;;
    esac
}

# ---------- 补默认路由（仅 ECMP 全灭时手动用；平时路由归 mwan-ecmp.sh 管）----------
fixroute_one() {
    _dev="$1"; _gw=$(dev_gw "$_dev")
    if [ -z "$_gw" ]; then
        log "[$_dev] 不知道网关，没法补路由"
        return 1
    fi
    if ip route show default | grep -q "dev $_dev"; then
        log "[$_dev] 已有默认路由，不动它"
        return 0
    fi
    if ip route add default via "$_gw" dev "$_dev" metric 10 2>/dev/null; then
        log "[$_dev] ✅ 已补默认路由（metric 10，勿与 ECMP 并存长期使用）"
    else
        log "[$_dev] ❌ 补默认路由失败"
        return 1
    fi
    ip route show default
}

# ---------- 登录（按线路选账号）----------
do_login() {
    _dev="$1"
    _ip=$(dev_ip "$_dev")
    _mac=$(dev_mac "$_dev")

    if [ -z "$_ip" ]; then
        log "[$_dev] 没有 IPv4 地址，跳过"
        return 1
    fi

    _acct=$(load_acct "$_dev")
    if [ -z "$_acct" ]; then
        log "[$_dev] 取不到账号（账号文件 $(acct_file_for "$_dev") 缺失/字段不全，线路=账号$(acct_letter_for "$_dev")），不发登录请求"
        return 1
    fi
    _user=${_acct%%|*}
    _pass=${_acct#*|}

    _salt=$(head -c 64 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 4)
    _enc=$(aes_encrypt "${_salt}${_pass}")
    # 密文长度：32 hex=单块（salt4+密码≤12 位）；64=双块（密码 13~28 位）……
    # 门户是否接受多块密文未实测（NENO #4，列入落地实测清单）；账号B密码>12 位时先实测
    if [ -z "$_enc" ] || [ $(( ${#_enc} % 32 )) -ne 0 ]; then
        log "[$_dev] 密文长度异常（${#_enc}）：$_enc"
        return 1
    fi
    [ "${#_enc}" -gt 32 ] && log "[$_dev] 注意：多块密文（${#_enc} hex，密码 ${#_pass} 位）——门户是否接受待实测"

    _q="bras=$BRAS&wlanuserip=$_ip&clientip=$_ip&wlanacname=$BRAS&clientmac=$_mac"
    _r=$(curl -s --interface "$(curl_bind_arg "$_dev")" --max-time 12 -X POST \
            "http://$PORTAL/api/login.php?$_q" \
            --data "user=$_user&pass=$_enc&code=&authmode=0&pool=&isp_id=0&pxyacct=" 2>/dev/null)
    log "[$_dev] 登录返回：$_r"

    case "$_r" in
        *'"ret":0'*|*'"ret":3'*)
            curl -s --interface "$(curl_bind_arg "$_dev")" --max-time 8 -X POST \
                 "http://$PORTAL/api/ack_auth.php?$_q" >/dev/null 2>&1
            log "[$_dev] ✅ 认证成功"
            return 0
            ;;
        *'"ret":4'*)  log "[$_dev] ❌ 账号或密码不正确"; return 1 ;;
        *'"ret":-1'*) log "[$_dev] ❌ 参数不正确"; return 1 ;;
        *)            log "[$_dev] ❌ 未知返回，未做处理"; return 1 ;;
    esac
}

self_test() {
    _t=$(aes_encrypt "abcdTEST")
    if [ "$_t" = "$EXPECT" ]; then
        log "✅ 加密自检通过：$_t"
        return 0
    fi
    log "❌ 加密自检失败：得到 '$_t'，应为 $EXPECT"
    return 1
}

all_devs() {
    for d in $CHECK_DEVS; do
        [ -n "$d" ] && echo "$d"
    done
}

# ---------- 主流程 ----------
case "$1" in
    devs)
        all_devs
        ;;
    gwof)
        # 供守护维护 table 200（排除机制的探测/认证通路）：sh raas.sh gwof <dev>
        dev_gw "$2"
        ;;
    devsacct)
        # 机器可读：设备:账号（守护按账号隔离退避用）
        for d in $(all_devs); do
            echo "$d:$(acct_letter_for "$d")"
        done
        ;;
    test)
        need_tools && self_test
        ;;
    probe)
        for d in $(all_devs); do
            probe_one "$d" "$(dev_gw "$d")"
        done
        ;;
    check)
        need_tools || exit 1
        for d in $(all_devs); do
            if is_offline "$d"; then
                log "[$d] 掉线（被重定向到门户）"
            else
                log "[$d] 在线（或无法判定）"
            fi
        done
        ;;
    checkp)
        # 机器可读：每行 "OFF <dev>" 或 "OK <dev>"（守护用，不依赖中文文本）
        # 纯净输出（NENO #10）：本调用不写任何日志——log() 就地改为空操作
        # （raas.sh 一次只执行一个子命令，重定义不影响其它分支）
        log() { :; }
        need_tools || exit 1
        for d in $(all_devs); do
            if is_offline "$d" >/dev/null 2>&1; then
                echo "OFF $d"
            else
                echo "OK $d"
            fi
        done
        ;;
    auth)
        need_tools || exit 1
        if [ -z "$2" ]; then
            log "用法：sh $0 auth <设备名>   例：sh $0 auth eth1"
            exit 1
        fi
        if [ "${RAAS_FORCE:-0}" = "1" ] || is_offline "$2"; then
            if do_login "$2"; then
                echo "AUTH $2 OK"
            else
                echo "AUTH $2 FAIL"
            fi
        else
            log "[$2] 没检测到掉线 —— 按安全规则，不发登录请求"
            echo "AUTH $2 SKIP"
        fi
        ;;
    fixroute)
        for d in $2; do
            fixroute_one "$d"
        done
        ;;
    daemon)
        # 备用守护（正式走 /etc/raas-guard.sh，那边有按账号退避）
        need_tools || exit 1
        log "守护启动：目标周期 ${INTERVAL}s，检查 [$(all_devs | tr '\n' ' ')]"
        while :; do
            _t0=$(date +%s)
            for d in $(all_devs); do
                if is_offline "$d"; then
                    log "[$d] 掉线，尝试认证"
                    do_login "$d"
                fi
            done
            _d=$(( _t0 + INTERVAL - $(date +%s) ))
            [ "$_d" -gt 0 ] && sleep "$_d"
        done
        ;;
    *)
        echo "用法：sh $0 {test|probe|check|checkp|devs|devsacct|auth <dev>|fixroute <dev>|daemon}"
        exit 1
        ;;
esac
