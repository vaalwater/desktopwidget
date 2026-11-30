# macOS 壳（P0-3）

Swift + AppKit 薄壳，通过 [da-ffi](../../core/crates/da-ffi) 的**临时 C ABI** 调 Rust core。
P0-5 会把同一组能力换成 uniffi 生成绑定，窗口/生命周期设计不变。

## 视觉方向

- 当前是**平面圆 + 小世界**（2026-11-28 定稿）：柔和云层、三层远山、湖面、针叶树，天气粒子叠加。
- 早前那版"玻璃球"（体积明暗 + 暗内圈 + 左上柔光 + 月牙反光 + 尖高光）已整体删掉：
  球体反光会把太阳读成一颗"光斑"，而且圆内中心-边缘的明暗渐变一看就是 3D 球。
  现在圆里一律平涂，只在最外 1px 用 `discEdge` 轻微压暗收边。

## 视觉迭代（2026-11-28）

按 3 → 1 → 4 → 2 的优先级改了一轮：

1. **收边**（已改为平面圆）：只保留最外 1px 的柔和压暗，不再有玻璃高光/内圈/柔光。
2. **山体/地平线**：三层山增加弧形地平线、山脊暖边和远山雪线。
3. **配色**：加深天空与山体，整体补饱和度。
4. **湖面**：近岸映山、远处映天，加波纹、岸线与太阳反光。

![前后对比](docs/ui-before-after.png)

## 六种景色（2026-11-28）

球里现在有六个可切换的小世界，共用同一套日月/云/雨雪/玻璃：

![六种景色](docs/scenes.png)

箭头平时几乎透明，指针进到球里 / 指到箭头上才浮出来（`da_shell_set_hover`）：

![箭头待机](docs/arrow-idle.png)
![箭头悬停](docs/arrow-hover-arrow.png)

正午（`DA_HOUR=12`）日盘落在球顶附近：

![正午太阳](docs/sun-noon.png)

城市改成三层纵深、沙漠风纹改成弯的、成片消失的沙纹（六景整组）：

![六景](docs/scenes.png)

城市白天 / 夜里：

![城市白天](docs/scene-city-day.png)
![城市夜里](docs/scene-city-night.png)

夜里同一套渲染会换成星空 + 暗水/暖窗：

![湖景夜](docs/scene-night-lake.png)
![城市夜](docs/scene-night-city.png)

- **构图三带**：上面三分之一只有天空和云，中间是剪影与地平线，下面三分之一是地或水。

## 小岛：主沙滩与相连的小沙滩（2026-11-30）

小岛景有两片沙滩：带棕榈的是**主沙滩**，主沙滩下缘挂着一片**小沙滩**（伸进海里的一截低沙洲）。

- 小沙滩高度仍是原来的 2/3（半高 0.050 → 0.033），但向上抬到 `seaY - 0.190`，上缘直接埋进主沙滩下缘——两片连成一片，读作同一片沙滩伸出去的滩尾，不再断开。
- 画在主沙滩之前，重叠部分由主沙滩盖住，沙面分块（竖向沙色列）连续，接缝处没有色差。
- 边缘同样用低频噪声做低多边形起伏，不是一条数学椭圆。
- 洗滩不再是独立的一套正弦，而是和海面那条**岸浪白线**共用同一条曲线（`shoreWave`）：海面 3 条白线里的第二条就是它，位置 `0.190 ± (0.026 + 0.012)` 沿 x 传播，冲上冲下沙滩。白线扫到哪，沙滩就淹到哪，洗滩白沫与这条白线是同一条；波峰时水一直推上主沙滩下缘、整条滩尾被盖住，波谷时整条露出来。
- 沙洲四周给了一圈浅水晕，让它读成浅滩而不是贴在水面的一块色块。

![小岛主沙滩与小沙滩](docs/scene-island-beach.png)

![洗滩八帧：滩尾露出→被浪逐步盖上→退开](docs/scene-island-wash-frames.png)

