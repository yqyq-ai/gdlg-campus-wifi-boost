# 接线与原理：单人篇 & 多人合宿篇

> 我们把**单人用**和**多人合宿用**彻底拆开。**如果你是一个人折腾，只看「第一篇：单人双线」就完全够了**，不用管后面多墙口和账号池那一套。

---

## 第一篇：单人双线（绝大多数人看这里）

**思路**：只用你自己的 **1 个校园网账号（自带 2 个设备槽位）** + **1 根墙口网线**。  
插进软路由 WAN 口后，由软路由在软件里再开出 1 条 **`macvlan` 虚拟线**（就像把 1 根物理网线在逻辑上变成 2 张独立网卡），两条线各自认证上网，电脑速度直接翻倍。

```mermaid
flowchart LR
    W1["宿舍墙口 / 分线器"]:::blue ===|"只需 1 根网线"| WAN["★ 软路由 WAN 口"]:::focus

    WAN --> P1["物理线 1 (~30M)"]:::blue
    WAN -.-> V1["★ macvlan 虚拟线 2 (~30M)"]:::focus

    P1 --> ECMP["★ 双线并发叠加 (~60M)"]:::focus
    V1 --> ECMP

    ECMP ===|"直连网线 (保命口)"| PC["★ 主力电脑 (接 LAN3)"]:::green
    ECMP -.->|"Wi-Fi"| PHONE["手机 / 平板"]:::gray

    classDef gray fill:#f5f6f8,stroke:#9aa0a6,color:#1f2937,stroke-width:1.5px
    classDef blue fill:#e8f4fd,stroke:#2b7de9,color:#1a1a1a,stroke-width:2px
    classDef focus fill:#fff4e0,stroke:#e67e22,color:#1a1a1a,stroke-width:3px
    classDef green fill:#eaf8f0,stroke:#27ae60,color:#1a1a1a,stroke-width:2.5px
```

### 单人接线只记 3 件事
1. **一共只插 2 根网线**：`墙口/分线器 → 软路由 WAN 口`，`软路由 LAN3 口 → 电脑`。
2. **关于虚拟线（`macvlan`）**：不需要多拉网线，软路由会在同一个 WAN 口上虚拟出第二张网卡（独立 MAC、独立 IP）。*注：若极少数学校限制单墙口只能接 1 个 MAC，再改插第 2 根墙线到 LAN1 即可。*
3. **保命红线**：**LAN3 口永远留给电脑直连管理**，怎么改配置都不会和路由器失联。

---

## 第二篇：多人合宿扩容（宿舍一起玩再看这里）

**思路**：等你单人双线跑稳了，想拉室友一起把宿舍闲置的墙口和设备槽位叠成 **4~10 线（实测可达 ~270 Mbps）**，再接第 2~3 根网线，并打开「零顶号合宿账号池」。

```mermaid
flowchart LR
    BOX["弱电箱 / 宿舍分线器"]:::gray

    BOX ===|"墙线 1"| WAN["★ WAN 口 (主力线)"]:::focus
    BOX -.->|"墙线 2"| L1["LAN1 (改副入口)"]:::blue
    BOX -.->|"墙线 3"| L2["LAN2 (改副入口)"]:::blue

    WAN --> POOL["★ 软路由多线池 + 零顶号调度"]:::focus
    L1 -.-> POOL
    L2 -.-> POOL

    POOL ===|"直连网线 (保命口)"| PC["★ 电脑 (LAN3 · 含监控面板)"]:::green
    POOL -.->|"Wi-Fi 6"| DORM["全宿舍手机 / 电脑"]:::gray

    classDef gray fill:#f5f6f8,stroke:#9aa0a6,color:#1f2937,stroke-width:1.5px
    classDef blue fill:#e8f4fd,stroke:#2b7de9,color:#1a1a1a,stroke-width:2px
    classDef focus fill:#fff4e0,stroke:#e67e22,color:#1a1a1a,stroke-width:3px
    classDef green fill:#eaf8f0,stroke:#27ae60,color:#1a1a1a,stroke-width:2.5px
```

### 多人合宿多了哪 2 个能力？
1. **物理多墙口切分**：把多余的 LAN1/LAN2 划成进线口，突破单墙口百兆或 MAC 数量上限。
2. **零顶号礼让 + 桌面监控面板**：合宿账号上号前先只读查室友在线设备数，室友一上线立刻平滑换号让位，绝不把室友踢下线；电脑桌面还能直观看到每条线速率并拖拽换号。

---

## 三、一分钟看懂：为什么快？为什么不掉线？

```mermaid
flowchart LR
    DL["多线程下载 (Steam / IDM)"]:::green --> SPLIT["★ 内核 ECMP 自动分流"]:::focus
    SPLIT --> LINE["多条线路同时跑满"]:::blue
    DHCP["每 30 分钟自动续租"]:::gray -.->|"根治 1 小时撞 IP"| LINE

    classDef gray fill:#f5f6f8,stroke:#9aa0a6,color:#1f2937,stroke-width:1.5px
    classDef blue fill:#e8f4fd,stroke:#2b7de9,color:#1a1a1a,stroke-width:2px
    classDef focus fill:#fff4e0,stroke:#e67e22,color:#1a1a1a,stroke-width:3px
    classDef green fill:#eaf8f0,stroke:#27ae60,color:#1a1a1a,stroke-width:2.5px
```

- **多线程才叠加，单线程不变**：就像 1 车道变多车道——浏览器单线程下载（1 辆车）仍是 ~30M；Steam / IDM / 多任务并发（多辆车一起跑）就能把多条线同时吃满。
- **自动续租防掉线**：每条线都有独立 `udhcpc` 守护每 30 分钟悄悄续租，不会像普通脚本那样跑满 1 小时被别人抢走 IP 掉线。

---

## 四、宿舍实景对照（4 张实拍一目了然）

> 以下为真实宿舍环境实拍（已对设备资产标签与拍摄元数据做隐私脱敏处理），方便你对照自己宿舍的弱电箱和网口位置快速接线。

### 1. 宿舍墙面弱电箱外观
宿舍入户光纤和网线通常集中在墙面的弱电箱里，掀开盖板即可看到里面的光猫与分线器：

![宿舍墙面弱电箱外观](assets/01-weak-box.jpg)

### 2. 打开弱电箱后的内部结构（光猫 + 分线器 + 墙线）
- **右侧竖放设备**：学校配的 **4 口千兆光猫（ONU）**，校园网主信号从这里出来；
- **左侧横放设备**：宿舍原有的 **8 口交换机（分线器）**，原本用于给各床位面板分线；
- **中间**：入户光纤与电源适配器。

![打开弱电箱后的内部结构](assets/02-box-inside.jpg)

### 3. 光猫千兆网口（GE1~GE4）出线特写
直接从光猫的千兆网口拉线进软路由：**单人双线只需拉 1 根**；**多人合宿扩容可拉 2~3 根**接入软路由的不同进线口。

![光猫千兆网口出线特写](assets/03-onu-ports.jpg)

### 4. 百元级软路由（4 千兆口）背面接线实拍
以 4 网口软路由为例，从左到右分工非常清晰：
- **白色圆头**：12V 电源线；
- **左侧独立口（黑线）**：**物理 WAN 口**（主进线，单人起步插这一根即可）；
- **右侧前两口（红线 / 黑线）**：**LAN1 / LAN2**（多人合宿扩容时划为副进线口）；
- **最右侧口（橙黄线）**：**LAN3 保命管理口**（网线直连主力电脑，**永不改动**）。

![百元级软路由背面接线实拍](assets/04-router-ports.jpg)
