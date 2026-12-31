# 第二篇：多人合宿扩容 + 零顶号账号池 + 桌面流控面板

> **前置条件**：请先完成 [第一篇：单人双线部署](02-solo-dual-wan.md)，确认本校认证、常驻 DHCP 和双线 ECMP 已经跑通。  
> 本篇带你把宿舍的 **2~3 个墙口 + 室友闲置槽位** 接进来，冲上 **4~10 线（实测 200~278 Mbps）**，并配上**绝不顶室友的礼让账号池**和**零依赖桌面光纤流控面板**。

---

## 第一步：把多根墙线接进来（扩容 4~10 线）

> **⚠️ 接线前必守红线（防广播环路与管理网混接）**：  
> **必须先在软件里完成 LAN1 / LAN2 的 VLAN 隔离（确认已彻底脱离 `br-lan` 网桥），再把第 2、第 3 根校园网墙线插进去！** 严禁在未隔离前直接把校园网墙线插进普通 LAN 口，否则会造成二层环路或干扰宿舍局域网。

以 4 网口软路由为例：**WAN、已隔离的 LAN1/LAN2 接宿舍墙口/分线器，LAN3 永远留给电脑直连保命**。

1. **划出额外进线口**：
   - `swconfig` 机型（如 HY3000/QWRT）：在交换机 VLAN 设置里把 LAN1 划为独立 VLAN3（`eth0.3`）、LAN2 划为 VLAN4（`eth0.4`）；
   - `DSA` 机型（如 OpenWrt 23.05+ AX3000T/x86）：直接把对应物理网口移出 `br-lan` 桥接即可。
2. **按需挂 `macvlan` 虚拟口并拉起常驻续租**：
   ```sh
   # 示例：在 eth0.3 上再虚拟一条 eth0.3b，并都挂上常驻 udhcpc
   ip link add eth0.3b link eth0.3 type macvlan mode bridge
   ip link set eth0.3b up
   sh /etc/mwan-dhcp-start.sh eth0.3
   sh /etc/mwan-dhcp-start.sh eth0.3b
   ```
3. **更新线路清单 `/etc/mwan-lines.conf`**：
   - **A / B 组**留作**主力死保账号**（永久保活，绝不轮换）；
   - **C / D / E ... 组**交给**合宿账号池**自动调度礼让。
   ```sh
   LINE1=eth1:你的网关IP      ; ACCT1=A
   LINE2=eth1b:你的网关IP     ; ACCT2=B
   LINE3=eth0.3:你的网关IP    ; ACCT3=A
   LINE4=eth0.3b:你的网关IP   ; ACCT4=B
   LINE5=eth0.4:你的网关IP    ; ACCT5=C
   LINE6=eth0.4b:你的网关IP   ; ACCT6=D
   ```
4. **把所有新增接口加入 `/etc/config/firewall` 的 `wan` 区域**，执行 `/etc/init.d/firewall reload`，再跑 `sh /etc/mwan-ecmp.sh`。

---

## 第二步：部署「在线探测与防顶号礼让」合宿账号池

合宿池的核心原则：**优先探测号主状态、主动礼让不打扰室友**（凭据仅存放在路由器本地 `600` 权限文件中，仅限本人及明确知情同意的室友使用；若室友撤回共享，请及时从 `accounts.tsv` 与归档文件中清除其记录）。
- 上号前通过观察者会话查询号主在线设备数；
- **他人 = 0 台**：优先启用；
- **他人 = 1 台**：每 5 分钟巡检一次，有干净热备就平滑让位；
- **他人 ≥ 2 台**：默认冷却避让（不在该账号上强行登录），按需可在配置中开启移出归档。
- 换号时先把该线路摘出 ECMP（其余线路满速照跑），走隔离通道 `table 200` 认证测通后再并回。

### 1. 补传 3 个合宿池与监控端脚本

| 本地文件 | 路由器路径 | 权限 | 作用 |
| :--- | :--- | :--- | :--- |
| `router/raas-pool.sh` | `/root/raas-pool.sh` | `700` | 零顶号合宿账号池管理器 |
| `router/pool-rpc.sh` | `/root/pool-rpc.sh` | `700` | 桌面面板受限白名单 RPC 入口 |
| `router/mon.sh` | `/root/mon.sh` | `755` | 纯只读状态采集脚本 |

