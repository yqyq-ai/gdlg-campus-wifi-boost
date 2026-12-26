#!/bin/sh
# /usr/local/libexec/glorytun-up.sh -- 国内云服务器侧 Glorytun 隧道启动钩子
# 作用：配置 gt0 隧道内网 IP、MTU 1360 / MSS 1320，以及 85 Mbps CAKE 软限速（防 200M 共享峰值触发 FUP）

set -e

TUN_IP="${TUN_IP:-10.99.0.1/30}"
SHAPE_MBPS="${SHAPE_MBPS:-85}"

for i in $(seq 1 30); do
  ip link show gt0 >/dev/null 2>&1 && break
  sleep 0.2
done

ip addr replace "$TUN_IP" dev gt0
ip link set dev gt0 mtu 1360 up

iptables -t mangle -C POSTROUTING -o gt0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1320 2>/dev/null \
  || iptables -t mangle -A POSTROUTING -o gt0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1320

tc qdisc replace dev gt0 root cake bandwidth "${SHAPE_MBPS}mbit" besteffort 2>/dev/null \
  || tc qdisc replace dev gt0 root tbf rate "${SHAPE_MBPS}mbit" burst 64kb latency 50ms
