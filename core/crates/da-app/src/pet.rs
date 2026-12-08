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
    /// 漫游终点离屏幕底边的距离。
    pub const GOAL_EDGE: f32 = 26.0;
    /// 漫游终点再往屏内缩的量（用户：目标太靠边，向右挪 200pt）。
    pub const GOAL_INSET: f32 = 226.0;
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
    /// 相关随机游走（ltraj 风格）参数：
    /// `rel.angle ~ wrappedNormal(0, CRW_TURN_SD)`，转向偏置朝下一航点，保证一路向前；
    /// `dist ~ Gamma(shape=2, scale=mean/2)`，均值就是本帧的步行位移。
    pub const CRW_TURN_SD: f32 = 0.42;
    pub const CRW_GUIDE_GAIN: f32 = 0.38;
    pub const CRW_MAX_TURN: f32 = 0.85;
    /// 步进投影：屋顶段允许的垂直抖动（pt），跳跃/下落段为 0（严格走抛物线）。
    pub const CRW_ROOF_JITTER: f32 = 1.6;
    /// 单步步长夹在均值的这个倍数区间，防卡住/瞬移。
    pub const CRW_STEP_MIN: f32 = 0.30;
    pub const CRW_STEP_MAX: f32 = 2.20;
    /// 球内踱步用同一套 ltraj CRW，但转角更小、引导更强：球只有 20px，
    /// 转太大就会看成原地打转；靠近边缘时提前把目标方向掉头。
    pub const BALL_CRW_TURN_SD: f32 = 0.34;
    pub const BALL_CRW_GUIDE_GAIN: f32 = 0.55;
    pub const BALL_CRW_MAX_TURN: f32 = 0.70;
    /// 球内活动区（q），到 ±0.30 就开始预备掉头，±0.40 硬夹。
    pub const BALL_CRW_TURN_AT: f32 = 0.30;
    pub const BALL_CRW_X_LIMIT: f32 = 0.40;
    /// 到达对角后随机演几段 idle，再转向球。
    pub const ARRIVE_IDLE_MIN: u32 = 1;
    pub const ARRIVE_IDLE_MAX: u32 = 3;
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

/// 把角度折进 (-π, π]：ltraj 里的 `rel.angle` 口径。
fn wrap_angle(a: f32) -> f32 {
    (a + std::f32::consts::PI).rem_euclid(std::f32::consts::TAU) - std::f32::consts::PI
}