上传后同样做去 CRLF 和语法校验：
```sh
sed -i 's/\r$//' /root/raas-pool.sh /root/pool-rpc.sh /root/mon.sh
chmod 700 /root/raas-pool.sh /root/pool-rpc.sh && chmod 755 /root/mon.sh
for f in /root/raas-pool.sh /root/pool-rpc.sh /root/mon.sh; do sh -n "$f" && echo "OK $f"; done
```

### 2. 填合宿账号池配置并体检

```sh
mkdir -p /etc/raas-pool && chmod 700 /etc/raas-pool
# 参考 router/config.example/pool-config.example.conf 与 accounts.example.tsv 填写真实配置
chmod 600 /etc/raas-pool/config.conf /etc/raas-pool/accounts.tsv

# 体检池中所有账号的当前在线设备数（通过观察者会话查询；默认配置已关闭自动移出，不主动占槽）
sh /root/raas-pool.sh check all

# 查看账号池实时分配状态
sh /root/raas-pool.sh status
```

> **开机自愈提示**：参考 `router/pool-lines-autorun.example.sh`，在 `/etc/rc.local` 中后台拉起多线创建与常驻续租，实现断电重启自动恢复。

---

## 第三步：对接 PC 端光纤风桌面流控监控面板

桌面面板用 **Python 3.10+ 标准库零第三方依赖** 写成，支持实时光纤拓扑、各线速率监控、五层故障灯、**直接把热备卡片拖到在用槽位换号**，以及自动/手动模式切换。

### 1. 生成两把最小权限受限 SSH 密钥（在 PC 终端执行）

```powershell
ssh-keygen -t ed25519 -N "" -C "mon-readonly" -f "$HOME\.ssh\mon_ed25519"
ssh-keygen -t ed25519 -N "" -C "pool-rpc"     -f "$HOME\.ssh\pool_ed25519"
```

- `mon_ed25519`：只能跑只读采集脚本 `mon.sh`，无任何写权限；
- `pool_ed25519`：只能跑白名单 `pool-rpc.sh`，硬拦截对主力线（A/B）的任何写操作。

### 2. 把公钥写入路由器 Dropbear（必看避坑！）

> OpenWrt 的 Dropbear 对 `root` **硬编码只读 `/etc/dropbear/authorized_keys`**（会直接忽略 `/root/.ssh/authorized_keys`）。

在路由器 `/etc/dropbear/authorized_keys` 末尾追加下面两行（保持文件权限 `600`）：

```text
command="/root/mon.sh",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty ssh-ed25519 替换为mon_ed25519.pub内容 mon-readonly
command="/root/pool-rpc.sh",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty ssh-ed25519 替换为pool_ed25519.pub内容 pool-rpc
```

### 3. 固定主机指纹并启动面板

```powershell
cd monitor
ssh-keyscan -t ed25519 192.168.1.1 > known_hosts_mon
copy config.example.json config.json
copy labels.example.json labels.json
python main.py --open
```

浏览器将自动打开 `http://127.0.0.1:18765/`，即可看到所有物理墙口、虚拟线、账号池卡片与实时总带宽。

> **进阶插件联动（v1.1）**：若后续安装了 [插件 A · 国内云单流聚合](04-plugin-cloud-bonding.md) 或 [插件 B · 游戏物理隔离护航](05-plugin-game-escort.md)，同步最新 `router/mon.sh` 与 `router/pool-rpc.sh` 后，面板顶部控制台与 Windows 托盘右键菜单会自动显现对应的一键开关与流量水位进度条（未安装插件时自动隐藏，零干扰）；自定义游戏进程白名单可复制 `monitor/games.example.json` 为 `monitor/games.json`。

### 4. Windows 开机零窗口静默常驻（可选）

复制 `monitor/start.example.vbs` 为 `start.vbs` 并改好路径，在 Windows「任务计划程序」新建登录触发任务，动作填写：
- 程序：`wscript.exe`
- 参数：`//B //Nologo "你的路径\monitor\start.vbs"`

开机后自动静默缩进系统托盘，零黑框闪窗。

---

## 第四步：满血验收

1. **看面板**：所有在用线路状态灯全绿，右侧账号池清晰显示在用槽位与干净热备；
2. **测拖拽换号**：把一张空闲热备卡片拖到某条池线槽位上，观察该线平滑切号、其余线路下载不断流；
3. **测满载速度**：关掉系统代理，开 Steam 或 IDM 多线程下载，看着总带宽冲向 **200~278 Mbps**！

遇到任何异常（如某条线速率为 0、SSH 弹密码、1 小时掉线等），直接查阅 👉 **[实战踩坑与五层排障手册](troubleshooting.md)**。
