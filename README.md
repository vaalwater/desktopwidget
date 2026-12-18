# 桌面小助理（悬浮球 · 三端）技术方案

一个常驻桌面的悬浮球：**外壳是"小世界"，内核是工具**。三件事——听音乐、按环境放氛围音、局域网内传文件。
覆盖 **macOS / Windows / iOS** 三端，共用一套 Rust 核心；音频素材由本仓库已有的 `ours/python/bgm` 与 `ours/demo-ambience` 离线生成。

## 文档索引

| 文档 | 回答什么问题 | 读者 |
|---|---|---|
| 本文（README） | 做什么、为什么这么选、边界在哪 | 决策 / 评审 |
| [DESIGN.md](DESIGN.md) | 具体怎么实现：数据结构、接口、协议帧、状态机、错误码、测试 | 实现 |
| [PLAN.md](PLAN.md) | 什么时候做、做到什么算过、风险与止损 | 排期 / 验收 |
| [docs/消息操作与文档处理-方案.md](docs/消息操作与文档处理-方案.md) | 收到消息的右键菜单、PDF 分段拆分、试卷拆分、DOCX 转 PDF、ZIP 解压与简单打印口径 | 实现 / 验收 |
| [docs/网上邻居-局域网游戏-交互原型.md](docs/网上邻居-局域网游戏-交互原型.md) | 游戏大厅、环形房间、斗地主 / 谁是卧底 / UNO 的界面与交互口径 | 设计 / 实现 |
| [docs/网上邻居-局域网游戏-技术方案.md](docs/网上邻居-局域网游戏-技术方案.md) | 星型同步、协议帧、配置驱动的规则引擎、里程碑 | 实现 / 评审 |
| [docs/谁是卧底-词库说明.md](docs/谁是卧底-词库说明.md) | 146 组词条的来源、筛选标准、难度分层与加词方式 | 设计 / 内容维护 |
| [docs/卡牌玩法配置-schema-v2.md](docs/卡牌玩法配置-schema-v2.md) | 通用玩法描述格式：cards/zones/deal/phases/actions/patterns/beats/win，三份实例配置与静态校验清单 | 格式规范 / 服务端下发 |

**文档状态约定**：本文与 `DESIGN.md` 描述的是**目标态**；当前实现状态以 [`core/README.md`](core/README.md) 为准（P0：`da-types/da-world/da-app/da-demo` 可用，`da-ffi` 已有 C ABI 且 `shells/macos` 壳已接；P2：`da-audio` 已接 miniaudio 并落地雨/风/水三张程序化环境床，`da-net` 仍为骨架）。凡目标态与当前代码不一致处，以 `core/README.md` 和代码为当前事实来源。

**开发顺序（用户确认）**：文档对齐 → **macOS UI（悬浮球/桌面组件）** → **macOS 背景音功能** → Jamendo → macOS 文件互传 → Windows → iOS 互传。macOS UI 与背景音完成前不启动 Windows/iOS 功能开发。

---

## 1. 定位与非目标

**定位**：一个装在桌面上的物件，用户靠"拖、点、悬停"和它打交道，不做窗口、不做完整播放器 UI。

**做**
- 悬浮球：置顶可见、可拖、可吞文件、可随声律动（macOS / Windows）
- 播放器：本地曲库 + 环境音混音（系统 Now Playing / SMTC 交给平台）
- 局域网互传：同一 WiFi 内，把**文件 / 图片 / 语音 / 纯文本**交给球 → 传给另一台设备，可附一段备注
- **iOS 端（v1）**：只做互传 App——前台收发、分享扩展、离线补发；小世界小组件与遥控后置到 v2

**不做**
- 跨网络 / 公网中继传文件（服务器、带宽、信任成本与定位冲突）
- Android / Linux（协议已经是跨平台的，接进来只差壳）
- 在线曲库对外分发：v1 只在 macOS 上做 Jamendo **个人非商业**播放；收费或对外分发前必须先拿到商业授权（见 §7.4）
- 账号体系、云同步、社交

