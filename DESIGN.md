# 详细设计文档 · 桌面小助理

- 上游：[技术方案](README.md)（架构与选型）｜[开发计划表](PLAN.md)（排期与验收）
- 本文档回答“具体怎么实现”：工程结构、数据结构、接口、协议帧、状态机、错误模型、性能与测试。
- 范围：macOS（首发）→ Windows → iOS（互传）。开发顺序已锁定为 **macOS UI → macOS 背景音 → Jamendo → mac 互传 → Windows → iOS**，见 `PLAN.md` 的“范围与顺序”。
- **状态说明**：本文描述的是**目标态**。当前 P0 已落地的是 `da-types`、`da-world` 单 pass 渲染、`da-app` 最小 `Core` 与 `da-demo`；`da-audio`/`da-net`/`da-ffi` 仍为骨架，当前事实以 [`core/README.md`](core/README.md) 为准。本文中标为“目标”的接口/管线在对应阶段实现前不得当作现状。

---

## 1. 运行时总览

```
┌─────────────────────────────────────────────────────────────┐
│ 壳（Swift / Rust）                                            │
│  窗口层级 · 拖放 · 托盘/菜单栏 · 权限 · UI 文案                 │
└───────────────▲──────────────────────────┬──────────────────┘
                │ EventSink（回调）          │ API 调用（同步/异步）
┌───────────────┴──────────────────────────▼──────────────────┐
│ da-app（编排）                                                │
│  状态机 · 能力编排 · 持久化 · 日志                             │
├────────────┬───────────────┬───────────────┬────────────────┤
│ da-env     │ da-world      │ da-audio      │ da-net         │
│ 采集与映射  │ wgpu 渲染      │ miniaudio     │ 发现/握手/传输  │
└────────────┴───────────────┴───────────────┴────────────────┘
                              ▲
                     da-types（纯数据，零依赖）
```

**线程模型**（固定四条，不额外开线程池）：

| 线程 | 拥有者 | 职责 | 频率 |
|---|---|---|---|
| UI 线程 | 壳 | 事件分发、窗口消息、调用 core | 事件驱动 |
| Render | 壳驱动的帧回调（macOS `CADisplayLink`/`CVDisplayLink`；Windows `WM_TIMER`+`DwmFlush`） | `world::render()` 一帧 | 30fps / 15fps |
| Net | `da-net` 自管（`std::thread` + poll loop） | 发现、连接、收发 | 事件驱动 |
| Audio | miniaudio 内部线程 | 混音回调 | 设备采样率驱动 |

跨线程只走两个 `crossbeam-channel`：`core → shell`（事件）、`shell → core`（命令）。**禁止壳直接调 `world`/`net` 的内部结构**，一律经 `da-app` 的门面。

---

## 2. 工程结构

```
core/
├─ Cargo.toml                 workspace
├─ crates/
│  ├─ da-types/               纯数据与错误码（无依赖，可被任何层引用）
│  ├─ da-env/                 天气/时间/系统状态采集 → EnvironmentState
│  ├─ da-world/               wgpu 渲染（feature = "world"）
│  ├─ da-audio/               miniaudio 混音（feature = "audio"）
│  ├─ da-net/                 发现 / Noise 握手 / 传输（feature = "net"）
│  ├─ da-app/                 状态机、编排、持久化、日志
│  └─ da-ffi/                 uniffi 导出（仅 macOS / iOS 链接）
└─ xtask/                     构建、打包、回归脚本

shells/
├─ macos/                     Swift(SPM) + AppKit，吃 uniffi 绑定
├─ windows/                   Rust + winit + windows crate（直接调 da-app）
└─ ios/                       Swift + SwiftUI + Share Extension

assets/                       由 tools/gen_assets.py 生成（不进 git 大文件，走 LFS 或构建期生成）
```

**feature 矩阵**（决定 xcframework 体积与 iOS 构建复杂度）：

| crate | macOS | Windows | iOS |
|---|---|---|---|
| da-world | ✅ | ✅ | ❌ |
| da-audio | ✅ | ✅ | ❌（v1 不播放） |
| da-net | ✅ | ✅ | ✅ |
| da-ffi | ✅ | —（Rust 直调） | ✅ |

iOS 的 `cargo build --target aarch64-apple-ios --no-default-features --features net` 是 P0-5 探针的验收命令。

---

## 3. 核心数据结构（`da-types`）

```rust
// ---- 环境 ----
pub enum PrecipKind { None, Rain, Snow, Sleet, Thunder }
pub struct EnvironmentState {
    pub daylight: f32,        // 0 夜 … 1 正午
    pub cloud_cover: f32,     // 0–1
    pub precipitation: f32,   // 0–1
    pub precip_kind: PrecipKind,
    pub wind_speed: f32,      // m/s
    pub humidity: f32,        // 0–1（>0.85 起雾）
    pub temperature: f32,     // ℃
    pub thermal: f32,         // 0 正常 … 1 过热
    pub is_idle: bool,
    pub updated_at: i64,      // unix 秒
    pub stale: bool,          // true = 离线推算
}

// ---- 世界（渲染唯一输入）----
pub struct WorldDescriptor {
    pub daylight: f32,
    pub sky_top: [f32; 3],      // 线性 sRGB
    pub sky_bottom: [f32; 3],
    pub horizon_glow: [f32; 3],
    pub fog: f32,
    pub rain: f32, pub snow: f32, pub cloud: f32,
    pub wind: f32,
    pub palette_warmth: f32,    // 由温度驱动
    pub time_seconds: f32,      // 驱动波浪与粒子相位
    pub motion: f32,            // 0 静止 … 1 律动（省电时置 0）
}

// ---- 传输信封 ----
pub enum PayloadKind { File, Image, Voice, Text }
pub struct Envelope {
    pub v: u16,                 // 协议版本
    pub id: [u8; 16],           // uuid v4
    pub kind: PayloadKind,
    pub note: Option<String>,   // ≤200 字符
    pub name: Option<String>,   // file/image 用
    pub size: u64,              // 字节流长度，text 为 0
    pub sha256: Option<[u8; 32]>,
    pub mime: Option<String>,
    pub text: Option<String>,   // text 载荷，≤2000 字符
    pub duration_ms: Option<u32>, // voice
    pub thumb: Option<Vec<u8>>, // image 缩略图，≤32KB，JPEG
}

// ---- 设备 ----
pub enum Platform { Macos, Windows, Ios, Android, Unknown }

/// 设备从哪来：决定列表分区与新鲜度。
pub enum PeerSource {
    Udp,     // 广播/组播发现
    Ble,     // BLE 带外发现
    Cached,  // 历史设备（peers.json）
    Manual,  // 用户新建直连
}

pub struct PeerInfo {
    pub device_id: [u8; 16],
    pub name: String,           // 对端自称，未配对时标「未验证」
    pub platform: Platform,     // 对端自称；未知值落 Unknown
    pub endpoints: Vec<SocketAddr>, // 多网卡各自一条
    pub pubkey_fp: [u8; 32],
    pub caps: Caps,             // 载荷能力 + 连接方式能力（§8.8）
    pub last_seen: i64,
    pub trusted: bool,          // 是否已配对
    pub source: PeerSource,     // Udp / Ble / Cached / Manual
}
```

设计原则：**所有跨层传递的结构都在 `da-types`，任何 crate 不得自建同义的影子结构**（这是三端表现漂移的源头）。

---

## 4. core 对外门面（`da-app` / `da-ffi`）

> 本节是**目标接口**。当前 P0 实际实现是 `Core::new()` 与 `tick/state/world/lock_weather/set_paused`，见 `core/crates/da-app/src/lib.rs` 的 `Core` 定义；`PlatformHost` 的 `secrets()/paths()`、`AssistantCore` 及完整 `CoreEvent` 尚未落地。实现前不得按本节宣称现状。

