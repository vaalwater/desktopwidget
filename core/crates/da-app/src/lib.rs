//! 门面层（DESIGN §4）。
//!
//! 壳（Swift / Windows Rust）只允许做两件事：
//! 1. 实现 [`PlatformHost`]（窗口、时间、密钥、路径）；
//! 2. 消费 [`CoreEvent`] 并调用 [`Core`] 的公有方法。
//!
//! 任何"顺手在壳里写点业务"的冲动都应该被这一层挡住——三端漂移就是这么来的。

use da_types::{EnvironmentState, PrecipKind, WorldDescriptor};
use std::time::Instant;

pub mod ledger;
pub mod pet;
pub use pet::{PetSim, Rect};

/// 渲染目标的抽象（DESIGN §5.3）。
///
/// 用 `usize` 而不是裸指针，保证 `Send + Sync`：壳把 `CAMetalLayer` 的地址传进来。
#[derive(Clone, Copy, Debug)]
pub enum RenderTarget {
    /// macOS / iOS：`CAMetalLayer` 的指针值，wgpu 直接 present。
    MetalLayer(usize),
    /// Windows：离屏渲染后由壳 `UpdateLayeredWindow` 上屏。
    Offscreen { width: u32, height: u32 },
}

/// 核心 → 壳的事件。壳只做 UI 呈现与系统调用，不做判断。
#[derive(Clone, Debug)]
pub enum CoreEvent {
    PeersChanged(usize),
    TransferProgress {
        id: [u8; 16],
        sent: u64,
        total: u64,
    },
    TransferDone {
        id: [u8; 16],
        path: String,
        ok: bool,
        msg: String,
    },
    IncomingRequest {
        id: [u8; 16],
        from_name: String,
        kind: String,
        note: Option<String>,
    },
    PairingSas {
        digits: [u8; 6],
    },
    AudioReport {
        scene: &'static str,
    },
    Error {
        code: u16,
        key: &'static str,
    },
}

/// 壳必须提供的能力。**不得**在这里塞业务逻辑。
pub trait PlatformHost: Send + Sync {
    fn render_target(&self) -> RenderTarget;
    fn now_unix(&self) -> i64;
    /// 点击穿透 ↔ 可交互切换（macOS `ignoresMouseEvents` / Windows `HTTRANSPARENT`）。
    fn set_interactive(&self, interactive: bool);
    /// 把事件抛回壳的 UI 线程。
    fn notify(&self, event: CoreEvent);
}

/// 应用核心。P0 阶段只负责"环境 → 世界描述"这条最关键的链路。
pub struct Core {
    env: da_env::EnvService,
    /// 每帧 tick 采样一次，state()/world()/音频复用，避免同一帧重复天文计算。
    cached_env: EnvironmentState,
    /// 距上次环境采样的秒数。太阳/月亮星历变化极慢，30fps 逐帧重算是纯浪费，
    /// 这里按 `ENV_SAMPLE_INTERVAL` 降频；所有"会改变环境"的 setter 仍立即重采样。
    env_acc: f32,
    started: Instant,
    elapsed: f32,
    paused: bool,
    scene: u8,
    /// 球里的小动物 / 桌面宠物（纯逻辑，渲染只吃 `pose`）。
    pet: PetSim,
    /// 指针悬停强度（0 无 / 1 球内 / 2 箭头上），只影响箭头透明度。
    hover: f32,
    /// 今天太阳最高高度角（度）：geo 变化时重算，shader 用它把正午日盘顶到球面高处。
    noon_alt: f32,
    /// 局域网传输；首次打开「文件传输」页面时才启动，避免启动即弹本地网络权限。
    transfer: Option<da_net::Service>,
    transfer_error: Option<String>,
    /// 壳传入的设备名（iOS 用 `UIDevice.name`；未设置时按平台推断）。
    transfer_name: Option<String>,
    /// 壳传入的设备 id（由本机身份公钥派生，32 位十六进制）。须在启动传输前设置。
    transfer_device_id: Option<[u8; 16]>,
    /// 共享台账。首次打开台账页才建，不打开就不碰磁盘。
    ledger: Option<da_ledger::LedgerService>,
    /// 待发送的台账帧：先攒齐「发给谁 + 发什么」，再统一交给传输层，
    /// 避免发送时还借着一份 `&LedgerService`。
    pending: Vec<(String, Vec<da_ledger::Msg>)>,
    /// 上一轮 tick 时还活着的对端。用来抓「刚上线 / 刚掉线」这两次跳变——
    /// 上线要重新打一次招呼，掉线要把打招呼的记录作废。
    ledger_online: std::collections::HashSet<String>,
}