---

## 2. 技术选型（目标态）

**Rust 核心 + 三端薄壳。** 下表是目标架构；当前已落地 wgpu 渲染、最小 `Core` 与 miniaudio 环境床，`snow` / uniffi 尚未引入依赖，见 `core/README.md` 的“当前状态”。

| 关注点 | 选型 | 状态 | 理由 |
|---|---|---|---|
| 渲染 | `wgpu`（Metal / DX12 后端） | 已落地（P0 单 pass） | 一套 shader 源码用于 macOS/Windows；iOS v1 不链渲染 |
| 音频 | `miniaudio`（单头 C，public domain / MIT-0） | 已引入（P2 环境床） | 自带 node graph + 解码 + CoreAudio/WASAPI 后端，三总线直接搭；避免三套音频栈 |
| 网络 | 自研 UDP 发现 + TCP + `snow`(Noise) | 待引入（P0 探针 / P4） | 三端一处实现；Apple 的 MultipeerConnectivity 到不了 Windows，**不做中间态** |
| 状态与逻辑 | `serde` 结构化 `EnvironmentState`；`WorldDescriptor` 为渲染唯一输入 | 部分落地 | `EnvironmentState`/`WorldDescriptor` 已定义；`WorldDescriptor` 暂不 serde，P1 参数化时再决定 |
| 跨语言绑定 | `uniffi` 生成 Swift 绑定 | C ABI 已通（P0-3）；uniffi 待 P0-5 | macOS/iOS 壳用 Swift；P0-3 先手写 C ABI 打通，P0-5 换 uniffi 生成绑定 |

**Windows 壳也用 Rust**（`winit` + `windows` crate）：core 本身就是 Rust，壳用 Rust 能省掉一层 FFI；只有 macOS/iOS 需要 Swift 壳，因为要吃 `NSStatusItem`、`WidgetKit`、`ActivityKit` 这些系统能力。

### 2.1 一条关键抽象：渲染只输出"一张图"，上屏交给壳

这是 macOS / Windows 能收敛的核心设计。`world` crate 只负责把 `WorldDescriptor` 渲成一个 RGBA 结果，**怎么上屏由平台决定**；iOS v1 不链 `da-world`，只复用 core 的网络与数据类型。

| 平台 | 上屏方式 | 说明 |
|---|---|---|
| macOS | `CAMetalLayer` 直接 present（wgpu surface） | 硬件路径，零拷贝 |
| iOS | v1 不链 `da-world` | 仅做互传 App；小组件与离屏读回后置到 v2 |
| Windows | **离屏渲染 + `UpdateLayeredWindow`** | 240–300px 的帧只有约 230KB，30fps 约 7MB/s，完全够；换来的是"透明窗口零硬件兼容问题"——不用碰 DirectComposition，也不用和 wgpu 的 surface 争 HWND |

Windows 之所以放弃"DX12 直接上屏"，是因为 DX12 swapchain 的 HWND 表面不支持逐像素 alpha，要走透明就得 `WS_EX_NOREDIRECTIONBITMAP` + DirectComposition 自己搭 visual，而 wgpu 不暴露这层——这条路的踩坑时间长于它省下的拷贝时间。

---

## 3. 模块地图