```rust
pub trait PlatformHost: Send + Sync {
    fn render_target(&self) -> RenderTarget;      // MetalLayer / Hwwnd / Offscreen
    fn now(&self) -> i64;
    fn set_cursor_hittest(&self, interactive: bool); // 点击穿透切换
    fn notify(&self, ev: CoreEvent);               // 回调到壳的 UI 线程
    fn secrets(&self) -> &dyn SecretStore;         // Keychain / DPAPI 抽象
    fn paths(&self) -> &Paths;                     // 各平台的目录约定
}

pub struct AssistantCore { /* ... */ }

impl AssistantCore {
    pub fn new(host: Box<dyn PlatformHost>, cfg: AppConfig) -> Result<Self>;
    pub fn start(&self);                       // 起 net / env 调度
    pub fn tick(&self, dt_ms: u32);            // 由壳的帧回调驱动
    pub fn state(&self) -> EnvironmentState;   // 供壳查询（iOS 无渲染也用）
    pub fn on_drop(&self, paths: Vec<PathBuf>);      // 拖入
    pub fn on_text(&self, text: String);             // 粘贴/选中文字
    pub fn begin_voice(&self) -> VoiceHandle;        // 按住录音
    pub fn select_target(&self, device_id: [u8;16], note: Option<String>);
    pub fn accept(&self, job: TransferJob, accept: bool); // 陌生设备确认
    pub fn play_local(&self, path: PathBuf);
    pub fn jamendo(&self) -> JamendoApi;       // macOS 独有
    pub fn shutdown(&self);
}

pub enum CoreEvent {
    PeersChanged(Vec<PeerInfo>),
    TransferProgress { id: [u8;16], sent: u64, total: u64 },
    TransferDone { id: [u8;16], path: PathBuf, ok: bool, msg: String },
    IncomingRequest { id: [u8;16], from: PeerInfo, env: EnvelopeSummary },
    PairingSas { peer: [u8;16], digits: [u8;6] },
    AudioState(AudioReport),
    Error { code: ErrorCode, msg: String },
}
```

壳只允许实现 `PlatformHost` 与消费 `CoreEvent`；`uniffi` 把这层导出成 Swift 的 `AssistantCoreProtocol`（callback interface + 结构体）。

---

## 5. 渲染（`da-world`）

### 5.1 帧流程（目标态）

> 当前 P0 只实现单 pass 全屏三角形、雨/雪为 shader 内 hash 点；下面的多 pass 与实例化是 P1 目标，见 `core/README.md` 与 `da-world/src/lib.rs`。

```
tick(dt)
 ├─ env.state() → interpolate(tau) → WorldDescriptor
 ├─ upload uniform（固定 128 字节，见 `da-types/src/world.rs:6`）
 ├─ pass1 背景球壳（raymarch，全屏 1 draw）
 ├─ pass2 粒子（instanced quad，按 precip 强度决定实例数上限）
 └─ pass3 收边与调色（最外 1px 压暗 + 抖色；平面圆，无玻璃高光）
```

### 5.2 关键参数

| 项 | 值 | 说明 |
|---|---|---|
| 渲染分辨率 | 逻辑 300px，物理按 `scale_factor` 放大（上限 2x） | 超过 2x 用 1.5x 上采样，避免 4K 屏浪费 |
| 帧率 | 30 / 15 / 0 | 正常 / 电池·低电量 / 遮挡·锁屏 |
| 粒子上限 | 雨 512、雪 256、雾 32 | 目标：用实例化；当前 P0 为 shader 内 hash 点 |
| uniform | 128 B 对齐 16 | 一次 `write_buffer`；当前 `[f32; 32]` |
| 抗锯齿 | FXAA（半分辨率后处理） | 目标；当前 P0 未启用 |

### 5.3 上屏抽象

```rust
pub enum RenderTarget {
    MetalLayer(*mut std::ffi::c_void), // macOS/iOS：wgpu surface 直接 present
    Offscreen { width: u32, height: u32 }, // Windows：渲染后 readback
}
```

Offscreen 路径每帧 `map_async` → `Vec<u8>`（240×240 ≈ 230KB），供壳 `UpdateLayeredWindow`。30fps 约 7MB/s，可接受；若 M3 实测 CPU 超预算，降级为 15fps + 插值补帧（图像位移）。

### 5.4 省电梯度（按优先级依次触底）

1. 粒子减半 → 2. 帧率 15 → 3. 关闭雨雪/雾 pass → 4. 冻结为静态帧（仅天气变化时重渲一次）→ 5. 完全停渲（窗口完全遮挡 / 锁屏 / 睡眠）

---

## 6. 环境（`da-env`）

### 6.1 调度

| 任务 | 周期 | 失败退避 |
|---|---|---|
| 天气拉取 | 15 min（可用时） | 30s → 2min → 10min，连续 3 次进静默 |
| 太阳位置 | 1 min（本地计算，无网络） | — |
| 系统状态 | 30 s | — |
| 空闲判定 | 10 s | — |

### 6.2 WMO 天气码 → 参数

| 码 | 天气 | precip | kind | cloud |
|---|---|---|---|---|
| 0–1 | 晴 | 0 | None | 0–0.1 |
| 2–3 | 多云/阴 | 0 | None | 0.4–0.9 |
| 45,48 | 雾 | 0 | None | 1.0（humidity→1） |
| 51–57 | 毛毛雨 | 0.15–0.4 | Rain | 0.8 |
| 61–67 | 雨 | 0.4–0.9 | Rain | 0.9 |
| 71–77 | 雪 | 0.3–0.9 | Snow | 0.9 |
| 80–82 | 阵雨 | 0.5–1.0 | Rain | 0.7 |
| 95–99 | 雷雨 | 0.8–1.0 | Thunder | 1.0 |

未知码一律按"多云"处理并记一条 warn，不报错。

### 6.3 插值

所有外观参数走同一条平滑器，避免"瞬移"：

```rust
fn smooth(cur: f32, target: f32, dt: f32, tau: f32) -> f32 {
    cur + (target - cur) * (1.0 - (-dt / tau).exp())
}
// tau：天气 25s，色温 8s，粒子密度 12s
```

`daylight` 不由插值得到，而由太阳高度角直接计算（连续量，天然平滑）：

```
alt = asin(sin φ sin δ + cos φ cos δ cos H)
daylight = smoothstep(-6°, +12°, alt)        // 民用晨昏蒙影区间
```

太阳位置走 NOAA 低阶公式（赤纬 `δ` + 时差 + 真太阳时 → 时角 `H`），
误差约 1′；月亮用"平黄经 + 中心差 + 黄赤交角"的低阶理论，误差约 1°。
两者都在 `da-env/src/solar.rs`，纯本地计算、不联网、可单测（春分正午、东京夏至正午、
东京日出日落方位等 6 条用例）。

观测点 `Geo` 的取法（`Geo::detect`）：

| 优先级 | 来源 | 用途 |
|---|---|---|
| 1 | `DA_LAT` / `DA_LON` | 调试、单测、截图 |
| 2 | `/etc/localtime` 时区名 → 内置城市表 | 正式默认（同城内误差可忽略） |
| 3 | UTC 偏移推经度（15°/h）、纬度 35° | 兜底 |

因此**同一时区内**日出日落可能差 ±1 小时；精确到城市是 P1 设置页（选城市）或定位授权后的事，
v1 不做定位权限。

#### 6.3.1 光照怎么进画面

| 量 | 来源 | 表现 |
|---|---|---|
| 太阳高度角 | 天文计算 | 日盘升降；低于 -1° 不出盘 |
| 太阳方位角 | 天文计算 | 日盘左右移动；地平暖光只出现在太阳那一侧 |
| 月亮高度/方位 | 低阶月亮理论 | 只有升到地平线之上才出月盘 |
| 晨昏权重 | `exp(-(alt/9°)²)` | 天空底部染橙、顶部染紫；云的受光变暖 |
| 夜间权重 | `1 - smoothstep(10°, 55°, alt)` | 星空出现；水面压暗 |

盆景朝南：方位角 180°（正南）= 画面中心，东（90°）在左、西（270°）在右，
所以早上的太阳在左边、傍晚在右边 —— 与真实朝向一致，也让"这台机器现在几点"一眼能看出来。

#### 6.3.2 景色与构图（六种小世界）

外形是**平面圆**（不是玻璃球）：圆内一律平涂，只在最外 1px 用 `discEdge` 轻微压暗收边；
不画体积明暗、暗内圈、左上柔光、月牙反光、尖高光 —— 这套"玻璃球"在 2026-11-28 被整体删掉，
因为它会把太阳读成一颗反光斑，而且中心-边缘的渐变一眼就是 3D 球。
收边之上再压一圈**中性描边**：`rr = sqrt(r2)`，`edgeLine = 1 - smoothstep(0.002, 0.006, |rr - 0.991|)`，
往 `vec3(0.38,0.39,0.42)` 混 38% —— 灰度居中，深壁纸上呈柔亮边、浅壁纸上呈柔暗边，两种底色都咬得住，不像白/黑描边那样像贴纸。
太阳/月亮也改成**屏幕空间画圆盘**（`length(q - sunDir.xy) < R`）：直接 `dot(n, sunDir)` 在球顶会被投影压成横椭圆，仍然像光斑。

