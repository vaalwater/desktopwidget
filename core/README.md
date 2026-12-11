# 桌面小助理 · core

Rust workspace。详细设计见 [../DESIGN.md](../DESIGN.md)，排期见 [../PLAN.md](../PLAN.md)。

## 当前状态（P0 阶段）

| crate | 状态 | 说明 |
|---|---|---|
| `da-types` | ✅ 可用 | 环境状态 / 世界描述 / 传输信封 / 设备信息 |
| `da-env` | ✅ 真实天象 | 时钟 + 经纬度 → 太阳/月亮高度与方位、昼夜/晨昏权重；天气 API 待 P1 |
| `da-world` | ✅ 可用 | wgpu 全屏 raymarch 球体 + 2× 超采样上屏（`Blitter`/`Offscreen`） |
| `da-audio` | ✅ 可用 | miniaudio 播放设备 + 六张按景色切换的环境床（平静湖水/风沙/海浪/林风/田野虫鸣/街道）：实录循环当主体（`src/samples.rs` + `assets/ambience/*.wav`），程序合成做 30% 补充（`src/ambience.rs`）；雨/风/水天气床由菜单开关启用，打开时景色音让位；Jamendo 流式播放与 8s PCM 环形缓冲（bus C） |
| `da-net` | ⬜ 骨架 | 发现/握手/传输待 P4 |
| `da-app` | ✅ 可用 | 门面 `Core` + `PlatformHost` / `CoreEvent` 定义 |
| `da-ffi` | ✅ C ABI v6 | 手写 C ABI（macOS 壳已接，含 Jamendo 控制/状态/署名字段）；uniffi 待 P0-5 |
| `da-demo` | ✅ 可跑 | macOS 透明置顶窗 + 实时球体（P0-2 验收） |
| `da-game` | 🟡 谁是卧底可跑 | 配置驱动内核 + 房间 + 局域网传输：`config.rs` 校验/哈希、`rng.rs` ChaCha20、`deduction.rs` 阶段机、`room.rs` 座位/心跳/托管、`net.rs` 房主 Host + 客户端 Client（帧 0x20–0x26）。24 个测试含 3 条真 socket 对局。`cargo test -p da-game` |

## 跑起来

```bash
cd ours/desktop-assistant/core
cargo run -p da-demo --release      # 或 cargo run -p da-demo（debug 也能跑，慢一点）
```

应看到一个 300×300 的透明置顶圆球：球内是"小世界"（天空/云/三层山/湖/岸边针叶树），
颜色随本机时刻变化（白天偏亮蓝、夜里偏深蓝）；圆内平涂、只在最外 1px 收边（不做球体高光），太阳/月亮在屏幕空间画成真正的圆盘。
云是动的（三层不同速度/方向 + 视差 + 密度呼吸，几秒就能看出在飘）。按住左键可直接拖动；
球外那圈方形窗口仍会吃掉点击（逐像素点击穿透只在 macOS 壳里做，见 `shells/macos/README.md`）。

macOS 壳（P0-3）是另一条入口，在 `ours/desktop-assistant/` 下：

```bash
./shells/macos/build.sh
open shells/macos/build/DesktopAssistant.app
```

说明与验收记录见 [shells/macos/README.md](../shells/macos/README.md)。

调参数（debug 输出统一走 `DA_*` 环境变量，P1 再换配置文件）：

| 变量 | 取值 | 效果 |
|---|---|---|
| `DA_SCENE` | `0`–`5` | 景色：0 山地湖 1 沙漠 2 海洋 3 小岛 4 乡村 5 城市 |
| `DA_HOVER` | `0`–`2` | 预览箭头悬停（0 无 1 球内 2 箭头热区） |
| `DA_HOUR` | `0`–`24` | 钉住本地时钟（如 `DA_HOUR=7.5` 看日出），不设则跟随真实时间 |
| `DA_LAT` / `DA_LON` | 经纬度 | 覆盖观测点；默认按 `/etc/localtime` 时区推断 |
| `DA_RAIN` | `0`–`1` | 雨强度（雨丝密度）；雨声等天气床当前默认关闭，等天气联动再接 |
| `DA_SNOW` | `0`–`1` | 雪强度 |
| `DA_AUDIO` | `0` / `1` | 关闭 / 打开环境床；默认打开，设为 `0` 静音 |
| `DA_AUDIO_DEBUG` | `1` | 每秒打印 miniaudio 就绪状态、当前景色床与各床目标增益 |
| `DA_WEATHER_BEDS` | `1` | 打开旧的程序化雨/风/水天气床（默认关闭） |
| `DA_AMBIENCE_DIR` | 目录 | 指定实录循环目录；不设则依次找 app 的 `Resources/ambience` 与源码 `assets/ambience` |
| `DA_JAMENDO_CLIENT_ID` / `JAMENDO_CLIENT_ID` | Jamendo 公开 API client id | 启用 Jamendo 流式播放；两者取前者优先，其次读 `~/Library/Application Support/DesktopAssistant/jamendo_client_id`；曲目单缓存在同目录 `jamendo_station.json`（6h TTL，含音频直链与检索游标）（`open .app` 拿不到终端环境变量时用），都不配置时菜单显示降级文案，仓库不内置凭证 |
| `DA_CLOUD` | `0`–`1` | 云量（压暗天空）。**P0 demo 未接线**，待 P2 接入天气后一并支持 |
| `DA_SS` | `1` / `2` / `3` | 超采样倍数，默认 2（1 省带宽、3 更锐） |
| `DA_SIZE` | `160`–`1200` | 窗口边长（pt），凑近看细节用 `DA_SIZE=760` |
| `DA_FPS` | `30` / `15` | 帧率上限（省电梯度） |