```
ours/desktop-assistant/
├─ core/                     Rust workspace（三端共用）
│   ├─ crates/
│   │   ├─ da-types/         纯数据与错误码
│   │   ├─ da-env/           天气/时间/系统状态采集 + 参数映射
│   │   ├─ da-world/         wgpu 渲染、WorldDescriptor、球体 shader
│   │   ├─ da-audio/         miniaudio 三总线混音、程序化环境床、淡入淡出
│   │   ├─ da-net/           UDP 发现 + Noise 握手 + 分块传输 + 断点续传
│   │   ├─ da-app/           状态机、能力编排（被三端壳调用）
│   │   ├─ da-ffi/           C ABI（P0-3）/ uniffi（P0-5）
│   │   └─ da-demo/          P0-2 验收 demo（300px 置顶球）
│   └─ xtask/                【待建】构建 / 打包 / 回归脚本
├─ shells/
│   ├─ macos/                P0-3 Swift + AppKit 壳（已建；见 shells/macos/README.md）
│   ├─ windows/              【待建】Rust + winit + windows：分层窗口 / 托盘 / 自启 / 全屏隐藏
│   └─ ios/                  【待建】Swift + SwiftUI：App / Widget 扩展 / Live Activity
├─ assets/                   【待建】由 Python 侧生成的音频素材（见 §7.1）
└─ tools/                    【待建】素材构建脚本（调用 ours/python）
```

> `【待建】` = 目标态尚未创建；当前真实存在的是 `core/`（含 `crates/da-*`）与 `shells/macos/`。

平台壳的职责边界（统一原则：**壳只做"窗口、系统集成、拖放、UI 文字"，不做任何业务逻辑**）：

| 能力 | macOS 壳 | Windows 壳 | iOS 壳 |
|---|---|---|---|
| 窗口层级 | `NSWindow.level = .floating` | `WS_EX_TOPMOST \| WS_EX_LAYERED \| WS_EX_NOACTIVATE \| WS_EX_TOOLWINDOW` | — |
| 透明 | `isOpaque=false` + CAMetalLayer | `UpdateLayeredWindow` | —（v1 不渲染） |
| 点击穿透 | `ignoresMouseEvents` + 轮询命中 | `WM_NCHITTEST → HTTRANSPARENT` + 轮询命中 | — |
| 拖放 | `NSDraggingDestination` | OLE `IDropTarget` | 分享扩展 + Files |
| 托盘/菜单 | `NSStatusItem` | `Shell_NotifyIcon` | App 内 |
| 自启 | `SMAppService` | `HKCU\...\Run` | — |
| 全屏避让 | `CGWindowList` 检测 | `SHQueryUserNotificationState` | — |

---

## 4. 悬浮球（macOS）

- 窗口尺寸 **240–300pt**，不做全屏透明窗口（全屏会让 WindowServer 每帧合成整屏，是功耗黑洞）。
- `styleMask: .borderless`、`isOpaque = false`、`hasShadow = false`、`collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]`
- `setActivationPolicy(.accessory)` + `NSStatusItem` 作为完全对等的第二入口。
- 位置记忆：存 `NSScreen` 的 display UUID + 相对坐标，换屏/换分辨率按比例还原。
- 拖放：窗口默认 `ignoresMouseEvents = true` 收不到 drop，用 `NSEvent.mouseLocation` 轮询（无需权限）判断是否进入球的包围盒，进入时临时切 false；悬浮球外留透明余量，避免劫持 Finder 的拖拽。

---

## 5. 悬浮球（Windows）

| 项 | 做法 | 坑 |
|---|---|---|
| 窗口 | `WS_POPUP`，扩展样式 `TOPMOST + TOOLWINDOW + NOACTIVATE + LAYERED` | `NOACTIVATE` 下拿不到焦点，键盘类交互一律不做 |
| 透明 | `UpdateLayeredWindow` 逐像素 alpha（见 §2.1） | 必须先 `SetWindowLong` 设 `WS_EX_LAYERED`，尺寸变化时重建位图 |
| 点击穿透 | `WM_NCHITTEST` 在球体区域外返回 `HTTRANSPARENT` | 与拖放命中冲突：拖拽进行中要把整块球体区域都判为 `HTCLIENT` |
| 拖放 | 注册 OLE `IDropTarget`（拿真实文件路径与拖拽源） | 分层窗口的透明区域默认不接 drop，需在 `IDropTarget` 里自己判命中 |
| 多屏 | 声明 per-monitor v2 DPI aware | 不声明则整屏发糊；跨屏移动要重建渲染目标 |
| 全屏避让 | `SHQueryUserNotificationState` 全屏/演示时隐藏 | 这是 Windows 端差评最少的关键一招 |
| 托盘 | `Shell_NotifyIcon` + 自绘菜单 | 图标要用多尺寸资源 |
| 自启 | `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` | 用户可在任务管理器禁用，要能检测回读 |
| 分发 | **Authenticode 签名（OV/EV）** | 不签名被 SmartScreen 直接拦，Windows 上这比 macOS 公证更致命 |