圆里不是一张壁纸，而是六个可切换的"盆景"，同一套日月/云/雨雪全复用：

| id | 景色 | 地表 | 标志物 |
|---|---|---|---|
| 0 | 山地湖（默认） | 三层山 + 湖面 | 岸边针叶树 |
| 1 | 沙漠（中景阴阳面 + 前景大沙丘） | 三层沙丘 + 地平线一层热霾（不放远景方块） | 枯树 / 岩石 / 仙人掌；风纹沿 30° 风向：域扭曲 + 密度调制 + 局部抖动 + 低频补丁（成片有纹、成片被风抹平），剖面非对称（细亮脊 + 宽暗背风坡） |
| 2 | 海洋 | 开阔海面 + 长浪 + 太阳反光带 | 无明显前景 |
| 3 | 小岛（low-poly flat shading 热带，2026-11-30 低多边形重绘） | 平缓平台地（暖黄沙带 + 鲜绿草台，沙地竖向分块）+ 薄荷浅蓝无云天空 + 纯色绿松石海面（水平正弦白线 / 贴岛白沫） | 棕色五边形岩石 9 块（左中右三主石高立 + 六小石，三档分面纯色假 3D）· 两段折线弯干棕榈 4 绿 1 金（7 片细尖叶放射、叶分深浅两档纯色）· 硬边草丛 · 海鸟 |
| 4 | 乡村（田埂 + 小路 + 两间小屋） | 远山 + 草丘 + 田埂 | 小房子（夜里暖窗）、两棵树 |
| 5 | 城市（三层纵深） | 远景剪影（往天空色淡出）+ 中景色块楼 + 近景两栋 | 中景窗格与楼顶水箱；近景雨棚/霓虹竖牌/屋顶天线；湿街面 + 人行道铺砖 |

构图统一按"三带"切：**上三分之一只有天空与云，中间是剪影与地平线，下三分之一是地或水**
（`horizonY ≈ -0.34`，换算到球面就是下三分之一的上沿）。

视觉高度按**当天最大高度角归一化**：`altRel = alt / noonAlt`，`altVis = clamp(altRel*1.02, -0.12, 1.02 rad)`。
所以赤道正午和冬季正午都会落到球顶附近（sin≈0.85），日出/日落贴地平线，方位照真实走（东左西右）。
`noonAlt` 由 `solar::sun_max_altitude()` 扫当天 2 分钟步长取最大值，geo 变化时重算，经 uniform `[27]` 传给 shader。
（试过 `alt*0.42` 压扁：太阳常年挂中间、正午不到顶；也试过直接 `alt*0.95`：冬季正午只到半空 —— 都被弃用。）

#### 6.3.2.1 小岛的 low-poly flat shading 做法（2026-11-30 低多边形重绘）

小岛单独走一套美术语言，其它五景不变。定位是 **2D 低多边形几何 / flat shading（WGSL shader 风）**：形状全部由锐利多边形构成，靠"分面赋不同纯色"模拟假 3D 体积，**不做 dot product 真实光照、不画投影、不用材质贴图、物体内不叠渐变**；边缘靠 SDF 距离上的 `smoothstep` 抗锯齿，干净硬边。

- **数量对齐参考图**：棕榈 5 棵（4 绿 1 金：左矮、左后高弯、中、中前小、右金）；岩石 9 块（左 / 中 / 右三块高立主石 + 六块扁小石）。
- `ngonSd()`：正多边形距离（统一半径 r，角度折到 `[-π/n, π/n]` 投到最近边法向），岩石用 5 / 6 边纯多边形，不再用椭圆拉伸 SDF。
- `frondFacet()`：一片细尖披针形叶，包络 `w = wid·sin(π·k)^0.35`（根窄、中段略宽、叶尖收尖）；中心线 `vc = -droop·k²` 下垂弯折，外层平展 / 下垂叶 `droop` 更大；返回叶遮罩 + 叶轴上侧占比，供分两档纯色。
- `palmFacet()`：两段直折线树干（下粗 0.028 / 上细 0.017），7 片细尖叶放射（上斜 / 平展 / 下垂分层）；叶分深绿 / 亮绿（金叶深黄 / 亮黄）两档纯色面，树干纯棕折线。
- 岛体：上平下弧的低多边形平台地（`isleW=0.60`，上半平拱 `ryTop=0.070`、下半前缘弧 `ryBot=0.150`），整体向下移岛高约 1/3；轮廓 SDF 叠加极高频 `vnoise` 扰动，边缘略微不平整。前滩暖黄沙带 + 靠后鲜绿草台；沙地竖向四列低多边形分块（相邻列一档略深黄，整片沙同一套色、无水平断色带）。沙滩近景低滩前缘可低于海平面视觉线，但仍是海面之上的沙质感（暖黄，不泛青、不画水下透光）；草台与草丛只画在岛上部。
- 岩石：9 块纯多边形（`ngonSd` 五 / 六边形，无椭圆拉伸）；跟踪最近一块取局部坐标，用一条半平面相交切出亮面 / 暗面两档固定纯色（亮面 `vec3(0.80,0.50,0.40)`、暗面 `vec3(0.60,0.30,0.30)`），分面是平面配色不是光照点积；主石体量更大，小石扁小；绘制在草丛之后，石块压在草沙面上，位置均落在岛宽以内。
- 水面：纯色绿松石，3 条水平微弯正弦白线（`sin` 断续分段）+ 岛脚浅亮青带 + 贴岛白沫；去掉远近渐变、色带抖动、太阳亮带和前景细碎波纹。
- 天空：薄荷浅蓝平涂，**不画白云**；保留几只海鸟。
- 小岛场景隐藏太阳 / 月亮圆盘、光晕与星空（`tropical` 因子乘进对应遮罩），不出现真实光照元素。

切换入口：球内左右两颗圆润的白色箭头（`chevronMask` 直接画在 shader 里，胶囊笔画、带圆角），
平时 alpha=0.06 几乎看不见，指针进到球内抬到 0.32，指到箭头抬到 0.70（`da_shell_set_hover`，abi=5）；
点击热区在 Swift 侧按同一组归一化坐标算（`|q.y| < 0.30` 且 `|q.x| > 0.60`），
另有设置面板「场景更换」横划图标选择器与 `DA_SCENE` 调试钩子；选择存 `da.sceneIndex`。右键菜单不再放切景按钮。

![六种景色](shells/macos/docs/scenes.png)

##### 6.3.2.1 设置页：选城市 / 手动锁时间

"天色跟随电脑时间"有两个天然缺口：**时区不等于城市**（同一 TZ 内日出可差 ±1h），
以及**用户想看别的时刻**（调样式、拍截图、单纯喜欢黄昏）。设置页只补这两件事，不引入联网与定位。

| 控件 | 行为 | 落到 core |
|---|---|---|
| 城市下拉 | 第一项是"自动（按系统时区推断）"，其后是 `da-env::cities` 的 34 座城市 | `da_shell_set_geo_auto()` / `da_shell_set_geo(lat, lon)` |
| 经纬度回显 | 等宽数字，`31.23°N 121.47°E` | 读 `da_shell_geo_lat/lon` |
| 固定时间 | 复选框 + 0–24h 滑杆（连续、25 刻度） | `da_shell_set_hour(hour)`；`-1` = 跟随真实时间 |
| 快捷时刻 | 日出 / 上午 / 正午 / 日落 / 夜 | 日出日落由 `da-env::solar::sun_times` 扫当天算出，不是写死常量 |
| 状态行 | `17:57 夜 · 太阳 -13.8° · 方位 253° · 昼 0.00`，1s 刷新 | 读 `da_shell_sun_alt/sun_az/daylight` |

三条设计约束：

1. **单一真相源**。城市表、日月轨迹、日出日落全在 Rust（`da-env`），经 C ABI 暴露；
   Swift 不复制一份表格，Windows/iOS 壳将来直接复用同一组函数。
2. **面板不改全局时钟**。锁时间只钉住"画面里的那一刻"，系统时间、其他 App 一概不动；
   它本质是 `EnvService.fixed_hour` 的一个视图。
3. **壳仍然不写业务逻辑**。面板只做控件、UserDefaults 持久化、把选择推给 core 三件事。

界面（`shells/macos/Sources/Settings.swift`，`NSPanel` + `.utilityWindow`）：

![设置面板](shells/macos/docs/settings-panel.png)

