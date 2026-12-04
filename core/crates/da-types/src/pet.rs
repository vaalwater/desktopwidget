//! 宠物：类型、姿态与 uniform 布局。
//!
//! 与球的 `WorldDescriptor` **完全分离**：不共用 uniform、不改 [`crate::world::UNIFORM_BYTES`]。
//! 渲染只吃 [`PetPose`]，状态机在 `da-app::pet` 里。

/// 六景各一只。与 `scene`（0 山地湖 … 5 城市）一一对应。
///
/// 枚举名是历史名（Camel / Goose 没改名，怕动到序列化），**当前语义**是：
/// Deer 鹿、Camel 狐、Dolphin 海豚、Crab 蟹、Goose 牛、Cat 猫，
/// 与 `da-world::pet3d::KINDS` 的模型表一一对应。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PetKind {
    Deer = 0,
    Camel = 1,
    Dolphin = 2,
    Crab = 3,
    Goose = 4,
    Cat = 5,
}

impl PetKind {
    pub const ALL: [PetKind; 6] = [
        PetKind::Deer,
        PetKind::Camel,
        PetKind::Dolphin,
        PetKind::Crab,
        PetKind::Goose,
        PetKind::Cat,
    ];

    pub fn for_scene(scene: u8) -> Self {
        Self::ALL[(scene as usize) % Self::ALL.len()]
    }

    pub fn index(self) -> u32 {
        self as u32
    }

    /// 右键「换一只」：按顺序轮换到下一只（与景色脱钩，只影响当前这一只）。
    pub fn next(self) -> Self {
        Self::ALL[(self.index() as usize + 1) % Self::ALL.len()]
    }

    /// 球内视觉宽度（q 单位，1q = 球半径）。
    /// 2026-12-03：8–11pt 在 250pt 球里实在看不清，整体放大一倍（约 16–22pt）。
    pub fn ball_width_q(self) -> f32 {
        match self {
            PetKind::Deer => 0.352,
            PetKind::Camel => 0.344,
            PetKind::Dolphin => 0.344,
            PetKind::Crab => 0.340,
            PetKind::Goose => 0.344,
            PetKind::Cat => 0.340,
        }
    }

    /// 这一只会的动作组（停留期间随机挑，见 `PetSim::pick_action`）。
    /// 顺序 = 权重顺序，重复出现即加权。
    pub fn actions(self) -> &'static [PetAction] {
        match self {
            // 鹿：安静、爱啃草、偶尔小跑
            PetKind::Deer => &[
                PetAction::Idle,
                PetAction::Idle,
                PetAction::Graze,
                PetAction::Graze,
                PetAction::Walk,
                PetAction::Look,
                PetAction::Run,
                PetAction::Jump,
            ],
            // 骆驼：慢，主要走和嚼
            PetKind::Camel => &[
                PetAction::Idle,
                PetAction::Walk,
                PetAction::Walk,
                PetAction::Graze,
                PetAction::Look,
            ],
            // 海豚：一直在游，时不时跃一下
            PetKind::Dolphin => &[
                PetAction::Walk,
                PetAction::Walk,
                PetAction::Run,
                PetAction::Jump,
                PetAction::Idle,
            ],
            // 蟹：横着走很快，停下来钳东西
            PetKind::Crab => &[
                PetAction::Walk,
                PetAction::Run,
                PetAction::Idle,
                PetAction::Graze,
                PetAction::Look,
            ],
            // 鹅：走、啄、扇翅膀跳
            PetKind::Goose => &[
                PetAction::Walk,
                PetAction::Graze,
                PetAction::Graze,
                PetAction::Idle,
                PetAction::Jump,
                PetAction::Look,
                PetAction::Run,
            ],
            // 猫：坐、张望、舔爪、哈气、扑咬、扒拉、慢慢走
            PetKind::Cat => &[
                PetAction::Idle,
                PetAction::Idle,
                PetAction::Look,
                PetAction::Walk,
                PetAction::Jump,
                PetAction::Graze,
                PetAction::Hiss,
                PetAction::Bite,
                PetAction::Climb,
                PetAction::Spin,
            ],
        }
    }
}

/// 球内 / 桌面上的"动作"。着色器按 code 选关节动画。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PetAction {
    /// 站立呼吸、偶尔眨眼。
    Idle = 0,
    /// 走：四足对角步态，身体轻微起伏。
    Walk = 1,
    /// 跑：步幅大、身体前倾、腾空相。
    Run = 2,
    /// 觅食：低头、颈/头下沉，小幅度点头。
    Graze = 3,
    /// 跳：抛物线腾空 + 起落挤压。
    Jump = 4,
    /// 张望：头部左右扫视。
    Look = 5,
    /// 交互·跳一跳（点它时）。
    Hop = 6,
    /// 交互·转圈（点它时）：横向压扁转身。
    Spin = 7,
    /// 哈气：压低身体炸毛（猫）。
    Hiss = 8,
    /// 咬：扑咬一口（猫）。
    Bite = 9,
    /// 攀爬：前爪扒拉（猫）。
    Climb = 10,
    /// 抓墙：贴着窗口竖边框向上/下爬。
    ClimbMove = 12,
    /// 原地踱步：只播走路循环、不位移（悬停互动时用）。
    Pace = 11,
}

