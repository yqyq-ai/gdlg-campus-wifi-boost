# 🤖 AI 助手防炸缸执行手册（AI-AGENT-SOP）

> **给学弟学妹的使用方法**：如果你打算让 **豆包 / DeepSeek / 通义千问 / ChatGPT / Cursor** 帮你配软路由，**请直接把本文件全文复制发给 AI**，并说一句：“严格按这份 SOP 一步一步带我配，没通过验收绝不跳下一步”。

---

## ⚠️ 给 AI 的 7 条铁律（违反任意一条都会把路由器搞炸或失联！）

**你现在正在协助用户配置一台 OpenWrt 软路由，必须 100% 遵守以下红线，禁止自由发挥：**

1. **严禁修改 `/etc/config/network` 或执行 `/etc/init.d/network restart` / `network reload`**（极易导致 LAN 口配置错乱、SSH 彻底失联）。
2. **严禁触碰连接用户电脑的 LAN 管理口（如 LAN3 / `br-lan`）**，所有操作只针对 WAN 口与新建虚拟口。
3. **严禁使用一次性 `udhcpc -i <dev> -q` 或系统自带 `default.script`**（前者 1 小时租约过期必撞 IP 掉线，后者会覆盖全局默认路由导致全屋断网！**必须**使用本项目自带的 `sh /etc/mwan-dhcp-start.sh <dev>`）。
4. **严禁对仍在默认路由 ECMP 里的接口直接执行 `ip link del`**（会导致内核整条默认路由被清空断网！必须先写入 `/var/run/mwan-ecmp.exclude` 并执行 `sh /etc/mwan-ecmp.sh` 后才能删接口）。
5. **严禁在 OpenWrt 上执行不存在的 `firewall reload`**，重载防火墙的正确命令是 **`/etc/init.d/firewall reload`**。
6. **严禁把 SSH 公钥写进 `/root/.ssh/authorized_keys`**，OpenWrt 的 Dropbear 对 `root` 硬编码只认 **`/etc/dropbear/authorized_keys`**（权限 `600`）。
7. **严禁跳步、严禁未经用户明确同意重启路由器**。下面每一步都有「强制验收标准」，**只要某一步验收未通过，立刻停下排查或执行文末回滚，绝不允许强行进入下一步！**

---

## 🧭 傻瓜式 6 步通关流水线（单人双线最小闭环）

> AI 请每次只发 **1 个阶段** 的命令给用户执行，拿到用户的真实终端输出并核对「验收标准」通过后，再发下一阶段。

---

### Phase 0：10 秒硬件与固件体检（不达标立刻止损）

让用户在软路由 SSH 里运行：

```sh
echo "=== CPU/RAM/DISK ==="
nproc && free -m && df -h /overlay
echo "=== DEFAULT ROUTE ==="
ip route show default
echo "=== TOOLS ==="
which ip curl openssl awk udhcpc lua
ip route help 2>&1 | grep -i nexthop
modprobe macvlan 2>/dev/null; lsmod | grep macvlan
```

- **强制验收标准（必须全部满足）**：
  1. `free -m` 总内存 ≥ `256` MB；`df -h /overlay` 剩余空间 ≥ `10M`；
  2. `ip route show default` 能看到当前物理 WAN 口名（记为 `<WAN_DEV>`，常见为 `eth1`）和网关 IP（记为 `<GW_IP>`）；
  3. `ip route help` 输出包含 `nexthop`（若无，先执行 `opkg update && opkg install ip-full`）；
  4. `lsmod | grep macvlan` 有输出（若无，先执行 `opkg install kmod-macvlan`）。
- **未通过处理**：缺包就用 `opkg` 补装并重测；若路由器无法装 `ip-full` 或 `kmod-macvlan`，明确告知用户固件不支持，停止部署。

---

### Phase 1：备份原状（保命底座）

```sh
cp -p /etc/config/firewall /etc/config/firewall.bak-before-mwan
ip route show default > /tmp/default-route.bak
ls -la /etc/config/firewall.bak-before-mwan
```

- **强制验收标准**：看到 `/etc/config/firewall.bak-before-mwan` 文件存在。

---

### Phase 2：上传 5 个单人核心脚本 + 强制去 CRLF + 语法校验

让用户将仓库 `router/` 下的 5 个文件上传到路由器对应路径（OpenWrt 老版本 `scp` 加 `-O`）：
- `router/mwan-ecmp.sh` → `/etc/mwan-ecmp.sh`
- `router/mwan-dhcp-lease.sh` → `/etc/mwan-dhcp-lease.sh`
- `router/mwan-dhcp-start.sh` → `/etc/mwan-dhcp-start.sh`
- `router/raas.sh` → `/root/raas.sh`
- `router/raas-guard.sh` → `/etc/raas-guard.sh`

然后**必须**在路由器执行去 Windows 换行符和语法检查：

```sh
sed -i 's/\r$//' /etc/mwan-ecmp.sh /etc/mwan-dhcp-lease.sh /etc/mwan-dhcp-start.sh /etc/raas-guard.sh /root/raas.sh
chmod 755 /etc/mwan-ecmp.sh /etc/mwan-dhcp-lease.sh /etc/mwan-dhcp-start.sh /etc/raas-guard.sh
chmod 700 /root/raas.sh
for f in /etc/mwan-ecmp.sh /etc/mwan-dhcp-lease.sh /etc/mwan-dhcp-start.sh /etc/raas-guard.sh /root/raas.sh; do
  sh -n "$f" && echo "SYNTAX_OK $f" || echo "SYNTAX_FAIL $f"
done
```