accessory 策略下窗口不会自动获得焦点，`show()` 里必须 `NSApp.activate(ignoringOtherApps: true)`；
面板贴球下方弹出并夹在当前屏 `visibleFrame` 内，球被拖走后再开会跟着走。

### 6.4 离线回退

`stale = true` 时：沿用上次 `EnvironmentState`，只重算 `daylight`；UI 上不做任何报错提示（用户不该为天气 API 挂掉买单）。

---

## 7. 音频（`da-audio`）

### 7.1 图结构

```
endpoint ──▶ 主混音节点 ──▶ 限幅 ──▶ 设备
               ▲      ▲      ▲
        bus A ─┘      │      └─ bus C（用户音乐）
        bus B ────────┘
```

- bus A：环境床，最多 3 层同时存活（交叉淡化用双实例：A1 淡出 / A2 淡入）。
- bus B：气氛和声，`ma_sound` 单实例循环 + 音符事件调度。
- bus C：本地曲库 / Jamendo 流（Jamendo 走独立解码线程，先落内存环形缓冲）。
- 限幅：`tanh` 软限幅，阈值 0.9，防止三总线叠加削波。

### 7.2 增益规则

| 场景 | A | B | C |
|---|---|---|---|
| 仅环境 | 1.0 | 0.7 | 0 |
| 用户播放 | 0.25（duck） | 0.3 | 1.0 |
| 空闲 >10min | 1.0（60s 渐入） | 0.8 | 保持 |
| 首次启动 | 0（默认静音） | 0 | 0 |

duck 包络：attack 150ms、release 1200ms，线性幅度（不用等功率，避免听感"抽气"）。

### 7.3 素材与清单

```
assets/
├─ amb/{rain|snow|clear|night}_{bed|cue}_{01..03}.wav   3–8s，首尾等响，可无缝循环
├─ music/{ambient|nocturne}_{pad|bell}_{01..04}.wav     单音素材
└─ manifest.json  [{id, layer, loop_start, loop_end, lufs, tags}]
```

构建期由 `tools/gen_assets.py` 调 `ours/demo-ambience` 与 `ours/python/bgm` 生成，`manifest.json` 里记录 LUFS，运行时按 LUFS 归一化增益（避免某层特别响）。

### 7.4 Jamendo（仅 macOS）

| 项 | 设计 |
|---|---|
| 认证 | `client_id` 由 `DA_JAMENDO_CLIENT_ID` / `JAMENDO_CLIENT_ID` 注入，读不到时回落到 `~/Library/Application Support/DesktopAssistant/jamendo_client_id`；无需 OAuth（公开 API），不内置凭证 |
| 拉取 | 未认证应用的 `tracks` 检索索引（order/tags/search/featured）会静默返回空集，故走 `playlists?namesearch=` → `playlists/tracks?id=`；关键词池 17 个：ambient / chillout / relaxation / lounge / soundtrack / piano / nature / meditation / lofi / classical / acoustic / jazz / downtempo / bossa / sleep / newage / guitar（均已实测能展开出曲目），取曲目时按「WMO 天气码 + 本地时段」各选 5 个（雨雷→ambient·meditation·piano·lofi，雪→piano·classical·ambient·newage，雾→ambient·meditation·nature·newage·downtempo，阴→lounge·chillout·lofi·acoustic·guitar；晴再分时段：清晨 nature·acoustic·guitar，白天 piano·lofi·lounge·bossa，傍晚 lounge·jazz·bossa·downtempo·guitar，夜间 meditation·ambient·lofi·newage·sleep）。每批取 10 个歌单、每词 2 个，`page` 轮转起点，保证不同批次覆盖不同词。天气码由壳刷新天气时经 `da_music_set_weather_code` 推进 core，小时由 core 读本地时钟；查询词与 offset 每次刷新轮换，本地去重 + 随机洗牌后取 50 首；歌单链路全空时退回不带检索参数的 `tracks` 基础分页。**调用节奏**：仅在内存曲目单为空时拉一次（冷启动/切氛围 reload），切歌与暂停不触发 API；一批约 15 次请求（5 次歌单检索 + ≤10 次展开，兜底再 +1）。结果按「关键词组」落盘 `~/Library/Application Support/DesktopAssistant/jamendo_station.json`，6 小时 TTL、跨启动复用（命中 0 次 API），失败时退回同组旧缓存；检索游标也随缓存持久化，只在真正走网络时推进 |
| 播放 | 流式下载 → 8s PCM 环形缓冲（攒够 5s 开播）→ bus C |
| 缓存 | 已播放曲目前 2MB 落 `cache/jamendo/`，下次秒开 |
| 署名 | UI 常驻 "艺术家 · 曲名 · CC 协议"，并从 `license_ccurl` / `shareurl` 原样展示 |
| 球面展示 | 音乐可见（loading/playing/paused）时，球面上方出现一行「曲名 + ⏮ ⏯ ⏭」，只有三个按钮吃点击（其余区域仍穿透给拖拽/点球弹菜单）；天气两行整体下移 18pt 让位 |
| 音频联动 | 播放真正开始的那一下把背景音效推到 0（一次性边沿触发，暂停/续播不反向恢复）；用户之后自己调高音量或取消静音就保持打开，不再被音乐关闭 |
| 播放氛围 | 菜单「播放氛围」= 自动（跟随天气/时段）/ 专注 / 放松 / 入睡，持久化 `daMusicMood`；非自动档经 `da_music_set_mood` 推给 core、盖过天气与时段（专注 piano·classical·lofi·ambient·downtempo，放松 lounge·chillout·acoustic·bossa·guitar，入睡 sleep·meditation·ambient·newage·piano）；切换时丢弃旧曲目单重拉一批（暂停时只换列表、保持暂停）；暂停是显式播放意图：后台加载线程只在 `intent=true` 时才把状态推到 Playing，暂停期间缓冲就绪或曲末完成都不会自动恢复 |
| 失败 | 404/解码失败 → 跳过该曲并记 warn，连续 3 次 → 显示错误文案；限流或无凭证直接提示对应错误 |

---

## 8. 网络（`da-net`）

### 8.0 链路选型（2026-12-07 定稿）

| 问题 | 结论 |
|---|---|
| 数据通道 | **TCP over 局域网为主**；跨平台主路径不做 Wi-Fi Direct（macOS/iOS 无公开 API）。Windows↔Windows、Windows↔Android 作为**可选 P2P 兜底**（P5 后，能力探测通过才显示） |
| 发现通道 | **UDP 三路广播为主**；BLE 仅作"邻近配对 / 交换热点凭证"的可选带外通道，不做主发现 |
| 无路由器（路由器坏了） | Apple↔Apple 用 MultipeerConnectivity；Windows/Android 生态内可走 Wi-Fi Direct；跨生态或 P2P 不可用则**一台开热点、另一台连入**，复用现有协议 |
| 手机走 5G | **不承诺直传**：CGNAT + 无常驻信令/中继，成功率不可控；引导"开热点"转局域网 |
| 协议影响 | **零改动**：帧格式、Noise、分块、校验全部复用；新增 `LinkKind` 枚举、`PeerInfo.source` 与可插拔 Discovery 后端（§8.8） |

完整依据、实测区间与待验证清单见 [`docs/文件互传-传输链路选型调研.md`](docs/文件互传-传输链路选型调研.md)。

### 8.1 发现

- UDP，默认端口 **47200**（发现）+ 每进程随机高位端口（TCP）。
- 三路并发发送：`255.255.255.255`、每接口定向广播、组播 `239.255.72.0`（TTL=1），每 3s 一次；网卡枚举用 `getifaddrs`/`GetAdaptersAddresses`，**跳过 loopback / utun / docker / vEthernet**。
- 报文（≤512B，单包）：

```json
{"v":2,"id":"<hex16>","name":"Rongweiwei 的 Mac","plat":"macos",
 "port":51234,"fp":"<hex32>",
 "caps":["file","image","voice","text","note","mpc","wifidirect","hotspot"]}
```

- `caps` 同时表达**载荷能力**与**连接方式能力**（`mpc` / `wifidirect` / `hotspot` / 可选 `ble`）；只增不改，旧端忽略未知项，缺失即视为不支持。
- `plat` 只允许 `macos` / `windows` / `ios` / `android`；未知值按 `unknown` 处理，推荐走跨生态路径。

- 接收端：**用数据报源地址**回连，不用 payload 里的 IP；按 `id` 去重，多网卡存多个 endpoint；`last_seen` 超 10s 标记离线（不立刻移除，UI 灰显 5 分钟）。
- `name` 明文可被伪造，UI 对未配对的设备名加"未验证"标记。