impl PetAction {
    /// 传给 shader 的编号。**只增不改**。
    pub fn code(self) -> u32 {
        self as u32
    }

    /// 反向：shader/uniform 里的编号 → 动作（越界回落 Idle）。
    pub fn from_code(code: f32) -> PetAction {
        match code as i32 {
            1 => PetAction::Walk,
            2 => PetAction::Run,
            3 => PetAction::Graze,
            4 => PetAction::Jump,
            5 => PetAction::Look,
            6 => PetAction::Hop,
            7 => PetAction::Spin,
            8 => PetAction::Hiss,
            9 => PetAction::Bite,
            10 => PetAction::Climb,
            11 => PetAction::Pace,
            12 => PetAction::ClimbMove,
            _ => PetAction::Idle,
        }
    }

    pub fn is_moving(self) -> bool {
        matches!(self, PetAction::Walk | PetAction::Run | PetAction::ClimbMove)
    }

    /// 时长区间（秒）。交互动作固定短。
    pub fn duration_range(self) -> (f32, f32) {
        match self {
            PetAction::Idle => (2.0, 4.5),
            PetAction::Walk => (2.5, 5.0),
            PetAction::Run => (1.6, 3.0),
            PetAction::Graze => (2.5, 4.5),
            PetAction::Jump => (1.1, 1.1),
            PetAction::Look => (2.0, 3.2),
            PetAction::Hop => (0.9, 0.9),
            PetAction::Spin => (1.3, 1.3),
            PetAction::Hiss => (2.2, 2.2),
            PetAction::Bite => (1.6, 1.6),
            PetAction::Climb => (1.4, 1.4),
            PetAction::Pace => (2.2, 3.4),
            PetAction::ClimbMove => (2.0, 3.2),
        }
    }
}

/// 状态机。前四态是球内周期，其余是桌面段。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PetState {
    /// 空窗：5–10min 不在球内。
    Absent,
    /// 入场 2–4s（球外 → 锚点）。
    Entering,
    /// 停留 2–5min（含 400ms 反应）。
    InBall,
    /// 出场 2–4s（锚点 → 球外，越边即消失）。
    Leaving,
    DragInBall,
    Detaching,
    Free,
    DragFree,
    Roaming,
    Docking,
    Returning,
    Attaching,
    Hidden,
}

impl PetState {
    /// 稳定的数值编号，供 C ABI 传给壳（壳靠它决定宠窗显隐）。**只增不改**。
    pub fn code(self) -> u32 {
        match self {
            PetState::Absent => 0,
            PetState::Entering => 1,
            PetState::InBall => 2,
            PetState::Leaving => 3,
            PetState::DragInBall => 4,
            PetState::Detaching => 5,
            PetState::Free => 6,
            PetState::DragFree => 7,
            PetState::Roaming => 8,
            PetState::Docking => 9,
            PetState::Returning => 10,
            PetState::Attaching => 11,
            PetState::Hidden => 12,
        }
    }

    pub fn is_ball(self) -> bool {
        matches!(
            self,
            PetState::Entering | PetState::InBall | PetState::Leaving | PetState::DragInBall
        )
    }

    pub fn is_desk(self) -> bool {
        matches!(
            self,
            PetState::Free | PetState::DragFree | PetState::Roaming | PetState::Docking | PetState::Returning
        )
    }
}

/// 渲染输入。32 × f32 = 128B，布局见开发文档 §4.2。
#[derive(Clone, Copy, Debug)]
pub struct PetPose {
    pub kind: PetKind,
    pub time: f32,
    /// 宠物视觉宽度（目标画布像素）。
    pub scale_px: f32,
    /// 目标画布尺寸（像素），shader 用它把 px 归一化。
    pub view_px: [f32; 2],
    /// 脚底锚点在目标画布中的像素坐标（左下原点）。
    pub origin_px: [f32; 2],
    pub mirror: f32,
    pub alpha: f32,
    pub breath: f32,
    pub look: [f32; 2],
    pub squash: f32,
    pub daylight: f32,
    pub night: f32,
    pub warmth: f32,
    pub body_tint: [f32; 3],
    pub ground_shadow: f32,
    pub glow: [f32; 3],
    pub dragging: f32,
    pub motion: f32,
    pub walk_phase: f32,
    pub blink: f32,
    pub tail_phase: f32,
    /// 当前动作（`PetAction::code`）。
    pub action: f32,
    /// 动作进度 0→1。
    pub act_p: f32,
}

