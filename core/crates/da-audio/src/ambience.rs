//! 六张场景环境床（DESIGN §7 情景背景音）。
//!
//! 六个景色各配一张实时合成的白噪音床，全部零素材、无旋律、无节奏、天然无缝：
//! 0 湖 → 溪流，1 沙漠 → 风沙，2 海洋 → 海浪，3 小岛 → 林间风，
//! 4 乡村 → 田野风 + 虫鸣，5 城市 → 街道。
//!
//! 只用 std：粉红噪声用 Kellet 三极点滤波，布朗噪声走积分漏，带通用 TPT SVF
//! （任意频点都稳定）做高/低/带通。音频线程每帧调用 `advance` + `sample`，
//! 不分配、不加锁；同一时刻只合成 `mix` 里非零的那张床，切景靠 `mix` 交叉淡入淡出。

use std::f32::consts::PI;

use crate::samples::SampleBank;

/// 景色数量，与 `da_app::SCENE_COUNT` 一致。
pub const SCENE_COUNT: usize = 6;

const TAU: f32 = PI * 2.0;

/// 各床电平校准：让六张床的响度大体一致（峰值 ≈0.6、RMS ≈0.12）。
const BED_GAIN: [f32; SCENE_COUNT] = [0.70, 0.36, 0.36, 0.42, 0.66, 0.85];

/// 采样层的电平权重（采样已归一到 RMS 0.12）。
const SAMPLE_GAIN: [f32; SCENE_COUNT] = [0.42, 0.55, 1.00, 0.80, 1.08, 1.08];
/// 有采样时，程序层只做少量补充（给采样加一点流动感），而不是当主体。
const PROC_WITH_SAMPLE: f32 = 0.30;

/// 一个通道的 TPT 状态变量滤波状态。
#[derive(Clone, Copy, Default)]
struct Svf {
    ic1: f32,
    ic2: f32,
}

#[derive(Clone, Copy)]
struct SvfCoef {
    a1: f32,
    a2: f32,
    a3: f32,
    k: f32,
}

impl Svf {
    #[inline]
    fn run(&mut self, x: f32, c: SvfCoef) -> (f32, f32, f32) {
        let v3 = x - self.ic2;
        let v1 = c.a1 * self.ic1 + c.a2 * v3;
        let v2 = self.ic2 + c.a2 * self.ic1 + c.a3 * v3;
        self.ic1 = 2.0 * v1 - self.ic1;
        self.ic2 = 2.0 * v2 - self.ic2;
        (v2, v1, x - c.k * v1 - v2)
    }
}

#[inline]
fn svf_coef(fc: f32, sr: f32, q: f32) -> SvfCoef {
    let g = (PI * (fc / sr).clamp(0.0, 0.45)).tan();
    let k = 1.0 / q;
    let a1 = 1.0 / (1.0 + g * (g + k));
    let a2 = g * a1;
    let a3 = g * a2;
    SvfCoef { a1, a2, a3, k }
}

/// 系数只依赖采样率与固定截止频率，初始化时算一次，音频线程不再逐样点 tan。
#[derive(Clone, Copy)]
struct Coefs {
    stream_hp: SvfCoef,
    stream_lp: SvfCoef,
    stream_hi: SvfCoef,
    desert_hp: SvfCoef,
    desert_lp: SvfCoef,
    desert_rumble: SvfCoef,
    sand_hp: SvfCoef,
    waves_lp: SvfCoef,
    waves_lp2: SvfCoef,
    waves_low: SvfCoef,
    splash_hp: SvfCoef,
    trees_hp: SvfCoef,
    trees_lp_lo: SvfCoef,
    trees_lp_hi: SvfCoef,
    trees_hi: SvfCoef,
    country_hp: SvfCoef,
    country_lp_lo: SvfCoef,
    country_lp_hi: SvfCoef,
    insect_hp: SvfCoef,
    street_hp: SvfCoef,
    street_lp: SvfCoef,
    street_grain_lp: SvfCoef,
    street_low: SvfCoef,
}

