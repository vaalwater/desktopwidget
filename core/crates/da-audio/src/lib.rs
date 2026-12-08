//! 音频三总线与环境床（DESIGN §7）。
//!
//! 总线规则保持为纯函数；`audio` feature 打开时用 miniaudio 的播放设备回调
//! 实时合成雨 / 风 / 水三层环境床。设备线程只做 DSP 和淡变，不读文件、不分配。

use da_types::{EnvironmentState, PrecipKind};

#[cfg(feature = "audio")]
pub mod jamendo;
#[cfg(feature = "audio")]
pub mod ambience;
#[cfg(feature = "audio")]
pub mod samples;
#[cfg(feature = "audio")]
pub use jamendo::{JamendoClient, MusicPlayer};

/// 播放场景。决定三条总线的目标增益。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Scene {
    /// 首次启动默认静音（DESIGN §7.2）
    Muted,
    /// 只放环境音
    AmbientOnly,
    /// 用户在放音乐 → 环境层 duck
    Playing,
    /// 10 分钟无操作，环境层渐入
    Idle,
}

/// 返回 `[bus_a 环境床, bus_b 气氛和声, bus_c 用户音乐]`。
pub fn bus_gains(scene: Scene) -> [f32; 3] {
    match scene {
        Scene::Muted => [0.0, 0.0, 0.0],
        Scene::AmbientOnly => [1.0, 0.7, 0.0],
        Scene::Playing => [0.25, 0.30, 1.0],
        Scene::Idle => [1.0, 0.8, 0.6],
    }
}

/// duck 包络：attack 150ms / release 1200ms，线性幅度（避免"抽气"）。
pub fn duck_step(current: f32, target: f32, dt: f32) -> f32 {
    let tau = if target < current { 0.150 } else { 1.200 };
    current + (target - current) * (dt / tau).clamp(0.0, 1.0)
}