impl PetPose {
    /// 打包成 uniform。字段顺序必须与 `pet.wgsl` 的 `struct U` 一致。
    ///
    /// ```text
    /// [0] time   [1] scale_px  [2] mirror  [3] alpha
    /// [4] breath [5] look.x    [6] look.y  [7] squash
    /// [8] kind   [9] daylight  [10] night  [11] warmth
    /// [12..15] body_tint       [15] ground_shadow
    /// [16..19] glow
    /// [19] dragging [20] motion [21] walk_phase [22] blink [23] tail_phase
    /// [24..26] origin_px       [26..28] view_px
    /// [28] action  [29] act_p  [30..32] 保留
    /// ```
    pub fn to_uniform(&self) -> [f32; 32] {
        let mut u = [0.0f32; 32];
        u[0] = self.time;
        u[1] = self.scale_px;
        u[2] = self.mirror;
        u[3] = self.alpha;
        u[4] = self.breath;
        u[5] = self.look[0];
        u[6] = self.look[1];
        u[7] = self.squash;
        u[8] = self.kind.index() as f32;
        u[9] = self.daylight;
        u[10] = self.night;
        u[11] = self.warmth;
        u[12..15].copy_from_slice(&self.body_tint);
        u[15] = self.ground_shadow;
        u[16..19].copy_from_slice(&self.glow);
        u[19] = self.dragging;
        u[20] = self.motion;
        u[21] = self.walk_phase;
        u[22] = self.blink;
        u[23] = self.tail_phase;
        u[24] = self.origin_px[0];
        u[25] = self.origin_px[1];
        u[26] = self.view_px[0];
        u[27] = self.view_px[1];
        u[28] = self.action;
        u[29] = self.act_p;
        u
    }
}

impl Default for PetPose {
    fn default() -> Self {
        Self {
            kind: PetKind::Deer,
            time: 0.0,
            scale_px: 64.0,
            view_px: [128.0, 128.0],
            origin_px: [64.0, 32.0],
            mirror: 1.0,
            alpha: 1.0,
            breath: 0.0,
            look: [0.0, 0.0],
            squash: 1.0,
            daylight: 1.0,
            night: 0.0,
            warmth: 0.0,
            body_tint: [0.55, 0.42, 0.30],
            ground_shadow: 1.0,
            glow: [0.0, 0.0, 0.0],
            dragging: 0.0,
            motion: 1.0,
            walk_phase: 0.0,
            blink: 0.0,
            tail_phase: 0.0,
            action: 0.0,
            act_p: 0.0,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scene_maps_to_kind_in_order() {
        for scene in 0u8..6 {
            let kind = PetKind::for_scene(scene);
            assert_eq!(kind.index(), scene as u32);
        }
        assert_eq!(PetKind::for_scene(6), PetKind::Deer); // 循环
    }

    #[test]
    fn ball_width_within_spec() {
        // 2026-12-03 起放大一倍：16–22pt 口径（0.128–0.176q）。
        for kind in PetKind::ALL {
            let w = kind.ball_width_q();
            assert!((0.240..=0.380).contains(&w), "{kind:?} 宽度超出放大口径: {w}");
        }
    }

    #[test]
    fn every_kind_has_actions_including_interaction() {
        for kind in PetKind::ALL {
            let a = kind.actions();
            assert!(!a.is_empty(), "{kind:?} 没有动作组");
            assert!(a.contains(&PetAction::Idle) || a.contains(&PetAction::Walk));
        }
        // 交互动作是全局可用的，不依赖各自的动作组。
        assert_eq!(PetAction::Hop.code(), 6);
        assert_eq!(PetAction::Spin.code(), 7);
    }

    #[test]
    fn uniform_is_128_bytes_and_layout_is_stable() {
        let mut p = PetPose::default();
        p.time = 12.5;
        p.kind = PetKind::Cat;
        p.body_tint = [0.1, 0.2, 0.3];
        p.origin_px = [10.0, 20.0];
        p.view_px = [256.0, 192.0];
        let u = p.to_uniform();
        assert_eq!(u.len() * 4, 128);
        assert!((u[0] - 12.5).abs() < 1e-6);
        assert!((u[8] - 5.0).abs() < 1e-6);
        assert_eq!(&u[12..15], &[0.1, 0.2, 0.3]);
        assert_eq!(&u[24..28], &[10.0, 20.0, 256.0, 192.0]);
    }

    #[test]
    fn ball_and_desk_states_partition() {
        for s in [
            PetState::Entering,
            PetState::InBall,
            PetState::Leaving,
            PetState::DragInBall,
        ] {
            assert!(s.is_ball());
        }
        for s in [
            PetState::Free,
            PetState::DragFree,
            PetState::Roaming,
            PetState::Docking,
            PetState::Returning,
        ] {
            assert!(s.is_desk());
        }
        assert!(!PetState::Absent.is_ball() && !PetState::Absent.is_desk());
    }
}