impl Coefs {
    fn new(sr: f32) -> Self {
        Self {
            stream_hp: svf_coef(500.0, sr, 0.6),
            stream_lp: svf_coef(3_000.0, sr, 0.5),
            stream_hi: svf_coef(140.0, sr, 0.6),
            desert_hp: svf_coef(1_000.0, sr, 0.9),
            desert_lp: svf_coef(6_000.0, sr, 0.9),
            desert_rumble: svf_coef(120.0, sr, 0.7),
            sand_hp: svf_coef(3_000.0, sr, 0.9),
            waves_lp: svf_coef(600.0, sr, 0.8),
            waves_lp2: svf_coef(320.0, sr, 0.9),
            waves_low: svf_coef(160.0, sr, 0.8),
            splash_hp: svf_coef(1_600.0, sr, 1.0),
            trees_hp: svf_coef(1_000.0, sr, 0.9),
            trees_lp_lo: svf_coef(3_000.0, sr, 0.9),
            trees_lp_hi: svf_coef(4_800.0, sr, 0.9),
            trees_hi: svf_coef(2_600.0, sr, 0.7),
            country_hp: svf_coef(800.0, sr, 0.9),
            country_lp_lo: svf_coef(3_200.0, sr, 0.9),
            country_lp_hi: svf_coef(5_000.0, sr, 0.9),
            insect_hp: svf_coef(4_800.0, sr, 0.9),
            street_hp: svf_coef(200.0, sr, 0.8),
            street_lp: svf_coef(3_000.0, sr, 0.8),
            street_grain_lp: svf_coef(1_500.0, sr, 0.8),
            street_low: svf_coef(90.0, sr, 0.6),
        }
    }
}

#[inline]
fn lerp_coef(a: SvfCoef, b: SvfCoef, t: f32) -> SvfCoef {
    SvfCoef {
        a1: a.a1 + (b.a1 - a.a1) * t,
        a2: a.a2 + (b.a2 - a.a2) * t,
        a3: a.a3 + (b.a3 - a.a3) * t,
        k: a.k + (b.k - a.k) * t,
    }
}

/// 一次性颗粒（脚步 / 关门 / 车过 / 虫鸣 / 沙粒摩擦）：起音快、衰减慢。
#[derive(Clone, Copy, Default)]
struct Grain {
    active: bool,
    pos: f32,
    dur: f32,
    amp: f32,
    wait: f32,
}

impl Grain {
    #[inline]
    fn env(&self) -> f32 {
        if !self.active || self.dur <= 0.0 {
            return 0.0;
        }
        let p = (self.pos / self.dur).clamp(0.0, 1.0);
        // sin² 包络：前 1/4 冲起（短起音），后面长时间衰减
        let s = (PI * p.min(0.55) / 0.55 * 0.5).sin();
        s * s * self.amp
    }

    fn step(&mut self, dt: f32, rng: &mut Rng, wait: (f32, f32), dur: (f32, f32), amp: (f32, f32)) {
        if self.active {
            self.pos += dt;
            if self.pos >= self.dur {
                self.active = false;
                self.wait = wait.0 + (wait.1 - wait.0) * rng.next01();
            }
        } else {
            self.wait -= dt;
            if self.wait <= 0.0 {
                self.active = true;
                self.pos = 0.0;
                self.dur = dur.0 + (dur.1 - dur.0) * rng.next01();
                self.amp = amp.0 + (amp.1 - amp.0) * rng.next01();
                self.wait = 0.0;
            }
        }
    }
}

/// xorshift32 噪声源，编译期固定种子 → 同一次启动可复现。
#[derive(Clone)]
struct Rng {
    state: [u32; 16],
}

impl Rng {
    fn new() -> Self {
        Self {
            state: [
                0x9e37_79b9,
                0x85eb_ca6b,
                0xc2b2_ae35,
                0x27d4_eb2f,
                0x1656_67b1,
                0x2545_f491,
                0x1234_5678,
                0x6a09_e667,
                0x3c6e_f372,
                0xa409_3822,
                0x299f_31d0,
                0x082e_fa98,
                0xec4e_6c89,
                0x4528_21e6,
                0x38d0_13f7,
                0xbe54_66cf,
            ],
        }
    }