/// 景色数量（0 山地湖、1 沙漠、2 海洋、3 小岛、4 乡村、5 城市）。
pub const SCENE_COUNT: u8 = 6;

/// 环境采样的最短间隔（秒）。1 秒内日月位置的变化肉眼不可见，
/// 但 30fps 逐帧跑星历是实打实的浪费（见 docs/性能瓶颈分析.md P0-2）。
const ENV_SAMPLE_INTERVAL: f32 = 1.0;

/// 球内箭头热区的命中结果。`q` 与 shader 同口径：-1..1 的窗口坐标，y 向上。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ArrowHit {
    None,
    /// 左箭头「<」：上一景。
    Prev,
    /// 右箭头「>」：下一景。
    Next,
}

fn seg_dist(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
    let dx = bx - ax;
    let dy = by - ay;
    let len2 = dx * dx + dy * dy;
    let t = if len2 == 0.0 {
        0.0
    } else {
        (((px - ax) * dx + (py - ay) * dy) / len2).clamp(0.0, 1.0)
    };
    let cx = ax + t * dx;
    let cy = ay + t * dy;
    ((px - cx).powi(2) + (py - cy).powi(2)).sqrt()
}

/// 与 `shader.wgsl` 的 `chevronMask` 同几何：两段胶囊笔画。
fn chevron_dist(qx: f32, qy: f32, cx: f32, dir: f32) -> f32 {
    let px = qx - cx;
    let py = qy;
    let (ax, ay) = (0.058 * dir, 0.132);
    let (bx, by) = (0.058 * dir, -0.132);
    let (tx, ty) = (-0.060 * dir, 0.0);
    seg_dist(px, py, ax, ay, tx, ty).min(seg_dist(px, py, tx, ty, bx, by))
}

/// 箭头命中测试。shader 用 `smoothstep(0.026, 0.044)`；点击热区放宽到 0.075 便于命中。
pub fn hit_test_arrow(qx: f32, qy: f32) -> ArrowHit {
    const HIT_RADIUS: f32 = 0.075;
    let dl = chevron_dist(qx, qy, -0.78, 1.0);
    let dr = chevron_dist(qx, qy, 0.78, -1.0);
    if dl <= HIT_RADIUS && dl <= dr {
        ArrowHit::Prev
    } else if dr <= HIT_RADIUS {
        ArrowHit::Next
    } else {
        ArrowHit::None
    }
}

/// 悬停强度：0 球外、1 球内、2 箭头上。与 `WorldDescriptor.hover` 一致。
pub fn hit_test_hover(qx: f32, qy: f32) -> f32 {
    if qx * qx + qy * qy > 1.0 {
        return 0.0;
    }
    if hit_test_arrow(qx, qy) == ArrowHit::None {
        1.0
    } else {
        2.0
    }
}

fn app_support_dir() -> std::path::PathBuf {
    let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
    // iOS 容器根不可写，状态文件必须放 Library/Application Support。
    if cfg!(any(target_os = "macos", target_os = "ios")) {
        if let Some(h) = home.as_ref() {
            return h.join("Library/Application Support/DesktopAssistant");
        }
    }
    if cfg!(target_os = "windows") {
        if let Some(p) = std::env::var_os("APPDATA") {
            return std::path::PathBuf::from(p).join("DesktopAssistant");
        }
    }
    if let Some(h) = home {
        return h.join(".local/share/desktop-assistant");
    }
    std::env::temp_dir().join("desktop-assistant")
}

fn receive_dir_file(base: &std::path::Path) -> std::path::PathBuf {
    base.join("receive_dir.txt")
}

fn load_receive_dir(base: &std::path::Path) -> Option<std::path::PathBuf> {
    let raw = std::fs::read_to_string(receive_dir_file(base)).ok()?;
    let p = raw.trim();
    if p.is_empty() {
        None
    } else {
        Some(std::path::PathBuf::from(p))
    }
}

fn save_receive_dir(base: &std::path::Path, dir: &std::path::Path) -> std::io::Result<()> {
    std::fs::create_dir_all(base)?;
    std::fs::write(receive_dir_file(base), dir.to_string_lossy().as_bytes())
}

/// 首次启动的接收目录。iOS 放 `Documents/Received`，让「文件」App 能直接看到。
fn default_receive_dir() -> std::path::PathBuf {
    #[cfg(target_os = "ios")]
    {
        if let Some(home) = std::env::var_os("HOME").map(std::path::PathBuf::from) {
            return home.join("Documents/Received");
        }
    }
    app_support_dir().join("Received")
}

