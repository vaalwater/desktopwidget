//! 宠物：球内周期 + 桌面段的状态机与物理。
//!
//! 纯逻辑，不碰窗口、不碰 GPU。时间只来自 `tick(dt_ms)`（与 `Core::elapsed` 同源），
//! 所以暂停/锁屏时自然冻结；随机用 `SplitMix64`，`seed` 固定即可复现。
//!
//! 坐标系：球内用 `q`（[-1,1]，y 向上，1q = 球半径）；桌面用屏幕 pt（左下原点）。
//! 两者的换算在壳里做，唯一例外是"吸附回家"需要球心，由 [`PetSim::set_ball`] 提供。

use da_types::pet::{PetAction, PetKind, PetPose, PetState};
use da_types::EnvironmentState;

/// 屏幕上的窗口矩形（pt，左下原点）。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

/// 点到矩形"边框"的最近距离（点在内部时为 0）。
fn rect_edge_dist(p: (f32, f32), r: &Rect) -> f32 {
    let cx = p.0.clamp(r.x, r.x + r.w);
    let cy = p.1.clamp(r.y, r.y + r.h);
    ((p.0 - cx).powi(2) + (p.1 - cy).powi(2)).sqrt()
}

/// 点到"屋顶线"（矩形顶边那一段）的距离——这才是宠物真正要跳上去的地方。
/// 用边框距离会让"离你 5pt 但屋顶在 800pt 高"的大窗口看起来最近，一跳就飞很远。
fn roof_line_dist(p: (f32, f32), r: &Rect) -> f32 {
    let cx = p.0.clamp(r.x, r.x + r.w);
    ((p.0 - cx).powi(2) + (p.1 - r.top()).powi(2)).sqrt()
}

impl Rect {
    pub fn new(x: f32, y: f32, w: f32, h: f32) -> Self {
        Self { x, y, w, h }
    }
    pub fn mid_x(&self) -> f32 {
        self.x + self.w * 0.5
    }
    pub fn top(&self) -> f32 {
        self.y + self.h
    }
}

/// 周期与阈值参数。全部以秒为单位，集中在常量里，方便验收对照需求 §6.1。
pub mod consts {
    /// 空窗 5–10 分钟。
    pub const ABSENT_MIN: f32 = 300.0;
    pub const ABSENT_MAX: f32 = 600.0;
    /// 停留 2–5 分钟。
    pub const STAY_MIN: f32 = 120.0;
    pub const STAY_MAX: f32 = 300.0;
    /// 入场/出场时长。
    pub const WALK_MIN: f32 = 2.0;
    pub const WALK_MAX: f32 = 4.0;
    /// 切景压缩后的空窗。
    pub const SCENE_WARP_MIN: f32 = 3.0;
    pub const SCENE_WARP_MAX: f32 = 6.0;
    /// 交接过渡。
    pub const DETACH: f32 = 0.22;
    pub const ATTACH: f32 = 0.26;
    /// 球外起点（相对半径）。
    pub const OUTSIDE_R: f32 = 1.18;
    /// 球内入场起点（q）：靠球右侧边缘、脚在地面高度（太靠中间会像凭空冒出来）。
    /// 以前 y=0.12 比落脚点（-0.56）高了 0.68R，看着像"从天上飞下来"。
    pub const ENTER_Q: (f32, f32) = (0.66, -0.34);
    /// 入场时的起始缩放（"由远及近"）：1 = 正常大小。
    pub const ENTER_SCALE_FROM: f32 = 0.34;
    /// 桌面宠物比球内基准再放大 30%（用户口径）。
    pub const DESK_BOOST: f32 = 1.30;
    /// 出球后先演一组随机动作，再开始走向前台窗口。
    pub const PRE_ACT_MIN: f32 = 3.0;
    pub const PRE_ACT_MAX: f32 = 6.5;
    /// 跨屋顶时跳跃弧线的高度（pt）
    pub const JUMP_ARC: f32 = 26.0;
    /// 一跳最远水平间隙 / 最大落差（pt），超过就找中间那栋房子中转
    pub const ROOF_GAP: f32 = 420.0;
    pub const ROOF_DROP: f32 = 300.0;
    /// 桌面步行/奔跑速度（pt/s）。
    pub const WALK_PT_MIN: f32 = 60.0;
    pub const WALK_PT_MAX: f32 = 74.0;
    pub const RUN_PT_MIN: f32 = 168.0;
    pub const RUN_PT_MAX: f32 = 204.0;
    /// 路上随机停一下做动作的概率（每秒）与停顿时长。
    pub const ROAM_PAUSE_CHANCE: f32 = 0.10;
    pub const ROAM_PAUSE_MIN: f32 = 1.6;
    pub const ROAM_PAUSE_MAX: f32 = 3.6;
    /// 到达前台窗口左上角后停留（2 分钟）。
    pub const DOCK_STAY: f32 = 120.0;
    /// 悬停交互：一段动作演完后，到下一段动作之间的停顿。
    pub const HOVER_GAP_MIN: f32 = 0.30;
    pub const HOVER_GAP_MAX: f32 = 0.90;
    /// 出球阈值：R + 0.06R。
    pub const DETACH_R: f32 = 1.06;
    /// 回球阈值：0.85R。
    pub const ATTACH_R: f32 = 0.85;
    /// 闲 45–120s 后漫游。
    pub const ROAM_IDLE_MIN: f32 = 45.0;
    pub const ROAM_IDLE_MAX: f32 = 120.0;
    pub const ROAM_COOLDOWN: f32 = 90.0;
    /// 旧版"随机窗口停靠 5–12s"已废弃，改停在前台窗口左上角 2 分钟（DOCK_STAY）。
    /// 藏起来 1 小时。
    pub const HIDE: f32 = 600.0;
}

/// SplitMix64：小、稳、无依赖，种子固定即可复现。
#[derive(Clone, Debug)]
pub struct SplitMix64 {
    state: u64,
}

impl SplitMix64 {
    pub fn new(seed: u64) -> Self {
        Self { state: seed }
    }