### 8.2 握手（Noise IK）

```
C --e,es,s,ss--> S            # 携带 C 静态公钥，S 无需先验即可验证
S --e,ee,se,m1--> C
C --m2--> S                   # 双方确认
SAS = (sha256(transcript) % 1e6) 6 位十进制，双方显示，用户比对
```

- 协议套件：`Noise_IK_25519_ChaChaPoly_BLAKE2s`（`snow` crate）。
- 已配对（`trusted`）：跳过 SAS，直接建连；首次：确认后把对方静态公钥写进信任库。
- 握手超时 5s，失败即断，不留半开连接。

### 8.3 传输帧

```
长度前缀帧：u32 len | u8 type | body

type 0x01  HELLO   {envelope, want_offset}          → 接收端回 RESPONSE
type 0x02  RESPONSE{accept:bool, offset:u64, reason?}
type 0x03  CHUNK   {seq:u32} + 256KB 原始字节       （body 内不重复 JSON）
type 0x04  ACK     {ack_bytes:u64}                  （累计确认，窗口 16 块 = 4MB）
type 0x05  PING / 0x06 PONG
type 0x07  BYE     {ok:bool, sha256_ok:bool}
```

> iOS 离线补发所需的 `RESUME` 帧尚未纳入 0x01–0x07；在 P6 前必须补齐帧类型与投递箱持久化设计，否则“9.3 iOS”与“11. 持久化”描述的流程无法落地。

- 发送端按窗口发 CHUNK，收到 ACK 才推进窗口；`ack_bytes` 同时是**续传的 offset 依据**。
- 接收端边收边写 `.part` 临时文件，完成后校验 sha256 → 原子重命名 → 回 `BYE{ok}`。
- 断线重连后从 `ack_bytes` 续传；连续 3 次重连失败 → 任务失败并保留 `.part`（手动重试可续）。
- 单连接同一时刻只跑一个传输任务（v1 不做多路复用），避免队头阻塞难以调试。

### 8.4 手动配对

- 设备列表为空或广播无响应时，展示"手动连接"：输入 `192.168.x.x:51234` 或扫二维码（二维码内容 `da://<ip>:<port>#<fp>`）。
- 手动连接同样走 Noise IK + SAS，只是跳过发现——**安全模型不变**。

### 8.5 错误码

| 码 | 含义 | 壳的动作 |
|---|---|---|
| E1001 | 本地网络未授权 | 跳系统设置 + 文案 |
| E1002 | 广播无响应（疑似 AP 隔离） | 显示"手动连接"入口 |
| E2001 | 指纹不匹配 | 断开 + 提示"设备可能被冒充" |
| E2002 | SAS 比对失败 | 断开，不写信任库 |
| E3001 | 磁盘无权限/空间不足 | 提示改落盘目录 |
| E3002 | 校验不一致 | 从头重传一次，再失败报错 |
| E3003 | 连接被防火墙阻断 | Windows：给出放行步骤 |

### 8.6 无路由器模式（手机之间 / 热点组网）

路由器故障、没有可用 Wi-Fi 时，按"自建局域网"处理，而不是走蜂窝：

1. **触发**：无默认路由、设备列表持续为空，或用户手选「直连模式」。
2. **选通道**：按 §8.8 推荐。Apple↔Apple 优先 MultipeerConnectivity；Windows/Android 内部优先 Wi-Fi Direct；跨生态或 P2P 建链失败再走热点（步骤 3–5）。
3. **热点组网**：A 设备开热点（SSID/密码随机生成），经 BLE 把 `SSID + 密码 + 设备指纹` 传给 B；B 自动连入。BLE 只传几十字节凭证，失败回落为手输。
4. **传输**：两台设备回到同一子网，**UDP 发现 + Noise + 分块传输原样复用**，不改协议。
5. **iOS↔iOS 兜底**：iOS 个人热点在无蜂窝服务时可能无法启用；此时切 MultipeerConnectivity（点对点 Wi-Fi + 蓝牙，无需路由器/互联网）。它仅作独立后端，不进入跨平台主路径。
6. **Wi-Fi Aware**：吞吐接近直连、可与 Android 互通，但依赖新系统与硬件覆盖，列为预研，不进 v1。

`da-net` 对外增加 `LinkKind`（`Lan` / `Mpc` / `WifiDirect` / `Hotspot` / `Manual`）与可插拔 Discovery 后端（UDP 默认、BLE 可选）；`PeerInfo` 增加 `source` 字段供 UI 标注来源。完整推荐逻辑见 §8.8。

### 8.7 明确不做

- **跨平台 Wi-Fi Direct**：macOS/iOS 无公开 API，不能作为三端通用方案；仅 Windows↔Windows、Windows↔Android 作为可选后端（P5 后，feature flag，能力探测通过才显示），不进 macOS 首发范围。
- **5G 直传作为产品功能**：CGNAT 与对称 NAT 下成功率不可控；需要信令与 TURN 中继，属独立产品线。
- **BLE 作为数据通道**：1–2 MB/s，只做信令与凭证交换。
- **mDNS 作为唯一发现方式**：Windows 覆盖不可控，只做可选补充。
- **MultipeerConnectivity 作为主路径**：仅 Apple 设备，双轨协议维护成本高；只在 Apple↔Apple 无路由器时兜底。

### 8.8 设备列表与连接方式推荐

**原则**：发现阶段就把 `name / platform / caps / source` 写入本地列表；用户选定发送对象后，App 依据「本机能力 + 对方平台 + 对方能力位 + 网络位置」直接给出默认通道与操作步骤，不再二次询问设备类型。

#### 8.8.1 设备来源

| `source` | 产生时机 | 列表表现 | 连接前提 |
|---|---|---|---|
| `Udp` | 同一子网广播/组播发现 | 在线，正常显示 | 同子网且单播可达 |
| `Ble` | BLE 带外发现（可选） | 在线，标「附近」 | 蓝牙可用，且后续能建立 IP 链路 |
| `Cached` | 上次见过/已配对，从 `peers.json` 读出 | 离线，显示「上次在线 x 前」 | 需重新发现或走 P2P 通道 |
| `Manual` | 用户新建直连时手输/扫码 | 标「手动」 | 地址与端口由用户提供 |

- 同一 `device_id` 多来源合并为一条：优先 `Udp` endpoint，其余标「可能不通」。
- `Cached` 的 `endpoints` 可能因 DHCP 失效，**不得直接信任旧 IP**；先尝试重新发现，失败再走推荐通道。
- `Manual` 只本地记忆，不写信任库；设备类型由用户选择，可能记错。

#### 8.8.2 能力位（`Caps` 扩展）

| 位 | wire | 含义 |
|---|---|---|
| `MPC` | `"mpc"` | 支持 Apple MultipeerConnectivity（仅 Apple↔Apple 有意义） |
| `WIFI_DIRECT` | `"wifidirect"` | 支持 Wi-Fi Direct（Windows / Android） |
| `HOTSPOT` | `"hotspot"` | 支持程序内或引导式热点组网 |
| `BLE` | `"ble"` | 支持 BLE 带外交换地址/凭证（可选） |

- 只增不改：旧端忽略未知能力；**能力缺失一律视为不支持**，推荐自动降级。
- 能力来自「App 版本 + 本机硬件」；本机不具备的（如无 Wi-Fi 适配器）不展示对应选项。

#### 8.8.3 推荐函数

```rust
pub enum LinkKind { Lan, Mpc, WifiDirect, Hotspot, Manual }

pub struct LinkPlan {
    pub kind: LinkKind,
    pub host: Option<[u8; 16]>,   // 热点 / GO 由哪台设备发起
    pub fallback: Vec<LinkKind>,  // 失败后的尝试顺序
}

pub fn recommend(
    local: &LocalCapabilities,   // 本机平台、适配器能力、能否开热点、是否有蜂窝
    peer: &PeerInfo,
    same_subnet: bool,
) -> LinkPlan;
```

判定顺序（first match wins）：

1. `same_subnet && peer_reachable` → `Lan`（UDP 发现 + TCP），优先级最高。
2. Apple ↔ Apple 且双方 `MPC` → `Mpc`（接收方广告，发送方连接）。
3. `{Windows, Android}` 组合且双方 `WIFI_DIRECT` 且本机适配器支持 → `WifiDirect`（接收方当 GO，固定 IP 段与端口，绕过服务发现）。
4. 其余（跨生态、能力缺失、`Unknown` 平台、P2P 建链失败）→ `Hotspot`。
5. `fallback` 末尾始终带 `Hotspot`；`Manual`（二维码 / 手输 IP）作为 `Lan` 的备选插入，不单独作为默认。