    #[inline]
    fn noise(&mut self, i: usize) -> f32 {
        let mut x = self.state[i];
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.state[i] = x;
        (x as i32 as f32) / i32::MAX as f32
    }

    #[inline]
    fn next01(&mut self) -> f32 {
        self.noise(15) * 0.5 + 0.5
    }
}

/// 六床合成器。`sample` 返回已经按 `mix` 加权、可直接与音乐相加的样点。
#[derive(Clone)]
pub struct Ambience {
    sr: f32,
    t: f32,
    rng: Rng,

    // 粉红噪声（两路源：A 给溪流/街道，B 给海浪）与布朗（A 街道底、B 海浪/沙漠底）
    pink_a: [[f32; 3]; 2],
    pink_b: [[f32; 3]; 2],
    brown_a: [f32; 2],
    brown_b: [f32; 2],

    // 各床滤波状态（每声道一套）
    stream_hp: [Svf; 2],
    stream_lp: [Svf; 2],
    stream_hi: [Svf; 2],
    waves_lp: [Svf; 2],
    waves_lp2: [Svf; 2],
    waves_low: [Svf; 2],
    splash_hp: [Svf; 2],
    trees_hp: [Svf; 2],
    trees_lp: [Svf; 2],
    trees_hi: [Svf; 2],
    street_hp: [Svf; 2],
    street_lp: [Svf; 2],
    street_low: [Svf; 2],
    street_grain_lp: [Svf; 2],
    country_hp: [Svf; 2],
    country_lp: [Svf; 2],
    insect_hp: [Svf; 2],
    desert_hp: [Svf; 2],
    desert_lp: [Svf; 2],
    desert_rumble: [Svf; 2],
    sand_hp: [Svf; 2],

    // 快速/慢速调制：溪流水花 AM、风林与风沙的慢速截止频率漂移
    am: [f32; 2],
    am_next: f32,
    am_timer: f32,
    slow: f32,
    slow_next: f32,
    slow_timer: f32,

    // 海浪缓涌（每帧算一次，全通道共用相位）
    swell: f32,
    crest: f32,

    street_grain: Grain,
    insect_grain: Grain,
    sand_grain: Grain,

    mix: [f32; SCENE_COUNT],
    /// 预计算的 SVF 系数，避免每样点重算 tan。
    coef: Coefs,
    /// 采样优先：有素材就由录音当主体，程序层退成 30% 的补充。
    bank: Option<SampleBank>,
    weather_mask: u8,
    dt: f32,
}

impl Ambience {
    pub fn new(sample_rate: f32) -> Self {
        Self {
            sr: sample_rate.max(8_000.0),
            t: 0.0,
            rng: Rng::new(),
            pink_a: [[0.0; 3]; 2],
            pink_b: [[0.0; 3]; 2],
            brown_a: [0.0; 2],
            brown_b: [0.0; 2],
            stream_hp: [Svf::default(); 2],
            stream_lp: [Svf::default(); 2],
            stream_hi: [Svf::default(); 2],
            waves_lp: [Svf::default(); 2],
            waves_lp2: [Svf::default(); 2],
            waves_low: [Svf::default(); 2],
            splash_hp: [Svf::default(); 2],
            trees_hp: [Svf::default(); 2],
            trees_lp: [Svf::default(); 2],
            trees_hi: [Svf::default(); 2],
            street_hp: [Svf::default(); 2],
            street_lp: [Svf::default(); 2],
            street_low: [Svf::default(); 2],
            street_grain_lp: [Svf::default(); 2],
            country_hp: [Svf::default(); 2],
            country_lp: [Svf::default(); 2],
            insect_hp: [Svf::default(); 2],
            desert_hp: [Svf::default(); 2],
            desert_lp: [Svf::default(); 2],
            desert_rumble: [Svf::default(); 2],
            sand_hp: [Svf::default(); 2],
            am: [0.7; 2],
            am_next: 0.7,
            am_timer: 0.0,
            slow: 0.5,
            slow_next: 0.5,
            slow_timer: 0.0,
            swell: 0.5,
            crest: 0.0,
            street_grain: Grain { wait: 0.4, ..Default::default() },
            insect_grain: Grain { wait: 0.2, ..Default::default() },
            sand_grain: Grain { wait: 0.1, ..Default::default() },
            mix: [0.0; SCENE_COUNT],
            coef: Coefs::new(sample_rate.max(8_000.0)),
            bank: SampleBank::load_default(),
            weather_mask: 0,
            dt: 1.0 / sample_rate.max(8_000.0),
        }
    }

