# 实战踩坑与排障复盘

这份清单记录了我们在百元级 MT7981（OpenWrt 23.05 / QWRT）上把校园网从 2 线一路扩到 10 线时踩过的真实深坑与根治方案，帮你省下至少两天排障时间。

---

## 坑 1：手工建的 macvlan / VLAN 线每隔几小时反复掉线、重认证秒断

- **现象**：物理口 `eth1` 永远稳如磐石，但手建的 `eth1b` / `eth0.4` 跑几个小时后开始不停掉线、重认证几秒后又断，或者莫名其妙长断几十小时。
- **根因**：校园网 DHCP 租约通常很短（实测 **3600 秒 = 1 小时**）。很多教程里给手建口拿地址写的是一次性命令 `udhcpc -i eth1b -f -n -q`——拿到 IP 就立刻退出，**没有任何进程在 30 分钟后帮它续租**！1 小时租约过期后，校园网 DHCP 服务器把同一个 IP 分配给了其他同学，双方发生 **IP 冲突**，互相顶掉认证会话。
- **根治**：一律使用本项目自带的 `/etc/mwan-dhcp-start.sh` + `/etc/mwan-dhcp-lease.sh`（常驻 `udhcpc -f -t 0 -T 2 -A 10`，**不加 `-q`、不加 `-R`**）。每 30 分钟静默续租零丢包，且 lease 脚本严禁修改默认路由与 DNS。

---

## 坑 2：路由器上 `curl` 10 条线全通，但 PC 测速显示新增线路流量为 `0.00 MB/s`

- **现象**：新增 `eth0.4b`~`eth0.4f` 后，在路由器 SSH 里每条线 `curl` 都是 `200 OK`，`ip route show default` 里也有 10 个 nexthop，但 PC 上下载时流量全走老线路，新线路一字节不动。
- **根因**：新接口加进 `/etc/config/firewall` 的 `wan` zone 后，没有真正重载防火墙，导致 `iptables` 里缺这几个接口的 **`MASQUERADE`（NAT）与 `TCPMSS`** 规则——PC 的内网源 IP `192.168.1.x` 直接原样发给校园网网关被丢弃。
- **根治**：OpenWrt 重载防火墙命令是 **`/etc/init.d/firewall reload`**（或 `fw3 reload`），不是 `firewall reload`。改完后用 `iptables -t nat -S zone_wan_postrouting` 确认每条新接口都有对应的 `MASQUERADE`。

---

## 坑 3：Dropbear 密钥认证死活不生效，一直弹窗要密码

- **现象**：明明把公钥写进了 `/root/.ssh/authorized_keys`，权限也给了 `600`，`ssh -i` 还是报 `Permission denied`。
- **根因**：OpenWrt 编译 Dropbear 时打了补丁，对 `uid=0`（`root`）**硬编码只读 `/etc/dropbear/authorized_keys`**，完全忽略 `/root/.ssh/authorized_keys`。
- **根治**：公钥必须写进 `/etc/dropbear/authorized_keys`（权限 `600`，属主 `root:root`）。

---

## 坑 4：测速软件只跑到单线速度（~28 Mbps），以为叠加没生效

- **现象**：打开浏览器单文件下载、或者某限速网盘非会员下载，速度只有 2~3 MB/s。
- **根因**：
  1. 内核 ECMP 是**按流（五元组哈希）分流**，不是按包拆分。**单条 TCP 连接永远只会落在某 1 条线上**，最高就是单线速率；
  2. 国内网盘非会员会在**服务端限速**，再多线路也突破不了服务端配额；
  3. 如果电脑开了全局代理/VPN，所有流量会汇总进单条代理隧道，也只能吃到 1 条线。
- **正确验速姿势**：关掉系统代理，使用支持多连接的下载器（如 Steam、IDM、Motrix、Aria2，或并发多条 `curl` 拉国内开源镜像站大文件），同时在监控面板观察 10 条线是否全部出现下行速率。

---

## 坑 5：绝对不要在不停 ECMP 的情况下 `ip link del` 现役接口

- **铁律**：如果某接口当前还在 `default` 默认路由的 ECMP nexthop 里，直接 `ip link del` 可能触发内核整条默认路由被清掉，导致全屋立刻失联。
- **正确步骤**：先写入 `/var/run/mwan-ecmp.exclude` → 跑 `/etc/mwan-ecmp.sh` 确认该口已退出默认路由 → 再操作该接口。

---

## 坑 6：开启游戏护航后，总丢包显示 `0%` 但每隔 5 分钟闪一次「网络问题」

- **现象**：打高频 128-tick FPS（如 Valorant / CS2）时，直连 ping 稳如直线、总丢包 `0%`，但每隔约 5 分钟右上角定时闪一次网络警告或瞬间卡顿。
- **根因**：旧版 `game-escort.sh renew` 每 5 分钟给租约续期时，无条件执行 `iptables -t mangle -F GAME_ESCORT` 清空整链再逐条 `-A` 重建 7 条规则。在 MT7981 上这 7 条命令会形成约 **30 ms+** 的「无标空窗期」，128-tick 游戏在此窗口内漏掉连续多个 UDP 包没打上 `0x200` 标记，内核瞬间把这批包切去 `main` 表的其他 ECMP 出口，带着独占口源 IP 从别的口发出后直接被校园网交换机丢弃。
- **根治**：新版 `game-escort.sh` 已改为先用 `iptables-save` 校验 `PREROUTING` 与 `GAME_ESCORT` 链完整无缺即直接跳过（**零清链、包计数不断**），仅在规则缺失时用 `iptables-restore --noflush` 单次原子提交。同时 `mwan-ecmp.sh` 也增加了默认路由 `nexthop` 无变化跳过刷新，避免每 5 分钟无意义重写默认路由。

---

## 坑 7：Glorytun 多线聚合中部分池线 `ping` 全通，却长期 `UP DEGRADED` 且 0 收包

- **现象**：某条池线在路由器上 `ping` 中继服务器完全正常（`0%` 丢包），`glorytun path` 里却长期显示 `UP DEGRADED`、对端公网地址为 `-`、发包有数但收包恒为 `0`，连 `path-down`/`path-up` 甚至重启两端进程都恢复不了。
- **根因**：池线经过账号池换号重登后公网出口变化，如果客户端一直锁死同一个本地源端口（如 `5000`）且每秒不断发心跳包，校园网 CGNAT 网关里对应的旧 `sport:5000 -> peer:5000` UDP 会话会**永远无法超时释放**，沦为黑洞。
- **根治**：服务端目标端口保持 `5000` 不变，新版 `glorytun-ctl.sh` 在 `start`/`restart` 时自动在 `5001..5099` 区间轮换客户端本地源端口（`LOCAL_PORT_AUTO_ROTATE=1`），重启即在校园网 CGNAT 上建立全新五元组，实测 6/6 池线秒级全绿恢复。