impl Core {
    pub fn new() -> anyhow::Result<Self> {
        let env = da_env::EnvService::new();
        let cached_env = env.sample();
        let noon_alt = env.noon_altitude_today();
        Ok(Self {
            env,
            cached_env,
            env_acc: 0.0,
            started: Instant::now(),
            elapsed: 0.0,
            paused: false,
            scene: 0,
            pet: PetSim::new(pet_seed()),
            hover: 0.0,
            noon_alt,
            transfer: None,
            transfer_error: None,
            transfer_name: None,
            transfer_device_id: None,
            ledger: None,
            pending: Vec::new(),
            ledger_online: std::collections::HashSet::new(),
        })
    }

    /// 立即重采样（setter / 解除暂停用；语义与逐帧采样时一致）。
    fn refresh_env(&mut self) {
        self.cached_env = self.env.sample();
        self.env_acc = 0.0;
    }

    /// 逐帧推进的环境采样：只有攒够 `ENV_SAMPLE_INTERVAL` 才真正算一次。
    /// 太阳高度/方位在这一秒内的变化远小于 1e-4，肉眼与 shader 都看不出来。
    fn tick_env(&mut self, dt: f32) {
        self.env_acc += dt;
        if self.env_acc >= ENV_SAMPLE_INTERVAL {
            self.refresh_env();
        }
    }

    /// 由壳的帧回调驱动。`dt_ms` 用于累计时间相位与省电判定。
    pub fn tick(&mut self, dt_ms: u32) {
        if self.paused {
            return;
        }
        let dt = dt_ms as f32 / 1000.0;
        self.elapsed += dt;
        // 宠物与球共用同一个时间源（开发文档 §2.2）。
        self.tick_env(dt);
        self.pet.set_light(&self.cached_env);
        self.pet.tick(dt_ms);
        // P1 会在这里做环境插值；现在每次采样是即时值，视觉上已经连续（daylight 是连续量）。
    }

    /// 启动局域网传输（幂等）。目录固定在应用支持目录，避免每次问用户。
    pub fn start_transfer(&mut self) -> anyhow::Result<()> {
        if self.transfer.is_some() {
            return Ok(());
        }
        let base = app_support_dir();
        let receive = load_receive_dir(&base).unwrap_or_else(default_receive_dir);
        let mut cfg = da_net::Config::new(receive, base);
        if let Some(name) = self.transfer_name.as_ref().filter(|n| !n.trim().is_empty()) {
            cfg.name = name.trim().to_string();
        }
        cfg.id = self.transfer_device_id;
        match da_net::Service::start(cfg) {
            Ok(svc) => {
                self.transfer = Some(svc);
                self.transfer_error = None;
                Ok(())
            }
            Err(e) => {
                self.transfer_error = Some(e.to_string());
                Err(e)
            }
        }
    }

    /// 设置设备 id（由身份公钥派生，32 位十六进制）。只影响之后启动的传输服务。
    /// 0 成功，-1 格式不对。
    pub fn set_transfer_device_id(&mut self, hex_id: &str) -> i32 {
        match da_net::unhex16(hex_id) {
            Some(id) => {
                self.transfer_device_id = Some(id);
                0
            }
            None => -1,
        }
    }

    /// 设置对外广播的设备名（幂等；服务已启动时下一次广播即生效）。
    pub fn set_transfer_name(&mut self, name: &str) {
        let name = name.trim();
        if !name.is_empty() {
            self.transfer_name = Some(name.to_string());
            if let Some(service) = self.transfer.as_ref() {
                service.set_name(name);
            }
            // 台账服务建好时把设备名一起冻进去了，改名后得同步跟上，
            // 否则新写的行还会挂着旧名字（甚至「本机」）。
            self.refresh_ledger_device();
        }
    }

    pub fn transfer(&self) -> Option<&da_net::Service> {
        self.transfer.as_ref()
    }

    /// UI 轮询用：未启动时返回带 error 的空快照，不 panic。
    pub fn transfer_snapshot(&mut self) -> da_types::TransferSnapshot {
        if self.transfer.is_none() {
            if let Err(e) = self.start_transfer() {
                return da_types::TransferSnapshot {
                    error: Some(format!("传输服务启动失败：{e}")),
                    ..Default::default()
                };
            }
        }
        match self.transfer.as_ref() {
            Some(svc) => svc.snapshot(),
            None => da_types::TransferSnapshot {
                error: self.transfer_error.clone(),
                ..Default::default()
            },
        }
    }