    pub fn set_scene(&mut self, scene: u8) {
        let index = scene as usize % SCENE_COUNT;
        let mut mix = [0.0; SCENE_COUNT];
        mix[index] = 1.0;
        self.set_mix(mix);
    }

    /// 直接指定六张床的权重（0–1），用于淡入淡出或测试。
    pub fn set_mix(&mut self, mix: [f32; SCENE_COUNT]) {
        self.mix = mix.map(|g| g.clamp(0.0, 1.0));
        if let Some(bank) = self.bank.as_mut() {
            let weighted: [f32; SCENE_COUNT] =
                std::array::from_fn(|i| self.mix[i] * SAMPLE_GAIN[i]);
            bank.set_scene_mix(weighted);
        }
    }

    /// 七路天气床开关（bit0 雨、1 风、2 水、3 雷、4 虫、5 浪、6 鸟），`gain` 是总音量。
    pub fn set_weather(&mut self, mask: u8, gain: f32) {
        self.weather_mask = mask;
        if let Some(bank) = self.bank.as_mut() {
            let gain = gain.clamp(0.0, 1.0) * 0.95;
            let mix: [f32; 7] =
                std::array::from_fn(|i| if mask & (1 << i) != 0 { gain } else { 0.0 });
            bank.set_weather_mix(mix);
        }
    }

    /// 每路独立的天气床增益（已含档位、滑杆与间隔门控），0 表示该路静音。
    pub fn set_weather_gains(&mut self, gains: [f32; 7]) {
        self.weather_mask = 0;
        for (i, gain) in gains.iter().enumerate() {
            if *gain > 0.0 {
                self.weather_mask |= 1 << i;
            }
        }
        if let Some(bank) = self.bank.as_mut() {
            bank.set_weather_mix(gains.map(|g| g.clamp(0.0, 1.0) * 0.95));
        }
    }

    pub fn weather(&self) -> u8 {
        self.weather_mask
    }

    pub fn has_samples(&self) -> bool {
        self.bank.is_some()
    }

    /// 采样目录里是否有某张床的素材。
    pub fn scene_has_sample(&self, scene: usize) -> bool {
        self.bank.as_ref().map(|b| b.has_scene(scene)).unwrap_or(false)
    }

    pub fn set_sr(&mut self, sr: f32) {
        self.sr = sr.max(8_000.0);
        self.coef = Coefs::new(self.sr);
        self.dt = 1.0 / self.sr;
    }

    pub fn mix(&self) -> [f32; SCENE_COUNT] {
        self.mix
    }

    pub fn sample_rate(&self) -> f32 {
        self.sr
    }