默认通道矩阵（同一子网可达时一律先走 `Lan`，高于本表）：

| 本机 \ 对方 | Apple | Windows | Android |
|---|---|---|---|
| **Apple** | `Mpc` | `Hotspot` | `Hotspot` |
| **Windows** | `Hotspot` | `WifiDirect` | `WifiDirect` |
| **Android** | `Hotspot` | `WifiDirect` | `WifiDirect` |

热点发起方按 `Android > Windows > iOS（有蜂窝）> macOS` 选择双方都支持的第一顺位；UI 只显示「在哪台设备上点什么」。

- 推荐只决定默认按钮；用户可展开「换一种方式」，10s 无进展自动提示下一档。
- 同一子网但广播被吞：`Lan` 计划附带 `Manual` 备选（二维码优先，BLE 辅助传地址），**不直接跳热点**。
- 用户手动选择设备类型仅用于 `Manual` 新建；已发现的设备以 `PeerInfo.platform` 为准，用户可覆盖但会提示「以实际连接结果为准」。

#### 8.8.4 列表交互

- 在线设备（`Udp` / `Ble`）优先展示；离线/缓存设备灰显但可选，选中后先尝试恢复连接。
- 未配对设备名统一标「未验证」；重名设备用 `platform + 指纹短码` 区分。
- 列表为空时给三个入口：重新扫描、手动连接（二维码 / IP）、直连模式（§8.6）。
- 设备类型不在列表里解析名称得到，**只读 `platform` 字段**；名称可能被用户改成任意文本。

#### 8.8.5 安全边界

- 任何通道只解决「连得上」；首次连接必须 SAS / 4 位码比对，`trusted` 才免确认。
- `name` / `platform` / `caps` 均可伪造：不得据此自动接收或跳过配对。
- 未知平台一律按跨生态推荐热点，避免误判为 Apple 设备而弹出 MPC。
- `Cached` / `Manual` 设备的身份未经本次会话验证，传输前仍需 SAS；指纹变化即 `E2001`。

### 8.9 产品能力落地：状态、队列、通知、口令（2026-12-07）

本节记录第一版可运行实现（`da-net` + `da-app` + `da-ffi` + macOS 壳）的实际口径；与 §8.2 的 Noise IK 相比，v1 先用「4 位连接口令 + TCP 明文」打通端到端，Noise 作为 v2 在 `Transport` 层替换，不改上层状态机与 UI。

#### 8.9.1 设备与在线状态

发现包 `DiscoveryPacket`（UDP 47200，JSON，明文）：

```json
{"v":2,"id":"<16B hex>","name":"Rong 的 Mac","plat":"macos","port":51234,
 "fp":"<16B hex>","caps":["file","image","voice","text","note"],
 "code":false,"busy":false}
```

- `id` 为设备身份（首次启动生成，持久化到 `~/Library/Application Support/DesktopAssistant/device.json`）。
- `port` 是 TCP 接收端口（临时端口），`fp` 是设备公钥指纹短码（v1 仅展示，不做信任根）。
- `code` 表示「当前是否需要口令」；`busy` 表示正在收发，供发送方提示排队。
- 在线判定：`now - last_seen <= 10s`。列表状态为 `online / offline`；`busy` 单独标记，不改变在线判定。
- 设备列表项包含 `id / name / platform / status / trusted / last_seen / address`。`source` 本期只产生 `Udp`，`Ble / Cached / Manual` 保留字段。

#### 8.9.2 发送状态机

```text
Queued ──connect──> WaitingConnection ──HELLO accepted──> Sending ──BYE ok──> Received
   │                       │                                  │
   └────────cancel─────────┴────────error/口令错──────────────┴──> Failed / Canceled
接收方向：Receiving ──sha256 匹配──> Received
```

- 对外只暴露用户可理解的四个态：`未连接`（Queued/WaitingConnection）、`发送中`（Sending/Receiving）、`已接收`（Received）、`失败`（Failed/Canceled 附原因）。
- 进度为 `transferred / size`；接收端按实际落盘字节更新。
- `Received` 必须同时满足「字节完整 + SHA-256 与 `Envelope.sha256` 一致」；不满足标 `Failed`，保留 `.part` 供重试。

#### 8.9.3 帧与断点

v1 帧格式：`u32(BE) body_len | u8 type | body`，单帧 body 上限 1 MiB，`CHUNK` 载荷 256 KiB（与 §8.3 一致）。类型：

| 值 | 名称 | body |
|---|---|---|
| 0x10 | `HELLO` | JSON：`envelope / want_offset / code / from_id / from_name` |
| 0x11 | `ACCEPT` | JSON：`accept / offset / reason` |
| 0x12 | `CHUNK` | `u32 seq + bytes` |
| 0x13 | `ACK` | JSON：`bytes`（累计已收） |
| 0x14 | `BYE` | JSON：`ok / sha256_ok` |
| 0x15 | `ERROR` | JSON：`code / message` |

- 发送端按 16 帧窗口推送，每 4 帧读一次 `ACK`；接收端逐帧落盘并回 `ACK`。
- `HELLO.want_offset` 字段预留给 v2；v1 发送端固定 0，接收端清空旧 `.part` 后从头写，不做续传。
- 文件名在接收端做净化：去路径分隔符、控制字符、`..`，重名自动加 ` (1)`。

#### 8.9.4 待发队列

- 队列是 `Vec<TransferJob>`（发送 + 接收共用一个列表），按 `created_at` 排序；同一时刻每个对端只跑一个发送任务，其余保持 `Queued`。
- `TransferJob` 字段：`id / peer_id / peer_name / direction / state / file_name / size / transferred / sha256_ok / error / note / save_path / kind / text / created_at / updated_at`；`kind=text` 时 `text` 为正文、`size=0`、不落盘。
- 队列只存内存，进程退出即清空；「历史记录」持久化留到 v2（避免半成品状态污染）。
- `clear_finished` 只删除 `Received / Failed / Canceled`，不动进行中任务。

#### 8.9.5 收发通知

- 状态变化时写 `NotifyItem { seq, kind, title, body, at }`，环形保留最近 32 条。
- 壳轮询快照，按 `seq` 增量弹 macOS 通知：收到文件、发送完成、发送失败、设备上线（同一设备 5 分钟内只提示一次）。
- 通知不阻塞传输；壳未运行时事件自然丢弃，不影响任务状态。

#### 8.9.6 设备连接口令

- 每台设备有一个 4 位数字口令，首次启动随机生成并保存到状态目录 `code.txt`，重启不变；可在页面「刷新口令」，刷新后立即落盘。
- 发送方在发送前输入对方屏幕上显示的口令；`HELLO.code` 不匹配直接 `ACCEPT{accept:false, reason:"bad_code"}`，任务 `Failed`，对端提示「口令错误」。
- 口令是 v1 的唯一身份闸门；同一局域网内可见发现包，因此**口令必须口头/当面对齐**，不要发在群里。v2 用 Noise IK + SAS 替代，口令只作为弱化场景的降级。
- 连续 5 次错误后该来源 IP 冷却 60s（内存计数），防在线爆破。

#### 8.9.7 FFI 与 UI 契约

FFI 统一用 JSON 快照，避免为每个字段加 C 结构体：

```c
int32_t da_transfer_start(DaShell*);                 // 幂等启动发现 + 监听
int32_t da_transfer_snapshot(DaShell*, char* out, size_t cap); // UTF-8 JSON
int32_t da_transfer_send(DaShell*, const char* peer_id_hex, const char* path,
                         const char* code, const char* note);
int32_t da_transfer_send_text(DaShell*, const char* peer_id_hex, const char* text,
                              const char* code, const char* note);
int32_t da_transfer_refresh_code(DaShell*);
int32_t da_transfer_cancel(DaShell*, const char* job_id_hex);
int32_t da_transfer_clear_finished(DaShell*);
int32_t da_transfer_set_receive_dir(DaShell*, const char* path);
```

iOS 不做渲染，不能创建 `DaShell`，因此另有一组只持有 `da_app::Core` 的会话句柄（ABI v11）：