- 椰树摆动加大（2026-11-30）：树冠横摆振幅 0.022+0.010 → 0.042+0.018、竖摆 0.007 → 0.014，单叶抖动 0.075 / 0.032 → 0.115 / 0.048，无风时的基础风力 0.30 → 0.42；树干只跟 1/4，不会整棵平移。

![椰树摆动六帧](docs/scene-island-palm-sway.png)

- **太阳按当天最高点归一化**：`altRel = 真实高度角 / 当天最大高度角`，`altVis = altRel*1.02`，
  于是正午日盘出现在球顶、日出日落贴着地平线；方位照真实方位角走（南北半球自动反过来）。
  昼夜/晨昏判定仍用真实高度角，所以"天色跟电脑时间"照旧成立。
- **白色左右箭头**画在球内左右两侧（shader 里画，命中在壳里算），点一下切一景，循环。
- 菜单也有「下一个景色 ⌘S」；选择记在 `UserDefaults da.sceneIndex`，下次启动沿用。

## 沙漠沙纹压淡（2026-11-30）

原来的沙纹是一套域扭曲 + 频率调制 + 补丁的条纹，对比太强，读成灯芯绒/斑马纹。现在把 `wtex` 整体压到 **15%**（明暗约 ±2%），只保留一层很淡的沙面手感，沙丘层次改由三条脊线（远/中/近）本身的明暗和亮边承担。

![沙漠（压淡后）](docs/scene-desert-clean.png)

## 构建与运行

```bash
./build.sh
open build/DesktopAssistant.app
# 或直接跑二进制看 stderr：
./build/DesktopAssistant.app/Contents/MacOS/DesktopAssistant
# 调试：启动即下雨（菜单里已不再提供下雨开关，仅保留调试入口）
DA_RAIN=0.6 ./build/DesktopAssistant.app/Contents/MacOS/DesktopAssistant
# 看不同时刻的天色（钉住本地时钟；不设则跟随真实时间）
DA_HOUR=6.6 ./build/DesktopAssistant.app/Contents/MacOS/DesktopAssistant
# 启动即打开设置面板（截图回归用）
DA_SETTINGS=1 ./build/DesktopAssistant.app/Contents/MacOS/DesktopAssistant
# 直接看某一景（0 山地湖 1 沙漠 2 海洋 3 小岛 4 乡村 5 城市）
DA_SCENE=2 ./build/DesktopAssistant.app/Contents/MacOS/DesktopAssistant
```

`build.sh` 做三件事：

1. `cargo build --release -p da-ffi`，产出 `libda_ffi.a`；
2. `swiftc` 编译 `Sources/main.swift` + `Sources/Settings.swift`，链接 staticlib 与系统 framework；
3. 组装 `build/DesktopAssistant.app`，ad-hoc 签名。

## 已实现

- 250×250 无边框透明窗，`NSWindow.level = .floating`；所有 Space 可见、不参与 Exposé 循环。
- `CAMetalLayer` 交给 wgpu；主线程 Timer 以 30fps 驱动 `da_shell_tick` + `da_shell_render`。
- **2× 超采样上屏**：先画到 500×500 离屏纹理，再双线性缩到图层（`DA_SS=1` 可关）。
- 球外 120ms 轮询命中：球外 `ignoresMouseEvents = true`（点击穿透），球内可交互。
  命中结果**只**用于能否点击的判定，不再驱动任何视觉反馈（悬停放大已按需求移除）。