    /// 推进一帧：时间、调制器、颗粒调度、海浪涌起。
    pub fn advance(&mut self, dt: f32) {
        let dt = dt.clamp(0.0, 0.05);
        self.t = (self.t + dt) % 3600.0;

        // 快速随机 AM（水花）：25–90ms 换一次目标，随后平滑追上去。
        self.am_timer -= dt;
        if self.am_timer <= 0.0 {
            self.am_next = self.rng.next01();
            self.am_timer = 0.025 + 0.065 * self.rng.next01();
        }
        let am_alpha = (dt * 30.0).clamp(0.0, 1.0);
        for a in self.am.iter_mut() {
            *a += (self.am_next - *a) * am_alpha;
        }

        // 慢速漂移（风林截止、风沙颗粒密度）：1.5–3.5s 换一次目标。
        self.slow_timer -= dt;
        if self.slow_timer <= 0.0 {
            self.slow_next = self.rng.next01();
            self.slow_timer = 1.5 + 2.0 * self.rng.next01();
        }
        self.slow += (self.slow_next - self.slow) * (dt * 0.8).clamp(0.0, 1.0);

        // 海浪：13.5s 一个涌，再叠一个 31s 的慢周期错开，涌的曲线压平一些。
        let phase = TAU / 13.5 * self.t + 0.45 * (TAU / 31.0 * self.t).sin();
        let s = 0.5 + 0.5 * phase.sin();
        let s2 = s * s;
        self.swell = 0.45 + 0.55 * s2;
        self.crest = ((s - 0.58) / 0.42).clamp(0.0, 1.0);

        // 颗粒调度。
        let density = 0.30 + 0.70 * self.slow;
        self.street_grain
            .step(dt, &mut self.rng, (0.10, 0.80), (0.08, 0.35), (0.15, 0.55));
        self.insect_grain
            .step(dt, &mut self.rng, (0.10, 0.55), (0.05, 0.12), (0.10, 0.35));
        self.sand_grain.step(
            dt,
            &mut self.rng,
            (0.05 / density, 0.30 / density),
            (0.03, 0.10),
            (0.10, 0.40),
        );
    }

    /// 每个声道的当前样点（六床加权和；有采样时采样为主体）。
    pub fn sample(&mut self, ch: usize) -> f32 {
        let ch = ch & 1;
        let proc_weight = if self.bank.is_some() { PROC_WITH_SAMPLE } else { 1.0 };
        let mut out = 0.0;
        if self.mix[0] > 0.0 {
            out += self.lake(ch) * (self.mix[0] * BED_GAIN[0] * proc_weight);
        }
        if self.mix[1] > 0.0 {
            out += self.desert(ch) * (self.mix[1] * BED_GAIN[1] * proc_weight);
        }
        if self.mix[2] > 0.0 {
            out += self.waves(ch) * (self.mix[2] * BED_GAIN[2] * proc_weight);
        }
        if self.mix[3] > 0.0 {
            out += self.trees(ch) * (self.mix[3] * BED_GAIN[3] * proc_weight);
        }
        if self.mix[4] > 0.0 {
            out += self.country(ch) * (self.mix[4] * BED_GAIN[4] * proc_weight);
        }
        if self.mix[5] > 0.0 {
            out += self.street(ch) * (self.mix[5] * BED_GAIN[5] * proc_weight);
        }
        if let Some(bank) = self.bank.as_mut() {
            let dt = self.dt;
            out += bank.sample(dt);
        }
        out
    }

    // ---- 噪声源 ----

    #[inline]
    fn pink(&mut self, a: bool, ch: usize, i: usize) -> f32 {
        let w = self.rng.noise(i);
        let s = if a { &mut self.pink_a[ch] } else { &mut self.pink_b[ch] };
        s[0] = 0.99765 * s[0] + w * 0.0990460;
        s[1] = 0.96300 * s[1] + w * 0.2965164;
        s[2] = 0.57000 * s[2] + w * 1.0526913;
        (s[0] + s[1] + s[2] + w * 0.1848) * 0.16
    }

    #[inline]
    fn brown(&mut self, a: bool, ch: usize, i: usize) -> f32 {
        let w = self.rng.noise(i);
        let b = if a { &mut self.brown_a[ch] } else { &mut self.brown_b[ch] };
        *b = (*b + 0.020 * w) * 0.996;
        *b * 3.2
    }

    // ---- 六张床 ----