### 六景环境床（`da-audio/src/ambience.rs`）

六个景色各一张实时合成的白噪音床，零素材、无旋律、无节奏，进入哪个景色就放哪张（切景 0.8s 交叉淡变）：

| 景色 | 床 | 做法要点 |
|---|---|---|
| 0 山地湖 | 溪流 | 粉红噪声 800Hz–4kHz 带通 + 25–90ms 随机 AM 水花 + 少量高频颗粒，清澈连续 |
| 1 沙漠 | 风沙 | 白噪 1–6kHz + 颗粒密度随慢速阵风起伏的沙粒摩擦 + 布朗低频铺底 |
| 2 海洋 | 海浪 | 粉红噪声低通 + 约 10s 一次慢涌 + 浪峰浪花高频 + 布朗低频底 |
| 3 小岛 | 林风 | 白噪 1–6kHz，截止频率 4–7.5kHz 慢速漂移，细碎沙沙声 |
| 4 乡村 | 田野风 + 虫鸣 | 白噪 800–5kHz 风 + 慢速滤波调制 + 随机高频脉冲虫鸣 |
| 5 城市 | 街道 | 粉红噪声 200Hz–3kHz 街道底 + 随机短促颗粒（脚步/关门/车过）+ 低频车流底 |

**采样优先**：每张床的主体是 `assets/ambience/*.wav` 里的实录循环（Wikimedia Commons 公开录音，
作者与许可证见该目录 README）。运行时叠 1–2 个不同长度的循环 + 慢速增益起伏，天然不重复；
程序层（TPT SVF + Kellet 粉红 + 泄漏积分布朗）只保留 30%，用来给录音加一点流动感。
没有素材时自动退回纯程序合成。音频线程里不分配、不加锁，同一时刻只合成非零的床。

雨/风/水三张天气床由右键菜单开关（`da_shell_set_weather`），打开任一就播对应的实录雨/风/水循环，
同时把景色音效让位；旧的程序化天气合成保留但默认不再发声（`DA_WEATHER_BEDS=1` 才开）。

离线试听（每个景色 20 秒 WAV，输出到 `ours/desktop-assistant/outputs/ambience/`）：

```bash
cargo run -p da-audio --example ambience_dump -- ../outputs/ambience 20
```

## 构建

```bash
cargo check --workspace                       # 全量检查
cargo build -p da-app --release               # macOS
# iOS 只编网络层（P0-5 探针；需先 rustup target add aarch64-apple-ios）
cargo build --target aarch64-apple-ios -p da-net
```

> feature 隔离（DESIGN §2 里的 `--features net`）属目标态：当前 `da-net` 还没有 feature，
> P0-5 接线时再补；在那之前 iOS 构建先只验证 `da-net` 本身能过。

## 约束（来自 DESIGN §2）

- 任何 crate 不得自建与 `da-types` 同义的影子结构。
- 壳（Swift / Windows Rust）只能实现 `PlatformHost` 与消费 `CoreEvent`，不得直接调子模块。
- `da-world` / `da-audio` **目标**用 feature 隔离、iOS 构建必须能关掉它们；`da-audio` 已有 `audio` feature（默认开，`--no-default-features` 可关），`da-world` 待补。

## 工具链与验证状态

| 项 | 值 |
|---|---|
| rustc / cargo | 1.100.0 |
| wgpu | 0.20（`Surface<'static>` + `CompositeAlphaMode::PostMultiplied`） |
| winit | **0.30**（0.29 拉 `icrate 0.0.4` → objc2 0.4.1 在当前 rustc 下编译失败，已弃用） |

已验证（2026-11-29）：`cargo check --workspace` 项目代码零 error 零 warning（依赖 `block 0.1.6` 有一条 future-incompat 提示，非本项目代码）；`cargo test --workspace` 39 个单测全绿；`cargo check -p da-audio --no-default-features` 通过；`da-demo` 可启动，Metal 适配器 + 300×300 置顶窗口（CGWindowLayer=3）。
未验证：球体画面的 **30fps 稳定性与功耗**（当前只做了 30fps 限帧；逐像素透明已通过 `shells/macos` 窗口截图验证：四角 alpha=0、球心 alpha≈245）。