    pub fn next_u64(&mut self) -> u64 {
        self.state = self.state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    /// [0,1)
    pub fn unit(&mut self) -> f32 {
        (self.next_u64() >> 40) as f32 / (1u64 << 24) as f32
    }

    pub fn range(&mut self, a: f32, b: f32) -> f32 {
        a + (b - a) * self.unit()
    }

    pub fn below(&mut self, n: usize) -> usize {
        if n == 0 {
            0
        } else {
            (self.next_u64() % n as u64) as usize
        }
    }
}

/// 六景的停留锚点（q 坐标，脚底中心）。与 shader 里的地表高度对齐。
fn anchor_q(kind: PetKind) -> (f32, f32) {
    match kind {
        // 停在球的下 1/4（脚下 y≈-0.55R）：中央留给气温/天气文字。
        PetKind::Deer => (0.10, -0.550),
        PetKind::Camel => (0.05, -0.530),
        PetKind::Dolphin => (0.02, -0.580),
        PetKind::Crab => (0.06, -0.600),
        PetKind::Goose => (0.10, -0.550),
        PetKind::Cat => (-0.10, -0.560),
    }
}

fn kind_tint(kind: PetKind) -> [f32; 3] {
    match kind {
        PetKind::Deer => [0.58, 0.40, 0.26],
        PetKind::Camel => [0.72, 0.56, 0.34],
        PetKind::Dolphin => [0.30, 0.46, 0.56],
        // 蟹：模型自带贴图，tint 只做轻微暖化
        PetKind::Crab => [1.0, 0.97, 0.92],
        PetKind::Goose => [0.86, 0.86, 0.82],
        // 猫：模型自带 2048 albedo，tint 只做轻微暖化，别压暗
        PetKind::Cat => [1.0, 0.98, 0.94],
    }
}

fn lerp(a: f32, b: f32, t: f32) -> f32 {
    a + (b - a) * t.clamp(0.0, 1.0)
}
fn ease_out_cubic(t: f32) -> f32 {
    let t = t.clamp(0.0, 1.0);
    1.0 - (1.0 - t).powi(3)
}
fn ease_in_out(t: f32) -> f32 {
    let t = t.clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

pub struct PetSim {
    kind: PetKind,
    state: PetState,
    enabled: bool,
    paused: bool,

    t: f32,
    state_t: f32,
    absent_left: f32,
    stay_left: f32,
    enter_dur: f32,
    enter_left_side: bool,
    /// `Some(true)` = 球在屏幕右半边，动物从右边入场向左走；`None` = 随机。
    side_pref: Option<bool>,

    ball_pos: (f32, f32),
    /// 球内缩放（1 = 正常）。入场时从小长到 1，做出"由远及近"。
    ball_scale: f32,
    ball_alpha: f32,
    walk_phase: f32,
    look: (f32, f32),
    mirror: f32,
    squash: f32,
    breath: f32,
    reaction_left: f32,
    blink: f32,
    /// 当前动作与剩余时长（停留期轮换；交互动作会临时覆盖）。
    action: PetAction,
    act_left: f32,
    act_dur: f32,
    /// 走动方向（-1 左 / +1 右），只在 Walk/Run 里用。
    act_dir: f32,
    /// 移动动作的步态时钟（秒）。只在实际位移时才累加，
    /// 这样走路时腿一直在迈（不再出现"平移但不动脚"）。
    gait_t: f32,
    /// 上一次停留时做过哪些动作（避免连续重复同一套）。
    last_action: PetAction,

    desk_pos: (f32, f32),
    desk_vel: (f32, f32),
    grab_off: (f32, f32),
    pet_alpha: f32,
    scale_pt: f32,

    ball_center: (f32, f32),
    ball_radius: f32,

    cands: Vec<Rect>,
    roam_idle: f32,
    roam_cool: f32,
    roam_from: (f32, f32),
    roam_target: (f32, f32),
    roam_ctrl: (f32, f32),
    roam_t: f32,
    roam_dur: f32,
    /// 沿窗口边框的路线：(x, y, 0=走 / 1=爬)。最后一个是停靠点。
    roam_path: Vec<(f32, f32, u8)>,
    /// 当前锁定的目标窗口（跟着它走：窗口被拖动时重排航线）
    roam_rect: Option<Rect>,
    /// 当前这一段（走 / 跳）的起点、长度与进度（跳跃用抛物线，进度驱动）
    leg_from: (f32, f32),
    leg_len: f32,
    leg_t: f32,
    /// 当前走到第几个航点。
    roam_idx: usize,
    /// 出球后的"先演一组动作"剩余时长（>0 时不开始走）。
    pre_act_left: f32,
    /// 路上随机停顿的剩余时长。
    roam_pause: f32,
    /// 本次桌面移动的步速（pt/s）。
    roam_speed: f32,
    /// 指针是否停在宠物身上（悬停交互）。
    hover: bool,
    /// 悬停交互两段动作之间的停顿剩余时长。
    hover_gap: f32,
    dock_left: f32,
    fail_streak: u32,
    /// 起漫游的次数（测试与日志用）。
    pub roam_count: u32,
    /// `DA_PET_KIND` 强制某一只时置真：切景不再改 kind。
    force_kind: bool,
    hide_left: f32,
    /// `DA_PET_CYCLE_FAST=1`：把分钟级周期压成秒级，联调/验收用。
    fast: bool,
    light: (f32, f32, f32),
    glow: [f32; 3],
    rng: SplitMix64,
}

impl PetSim {
    pub fn new(seed: u64) -> Self {
        let mut rng = SplitMix64::new(seed);
        let absent = rng.range(consts::ABSENT_MIN, consts::ABSENT_MAX);
        let kind = PetKind::Deer;
        let mut sim = Self {
            kind,
            state: PetState::Absent,
            enabled: true,
            paused: false,
            t: 0.0,
            state_t: 0.0,
            absent_left: absent,
            stay_left: 0.0,
            enter_dur: 3.0,
            enter_left_side: false,
            side_pref: None,
            ball_pos: anchor_q(kind),
            ball_scale: 1.0,
            ball_alpha: 0.0,
            walk_phase: 0.0,
            look: (0.0, 0.0),
            mirror: 1.0,
            squash: 1.0,
            breath: 0.0,
            reaction_left: 0.0,
            blink: 0.0,
            action: PetAction::Idle,
            act_left: 0.0,
            act_dur: 1.0,
            act_dir: 1.0,
            gait_t: 0.0,
            last_action: PetAction::Idle,
            desk_pos: (0.0, 0.0),
            desk_vel: (0.0, 0.0),
            grab_off: (0.0, 0.0),
            pet_alpha: 0.0,
            scale_pt: 64.0,
            ball_center: (500.0, 500.0),
            ball_radius: 125.0,
            cands: Vec::new(),
            roam_idle: consts::ROAM_IDLE_MIN,
            roam_cool: 0.0,
            roam_from: (0.0, 0.0),
            roam_path: Vec::new(),
            roam_rect: None,
            leg_from: (0.0, 0.0),
            leg_len: 0.0,
            leg_t: 0.0,
            roam_idx: 0,
            roam_target: (0.0, 0.0),
            roam_ctrl: (0.0, 0.0),
            roam_t: 0.0,
            roam_dur: 1.0,
            pre_act_left: 0.0,
            roam_pause: 0.0,
            roam_speed: consts::WALK_PT_MIN,
            hover: false,
            hover_gap: 0.0,
            dock_left: 0.0,
            fail_streak: 0,
            roam_count: 0,
            force_kind: false,
            hide_left: 0.0,
            fast: false,
            light: (1.0, 0.0, 0.0),
            glow: [0.0, 0.0, 0.0],
            rng,
        };
        sim.apply_debug_hooks();
        sim
    }

    /// 调试钩子（开发文档 §11）。只读环境变量，不影响默认行为。
    fn apply_debug_hooks(&mut self) {
        let env = |k: &str| std::env::var(k).ok();
        if env("DA_PET_CYCLE_FAST").map(|v| v != "0").unwrap_or(false) {
            self.fast = true;
            self.absent_left = self.rng.range(5.0, 10.0);
        }
        match env("DA_PET_PHASE").as_deref() {
            Some("stay") => {
                self.state = PetState::InBall;
                self.ball_pos = anchor_q(self.kind);
                self.ball_alpha = 1.0;
                self.stay_left = self.stay_timeout();
            }
            Some("enter") => {
                self.absent_left = 0.0;
                self.begin_enter();
            }
            Some("leave") => {
                self.state = PetState::Leaving;
                self.ball_pos = anchor_q(self.kind);
                self.ball_alpha = 1.0;
                self.enter_dur = self.rng.range(consts::WALK_MIN, consts::WALK_MAX);
            }
            _ => {}
        }
        if let Some(raw) = env("DA_PET_SCENE").and_then(|v| v.parse::<u8>().ok()) {
            self.kind = PetKind::for_scene(raw);
        }
        if let Some(raw) = env("DA_PET_KIND").and_then(|v| v.parse::<usize>().ok()) {
            if raw < PetKind::ALL.len() {
                self.kind = PetKind::ALL[raw];
                self.force_kind = true;
            }
        }
        // `DA_PET_DETACH=x,y`：跳过"从球里拖出来"这一步，直接把这小只放到桌面上开始漫游。
        // 自动化验收用（模拟拖拽不可靠），不设这个变量时行为完全不变。
        if let Some(raw) = env("DA_PET_DETACH") {
            let v: Vec<f32> = raw.split(',').filter_map(|t| t.trim().parse().ok()).collect();
            if v.len() == 2 {
                self.state = PetState::Free;
                self.state_t = 0.0;
                self.desk_pos = (v[0], v[1]);
                self.pet_alpha = 1.0;
                self.ball_alpha = 0.0;
                self.act_left = 120.0;
                self.act_dur = 1.0;
                self.pre_act_left = 0.0;
                self.action = PetAction::Idle;
            }
        }
    }

    fn stay_timeout(&mut self) -> f32 {
        if self.fast {
            self.rng.range(20.0, 40.0)
        } else {
            self.rng.range(consts::STAY_MIN, consts::STAY_MAX)
        }
    }

    fn absent_timeout(&mut self) -> f32 {
        if self.fast {
            self.rng.range(5.0, 10.0)
        } else {
            self.rng.range(consts::ABSENT_MIN, consts::ABSENT_MAX)
        }
    }

    // ---- 外部设置 ----

    pub fn set_scene(&mut self, scene: u8) {
        // `DA_PET_KIND=0..5` 强制某一只（联调单只造型/颜色用，盖住切景逻辑）
        if self.force_kind {
            return;
        }
        let kind = PetKind::for_scene(scene);
        let changed = kind != self.kind;
        self.kind = kind;
        if !changed {
            return;
        }
        // 切景：新景若在空窗，把剩余时间压到 3–6s（需求 §6.1 规则 4）。
        if self.state == PetState::Absent {
            self.absent_left = self
                .rng
                .range(consts::SCENE_WARP_MIN, consts::SCENE_WARP_MAX);
        }
        if self.state.is_ball() {
            self.ball_alpha = 0.0;
            self.state = PetState::Absent;
            self.state_t = 0.0;
            self.absent_left = self
                .rng
                .range(consts::SCENE_WARP_MIN, consts::SCENE_WARP_MAX);
        }
        if self.state.is_desk() {
            // 桌面那只保持不变形；回家后再变（需求 §6.6）。这里只记 kind，等回球。
        }
    }

    /// 当前动作（调试/测试用）。
    pub fn action(&self) -> PetAction {
        self.action
    }

    pub fn act_dur(&self) -> f32 {
        self.act_dur
    }

    pub fn set_kind(&mut self, kind: PetKind) {
        self.kind = kind;
        self.ball_pos = (self.ball_pos.0, anchor_q(kind).1);
    }

    pub fn kind(&self) -> PetKind {
        self.kind
    }
    pub fn state(&self) -> PetState {
        self.state
    }

    /// 开发期强制进入球内停留态，供 iOS/自动化截图验证使用；不改变默认周期。
    pub fn debug_force_stay(&mut self) {
        self.state = PetState::InBall;
        self.ball_pos = anchor_q(self.kind);
        self.ball_alpha = 1.0;
        self.stay_left = self.stay_timeout();
        self.state_t = 0.0;
    }

    pub fn enabled(&self) -> bool {
        self.enabled
    }
    pub fn set_enabled(&mut self, on: bool) {
        self.enabled = on;
        if !on {
            self.state = PetState::Hidden;
            self.ball_alpha = 0.0;
            self.pet_alpha = 0.0;
        }
    }
    pub fn set_paused(&mut self, paused: bool) {
        self.paused = paused;
    }
    pub fn set_scale_pt(&mut self, px: f32) {
        self.scale_pt = px.clamp(32.0, 96.0);
    }
    pub fn scale_pt(&self) -> f32 {
        self.scale_pt
    }
    /// 壳每帧告知球心与半径（屏幕 pt），用于吸附与 bbox。
    /// 球在屏幕上的左右位置决定入场方向：球在右半边就从右边入场（向左走）。
    pub fn set_side_pref(&mut self, from_right: Option<bool>) {
        self.side_pref = from_right;
    }

    pub fn set_ball(&mut self, center: (f32, f32), radius: f32) {
        self.ball_center = center;
        self.ball_radius = radius.max(1.0);
    }
    pub fn set_candidates(&mut self, cands: &[Rect]) {
        if std::env::var("DA_PET_LOG").is_ok() {
            eprintln!("[cands] n={} {:?}", cands.len(), &cands[..cands.len().min(12)]);
        }
        self.cands.clear();
        self.cands.extend_from_slice(&cands[..cands.len().min(64)]);
        self.follow_roam_window();
    }

    /// 正在朝某扇窗走（或停在它上面）时，如果这扇窗被拖走了，就按新位置重排航线。
    /// 窗口列表每秒刷一次，靠"中心最近 + 尺寸接近"认出还是同一扇窗。
    fn follow_roam_window(&mut self) {
        if !matches!(self.state, PetState::Roaming | PetState::Docking) {
            return;
        }
        let Some(old) = self.roam_rect else { return };
        if self.cands.is_empty() {
            return;
        }
        let oc = (old.mid_x(), old.y + old.h * 0.5);
        let mut best: Option<(f32, Rect)> = None;
        for c in &self.cands {
            let cc = (c.mid_x(), c.y + c.h * 0.5);
            let d = ((cc.0 - oc.0).powi(2) + (cc.1 - oc.1).powi(2)).sqrt();
            // 尺寸差太多就不是同一扇窗
            let size_ok = (c.w - old.w).abs() < old.w * 0.5 + 40.0
                && (c.h - old.h).abs() < old.h * 0.5 + 40.0;
            if size_ok && best.map(|(bd, _)| d < bd).unwrap_or(true) {
                best = Some((d, *c));
            }
        }
        let Some((d, nr)) = best else { return };
        // 太远说明这扇窗关了/找不到，不动它
        if d > 600.0 {
            return;
        }
        let moved = (nr.x - old.x).abs() > 1.0
            || (nr.y - old.y).abs() > 1.0
            || (nr.w - old.w).abs() > 1.0
            || (nr.h - old.h).abs() > 1.0;
        if !moved {
            return;
        }
        self.roam_rect = Some(nr);
        self.roam_target = (nr.x + 26.0, nr.top() - 2.0);
        // 按新位置的这栋房子重新规划屋顶路线（可能要多跳一次）
        let idx = self
            .cands
            .iter()
            .enumerate()
            .min_by(|(_, a), (_, b)| {
                let da = (a.mid_x() - nr.mid_x()).abs() + (a.top() - nr.top()).abs();
                let db = (b.mid_x() - nr.mid_x()).abs() + (b.top() - nr.top()).abs();
                da.partial_cmp(&db).unwrap_or(std::cmp::Ordering::Equal)
            })
            .map(|(i, _)| i)
            .unwrap_or(0);
        self.roam_path = self.roof_route(idx);
        self.roam_idx = 0;
        self.leg_from = self.desk_pos;
        self.leg_len = 0.0;
        self.leg_t = 0.0;
        self.roam_pause = 0.0;
        if self.state == PetState::Docking {
            // 停靠期间窗被拖走：跟过去，别僵在原地
            self.state = PetState::Roaming;
            self.state_t = 0.0;
            self.dock_left = 0.0;
            self.start_action(PetAction::Walk);
        }
    }
    /// 从环境抄光照：白天权重、夜色权重、色温，以及晨昏光色。
    /// 口径与球 shader 的 `day / night / twilight` 一致，避免同一只动物在两个画布上色差。
    pub fn set_light(&mut self, env: &EnvironmentState) {
        let day = env.daylight.clamp(0.0, 1.0);
        let alt = env.sun_altitude;
        let night = 1.0 - (alt / 10.0).clamp(0.0, 1.0);
        let warmth = ((env.temperature - 10.0) / 25.0).clamp(0.0, 1.0);
        let twilight = (-(alt / 9.0).powi(2)).exp() * (1.0 - ((alt - 6.0) / 20.0).clamp(0.0, 1.0));
        self.light = (day, night, warmth);
        self.glow = [0.98 * twilight, 0.47 * twilight, 0.22 * twilight];
    }

    pub fn look_at(&mut self, dir: (f32, f32)) {
        self.look = (dir.0.clamp(-1.0, 1.0), dir.1.clamp(-1.0, 1.0));
    }

    // ---- 查询 ----

    /// 球内命中：以脚底锚点为中心的一个椭圆（需求里的"提前量"）。
    pub fn hit_ball(&self, qx: f32, qy: f32) -> bool {
        if !self.state.is_ball() || self.ball_alpha < 0.35 {
            return false;
        }
        let w = self.kind.ball_width_q();
        let dx = (qx - self.ball_pos.0) / (w * 0.55);
        let dy = (qy - self.ball_pos.1) / (w * 0.45);
        dx * dx + dy * dy <= 1.0
    }

    /// 桌面宠物 bbox（屏幕 pt）。壳的 16ms 轮询用它先做矩形粗筛。
    pub fn bbox(&self) -> Rect {
        if !self.state.is_desk() || self.pet_alpha < 0.05 {
            return Rect::new(0.0, 0.0, 0.0, 0.0);
        }
        let w = self.scale_pt * consts::DESK_BOOST;
        Rect::new(
            self.desk_pos.0 - w * 0.5,
            self.desk_pos.1 - w * 0.06,
            w,
            w * 1.02,
        )
    }

    /// 桌面命中：bbox 粗筛后按"躯干椭圆"精筛。透明区（尾巴、腿缝）不吃事件。
    pub fn hit_desk(&self, x: f32, y: f32) -> bool {
        if !self.state.is_desk() || self.pet_alpha < 0.05 {
            return false;
        }
        let w = self.scale_pt * consts::DESK_BOOST;
        let dx = (x - self.desk_pos.0) / (w * 0.52);
        let dy = (y - self.desk_pos.1) / (w * 1.02);
        // 脚底在 desk_pos，身体在上方
        dy > -0.22 && dy < 1.0 && dx * dx + (dy - 0.45).powi(2) / 0.36 <= 1.25
    }

    /// 拖出后指针还在动、但手势仍归球窗：只更新桌面位置并报告"是否需要建宠窗"。
    /// 返回 true 表示已进入桌面段（壳应确保宠窗存在并显示）。
    pub fn follow_desk(&mut self, x: f32, y: f32) -> bool {
        match self.state {
            PetState::Detaching | PetState::Free | PetState::DragFree => {
                self.desk_pos = (x, y);
                self.mirror = if x >= self.ball_center.0 { 1.0 } else { -1.0 };
                true
            }
            _ => false,
        }
    }

    /// 球内拖着动物但没越阈值就松手：原地回滚到锚点。
    pub fn cancel_ball_drag(&mut self) {
        if self.state == PetState::DragInBall {
            self.state = PetState::InBall;
            self.state_t = 0.0;
            self.ball_pos = anchor_q(self.kind);
            self.ball_alpha = 1.0;
            self.squash = 0.94;
        }
    }

    /// 右键「换一只」：只换造型，不动当前状态。
    pub fn cycle_kind(&mut self) {
        self.kind = self.kind.next();
    }

    /// 球内缩放（1 = 正常，入场时 <1）。
    pub fn ball_scale(&self) -> f32 {
        self.ball_scale
    }

    pub fn ball_alpha(&self) -> f32 {
        self.ball_alpha
    }
    pub fn pet_alpha(&self) -> f32 {
        self.pet_alpha
    }

    /// 球内位置（q），供渲染与命中。
    pub fn ball_pos(&self) -> (f32, f32) {
        self.ball_pos
    }
    pub fn desk_pos(&self) -> (f32, f32) {
        self.desk_pos
    }

    // ---- 输入 ----

    /// 球内按下：命中则进入拖动。返回是否吃下这次手势。
    pub fn begin_ball_drag(&mut self, qx: f32, qy: f32) -> bool {
        if !self.hit_ball(qx, qy) {
            return false;
        }
        self.state = PetState::DragInBall;
        self.state_t = 0.0;
        self.grab_off = (self.ball_pos.0 - qx, self.ball_pos.1 - qy);
        true
    }

    pub fn drag_ball(&mut self, qx: f32, qy: f32) {
        if self.state != PetState::DragInBall {
            return;
        }
        let p = (qx + self.grab_off.0, qy + self.grab_off.1);
        let r = (p.0 * p.0 + p.1 * p.1).sqrt();
        let limit = 1.26;
        if r > limit {
            self.ball_pos = (p.0 / r * limit, p.1 / r * limit);
        } else {
            self.ball_pos = p;
        }
        self.mirror = if p.0 >= 0.0 { 1.0 } else { -1.0 };
        self.squash = 0.96;
    }

    /// 球内拖动是否已越过出球阈值（壳据此发起交接）。
    pub fn should_detach(&self) -> bool {
        if self.state != PetState::DragInBall {
            return false;
        }
        let r = (self.ball_pos.0.powi(2) + self.ball_pos.1.powi(2)).sqrt();
        r > consts::DETACH_R
    }

    /// 交接出球：`screen` 是当前指针对应的屏幕点（脚底锚点）。
    pub fn detach_to(&mut self, screen: (f32, f32)) {
        self.state = PetState::Detaching;
        self.state_t = 0.0;
        self.desk_pos = screen;
        self.desk_vel = (0.0, 0.0);
        self.pet_alpha = 0.0;
    }

    /// 桌面按下：命中则开始拖动。
    pub fn begin_desk_drag(&mut self, x: f32, y: f32) -> bool {
        let b = self.bbox();
        let hit = x >= b.x - 6.0
            && x <= b.x + b.w + 6.0
            && y >= b.y - 6.0
            && y <= b.y + b.h + 6.0;
        if !hit || !self.state.is_desk() {
            return false;
        }
        self.state = PetState::DragFree;
        self.state_t = 0.0;
        self.grab_off = (self.desk_pos.0 - x, self.desk_pos.1 - y);
        true
    }

    pub fn drag_desk(&mut self, x: f32, y: f32) {
        if self.state != PetState::DragFree {
            return;
        }
        let target = (x + self.grab_off.0, y + self.grab_off.1);
        self.desk_vel = (
            (target.0 - self.desk_pos.0) * 6.0,
            (target.1 - self.desk_pos.1) * 6.0,
        );
        self.mirror = if target.0 >= self.desk_pos.0 { 1.0 } else { -1.0 };
        self.squash = 1.03;
    }

    /// 松手。落在球内 → 吸附回家；否则落地并排下一次漫游。
    pub fn end_desk_drag(&mut self, x: f32, y: f32) {
        if self.state != PetState::DragFree {
            return;
        }
        self.desk_pos = (x + self.grab_off.0, y + self.grab_off.1);
        let d = ((self.desk_pos.0 - self.ball_center.0).powi(2)
            + (self.desk_pos.1 - self.ball_center.1).powi(2))
        .sqrt();
        if d < self.ball_radius * consts::ATTACH_R {
            self.attach();
            return;
        }
        self.state = PetState::Free;
        self.state_t = 0.0;
        self.squash = 0.88;
        self.grab_off = (0.0, 0.0);
        self.pre_act_left = 0.0;
        self.roam_idle = self.rng.range(2.0, 5.0);
    }

    /// 吸附回家（双击 / 右键 / 拖回球边）。
    pub fn attach(&mut self) {
        self.state = PetState::Attaching;
        self.state_t = 0.0;
        self.ball_alpha = 0.0;
        self.pet_alpha = 1.0;
    }

    pub fn go_home(&mut self) {
        if self.state.is_desk() {
            self.attach();
        }
    }

    pub fn click(&mut self) {
        if self.state == PetState::InBall || self.state == PetState::Entering {
            self.reaction_left = 0.4;
            // 交互动作：跳一跳 / 转圈 交替，做完接着演原来的那一套
            let next = if self.last_action == PetAction::Hop {
                PetAction::Spin
            } else {
                PetAction::Hop
            };
            self.start_action(next);
        }
    }

    /// 停留期随机挑一个动作（`kind.actions()` 已经按权重排好）。
    fn pick_action(&mut self) {
        let set = self.kind.actions();
        if set.is_empty() {
            return;
        }
        let mut pick = set[self.rng.below(set.len())];
        if pick == self.last_action && set.len() > 1 {
            // 连着两次一样就顺延一个
            pick = set[(self.rng.below(set.len()) + 1) % set.len()];
        }
        self.start_action(pick);
    }

    /// 挑一个"原地"动作（不含走/跑），桌面段落脚、路上歇脚都用它。
    fn pick_rest_action(&mut self) -> PetAction {
        let set = self.kind.actions();
        let rest: Vec<PetAction> = set.iter().copied().filter(|a| !a.is_moving()).collect();
        let pool: &[PetAction] = if rest.is_empty() { set } else { &rest };
        if pool.is_empty() {
            return PetAction::Idle;
        }
        let mut pick = pool[self.rng.below(pool.len())];
        if pick == self.last_action && pool.len() > 1 {
            pick = pool[(self.rng.below(pool.len()) + 1) % pool.len()];
        }
        pick
    }

    fn start_action(&mut self, action: PetAction) {
        let (lo, hi) = action.duration_range();
        self.action = action;
        self.act_dur = if self.fast {
            // 联调时压到 2–4 秒，别等半天
            (lo * 0.35).clamp(1.2, 3.0)
        } else {
            self.rng.range(lo, hi.max(lo + 0.01))
        };
        self.act_left = self.act_dur;
        self.last_action = action;
        if action.is_moving() {
            // 走动方向：离球心近就往远处走，避免一直贴边
            self.act_dir = if self.ball_pos.0 > 0.08 {
                -1.0
            } else if self.ball_pos.0 < -0.08 {
                1.0
            } else if self.rng.unit() < 0.5 {
                -1.0
            } else {
                1.0
            };
            self.mirror = if self.act_dir >= 0.0 { 1.0 } else { -1.0 };
        }
    }

    /// 指针进入/离开宠物（壳每帧按命中结果上报，只在变化时调用）。
    ///
    /// 悬停期间播一组"逗猫"动作（小跳 / 舔爪 / 扑 / 咬 / 哈气），
    /// 一段演完停 0.3–0.9s 再挑下一段；指针离开就结束这套，回到原来的节奏。
    pub fn set_hover(&mut self, on: bool) {
        if self.hover == on {
            return;
        }
        self.hover = on;
        if on {
            // 已经停一会儿的话立刻来一个，否则让当前动作演完再来
            self.hover_gap = if self.state == PetState::Free || self.state == PetState::Docking {
                self.rng.range(0.0, 0.18)
            } else {
                0.0
            };
            // 悬停时不往外走
            self.roam_idle = self.roam_idle.max(1.0);
            self.pre_act_left = 0.0;
        } else {
            self.hover_gap = 0.0;
        }
    }

    /// 悬停中是否由 hover 序列接管动作（Free / Docking 且没在走）。
    fn hover_takeover(&self) -> bool {
        self.hover && matches!(self.state, PetState::Free | PetState::Docking)
    }

    /// 悬停动作池：用户的指定清单。
    fn pick_hover_action(&mut self) -> PetAction {
        const POOL: [PetAction; 6] = [
            PetAction::Hop,
            PetAction::Graze,
            PetAction::Spin,
            PetAction::Bite,
            PetAction::Hiss,
            PetAction::Pace,
        ];
        let mut pick = POOL[self.rng.below(POOL.len())];
        if pick == self.last_action {
            pick = POOL[(self.rng.below(POOL.len()) + 1) % POOL.len()];
        }
        pick
    }

    fn tick_hover(&mut self, dt: f32) {
        if self.hover_gap > 0.0 {
            self.hover_gap -= dt;
            self.action = PetAction::Idle;
            self.act_left = 0.0;
            if self.hover_gap <= 0.0 {
                let a = self.pick_hover_action();
                self.start_action(a);
            }
            return;
        }
        self.act_left -= dt;
        if self.act_left <= 0.0 {
            // 一段演完，停一下再来
            self.hover_gap = self.rng.range(consts::HOVER_GAP_MIN, consts::HOVER_GAP_MAX);
            self.action = PetAction::Idle;
            self.act_left = 0.0;
        }
    }

    /// 「藏起来 1 小时」。
    pub fn hide(&mut self) {
        self.state = PetState::Hidden;
        self.state_t = 0.0;
        self.hide_left = consts::HIDE;
        self.ball_alpha = 0.0;
        self.pet_alpha = 0.0;
    }

    pub fn cancel_hide(&mut self) {
        if self.state == PetState::Hidden {
            self.state = PetState::Absent;
            self.state_t = 0.0;
            self.absent_left = self.rng.range(0.0, 60.0);
        }
    }

    // ---- 时间 ----

    pub fn tick(&mut self, dt_ms: u32) {
        if !self.enabled || self.paused {
            return;
        }
        let dt = dt_ms as f32 / 1000.0;
        self.t += dt;
        self.state_t += dt;
        self.blink = (self.blink + dt * 0.9) % 6.28;
        if self.reaction_left > 0.0 {
            self.reaction_left = (self.reaction_left - dt).max(0.0);
        }
        // 步态速度跟着动作走：跑起来腿快一倍多
        let gait_rate = match self.action {
            PetAction::Run => 9.0,
            PetAction::Walk => 4.2,
            PetAction::Graze => 1.4,
            _ => 2.2,
        };
        self.walk_phase = (self.walk_phase + dt * gait_rate) % 6.28;
        // 真的在位移的那几个状态才推进步态时钟
        if matches!(
            self.state,
            PetState::Entering | PetState::Leaving | PetState::Roaming | PetState::Returning
        ) || self.action == PetAction::Pace
        {
            self.gait_t += dt;
        }
        self.breath = (self.breath + dt * 0.25 * 6.28) % 6.28;
        self.squash = lerp(self.squash, 1.0, dt * 8.0);
        self.roam_cool = (self.roam_cool - dt).max(0.0);

        match self.state {
            PetState::Absent => {
                self.absent_left -= dt;
                if self.absent_left <= 0.0 {
                    self.begin_enter();
                }
            }
            PetState::Entering => {
                let p = if self.enter_dur > 0.0 {
                    self.state_t / self.enter_dur
                } else {
                    1.0
                };
                let from = self.enter_from();
                let to = anchor_q(self.kind);
                let e = ease_in_out(p);
                // 右上 → 场中：走一条略带弧度的路（先横后落），像真的在走，不是直线平移
                self.ball_pos = bezier(
                    from,
                    (from.0 - 0.22, to.1 + (from.1 - to.1) * 0.55),
                    to,
                    e,
                );
                // 由远及近：缩放从小长到 1，线性推进（每帧都在变大，肉眼看得出来）
                self.ball_scale = lerp(
                    consts::ENTER_SCALE_FROM,
                    1.0,
                    ease_in_out(p.clamp(0.0, 1.0)),
                );
                // 朝向跟着位移方向，保证"朝前走"
                let dx = self.ball_pos.0 - from.0;
                self.mirror = if dx >= 0.0 { 1.0 } else { -1.0 };
                self.action = PetAction::Walk;
                self.ball_alpha = lerp(0.0, 1.0, (p * 4.0).min(1.0));
                if p >= 1.0 {
                    self.state = PetState::InBall;
                    self.state_t = 0.0;
                    self.stay_left = self.stay_timeout();
                    self.ball_pos = to;
                    self.ball_scale = 1.0;
                    self.ball_alpha = 1.0;
                    self.pick_action();
                }
            }
            PetState::InBall => {
                self.stay_left -= dt;
                // 动作轮换：到点换下一个（同一只不会连着两次一样）
                self.act_left -= dt;
                if self.act_left <= 0.0 {
                    self.pick_action();
                }
                // 走/跑时在球内左右踱，撞到边界掉头
                if self.action.is_moving() {
                    let speed = if self.action == PetAction::Run { 0.22 } else { 0.085 };
                    self.ball_pos.0 += self.act_dir * speed * dt;
                    if self.ball_pos.0 > 0.40 {
                        self.ball_pos.0 = 0.40;
                        self.act_dir = if self.enter_left_side { 1.0 } else { -1.0 };
                    } else if self.ball_pos.0 < -0.40 {
                        self.ball_pos.0 = -0.40;
                        self.act_dir = 1.0;
                    }
                    self.mirror = if self.act_dir >= 0.0 { 1.0 } else { -1.0 };
                }
                if self.action == PetAction::Look {
                    self.look.0 = (self.t * 0.9).sin();
                }
                if self.stay_left <= 0.0 {
                    self.state = PetState::Leaving;
                    self.state_t = 0.0;
                    self.enter_dur = self.rng.range(consts::WALK_MIN, consts::WALK_MAX);
                    // 出场也是"走出去"
                    self.start_action(PetAction::Walk);
                    self.act_dir = if self.enter_left_side { 1.0 } else { -1.0 };
                    self.mirror = if self.act_dir >= 0.0 { 1.0 } else { -1.0 };
                }
            }
            PetState::Leaving => {
                let p = if self.enter_dur > 0.0 {
                    self.state_t / self.enter_dur
                } else {
                    1.0
                };
                let from = anchor_q(self.kind);
                let to = self.exit_to();
                // 退场也是走过去：先抬脚离场，再沿地面前往球边
                self.ball_pos = bezier(
                    from,
                    (from.0 + (to.0 - from.0) * 0.5, from.1 + 0.06),
                    to,
                    ease_in_out(p),
                );
                // 越走越远，轻微缩小
                self.ball_scale = lerp(1.0, 0.86, p.clamp(0.0, 1.0));
                self.action = PetAction::Walk;
                self.mirror = if to.0 >= from.0 { 1.0 } else { -1.0 };
                let r = (self.ball_pos.0.powi(2) + self.ball_pos.1.powi(2)).sqrt();
                // 越过球边即消失，不做淡出（需求 §6.1）。
                self.ball_alpha = if r > 1.0 { 0.0 } else { 1.0 };
                if p >= 1.0 {
                    self.state = PetState::Absent;
                    self.state_t = 0.0;
                    self.ball_alpha = 0.0;
                    self.ball_scale = 1.0;
                    self.absent_left = self.absent_timeout();
                }
            }
            PetState::DragInBall => { /* 位置由 drag_ball 驱动 */ }
            PetState::Detaching => {
                let p = ease_out_cubic(self.state_t / consts::DETACH);
                self.pet_alpha = lerp(0.0, 1.0, (p * 2.0).min(1.0));
                self.ball_alpha = lerp(1.0, 0.0, (self.state_t / 0.12).min(1.0));
                if self.state_t >= consts::DETACH {
                    // 松手时落在球边附近：不真的出球，直接吸附回去（需求 §6.3 回球阈值）。
                    let d = ((self.desk_pos.0 - self.ball_center.0).powi(2)
                        + (self.desk_pos.1 - self.ball_center.1).powi(2))
                    .sqrt();
                    if d < self.ball_radius * consts::ATTACH_R {
                        self.attach();
                        return;
                    }
                    self.state = PetState::Free;
                    self.state_t = 0.0;
                    self.pet_alpha = 1.0;
                    self.ball_alpha = 0.0;
                    // 刚落桌：2–5s 内就该演一组动作，然后走去前台窗口
                    self.roam_idle = self.rng.range(2.0, 5.0);
                }
            }
            PetState::Free => {
                self.ball_alpha = 0.0;
                if self.hover_takeover() {
                    self.roam_idle = self.roam_idle.max(1.0);
                    self.tick_hover(dt);
                    return;
                }
                self.roam_idle -= dt;
                if self.pre_act_left > 0.0 {
                    // 松手后先演一组随机动作，演完再出发
                    self.pre_act_left -= dt;
                    self.act_left -= dt;
                    if self.act_left <= 0.0 {
                        let a = self.pick_rest_action();
                        self.start_action(a);
                    }
                    if self.pre_act_left <= 0.0 && !self.start_roam() {
                        self.fail_streak += 1;
                        self.roam_cool = if self.fail_streak >= 3 { 600.0 } else { 30.0 };
                        self.roam_idle = self.rng.range(consts::ROAM_IDLE_MIN, consts::ROAM_IDLE_MAX);
                    }
                } else if self.roam_idle <= 0.0 && self.roam_cool <= 0.0 {
                    // 无鼠标操作：先做一组随机动作（3–6.5s），不是直接平移走人
                    self.pre_act_left = self.rng.range(consts::PRE_ACT_MIN, consts::PRE_ACT_MAX);
                    let a = self.pick_rest_action();
                    self.start_action(a);
                }
            }
            PetState::DragFree => {
                self.ball_alpha = 0.0;
            }
            PetState::Roaming => {
                if self.hover {
                    // 悬停：就地停下，切成自由态交给 hover 序列（指针离开后重新规划路线）
                    self.state = PetState::Free;
                    self.state_t = 0.0;
                    self.roam_pause = 0.0;
                    self.roam_idle = self.rng.range(consts::ROAM_IDLE_MIN, consts::ROAM_IDLE_MAX);
                    self.tick_hover(dt);
                    return;
                }
                if self.roam_pause > 0.0 {
                    // 路上停一下做动作
                    self.roam_pause -= dt;
                    self.act_left -= dt;
                    if self.act_left <= 0.0 {
                        let a = self.pick_rest_action();
                        self.start_action(a);
                    }
                } else {
                    // 航点两种：0 = 在"屋顶/边框"上走；1 = 跳到下一栋房子的屋顶
                    let (tx, ty, mode) = if self.roam_idx < self.roam_path.len() {
                        let (a, b, m) = self.roam_path[self.roam_idx];
                        (a, b, m)
                    } else {
                        (self.roam_target.0, self.roam_target.1, 0)
                    };
                    if self.leg_len <= 0.0 {
                        let d = ((tx - self.desk_pos.0).powi(2) + (ty - self.desk_pos.1).powi(2)).sqrt();
                        self.leg_from = self.desk_pos;
                        self.leg_len = d.max(0.001);
                        self.leg_t = 0.0;
                    }
                    let speed = if mode == 1 { self.roam_speed * 1.45 } else { self.roam_speed };
                    self.leg_t = (self.leg_t + speed * dt / self.leg_len).min(1.0);
                    let t = self.leg_t;
                    let x = lerp(self.leg_from.0, tx, t);
                    let mut y = lerp(self.leg_from.1, ty, t);
                    if mode == 1 {
                        // 抛物线：起跳先高后落（跨屋顶时看着像蹦过去）
                        y += consts::JUMP_ARC * 4.0 * t * (1.0 - t);
                        self.action = PetAction::Jump;
                        // 让动画进度跟着飞行进度走（否则 act_p 会卡在 0，像定格平移）
                        self.act_dur = 1.0;
                        self.act_left = (1.0 - t).max(0.0);
                    } else {
                        self.action = PetAction::Walk;
                    }
                    self.desk_pos = (x, y);
                    if (tx - self.desk_pos.0).abs() > 0.5 {
                        self.mirror = if tx >= self.leg_from.0 { 1.0 } else { -1.0 };
                    }
                    // 走的时候随机歇脚；空中不歇
                    if mode == 0 && self.rng.unit() < dt * consts::ROAM_PAUSE_CHANCE {
                        self.roam_pause = self.rng.range(consts::ROAM_PAUSE_MIN, consts::ROAM_PAUSE_MAX);
                        let a = self.pick_rest_action();
                        self.start_action(a);
                    }
                    if t >= 1.0 {
                        self.desk_pos = (tx, ty);
                        self.leg_from = (tx, ty);
                        self.leg_len = 0.0;
                        self.leg_t = 0.0;
                        if self.roam_idx + 1 < self.roam_path.len() {
                            self.roam_idx += 1;
                            self.start_action(PetAction::Walk);
                        } else {
                            self.state = PetState::Docking;
                            self.state_t = 0.0;
                            self.dock_left = consts::DOCK_STAY;
                            let a = self.pick_rest_action();
                            self.start_action(a);
                        }
                    }
                }
            }
            PetState::Returning => {
                let (tx, ty) = self.roam_target;
                let dx = tx - self.desk_pos.0;
                let dy = ty - self.desk_pos.1;
                let dist = (dx * dx + dy * dy).sqrt();
                if dist <= 3.0 {
                    self.state = PetState::Attaching;
                    self.state_t = 0.0;
                    self.ball_alpha = 0.0;
                    self.pet_alpha = 1.0;
                } else {
                    let step = (self.roam_speed * dt).min(dist);
                    self.desk_pos.0 += dx / dist * step;
                    self.desk_pos.1 += dy / dist * step;
                    self.action = PetAction::Run;
                    self.mirror = if dx >= 0.0 { 1.0 } else { -1.0 };
                }
            }
            PetState::Docking => {
                if self.hover_takeover() {
                    // 悬停时先别走，停留计时也一起按住
                    self.tick_hover(dt);
                    return;
                }
                self.dock_left -= dt;
                self.act_left -= dt;
                if self.act_left <= 0.0 {
                    let a = self.pick_rest_action();
                    self.start_action(a);
                }
                if self.dock_left <= 0.0 {
                    self.begin_return();
                }
            }
            PetState::Attaching => {
                let p = ease_out_cubic(self.state_t / consts::ATTACH);
                self.pet_alpha = lerp(1.0, 0.0, p);
                self.ball_pos = anchor_q(self.kind);
                self.ball_alpha = lerp(0.0, 1.0, (self.state_t / 0.12).min(1.0));
                if self.state_t >= consts::ATTACH {
                    self.state = PetState::InBall;
                    self.state_t = 0.0;
                    self.pet_alpha = 0.0;
                    self.ball_alpha = 1.0;
                    self.desk_pos = (self.ball_center.0, self.ball_center.1);
                    // 回家后重开停留计时（需求 §6.1 规则 5）。
                    self.stay_left = self.stay_timeout();
                }
            }
            PetState::Hidden => {
                if !self.enabled {
                    return;
                }
                self.hide_left -= dt;
                if self.hide_left <= 0.0 {
                    self.state = PetState::Absent;
                    self.state_t = 0.0;
                    self.absent_left = self.rng.range(0.0, 180.0);
                    self.fail_streak = 0;
                }
            }
        }
    }

    fn begin_enter(&mut self) {
        self.state = PetState::Entering;
        self.state_t = 0.0;
        self.enter_dur = self.rng.range(consts::WALK_MIN, consts::WALK_MAX);
        // 默认从球的右上方向入场；球在屏幕左半边时才镜像到左上
        self.enter_left_side = match self.side_pref {
            Some(from_right) => !from_right,
            None => false,
        };
        self.ball_pos = self.enter_from();
        self.ball_scale = consts::ENTER_SCALE_FROM;
        self.ball_alpha = 0.0;
        // 入场就是"走进来"：走动动作 + 由小长到正常，方向朝球心
        self.start_action(PetAction::Walk);
        self.act_dir = if self.enter_left_side { 1.0 } else { -1.0 };
        self.mirror = self.act_dir;
    }

    /// 入场起点：球的右上方向内侧（不是球外），配合缩放到 1 做出"由远及近"。
    /// 模型朝 +X（右），所以从右上往左下走；`mirror` 由 tick 里按实际位移方向给。
    fn enter_from(&self) -> (f32, f32) {
        // 默认从球的右上方向内侧走入场中；球本身在屏幕左半边时镜像到左上
        let (x, y) = consts::ENTER_Q;
        if self.enter_left_side {
            (-x, y)
        } else {
            (x, y)
        }
    }

    fn exit_to(&self) -> (f32, f32) {
        let a = anchor_q(self.kind);
        // 与入场相反的一侧走出球，避免"原路退回"
        let x = if self.enter_left_side {
            consts::OUTSIDE_R
        } else {
            -consts::OUTSIDE_R
        };
        (x, a.1)
    }

    /// 出发去"当前前台窗口"的左上角。
    /// `cands` 由 `CGWindowListCopyWindowInfo` 按前后顺序给出，第 0 个就是最前面的窗口。
    fn start_roam(&mut self) -> bool {
        if self.cands.is_empty() {
            return false;
        }
        // 选一栋"房子"：按到屋顶线的距离取最近的那栋（不依赖谁在前台，也不随机挑远的）
        let me = self.desk_pos;
        let mut order: Vec<usize> = (0..self.cands.len()).collect();
        order.sort_by(|&a, &b| {
            roof_line_dist(me, &self.cands[a])
                .partial_cmp(&roof_line_dist(me, &self.cands[b]))
                .unwrap_or(std::cmp::Ordering::Equal)
        });
        let cur = self.on_roof_index();
        let mut ti = order[0];
        if Some(ti) == cur && order.len() > 1 {
            // 已经站在这栋屋顶上了，就去第二近的那栋
            ti = order[1];
        }
        let r = self.cands[ti];
        self.roam_rect = Some(r);
        // 停靠点：站在屋顶左端，脚尖压在窗顶
        let target = (r.x + 26.0, r.top() - 2.0);
        self.roam_from = self.desk_pos;
        self.roam_target = target;
        self.roam_ctrl = target;
        self.roam_t = 0.0;
        self.roam_path = self.roof_route(ti);
        self.roam_idx = 0;
        self.leg_from = self.desk_pos;
        self.leg_len = 0.0;
        self.leg_t = 0.0;
        if std::env::var("DA_PET_LOG").is_ok() {
            eprintln!(
                "[roam] from=({:.0},{:.0}) target=({:.0},{:.0}) w={:.0} h={:.0} cands={} route={:?}",
                self.roam_from.0, self.roam_from.1, target.0, target.1, r.w, r.h,
                self.cands.len(), self.roam_path
            );
        }
        let first = self.roam_path.first().copied().unwrap_or((target.0, target.1, 0));
        let dist = ((first.0 - self.desk_pos.0).powi(2) + (first.1 - self.desk_pos.1).powi(2)).sqrt();
        self.roam_dur = (dist / 90.0).clamp(1.0, 30.0);
        self.roam_speed = self.rng.range(consts::WALK_PT_MIN, consts::WALK_PT_MAX);
        self.roam_pause = 0.0;
        self.state = PetState::Roaming;
        self.state_t = 0.0;
        self.fail_streak = 0;
        self.roam_count += 1;
        self.start_action(PetAction::Walk);
        self.mirror = if first.0 >= self.desk_pos.0 { 1.0 } else { -1.0 };
        true
    }

    /// 现在是不是真的站在某栋屋顶上（不在任何屋顶上 → None）。
    fn on_roof_index(&self) -> Option<usize> {
        self.cands.iter().position(|r| {
            (self.desk_pos.1 - r.top()).abs() <= 30.0
                && self.desk_pos.0 >= r.x - 20.0
                && self.desk_pos.0 <= r.x + r.w + 20.0
        })
    }

    /// 这只会往哪栋"房子"去：站在谁家屋顶上就是谁，否则取最近的一栋。
    fn building_of(&self) -> Option<usize> {
        if self.cands.is_empty() {
            return None;
        }
        if let Some(i) = self.on_roof_index() {
            return Some(i);
        }
        self.cands
            .iter()
            .enumerate()
            .min_by(|(_, a), (_, b)| {
                roof_line_dist(self.desk_pos, a)
                    .partial_cmp(&roof_line_dist(self.desk_pos, b))
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
            .map(|(i, _)| i)
    }

    /// 从 a 的屋顶能不能直接跳到 b 的屋顶（间隙与落差都别太大）。
    fn roof_reach(&self, a: usize, b: usize) -> bool {
        let (ra, rb) = (self.cands[a], self.cands[b]);
        let gap = (ra.x - (rb.x + rb.w)).max(rb.x - (ra.x + ra.w)).max(0.0);
        let drop = (rb.top() - ra.top()).abs();
        gap <= consts::ROOF_GAP && drop <= consts::ROOF_DROP
    }

    /// 规划"在屋顶之间跑跳"的路线：0 = 屋顶上走，1 = 蹦到下一栋。
    /// 能直接跳到目标就跳；跳不到就找一栋"可跳且离目标最近"的中转。
    fn roof_route(&self, ti: usize) -> Vec<(f32, f32, u8)> {
        let mut out: Vec<(f32, f32, u8)> = Vec::new();
        if self.cands.is_empty() {
            return out;
        }
        let mut cur = self.building_of().unwrap_or(ti);
        // 起步如果压根不在任何屋顶上（刚拖出来/在桌面上），先蹦上要去的这栋屋顶。
        // 之前只在 while 里判断，一旦 cur == ti 就整段跳过，结果从桌面斜着飘上去。
        let on_any_roof = self.cands.iter().any(|r| {
            (self.desk_pos.1 - r.top()).abs() <= 30.0
                && self.desk_pos.0 >= r.x - 20.0
                && self.desk_pos.0 <= r.x + r.w + 20.0
        });
        if !on_any_roof {
            let r = self.cands[cur];
            let jx = self
                .desk_pos
                .0
                .clamp(r.x + 16.0, (r.x + r.w - 16.0).max(r.x + 16.0));
            out.push((jx, r.top() - 2.0, 1));
        }
        let mut guard = 0;
        while cur != ti && guard < 4 {
            guard += 1;
            let mut next = ti;
            if !self.roof_reach(cur, ti) {
                // 先找"能一步跳到、且离目标最近"的中转；一个都没有就退而求其次，
                // 挑离目标最近的另一栋（哪怕这一跳远一点，也别一口气飞两千点）
                let mut best: Option<(f32, usize)> = None;
                let mut best_any: Option<(f32, usize)> = None;
                for j in 0..self.cands.len() {
                    if j == cur || j == ti {
                        continue;
                    }
                    let d = (self.cands[j].mid_x() - self.cands[ti].mid_x()).abs()
                        + (self.cands[j].top() - self.cands[ti].top()).abs();
                    if self.roof_reach(cur, j) && best.map(|(bd, _)| d < bd).unwrap_or(true) {
                        best = Some((d, j));
                    }
                    if best_any.map(|(bd, _)| d < bd).unwrap_or(true) {
                        best_any = Some((d, j));
                    }
                }
                if let Some((_, j)) = best.or(best_any) {
                    next = j;
                }
            }
            let a = self.cands[cur];
            let b = self.cands[next];
            // 在自家屋顶走到"能覆盖落点"的位置
            let jx = b.mid_x().clamp(a.x + 16.0, (a.x + a.w - 16.0).max(a.x + 16.0));
            // 还在地上（没站上 cur 的屋顶）→ 先蹦上屋顶，别从桌面斜着飘上去
            let on_cur_roof = (self.desk_pos.1 - a.top()).abs() <= 30.0
                && self.desk_pos.0 >= a.x - 20.0
                && self.desk_pos.0 <= a.x + a.w + 20.0;
            if out.is_empty() && !on_cur_roof {
                out.push((jx, a.top() - 2.0, 1));
            } else {
                out.push((jx, a.top() - 2.0, 0));
            }
            // 蹦到对面屋顶
            let lx = jx.clamp(b.x + 16.0, (b.x + b.w - 16.0).max(b.x + 16.0));
            out.push((lx, b.top() - 2.0, 1));
            cur = next;
        }
        let t = self.cands[ti];
        out.push(((t.x + 26.0).clamp(t.x + 8.0, t.x + t.w - 8.0), t.top() - 2.0, 0));
        out
    }

    /// 规划"沿窗口边框走"的路线。
    ///
    /// 1. 先把宠物最近的一条边找出来，落到边框上（这一段是直线走过去）；
    /// 2. 再沿周长绕到停靠点，绕过拐角时直接换边；
    /// 3. 水平边 = 走，竖直边 = 爬（`ClimbMove`），这样看起来像贴着窗口框移动，而不是斜穿桌面。
    fn border_route(&self, r: Rect, target: (f32, f32)) -> Vec<(f32, f32, u8)> {
        let w = r.w.max(1.0);
        let h = r.h.max(1.0);
        let per = 2.0 * (w + h);
        let sx = |v: f32| v.clamp(r.x, r.x + w);
        let sy = |v: f32| v.clamp(r.y, r.y + h);
        let p = self.desk_pos;
        // 四条边上的投影点，以及对应的周长参数 s（顺时针：底→右→顶→左）
        let mut best = (f32::MAX, 0.0f32);
        let cand = [
            (sx(p.0), r.y, sx(p.0) - r.x),                       // 底边
            (r.x + w, sy(p.1), w + (sy(p.1) - r.y)),             // 右边
            (sx(p.0), r.top(), w + h + (r.x + w - sx(p.0))),     // 顶边
            (r.x, sy(p.1), 2.0 * w + h + (r.top() - sy(p.1))),   // 左边
        ];
        for (x, y, s0) in cand {
            let d = ((p.0 - x).powi(2) + (p.1 - y).powi(2)).sqrt();
            if d < best.0 {
                best = (d, s0);
            }
        }
        let s_entry = best.1;
        // 停靠点落在哪条边上，就取那条边的周长参数（停靠点在顶边，但别写死）
        let s_target = if (target.1 - r.top()).abs() < 4.0 {
            w + h + (r.x + w - target.0).clamp(0.0, w)
        } else if (target.1 - r.y).abs() < 2.0 {
            (target.0 - r.x).clamp(0.0, w)
        } else if (target.0 - (r.x + w)).abs() < 2.0 {
            w + (target.1 - r.y).clamp(0.0, h)
        } else {
            2.0 * w + h + (r.top() - target.1).clamp(0.0, h)
        };
        let forward = (s_target - s_entry + per) % per;
        let backward = per - forward;
        let step: f32 = if forward <= backward { 1.0 } else { -1.0 };
        let left = forward.min(backward);
        let pos_of = |s: f32| -> (f32, f32, u8) {
            let s = ((s % per) + per) % per;
            if s < w {
                (r.x + s, r.y, 0)
            } else if s < w + h {
                (r.x + w, r.y + (s - w), 1)
            } else if s < 2.0 * w + h {
                (r.x + w - (s - w - h), r.top(), 0)
            } else {
                (r.x, r.top() - (s - 2.0 * w - h), 1)
            }
        };
        // 沿周长走多远（按行进方向算，落在 [0, per)）
        let travel = |a: f32, b: f32| -> f32 {
            if step > 0.0 {
                (b - a + per) % per
            } else {
                (a - b + per) % per
            }
        };
        let mut ss = vec![s_entry];
        let mut corners = vec![w, w + h, 2.0 * w + h, per];
        corners.sort_by(|a, b| a.partial_cmp(b).unwrap());
        for c in corners {
            let d = travel(s_entry, c);
            if d > 1e-3 && d < left - 1e-3 {
                ss.push(c);
            }
        }
        ss.push(s_target);
        let mut out: Vec<(f32, f32, u8)> = Vec::new();
        for (i, s1) in ss.iter().enumerate() {
            let (x, y, _) = pos_of(*s1);
            if i == 0 {
                // 走到边框这一跳是在桌面空地上直线过去，不播爬墙
                out.push((x, y, 0));
            } else {
                // 这一段的动作由"段中点"所在的边决定：水平边走、竖直边爬
                let d = travel(ss[i - 1], *s1);
                let mid = ss[i - 1] + step * d * 0.5;
                let mode = pos_of(mid).2;
                out.push((x, y, mode));
            }
        }
        // 去掉挨得太近的重复点
        out.dedup_by(|a, b| (a.0 - b.0).abs() < 0.5 && (a.1 - b.1).abs() < 0.5);
        out
    }

    /// 2 分钟到点：跑回球边。
    fn begin_return(&mut self) {
        self.state = PetState::Returning;
        self.state_t = 0.0;
        let side = if self.desk_pos.0 >= self.ball_center.0 { 1.0 } else { -1.0 };
        // 回到球"下半部"（跟球内落脚点同高），跑过去正好落在地面，不用再往上跳
        let anchor_y = anchor_q(self.kind).1;
        let target = (
            self.ball_center.0 + self.ball_radius * 1.02 * side,
            self.ball_center.1 + self.ball_radius * anchor_y,
        );
        self.roam_from = self.desk_pos;
        self.roam_target = target;
        self.roam_t = 0.0;
        let dist = ((target.0 - self.roam_from.0).powi(2) + (target.1 - self.roam_from.1).powi(2))
            .sqrt();
        self.roam_dur = (dist / 220.0).clamp(0.8, 8.0);
        self.roam_speed = self.rng.range(consts::RUN_PT_MIN, consts::RUN_PT_MAX);
        self.roam_cool = consts::ROAM_COOLDOWN;
        self.action = PetAction::Run;
        self.mirror = if target.0 >= self.desk_pos.0 { 1.0 } else { -1.0 };
    }

    // ---- 渲染 ----

    /// 球内绘制用：把 q 坐标换算成 500px 目标画布的像素。
    pub fn pose_ball(&self, view_px: u32) -> PetPose {
        let half = view_px as f32 * 0.5;
        let unit = half; // 1q = 半径 = half
        let mut pose = self.base_pose();
        pose.view_px = [view_px as f32, view_px as f32];
        pose.origin_px = [half + self.ball_pos.0 * unit, half + self.ball_pos.1 * unit];
        pose.scale_px = self.kind.ball_width_q() * unit * self.ball_scale;
        pose.alpha = self.ball_alpha * if self.enabled { 1.0 } else { 0.0 };
        // motion=0：走球内分支（圆盘裁剪 + 深色剪影），默认值 1.0 是桌面口径。
        pose.motion = 0.0;
        pose.ground_shadow = 0.0;
        pose
    }

    /// 宠物窗绘制用：`view_pt` 是窗口尺寸（pt），`backing` 屏幕倍率，`ss` 超采样倍数。
    /// 画布是 `view_pt × backing × ss` 像素——和 `pose_ball` 一样，必须按离屏真实像素算。
    pub fn pose_window(&self, view_pt: (f32, f32), backing: f32, ss: f32) -> PetPose {
        let mut pose = self.base_pose();
        let w = view_pt.0 * backing * ss;
        let h = view_pt.1 * backing * ss;
        pose.view_px = [w, h];
        pose.origin_px = [w * 0.5, h * 0.18];
        // 桌面宠物比球内基准再放大 30%（用户口径）；窗口固定 96pt，装得下
        pose.scale_px = self.scale_pt * consts::DESK_BOOST * backing * ss;
        pose.alpha = self.pet_alpha;
        pose.motion = 1.0;
        // 桌面宠物不要影子：素材自带的贴片已经剔除，引擎这圈柔影在小窗里也糊成一坨灰块。
        // 想恢复就把它改成 1.0（Roaming 时 0.4）。
        pose.ground_shadow = 0.0;
        pose.dragging = if matches!(self.state, PetState::DragFree | PetState::DragInBall) {
            1.0
        } else {
            0.0
        };
        pose
    }

    fn base_pose(&self) -> PetPose {
        let mut pose = PetPose::default();
        pose.kind = self.kind;
        pose.time = self.t;
        pose.mirror = self.mirror;
        pose.breath = self.breath;
        pose.look = [self.look.0, self.look.1];
        pose.squash = self.squash;
        pose.body_tint = kind_tint(self.kind);
        pose.daylight = self.light.0;
        pose.night = self.light.1;
        pose.warmth = self.light.2;
        pose.glow = self.glow;
        pose.walk_phase = self.walk_phase;
        pose.blink = self.blink;
        pose.tail_phase = self.tail_phase();
        pose.action = self.action.code() as f32;
        pose.act_p = if self.action.is_moving() {
            // 移动动作：按步态时钟循环播放整段 clip。
            // 走现在也用 cat_rigged 的跑（源素材 1.5s = 一整步），跟源同速播放：
            // 走接近原生 1.40s 一圈，跑加快到 0.85s 一圈（约 1.8 倍速），否则会像贴地滑。
            let cycle = if self.action == PetAction::Run {
                0.85
            } else if self.action == PetAction::ClimbMove {
                1.70
            } else {
                1.40
            };
            (self.gait_t / cycle) % 1.0
        } else if self.action == PetAction::Pace {
            // 原地踱步：同一套循环，但猫不动地方
            (self.gait_t / 0.80) % 1.0
        } else if self.act_dur > 0.0 {
            (1.0 - self.act_left / self.act_dur).clamp(0.0, 1.0)
        } else {
            0.0
        };
        pose.squash = if self.reaction_left > 0.0 {
            self.squash + (self.reaction_left / 0.4) * 0.06
        } else {
            self.squash
        };
        pose
    }

    fn tail_phase(&self) -> f32 {
        (self.t * 0.9) % 6.28
    }

    /// 壳可以据此判断是否需要每帧渲染宠窗（需求 §9：静止停帧）。
    pub fn wants_frame(&self) -> bool {
        matches!(
            self.state,
            PetState::Entering
                | PetState::Leaving
                | PetState::DragInBall
                | PetState::Detaching
                | PetState::DragFree
                | PetState::Roaming
                | PetState::Docking
                | PetState::Returning
                | PetState::Attaching
        ) || (self.state == PetState::InBall && self.reaction_left > 0.0)
            // 桌面待机：出球后的"一组随机动作"也要动
            || (self.state == PetState::Free && self.pre_act_left > 0.0)
    }
}

fn bezier(a: (f32, f32), c: (f32, f32), b: (f32, f32), t: f32) -> (f32, f32) {
    let u = 1.0 - t;
    (
        u * u * a.0 + 2.0 * u * t * c.0 + t * t * b.0,
        u * u * a.1 + 2.0 * u * t * c.1 + t * t * b.1,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use consts::*;

    fn advance(sim: &mut PetSim, seconds: f32) {
        let steps = (seconds * 10.0).round() as u32;
        for _ in 0..steps {
            sim.tick(100);
        }
    }

    #[test]
    fn absent_duration_within_window() {
        for seed in 0..64u64 {
            let mut s = PetSim::new(seed);
            assert_eq!(s.state(), PetState::Absent);
            let mut waited = 0.0f32;
            while s.state() == PetState::Absent && waited < ABSENT_MAX * 2.0 {
                s.tick(100);
                waited += 0.1;
            }
            assert!(waited >= ABSENT_MIN - 0.1, "seed={seed} 提前入场 {waited}");
            assert!(waited <= ABSENT_MAX + 0.2, "seed={seed} 空窗超时 {waited}");
        }
    }

    #[test]
    fn anchors_sit_in_lower_quarter() {
        // 中央要留给气温/天气文字，动物只在球的下 1/4 活动。
        for kind in PetKind::ALL {
            let a = anchor_q(kind);
            assert!(a.1 <= -0.5, "{kind:?} 的锚点不在下 1/4：{}", a.1);
            let r = (a.0 * a.0 + a.1 * a.1).sqrt();
            assert!(r < 0.72, "{kind:?} 的锚点太靠球边：{r}");
        }
    }

    #[test]
    fn entry_starts_from_upper_corner_and_scales_up() {
        let mut p = PetSim::new(9);
        // 默认：球右上方向内侧走入场中，尺寸从小长到 1（由远及近）
        p.begin_enter();
        let (x, y) = p.ball_pos();
        // 入场点要在"地面附近"（猫落脚点 -0.56），不能从天上落下来
        assert!(x > 0.5 && x < 0.85 && y > -0.45 && y < -0.2, "应从右侧靠边、脚在地面高度入场: {:?}", (x, y));
        assert!(p.ball_scale() < 0.45, "入场初始应明显更小: {}", p.ball_scale());
        assert_eq!(p.action(), PetAction::Walk, "入场应当是走，不是平移");
        // 球在屏幕左半边：镜像到左上
        p.set_side_pref(Some(false));
        p.begin_enter();
        let (x, y) = p.ball_pos();
        assert!(x < -0.5 && x > -0.85 && y > -0.45 && y < -0.2, "应从左侧靠边、脚在地面高度入场，实际 {:?}", (x, y));
    }

    #[test]
    fn desk_pet_is_30_percent_bigger() {
        let mut s = PetSim::new(3);
        s.set_scale_pt(64.0);
        let pose = s.pose_window((96.0, 96.0), 2.0, 2.0);
        let want = 64.0 * consts::DESK_BOOST * 2.0 * 2.0;
        assert!((pose.scale_px - want).abs() < 0.5, "桌面应放大 30%：{} vs {}", pose.scale_px, want);
    }

    #[test]
    fn walking_plays_the_clip_instead_of_sliding() {
        let mut s = PetSim::new(5);
        s.set_ball((100.0, 100.0), 60.0);
        s.set_candidates(&[Rect::new(600.0, 400.0, 900.0, 620.0)]);
        s.detach_to((900.0, 300.0));
        // 推到 Roaming 且真的在位移
        let mut guard = 0;
        while s.state() != PetState::Roaming && guard < 400 {
            s.tick(1000);
            guard += 1;
        }
        assert_eq!(s.state(), PetState::Roaming);
        let a = s.pose_window((900.0, 300.0), 2.0, 1.0).act_p;
        advance(&mut s, 0.2);
        let b = s.pose_window((900.0, 300.0), 2.0, 1.0).act_p;
        assert!(
            (b - a).abs() > 1e-3,
            "走路时 act_p 必须在推进（不然就是平移）：{a} -> {b}"
        );
        assert!(
            (0.0..1.0).contains(&b),
            "act_p 应循环在 0..1：{b}"
        );
    }

    #[test]
    fn desk_sequence_pre_act_walk_to_front_corner_dock_then_run_home() {
        let mut s = PetSim::new(5);
        s.set_ball((100.0, 100.0), 60.0);
        // 候选按前后顺序：第 0 个是前台窗口
        let front = Rect::new(600.0, 400.0, 900.0, 620.0);
        s.set_candidates(&[front, Rect::new(200.0, 200.0, 400.0, 300.0)]);
        s.detach_to((900.0, 300.0));
        advance(&mut s, 0.3);
        assert_eq!(s.state(), PetState::Free);

        // 无鼠标操作 → 先演一组动作，再出发（不是直接平移）
        advance(&mut s, 4.0);
        assert!(
            matches!(s.state(), PetState::Free | PetState::Roaming),
            "应停在 Free 演动作或刚出发：{:?}",
            s.state()
        );

        // 走到前台窗口左上角
        let mut guard = 0;
        while s.state() != PetState::Docking && guard < 400 {
            s.tick(1000);
            guard += 1;
        }
        assert_eq!(s.state(), PetState::Docking, "应当走到并停靠");
        // 现在会从最近几栋里随机挑一栋：落点必须是"某一栋的屋顶左端"
        let other = Rect::new(200.0, 200.0, 400.0, 300.0);
        let on_some_roof = [front, other].iter().any(|r| {
            (s.desk_pos().0 - (r.x + 26.0)).abs() < 3.0
                && (s.desk_pos().1 - (r.top() - 2.0)).abs() < 3.0
        });
        assert!(on_some_roof, "应停在某栋房子的屋顶上，实际 {:?}", s.desk_pos());

        // 停 2 分钟 → 奔跑回家
        advance(&mut s, consts::DOCK_STAY + 2.0);
        assert!(
            matches!(s.state(), PetState::Returning | PetState::Attaching | PetState::InBall),
            "2 分钟后应跑回球里：{:?}",
            s.state()
        );
    }

    #[test]
    fn hover_cycles_play_actions_with_pauses() {
        let mut s = PetSim::new(5);
        s.set_kind(PetKind::Cat);
        s.set_ball((100.0, 100.0), 60.0);
        s.set_candidates(&[Rect::new(600.0, 400.0, 900.0, 620.0)]);
        s.detach_to((900.0, 300.0));
        advance(&mut s, 0.3);
        assert_eq!(s.state(), PetState::Free);

        s.set_hover(true);
        // 悬停中不会往外走
        advance(&mut s, 30.0);
        assert_eq!(s.state(), PetState::Free, "悬停时不该走开");

        // 一段时间里能演到好几种"逗猫"动作
        let pool = [PetAction::Hop, PetAction::Graze, PetAction::Spin,
                    PetAction::Bite, PetAction::Hiss];
        let mut seen: Vec<PetAction> = Vec::new();
        for _ in 0..1200 {
            s.tick(50);
            let a = s.action();
            if !seen.contains(&a) {
                seen.push(a);
            }
        }
        let hit = seen.iter().filter(|a| pool.contains(a)).count();
        assert!(hit >= 3, "悬停应轮播多段动作，实际 {:?}", seen);
        assert!(s.action() != PetAction::Walk && s.action() != PetAction::Run,
               "悬停时不该走路：{:?}", s.action());

        // 指针离开 → 恢复空闲节奏
        s.set_hover(false);
        advance(&mut s, 1.0);
        assert!(!s.action().is_moving() || s.action() == PetAction::Walk,
               "离开悬停后应回到普通节奏");
    }

    #[test]
    fn walking_and_running_hide_the_ground_shadow() {
        let mut s = PetSim::new(3);
        s.set_kind(PetKind::Cat);
        s.set_ball((100.0, 100.0), 60.0);
        s.set_candidates(&[Rect::new(600.0, 400.0, 900.0, 620.0)]);
        s.detach_to((900.0, 300.0));
        // 一路推到"正在走 / 正在跑"的状态
        let mut saw_walk = false;
        let mut saw_run = false;
        for _ in 0..4000 {
            s.tick(50);
            if s.action().is_moving() {
                let shadow = s.pose_window((96.0, 96.0), 2.0, 1.0).ground_shadow;
                assert_eq!(shadow, 0.0, "移动时不该有影子，动作 {:?}", s.action());
                match s.action() {
                    PetAction::Walk => saw_walk = true,
                    PetAction::Run => saw_run = true,
                    _ => {}
                }
            }
            if saw_walk && saw_run {
                break;
            }
        }
        assert!(saw_walk, "应见过走路");
    }

    #[test]
    fn actions_cycle_and_interaction_overrides() {
        let mut p = PetSim::new(11);
        p.set_kind(PetKind::Goose);
        p.begin_enter();
        assert_eq!(p.action(), PetAction::Walk, "入场应当是走着进来");
        p.pick_action();
        let first = p.action();
        p.pick_action();
        assert_ne!(p.action(), first, "不该连着两次同一个动作");
        // 点一下：Hop / Spin 交替，且时长很短
        p.click();
        assert!(matches!(p.action(), PetAction::Hop | PetAction::Spin));
        let a = p.action();
        assert!(p.act_dur() <= 1.5, "交互动作应当短促: {}", p.act_dur());
        p.click();
        assert_ne!(p.action(), a, "两次点击应当在 Hop/Spin 间交替");
    }

    #[test]
    fn walking_keeps_pet_inside_ball() {
        let mut p = PetSim::new(12);
        p.begin_enter();
        for _ in 0..600 {
            p.tick(16);
        }
        let x = p.ball_pos().0;
        assert!(x.abs() <= 0.41, "走动时不应越出球内活动区: {x}");
    }

    #[test]
    fn enter_reaches_anchor_and_stay_in_window() {
        let mut s = PetSim::new(7);
        advance(&mut s, ABSENT_MAX + 1.0);
        assert_eq!(s.state(), PetState::InBall);
        let anchor = anchor_q(s.kind());
        // 停留期会做动作（含走动），x 允许在活动区内游走，y 恒在锚点高度
        assert!(s.ball_pos().0.abs() <= 0.41);
        assert!((s.ball_pos().1 - anchor.1).abs() < 0.02);
        advance(&mut s, STAY_MIN + 5.0);
        assert!(matches!(
            s.state(),
            PetState::Leaving | PetState::Absent
        ));
    }

    #[test]
    fn entry_and_exit_opposite_sides() {
        let mut s = PetSim::new(11);
        advance(&mut s, ABSENT_MAX + 1.0);
        let entry = s.enter_from();
        let exit = s.exit_to();
        // 入场在球内的角上（右上/左上），出场在球外的另一侧
        assert!(
            entry.0.abs() < 1.0 && entry.1 > -0.45 && entry.1 < -0.2,
            "入场起点应贴地（不是从天上下来）：{:?}",
            entry
        );
        assert!((exit.0.abs() - OUTSIDE_R).abs() < 1e-3);
        assert_ne!(entry.0 < 0.0, exit.0 < 0.0, "出场必须与入场相反");
    }

    #[test]
    fn crossing_edge_clears_alpha_without_fade() {
        let mut s = PetSim::new(3);
        advance(&mut s, ABSENT_MAX + 6.0);
        // 快进到出场
        for _ in 0..20000 {
            s.tick(100);
            if s.state() == PetState::Leaving {
                break;
            }
        }
        assert_eq!(s.state(), PetState::Leaving);
        for _ in 0..40 {
            s.tick(100);
            let r = (s.ball_pos().0.powi(2) + s.ball_pos().1.powi(2)).sqrt();
            let p = s.pose_ball(500);
            if r > 1.0 {
                assert_eq!(p.alpha, 0.0, "越边必须立刻不可见");
            } else {
                assert!(p.alpha > 0.0);
            }
        }
    }

    #[test]
    fn scene_switch_compresses_absence() {
        let mut s = PetSim::new(5);
        s.set_scene(3);
        assert_eq!(s.kind(), PetKind::Crab);
        advance(&mut s, SCENE_WARP_MAX + 1.0);
        assert_eq!(s.state(), PetState::Entering, "切景后应在 3–6s 内入场");
    }

    #[test]
    fn pause_freezes_cycle() {
        let mut s = PetSim::new(9);
        s.set_paused(true);
        advance(&mut s, ABSENT_MAX * 3.0);
        assert_eq!(s.state(), PetState::Absent);
    }

    #[test]
    fn detach_enters_desk_and_hides_ball_animal() {
        let mut s = PetSim::new(1);
        advance(&mut s, ABSENT_MAX + 1.0);
        let pos = s.ball_pos();
        assert!(s.begin_ball_drag(pos.0, pos.1));
        assert_eq!(s.state(), PetState::DragInBall);
        s.drag_ball(1.10, -0.2);
        assert!(s.should_detach());
        s.detach_to((900.0, 500.0));
        advance(&mut s, DETACH + 0.05);
        assert_eq!(s.state(), PetState::Free);
        let p = s.pose_ball(500);
        assert_eq!(p.alpha, 0.0);
        assert!(s.pet_alpha > 0.9);
    }

    #[test]
    fn drag_back_near_ball_attaches() {
        let mut s = PetSim::new(2);
        s.set_ball((500.0, 500.0), 125.0);
        advance(&mut s, ABSENT_MAX + 1.0);
        s.begin_ball_drag(0.0, -0.3);
        s.drag_ball(1.2, -0.3);
        s.detach_to((700.0, 520.0));
        advance(&mut s, DETACH + 0.05);
        assert!(s.begin_desk_drag(700.0, 520.0));
        s.drag_desk(500.0, 500.0);
        s.end_desk_drag(500.0, 500.0);
        assert_eq!(s.state(), PetState::Attaching);
        advance(&mut s, ATTACH + 0.05);
        assert_eq!(s.state(), PetState::InBall);
    }

    #[test]
    fn roaming_follows_the_window_border_and_climbs_vertical_edges() {
        let mut s = PetSim::new(21);
        // 窗口在宠物右上方；桌面坐标左下原点
        let win = Rect::new(600.0, 300.0, 400.0, 300.0);
        s.set_candidates(&[win]);
        s.desk_pos = (200.0, 150.0);
        let path = s.border_route(win, (win.x + 26.0, win.top() - 2.0));
        assert!(path.len() >= 3, "路线应至少三段（进场 + 沿边框）：{:?}", path);
        // 第一个点必须落在窗口边框上（不是随便斜穿过去）
        let (x0, y0, _) = path[0];
        let on_edge = (x0 - win.x).abs() < 1.0
            || (x0 - (win.x + win.w)).abs() < 1.0
            || (y0 - win.y).abs() < 1.0
            || (y0 - win.top()).abs() < 1.0;
        assert!(on_edge, "第一个航点应在边框上：{:?}", (x0, y0));
        // 路线里必须出现"爬"（竖直边）
        assert!(path.iter().any(|p| p.2 == 1), "竖直边应使用爬墙动作：{:?}", path);
        // 沿边框的每一步都必须贴着某条边或横平竖直
        for w in path.windows(2) {
            let (a, b) = (w[0], w[1]);
            let same_x = (a.0 - b.0).abs() < 0.01;
            let same_y = (a.1 - b.1).abs() < 0.01;
            assert!(same_x || same_y || (a.0 - win.x).abs() < 1.0, "应沿边框移动：{:?} -> {:?}", a, b);
        }
    }

    #[test]
    fn roam_targets_nearest_window_without_focus() {
        let mut s = PetSim::new(31);
        // 远的窗排在最前（模拟"前台是别的 App"），近的窗排在后面
        let far = Rect::new(1600.0, 700.0, 600.0, 400.0);
        let near = Rect::new(320.0, 420.0, 500.0, 300.0);
        s.set_candidates(&[far, near]);
        s.desk_pos = (200.0, 400.0);
        assert!(s.start_roam(), "有候选就该出发");
        assert_eq!(s.roam_rect, Some(near), "应挑离自己最近的窗口，而不是列表第一个");
    }

    #[test]
    fn roam_replans_when_window_is_dragged_away() {
        let mut s = PetSim::new(32);
        let win = Rect::new(600.0, 400.0, 900.0, 620.0);
        s.set_candidates(&[win]);
        s.desk_pos = (300.0, 300.0);
        assert!(s.start_roam());
        assert_eq!(s.state(), PetState::Roaming);
        let before = s.roam_target;
        // 窗被拖到右上
        let moved = Rect::new(1100.0, 700.0, 900.0, 620.0);
        s.set_candidates(&[moved]);
        assert_ne!(s.roam_target, before, "窗口被拖走时应重排目标点");
        assert_eq!(s.roam_rect, Some(moved));
        assert_eq!(s.roam_idx, 0, "航点要从当前位置重新开始");
        assert!(!s.roam_path.is_empty());
        // 新路线的第一个点应该落在新窗口的边框上
        let (x0, y0, _) = s.roam_path[0];
        // 屋顶航点会比 top 低 2pt（脚尖压在窗顶），所以给 3pt 容差
        let on_edge = (x0 - moved.x).abs() < 3.0
            || (x0 - (moved.x + moved.w)).abs() < 3.0
            || (y0 - moved.y).abs() < 3.0
            || (y0 - moved.top()).abs() < 3.0;
        assert!(on_edge, "重排后第一点应贴新窗口边框：{:?}", (x0, y0));
    }

    #[test]
    fn rooftop_route_hops_between_windows_and_lands_on_roofs() {
        let mut s = PetSim::new(41);
        // 三栋"房子"，屋顶高度递增，彼此有水平间隙
        let a = Rect::new(100.0, 200.0, 500.0, 400.0); // 顶 600
        let b = Rect::new(700.0, 260.0, 500.0, 400.0); // 顶 660
        let c = Rect::new(1300.0, 320.0, 500.0, 400.0); // 顶 720
        s.set_candidates(&[a, b, c]);
        // 站在 a 的屋顶上，去 c
        s.desk_pos = (200.0, a.top() - 2.0);
        assert_eq!(s.building_of(), Some(0), "站在 a 的屋顶上就该认为自己在 a");
        let path = s.roof_route(2);
        assert!(path.iter().filter(|p| p.2 == 1).count() >= 1, "跨楼应至少跳一次：{:?}", path);
        // 每个跳跃落点都必须落在某栋屋顶平面上
        for p in path.iter().filter(|p| p.2 == 1) {
            let ok = [a, b, c].iter().any(|r| {
                (p.1 - (r.top() - 2.0)).abs() < 3.0 && p.0 >= r.x - 1.0 && p.0 <= r.x + r.w + 1.0
            });
            assert!(ok, "跳跃落点应在屋顶上：{:?}", p);
        }
        // 最后一定停在 c 的屋顶左端
        let last = *path.last().unwrap();
        assert!((last.1 - (c.top() - 2.0)).abs() < 1e-3, "终点应在 c 的屋顶：{:?}", last);
        assert!((last.0 - (c.x + 26.0)).abs() < 6.0, "终点应在 c 左端：{:?}", last);
    }

    #[test]
    fn rooftop_route_uses_intermediate_building_when_gap_too_big() {
        let mut s = PetSim::new(42);
        // 远端那栋远超 ROOF_GAP，中间必须借 a 或 b 中转
        let far = Rect::new(3000.0, 300.0, 500.0, 400.0);
        let mid = Rect::new(1500.0, 300.0, 500.0, 400.0);
        let near = Rect::new(300.0, 300.0, 500.0, 400.0);
        s.set_candidates(&[near, mid, far]);
        s.desk_pos = (400.0, near.top() - 2.0);
        let path = s.roof_route(2);
        let jumps = path.iter().filter(|p| p.2 == 1).count();
        assert!(jumps >= 2, "距离过远应中转，至少两次跳：{:?}", path);
    }

    #[test]
    fn roam_needs_candidates_and_cools_down() {
        let mut s = PetSim::new(4);
        advance(&mut s, ABSENT_MAX + 1.0);
        s.begin_ball_drag(0.0, -0.3);
        s.detach_to((600.0, 400.0));
        advance(&mut s, DETACH + 0.05);
        // 没有候选：不应进入 Roaming
        advance(&mut s, ROAM_IDLE_MAX + 5.0);
        assert_ne!(s.state(), PetState::Roaming);

        s.set_candidates(&[Rect::new(200.0, 300.0, 500.0, 300.0)]);
        s.roam_cool = 0.0;
        advance(&mut s, ROAM_IDLE_MAX + 5.0);
        assert!(s.roam_count >= 1, "有候选时应开始漫游，实际 {:?}", s.state());
    }

    #[test]
    fn hide_counts_down_then_returns_to_absence() {
        let mut s = PetSim::new(6);
        s.hide();
        assert_eq!(s.state(), PetState::Hidden);
        advance(&mut s, HIDE - 5.0);
        assert_eq!(s.state(), PetState::Hidden);
        advance(&mut s, 10.0);
        assert_eq!(s.state(), PetState::Absent);
        assert_eq!(s.pose_ball(500).alpha, 0.0);
    }

    #[test]
    fn hit_test_only_when_visible() {
        let mut s = PetSim::new(8);
        assert!(!s.hit_ball(0.0, -0.3), "空窗期不该命中");
        advance(&mut s, ABSENT_MAX + 1.0);
        let a = s.ball_pos();
        assert!(s.hit_ball(a.0, a.1));
        assert!(!s.hit_ball(a.0 + 0.5, a.1));
    }

    #[test]
    fn pose_scales_with_unit() {
        let s = PetSim::new(0);
        let pose = s.pose_ball(500);
        assert!((pose.scale_px - s.kind().ball_width_q() * 250.0).abs() < 1e-3);
        assert_eq!(pose.view_px, [500.0, 500.0]);
    }
}