    /// 0 平静湖水：粉红噪声 500Hz–3kHz 很轻的一层水体，几乎无颗粒，
    /// 振幅只做极缓慢（约 30 秒一轮）的起伏，布朗低频铺底，安静柔和。
    fn lake(&mut self, ch: usize) -> f32 {
        let pink = self.pink(true, ch, ch);
        let hp = self.stream_hp[ch].run(pink, self.coef.stream_hp).2;
        let lp = self.stream_lp[ch].run(hp, self.coef.stream_lp).0;
        let brown = self.brown(false, ch, ch + 4);
        let low = self.stream_hi[ch].run(brown, self.coef.stream_hi).0;
        // 极缓慢的水面呼吸：0.03Hz ≈ 33 秒一轮，幅度很浅。
        let tide = 0.5 + 0.5 * (TAU * 0.03 * self.t).sin();
        (lp * (0.80 + 0.20 * tide) * 0.62 + low * 0.22) * 0.62
    }

    /// 1 沙漠：白噪 1–6kHz 风沙 + 颗粒密度随风起伏的沙粒摩擦 + 布朗低频底。
    fn desert(&mut self, ch: usize) -> f32 {
        let white = self.rng.noise(ch + 2);
        let hp = self.desert_hp[ch].run(white, self.coef.desert_hp).2;
        let lp = self.desert_lp[ch].run(hp, self.coef.desert_lp).0;
        let gust = 0.55 + 0.45 * self.slow;
        let sand = self.rng.noise(ch + 5) * self.sand_grain.env();
        let grains = self.sand_hp[ch].run(sand, self.coef.sand_hp).2;
        let brown = self.brown(false, ch, ch + 3);
        let rumble = self.desert_rumble[ch].run(brown, self.coef.desert_rumble).0;
        lp * gust * 0.85 + grains * 0.55 * (0.35 + 0.65 * gust) + rumble * 0.18
    }

    /// 2 海浪：粉红噪声低通铺一层持续浪底，缓涌只在它上面加厚薄；
    /// 涌的周期约 13 秒且两周期错相，浪花只在最高处轻微带一点，整体舒缓连续。
    fn waves(&mut self, ch: usize) -> f32 {
        let pink = self.pink(false, ch, ch + 1);
        let lp1 = self.waves_lp[ch].run(pink, self.coef.waves_lp).0;
        let lp2 = self.waves_lp2[ch].run(lp1, self.coef.waves_lp2).0;
        let white = self.rng.noise(ch + 6);
        let splash = self.splash_hp[ch].run(white, self.coef.splash_hp).2;
        let brown = self.brown(false, ch, ch + 3);
        let low = self.waves_low[ch].run(brown, self.coef.waves_low).0;
        // 持续底占大头，涌只做轻微的厚薄变化，所以听起来一直在缓动而不是一阵阵。
        lp2 * (0.58 + 0.42 * self.swell) * 1.10
            + splash * (0.04 + 0.16 * self.crest) * 0.40
            + low * 0.34
    }

    /// 3 小岛：林间风——白噪 1–6kHz，截止频率慢速漂移，细碎连续沙沙声。
    fn trees(&mut self, ch: usize) -> f32 {
        let white = self.rng.noise(ch + 2);
        let hp = self.trees_hp[ch].run(white, self.coef.trees_hp).2;
        // 慢速漂移的截止频率在两端预计算系数之间插值，避免每样点 tan。
        let lp_coef = lerp_coef(self.coef.trees_lp_lo, self.coef.trees_lp_hi, self.slow);
        let lp = self.trees_lp[ch].run(hp, lp_coef).0;
        let hi = self.trees_hi[ch].run(white, self.coef.trees_hi).1;
        (lp * (0.78 + 0.22 * self.slow) + hi * 0.02) * 0.68
    }

    /// 4 乡村：白噪 800–5kHz 风 + 慢速滤波调制 + 随机高频虫鸣脉冲。
    fn country(&mut self, ch: usize) -> f32 {
        let white = self.rng.noise(ch + 4);
        let hp = self.country_hp[ch].run(white, self.coef.country_hp).2;
        let lp_coef = lerp_coef(self.coef.country_lp_lo, self.coef.country_lp_hi, self.slow);
        let lp = self.country_lp[ch].run(hp, lp_coef).0;
        let wind = lp * (0.55 + 0.45 * self.slow) * 0.95;
        let insect_noise = self.rng.noise(ch + 7) * self.insect_grain.env();
        let insect = self.insect_hp[ch].run(insect_noise, self.coef.insect_hp).2;
        wind + insect * 1.1
    }