/// 从 `from` 转到 `to` 的最短转角。
fn angle_delta(from: f32, to: f32) -> f32 {
    wrap_angle(to - from)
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
    /// 屏幕尺寸（pt，左下原点）。目标用"球的反方向屏幕底角"，需要它。
    screen: (f32, f32),
    /// 本次漫游的终点（球反方向的屏幕底角）。
    roam_goal: (f32, f32),
    /// 松手后往窗口上沿掉落的剩余时长（>0 时 Free 里只做自由落体）。
    drop_left: f32,
    drop_dur: f32,
    drop_from: (f32, f32),
    drop_to: (f32, f32),
    /// 出球后的"先演一组动作"剩余时长（>0 时不开始走）。
    pre_act_left: f32,
    /// 路上随机停顿的剩余时长。
    roam_pause: f32,
    /// 本次桌面移动的步速（pt/s）。
    roam_speed: f32,
    /// CRW 当前绝对方向 `abs.angle`（弧度，屏幕坐标 y 向上）。
    crw_heading: f32,
    /// CRW 上一步的转向角 `rel.angle`（弧度）。
    crw_rel_angle: f32,
    /// 球内踱步自己的 abs.angle / rel.angle（与桌面段互不干扰）。
    ball_crw_heading: f32,
    ball_crw_rel_angle: f32,
    /// 到达对角后剩余 idle 段数；归零后转向球。
    arrival_idle_left: u32,
    /// idle 演完，头部/身体已锁定朝向球。
    face_ball: bool,
    /// 全屏舞台模式：松手后不往“窗口上沿”掉，保留用户拖到的位置。
    stage_mode: bool,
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
            screen: (1280.0, 720.0),
            roam_goal: (0.0, 0.0),
            drop_left: 0.0,
            drop_dur: 0.0,
            drop_from: (0.0, 0.0),
            drop_to: (0.0, 0.0),
            roam_target: (0.0, 0.0),
            roam_ctrl: (0.0, 0.0),
            roam_t: 0.0,
            roam_dur: 1.0,
            pre_act_left: 0.0,
            roam_pause: 0.0,
            roam_speed: consts::WALK_PT_MIN,
            crw_heading: 0.0,
            crw_rel_angle: 0.0,
            ball_crw_heading: 0.0,
            ball_crw_rel_angle: 0.0,
            arrival_idle_left: 0,
            face_ball: false,
            stage_mode: false,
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
            let v: Vec<f32> = raw
                .split(',')
                .filter_map(|t| t.trim().parse().ok())
                .collect();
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
                // 跟"松手"走同一条路：先掉到最近那扇窗的上沿（方便验收掉落效果）
                self.begin_drop();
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

    /// 舞台宠物跑完一轮回到球里/透明时，需要重新放回舞台继续随机走动。
    pub fn stage_needs_roam(&self) -> bool {
        if !self.stage_mode {
            return false;
        }
        if !self.state.is_desk() || self.pet_alpha < 0.05 {
            return true;
        }
        // 拖到没有“屋顶”的位置后 start_roam 可能连续失败进入长冷却，舞台直接重置回屋顶。
        self.state == PetState::Free && self.roam_cool > 1.0
    }
    /// iOS 全屏舞台：不走球内停留，直接放到屏幕下方的一条“屋顶”上，
    /// 之后沿用桌面版同一套 CRW / 随机动作状态机。
    pub fn force_stage_roam(&mut self) -> bool {
        self.stage_mode = true;
        if self.start_roam() {
            // 正常流程里是 Entering 阶段把 alpha 推到 1；舞台直接进 Roaming，
            // 这里补上，否则 AI 在走但完全透明。
            self.pet_alpha = 1.0;
            self.ball_alpha = 0.0;
            return true;
        }
        let Some(rect) = self.cands.first().copied() else {
            return false;
        };
        self.roam_rect = Some(rect);
        self.desk_pos = (rect.mid_x(), rect.top());
        self.state = PetState::Roaming;
        self.state_t = 0.0;
        self.pet_alpha = 1.0;
        self.ball_alpha = 0.0;
        self.arrival_idle_left = 0;
        self.face_ball = false;
        self.start_action(PetAction::Idle);
        true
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
            eprintln!(
                "[cands] n={} {:?}",
                cands.len(),
                &cands[..cands.len().min(24)]
            );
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
            self.arrival_idle_left = 0;
            self.face_ball = false;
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

    /// 相关随机游走的 `rel.angle`：包裹正态分布 N(0, sd²) mod 2π。
    /// Box–Muller 取一个高斯样本再折进 (-π, π]，比 von Mises 采样便宜，
    /// 且 sd 较小时与 von Mises(mu=0, kappa≈1/sd²) 几乎同形。
    fn wrapped_normal(&mut self, sd: f32) -> f32 {
        let u1 = self.rng.unit().max(1e-7);
        let u2 = self.rng.unit();
        let z = (-2.0 * u1.ln()).sqrt() * (std::f32::consts::TAU * u2).cos();
        wrap_angle(z * sd)
    }

    /// 相关随机游走的 `dist`：Gamma(shape=2, scale=mean/2)，均值 = mean。
    /// shape=2 的 Erlang 采样就是两个均匀数乘积的 -ln，CV=1/√2：
    /// 步长忽长忽短，但不会像均匀随机那样一步冲出去。
    fn gamma_step(&mut self, mean: f32) -> f32 {
        let u1 = self.rng.unit().max(1e-7);
        let u2 = self.rng.unit().max(1e-7);
        let s = -0.5 * (u1 * u2).ln();
        (s * mean).clamp(mean * consts::CRW_STEP_MIN, mean * consts::CRW_STEP_MAX)
    }

    /// 到点 idle 演完后：身体/头转向球所在的边。
    /// 模型默认朝 +X，`mirror = +1` 面向右；2D shader 的 `look` 是局部坐标，
    /// 镜像后会翻向屏幕的另一侧，所以乘一次 `mirror` 才是“朝屏幕上的球”。
    fn face_toward_ball(&mut self) {
        let side = if self.ball_center.0 >= self.desk_pos.0 {
            1.0
        } else {
            -1.0
        };
        self.mirror = side;
        self.look = (side * self.mirror, 0.0);
    }

    /// 调试/测试用：当前轨迹的 `abs.angle` 与上一步 `rel.angle`。
    pub fn crw_state(&self) -> (f32, f32) {
        (self.crw_heading, self.crw_rel_angle)
    }

    /// 球内踱步的 `abs.angle` / `rel.angle`（与桌面段分开）。
    pub fn ball_crw_state(&self) -> (f32, f32) {
        (self.ball_crw_heading, self.ball_crw_rel_angle)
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

    /// 桌面放大系数：鹿和牛体积大，用户要求球外再放大 50%。
    fn desk_boost(&self) -> f32 {
        match self.kind {
            PetKind::Deer | PetKind::Goose => consts::DESK_BOOST * 1.5,
            _ => consts::DESK_BOOST,
        }
    }

    /// 屏幕尺寸（pt）。壳在每次布局时同步。
    pub fn set_screen(&mut self, w: f32, h: f32) {
        if w > 1.0 && h > 1.0 {
            self.screen = (w, h);
        }
    }

    /// 桌面宠物 bbox（屏幕 pt）。壳的 16ms 轮询用它先做矩形粗筛。
    pub fn bbox(&self) -> Rect {
        if !self.state.is_desk() || self.pet_alpha < 0.05 {
            return Rect::new(0.0, 0.0, 0.0, 0.0);
        }
        let w = self.scale_pt * self.desk_boost();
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
        let w = self.scale_pt * self.desk_boost();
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
    pub fn screen(&self) -> (f32, f32) {
        self.screen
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
        let hit = x >= b.x - 6.0 && x <= b.x + b.w + 6.0 && y >= b.y - 6.0 && y <= b.y + b.h + 6.0;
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
        self.mirror = if target.0 >= self.desk_pos.0 {
            1.0
        } else {
            -1.0
        };
        self.squash = 1.03;
    }

    /// 舞台拖动松手：拖动过程中 `follow_desk` 已经把位置放在指针处，
    /// 这里直接收尾，不再叠加一次 grab_off 造成跳动。
    pub fn end_stage_drag(&mut self) {
        if self.state != PetState::DragFree {
            return;
        }
        self.state = PetState::Free;
        self.state_t = 0.0;
        self.squash = 0.88;
        self.grab_off = (0.0, 0.0);
        self.desk_vel = (0.0, 0.0);
        self.pre_act_left = 0.0;
        self.roam_idle = self.rng.range(2.0, 5.0);
        self.drop_left = 0.0;
        self.action = PetAction::Idle;
        self.act_left = 0.0;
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
        if self.stage_mode {
            // 舞台没有真实窗口：停在用户拖到的位置，之后从这里继续随机走动。
            self.drop_left = 0.0;
            self.desk_vel = (0.0, 0.0);
            self.action = PetAction::Idle;
            self.act_left = 0.0;
            return;
        }
        // 松手后先往最近一扇窗的上沿掉下去（用户口径：落在窗口上沿，不是悬在半空）
        self.begin_drop();
    }

    /// 离脚底最近的那扇窗的"上沿落点"：x 夹进窗的跨度，y 压在 top 上。
    fn nearest_roof_point(&self, x: f32, y: f32) -> Option<(f32, f32)> {
        let mut best: Option<(f32, (f32, f32))> = None;
        for i in 0..self.cands.len() {
            let r = self.cands[i];
            // 被前面窗口压住的那截屋顶看不见，掉上去会像嵌在人家身子里
            let Some(lx) = self.clamp_roof_x(i, x) else {
                continue;
            };
            let land = (lx, r.top() - 2.0);
            let d = ((land.0 - x).powi(2) + (land.1 - y).powi(2)).sqrt();
            if best.map(|(bd, _)| d < bd).unwrap_or(true) {
                best = Some((d, land));
            }
        }
        best.map(|(_, p)| p)
    }

    /// 开始"掉到窗口上沿"：从当前位置落到最近的那扇窗顶（没有窗口就落回原地）。
    fn begin_drop(&mut self) {
        let from = self.desk_pos;
        let Some(to) = self.nearest_roof_point(from.0, from.1) else {
            self.drop_left = 0.0;
            return;
        };
        let dy = (from.1 - to.1).abs();
        // 只差一点点就别演了，免得看着像"抽搐一下"
        if dy < 2.0 && (from.0 - to.0).abs() < 2.0 {
            self.desk_pos = to;
            self.drop_left = 0.0;
            return;
        }
        self.drop_from = from;
        self.drop_to = to;
        self.drop_dur = (0.18 + (dy / 900.0)).clamp(0.18, 0.7);
        self.drop_left = self.drop_dur;
        self.desk_vel = (0.0, 0.0);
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

    /// 舞台/桌面直达形象被点一下：从悬停动作池里随机挑一个，立刻演。
    /// 和球内 `click` 的 Hop/Spin 交替区分开，这里更“随机”。
    pub fn poke(&mut self) {
        if !self.state.is_desk() || self.pet_alpha < 0.05 {
            return;
        }
        const POOL: [PetAction; 6] = [
            PetAction::Hop,
            PetAction::Graze,
            PetAction::Spin,
            PetAction::Bite,
            PetAction::Hiss,
            PetAction::Pace,
        ];
        let mut pick = POOL[self.rng.below(POOL.len())];
        if pick == self.last_action && POOL.len() > 1 {
            pick = POOL[(self.rng.below(POOL.len()) + 1) % POOL.len()];
        }
        self.reaction_left = 0.6;
        self.start_action(pick);
        // 漫游段每帧会把动作改回 Walk；点一下时先原地停住，把随机动作演完。
        if self.state == PetState::Roaming {
            self.roam_pause = self.act_dur.max(1.0);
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
                self.ball_pos = bezier(from, (from.0 - 0.22, to.1 + (from.1 - to.1) * 0.55), to, e);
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
                    // 球内 CRW 的初始 abs.angle 跟着这次选到的踱步方向。
                    self.ball_crw_heading = if self.act_dir >= 0.0 {
                        0.0
                    } else {
                        std::f32::consts::PI
                    };
                    self.ball_crw_rel_angle = 0.0;
                }
            }
            PetState::InBall => {
                self.stay_left -= dt;
                // 动作轮换：到点换下一个（同一只不会连着两次一样）
                self.act_left -= dt;
                if self.act_left <= 0.0 {
                    self.pick_action();
                }
                // 走/跑时按 ltraj CRW 踱步：rel.angle ~ wrappedNormal + 朝活动方向的
                // 引导偏置，dist ~ Gamma(2)；靠近边缘提前掉头，一路向前而不是原地打转。
                if self.action.is_moving() {
                    let speed = if self.action == PetAction::Run {
                        0.22
                    } else {
                        0.085
                    };
                    let step = self.gamma_step(speed * dt);
                    let target_h = if self.ball_pos.0 > consts::BALL_CRW_TURN_AT {
                        std::f32::consts::PI
                    } else if self.ball_pos.0 < -consts::BALL_CRW_TURN_AT {
                        0.0
                    } else if self.act_dir >= 0.0 {
                        0.0
                    } else {
                        std::f32::consts::PI
                    };
                    let rel = (self.wrapped_normal(consts::BALL_CRW_TURN_SD)
                        + consts::BALL_CRW_GUIDE_GAIN
                            * angle_delta(self.ball_crw_heading, target_h))
                    .clamp(-consts::BALL_CRW_MAX_TURN, consts::BALL_CRW_MAX_TURN);
                    self.ball_crw_heading = wrap_angle(self.ball_crw_heading + rel);
                    self.ball_crw_rel_angle = rel;

                    // 投影回"地表走廊"：y 恒在锚点高度，只有 x 按 gamma 步长推进。
                    let c = self.ball_crw_heading.cos();
                    let dir = if c >= 0.0 { 1.0 } else { -1.0 };
                    let along = (step * c * dir).max(step * consts::CRW_STEP_MIN);
                    let mut x = self.ball_pos.0 + along * dir;
                    let mut moving_dir = dir;
                    if x > consts::BALL_CRW_X_LIMIT {
                        x = consts::BALL_CRW_X_LIMIT;
                        self.act_dir = -1.0;
                        self.ball_crw_heading = std::f32::consts::PI;
                        self.ball_crw_rel_angle = 0.0;
                        moving_dir = -1.0;
                    } else if x < -consts::BALL_CRW_X_LIMIT {
                        x = -consts::BALL_CRW_X_LIMIT;
                        self.act_dir = 1.0;
                        self.ball_crw_heading = 0.0;
                        self.ball_crw_rel_angle = 0.0;
                        moving_dir = 1.0;
                    }
                    self.ball_pos.0 = x;
                    self.mirror = if moving_dir >= 0.0 { 1.0 } else { -1.0 };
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
                if self.drop_left > 0.0 {
                    // 自由落体：缓入（越接近落点越快），落地后停顿一下再演动作
                    self.drop_left = (self.drop_left - dt).max(0.0);
                    let t = 1.0 - self.drop_left / self.drop_dur.max(1e-3);
                    let e = t * t;
                    self.desk_pos = (
                        lerp(self.drop_from.0, self.drop_to.0, t),
                        lerp(self.drop_from.1, self.drop_to.1, e),
                    );
                    self.action = PetAction::Jump;
                    self.act_dur = 1.0;
                    self.act_left = (1.0 - t).max(0.0);
                    self.squash = 1.0 + 0.06 * (1.0 - t);
                    if self.drop_left <= 0.0 {
                        self.desk_pos = self.drop_to;
                        self.squash = 0.9;
                        self.act_left = 0.0;
                        self.pre_act_left =
                            self.rng.range(consts::PRE_ACT_MIN, consts::PRE_ACT_MAX);
                        let a = self.pick_rest_action();
                        self.start_action(a);
                    }
                    return;
                }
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
                        self.roam_idle =
                            self.rng.range(consts::ROAM_IDLE_MIN, consts::ROAM_IDLE_MAX);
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
                    // 航点仍是屋顶/跳房那一套（plan_to_goal 算出来的），但段内位移
                    // 改成相关随机游走：dist ~ Gamma(2)，rel.angle ~ wrappedNormal，
                    // 再把步进投影回"屋顶走廊"——既不原地打转，也不会飘离屋顶。
                    let (tx, ty, mode) = if self.roam_idx < self.roam_path.len() {
                        let (a, b, m) = self.roam_path[self.roam_idx];
                        (a, b, m)
                    } else {
                        (self.roam_target.0, self.roam_target.1, 0)
                    };
                    if self.leg_len <= 0.0 {
                        let d = ((tx - self.desk_pos.0).powi(2) + (ty - self.desk_pos.1).powi(2))
                            .sqrt();
                        self.leg_from = self.desk_pos;
                        self.leg_len = d.max(0.001);
                        self.leg_t = 0.0;
                    }
                    let remain =
                        ((tx - self.desk_pos.0).powi(2) + (ty - self.desk_pos.1).powi(2)).sqrt();
                    let mean_step = self.roam_speed * dt;
                    let step = self.gamma_step(mean_step);

                    // abs.angle / rel.angle：转向围绕上一步的方向，只朝目标偏一点。
                    let target_h = (ty - self.desk_pos.1).atan2(tx - self.desk_pos.0);
                    let rel = self.wrapped_normal(consts::CRW_TURN_SD)
                        + consts::CRW_GUIDE_GAIN * angle_delta(self.crw_heading, target_h);
                    let rel = rel.clamp(-consts::CRW_MAX_TURN, consts::CRW_MAX_TURN);
                    self.crw_heading = wrap_angle(self.crw_heading + rel);
                    self.crw_rel_angle = rel;

                    let ux = (tx - self.leg_from.0) / self.leg_len;
                    let uy = (ty - self.leg_from.1) / self.leg_len;
                    let (ch, sh) = (self.crw_heading.cos(), self.crw_heading.sin());
                    // 沿航点方向的分量保证一路向前；垂直分量限幅 = 屋顶走廊宽度。
                    let along = (step * (ch * ux + sh * uy))
                        .max(step * consts::CRW_STEP_MIN)
                        .min(remain);
                    let perp_cap = if mode == 0 {
                        consts::CRW_ROOF_JITTER
                    } else {
                        0.0
                    };
                    let perp = (step * (sh * ux - ch * uy)).clamp(-perp_cap, perp_cap);
                    self.leg_t = (self.leg_t + along / self.leg_len).min(1.0);
                    let t = self.leg_t;
                    // 位置按累计进度走；`along` 只是本帧步长，不能直接当绝对位移。
                    let travelled = t * self.leg_len;

                    let mut x = self.leg_from.0 + ux * travelled - uy * perp;
                    let mut y = self.leg_from.1 + uy * travelled + ux * perp;
                    if mode == 1 {
                        // 跨屋顶：抛物线弧高不变，水平进度由 Gamma 步长决定
                        y = lerp(self.leg_from.1, ty, t) + consts::JUMP_ARC * 4.0 * t * (1.0 - t);
                        self.action = PetAction::Jump;
                        self.act_dur = 1.0;
                        self.act_left = (1.0 - t).max(0.0);
                    } else if mode == 2 {
                        // 从屋顶边落下去：缓入加速
                        y = lerp(self.leg_from.1, ty, t * t);
                        self.action = PetAction::Jump;
                        self.act_dur = 1.0;
                        self.act_left = (0.6 + 0.4 * t).min(1.0);
                    } else {
                        self.action = PetAction::Walk;
                    }
                    self.desk_pos = (x, y);
                    let vx = ux * along;
                    if vx.abs() > 0.5 {
                        self.mirror = if vx >= 0.0 { 1.0 } else { -1.0 };
                    }
                    // 走的时候随机歇脚；空中不歇
                    if mode == 0 && self.rng.unit() < dt * consts::ROAM_PAUSE_CHANCE {
                        self.roam_pause = self
                            .rng
                            .range(consts::ROAM_PAUSE_MIN, consts::ROAM_PAUSE_MAX);
                        let a = self.pick_rest_action();
                        self.start_action(a);
                    }
                    if t >= 1.0 || remain <= 1.0 {
                        x = tx;
                        y = ty;
                        self.desk_pos = (x, y);
                        self.leg_from = (tx, ty);
                        self.leg_len = 0.0;
                        self.leg_t = 0.0;
                        if self.roam_idx + 1 < self.roam_path.len() {
                            self.roam_idx += 1;
                            self.start_action(PetAction::Walk);
                        } else {
                            self.begin_arrival();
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
                if self.arrival_idle_left > 0 {
                    // 刚到对角：随机段数的 idle，一段演完再挑下一段
                    self.act_left -= dt;
                    if self.act_left <= 0.0 {
                        self.arrival_idle_left -= 1;
                        if self.arrival_idle_left > 0 {
                            let a = self.pick_rest_action();
                            self.start_action(a);
                        } else {
                            self.face_ball = true;
                            self.action = PetAction::Idle;
                            self.act_left = 0.0;
                            self.face_toward_ball();
                        }
                    }
                } else if self.face_ball {
                    // idle 演完就一直望着球（hover 动作也不会改掉朝向）
                    self.face_toward_ball();
                } else {
                    self.act_left -= dt;
                    if self.act_left <= 0.0 {
                        let a = self.pick_rest_action();
                        self.start_action(a);
                    }
                }
                self.dock_left -= dt;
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
                    self.ball_crw_heading = if self.act_dir >= 0.0 {
                        0.0
                    } else {
                        std::f32::consts::PI
                    };
                    self.ball_crw_rel_angle = 0.0;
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

    /// 到达球反方向的底角：随机演几段 idle，然后转向球所在的边。
    fn begin_arrival(&mut self) {
        self.state = PetState::Docking;
        self.state_t = 0.0;
        self.dock_left = consts::DOCK_STAY;
        let n = (consts::ARRIVE_IDLE_MAX - consts::ARRIVE_IDLE_MIN + 1) as usize;
        self.arrival_idle_left = consts::ARRIVE_IDLE_MIN + self.rng.below(n) as u32;
        self.face_ball = false;
        let a = self.pick_rest_action();
        self.start_action(a);
    }

    /// 出发去"当前前台窗口"的左上角。
    /// `cands` 由 `CGWindowListCopyWindowInfo` 按前后顺序给出，第 0 个就是最前面的窗口。
    fn start_roam(&mut self) -> bool {
        if self.cands.is_empty() {
            return false;
        }
        // 终点 = 球的反方向的屏幕底角（球在右上 → 走到左下）。
        // 以前是"最近的窗口屋顶"，结果总是在附近那扇大窗（Chrome）上打转。
        let goal = self.roam_goal_point();
        self.roam_goal = goal;
        let path = self.plan_to_goal(goal);
        if path.is_empty() {
            if std::env::var("DA_PET_LOG").is_ok() {
                eprintln!(
                    "[roam] EMPTY from=({:.0},{:.0}) goal=({:.0},{:.0}) on_roof={:?} spans={:?}",
                    self.desk_pos.0,
                    self.desk_pos.1,
                    goal.0,
                    goal.1,
                    self.on_roof_index(),
                    self.roof_spans(0)
                );
            }
            return false;
        }
        // 这一趟是"穿越型"路线，不再盯着一扇窗跟
        self.roam_rect = None;
        let target = *path.last().unwrap();
        let target = (target.0, target.1);
        self.roam_from = self.desk_pos;
        self.roam_target = target;
        self.roam_ctrl = target;
        self.roam_t = 0.0;
        self.roam_path = path;
        self.roam_idx = 0;
        self.leg_from = self.desk_pos;
        self.leg_len = 0.0;
        self.leg_t = 0.0;
        if std::env::var("DA_PET_LOG").is_ok() {
            eprintln!(
                "[roam] from=({:.0},{:.0}) goal=({:.0},{:.0}) cands={} route={:?}",
                self.roam_from.0,
                self.roam_from.1,
                target.0,
                target.1,
                self.cands.len(),
                self.roam_path
            );
        }
        let first = self
            .roam_path
            .first()
            .copied()
            .unwrap_or((target.0, target.1, 0));
        let dist =
            ((first.0 - self.desk_pos.0).powi(2) + (first.1 - self.desk_pos.1).powi(2)).sqrt();
        self.roam_dur = (dist / 90.0).clamp(1.0, 30.0);
        self.roam_speed = self.rng.range(consts::WALK_PT_MIN, consts::WALK_PT_MAX);
        self.roam_pause = 0.0;
        // CRW 的初始 abs.angle 指向第一航点，rel.angle 从 0 开始。
        self.crw_heading = (first.1 - self.desk_pos.1).atan2(first.0 - self.desk_pos.0);
        self.crw_rel_angle = 0.0;
        self.arrival_idle_left = 0;
        self.face_ball = false;
        self.state = PetState::Roaming;
        self.state_t = 0.0;
        self.fail_streak = 0;
        self.roam_count += 1;
        self.start_action(PetAction::Walk);
        self.mirror = if first.0 >= self.desk_pos.0 {
            1.0
        } else {
            -1.0
        };
        true
    }

    /// 现在是不是真的站在某栋屋顶上（不在任何屋顶上 → None）。
    fn on_roof_index(&self) -> Option<usize> {
        // 站在被前面窗口压住的那截屋顶上不算数（那截根本看不见）
        (0..self.cands.len()).find(|&i| {
            let r = self.cands[i];
            (self.desk_pos.1 - r.top()).abs() <= 30.0
                && self.desk_pos.0 >= r.x - 20.0
                && self.desk_pos.0 <= r.x + r.w + 20.0
                && !self.roof_hidden_at(i, self.desk_pos.0)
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

    /// 第 i 扇窗的屋顶线（y = top-2）在 x 处是否被**更靠前**的窗口盖住。
    ///
    /// `cands` 是按"前台 → 后台"排的（壳侧直接吃 CGWindowList 的顺序），
    /// 所以 j < i 就是压在这扇窗上面的窗口。被盖住的屋顶段是看不见的，
    /// 宠物站上去会像是嵌进前面那扇窗口的身体里——这也是"没识别前后层级"的根源。
    fn roof_hidden_at(&self, i: usize, x: f32) -> bool {
        let Some(r) = self.cands.get(i) else {
            return false;
        };
        let y = r.top() - 2.0;
        self.cands[..i]
            .iter()
            .any(|f| x >= f.x && x <= f.x + f.w && y >= f.y && y <= f.top())
    }

    /// 第 i 扇窗屋顶上"看得见"的 x 区间（剪掉被前面窗口挡掉的部分）。
    fn roof_spans(&self, i: usize) -> Vec<(f32, f32)> {
        let Some(r) = self.cands.get(i) else {
            return Vec::new();
        };
        let mut spans = vec![(r.x, r.x + r.w)];
        // 依次挖掉前面每扇窗压住的那一段
        for f in self.cands[..i].iter() {
            let y = r.top() - 2.0;
            if y < f.y || y > f.top() {
                continue;
            }
            let (cx0, cx1) = (f.x.max(r.x), (f.x + f.w).min(r.x + r.w));
            if cx1 <= cx0 {
                continue;
            }
            let mut next = Vec::with_capacity(spans.len() + 1);
            for (s0, s1) in spans {
                if cx1 <= s0 || cx0 >= s1 {
                    next.push((s0, s1));
                    continue;
                }
                if cx0 > s0 {
                    next.push((s0, cx0));
                }
                if cx1 < s1 {
                    next.push((cx1, s1));
                }
            }
            spans = next;
        }
        // 太窄的边角不要（站不住）
        spans.retain(|(a, b)| b - a >= 24.0);
        spans
    }

    /// 把这扇窗的落点 x 夹进"看得见"的屋顶区间，取离 x 最近的那段。
    fn clamp_roof_x(&self, i: usize, x: f32) -> Option<f32> {
        let spans = self.roof_spans(i);
        let mut best: Option<(f32, f32)> = None;
        for (a, b) in spans {
            let cx = x.clamp(a + 4.0, (b - 4.0).max(a + 4.0));
            let d = (cx - x).abs();
            if best.map(|(bd, _)| d < bd).unwrap_or(true) {
                best = Some((d, cx));
            }
        }
        best.map(|(_, cx)| cx)
    }

    /// 站在第 i 扇窗屋顶上、当前 x 所在的那段可见区间（走的时候不能越过它）。
    fn roof_span_at(&self, i: usize, x: f32) -> Option<(f32, f32)> {
        self.roof_spans(i)
            .into_iter()
            .find(|(a, b)| x >= a - 2.0 && x <= b + 2.0)
    }

    /// 从 a 的屋顶能不能直接跳到 b 的屋顶（间隙与落差都别太大）。
    fn roof_reach(&self, a: usize, b: usize) -> bool {
        let (ra, rb) = (self.cands[a], self.cands[b]);
        let gap = (ra.x - (rb.x + rb.w)).max(rb.x - (ra.x + ra.w)).max(0.0);
        let drop = (rb.top() - ra.top()).abs();
        gap <= consts::ROOF_GAP && drop <= consts::ROOF_DROP
    }

    /// 本次漫游的终点：球的反方向的屏幕底角。
    /// 底边留 26pt；侧边原先是 26pt，用户反馈"太靠边"，再往屏内挪 200pt。
    fn roam_goal_point(&self) -> (f32, f32) {
        let (sw, _sh) = self.screen;
        let m = consts::GOAL_EDGE;
        let inset = consts::GOAL_INSET;
        if self.ball_center.0 >= sw * 0.5 {
            (inset, m) // 球在右半屏 → 去左侧底边
        } else {
            ((sw - inset).max(inset), m) // 球在左半屏 → 去右侧底边
        }
    }

    /// 规划"朝目标角一路跑跳"的路线：只在能明显靠近目标时才换屋顶，
    /// 最后一段从屋顶直接落到目标角。0 = 走，1 = 跳。
    fn plan_to_goal(&self, goal: (f32, f32)) -> Vec<(f32, f32, u8)> {
        let mut out: Vec<(f32, f32, u8)> = Vec::new();
        let mut p = self.desk_pos;
        let mut at = self.on_roof_index();
        let dist = |a: (f32, f32)| ((a.0 - goal.0).powi(2) + (a.1 - goal.1).powi(2)).sqrt();
        let mut guard = 0;
        while guard < 8 {
            guard += 1;
            // 评分口径：站到这栋屋顶上之后**还能顺着屋顶跑到哪儿**，
            // 拿"屋顶上离目标最近的那点"算距离——否则一条横跨半屏的长屋顶
            // 会因为"入口离目标远"被直接跳过，宠物就只剩一条从空中直飞的路线。
            let mut best: Option<(f32, usize, (f32, f32), (f32, f32))> = None;
            for i in 0..self.cands.len() {
                if Some(i) == at {
                    continue;
                }
                // 站在屋顶上时，只考虑能一步跳到的邻居；在地上时任意窗都能蹦上去
                if let Some(cur) = at {
                    if !self.roof_reach(cur, i) {
                        continue;
                    }
                }
                let r = self.cands[i];
                for (a, b) in self.roof_spans(i) {
                    // 太窄的一段屋顶不跳（剪出来的一条窄缝，跳上去看着像悬在半空）
                    if b - a < 120.0 {
                        continue;
                    }
                    // 屋顶上离目标最近的那点 = 跑过去的落点；入口点 = 离当前位置最近的那点
                    let far_x = goal.0.clamp(a + 6.0, (b - 6.0).max(a + 6.0));
                    let near_x = p.0.clamp(a + 6.0, (b - 6.0).max(a + 6.0));
                    let far = (far_x, r.top() - 2.0);
                    let entry = (near_x, r.top() - 2.0);
                    let d = dist(far);
                    // 没明显更近就不绕路
                    if d > dist(p) - 40.0 {
                        continue;
                    }
                    if best.map(|(bd, _, _, _)| d < bd).unwrap_or(true) {
                        best = Some((d, i, entry, far));
                    }
                }
            }
            let Some((_, i, entry, far)) = best else {
                break;
            };
            // 站在屋顶上时，先沿着这栋屋顶跑到"离落点最近的那一端"，再起跳。
            // 但只能走在这栋窗**露出来**的那段屋顶上，别一头扎进前面窗口的身体里。
            if let Some(cur) = at {
                let r = self.cands[cur];
                let jx = entry
                    .0
                    .clamp(r.x + 14.0, (r.x + r.w - 14.0).max(r.x + 14.0));
                let jx = match self.roof_span_at(cur, p.0) {
                    Some((a, b)) => jx.clamp(a + 4.0, (b - 4.0).max(a + 4.0)),
                    None => jx,
                };
                if (p.0 - jx).abs() > 6.0 {
                    out.push((jx, r.top() - 2.0, 0));
                }
            }
            out.push((entry.0, entry.1, 1));
            // 落在屋顶上以后，顺着屋顶跑到靠目标的那一端
            if (far.0 - entry.0).abs() > 6.0 {
                out.push((far.0, far.1, 0));
            }
            p = far;
            at = Some(i);
        }
        // 收尾：还在屋顶上就走到靠近目标的边 → 垂直落下去 → 走到目标底边
        if let Some(cur) = at {
            let r = self.cands[cur];
            // 沿着"露出来的那截屋顶"一路跑到靠目标那一侧的边，再从边上往下落
            let (a, b) = self.roof_span_at(cur, p.0).unwrap_or((r.x, r.x + r.w));
            // 走到屋顶上正对目标的那一点（目标在屋顶跨度外就走到最近的那个端），再落下去
            let ex = goal.0.clamp(a + 4.0, (b - 4.0).max(a + 4.0));
            if (ex - p.0).abs() > 8.0 {
                out.push((ex, r.top() - 2.0, 0));
            }
            out.push((ex, goal.1, 2));
            if (ex - goal.0).abs() > 6.0 {
                out.push((goal.0, goal.1, 0));
            }
        } else if dist(p) > 10.0 {
            out.push((goal.0, goal.1, 1));
        }
        out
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
            let jx = b
                .mid_x()
                .clamp(a.x + 16.0, (a.x + a.w - 16.0).max(a.x + 16.0));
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
        out.push((
            (t.x + 26.0).clamp(t.x + 8.0, t.x + t.w - 8.0),
            t.top() - 2.0,
            0,
        ));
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
            (sx(p.0), r.y, sx(p.0) - r.x),                     // 底边
            (r.x + w, sy(p.1), w + (sy(p.1) - r.y)),           // 右边
            (sx(p.0), r.top(), w + h + (r.x + w - sx(p.0))),   // 顶边
            (r.x, sy(p.1), 2.0 * w + h + (r.top() - sy(p.1))), // 左边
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
        self.arrival_idle_left = 0;
        self.face_ball = false;
        let side = if self.desk_pos.0 >= self.ball_center.0 {
            1.0
        } else {
            -1.0
        };
        // 回到球"下半部"（跟球内落脚点同高），跑过去正好落在地面，不用再往上跳
        let anchor_y = anchor_q(self.kind).1;
        let target = (
            self.ball_center.0 + self.ball_radius * 1.02 * side,
            self.ball_center.1 + self.ball_radius * anchor_y,
        );
        self.roam_from = self.desk_pos;
        self.roam_target = target;
        self.roam_t = 0.0;
        let dist =
            ((target.0 - self.roam_from.0).powi(2) + (target.1 - self.roam_from.1).powi(2)).sqrt();
        self.roam_dur = (dist / 220.0).clamp(0.8, 8.0);
        self.roam_speed = self.rng.range(consts::RUN_PT_MIN, consts::RUN_PT_MAX);
        self.roam_cool = consts::ROAM_COOLDOWN;
        self.action = PetAction::Run;
        self.mirror = if target.0 >= self.desk_pos.0 {
            1.0
        } else {
            -1.0
        };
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
        // 窗口 96 → 160：origin/anchor 按 96/160 等比缩，脚底相对窗口的位置不变
        pose.origin_px = [w * 0.5, h * 0.108];
        // 桌面宠物比球内基准再放大 30%（用户口径）；窗口固定 96pt，装得下
        pose.scale_px = self.scale_pt * self.desk_boost() * backing * ss;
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
        assert!(
            x > 0.5 && x < 0.85 && y > -0.45 && y < -0.2,
            "应从右侧靠边、脚在地面高度入场: {:?}",
            (x, y)
        );
        assert!(
            p.ball_scale() < 0.45,
            "入场初始应明显更小: {}",
            p.ball_scale()
        );
        assert_eq!(p.action(), PetAction::Walk, "入场应当是走，不是平移");
        // 球在屏幕左半边：镜像到左上
        p.set_side_pref(Some(false));
        p.begin_enter();
        let (x, y) = p.ball_pos();
        assert!(
            x < -0.5 && x > -0.85 && y > -0.45 && y < -0.2,
            "应从左侧靠边、脚在地面高度入场，实际 {:?}",
            (x, y)
        );
    }

    #[test]
    fn desk_pet_is_30_percent_bigger() {
        // 猫：常规 1.30 倍
        let mut s = PetSim::new(3);
        s.set_kind(PetKind::Cat);
        s.set_scale_pt(64.0);
        let pose = s.pose_window((96.0, 96.0), 2.0, 2.0);
        let want = 64.0 * consts::DESK_BOOST * 2.0 * 2.0;
        assert!(
            (pose.scale_px - want).abs() < 0.5,
            "桌面应放大 30%：{} vs {}",
            pose.scale_px,
            want
        );
        // 鹿 / 牛：再放大 50%
        for kind in [PetKind::Deer, PetKind::Goose] {
            let mut b = PetSim::new(3);
            b.set_kind(kind);
            b.set_scale_pt(64.0);
            let pose = b.pose_window((160.0, 160.0), 2.0, 2.0);
            let want = 64.0 * consts::DESK_BOOST * 1.5 * 2.0 * 2.0;
            assert!(
                (pose.scale_px - want).abs() < 0.5,
                "{:?} 球外应再大 50%：{} vs {}",
                kind,
                pose.scale_px,
                want
            );
        }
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
        assert!((0.0..1.0).contains(&b), "act_p 应循环在 0..1：{b}");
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
        // 终点 = 球的反方向的屏幕底角（球在左上 → 去右下角）
        let (sw, _sh) = s.screen();
        let goal = (sw - consts::GOAL_INSET, consts::GOAL_EDGE);
        let p = s.desk_pos();
        assert!(
            (p.0 - goal.0).abs() < 6.0 && (p.1 - goal.1).abs() < 6.0,
            "应停在球反方向的屏幕底角 {:?}，实际 {:?}",
            goal,
            p
        );

        // 停 2 分钟 → 奔跑回家
        advance(&mut s, consts::DOCK_STAY + 2.0);
        assert!(
            matches!(
                s.state(),
                PetState::Returning | PetState::Attaching | PetState::InBall
            ),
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
        let pool = [
            PetAction::Hop,
            PetAction::Graze,
            PetAction::Spin,
            PetAction::Bite,
            PetAction::Hiss,
        ];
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
        assert!(
            s.action() != PetAction::Walk && s.action() != PetAction::Run,
            "悬停时不该走路：{:?}",
            s.action()
        );

        // 指针离开 → 恢复空闲节奏
        s.set_hover(false);
        advance(&mut s, 1.0);
        assert!(
            !s.action().is_moving() || s.action() == PetAction::Walk,
            "离开悬停后应回到普通节奏"
        );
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
        assert!(matches!(s.state(), PetState::Leaving | PetState::Absent));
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
        assert!(
            path.len() >= 3,
            "路线应至少三段（进场 + 沿边框）：{:?}",
            path
        );
        // 第一个点必须落在窗口边框上（不是随便斜穿过去）
        let (x0, y0, _) = path[0];
        let on_edge = (x0 - win.x).abs() < 1.0
            || (x0 - (win.x + win.w)).abs() < 1.0
            || (y0 - win.y).abs() < 1.0
            || (y0 - win.top()).abs() < 1.0;
        assert!(on_edge, "第一个航点应在边框上：{:?}", (x0, y0));
        // 路线里必须出现"爬"（竖直边）
        assert!(
            path.iter().any(|p| p.2 == 1),
            "竖直边应使用爬墙动作：{:?}",
            path
        );
        // 沿边框的每一步都必须贴着某条边或横平竖直
        for w in path.windows(2) {
            let (a, b) = (w[0], w[1]);
            let same_x = (a.0 - b.0).abs() < 0.01;
            let same_y = (a.1 - b.1).abs() < 0.01;
            assert!(
                same_x || same_y || (a.0 - win.x).abs() < 1.0,
                "应沿边框移动：{:?} -> {:?}",
                a,
                b
            );
        }
    }

    #[test]
    fn roam_heads_to_corner_opposite_the_ball() {
        // 球在右半屏 → 去左下角
        let mut s = PetSim::new(31);
        s.set_screen(1280.0, 720.0);
        s.set_ball((1100.0, 620.0), 60.0);
        s.set_candidates(&[Rect::new(600.0, 300.0, 500.0, 300.0)]);
        s.desk_pos = (900.0, 400.0);
        assert!(s.start_roam(), "有候选就该出发");
        assert_eq!(
            s.roam_target,
            (consts::GOAL_INSET, consts::GOAL_EDGE),
            "球在右上应向屏幕左下方的底边去（侧边留 226pt，别贴边）"
        );
        // 球在左半屏 → 去右下角
        let mut s2 = PetSim::new(32);
        s2.set_screen(1280.0, 720.0);
        s2.set_ball((150.0, 600.0), 60.0);
        s2.set_candidates(&[Rect::new(600.0, 300.0, 500.0, 300.0)]);
        s2.desk_pos = (500.0, 400.0);
        assert!(s2.start_roam());
        assert_eq!(
            s2.roam_target,
            (1280.0 - consts::GOAL_INSET, consts::GOAL_EDGE),
            "球在左上应向屏幕右下方的底边去"
        );
    }

    #[test]
    fn released_pet_drops_onto_the_nearest_window_roof() {
        let mut s = PetSim::new(51);
        s.set_screen(1280.0, 720.0);
        s.set_ball((1150.0, 650.0), 60.0);
        let a = Rect::new(100.0, 200.0, 400.0, 300.0); // 顶 500
        let b = Rect::new(700.0, 260.0, 400.0, 300.0); // 顶 560
        s.set_candidates(&[a, b]);
        // 从球里拖出来，松手时悬在 b 上方偏右
        s.detach_to((1000.0, 600.0));
        advance(&mut s, DETACH + 0.05);
        assert!(s.begin_desk_drag(1000.0, 600.0));
        s.end_desk_drag(1000.0, 620.0);
        assert_eq!(s.state(), PetState::Free, "松手离开球 → 自由态");
        // 掉一会儿：落点必须是最近那扇窗（b）的上沿
        advance(&mut s, 1.2);
        let (x, y) = s.desk_pos;
        assert!(
            (y - (b.top() - 2.0)).abs() < 3.0,
            "应落在最近窗口 b 的上沿：{:?}",
            (x, y)
        );
        assert!(
            x >= b.x && x <= b.x + b.w,
            "落点 x 应夹在那扇窗的跨度内：{:?}",
            (x, y)
        );
    }

    #[test]
    fn front_window_cuts_away_the_roof_behind_it() {
        let mut s = PetSim::new(61);
        // 0 = 最前面的窗（盖住 x 400..800），1 = 后面的窗，屋顶 518 正被它压住
        let front = Rect::new(400.0, 100.0, 400.0, 500.0);
        let back = Rect::new(200.0, 120.0, 800.0, 400.0);
        s.set_candidates(&[front, back]);
        let spans = s.roof_spans(1);
        assert!(
            spans.iter().all(|(a, b)| *b <= 401.0 || *a >= 799.0),
            "被前面窗口压住的屋顶段要剪掉：{:?}",
            spans
        );
        let x = s.clamp_roof_x(1, 600.0).expect("两侧还露着，应该有落点");
        assert!(
            x <= 401.0 || x >= 799.0,
            "落点不能站在被压住的屋顶上：{}",
            x
        );
        // 反过来，最前面那扇窗自己整条屋顶都是看得见的
        assert_eq!(s.roof_spans(0).len(), 1);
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
        assert!(
            path.iter().filter(|p| p.2 == 1).count() >= 1,
            "跨楼应至少跳一次：{:?}",
            path
        );
        // 每个跳跃落点都必须落在某栋屋顶平面上
        for p in path.iter().filter(|p| p.2 == 1) {
            let ok = [a, b, c].iter().any(|r| {
                (p.1 - (r.top() - 2.0)).abs() < 3.0 && p.0 >= r.x - 1.0 && p.0 <= r.x + r.w + 1.0
            });
            assert!(ok, "跳跃落点应在屋顶上：{:?}", p);
        }
        // 最后一定停在 c 的屋顶左端
        let last = *path.last().unwrap();
        assert!(
            (last.1 - (c.top() - 2.0)).abs() < 1e-3,
            "终点应在 c 的屋顶：{:?}",
            last
        );
        assert!(
            (last.0 - (c.x + 26.0)).abs() < 6.0,
            "终点应在 c 左端：{:?}",
            last
        );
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
        assert!(
            s.roam_count >= 1,
            "有候选时应开始漫游，实际 {:?}",
            s.state()
        );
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

    /// 一条贴底的屋顶：宠物站在上面，目标是同一屋顶的另一侧。
    fn crw_roof_sim(seed: u64, ball_x: f32) -> PetSim {
        let mut s = PetSim::new(seed);
        s.set_screen(1000.0, 600.0);
        s.set_ball((ball_x, 500.0), 60.0);
        s.set_candidates(&[Rect::new(0.0, 0.0, 900.0, 24.0)]);
        s.desk_pos = (600.0, 22.0);
        assert!(s.start_roam());
        s
    }

    fn run_until_docking(s: &mut PetSim) {
        for _ in 0..4000 {
            if s.state() == PetState::Docking {
                return;
            }
            s.tick(16);
        }
        panic!("漫游没到达对角：{:?} @ {:?}", s.state(), s.desk_pos());
    }

    #[test]
    fn crw_keeps_coherent_heading_and_roof_corridor() {
        let mut s = crw_roof_sim(71, 900.0);
        let mut moved = 0;
        let mut aligned = 0;
        let mut min_step = f32::MAX;
        let mut max_step = 0.0f32;
        for _ in 0..900 {
            if s.state() != PetState::Roaming || s.roam_idx != 0 {
                break;
            }
            let prev = s.desk_pos;
            s.tick(16);
            let now = s.desk_pos;
            let d = ((now.0 - prev.0).powi(2) + (now.1 - prev.1).powi(2)).sqrt();
            if d < 1e-4 {
                continue; // 路上歇脚那一帧不位移
            }
            moved += 1;
            assert!(
                now.0 <= prev.0 + 0.01,
                "沿屋顶应朝目标走，不该倒退：{:?} -> {:?} idx={} from={:?} len={} t={} path={:?} crw={:?}",
                prev,
                now,
                s.roam_idx,
                s.leg_from,
                s.leg_len,
                s.leg_t,
                s.roam_path,
                s.crw_state()
            );
            assert!(
                (now.1 - 22.0).abs() <= consts::CRW_ROOF_JITTER + 0.01,
                "脚底不能离开屋顶走廊：{:?}",
                now
            );
            let (h, rel) = s.crw_state();
            assert!(
                rel.abs() <= consts::CRW_MAX_TURN + 1e-4,
                "rel.angle 要限幅：{}",
                rel
            );
            // 目标在左（abs.angle ≈ π）；绝大多数步子应朝那边，不是醉汉打转
            if angle_delta(h, std::f32::consts::PI).cos() > 0.0 {
                aligned += 1;
            }
            min_step = min_step.min(d);
            max_step = max_step.max(d);
        }
        assert!(moved > 30, "应真的走上一段：{}", moved);
        assert!(
            aligned as f32 / moved as f32 > 0.85,
            "转向应连贯：{}/{}",
            aligned,
            moved
        );
        assert!(
            max_step > min_step * 1.5,
            "步长应服从分布而不是定长：{}..{}",
            min_step,
            max_step
        );
    }

    #[test]
    fn crw_reaches_opposite_corner_then_idles_and_faces_ball() {
        let mut s = crw_roof_sim(72, 900.0);
        run_until_docking(&mut s);
        assert!(
            (s.desk_pos.0 - consts::GOAL_INSET).abs() < 4.0
                && (s.desk_pos.1 - consts::GOAL_EDGE).abs() < 4.0,
            "终点应是球反方向的底角：{:?}",
            s.desk_pos()
        );
        assert!(
            (consts::ARRIVE_IDLE_MIN..=consts::ARRIVE_IDLE_MAX).contains(&s.arrival_idle_left),
            "到点应先演随机段数的 idle：{}",
            s.arrival_idle_left
        );
        assert!(!s.face_ball, "idle 没演完不该提前转头");
        for _ in 0..4000 {
            if s.face_ball {
                break;
            }
            s.tick(16);
        }
        assert!(s.face_ball, "idle 结束后应转向球");
        assert_eq!(s.mirror, 1.0, "动物在左下、球在右上 → 头朝右");
        assert_eq!(s.look, (1.0, 0.0));
        for _ in 0..200 {
            s.tick(16);
        }
        assert_eq!(s.mirror, 1.0, "转向后应保持朝球，不被随机动作改掉");
    }

    #[test]
    fn arrival_faces_ball_when_ball_is_on_the_left() {
        let mut s = crw_roof_sim(73, 100.0);
        run_until_docking(&mut s);
        for _ in 0..4000 {
            if s.face_ball {
                break;
            }
            s.tick(16);
        }
        assert!(s.face_ball);
        assert_eq!(s.mirror, -1.0, "动物在右下、球在左上 → 头朝左");
    }

    #[test]
    fn crw_crosses_roofs_and_still_lands_in_the_opposite_corner() {
        let mut s = PetSim::new(74);
        s.set_screen(1280.0, 720.0);
        s.set_ball((1100.0, 620.0), 60.0);
        let high = Rect::new(600.0, 300.0, 500.0, 300.0); // 顶 600
        let low = Rect::new(0.0, 200.0, 400.0, 300.0); // 顶 500
        s.set_candidates(&[high, low]);
        s.desk_pos = (900.0, high.top() - 2.0);
        assert!(s.start_roam());
        assert!(
            s.roam_path.iter().any(|p| p.2 == 1),
            "这条路线应包含跨屋顶跳跃：{:?}",
            s.roam_path
        );
        run_until_docking(&mut s);
        assert!(
            (s.desk_pos.0 - consts::GOAL_INSET).abs() < 4.0
                && (s.desk_pos.1 - consts::GOAL_EDGE).abs() < 4.0,
            "CRW 也不能偏离球反方向的底角：{:?}",
            s.desk_pos()
        );
    }

    #[test]
    fn arrival_idle_count_is_random() {
        let mut seen = std::collections::HashSet::new();
        for seed in 0..24u64 {
            let mut s = crw_roof_sim(seed, 900.0);
            run_until_docking(&mut s);
            seen.insert(s.arrival_idle_left);
        }
        assert!(seen.len() >= 2, "到达后的 idle 段数应该随机：{:?}", seen);
    }

    /// 固定成球内 Walk，避免动作轮换把步态测试变成随机游走测试。
    fn ball_walk_sim(seed: u64) -> PetSim {
        let mut p = PetSim::new(seed);
        p.debug_force_stay();
        p.ball_pos = (0.0, anchor_q(p.kind()).1);
        p.start_action(PetAction::Walk);
        p.act_dir = 1.0;
        p.ball_crw_heading = 0.0;
        p.ball_crw_rel_angle = 0.0;
        p
    }

    #[test]
    fn ball_pacing_follows_ltraj_crw() {
        let mut p = ball_walk_sim(81);
        let anchor_y = p.ball_pos().1;
        let mut moved = 0;
        let mut aligned = 0;
        let mut min_step = f32::MAX;
        let mut max_step = 0.0f32;
        for _ in 0..320 {
            let prev = p.ball_pos();
            p.tick(16);
            let now = p.ball_pos();
            let d = (now.0 - prev.0).abs();
            if d < 1e-6 {
                continue;
            }
            moved += 1;
            assert!(
                (now.1 - anchor_y).abs() < 1e-6,
                "球内踱步脚底应一直贴地表锚点：{:?}",
                now
            );
            assert!(
                now.0.abs() <= consts::BALL_CRW_X_LIMIT + 1e-3,
                "不能越出球内活动区：{:?}",
                now
            );
            let (h, rel) = p.ball_crw_state();
            assert!(
                rel.abs() <= consts::BALL_CRW_MAX_TURN + 1e-4,
                "rel.angle 要限幅：{}",
                rel
            );
            let target_h = if now.0 > consts::BALL_CRW_TURN_AT {
                std::f32::consts::PI
            } else if now.0 < -consts::BALL_CRW_TURN_AT {
                0.0
            } else if p.act_dir >= 0.0 {
                0.0
            } else {
                std::f32::consts::PI
            };
            if angle_delta(h, target_h).cos() > 0.0 {
                aligned += 1;
            }
            min_step = min_step.min(d);
            max_step = max_step.max(d);
        }
        assert!(moved > 50, "球内应真的走上一段：{}", moved);
        assert!(
            aligned as f32 / moved as f32 > 0.80,
            "转向应朝活动方向，不是原地打转：{}/{}",
            aligned,
            moved
        );
        assert!(
            max_step > min_step * 1.5,
            "步长应服从 Gamma 分布而不是定长：{}..{}",
            min_step,
            max_step
        );
    }

    #[test]
    fn ball_crw_turns_around_inside_the_activity_area() {
        let mut p = ball_walk_sim(82);
        let mut seen_right = false;
        let mut seen_left = false;
        for _ in 0..1500 {
            p.tick(16);
            let x = p.ball_pos().0;
            assert!(
                x.abs() <= consts::BALL_CRW_X_LIMIT + 1e-3,
                "任何一帧都不能越出活动区：{x}"
            );
            if p.act_dir >= 0.0 {
                seen_right = true;
            } else {
                seen_left = true;
            }
        }
        assert!(seen_right && seen_left, "踱步应该左右掉头，不是一路顶到边");
    }
}