---

## 6. 环境同步（env）

### 6.1 数据源

| 数据 | 来源 | 频率 | 备注 |
|---|---|---|---|
| 时间 / 日月位置 | 系统时钟 + 经纬度 → NOAA 太阳公式 / 低阶月亮理论 | 每帧（连续） | 纯本地，无需网络、不需要定位权限 |
| 天气 | Open-Meteo（免 key，含 WMO 天气码） | 15 分钟 | 需经纬度 |
| 坐标 | macOS/iOS `CoreLocation`；Windows 用 IP 粗定位 | 启动时 | **只取城市级**，够用且隐私风险低 |
| 系统状态 | `ProcessInfo.thermalState` / Windows `GetSystemPowerStatus` + 温度 | 30 秒 | 驱动"世界变热/变暗"彩蛋 |
| 空闲 | macOS `CGEventSource`；Windows `GetLastInputInfo` | 10 秒 | 均无需权限 |

### 6.2 参数映射（唯一真相源 `EnvironmentState`）

```rust
pub struct EnvironmentState {
    pub daylight: f32,      // 0 夜 – 1 正午
    pub cloud_cover: f32,
    pub precipitation: f32, // 0–1 强度
    pub precip_kind: PrecipKind, // rain / snow / sleet / none
    pub wind_speed: f32,
    pub humidity: f32,      // → 雾
    pub temperature: f32,   // → 色温
    pub thermal: f32,       // 系统热状态
    pub is_idle: bool,
}
```

同一份状态同时喂给 `world`（shader uniform）与 `audio`（混音参数）与 iOS 小组件（出图参数），视觉与声音永远同源。

**所有变化必须插值**：天气 30–60s，时段色温 5–10s，任何跳变都会被看出来/听出来。

### 6.3 离线回退

无网 → 用"上次成功状态 + 按时段推算"；连续失败 3 次进"静默模式"（只有昼夜，不报错）。

---

## 7. 声音（audio）

### 7.1 素材从哪来

`ours/python/bgm` 与 `ours/demo-ambience` 留在仓库里当**构建期素材工厂**，不进 App：

- `demo-ambience/procedural_scene.py` 按天气维度重跑 → 雨 / 雪 / 晴 / 夜 四套环境床，每套 2–3 层、3–8s 可循环；
- `bgm` 的 ambient / nocturne 风格导出极短循环 + 单音素材 → 气氛和声层；
- 产物进 `assets/`，由 `tools/` 脚本一键重建。调整听感 = 改 Python 脚本重跑，不是改 Rust。

### 7.2 三总线（miniaudio）

```
engine
├─ bus A 环境床    : 循环片段 + 增益/交叉淡化，-18dB 基线
├─ bus B 气氛和声  : 极简 pad + 稀疏点缀，按时段/天气选调，每分钟 3–5 个音
└─ bus C 用户音乐  : 本地曲库；启动时 A/B 自动压下 -20dB
```

- `miniaudio` 的 node graph 刚好承载这层；解码直接用它内置的 wav/flac/mp3，不用另带解码器。
- 设备切换（插拔耳机 / 切默认输出）回调里 0.3s 淡出淡入，不重建引擎。
- 三端同一份代码，Windows 用 WASAPI shared mode。

> 当前实现（P2 起步）：bus A 的雨 / 风 / 水三张床已在 `da-audio` 内程序化合成，经 miniaudio 播放设备输出；增益由 `EnvironmentState` 的降水、云量、风、湿度与昼夜权重驱动，`DA_AUDIO=0` 可静音。bus B / bus C、素材化与首次启动询问仍属目标态。

