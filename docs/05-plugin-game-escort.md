# 进阶插件 B：游戏物理隔离护航（室友满速下载也不跳 Ping）

> **适合人群**：宿舍开了 4~10 线满速下载，但自己打竞技网游（CS2 / Valorant / 英雄联盟 / Apex 等）时不想被抢占带宽、不想跳 Ping 或丢包的玩家。  
> **额外成本**：**¥0**（纯利用基础盘已有的 1 条独立主力线做物理隔离）。  
> **使用方式说明**：本插件由路由器脚本（`plugins/game-escort/game-escort.sh`）与 PC 监控面板（`monitor/game_escort.py`）联动驱动，**v1.1 已合入桌面面板三态一键开关、自动游戏识别、5 分钟自动续约与专线抢网告警**（亦支持纯 SSH 命令行控制）。未安装本插件时面板自动隐藏对应卡片。

---

## 一、原理图：为什么下载和打游戏能完全互不干扰？

在基础盘里，所有流量都走多线 ECMP；开启「游戏护航」后，软路由通过内核防火墙标记（`fwmark`）把**你主力电脑的流量单独钉死在 1 条物理干净的主力线（如 `eth1`）**，其余所有下载与室友设备继续走剩下几条线满速狂飙——**物理隔离，互不抢道**。

```mermaid
flowchart LR
    GAME["主力电脑 (打游戏)"]:::green -->|"★ 开启护航 (fwmark 0x200)"| ETH1["★ 独占干净主力线 (eth1)"]:::focus
    ETH1 --> LOW["低延迟 · 零丢包"]:::green

    OTHER["下载任务 / 室友设备"]:::gray --> ECMP["其余多条线 ECMP 满速跑"]:::blue
    ECMP --> FAST["继续 200M+ 满速下载"]:::blue

    classDef gray fill:#f5f6f8,stroke:#9aa0a6,color:#1f2937,stroke-width:1.5px
    classDef blue fill:#e8f4fd,stroke:#2b7de9,color:#1a1a1a,stroke-width:2px
    classDef focus fill:#fff4e0,stroke:#e67e22,color:#1a1a1a,stroke-width:3px
    classDef green fill:#eaf8f0,stroke:#27ae60,color:#1a1a1a,stroke-width:2.5px
```

---

## 二、核心设计亮点（安全、不触碰反作弊、不锁死线路）

1. **正交 `fwmark` 路由隔离（不改全局路由表）**：
   - 在 `mangle PREROUTING` 链首部插入 `GAME_ESCORT` 链，对主力 PC 源 IP 打标 `0x200`（自动放行内网、组播与管理网段）；
   - 通过 `ip rule pref 90 fwmark 0x200/0x200 lookup 101` 将标记流量固定送往 `eth1` 专属源路由表（`table 101`）。
2. **零侵入自动识别（v1.1 已内置 `monitor/game_escort.py`）**：
   - Windows 平台支持全自动识别：Steam 游戏只读注册表 `HKCU\Software\Valve\Steam\RunningAppID`，非 Steam 网游仅调用只读进程快照 `CreateToolhelp32Snapshot` 匹配 `games.json` 列表，**绝不调用 `OpenProcess` 或任何内存注入/挂钩**（具体反作弊兼容性仍以各游戏官方策略为准）；
   - 带防抖保护（连续 2 次命中自动开启，退出满 90 秒自动释放）与**专线双向抢网告警**（护航期间若独占线持续下行 ≥ 16 Mbps 或上行 ≥ 12 Mbps，面板与托盘气泡自动提醒排查本机后台下载/云同步）；
   - macOS / Linux 平台跳过自动进程检测，仍可通过面板「强制开启 / 强制关闭」一键控制。
3. **15 分钟心跳租约自愈**：
   - 护航开启后可定期调用 `game-escort.sh renew` 续约，并在路由器定时任务（`cron` 每分钟）中调用 `game-escort.sh check-lease`；若超过 **15 分钟**未续约，自动解除护航态并释放 `eth1` 回到共享池，绝不永久锁死线路。

---

## 三、部署与使用要点（配套脚本已内置在 `plugins/game-escort/`）

> 本插件脱敏脚本与配置模板已放在仓库 [`plugins/game-escort/`](../plugins/game-escort/) 目录：
> - 护航引擎脚本：`game-escort.sh`（上传至 `/usr/local/bin/game-escort.sh`）
> - 配置文件模板：`escort.example.conf`（复制到 `/etc/game-escort.conf` 修改电脑 IP 与独占口）

1. **固定主力电脑内网 IP**：在 OpenWrt DHCP 静态租约里给主力电脑分配固定内网 IP（例如 `192.168.1.100`）。
2. **确认 `eth1` 源路由表（`table 101`）正常**：基础盘 `mwan-ecmp.sh` 已自动为每条线建好独立源路由表 `101..110`，直接复用即可。
3. **路由器侧部署护航控制脚本（`game-escort.sh`）**：
   - 支持 `on` / `off` / `renew` / `check-lease` / `status`；
   - 开启时自动把 `eth1` 从其他设备的默认 ECMP 池里临时摘除（实现真正独占），关闭或超时后自动恢复并回 ECMP 池。
4. **对接桌面面板一键控制与自动识别（v1.1）**：
   - 确认路由器已同步最新 `router/mon.sh`（只读采集 `BEGIN escort`）与 `router/pool-rpc.sh`（白名单 `game-escort on|off|renew|status`），并在 `cron` 里加 `* * * * * /usr/local/bin/game-escort.sh check-lease`；
   - 在 PC 端复制 `monitor/games.example.json` 为 `monitor/games.json`，按需增删非 Steam 游戏进程名、独占口名（默认 `eth1`）与抢网告警阈值；
   - 启动监控面板后，顶部控制台会自动出现 **「🎮 游戏护航模式」** 三态开关（`自动护航 / 强制开启 / 强制关闭`），Windows 托盘右键同步支持切换；激活护航后，拓扑图与状态时间线上的独占线路会自动切换为**天蓝色护航态**，不误报异常。
5. **纯命令行控制（无面板场景）**：仍可直接通过 `sh /usr/local/bin/game-escort.sh on` 开启、`off` 关闭、`status` 查看 JSON 状态。

---

## 四、验收标准与一键关闭回滚

- **验收**：
  1. 路由器上执行 `ip rule show | grep 0x200` 可见 `pref 90` 指向 `lookup 101`；
  2. 室友或本机其他设备开多线程跑满 200M+ 下载时，主力电脑 `ping` 游戏服务器延迟平稳、无抖动丢包；
  3. 超过 15 分钟未续约后，`check-lease` 自动将 `eth1` 归还到默认 ECMP 池。
- **一键关闭回滚**：
  在路由器执行 `sh /usr/local/bin/game-escort.sh off` 即可立即撤销 `GAME_ESCORT` 规则并恢复全部线路并发。