```c
typedef struct DaTransferSession DaTransferSession;
DaTransferSession* da_transfer_session_new(void);
void da_transfer_session_free(DaTransferSession*);
int32_t da_transfer_session_set_name(DaTransferSession*, const char* name);
int32_t da_transfer_session_start(DaTransferSession*);
int32_t da_transfer_session_snapshot(DaTransferSession*, char* out, size_t cap);
int32_t da_transfer_session_send(DaTransferSession*, const char* peer_id_hex,
                                 const char* path, const char* code, const char* note);
int32_t da_transfer_session_send_text(DaTransferSession*, const char* peer_id_hex,
                                      const char* text, const char* code, const char* note);
int32_t da_transfer_session_verify_peer(DaTransferSession*, const char* peer_id_hex,
                                        const char* code, const char* group);
int32_t da_transfer_session_forget_peer(DaTransferSession*, const char* peer_id_hex);
int32_t da_transfer_session_announce(DaTransferSession*);
uint32_t da_transfer_session_refresh_code(DaTransferSession*);
int32_t da_transfer_session_cancel(DaTransferSession*, const char* job_id_hex);
int32_t da_transfer_session_clear_finished(DaTransferSession*);
int32_t da_transfer_session_set_receive_dir(DaTransferSession*, const char* path);
```

两组接口共用同一份快照 schema 与 `da-net` 服务，iOS 与 macOS 的互传行为一致。

快照结构：

```json
{"self_id":"…","self_name":"…","code":"1234","running":true,
 "receive_dir":"…","peers":[PeerView…],"jobs":[TransferJob…],
 "notifications":[NotifyItem…],"event_seq":12}
```

#### 8.9.8 本轮实现边界

- 已落地：UDP 广播/组播发现、在线状态、TCP 分块传输、SHA-256 校验、4 位口令、待发队列、收发通知、纯文本消息、macOS 独立页面。
- 已落地（iOS，2026-12-07）：`DaTransferSession` 无渲染 FFI、SwiftUI「设备 / 收件箱」、口令验证后添加设备（可分组、可删除）、Keychain 记住口令、会话页文件/文本/照片气泡与状态方块、照片编辑与全屏浏览、今日收发汇总、首次启动引导设置、之后可在设置修改的设备名（UserDefaults）、`Documents/Received` 接收目录、`UIFileSharingEnabled` 文件 App 可见。
- 暂未落地：Noise IK（v1 明文 + 口令）、断点续传、队列持久化、BLE/热点/Multicast 辅助发现、Windows/Android 壳、iOS 分享扩展与后台补发。
- 发现端口固定 47200；同一台机器同时跑两个实例会争端口，开发时只跑一个。接收端口是临时端口，由发现包携带。
- 通知依赖 `da_transfer_snapshot` 轮询；面板首次打开后轮询持续运行，关闭面板不影响接收。

macOS 壳新增右键菜单「文件传输…」，打开 IM 形态的 `NSPanel`：

- 左侧会话列表：设备名、在线/传输中/离线状态、最近一条传输预览；选中设备后右侧进入该会话。
- 右侧消息流：文件与纯文本共用一条会话流，发送方靠右、接收方靠左；文件气泡显示文件名、大小、进度、状态与时间，文本气泡按内容撑高、短消息贴合内容宽度。
- 每条消息左侧有一个 8pt 状态小方块：灰=未连接/已取消，橙=发送中/接收中，绿=已送达，红=失败。
- 底部输入区：「选择文件」+ 消息输入框 +「发送」；选中的文件先挂在输入框里，点「发送」时才真正发出，输入框内容作为 `Envelope.note` 随文件走；未选文件时「发送」直接发纯文本消息（`Envelope.kind=text`，文本随信封传，不落盘）。
- 左下角「通用设置」菜单：更改设备名称（本机对外广播名，在口令之上）、本机 4 位口令与刷新、接收文件夹、更改接收文件夹、在访达中打开；macOS 启动即开启互传服务，不依赖打开传输面板。
- 接收文件夹可自定义；`da-app` 会创建目录、写探针校验可写，再持久化到 `~/Library/Application Support/DesktopAssistant/receive_dir.txt`，下次启动沿用。
- 设备离线时「选择文件」与「发送」禁用；首次向某设备发送时弹窗输入对方口令，之后由 iOS 端 Keychain 记住，不再重复输入；对方改口令导致失败时自动重新询问。

---

## 9. 壳体设计

### 9.1 macOS

```swift
let w = NSWindow(contentRect: r, styleMask: .borderless, backing: .buffered, defer: false)
w.level = .floating
w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false
w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
w.ignoresMouseEvents = true   // 由 120ms 轮询 NSEvent.mouseLocation 决定切换
```

| 项 | 实现 |
|---|---|
| 点击穿透 ↔ 交互 | 120ms 轮询指针是否在球包围盒内；进入→`ignoresMouseEvents=false`，离开→`true`；拖拽进行中锁死为可交互 |
| 拖放 | `registerForDraggedTypes([.fileURL, .png, .tiff, .string])`；`.string` 走 text 载荷 |
| 菜单栏 | `NSStatusItem` + `NSMenu`：查看天气、网上邻居、快捷键、截屏/录屏、静音、环境音、音乐、设置、退出（设置在退出之上；**与球完全对等**） |
| 设置面板 | `NSPanel(styleMask: [.titled, .closable, .utilityWindow])`，浮层 + 不随 App 失焦隐藏；时间锁 / 天气云图 / 场景更换横划图标 / 快捷键与重新设置入口 / 开机自启动 / 性能优先，写回 core |
| 开机自启 | 设置面板「通用」里的 `SMAppService.mainApp.register()` |
| 多屏 | `didChangeScreenParameters` 时重建窗口，位置按 display UUID 存取 |
| 权限 | `NSLocalNetworkUsageDescription`（本地网络）、`NSMicrophoneUsageDescription`（语音）、Downloads 首次 TCC |

### 9.2 Windows

| 项 | 实现 |
|---|---|
| 窗口 | `WS_POPUP` + `TOPMOST|TOOLWINDOW|NOACTIVATE|LAYERED`，`UpdateLayeredWindow` 逐像素 alpha |
| 上屏 | `da-world` Offscreen → 读回 BGRA → `UpdateLayeredWindow`（尺寸变化重建 DIB） |
| 命中 | `WM_NCHITTEST`：球内 `HTCLIENT`，球外 `HTTRANSPARENT`；拖拽中整块球体判 `HTCLIENT` |
| 拖放 | `RegisterDragDrop` + 实现 `IDropTarget`（`CF_HDROP` 取路径、`CF_UNICODETEXT` 取文本） |
| 托盘 | `Shell_NotifyIcon` + 右键菜单 |
| 自启 | `HKCU\...\Run`，可被任务管理器禁用，启动时回读校验 |
| 全屏 | `SHQueryUserNotificationState` ∈ {`QUNS_RUNNING_D3D_FULL_SCREEN`, `QUNS_PRESENTATION_MODE`} → 隐藏 |
| DPI | `PerMonitorV2`，`WM_DPICHANGED` 重建渲染目标 |

### 9.3 iOS

| 项 | 实现 |
|---|---|
| 结构 | **已实现**：`TabView` 附近 / 收件箱；点设备以全屏会话页打开；发件箱由会话内消息流承担 |
| 发送 | **已实现**：`fileImporter` 选文件（复制进沙盒临时目录后发送）、文本框发纯文本；相册多选 / 录音 / 剪贴板待补 |
| 分享扩展 | `ShareViewController` 读 `NSExtensionItem` → 写 App Group 暂存；≤5MB 时在扩展内用 `beginBackgroundTask` 直接发完；大文件留在队列，等主 App 下次启动发送（扩展无法可靠拉起主 App） |
| 接收 | **已实现**：前台 TCP 接收，文件落 `Documents/Received`；后台挂起时暂停，`RESUME` 离线补发待补 |
| 存储 | **已实现**：`Documents/Received/`，`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`；收件箱可 QuickLook 预览 |
| 权限 | **已实现**：`NSLocalNetworkUsageDescription` + 空列表提示恢复路径；麦克风权限待语音功能接入 |

---

## 10. 状态机

### 10.1 应用级

| 当前 | 事件 | 下一状态 | 副作用 |
|---|---|---|---|
| Idle | hover | Peek | 显示提示条 |
| Peek | click | Ring | 展开三扇区 |
| Idle | 拖入文件 | Capture | 球缩入、枚举设备 |
| Capture | 选定设备 | Transferring | 建连、发 HELLO |
| Transferring | ACK 推进 | Transferring | 更新进度环 |
| Transferring | BYE(ok) | Done | 打勾 2s 后回 Idle |
| Transferring | 错误 | Failed | 显示错误码，保留 `.part` |
| Ring | 点空白 | Idle | 收起 |
| 任意 | 10min 无操作 | Ambient | 提升运动参数 |
| 任意 | 锁屏/遮挡/全屏 | Suspended | 停渲、音频淡出 |
| Suspended | 恢复 | 回退到上一状态 | 重建渲染目标、重连 |