    pub fn transfer_send(
        &mut self,
        peer_id: &str,
        path: &std::path::Path,
        code: &str,
        note: Option<String>,
    ) -> anyhow::Result<String> {
        self.start_transfer()?;
        let svc = self.transfer.as_ref().expect("just started");
        svc.send_file(peer_id, path, code, note)
    }

    /// 状态变化回调（iOS 用来代替轮询）。
    pub fn set_transfer_on_change(&mut self, cb: Option<std::sync::Arc<dyn Fn() + Send + Sync>>) {
        if let Some(svc) = self.transfer.as_ref() {
            svc.set_on_change(cb);
        }
    }

    /// 重发一条失败的消息（文件和文本都按原内容，沿用原记录）。
    pub fn transfer_retry(&mut self, job_id: &str) -> anyhow::Result<String> {
        let svc = self
            .transfer
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("传输服务未启动"))?;
        svc.retry_job(job_id)
    }

    /// 删除一条消息（连同接收目录里的文件）。
    pub fn transfer_delete_job(&mut self, job_id: &str) -> bool {
        match self.transfer.as_ref() {
            Some(svc) => svc.delete_job(job_id),
            None => false,
        }
    }

    /// 「删除文件」：只删这一条的文件并把它从文件列表隐藏，消息记录保留。
    pub fn transfer_clear_job_file(&self, job_id: &str) -> bool {
        match self.transfer.as_ref() {
            Some(svc) => svc.clear_job_file(job_id),
            None => false,
        }
    }

    /// 外部文件入库：复制进接收目录并变成一条已收到的消息。
    pub fn transfer_ingest_file(
        &mut self,
        path: &std::path::Path,
        note: Option<String>,
    ) -> anyhow::Result<String> {
        self.start_transfer()?;
        let svc = self.transfer.as_ref().expect("just started");
        svc.ingest_file(path, note)
    }

    pub fn transfer_send_text(
        &mut self,
        peer_id: &str,
        text: &str,
        code: &str,
        note: Option<String>,
    ) -> anyhow::Result<String> {
        self.start_transfer()?;
        let svc = self.transfer.as_ref().expect("just started");
        svc.send_text(peer_id, text, code, note)
    }

    pub fn transfer_refresh_code(&mut self) -> anyhow::Result<String> {
        self.start_transfer()?;
        Ok(self.transfer.as_ref().expect("just started").refresh_code())
    }

    /// 配对时存下的对方口令；空返回 None。
    pub fn transfer_peer_code(&self, peer_id: &str) -> Option<String> {
        self.transfer.as_ref()?.peer_code(peer_id)
    }

    pub fn transfer_verify_peer(
        &mut self,
        peer_id: &str,
        code: &str,
        group: &str,
    ) -> anyhow::Result<bool> {
        self.start_transfer()?;
        self.transfer
            .as_ref()
            .expect("just started")
            .verify_peer(peer_id, code, group)
    }

    pub fn transfer_forget_peer(&mut self, peer_id: &str) {
        if let Some(svc) = self.transfer.as_ref() {
            svc.forget_peer(peer_id);
        }
    }

    /// 改设备分组；空字符串 = 移回「未分组」。
    pub fn transfer_set_peer_group(&mut self, peer_id: &str, group: &str) -> anyhow::Result<()> {
        match self.transfer.as_ref() {
            Some(svc) => svc.set_peer_group(peer_id, group),
            None => anyhow::bail!("传输服务没起来"),
        }
    }

    /// 改设备备注（本机私有）。
    pub fn transfer_set_peer_note(&mut self, peer_id: &str, note: &str) -> anyhow::Result<()> {
        match self.transfer.as_ref() {
            Some(svc) => svc.set_peer_note(peer_id, note),
            None => anyhow::bail!("传输服务没起来"),
        }
    }

    pub fn transfer_announce(&mut self) {
        if let Some(svc) = self.transfer.as_ref() {
            svc.announce();
        }
    }

    /// 开房/散房时告诉发现服务本机聚会端口（0 = 没开），随广播发出去。
    pub fn set_game_port(&self, port: u16) {
        if let Some(svc) = self.transfer.as_ref() {
            svc.set_game_port(port);
            // 立刻广播一次，别等下一个心跳周期。
            svc.announce();
        }
    }

    pub fn transfer_cancel(&self, job_id: &str) {
        if let Some(svc) = self.transfer.as_ref() {
            svc.cancel(job_id);
        }
    }

    pub fn transfer_clear_finished(&self) {
        if let Some(svc) = self.transfer.as_ref() {
            svc.clear_finished();
        }
    }

    /// 改消息保留天数（0 = 永久）。
    pub fn transfer_set_retention(&self, days: u32) {
        if let Some(svc) = self.transfer.as_ref() {
            svc.set_retention_days(days);
        }
    }

    /// 清理 N 天前的消息；返回 (消息数, 物理删除的文件数)。
    pub fn transfer_prune(&self, days: u32) -> (usize, usize) {
        self.transfer
            .as_ref()
            .map(|svc| svc.prune_older_than(days))
            .unwrap_or((0, 0))
    }

    /// 收藏 / 取消收藏单条消息。
    pub fn transfer_set_favorite(&self, job_id: &str, favorite: bool) -> bool {
        self.transfer
            .as_ref()
            .map(|svc| svc.set_favorite(job_id, favorite))
            .unwrap_or(false)
    }

    pub fn transfer_receive_dir(&self) -> Option<std::path::PathBuf> {
        self.transfer.as_ref().map(|s| s.snapshot().receive_dir.into())
    }

    /// 改接收目录：先落盘设置，再热更新正在跑的服务；目录必须可写。
    pub fn set_transfer_receive_dir(&mut self, dir: std::path::PathBuf) -> anyhow::Result<()> {
        let dir = if dir.is_absolute() {
            dir
        } else {
            std::env::current_dir()?.join(dir)
        };
        std::fs::create_dir_all(&dir)?;
        anyhow::ensure!(dir.is_dir(), "不是文件夹");
        let probe = dir.join(".da-write-test");
        std::fs::write(&probe, b"")?;
        let _ = std::fs::remove_file(&probe);

        save_receive_dir(&app_support_dir(), &dir)?;
        if let Some(svc) = self.transfer.as_ref() {
            anyhow::ensure!(svc.set_receive_dir(dir), "传输服务切换目录失败");
        } else {
            self.start_transfer()?;
        }
        Ok(())
    }

    /// 宠物状态（只读）。渲染与命中都从这里取。
    pub fn pet(&self) -> &PetSim {
        &self.pet
    }

    /// 宠物状态（可变）。壳的输入事件走这里。
    pub fn pet_mut(&mut self) -> &mut PetSim {
        &mut self.pet
    }

    /// 当前环境状态（一帧内与渲染/音频共用同一份采样）。
    pub fn state(&self) -> EnvironmentState {
        self.cached_env
    }

    /// 渲染层的唯一输入。
    pub fn world(&self) -> WorldDescriptor {
        let mut d = WorldDescriptor::from_env(&self.cached_env, self.elapsed);
        d.scene = self.scene;
        d.hover = self.hover;
        d.noon_alt = self.noon_alt;
        d
    }

    /// 钉住本地时钟（0–24 小时），`None` 回到真实时间。预览/截图用。
    pub fn set_fixed_hour(&mut self, hour: Option<f32>) {
        self.env.set_fixed_hour(hour);
        self.refresh_env();
    }

    /// 观测点（默认按时区推断，设置页可覆盖）。
    pub fn geo(&self) -> da_env::Geo {
        self.env.geo()
    }

    /// 当前景色 id。
    pub fn scene(&self) -> u8 {
        self.scene
    }

    /// 切景色：0 山地湖 1 沙漠 2 海洋 3 小岛 4 乡村 5 城市。
    /// 指针悬停强度：0 无 / 1 在球内 / 2 在箭头热区。
    pub fn set_hover(&mut self, hover: f32) {
        self.hover = hover.clamp(0.0, 2.0);
    }

    pub fn hover(&self) -> f32 {
        self.hover
    }

    pub fn set_scene(&mut self, scene: u8) {
        self.scene = scene % SCENE_COUNT;
        self.pet.set_scene(self.scene);
    }

    /// 按箭头方向切景，`dir = -1` 上一景、`dir = 1` 下一景，首尾循环。
    pub fn step_scene(&mut self, dir: i8) {
        let n = SCENE_COUNT as i16;
        let cur = self.scene as i16;
        let next = (cur + dir as i16).rem_euclid(n) as u8;
        self.set_scene(next);
    }

    /// 今天的日出/日落（本地小数小时），设置页的快捷按钮用。
    pub fn sun_times_today(&self) -> (Option<f32>, Option<f32>) {
        self.env.sun_times_today()
    }

    /// 设置页选"自动"：回到按系统时区推断的观测点。
    pub fn reset_geo(&mut self) {
        self.env.reset_geo();
        self.noon_alt = self.env.noon_altitude_today();
        self.refresh_env();
    }

    /// 设置页选城市后调用。
    pub fn set_geo(&mut self, lat: f32, lon: f32) {
        self.env.set_geo(da_env::Geo { lat, lon });
        self.noon_alt = self.env.noon_altitude_today();
        self.refresh_env();
    }

    /// 手动锁定天气（设置页 / demo 用）。
    pub fn lock_weather(&mut self, precip: Option<(PrecipKind, f32)>) {
        self.env.set_manual_weather(precip);
        self.refresh_env();
    }

    /// 真实天气（壳从 Open-Meteo 拿到的天气码）：球内雨/雪/雷/雾跟着变。
    /// `code` 用 WMO 4677；`wind_kmh` 是 Open-Meteo 的 10 米风速（km/h）。
    pub fn set_weather_code(&mut self, code: u32, wind_kmh: f32) {
        let mut live = da_types::weather_from_wmo(code);
        if wind_kmh.is_finite() && wind_kmh > 0.0 {
            live.wind_ms = wind_kmh / 3.6;
        }
        self.env.set_live_weather(Some(live));
        self.refresh_env();
    }

    /// 清掉真实天气（拿不到数据时回到"无降水"的默认状态）。
    pub fn clear_weather(&mut self) {
        self.env.set_live_weather(None);
        self.refresh_env();
    }

    /// 手动锁定风速（m/s，调试 / demo 用）。
    pub fn lock_wind(&mut self, wind: Option<f32>) {
        self.env.set_manual_wind(wind);
        self.refresh_env();
    }

    /// 锁屏 / 遮挡 / 全屏时暂停时间与渲染（DESIGN §10.1 `Suspended`）。
    pub fn set_paused(&mut self, paused: bool) {
        self.paused = paused;
        self.pet.set_paused(paused);
        if !paused {
            self.refresh_env();
        }
    }

    pub fn elapsed_seconds(&self) -> f32 {
        self.elapsed
    }

    /// 从创建到现在的真实时长（不受 `paused` 影响，用于日志与诊断）。
    pub fn uptime_seconds(&self) -> f64 {
        self.started.elapsed().as_secs_f64()
    }
}