    /// 5 城市：粉红噪声 200Hz–3kHz 街道底 + 随机短促颗粒（脚步/关门/车过）。
    fn street(&mut self, ch: usize) -> f32 {
        let pink = self.pink(true, ch, ch + 2);
        let hp = self.street_hp[ch].run(pink, self.coef.street_hp).2;
        let lp = self.street_lp[ch].run(hp, self.coef.street_lp).0;
        let grain_noise = self.rng.noise(ch + 5) * self.street_grain.env();
        let grain = self.street_grain_lp[ch]
            .run(grain_noise, self.coef.street_grain_lp)
            .0;
        let rumble = self.brown(true, ch, ch + 1);
        let low = self.street_low[ch].run(rumble, self.coef.street_low).0;
        lp * 0.85 + grain * 0.9 + low * 0.22
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 跑一段，返回 (峰值, RMS)。
    fn run(scene: u8, seconds: f32) -> (f32, f32) {
        let sr = 48_000.0;
        let dt = 1.0 / sr;
        let mut amb = Ambience::new(sr);
        amb.set_scene(scene);
        let mut peak = 0.0f32;
        let mut sum = 0.0f64;
        let mut n = 0u64;
        for _ in 0..(seconds * sr) as usize {
            amb.advance(dt);
            for ch in 0..2 {
                let s = amb.sample(ch);
                assert!(s.is_finite(), "scene {scene} 输出了 NaN/Inf");
                peak = peak.max(s.abs());
                sum += (s as f64) * (s as f64);
                n += 1;
            }
        }
        (peak, ((sum / n as f64).sqrt()) as f32)
    }

    #[test]
    fn every_scene_is_finite_and_audible() {
        for scene in 0..SCENE_COUNT as u8 {
            let (peak, rms) = run(scene, 3.0);
            eprintln!("scene {scene}: peak={peak:.3} rms={rms:.3}");
            assert!(peak < 0.85, "scene {scene} 峰值过高: {peak}");
            // 平静湖水本来就要更安静一些，允许它低于其它床的下限。
            let floor = if scene == 0 { 0.035 } else { 0.06 };
            assert!(rms > floor, "scene {scene} 太安静: rms={rms}");
        }
    }

    #[test]
    fn scene_mix_isolates_one_bed() {
        let mut amb = Ambience::new(48_000.0);
        amb.set_mix([0.0; SCENE_COUNT]);
        amb.set_scene(3);
        assert_eq!(amb.mix(), [0.0, 0.0, 0.0, 1.0, 0.0, 0.0]);
        amb.set_scene(9);
        assert_eq!(amb.mix()[3], 1.0, "场景 id 需要按 6 取模");
    }

    #[test]
    fn weather_beds_play_samples() {
        let dir = std::path::Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../assets/ambience"));
        if !dir.is_dir() {
            return;
        }
        let mut amb = Ambience::new(48_000.0);
        amb.set_mix([0.0; SCENE_COUNT]);
        amb.set_weather(0b111, 1.0);
        let mut peak = 0.0f32;
        for _ in 0..4_800 {
            amb.advance(1.0 / 48_000.0);
            peak = peak.max(amb.sample(0).abs());
        }
        assert!(peak > 0.02, "雨/风/水应能听到采样，峰值={peak}");
        amb.set_weather(0, 1.0);
        for _ in 0..4_800 {
            amb.advance(1.0 / 48_000.0);
            assert_eq!(amb.sample(0), 0.0, "关掉后天气床必须完全静音");
        }
    }

    #[test]
    fn silent_mix_outputs_zero() {
        let mut amb = Ambience::new(48_000.0);
        amb.set_mix([0.0; SCENE_COUNT]);
        for _ in 0..1_000 {
            amb.advance(1.0 / 48_000.0);
            assert_eq!(amb.sample(0), 0.0);
        }
    }
}