### 7.3 行为策略

| 场景 | 行为 |
|---|---|
| 用户主动播放音乐 | 环境层降为垫底 |
| 无操作 > 10 分钟 | 环境层缓慢升到前景（60s 渐变） |
| 首次启动 | **默认静音**，第一次交互才询问是否开启 |
| 锁屏 / 休眠 / 窗口不可见 | 音频淡出，渲染暂停 |

### 7.4 版权

环境床与气氛层 100% 自研生成；用户音乐播本地文件。Jamendo v1 已选定 **① 个人非商业流式播放（含署名、缓存与 Now Playing）**，并在 macOS 壳实现：下载边喂解码器，8 秒 PCM 环形缓冲、攒够 5 秒开播，前 2MB 落 `cache/jamendo/`，菜单常驻「艺术家 · 曲名 · CC 协议」署名，媒体键可播放/暂停/切歌。**球面**在音乐可见时多出一行「曲名 + ⏮ ⏯ ⏭」（按钮可点，其余区域照旧拖拽/点球弹菜单），天气两行整体下移让位；**播放真正开始的那一下自动把背景音效推到 0**，之后用户自己调回来就不再被音乐关闭。`client_id` 只从 `DA_JAMENDO_CLIENT_ID` / `JAMENDO_CLIENT_ID` 读取，读不到时回落到 `~/Library/Application Support/DesktopAssistant/jamendo_client_id`（`open .app` 不继承终端环境变量），源码不内置凭证；未配置时降级为提示文案。曲库走 `playlists?namesearch=` → `playlists/tracks?id=` 链路（该 client id 对 `tracks` 的 order/tags/search 检索索引返回空集）；关键词池扩到 17 个（ambient / chillout / relaxation / lounge / soundtrack / piano / nature / meditation / lofi / classical / acoustic / jazz / downtempo / bossa / sleep / newage / guitar，均已实测能展开出曲目），按当前天气（WMO 码，壳经 `da_music_set_weather_code` 推进 core）与本地时段（清晨/白天/傍晚/夜间）各挑 5 个再轮换展开；菜单「播放氛围」可手选 自动/专注/放松/入睡，非自动档经 `da_music_set_mood` 盖过天气与时段（切换会 `da_music_reload` 重拉一批，暂停时只换列表保持暂停）。播放意图是显式状态：加载线程只在用户想播时自动开播，暂停后缓冲就绪/曲末都不会自己恢复。曲目单按关键词组落盘 `jamendo_station.json`（6h TTL），冷启动命中缓存时 0 次 API 调用，仅首次或缓存过期才拉（每批约 15 次请求）；网络失败退回旧缓存。收费或对外分发前必须先拿到商业授权。

---

## 8. 局域网传输（net）

三端统一，主路径**不使用 MultipeerConnectivity**（它到不了 Windows，先做一套再换等于交两次学费）；仅在 iOS↔iOS 无路由器时作为兜底后端。

### 8.1 分层

```
发现    UDP 广播/组播，3s 心跳，TTL=1
        payload: {v, name, plat, port, pubkey_fp, caps}
握手    Noise IK（snow）：双方静态 Curve25519；首次配对展示 6 位 SAS 供用户比对
传输    TCP 单连接，Envelope(JSON 头) + 可选字节流，256KB 分块
校验    全量 sha256；不一致从最后确认的 offset 重传
```

选择自研 UDP 发现而不是 mDNS 的原因：Windows 的 mDNS 支持碎片化（很多机器没有 Bonjour 服务），自研广播行为可预测、可日志、可注入故障测试；反正只做同网段。

选择 Noise 而不是 TLS 的原因：不需要证书体系，每设备一把静态密钥，SAS 天然解决中间人问题，代码量约 TLS-PSK 的三分之一。