/// 宠物随机种子：`DA_PET_SEED` 可固定，便于回归。
fn pet_seed() -> u64 {
    std::env::var("DA_PET_SEED")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0x5EED_1A7E)
}

impl Default for Core {
    fn default() -> Self {
        Self::new().expect("Core::new 不会失败")
    }
}

impl std::fmt::Debug for Core {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Core")
            .field("elapsed", &self.elapsed)
            .field("paused", &self.paused)
            .finish()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tick_accumulates_time() {
        let mut core = Core::new().unwrap();
        core.tick(16);
        core.tick(16);
        assert!((core.elapsed_seconds() - 0.032).abs() < 1e-6);
    }

    #[test]
    fn pause_freezes_time() {
        let mut core = Core::new().unwrap();
        core.set_paused(true);
        core.tick(1000);
        assert_eq!(core.elapsed_seconds(), 0.0);
    }

    #[test]
    fn world_matches_state() {
        let core = Core::new().unwrap();
        let d = core.world();
        assert!((0.0..=1.0).contains(&d.daylight));
    }

    #[test]
    fn arrow_hit_regions_match_shader() {
        assert_eq!(hit_test_arrow(-0.78, 0.0), ArrowHit::Prev);
        assert_eq!(hit_test_arrow(0.78, 0.0), ArrowHit::Next);
        assert_eq!(hit_test_arrow(0.0, 0.0), ArrowHit::None);
        assert_eq!(hit_test_arrow(-0.78, 0.25), ArrowHit::None);
    }

    #[test]
    fn hover_levels_follow_arrow_hit() {
        assert_eq!(hit_test_hover(-0.78, 0.0), 2.0);
        assert_eq!(hit_test_hover(0.0, 0.0), 1.0);
        assert_eq!(hit_test_hover(1.2, 0.0), 0.0);
    }

    #[test]
    fn step_scene_wraps_both_ways() {
        let mut core = Core::new().unwrap();
        core.step_scene(-1);
        assert_eq!(core.scene(), SCENE_COUNT - 1);
        core.step_scene(1);
        assert_eq!(core.scene(), 0);
    }
}