### 10.2 传输连接级

```
Probing → Connecting → Handshaking →(SAS)→ Streaming → Verifying → Closed
              ↑______________重连（≤3 次）______________|
```

任何状态超时（连接 5s、握手 5s、无 ACK 45s）→ `Closed` 并按退避重连。

---

## 11. 持久化

| 内容 | macOS | Windows | iOS |
|---|---|---|---|
| 配置 `config.json` | `~/Library/Application Support/DesktopAssistant/` | `%LOCALAPPDATA%\DesktopAssistant\` | App `Application Support` |
| 信任设备 `peers.json`（公钥明文、指纹） | 同上 | 同上 | 同上 |
| 静态私钥 | Keychain（`kSecClassGenericPassword`） | DPAPI（`CryptProtectData`） | Keychain |
| 传输记录 `transfers.jsonl` | 同上（含 note、kind、时间） | 同上 | 同上 |
| 素材缓存 `cache/` | 同上（Jamendo 片段） | — | — |
| 落盘目录 | `~/Downloads/DesktopAssistant/` | `%USERPROFILE%\Downloads\DesktopAssistant\` | `Documents/Received/` |

- 壳侧少量 UI 偏好（例如城市/时间锁）不进 `config.json`，直接走 `UserDefaults`：
  `da.cityIndex`（-1 = 按系统时区推断）、`da.lockHour`（-1 = 跟随真实时间）。
  它们只影响"画面里那一刻"，丢了也只是回到默认，不需要版本迁移。
- 所有 JSON 带 `"schema": 1`，读取时按版本做迁移；未知字段忽略而非报错。
- `transfers.jsonl` 只追加，超过 10MB 轮转为 `transfers.1.jsonl`。

---

## 12. 安全设计

| 面 | 措施 |
|---|---|
| 身份 | Noise IK + 静态 Curve25519；指纹（sha256 公钥前 32 字节）在发现包里公开，仅用于初筛 |
| 中间人 | 首次 SAS 6 位人工比对；指纹变化即拒绝（`E2001`） |
| 自动接收 | 仅 `trusted` 设备；陌生设备必须弹窗确认，默认 60s 超时拒绝 |
| 落盘 | basename 清洗（去 `/` `\` `..` 控制字符），NFC/NFD 统一；同名冲突 `name (2).ext` |
| 路径穿越 | 只允许 `Received/` 下扁平写入，**不支持目录结构**；扩展名不黑名单，但可执行的 `.app/.exe` 接收后加 `quarantine` 标记并不自动打开 |
| 拒绝服务 | 每设备 5 次/分钟上限；单次传输 ≤ 5GB 默认上限（可在设置改） |
| 信息泄露 | 发现包只含设备名与指纹；`transfers.jsonl` 不含文件内容 |
| 日志 | 不记录文件名以外的路径；诊断包导出前做路径脱敏 |

---

## 13. 性能预算与降级

| 指标 | macOS | Windows | iOS |
|---|---|---|---|
| GPU | <2% (M1/M2) | <4% | — |
| CPU | <3% | <5% | — |
| 内存 | <120MB | <120MB | <80MB |
| 常驻电量影响 | 8h ≤ 8% | 8h ≤ 10% | 前台为主 |

降级顺序（触发条件：电池 <20%、`thermal` >0.6、低电量模式、窗口遮挡）：

```
粒子减半 → 15fps → 关雨雪雾 → 冻结静态帧 → 停渲
```

每次降级都要在 `AudioReport` 与控制台里可见，便于回归时定位"为什么变卡了"。

---

## 14. 错误处理与可观测性

- 所有跨层错误是 `ErrorCode`（枚举 + 文案 key），**壳只负责把 key 映射成三种语言的文案**，不参与判断。
- 日志：`tracing`（Rust）+ 统一 JSONL，字段 `{ts, level, mod, event, fields}`；默认 info，`--verbose` 为 debug。
- 诊断包：菜单里"导出诊断"，打包 `config(脱敏) + peers(脱敏) + 最近 200 行日志 + 功耗基线`，不包含任何文件内容。
- 崩溃：v1 只做本地记录（macOS `~/Library/Logs/`、Windows `%LOCALAPPDATA%\...\logs`），不上报。

---

## 15. 测试设计

| 层 | 内容 | 工具 |
|---|---|---|
| 单元 | 插值器、天气码映射、`Envelope` 编解码、文件名清洗、帧切分/组包 | `cargo test` |
| 集成 | `Transport` trait 注入内存管道，跑完整「发现→握手→传输→校验」；不用真网卡 | `cargo test --features testnet` |
| 故障注入 | 丢包 5%/20%、ACK 延迟 2s、半开连接、广播被吞（模拟 AP 隔离）、磁盘写满 | 同上 + `fail-rs` |
| 矩阵 | macOS 14/15 最新、Windows 10 22H2/11、iOS 17+；家庭/公司/热点/AP 隔离四网络 | 手动脚本 + 清单 |
| 回归 | 每周末跑：三端截图对比（像素差 <5%）、8h 功耗、1GB/10 万小文件传输 | `xtask regress` |

关键用例（必须存在，缺一不算通过）：

1. 同一设备双网卡 → 列表只出现一条，切换网卡后仍可连。
2. 广播被吞（AP 隔离）→ 10s 内给出"手动连接"提示，不无限转圈。
3. SAS 输错 → 断开，不写信任库，第二次仍需比对。
4. 传输中断网 30s → 重连后从 `ack_bytes` 续传，最终 sha256 一致。
5. 中文/emoji 文件名、同名冲突、0 字节文件。
6. 语音 3s 录制 → 发送 → 接收端可播放且时长正确。
7. 文本 2000 字边界与 200 字备注边界（含 emoji 的字符计数）。
8. 旧版本收到未知 `kind` → 落为 `file` 并提示，不崩溃。
9. 无路由器：A 开热点、B 连入后互见并可传（电脑↔手机 / 手机↔手机）；iPhone 热点不可用时切 MultipeerConnectivity 仍可传。

---

## 16. 构建与发布

```bash
# core
cargo build --release -p da-app
cargo build --release --target aarch64-apple-darwin
cargo build --release --target x86_64-pc-windows-msvc
cargo build --release --target aarch64-apple-ios --no-default-features --features net

# 打包
cargo xtask macos bundle      # 生成 .app + 签名 + 公证
cargo xtask ios xcframework   # 打 xcframework 给 SwiftPM/Xcode
cargo xtask windows msi       # wix/NSIS + Authenticode
```

| 项 | 规则 |
|---|---|
| 版本号 | `MAJOR.MINOR.PATCH`；协议版本独立 `PROTO=2`，只在破坏兼容时 +1 |
| macOS 分发 | Developer ID + `notarytool` 公证 + staple；首次启动不弹"无法验证开发者" |
| Windows 分发 | Authenticode（OV）+ SmartScreen 声誉累积；安装包与卸载项都要签名 |
| iOS 分发 | TestFlight 内测 → App Store；审核说明写清"局域网文件传输" |
| 灰度 | v1 不做，只发单版本 |

---

## 17. 附录

### A. 默认配置

```json
{ "schema": 1, "silent_on_first_run": true,
  "ball": {"size": 280, "opacity": 0.92, "edge_snap": false},
  "audio": {"ambient": 0.6, "music": 0.8, "duck_to": 0.25},
  "net": {"discover_port": 47200, "max_file_gb": 5, "auto_accept_trusted": true},
  "env": {"weather_minutes": 15, "manual_weather": null} }
```

### B. 协议版本兼容

| 变化 | 处理 |
|---|---|
| 新增 `kind` | `v` 不变，`caps` 里加能力；旧端按 `file` 兜底 |
| 新增字段 | 忽略未知字段（serde `#[serde(default)]`） |
| 帧类型变化 | `PROTO` +1，握手时校验，不匹配直接 `BYE{ok:false, reason:"protocol"}` |

### C. 术语

| 词 | 含义 |
|---|---|
| 环境床 | 雨/雪/晴/夜 的底层循环音 |
| 气氛和声 | 极简 pad + 稀疏单音，按时间/天气选调 |
| 信封 | 一次传输的元数据头（四类载荷共用） |
| 投递箱 | 桌面端为离线 iPhone 排队的待发列表 |
</content>
