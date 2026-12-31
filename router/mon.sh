#!/bin/sh
# /root/mon.sh -- read-only dump for the soft-router line monitor.
# Emits key=value lines plus BEGIN/END raw blocks. Judges nothing.
# Families used: cat, ls /sys/class/net, swconfig show, ip show,
#   ping -I <dev> -c 1, curl --interface if!<dev>,
#   sh /root/raas.sh devsacct|gwof|checkp, sh /root/raas-pool.sh status --json,
#   sysfs statistics.

echo "ver=1"

echo "BEGIN uptime"
cat /proc/uptime 2>/dev/null
echo "END uptime"

echo "BEGIN netlist"
ls /sys/class/net 2>/dev/null
echo "END netlist"

echo "BEGIN switch"
swconfig dev switch0 show 2>/dev/null
echo "END switch"

echo "BEGIN links"
ip -d link show 2>/dev/null
echo "END links"

echo "BEGIN ip4"
ip -4 addr show 2>/dev/null
echo "END ip4"

echo "BEGIN route"
ip route show default 2>/dev/null
echo "END route"

echo "BEGIN exclude"
cat /var/run/mwan-ecmp.exclude 2>/dev/null
echo "END exclude"

gp=$(cat /var/run/raas-guard.pid 2>/dev/null)
echo "guard.pid=$gp"
echo "BEGIN guard.cmdline"
cat "/proc/$gp/cmdline" 2>/dev/null
echo "END guard.cmdline"

echo "BEGIN checkp"
sh /root/raas.sh checkp 2>/dev/null
echo "END checkp"

devs=$(sh /root/raas.sh devsacct 2>/dev/null)
echo "BEGIN devsacct"
echo "$devs"
echo "END devsacct"

echo "$devs" | while IFS=: read -r d a; do
	[ -n "$d" ] || continue
	echo "dev.$d.acct=$a"
	gw=$(sh /root/raas.sh gwof "$d" 2>/dev/null)
	echo "dev.$d.gw=$gw"
	if [ -n "$gw" ]; then
		if ping -I "$d" -c 1 -W 2 "$gw" >/dev/null 2>&1; then
			echo "dev.$d.ping=ok"
		else
			echo "dev.$d.ping=fail"
		fi
		au=$(curl -s -o /dev/null --interface "if!$d" --max-time 8 -w "%{http_code} %{time_total}" https://www.baidu.com/ 2>/dev/null)
		echo "dev.$d.auth=$au"
	else
		echo "dev.$d.ping=skip"
		echo "dev.$d.auth=skip"
	fi
	for k in rx_bytes tx_bytes rx_errors tx_errors rx_dropped tx_dropped; do
		echo "dev.$d.$k=$(cat /sys/class/net/$d/statistics/$k 2>/dev/null)"
	done
done

echo "BEGIN pool"
sh /root/raas-pool.sh status --json 2>/dev/null
echo "END pool"

echo "BEGIN escort"
[ -x /usr/local/bin/game-escort.sh ] && /usr/local/bin/game-escort.sh status 2>/dev/null
echo "END escort"

echo "BEGIN bond"
[ -x /usr/local/bin/glorytun-ctl.sh ] && /usr/local/bin/glorytun-ctl.sh status-json 2>/dev/null
echo "END bond"