- **球上直接拖拽**：`mouseDragged` 按屏幕坐标算位移（位移 ≤2pt 判定为"点一下"）。
- **点球 / 右键球弹菜单**：和菜单栏同一份 `NSMenu`，指针处弹出（菜单栏是第二入口，两者对等）。
- `NSStatusItem` 菜单：显示/隐藏、下一个景色、12 小时天气（当前天气 + 一行横向的逐小时图标预报，可切城市）、设置、静音、播放/暂停音乐 + 上一首/下一首 + 常驻署名、回到右上角、开机自启、退出（⌘, 直接开设置）。音乐的播放/暂停与切歌也接入 `MPRemoteCommandCenter`（媒体键）和 `MPNowPlayingInfoCenter`（标题/艺人/专辑/CC 协议）。未配置 client id 时菜单显示降级文案。
- 球面音乐行（`Sources/MusicOverlay.swift`）：音乐可见时在天气上方显示「曲名 + ⏮ ⏯ ⏭」，`hitTest` 只让三个按钮吃点击，标题与空白继续穿透给 `BallView`（拖拽 / 点球弹菜单）；`WeatherOverlay.setMusicMode` 把天气两行整体下移 18pt。
- 自动关背景音效：`refreshMusic` 检测 playing 的 false→true 边沿，把 `muted` 置 true 并推 `da_shell_set_ambience_volume(0)`（不写 UserDefaults）；之后用户自己取消静音/拉高滑杆就保持打开，暂停与续播不再反向恢复。
- **设置面板**（`Sources/Settings.swift`）：仅保留时间锁（复选框 + 0–24h 滑杆 + 日出/上午/正午/日落/夜 快捷按钮）与 1s 刷新的状态行（时刻 · 昼夜相 · 太阳高度/方位 · 昼权重）。城市列表与经纬度回显已移除，观测点固定由 core 自动推断。时间锁写 `UserDefaults`（`da.lockHour`），下次启动由 `SettingsPanel.applySaved` 回灌 core。

  ![设置面板](docs/settings-panel.png)

  > 上图为移除城市选择器前的截图；当前面板只含时间区与状态行。
- `SMAppService` 开机自启（需要已签名的 .app；本地 dev 下注册可能失败并 beep，属预期）。

## 已验证（2026-11-28）

- 壳启动日志：`renderer ready, scale=1.0, 250x250, abi=6`、`first frame rc=0`。
- 窗口实测：250×250、`CGWindowLayer=3`（floating）、on-screen。
- 窗口截图四角 `alpha=0`、球心 `alpha≈245`，确认逐像素透明与球体画面：

  ![P0-3 悬浮球](docs/ball-p0.png)

- 天色跟真实时间走：太阳/月亮位置由 `da-env` 的天文计算给出，晨昏染色、夜间星空、水面亮度都随之变化。
  用 `DA_HOUR` 钉住四个时刻截图（上左=06:36 日出、上右=12:00、下左=16:24 日落、下右=22:00）：

  ![一天四个时刻](docs/time-of-day.png)

- `DA_RAIN=0.6` 启动后截图可见雨丝，确认 壳 → C ABI → core → shader 的天气链路：

  ![P0-3 下雨](docs/ball-rain.png)

- 设置面板实测（`DA_SETTINGS=1`）：`NSPanel` 正常上屏，时间锁滑杆/快捷按钮/状态行数据与 core 一致（`17:57 夜 · 太阳 -13.8° · 方位 253° · 昼 0.00`），不再出现城市下拉。

## 背景白噪音：六个景色各一张环境床

需求确定后把旧的三张天气床（雨/风/水）先关掉，改成按**景色**切六张程序化白噪床，
全部零素材、无旋律、无节奏，实时合成，天然无缝；切景色时 0.8s 交叉淡变。

| 景色 | 床 | 听感 |
|---|---|---|
| 0 山地湖 | 溪流 | 800Hz–4kHz 带通粉红噪声 + 快速随机 AM 水花，清澈连续 |
| 1 沙漠 | 风沙 | 1–6kHz 风声 + 沙粒摩擦颗粒（密度随风起伏）+ 布朗低频底 |
| 2 海洋 | 海浪 | 低通粉红噪声 + 约 10s 一次慢涌 + 浪峰浪花 + 布朗低频底 |
| 3 小岛 | 林风 | 1–6kHz 带通 + 截止频率慢漂移，细碎沙沙声 |
| 4 乡村 | 田野风 + 虫鸣 | 800–5kHz 风 + 慢速滤波调制 + 随机高频虫鸣脉冲 |
| 5 城市 | 街道 | 200Hz–3kHz 街道底 + 随机短促颗粒（脚步/关门/车过） |