### 8.2 消息信封（四类载荷 + 备注）

```json
{ "v": 2, "id": "uuid", "kind": "file|image|voice|text",
  "note": "≤200 字备注", "name": "...", "size": 123, "sha256": "...",
  "mime": "...", "text": "...", "duration_ms": 0, "thumb": "≤32KB base64" }
```

| kind | 交互入口 | 落盘 | 说明 |
|---|---|---|---|
| file | 拖任意文件到球 / 拖到托盘 | 原样保存 | 默认类型，未知后缀也归到这里 |
| image | 拖图片、粘贴剪贴板图片、相册多选 | 原图 + 缩略图 | 缩略图随信封走，接收端先出预览再收正文 |
| voice | 按住球或按快捷键录音（AAC/m4a） | 音频文件 + 时长 | 需麦克风权限（macOS TCC / iOS） |
| text | 选中文字后按快捷键、或粘贴 | `transfers.jsonl` + 可选导出 .txt | 正文内联，≤2000 字符 |

约定：
- `note` 与 `text` 分开：备注是"这次传输的留言"，文本是载荷本身。
- 未知 `kind` 一律按 `file` 处理并提示"此版本不支持预览"——**向前兼容靠这一条**，不要靠版本号拦截。
- 四类载荷共用同一条通道、同一套校验，不为某类单开协议。

### 8.3 必做的坑位