fn unit(x: f32) -> f32 {
    if x.is_finite() {
        x.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

/// 三张床的相对权重：`[rain, wind, water]`（0–1）。
///
/// 天气走 `precipitation / precip_kind / cloud_cover / wind_speed / humidity`，
/// 时间走 `daylight`（0 夜 … 1 正午）：夜里水声和雨声更明显，风声略抬一点。
pub fn bed_gains(env: &EnvironmentState) -> [f32; 3] {
    let p = unit(env.precipitation);
    let cloud = unit(env.cloud_cover);
    let humidity = unit(env.humidity);
    let night = (1.0 - unit(env.daylight)).powf(1.5);

    let rain = match env.precip_kind {
        PrecipKind::Rain | PrecipKind::Sleet | PrecipKind::Thunder => 0.15 + 0.85 * p,
        PrecipKind::Snow => 0.05,
        PrecipKind::None => 0.03 * cloud,
    };

    let wind = (0.10 + 0.90 * unit(env.wind_speed / 12.0))
        * (0.55 + 0.45 * cloud)
        * (1.0 + 0.20 * night);

    let wet_extra = if env.precip_kind.is_wet() { 0.12 * p } else { 0.0 };
    let water = 0.14 + 0.20 * humidity + 0.16 * night + 0.10 * cloud + wet_extra;

    [unit(rain), unit(wind), unit(water)]
}

/// 把环境权重、播放场景和总音量折成三张床的实际目标增益。
pub fn mix_gains(env: &EnvironmentState, scene: Scene, master: f32) -> [f32; 3] {
    let bus_a = unit(bus_gains(scene)[0]) * unit(master);
    let beds = bed_gains(env);
    [beds[0] * bus_a, beds[1] * bus_a, beds[2] * bus_a]
}

/// `DA_AUDIO=0|off|false` 可静音；默认开启（demo 阶段需要能直接听到）。
pub fn audio_enabled() -> bool {
    !matches!(
        std::env::var("DA_AUDIO")
            .ok()
            .as_deref()
            .map(str::trim)
            .map(str::to_ascii_lowercase)
            .as_deref(),
        Some("0") | Some("off") | Some("false") | Some("no")
    )
}

/// `DA_AUDIO_DEBUG=1` 每秒打印一次目标增益，用来定位"没声音"。
pub fn audio_debug() -> bool {
    matches!(
        std::env::var("DA_AUDIO_DEBUG")
            .ok()
            .as_deref()
            .map(str::trim)
            .map(str::to_ascii_lowercase)
            .as_deref(),
        Some("1") | Some("on") | Some("true") | Some("yes")
    )
}

/// 场景环境床的目标增益：天气开关打开、或滑杆拉到 0 时让位。
pub fn scene_ambience_gain(bus: f32, volume: f32, weather_mask: u32) -> f32 {
    if weather_mask & 0x7f != 0 {
        0.0
    } else {
        bus * volume.clamp(0.0, 1.0)
    }
}

/// 音频线程每帧重新计算两张床的实际增益。
///
/// `scene_base` / `weather_base` 只含 duck 与播放场景；用户音量和天气让位在这里
/// 现算，避免切景等控制路径把旧音量带回来。
#[cfg(any(feature = "audio", test))]
fn effective_bed_gains(
    scene_base: f32,
    weather_base: f32,
    volume: f32,
    weather_mask: u32,
) -> [f32; 2] {
    [
        scene_ambience_gain(scene_base, volume, weather_mask),
        weather_base * volume.clamp(0.0, 1.0),
    ]
}

/// 天气床（雨/风/水）当前默认关闭：背景音已改成六张按景色切换的环境床，
/// 雨声等天气联动留到下一步再做。`DA_WEATHER_BEDS=1` 可临时打开旧的三张天气床。
pub fn weather_beds_enabled() -> bool {
    matches!(
        std::env::var("DA_WEATHER_BEDS")
            .ok()
            .as_deref()
            .map(str::trim)
            .map(str::to_ascii_lowercase)
            .as_deref(),
        Some("1") | Some("on") | Some("true") | Some("yes")
    )
}

#[cfg(feature = "audio")]
mod engine {
    use super::*;
    use anyhow::{Context, Result};
    use da_types::{MusicError, MusicState, Track};
    use miniaudio::{Device, DeviceConfig, DeviceType, Format};
    #[cfg(target_os = "ios")]
    use miniaudio::{Backend, Context as MaContext, ContextConfig, IOSSessionCategory};
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::Arc;

    const SAMPLE_RATE: u32 = 48_000;
    const CHANNELS: u32 = 2;
    const TAU: f32 = std::f32::consts::TAU;

    /// 音频线程与控制线程之间只传原子值；不加锁、不分配。
    struct Controls {
        target: [AtomicU32; 3],
        /// 场景 duck 后的音乐总线增益。
        music_gain: AtomicU32,
        /// 用户在菜单里设的音乐音量（0–1），与 duck 增益相乘。
        music_volume: AtomicU32,
        peak: AtomicU32,
        /// 下一次音频回调先把平滑状态清零，避免静音停设备后恢复时硬切。
        reset: AtomicU32,
        /// 当前景色 id（0–5），场景环境床按它切换。
        scene_index: AtomicU32,
        /// 场景床总线基准增益（含 duck / 暂停，不含用户音量与天气让位）。
        amb_gain: AtomicU32,
        /// 用户在菜单里设的音效音量（0 = 关闭）；音频线程每帧读取。
        amb_volume: AtomicU32,
        /// 雨/风/水天气床开关位：bit0 雨、bit1 风、bit2 水。
        weather: AtomicU32,
        /// 天气床总线基准增益（含 duck / 暂停，不含用户音量）。
        weather_gain: AtomicU32,
        /// 七路天气床每路档位增益：0 关闭 / 0.35 弱 / 0.65 中 / 1.0 强。
        weather_levels: [AtomicU32; 7],
        /// 每路循环间隔秒数：0 为无缝循环。
        weather_intervals: [AtomicU32; 7],
        music: Arc<jamendo::MusicShared>,
    }

    impl Controls {
        fn new(target: [f32; 3], music: Arc<jamendo::MusicShared>) -> Self {
            let controls = Self {
                target: std::array::from_fn(|_| AtomicU32::new(0)),
                music_gain: AtomicU32::new(0.0f32.to_bits()),
                music_volume: AtomicU32::new(1.0f32.to_bits()),
                peak: AtomicU32::new(0.0f32.to_bits()),
                reset: AtomicU32::new(0),
                scene_index: AtomicU32::new(0),
                amb_gain: AtomicU32::new(0.0f32.to_bits()),
                amb_volume: AtomicU32::new(1.0f32.to_bits()),
                weather: AtomicU32::new(0),
                weather_gain: AtomicU32::new(0.0f32.to_bits()),
                weather_levels: std::array::from_fn(|_| AtomicU32::new(0.0f32.to_bits())),
                weather_intervals: std::array::from_fn(|_| AtomicU32::new(0)),
                music,
            };
            controls.set(target);
            controls
        }

        fn set_scene_index(&self, scene: u8) {
            self.scene_index.store(scene as u32, Ordering::Relaxed);
        }

        fn scene_index(&self) -> usize {
            self.scene_index.load(Ordering::Relaxed) as usize % ambience::SCENE_COUNT
        }

        fn set_amb_gain(&self, gain: f32) {
            self.amb_gain.store(gain.to_bits(), Ordering::Relaxed);
        }

        fn amb_gain(&self) -> f32 {
            f32::from_bits(self.amb_gain.load(Ordering::Relaxed))
        }

        fn set_amb_volume(&self, volume: f32) {
            self.amb_volume.store(volume.clamp(0.0, 1.0).to_bits(), Ordering::Relaxed);
        }

        fn amb_volume(&self) -> f32 {
            f32::from_bits(self.amb_volume.load(Ordering::Relaxed))
        }

        fn set_weather(&self, mask: u32) {
            self.weather.store(mask & 0x7f, Ordering::Relaxed);
        }

        fn weather(&self) -> u32 {
            self.weather.load(Ordering::Relaxed) & 0x7f
        }

        fn set_weather_gain(&self, gain: f32) {
            self.weather_gain.store(gain.clamp(0.0, 1.0).to_bits(), Ordering::Relaxed);
        }

        fn weather_gain(&self) -> f32 {
            f32::from_bits(self.weather_gain.load(Ordering::Relaxed))
        }

        /// 同时设置七路档位与间隔；有档位的路自动打开天气床（场景床让位）。
        fn set_weather_levels(&self, levels: [f32; 7], intervals: [u32; 7]) {
            let mut mask = 0u32;
            for i in 0..7 {
                let level = levels[i].clamp(0.0, 1.0);
                self.weather_levels[i].store(level.to_bits(), Ordering::Relaxed);
                self.weather_intervals[i].store(intervals[i].min(3600), Ordering::Relaxed);
                if level > 0.0 {
                    mask |= 1 << i;
                }
            }
            self.weather.store(mask, Ordering::Relaxed);
        }

        fn weather_levels(&self) -> [f32; 7] {
            std::array::from_fn(|i| {
                f32::from_bits(self.weather_levels[i].load(Ordering::Relaxed))
            })
        }

        fn weather_intervals(&self) -> [u32; 7] {
            std::array::from_fn(|i| self.weather_intervals[i].load(Ordering::Relaxed))
        }

        fn set_music_gain(&self, gain: f32) {
            self.music_gain.store(gain.to_bits(), Ordering::Relaxed);
        }

        fn music_gain(&self) -> f32 {
            f32::from_bits(self.music_gain.load(Ordering::Relaxed))
        }

        fn set_music_volume(&self, volume: f32) {
            self.music_volume
                .store(volume.clamp(0.0, 1.0).to_bits(), Ordering::Relaxed);
        }

        fn music_volume(&self) -> f32 {
            f32::from_bits(self.music_volume.load(Ordering::Relaxed))
        }

        fn music(&self) -> &Arc<jamendo::MusicShared> {
            &self.music
        }

        fn set(&self, gains: [f32; 3]) {
            for (slot, gain) in self.target.iter().zip(gains) {
                slot.store(gain.to_bits(), Ordering::Relaxed);
            }
        }

        fn get(&self) -> [f32; 3] {
            std::array::from_fn(|i| f32::from_bits(self.target[i].load(Ordering::Relaxed)))
        }

        fn request_reset(&self) {
            self.reset.store(1, Ordering::Release);
        }

        fn take_reset(&self) -> bool {
            self.reset.swap(0, Ordering::AcqRel) != 0
        }

        fn report_peak(&self, peak: f32) {
            self.peak.store(peak.to_bits(), Ordering::Relaxed);
        }

        fn take_peak(&self) -> f32 {
            f32::from_bits(self.peak.swap(0.0f32.to_bits(), Ordering::Relaxed))
        }
    }

    /// 实时合成器：三床共用一组确定性噪声源，按帧淡变。
    #[derive(Clone)]
    struct Synth {
        rng: [u32; 6],
        rain_lp: [f32; 2],
        rain_lp2: [f32; 2],
        wind_brown: [f32; 2],
        wind_lp: [f32; 2],
        water_fast: [f32; 2],
        water_slow: [f32; 2],
        phase_wind: f32,
        phase_water: f32,
        phase_rain: f32,
        /// 七路天气床各自的循环计时（秒），用于间隔周期门控。
        weather_elapsed: [f32; 7],
        /// 七路天气床平滑后的当前增益，避免间隔切换时硬切出咔哒声。
        weather_smooth: [f32; 7],
        current: [f32; 3],
        current_music: f32,
        /// 六张场景环境床。
        ambience: ambience::Ambience,
        /// 场景床当前的交叉淡入淡出权重（帧尾推进）。
        amb_mix: [f32; ambience::SCENE_COUNT],
    }

    impl Synth {
        fn new() -> Self {
            Self {
                rng: [0x9e37_79b9, 0x85eb_ca6b, 0xc2b2_ae35, 0x27d4_eb2f, 0x1656_67b1, 0x2545_f491],
                rain_lp: [0.0; 2],
                rain_lp2: [0.0; 2],
                wind_brown: [0.0; 2],
                wind_lp: [0.0; 2],
                water_fast: [0.0; 2],
                water_slow: [0.0; 2],
                phase_wind: 0.0,
                phase_water: 0.7,
                phase_rain: 2.1,
                weather_elapsed: [0.0; 7],
                weather_smooth: [0.0; 7],
                current: [0.0; 3],
                current_music: 0.0,
                ambience: ambience::Ambience::new(SAMPLE_RATE as f32),
                amb_mix: [0.0; ambience::SCENE_COUNT],
            }
        }

        #[inline]
        fn noise(&mut self, index: usize) -> f32 {
            let mut x = self.rng[index];
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            self.rng[index] = x;
            (x as i32 as f32) / i32::MAX as f32
        }

        #[inline]
        fn one_pole(state: &mut f32, input: f32, coeff: f32) -> f32 {
            *state += coeff * (input - *state);
            *state
        }

        #[inline]
        fn soft_clip(x: f32) -> f32 {
            x / (1.0 + x.abs() * 0.45)
        }

        fn render(
            &mut self,
            controls: &Controls,
            sample_rate: f32,
            output: &mut miniaudio::FramesMut,
        ) {
            let frames = output.frame_count();
            if frames == 0 {
                return;
            }
            if controls.take_reset() {
                self.current = [0.0; 3];
                self.current_music = 0.0;
                self.amb_mix = [0.0; ambience::SCENE_COUNT];
                self.weather_smooth = [0.0; 7];
                self.ambience.set_mix(self.amb_mix);
            }
            let target = controls.get();
            // 本帧使用上一帧平滑后的增益；target 只用于帧尾推进。
            // 用户音量是独立于 bus 的乘数，静音时必须先把它并进增益，
            // 否则 bus 仍然非零，下面的 silent 快速路径不会触发。
            let gains = if controls.amb_volume() <= 1e-6 {
                [0.0; 3]
            } else {
                self.current
            };
            let music_gain = controls.music_gain();
            let music_volume = controls.music_volume();
            let sr = sample_rate.max(1.0);
            if (self.ambience.sample_rate() - sr).abs() > 1.0 {
                self.ambience = ambience::Ambience::new(sr);
                self.amb_mix = [0.0; ambience::SCENE_COUNT];
            }
            let scene_index = controls.scene_index();
            let [amb_gain, weather_gain] = effective_bed_gains(
                controls.amb_gain(),
                controls.weather_gain(),
                controls.amb_volume(),
                controls.weather(),
            );

            // 静音/暂停时不要继续跑整条 DSP：设备回调仍然存在，但只写零。
            // 这是之前「默认静音仍然发热」的根因。
            let silent = gains.iter().all(|g| *g <= 1e-6)
                && self.current_music <= 1e-6
                && amb_gain <= 1e-6
                && weather_gain <= 1e-6
                && music_gain <= 1e-6;
            if silent {
                for frame in output.frames_mut::<f32>() {
                    for sample in frame.iter_mut() {
                        *sample = 0.0;
                    }
                }
                controls.report_peak(0.0);
                return;
            }

            let mut music_buf = [0.0f32; 4096];
            let wanted = (frames * CHANNELS as usize).min(music_buf.len());
            let music_samples = if music_gain > 0.0 || self.current_music > 0.0 {
                controls.music().read_frames(&mut music_buf[..wanted])
            } else {
                0
            };
            let weather_levels = controls.weather_levels();
            let weather_intervals = controls.weather_intervals();
            let weather_active = (weather_gain > 1e-6
                && weather_levels.iter().any(|v| *v > 1e-6))
                || self.weather_smooth.iter().any(|v| *v > 1e-6);
            // alpha 只跟采样率和 tau 有关，放在帧循环外算，避免每个采样点 7 次 exp。
            let weather_alpha_down = (1.0 - (-1.0 / (sr * 0.25)).exp()).clamp(0.0, 1.0);
            let weather_alpha_up = (1.0 - (-1.0 / (sr * 0.40)).exp()).clamp(0.0, 1.0);
            // 旧雨/风/水三床默认关闭；增益为 0 时整段 DSP 只会被乘掉，直接跳过。
            let legacy_active = gains.iter().any(|g| *g > 1e-6)
                || self.current.iter().any(|g| *g > 1e-6);
            let mut weather_mix = [0.0f32; 7];
            let mut peak = 0.0f32;
            let dw = TAU * 0.055 / sr;
            let wa = TAU * 0.110 / sr;
            let dr = TAU * 0.270 / sr;

            for (frame_index, frame) in output.frames_mut::<f32>().enumerate() {
                self.ambience.advance(1.0 / sr);
                self.phase_wind = (self.phase_wind + dw) % TAU;
                self.phase_water = (self.phase_water + wa) % TAU;
                self.phase_rain = (self.phase_rain + dr) % TAU;

                    if weather_active {
                        // 间隔周期：播放 12 秒后静音 interval 秒；interval = 0 时无缝循环。
                        // 目标增益经一阶低通平滑：淡出 0.25s、淡入 0.40s，避免硬切咔哒声。
                        for i in 0..7 {
                            self.weather_elapsed[i] += 1.0 / sr;
                            let interval = weather_intervals[i] as f32;
                            let playing = interval <= 0.0
                                || (self.weather_elapsed[i] % (12.0 + interval)) < 12.0;
                            let target_gain = if playing {
                                weather_levels[i] * weather_gain
                            } else {
                                0.0
                            };
                            let alpha = if target_gain < self.weather_smooth[i] {
                                weather_alpha_down
                            } else {
                                weather_alpha_up
                            };
                            self.weather_smooth[i] +=
                                (target_gain - self.weather_smooth[i]) * alpha;
                            weather_mix[i] = self.weather_smooth[i];
                        }
                    }

                let (gust, ripple, patter) = if legacy_active {
                    (
                        0.55 + 0.30 * self.phase_wind.sin()
                            + 0.15 * (self.phase_wind * 0.37).sin(),
                        0.78 + 0.22 * self.phase_water.sin(),
                        0.86 + 0.14 * self.phase_rain.sin(),
                    )
                } else {
                    (0.0, 0.0, 0.0)
                };

                for ch in 0..frame.len().min(2) {
                    let mut mixed = self.ambience.sample(ch);
                    if legacy_active {
                        // 雨：高频沙沙（白噪去低频）+ 中频雨点密度。
                        let n_rain = self.noise(ch);
                        let hiss_lp = Self::one_pole(&mut self.rain_lp[ch], n_rain, 0.020);
                        let hiss = n_rain - hiss_lp;
                        let patter_lp = Self::one_pole(&mut self.rain_lp2[ch], n_rain, 0.220);
                        let rain_sample = (0.70 * hiss + 0.50 * patter_lp) * patter * 0.95;

                        // 风：布朗噪声低通 + 慢速阵风包络。
                        let n_wind = self.noise(ch + 2);
                        self.wind_brown[ch] = (self.wind_brown[ch] + 0.020 * n_wind) * 0.996;
                        let wind_lp =
                            Self::one_pole(&mut self.wind_lp[ch], self.wind_brown[ch] * 2.5, 0.035);
                        let wind_sample = wind_lp * gust * 1.60;

                        // 水：带通噪声 + 慢速涌动。
                        let n_water = self.noise(ch + 4);
                        let fast = Self::one_pole(&mut self.water_fast[ch], n_water, 0.120);
                        let slow = Self::one_pole(&mut self.water_slow[ch], n_water, 0.008);
                        let ripple_tone = (self.phase_water + ch as f32 * 0.8).sin() * 0.030;
                        let water_sample = (0.90 * (fast - slow) + ripple_tone) * ripple * 1.20;

                        mixed += rain_sample * gains[0]
                            + wind_sample * gains[1]
                            + water_sample * gains[2];
                    }
                    let index = frame_index * CHANNELS as usize + ch;
                    if index < music_samples {
                        mixed += music_buf[index] * self.current_music * music_volume;
                    }
                    let sample = Self::soft_clip(mixed);
                    peak = peak.max(sample.abs());
                    frame[ch] = sample;
                }
                for sample in frame.iter_mut().skip(2) {
                    *sample = 0.0;
                }
            }
            controls.report_peak(peak);

            // 帧级淡变：目标突变也不会咔哒。
            let dt = frames as f32 / sr;
            for i in 0..3 {
                let tau = if target[i] < self.current[i] { 0.12 } else { 0.35 };
                let alpha = (1.0 - (-dt / tau).exp()).clamp(0.0, 1.0);
                self.current[i] += (target[i] - self.current[i]) * alpha;
            }
            let music_tau = if music_gain < self.current_music { 0.12 } else { 0.35 };
            let music_alpha = (1.0 - (-dt / music_tau).exp()).clamp(0.0, 1.0);
            self.current_music += (music_gain - self.current_music) * music_alpha;

            // 场景环境床交叉淡变：切景色时旧床淡出、新床淡入，0.8s 不会突兀。
            for (i, cur) in self.amb_mix.iter_mut().enumerate() {
                let target_mix = if i == scene_index { amb_gain } else { 0.0 };
                let tau = if target_mix < *cur { 0.35 } else { 0.80 };
                let alpha = (1.0 - (-dt / tau).exp()).clamp(0.0, 1.0);
                *cur += (target_mix - *cur) * alpha;
            }
            self.ambience.set_mix(self.amb_mix);
            // 雨/风/水走实录采样床：每路档位 + 间隔门控，整体仍跟音效滑杆与 duck 走。
            self.ambience.set_weather_gains(weather_mix);
        }
    }

    /// miniaudio 播放设备 + 六张场景环境床（天气床默认关闭）。
    pub struct AmbientEngine {
        controls: Arc<Controls>,
        music: jamendo::MusicPlayer,
        _device: Device,
        device_running: bool,
        scene: Scene,
        /// 当前景色 id（0–5），决定放哪张环境床。
        visual_scene: u8,
        weather_beds: bool,
        enabled: bool,
        paused: bool,
        bus: f32,
        debug: bool,
        debug_elapsed: f32,
    }

    impl AmbientEngine {
        pub fn new() -> Result<Self> {
            let enabled = audio_enabled();
            let debug = audio_debug();
            let music = jamendo::MusicPlayer::new();
            let controls = Arc::new(Controls::new([0.0; 3], Arc::clone(music.shared())));

            let mut config = DeviceConfig::new(DeviceType::Playback);
            config.set_sample_rate(SAMPLE_RATE);
            config.set_period_size_in_milliseconds(20);
            {
                let playback = config.playback_mut();
                playback.set_format(Format::F32);
                playback.set_channels(CHANNELS);
            }

            let mut synth = Synth::new();
            let shared = Arc::clone(&controls);
            config.set_data_callback(move |device, output, _input| {
                synth.render(&shared, device.sample_rate() as f32, output);
            });

            // iOS 默认会落到 PlayAndRecord，进后台会被系统挂起；显式用 Playback。
            // 注意：不能加 MixWithOthers —— 混音模式的 App 会被系统当成次要音频，
            // 拿不到锁屏 / 控制中心的 Now Playing 卡片，也不会响应远程控制。
            #[cfg(target_os = "ios")]
            let context = {
                let mut context_config = ContextConfig::new();
                context_config.coreaudio_mut().set_session_category(IOSSessionCategory::Playback);
                Some(MaContext::new(&[Backend::CoreAudio], Some(&context_config))
                    .context("miniaudio CoreAudio 上下文初始化失败")?)
            };
            #[cfg(not(target_os = "ios"))]
            let context = None;
            let device = Device::new(context, &config).context("miniaudio 播放设备初始化失败")?;
            device.start().context("miniaudio 播放设备启动失败")?;
            if debug {
                eprintln!(
                    "da_audio: miniaudio 就绪 device={} rate={} ch={} enabled={}",
                    device.playback().name(),
                    device.sample_rate(),
                    CHANNELS,
                    enabled
                );
            }

            Ok(Self {
                controls,
                music,
                _device: device,
                device_running: true,
                scene: Scene::AmbientOnly,
                visual_scene: 0,
                weather_beds: weather_beds_enabled(),
                enabled,
                paused: false,
                bus: 0.0,
                debug,
                debug_elapsed: 0.0,
            })
        }

        /// 静音/暂停时停掉 CoreAudio 设备，避免 HAL 回调继续占一个音频线程；
        /// 恢复时再 start，环境床的淡入会盖住启动瞬间。
        fn refresh_device_state(&mut self) {
            let needs = self.enabled
                && !self.paused
                && (self.controls.amb_volume() > 1e-6 || self.music_playing());
            if needs == self.device_running {
                return;
            }
            if needs {
                match self._device.start() {
                    Ok(()) => self.device_running = true,
                    Err(err) => {
                        eprintln!("da_audio: 重启音频设备失败: {err}");
                        self.device_running = false;
                    }
                }
            } else {
                let _ = self._device.stop();
                self.device_running = false;
            }
        }

        /// 由壳的帧循环驱动；`dt` 单位秒。
        pub fn update(&mut self, dt: f32, env: &EnvironmentState, scene: Scene) {
            self.scene = scene;
            let target_bus = if self.enabled && !self.paused {
                bus_gains(scene)[0]
            } else {
                0.0
            };
            self.bus = duck_step(self.bus, target_bus, dt.max(0.0));
            // 雨/风/水三张天气床先关掉（雨声等下一步天气联动再启用）。
            let beds = if self.weather_beds { bed_gains(env) } else { [0.0; 3] };
            let gains = [beds[0] * self.bus, beds[1] * self.bus, beds[2] * self.bus];
            self.controls.set(gains);
            self.apply_controls();
            // 曲末自动下一首：音频线程只置标志，切歌仍在控制线程完成。
            // 暂停时环形缓冲可能已耗尽，不能把「完成」当成用户想继续播。
            if self.music.shared().take_finished() {
                if self.music.shared().is_playing() {
                    // 自然播完：记次 + 按「自然衰老」权重选下一首。
                    self.music.next_auto();
                }
            }

            if self.debug {
                self.debug_elapsed += dt.max(0.0);
                if self.debug_elapsed >= 1.0 {
                    self.debug_elapsed -= 1.0;
                    let peak = self.controls.take_peak();
                    let [scene_out, weather_out] = effective_bed_gains(
                        self.controls.amb_gain(),
                        self.controls.weather_gain(),
                        self.controls.amb_volume(),
                        self.controls.weather(),
                    );
                    eprintln!(
                        "da_audio: bus={:.2} scene={} vol={:.2} amb={:.2} weather={:.2} weather_mask={} bed=[{:.2}, {:.2}, {:.2}] peak={:.3} enabled={} paused={}",
                        self.bus, self.visual_scene, self.controls.amb_volume(),
                        scene_out, weather_out, self.controls.weather(),
                        gains[0], gains[1], gains[2], peak, self.enabled, self.paused
                    );
                }
            }
            self.refresh_device_state();
        }

        /// 把当前状态立即推给音频线程；控制变更不依赖帧循环。
        fn apply_controls(&self) {
            self.controls.set_scene_index(self.visual_scene);
            // 这里只推总线基准增益。用户音量 / 静音 / 天气让位由音频线程每帧现算，
            // 所以切景或其他控制路径都不可能绕过音量设置。
            let bus = if self.enabled && !self.paused { self.bus } else { 0.0 };
            self.controls.set_amb_gain(bus);
            self.controls.set_weather_gain(bus);
            let music_gain = if self.enabled
                && !self.paused
                && self.music.shared().is_playing()
                && self.scene == Scene::Playing
            {
                bus_gains(self.scene)[2]
            } else {
                0.0
            };
            self.controls.set_music_gain(music_gain);
        }

        pub fn set_scene(&mut self, scene: Scene) {
            self.scene = scene;
            self.apply_controls();
        }

        pub fn scene(&self) -> Scene {
            self.scene
        }

        /// 切换景色对应的环境床（0 湖 1 沙漠 2 海洋 3 小岛 4 乡村 5 城市）。
        pub fn set_visual_scene(&mut self, scene: u8) {
            self.visual_scene = scene % ambience::SCENE_COUNT as u8;
            self.apply_controls();
        }

        pub fn visual_scene(&self) -> u8 {
            self.visual_scene
        }

        /// 背景音效音量（0 = 关闭）。
        pub fn set_ambience_volume(&mut self, volume: f32) {
            if volume <= 1e-6 {
                self.controls.request_reset();
            }
            self.controls.set_amb_volume(volume);
            self.apply_controls();
            self.refresh_device_state();
        }

        pub fn ambience_volume(&self) -> f32 {
            self.controls.amb_volume()
        }

        /// 音乐音量（0–1），与场景 duck 增益相乘，不覆盖 duck。
        pub fn set_music_volume(&self, volume: f32) {
            self.controls.set_music_volume(volume);
        }

        pub fn music_volume(&self) -> f32 {
            self.controls.music_volume()
        }

        /// 雨/风/水天气床开关（bit0 雨、bit1 风、bit2 水）；打开时场景床静音。
        pub fn set_weather_mask(&mut self, mask: u32) {
            self.controls.set_weather(mask);
            self.apply_controls();
        }

        pub fn weather_mask(&self) -> u32 {
            self.controls.weather()
        }

        /// 雨/风/水 每路档位增益与循环间隔秒数（0 = 无缝循环）。
        pub fn set_weather_levels(&mut self, levels: [f32; 7], intervals: [u32; 7]) {
            self.controls.set_weather_levels(levels, intervals);
            self.apply_controls();
        }

        pub fn set_enabled(&mut self, enabled: bool) {
            self.enabled = enabled;
            if !enabled {
                self.controls.request_reset();
            }
            self.apply_controls();
            self.refresh_device_state();
        }

        pub fn set_paused(&mut self, paused: bool) {
            self.paused = paused;
            if paused {
                self.controls.request_reset();
            }
            self.apply_controls();
            self.refresh_device_state();
        }

        pub fn play_pause(&mut self) {
            self.music.play_pause();
            self.apply_controls();
            self.refresh_device_state();
        }

        pub fn next_track(&mut self) {
            self.music.next();
            self.apply_controls();
            self.refresh_device_state();
        }

        pub fn set_repeat_one(&self, value: bool) {
            self.music.shared().set_repeat_one(value);
        }

        pub fn repeat_one(&self) -> bool {
            self.music.shared().repeat_one()
        }

        pub fn prev_track(&mut self) {
            self.music.prev();
            self.apply_controls();
            self.refresh_device_state();
        }

        pub fn stop_music(&mut self) {
            self.music.stop();
            self.apply_controls();
            self.refresh_device_state();
        }

        pub fn music_state(&self) -> MusicState {
            self.music.shared().state()
        }

        pub fn music_error(&self) -> MusicError {
            self.music.shared().error()
        }

        pub fn music_playing(&self) -> bool {
            self.music.shared().is_playing()
        }

        pub fn current_track(&self) -> Option<Track> {
            self.music.shared().current_track()
        }

        /// 当前曲目播放位置（秒），锁屏进度条用。
        pub fn music_position(&self) -> f32 {
            self.music.shared().position_seconds()
        }

        pub fn set_cache_dir(&self, path: impl AsRef<std::path::Path>) {
            self.music.set_cache_dir(path.as_ref());
        }

        pub fn has_client_id(&self) -> bool {
            self.music.has_client_id()
        }

        /// 设置页里保存 key 后热更新 Jamendo 客户端。
        pub fn set_music_client_id(&mut self, id: &str) {
            self.music.set_client_id(id);
        }

        /// 高清音质开关：true 取 192kbps，false 取 96kbps。下一首生效。
        pub fn set_music_hifi(&mut self, on: bool) {
            self.music.set_hifi(on);
        }

        /// 已下载曲目占用字节数。
        pub fn music_cache_bytes(&self) -> u64 {
            self.music.cache_bytes()
        }

        /// 清空曲目缓存，返回释放的字节数。
        pub fn clear_music_cache(&self) -> u64 {
            self.music.clear_cache()
        }

        /// 壳把当前天气码推过来，下一次取曲目单时按天气/时段选关键词。
        pub fn set_music_weather(&self, code: u32) {
            self.music.set_weather(code);
        }

        /// 用户手选的播放氛围（0 自动 / 1 专注 / 2 放松 / 3 入睡），优先级高于天气与时段。
        pub fn set_music_mood(&self, mood: u32) {
            self.music.set_mood(mood);
        }

        /// 丢掉当前曲目单，立刻按最新氛围/天气重拉一批。
        pub fn reload_music(&mut self) {
            self.music.reload();
            self.apply_controls();
            self.refresh_device_state();
        }

        pub fn fade_out(&mut self) {
            self.bus = 0.0;
            self.controls.set([0.0; 3]);
            self.controls.set_amb_gain(0.0);
            self.controls.set_weather_gain(0.0);
            self.controls.set_music_gain(0.0);
        }
    }

    impl Drop for AmbientEngine {
        fn drop(&mut self) {
            self.fade_out();
            let _ = self._device.stop();
        }
    }
}

#[cfg(feature = "audio")]
pub use engine::AmbientEngine;

/// 关闭 `audio` feature 时的空实现，保证 iOS 等目标仍能编译同一套调用点。
#[cfg(not(feature = "audio"))]
pub struct AmbientEngine {
    scene: Scene,
    enabled: bool,
    paused: bool,
}

#[cfg(not(feature = "audio"))]
impl AmbientEngine {
    pub fn new() -> anyhow::Result<Self> {
        Ok(Self {
            scene: Scene::AmbientOnly,
            enabled: audio_enabled(),
            paused: false,
        })
    }

    pub fn update(&mut self, _dt: f32, _env: &EnvironmentState, scene: Scene) {
        self.scene = scene;
    }

    pub fn set_scene(&mut self, scene: Scene) {
        self.scene = scene;
    }

    pub fn scene(&self) -> Scene {
        self.scene
    }

    pub fn set_visual_scene(&mut self, _scene: u8) {}

    pub fn visual_scene(&self) -> u8 {
        0
    }

    pub fn set_ambience_volume(&mut self, _volume: f32) {}

    pub fn ambience_volume(&self) -> f32 {
        1.0
    }

    pub fn set_music_volume(&self, _volume: f32) {}

    pub fn music_volume(&self) -> f32 {
        1.0
    }

    pub fn set_weather_mask(&mut self, _mask: u32) {}

    pub fn set_weather_levels(&mut self, _levels: [f32; 7], _intervals: [u32; 7]) {}

    pub fn weather_mask(&self) -> u32 {
        0
    }

    pub fn set_enabled(&mut self, enabled: bool) {
        self.enabled = enabled;
    }

    pub fn set_paused(&mut self, paused: bool) {
        self.paused = paused;
    }

    pub fn play_pause(&self) {}
    pub fn next_track(&self) {}

    pub fn set_repeat_one(&self, _value: bool) {}

    pub fn repeat_one(&self) -> bool {
        false
    }
    pub fn prev_track(&self) {}
    pub fn stop_music(&self) {}
    pub fn music_state(&self) -> da_types::MusicState {
        da_types::MusicState::Idle
    }
    pub fn music_error(&self) -> da_types::MusicError {
        da_types::MusicError::None
    }
    pub fn music_playing(&self) -> bool {
        false
    }
    pub fn current_track(&self) -> Option<da_types::Track> {
        None
    }
    pub fn set_cache_dir(&self, _path: impl AsRef<std::path::Path>) {}
    pub fn has_client_id(&self) -> bool {
        false
    }

    /// 无 audio feature 的占位实现。
    pub fn set_music_client_id(&mut self, _id: &str) {}

    /// 无 audio feature 的占位实现：音质档位不生效。
    pub fn set_music_hifi(&mut self, _on: bool) {}

    /// 无 audio feature 的占位实现。
    pub fn music_cache_bytes(&self) -> u64 {
        0
    }

    /// 无 audio feature 的占位实现。
    pub fn clear_music_cache(&self) -> u64 {
        0
    }

    /// 无 audio feature 的占位实现：天气码不参与选曲。
    pub fn set_music_weather(&self, _code: u32) {}

    /// 无 audio feature 的占位实现：氛围不参与选曲。
    pub fn set_music_mood(&self, _mood: u32) {}

    /// 无 audio feature 的占位实现。
    pub fn reload_music(&self) {}

    pub fn fade_out(&mut self) {}
}

#[cfg(test)]
mod tests {
    use super::*;

    fn env() -> EnvironmentState {
        EnvironmentState::default()
    }

    #[test]
    fn playing_ducks_ambience() {
        let g = bus_gains(Scene::Playing);
        assert!(g[0] < 0.5 && g[2] == 1.0);
    }

    #[test]
    fn weather_audio_mutes_scene_bed() {
        assert_eq!(scene_ambience_gain(1.0, 1.0, 0), 1.0);
        assert_eq!(scene_ambience_gain(1.0, 0.0, 0), 0.0, "滑杆拉到 0 就是关闭");
        assert_eq!(scene_ambience_gain(1.0, 1.0, 1), 0.0, "雨声打开时景色音效让位");
        assert_eq!(scene_ambience_gain(0.25, 0.5, 4), 0.0, "水声同理");
    }

    #[test]
    fn scene_switch_cannot_override_volume_or_mute() {
        // 切换场景只改 scene_index；两张床的最终增益仍由每帧读取的音量决定。
        assert_eq!(effective_bed_gains(1.0, 1.0, 0.0, 0), [0.0, 0.0]);
        assert_eq!(effective_bed_gains(1.0, 1.0, 0.0, 4), [0.0, 0.0]);
        assert_eq!(effective_bed_gains(1.0, 1.0, 0.35, 0), [0.35, 0.35]);
        assert_eq!(effective_bed_gains(1.0, 1.0, 0.35, 4), [0.0, 0.35]);
    }

    #[test]
    fn mute_is_absolute() {
        assert_eq!(bus_gains(Scene::Muted), [0.0, 0.0, 0.0]);
    }

    #[test]
    fn duck_is_monotonic_towards_target() {
        let mut v = 1.0;
        for _ in 0..10 {
            v = duck_step(v, 0.25, 0.05);
            assert!(v < 1.0);
        }
        assert!(v < 0.4);
    }

    #[test]
    fn rain_bed_follows_precipitation() {
        let mut e = env();
        e.precip_kind = PrecipKind::Rain;
        e.precipitation = 0.9;
        let wet = bed_gains(&e);
        e.precipitation = 0.0;
        let dry = bed_gains(&e);
        assert!(wet[0] > dry[0] + 0.5);
    }

    #[test]
    fn night_lifts_water_bed() {
        let mut day = env();
        day.daylight = 1.0;
        let mut night = env();
        night.daylight = 0.0;
        assert!(bed_gains(&night)[2] > bed_gains(&day)[2] + 0.1);
    }

    #[test]
    fn wind_bed_follows_wind_speed() {
        let mut calm = env();
        calm.wind_speed = 0.0;
        let mut gale = env();
        gale.wind_speed = 12.0;
        assert!(bed_gains(&gale)[1] > bed_gains(&calm)[1] + 0.3);
    }

    #[test]
    fn mix_applies_bus_and_master() {
        let mut e = env();
        e.precip_kind = PrecipKind::Rain;
        e.precipitation = 1.0;
        let full = mix_gains(&e, Scene::AmbientOnly, 1.0);
        let ducked = mix_gains(&e, Scene::Playing, 1.0);
        let muted = mix_gains(&e, Scene::Muted, 1.0);
        assert!(ducked[0] < full[0] * 0.3);
        assert_eq!(muted, [0.0; 3]);
    }
}
