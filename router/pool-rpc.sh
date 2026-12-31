#!/bin/sh
# ============================================================
#  /root/pool-rpc.sh -- 监控面板专用受限账号池 RPC 入口
#  配合 /etc/dropbear/authorized_keys 的 command="/root/pool-rpc.sh" 使用。
#  仅放行严格白名单的账号池子命令，禁止任何任意 shell 执行，
#  并强制拦截对 A/B 死保主力线的写操作。
# ============================================================

CMD="${SSH_ORIGINAL_COMMAND:-}"
CONF_FILE="/etc/raas-pool/config.conf"
KEEPALIVE_ACCTS="A B"
[ -f "$CONF_FILE" ] && . "$CONF_FILE" 2>/dev/null

# 校验设备名格式（只允许字母数字和点）
valid_dev() {
    printf '%s' "$1" | grep -Eq '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,20}$'
}

# 校验账号池 ID 格式（P01 / P12 ...）
valid_pid() {
    printf '%s' "$1" | grep -Eq '^P[0-9]{1,4}$'
}

# 拦截死保主力线（A/B）
is_keepalive_dev() {
    _dev="$1"
    _acct=$(sh /root/raas.sh devsacct 2>/dev/null | awk -F: -v d="$_dev" '$1==d {print $2; exit}')
    for _ka in $KEEPALIVE_ACCTS; do
        [ "$_acct" = "$_ka" ] && return 0
    done
    return 1
}

# 按空白切分参数（不触发通配符展开）
set -f
# shellcheck disable=SC2086
set -- $CMD
ACTION="${1:-}"
ARG1="${2:-}"
ARG2="${3:-}"

case "$ACTION" in
    status)
        exec sh /root/raas-pool.sh status --json
        ;;
    retired)
        exec sh /root/raas-pool.sh retired --json
        ;;
    patrol)
        exec sh /root/raas-pool.sh patrol
        ;;
    set-mode)
        case "$ARG1" in
            auto|manual) exec sh /root/raas-pool.sh set-mode "$ARG1" ;;
            *) echo "RPC_ERR bad_mode" >&2; exit 1 ;;
        esac
        ;;
    check)
        if [ "$ARG1" = "all" ] || valid_pid "$ARG1"; then
            exec sh /root/raas-pool.sh check "$ARG1"
        fi
        echo "RPC_ERR bad_check_arg" >&2
        exit 1
        ;;
    reauth)
        if ! valid_dev "$ARG1"; then
            echo "RPC_ERR bad_dev" >&2
            exit 1
        fi
        if is_keepalive_dev "$ARG1"; then
            echo "RPC_ERR keepalive_protected $ARG1" >&2
            exit 1
        fi
        exec sh /root/raas-pool.sh reauth "$ARG1"
        ;;
    swap)
        if ! valid_dev "$ARG1"; then
            echo "RPC_ERR bad_dev" >&2
            exit 1
        fi
        if is_keepalive_dev "$ARG1"; then
            echo "RPC_ERR keepalive_protected $ARG1" >&2
            exit 1
        fi
        if [ -n "$ARG2" ]; then
            if ! valid_pid "$ARG2"; then
                echo "RPC_ERR bad_target_pid" >&2
                exit 1
            fi
            exec sh /root/raas-pool.sh swap "$ARG1" "$ARG2"
        else
            exec sh /root/raas-pool.sh swap "$ARG1"
        fi
        ;;
    release)
        if [ "$ARG1" = "all" ] || valid_pid "$ARG1"; then
            exec sh /root/raas-pool.sh release "$ARG1"
        fi
        echo "RPC_ERR bad_release_arg" >&2
        exit 1
        ;;
    remove)
        if ! valid_pid "$ARG1"; then
            echo "RPC_ERR bad_remove_pid" >&2
            exit 1
        fi
        case "$ARG2" in
            swap)  exec sh /root/raas-pool.sh remove "$ARG1" "ui_remove" --swap ;;
            force) exec sh /root/raas-pool.sh remove "$ARG1" "ui_remove" --force ;;
            "")    exec sh /root/raas-pool.sh remove "$ARG1" "ui_remove" ;;
            *)     echo "RPC_ERR bad_remove_mode" >&2; exit 1 ;;
        esac
        ;;
    restore)
        if ! valid_pid "$ARG1"; then
            echo "RPC_ERR bad_restore_pid" >&2
            exit 1
        fi
        exec sh /root/raas-pool.sh restore "$ARG1"
        ;;
    add)
        # 凭据走 stdin（单行：学号<TAB>密码<TAB>备注），绝不经由命令行参数
        IFS='	' read -r _u _p _n
        _u=$(printf '%s' "$_u" | tr -d '\r\n')
        _p=$(printf '%s' "$_p" | tr -d '\r\n')
        _n=$(printf '%s' "$_n" | tr -d '\r\n')
        if ! printf '%s' "$_u" | grep -Eq '^[0-9A-Za-z._-]{4,32}$'; then
            echo "RPC_ERR bad_username" >&2
            exit 1
        fi
        if [ -z "$_p" ] || [ "${#_p}" -gt 64 ]; then
            echo "RPC_ERR bad_password" >&2
            exit 1
        fi
        [ -n "$_n" ] || _n="面板新增"
        exec sh /root/raas-pool.sh add "$_u" "$_p" "$_n"
        ;;
    game-escort)
        if [ ! -x /usr/local/bin/game-escort.sh ]; then
            echo "RPC_ERR escort_not_installed" >&2
            exit 1
        fi
        case "$ARG1" in
            on|off|renew|status)
                if [ -n "$ARG2" ] && ! printf '%s' "$ARG2" | grep -Eq '^[a-zA-Z0-9._:-]{1,64}$'; then
                    echo "RPC_ERR bad_escort_reason" >&2
                    exit 1
                fi
                exec sh /usr/local/bin/game-escort.sh "$ARG1" "$ARG2"
                ;;
            *)
                echo "RPC_ERR bad_escort_cmd" >&2
                exit 1
                ;;
        esac
        ;;
    bond-switch)
        if [ ! -x /usr/local/bin/glorytun-ctl.sh ]; then
            echo "RPC_ERR bond_not_installed" >&2
            exit 1
        fi
        case "$ARG1" in
            on)
                /usr/local/bin/glorytun-ctl.sh start >/dev/null 2>&1 || true
                exec /usr/local/bin/glorytun-ctl.sh status-json
                ;;
            off)
                /usr/local/bin/glorytun-ctl.sh stop >/dev/null 2>&1 || true
                exec /usr/local/bin/glorytun-ctl.sh status-json
                ;;
            status)
                exec /usr/local/bin/glorytun-ctl.sh status-json
                ;;
            *)
                echo "RPC_ERR bad_bond_cmd" >&2
                exit 1
                ;;
        esac
        ;;
    *)
        echo "RPC_ERR forbidden" >&2
        exit 1
        ;;
esac