1. **本地网络权限**：macOS 15+ 与 iOS 都需要 `NSLocalNetworkUsageDescription`（Windows 无此概念）。被拒绝后直接不可用，要给"去系统设置重新授权"的明确路径。
2. **AP 隔离 / 访客 WiFi**：路由器禁止客户端互访时广播直接被吞。**手动配对（4 位码 + IP:端口 或二维码）在 P4 实现**，与 macOS 首发同阶段交付，不能留到 Windows/iOS。
3. **多网卡**：WiFi + 有线 + VPN 并存时选错接口。优先默认路由接口，其余接口也广播但标记"可能不通"。
4. **断点续传**：>1GB 必须支持 offset 续传（协议头已留位）。
5. **文件名安全**：接收端做 basename 清洗（去 `/`、`..`、控制字符），中文名做 NFC/NFD 统一（APFS 用 NFD，NTFS 用 NFC）。
6. **落盘位置**：macOS `~/Downloads/DesktopAssistant/`（首次会触发 TCC 授权，属预期）；Windows `%USERPROFILE%\Downloads\DesktopAssistant\`；iOS App 的 Documents。
7. **休眠**：传输中阻止空闲睡眠（macOS `IOPMAssertion`，Windows `SetThreadExecutionState`），结束立即释放。
8. **应用防火墙**：Windows 首次监听会弹防火墙确认，要给"被拦了怎么办"的说明页。

### 8.4 安全规则

**已配对设备自动接受，陌生设备一律弹窗确认。** 同网段任何人都能广播，无确认的自动接收等于给别人一个投文件的入口。

### 8.5 链路选型结论（2026-12-07）

| 问题 | 结论 |
|---|---|
| 数据通道 | TCP over 局域网为主；跨平台不做 Wi-Fi Direct（macOS/iOS 无 API），Windows↔Windows、Windows↔Android 可作可选 P2P 兜底 |
| 发现通道 | UDP 三路广播为主；BLE 只用于"邻近配对 / 交换热点凭证"，不做主发现 |
| 路由器坏了 | Apple↔Apple 用 MultipeerConnectivity；Windows/Android 内部可走 Wi-Fi Direct；跨生态或 P2P 不可用则开热点组网 |
| 手机走 5G | 不承诺直传（CGNAT + 无常驻信令/中继）；引导"开热点"转局域网 |
| 设备列表 | 记录 `name / platform / caps / source`；选定目标后按平台与能力自动推荐通道（DESIGN §8.8） |
| 性能基线 | Wi-Fi 6：60–90 MB/s；Wi-Fi 5：30–60 MB/s；热点组网：20–60 MB/s |

完整对比（LocalSend 类 vs Wi-Fi Direct、BLE 边界、5G 打洞成功率、待真机验证项）见 [`docs/文件互传-传输链路选型调研.md`](docs/文件互传-传输链路选型调研.md)。

**第一版实现（macOS，2026-12-07）**：已落地 UDP 47200 发现 + TCP 分块传输 + SHA-256 校验 + 4 位连接口令 + 待发队列 + 收发通知，右键菜单「文件传输…」进入 IM 形态页面（左侧设备会话、右侧文件/文本气泡、消息前彩色状态方块、底部「选择文件 + 输入 + 发送」、左下角「通用设置」管理设备名称、口令与自定义接收文件夹）；纯文本消息随信封传输、不落盘；Noise IK、断点续传、热点/BLE、Windows/Android 尚未实现，边界见 `DESIGN.md §8.9`。

**iOS 壳（2026-12-07 起，12-09 扩到四 Tab）**：`shells/ios` SwiftUI 工程，`DaTransferSession` / `DaShell` FFI（ABI v11）。互传侧已实现 UDP 发现、口令验证后添加设备、设备分组/删除、在线心跳、IM 会话、文本/文件/照片收发、照片编辑、图片全屏浏览、彩色状态方块、今日收发汇总、QuickLook 收件箱、本机口令与 `Documents/Received`，口令存 Keychain；环境侧已实现六景 + 场景内宠物 + 环境音 + Jamendo 音乐 + 天气 / 5km 云图；文件侧新增「文件工具」（PDF 拆分、docx/doc/rtf/txt 转 A4 PDF、ZIP 解压），Jamendo Key 由 UserDefaults 迁移到 Keychain。构建 `core/build-ios.sh` 生成 device + arm64 simulator 的 xcframework（`--features render,audio`，包内带 wgpu/Metal）。分享扩展、后台补发、语音入口尚未实现，详见 `shells/ios/README.md`。

---

## 9. iOS 端

> **现状（2026-12-09，以代码为准）**：实际实现已超出本节最早的 v1 口径。`shells/ios` 现在是四 Tab：环境（六景 + 场景内宠物 + 环境音 + Jamendo + 天气 / 云图）、网邻（发现、口令、IM 收发）、文件（收件箱 + 文件工具）、设置。构建链编 `render,audio` 两个 feature，iOS 包内带 wgpu/Metal，不再只是「不链 render 的互传壳」。细节见 [`shells/ios/README.md`](shells/ios/README.md)。

下面保留的 v1 设计（分享扩展、离线补发、语音入口、小组件）仍属未实现部分。

v1 的 iOS 不追"移动分身"，只解决一件事：**在 iPhone 上收发文件、图片、语音、文本，并能附备注**。小组件、Live Activity、遥控全部后置到 v2。

### 9.1 形态

| 部分 | 内容 |
|---|---|
| App | SwiftUI 列表：附近设备 / 收件箱 / 发件箱；点设备即发送 |
| 发送入口 | 分享扩展（任意 App「发送到球」）、Files 选择、相册多选、拍照、按住录音、粘贴文本 |
| 接收 | 前台接收；后台靠"离线投递箱"，下次打开补发 |
| 存储 | App 的 Documents（`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`），Files 里可见 |
| 备注 | 发送前一个 200 字输入框，可跳过 |

### 9.2 按 feature 裁剪

iOS 端早期只链 `net` + `ffi`，不跑 wgpu；现在为了环境页的六景与宠物，构建改为 `--no-default-features --features render,audio`，同一套 `da-ffi` 同时服务 macOS 与 iOS。`core/build-ios.sh` 处理了 miniaudio 的 ObjC 与 bindgen 模拟器三元组两个坑。

### 9.3 硬约束（不变）

1. **本地网络权限**：`NSLocalNetworkUsageDescription`，拒绝后不可用，要给恢复路径。
2. **后台挂起**：TCP 只在前台可靠；发送端排队 + iPhone 上线补发。
3. **麦克风权限**：语音载荷需要，首次录音时申请。
4. **端口不能 <1024**；必须双栈 IPv6（审核会查纯 IPv6 环境）。

---

## 10. 状态机

```
idle ──(hover)──> peek(提示) ──(click)──> ring(三扇区)
idle ──(拖入文件)──> capture(吞入) ──(选设备)──> transfer(进度环) ──> done / failed
ring ──(选音乐)──> playing
playing ──(静音/结束)──> idle
任意 ──(10min 无操作)──> ambient(视觉律动增强)
sleep/lock/occluded/fullscreen ──> suspended(停渲染、音频淡出)
```

同一时刻只允许一个主状态；`ring` 是模态的，点空白收起。

---

## 11. 里程碑

> 里程碑、WBS、周历与止损线统一维护在 [PLAN.md](PLAN.md)，本文件不重复排期，避免两处漂移。

交付顺序（用户确认，与 `PLAN.md` 一致）：**文档对齐 → ① mac 桌面组件/UI → ② mac 环境背景音 → ③ mac Jamendo 播放 → ④ mac 互传 → ⑤ Windows → ⑥ iOS 互传 App**。前四项都在 macOS 上闭环；**macOS UI 与背景音完成前不启动 Windows/iOS 功能开发**。

---

## 12. 风险清单

| 风险 | 影响 | 缓解 |
|---|---|---|
| Windows 透明窗方案踩坑 | P5 延期 | P0-4 先做"透明圆 + 动图"的最小验证，别等到 P5 |
| Rust 网络层上 iOS | iOS 收官阶段卡住 | P0-5 用"只含 net"的 xcframework 打通真机，渲染代码一律不进 iOS 构建 |
| **Jamendo 授权边界** | 收费/分发时侵权 | macOS 上限定个人非商业使用；界面常驻艺人 + CC 协议署名；收费前先签商业协议 |
| **四类载荷与版本兼容** | 旧版本收到新 kind 打不开 | 未知 kind 落为 file + 提示；`caps` 声明能力，不用版本号硬拦 |
| 三端观感不一致 | 品牌割裂 | `WorldDescriptor` 只有一份；每端截图回归 |
| 本地网络权限被拒 | 传文件整体失效 | 引导页 + 常驻"未授权"状态 + 一键跳设置 |
| AP 隔离 | 同 WiFi 也发现不到 | 手动配对在 P4 实现，与 macOS 首发同阶段交付 |
| 环境音"听着廉价" | 产品掉价 | 素材先过 A/B 试听再进包；气氛层宁少勿多 |
| 常驻功耗 | 差评第一来源 | 三端各自的功耗预算写死，每次回归测 |
| 签名 / 分发 | Windows 用户被拦、macOS 被 Gatekeeper 挡 | P0 前置采购 Authenticode，Apple 侧走 Developer ID + 公证 |
| 单人维护三端 | 长期拖累 | 壳的代码量上限：每端 <1500 行，超出说明业务逻辑漏进壳里了 |

---

## 13. 待决问题

以下问题按 `PLAN.md` 的变更规则处理；已定项不再列入待决。

1. Windows 是否要"壁纸层"模式（WorkerW 注入）——**已定：不做**，助理要的是置顶窗，壁纸层只服务动态壁纸。
2. 球体风格：写实玻璃球 / 低多边形 / 像素（决定美术预算，W3 首次评审定稿）。
3. 语音载荷的录制入口：只做"按住球录音"，还是也要"任意音频文件当语音发送"（后者更省事，直接归 file）。

已定项：氛围层 v1 含环境床 + 气氛和声三总线（`DESIGN.md` 的“7.2 增益规则”与“7.3 素材与清单”）；Jamendo v1 形态在 P3 前二选一并写回本文（见 §7.4）；开发顺序见 §11。
</content>