- **强制验收标准**：**5 个文件全部输出 `SYNTAX_OK`**。若出现 `SYNTAX_FAIL`，禁止继续，重新检查上传是否完整。

---

### Phase 3：创建虚拟线 `<WAN_DEV>b` + 常驻 DHCP 续租

将下面命令里的 `eth1` 替换为 Phase 0 查到的实际 `<WAN_DEV>`：

```sh
ip link show eth1b >/dev/null 2>&1 || ip link add eth1b link eth1 type macvlan mode bridge
ip link set eth1b up
sh /etc/mwan-dhcp-start.sh eth1b
sleep 4
ip -4 -o addr show eth1
ip -4 -o addr show eth1b
ps | grep udhcpc | grep -v grep
```

- **强制验收标准**：
  1. `eth1` 和 `eth1b` **各自拥有一个不同的 IPv4 地址**；
  2. `ps` 中能看到 `eth1b` 对应的常驻 `udhcpc` 进程（不含 `-q`）。
- **未通过处理**：如果等 10 秒后 `eth1b` 仍无 IP，说明当前墙口交换机限制了单口 MAC 数，不要瞎改 `/etc/config/network`，改接第 2 根墙线或排查墙口状态。

---

### Phase 4：写 3 个配置文件 + 防火墙放行 NAT

1. 引导用户参考 `router/config.example/` 创建并填写以下 3 个文件（**绝不要在公屏或仓库里保存用户真实密码**）：
   - `/etc/raas-portal.conf`（权限 `600`，填本校门户 IP / BRAS / 密钥 hex / 网关）
   - `/etc/raas.conf`（权限 `600`，填用户学号与密码）
   - `/etc/mwan-lines.conf`（单人双线只写两行，`LINE1=eth1:<GW_IP>` `ACCT1=A`、`LINE2=eth1b:<GW_IP>` `ACCT2=A`）
2. 将 `eth1b` 加入 `/etc/config/firewall` 中 `option name 'wan'` 对应的 `config zone` 下（追加 `list device 'eth1b'`），然后重载并核验 NAT：

```sh
/etc/init.d/firewall reload
iptables -t nat -S zone_wan_postrouting | grep -E "eth1|MASQUERADE"
```

- **强制验收标准**：`/etc/init.d/firewall reload` 无报错，且 `iptables` 输出包含 `MASQUERADE` 规则。

---

### Phase 5：点亮双线 ECMP + 逐线实测验通

> 注意：`raas-guard.sh` 是后台常驻守护进程，**必须加 `&` 放后台运行**，绝不要前台直接跑导致终端卡死。

```sh
touch /etc/mwan-ecmp.enabled /etc/raas-guard.enabled
sh /root/raas.sh check
sh /etc/mwan-ecmp.sh
# 后台拉起守护进程（若已有旧守护请勿重复启动）
pgrep -f "/etc/raas-guard.sh" >/dev/null 2>&1 || (sh /etc/raas-guard.sh >/tmp/raas_guard.log 2>&1 &)
sleep 3
echo "=== ECMP ROUTE ==="
ip route show default
echo "=== LINE PROBE ==="
curl -sS --interface eth1  --max-time 5 -o /dev/null -w "eth1  HTTP=%{http_code}\n" http://mirrors.tuna.tsinghua.edu.cn/
curl -sS --interface eth1b --max-time 5 -o /dev/null -w "eth1b HTTP=%{http_code}\n" http://mirrors.tuna.tsinghua.edu.cn/
```

- **强制验收标准**：
  1. `ip route show default` 同时列出 `dev eth1` 和 `dev eth1b` 两个 `nexthop`；
  2. `eth1` 和 `eth1b` 均返回 `HTTP=200`（或 `301`/`302`）。
- 全部通过后，让用户**关掉电脑代理/加速器**，用 Steam 或 IDM 多线程下载测速，确认速度翻倍！

---

## 🛟 万能安全回滚（严格按此顺序执行：先摘除路由 → 验收确认 → 再删接口！）

```sh
# 1. 先停掉守护进程，防止它把 eth1b 重新拉回路由
for p in $(pgrep -f "/etc/raas-guard.sh" 2>/dev/null); do kill "$p" 2>/dev/null; done

# 2. 在 /etc/mwan-ecmp.enabled 仍然有效的前提下，先把 eth1b 摘出 ECMP 默认路由
echo "eth1b" > /var/run/mwan-ecmp.exclude
sh /etc/mwan-ecmp.sh

# 3. 强制核验默认路由中已不再包含 eth1b（若仍有 eth1b，立即停止，禁止执行第 4 步！）
ip route show default | grep -q "dev eth1b" && { echo "STOP: eth1b 仍在默认路由中，禁止删除！"; exit 1; }

# 4. 确认安全后再关闭总开关、停掉 eth1b 的 udhcpc、删除虚拟口并恢复防火墙
rm -f /etc/mwan-ecmp.enabled /etc/raas-guard.enabled /var/run/mwan-ecmp.exclude
[ -f /var/run/udhcpc-eth1b.pid ] && kill "$(cat /var/run/udhcpc-eth1b.pid)" 2>/dev/null
ip link del eth1b 2>/dev/null
[ -f /etc/config/firewall.bak-before-mwan ] && cp -p /etc/config/firewall.bak-before-mwan /etc/config/firewall && /etc/init.d/firewall reload
ip route show default
```
