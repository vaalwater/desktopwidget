//! 门面层（DESIGN §4）。
//!
//! 壳（Swift / Windows Rust）只允许做两件事：
//! 1. 实现 [`PlatformHost`]（窗口、时间、密钥、路径）；
//! 2. 消费 [`CoreEvent`] 并调用 [`Core`] 的公有方法。
//!
//! 任何"顺手在壳里写点业务"的冲动都应该被这一层挡住——三端漂移就是这么来的。

use da_types::{EnvironmentState, PrecipKind, WorldDescriptor};
use std::time::Instant;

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
}

/// 景色数量（0 山地湖、1 沙漠、2 海洋、3 小岛、4 乡村、5 城市）。
pub const SCENE_COUNT: u8 = 6;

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

impl Core {
    pub fn new() -> anyhow::Result<Self> {
        let env = da_env::EnvService::new();
        let noon_alt = env.noon_altitude_today();
        Ok(Self {
            env,
            started: Instant::now(),
            elapsed: 0.0,
            paused: false,
            scene: 0,
            pet: PetSim::new(pet_seed()),
            hover: 0.0,
            noon_alt,
        })
    }

    /// 由壳的帧回调驱动。`dt_ms` 用于累计时间相位与省电判定。
    pub fn tick(&mut self, dt_ms: u32) {
        if self.paused {
            return;
        }
        self.elapsed += dt_ms as f32 / 1000.0;
        // 宠物与球共用同一个时间源（开发文档 §2.2）。
        let env = self.env.sample();
        self.pet.set_light(&env);
        self.pet.tick(dt_ms);
        // P1 会在这里做环境插值；现在每次采样是即时值，视觉上已经连续（daylight 是连续量）。
    }

    /// 宠物状态（只读）。渲染与命中都从这里取。
    pub fn pet(&self) -> &PetSim {
        &self.pet
    }

    /// 宠物状态（可变）。壳的输入事件走这里。
    pub fn pet_mut(&mut self) -> &mut PetSim {
        &mut self.pet
    }

    /// 当前环境状态（iOS 无渲染但也要用，例如收件时间戳）。
    pub fn state(&self) -> EnvironmentState {
        self.env.sample()
    }

    /// 渲染层的唯一输入。
    pub fn world(&self) -> WorldDescriptor {
        let mut d = WorldDescriptor::from_env(&self.env.sample(), self.elapsed);
        d.scene = self.scene;
        d.hover = self.hover;
        d.noon_alt = self.noon_alt;
        d
    }

    /// 钉住本地时钟（0–24 小时），`None` 回到真实时间。预览/截图用。
    pub fn set_fixed_hour(&mut self, hour: Option<f32>) {
        self.env.set_fixed_hour(hour);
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
    }

    /// 设置页选城市后调用。
    pub fn set_geo(&mut self, lat: f32, lon: f32) {
        self.env.set_geo(da_env::Geo { lat, lon });
        self.noon_alt = self.env.noon_altitude_today();
    }

    /// 手动锁定天气（设置页 / demo 用）。
    pub fn lock_weather(&mut self, precip: Option<(PrecipKind, f32)>) {
        self.env.set_manual_weather(precip);
    }

    /// 真实天气（壳从 Open-Meteo 拿到的天气码）：球内雨/雪/雷/雾跟着变。
    /// `code` 用 WMO 4677；`wind_kmh` 是 Open-Meteo 的 10 米风速（km/h）。
    pub fn set_weather_code(&mut self, code: u32, wind_kmh: f32) {
        let mut live = da_types::weather_from_wmo(code);
        if wind_kmh.is_finite() && wind_kmh > 0.0 {
            live.wind_ms = wind_kmh / 3.6;
        }
        self.env.set_live_weather(Some(live));
    }

    /// 清掉真实天气（拿不到数据时回到"无降水"的默认状态）。
    pub fn clear_weather(&mut self) {
        self.env.set_live_weather(None);
    }

    /// 手动锁定风速（m/s，调试 / demo 用）。
    pub fn lock_wind(&mut self, wind: Option<f32>) {
        self.env.set_manual_wind(wind);
    }

    /// 锁屏 / 遮挡 / 全屏时暂停时间与渲染（DESIGN §10.1 `Suspended`）。
    pub fn set_paused(&mut self, paused: bool) {
        self.paused = paused;
        self.pet.set_paused(paused);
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