- 代码：`core/crates/da-audio/src/ambience.rs`（电平校准后六床峰值 0.55–0.80、RMS 0.09–0.17）。
- 试听：`cd core && cargo run -p da-audio --example ambience_dump -- ../outputs/ambience 20`，
  生成 `ours/desktop-assistant/outputs/ambience/0-湖-溪流.wav` 等六个文件。
- 现场验证：`DA_AUDIO_DEBUG=1 DA_SCENE=3` 启动，stderr 每秒打印
  `scene=3 amb=1.00 weather=false bed=[0,0,0] peak≈0.1–0.3` —— 说明天气床已静音、景色床在发声。
- 声源：`assets/ambience/*.wav` 是 Wikimedia Commons 公开录音切出的无缝循环（作者/许可证见该目录 README），
  `make_loops.py` 可重跑；程序合成只做 30% 的补充层。构建时只把 `.wav` 打进 `Contents/Resources/ambience`。
- 右键菜单：
  - 「静音」：把背景音效音量临时推到 0（滑杆位置保留），再点一次恢复；
  - 「音效大小（左 = 关闭）」滑杆，拉到 0 就是彻底静音；
  - 「雨声 / 风声 / 水声」三个开关，打开任一后景色背景音自动让位（只播对应实录床）。
  三项都存 UserDefaults，下次启动沿用；`DA_MENU_DUMP=1` 会打印菜单结构并自测开关。

## 未验证 / 下一步

- 拖拽、点球弹菜单这几项**只过了编译与启动**，还没有人工手测。
- 天气：Open-Meteo 免 key；**默认跟随所在地**——启动时并行尝试系统定位（CoreLocation，首次会请求权限）和 IP 定位（ipapi.co），谁先到用谁，两者都拿不到才退回系统时区城市；上次保存的旧坐标不再抢占默认值。IP 偏移时会定位错，可在菜单「天气城市…」里手选（存 `daWeatherManual`，勾选「自动（系统定位）」可清除）。数据 10 分钟刷新；球上两行都横向排：上行"天气 + 温度"，下行下一小时的"天气 + 温度"（不显示时刻）；菜单里是未来 12 小时的一行横向预报：彩色天气贴图图标（`assets/weather/*.png`，构建时打进 `Contents/Resources/weather`）+ 温度曲线（面积渐变、点上方标温度）+ 曲线下方标整点时间，左边缩进与菜单文字对齐。
- Jamendo 的降级文案、菜单控制与 Now Playing 已接线并通过构建；真实 client id（42143adb）已接通，`tracks` 检索参数对该应用返回空集，因此曲库改走 `playlists?namesearch=` → `playlists/tracks?id=`。`client_id` 可放 `DA_JAMENDO_CLIENT_ID` 环境变量或 `~/Library/Application Support/DesktopAssistant/jamendo_client_id`（`open .app` 只能走后一种）。**拉流与解码已用 `cargo test -p da-audio live_ -- --ignored` 验证；球面音乐行与自动关背景音已用 `DA_MUSIC=1` 钩子截图 + `DA_AUDIO_DEBUG` 增益日志验证。**
- 修掉一个隐藏问题：`NSApp.perform("beginReceivingRemoteControlEvents")` 在 macOS 26 上选择器不存在，抛异常会把 `applicationDidFinishLaunching` 的剩余调用栈弹掉，导致媒体键注册与后续钩子全部静默失效。现在先 `responds(to:)` 再 perform。
- 云的漂移已用相隔 4s 的截图对比确认在动（三层不同速度 + 视差 + 密度呼吸）。
- 拖放接收（P4）尚未做。
- 开机自启需要 Developer ID 签名后再验。
- P0-5：把 C ABI 替换为 uniffi，删除手写 header。
