# 第一篇：单人双线部署（1 账号 + 1 根网线，30 分钟翻倍）

> **适合人群**：一个人折腾，手里有 **1 个允许登 2 台设备的校园网账号** + **1 根宿舍墙线** + **1 台已刷 OpenWrt 的百元软路由**。  
> 本篇只装最核心的 **5 个脚本**，不碰多墙口切分、不碰合宿账号池，先把双线稳稳跑起来！

---

## 动手前必读：3 条保命红线

1. **永远留住 LAN3 口直连电脑**：只动 WAN 口和虚拟口，绝不把连着你电脑的 LAN 口改成 WAN。
2. **不要盲敲 `network reload`**：改完脚本或线路直接跑本项目的脚本，别随手重启整个网络服务导致 SSH 断开。
3. **删虚拟口前必须先摘除路由**：想删 `eth1b` 这类虚拟口时，先把它写进 `/var/run/mwan-ecmp.exclude` 并跑一遍 `/etc/mwan-ecmp.sh`，严禁直接 `ip link del` 现役接口。

---

## 第一步：5 分钟抓包拿到本校门户参数

1. 电脑先直连校园网，浏览器打开校园网认证页，按 `F12` 切到 **`Network`**（网络）面板。
2. 正常登录一次，在请求列表里找到登录接口（常见为 `POST /api/login.php`），记下 4 个值：
   - **门户 IP**（`PORTAL_HOST`）
   - **区域标识**（表单里的 `bras` 或 `wlanacname`，填 `BRAS_NAME`）
   - **密码加密密钥**（查看前端 JS 里的 16 字节 AES 密钥，转成 32 位十六进制填 `PORTAL_KEY_HEX`）
3. SSH 登录软路由执行 `ip route show default`，记下校园网网关 IP（`DEFAULT_GW`，例如 `10.10.0.1`）。

> **如果本校不是 `/api/login.php` 门户怎么办？**  
> 本项目的 **多线 ECMP、常驻 DHCP 续租、防火墙分流** 与学校完全无关；你只需把 `router/raas.sh` 里的登录请求替换成你本校的 `curl` 登录命令（如 Dr.COM / 锐捷 / 深澜 / 表单 POST）即可通用。

---

## 第二步：上传 5 个核心脚本到软路由

单人双线只需要下面 5 个文件（OpenWrt 老版本 `scp` 请加 `-O` 参数）：

| 本地文件 | 上传到路由器路径 | 权限 | 作用 |
| :--- | :--- | :--- | :--- |
| `router/mwan-ecmp.sh` | `/etc/mwan-ecmp.sh` | `755` | 内核 ECMP 多线分流 + 每线独立源路由 |
| `router/mwan-dhcp-lease.sh` | `/etc/mwan-dhcp-lease.sh` | `755` | 安全 DHCP 续租钩子（不改默认路由和 DNS） |
| `router/mwan-dhcp-start.sh` | `/etc/mwan-dhcp-start.sh` | `755` | 常驻 `udhcpc` 守护（根治 1 小时撞 IP） |
| `router/raas.sh` | `/root/raas.sh` | `700` | 校园网单线认证脚本 |
| `router/raas-guard.sh` | `/etc/raas-guard.sh` | `755` | 60 秒掉线自动保活守护 |

上传后，在路由器 SSH 里执行**去 Windows 换行 + 赋权 + 语法校验**（必须全部显示 `OK`）：

```sh
sed -i 's/\r$//' /etc/mwan-*.sh /etc/raas-guard.sh /root/raas.sh
chmod 755 /etc/mwan-ecmp.sh /etc/mwan-dhcp-lease.sh /etc/mwan-dhcp-start.sh /etc/raas-guard.sh
chmod 700 /root/raas.sh

for f in /etc/mwan-ecmp.sh /etc/mwan-dhcp-lease.sh /etc/mwan-dhcp-start.sh /etc/raas-guard.sh /root/raas.sh; do
  sh -n "$f" && echo "OK $f"
done
```

---

## 第三步：开出第 2 条虚拟线（`macvlan`）+ 常驻续租

假设你的物理 WAN 口叫 `eth1`（可用 `ip route show default` 确认实际接口名）。下面 3 行命令在 `eth1` 上虚拟出第 2 张独立网卡 `eth1b`，并拉起常驻续租：

```sh
# 1. 创建虚拟网卡 eth1b 并启用（独立随机 MAC）
ip link add eth1b link eth1 type macvlan mode bridge
ip link set eth1b up

# 2. 启动常驻 udhcpc 拿 IP 并每 30 分钟自动续租（绝不加 -q！）
sh /etc/mwan-dhcp-start.sh eth1b

# 3. 确认 eth1 和 eth1b 都拿到了不同的校园网 IP
ip -4 addr show eth1 eth1b | grep inet
```

> **验收标准**：`eth1` 和 `eth1b` 必须看到**两个不同的内网 IP**。如果 `eth1b` 一直拿不到 IP，说明你校交换机限制了单墙口 MAC 数——把第 2 根墙线插到 LAN1 走物理双口即可（见[第二篇](03-dorm-multi-wan-and-monitor.md)）。

---

## 第四步：填 3 个最小配置 + 重载防火墙 NAT

参考 `router/config.example/` 模板，在路由器上创建 3 个文件（**注意：这些真实配置绝不提交到 Git**）：

1. **门户参数 `/etc/raas-portal.conf`**（权限 `600`）：填入第一步抓到的 `PORTAL_HOST`、`BRAS_NAME`、`PORTAL_KEY_HEX`、`DEFAULT_GW`。
2. **你的校园网账号 `/etc/raas.conf`**（权限 `600`）：
   ```sh
   USER_NAME="你的学号"
   PASS_WORD="你的密码"
   ```
3. **线路清单 `/etc/mwan-lines.conf`**（单人双线只写这两行，都绑主力账号 `A`）：
   ```sh
   LINE1=eth1:你的网关IP
   ACCT1=A

   LINE2=eth1b:你的网关IP
   ACCT2=A
   ```
4. **把 `eth1b` 加进防火墙 `wan` 区域并重载 NAT**（最容易漏的一步！）：
   打开 `/etc/config/firewall`，在 `config zone`（`option name 'wan'`）下追加一行：
   ```text
   list device 'eth1b'
   ```
   然后重载防火墙并核验 `MASQUERADE` 是否生效：
   ```sh
   /etc/init.d/firewall reload
   iptables -t nat -S zone_wan_postrouting | grep -E "eth1|MASQUERADE"
   ```
   > 必须用 `/etc/init.d/firewall reload`（或 `fw3 reload`），否则 `eth1b` 缺 NAT，路由器能通但电脑测速永远是 `0 MB/s`。

---

## 第五步：点亮双线 ECMP + 实测网速翻倍

```sh
# 1. 打开总开关
touch /etc/mwan-ecmp.enabled /etc/raas-guard.enabled

# 2. 生成双线 ECMP 路由并后台拉起保活守护（注意必须加 & 放后台）
sh /etc/mwan-ecmp.sh
pgrep -f "/etc/raas-guard.sh" >/dev/null 2>&1 || (sh /etc/raas-guard.sh >/tmp/raas_guard.log 2>&1 &)
sleep 3

# 3. 验收：默认路由下必须出现 eth1 和 eth1b 两个 nexthop
ip route show default
```

### 正确验速姿势（别测错了！）
1. **先关掉电脑上的代理/加速器**（全局代理会把流量塞回单条连接）。
2. 打开 **Steam 下载大作**，或用 **IDM / Motrix** 16 线程下载国内高校开源镜像站大文件（如清华 TUNA 镜像 ISO）。
3. 观察速度：原本单线 3 MB/s 立刻跳到 **6~7 MB/s**（部分单线 50M 学校直接飙到 **10 MB/s**）！

---

## 随时可退：安全回滚到单线原状

如果任何一步觉得不对劲，严格按下面顺序执行（**先摘除 ECMP 路由并核验 → 再关开关和删虚拟口**，不断网、不砖机）：

```sh
for p in $(pgrep -f "/etc/raas-guard.sh" 2>/dev/null); do kill "$p" 2>/dev/null; done
echo "eth1b" > /var/run/mwan-ecmp.exclude && sh /etc/mwan-ecmp.sh
ip route show default | grep -q "dev eth1b" && { echo "STOP: eth1b 仍在默认路由中"; exit 1; }
rm -f /etc/mwan-ecmp.enabled /etc/raas-guard.enabled /var/run/mwan-ecmp.exclude
[ -f /var/run/udhcpc-eth1b.pid ] && kill "$(cat /var/run/udhcpc-eth1b.pid)" 2>/dev/null
ip link del eth1b 2>/dev/null
```

---

**恭喜通关单人双线！**  
想把宿舍其他墙口和室友闲置槽位也叠进来（冲 4~10 线 **200~278 Mbps** + 零顶号账号池 + 炫酷桌面光纤流控面板），请直接进入 👉 **[第二篇：多人合宿扩容与桌面流控面板](03-dorm-multi-wan-and-monitor.md)**。
