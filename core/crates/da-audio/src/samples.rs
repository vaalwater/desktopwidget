//! 实录采样循环：把 `assets/ambience/*.wav` 里的无缝循环叠成环境床。
//!
//! 每张床由 1–2 个不同长度的录音循环组成（长度互质 → 合起来的重复周期很长），
//! 运行时不复制、不分配，只推进播放位置；每个循环加一条极慢的增益起伏
//!（0.05–0.2Hz，深度 10%），用来打散"同一段录音在转"的感觉。
//! 采样缺失时整块跳过，退回纯程序合成。

use std::path::{Path, PathBuf};

/// 场景床的文件名（与 `ambience::SCENE_COUNT` 顺序一致）。
const SCENE_FILES: [&[&str]; 6] = [
    &["lake_a", "lake_b"],
    &["desert_a"],
    &["waves_a", "waves_b"],
    &["forest_a", "forest_b"],
    &["country_wind", "country_insects"],
    &["street_a"],
];

/// 各床的播放速率（<1 表示放慢，浪会更舒缓、音高更沉）。
const SCENE_RATE: [f32; 6] = [0.92, 1.0, 0.72, 1.0, 1.0, 1.0];

/// 天气床：雨 / 风 / 水 / 雷 / 虫鸣 / 波浪 / 鸟鸣。
const WEATHER_FILES: [&[&str]; 7] = [
    &["rain_a"],
    &["wind_a"],
    &["water_a"],
    &["thunder_a"],
    &["country_insects"],
    &["waves_a"],
    &["birds_a"],
];

#[derive(Clone)]
struct Loop {
    data: Vec<f32>,
    pos: f32,
    rate: f32,
    gain: f32,
    lfo_phase: f32,
    lfo_rate: f32,
    lfo_depth: f32,
}

impl Loop {
    fn from_wav(path: &Path, gain: f32, lfo_rate: f32, rate: f32) -> Option<Self> {
        let data = read_wav_mono(path)?;
        if data.len() < 4_800 {
            return None;
        }
        Some(Self {
            data,
            pos: 0.0,
            rate,
            gain,
            lfo_phase: 0.0,
            lfo_rate,
            lfo_depth: 0.10,
        })
    }

    #[inline]
    /// 线性插值读出下一个样点；`rate` < 1 时放慢、循环周期变长。
    fn next(&mut self) -> f32 {
        let len = self.data.len();
        let i = self.pos as usize % len;
        let j = (i + 1) % len;
        let frac = self.pos - self.pos.floor();
        let v = self.data[i] * (1.0 - frac) + self.data[j] * frac;
        self.pos += self.rate;
        if self.pos >= len as f32 {
            self.pos -= len as f32;
        }
        v
    }
}

#[derive(Clone)]
struct Bed {
    loops: Vec<Loop>,
}

impl Bed {
    fn sample(&mut self, dt: f32) -> f32 {
        let mut out = 0.0;
        for l in self.loops.iter_mut() {
            l.lfo_phase = (l.lfo_phase + l.lfo_rate * dt) % 1.0;
            let env = 1.0 - l.lfo_depth + l.lfo_depth * (l.lfo_phase * std::f32::consts::TAU).sin().abs();
            out += l.next() * l.gain * env;
        }
        out
    }
}

/// 一整套采样床；任何一张床的文件缺失就跳过那张。
#[derive(Clone)]
pub struct SampleBank {
    scenes: [Option<Bed>; 6],
    weather: [Option<Bed>; 7],
    scene_mix: [f32; 6],
    weather_mix: [f32; 7],
}

impl SampleBank {
    /// 从目录加载；目录不存在或一个文件都没读到则返回 `None`。
    pub fn load(dir: &Path) -> Option<Self> {
        let scenes = std::array::from_fn(|i| build_bed(dir, SCENE_FILES[i], SCENE_RATE[i]));
        let weather = std::array::from_fn(|i| build_bed(dir, WEATHER_FILES[i], 1.0));
        if scenes.iter().all(Option::is_none) && weather.iter().all(Option::is_none) {
            return None;
        }
        Some(Self {
            scenes,
            weather,
            scene_mix: [0.0; 6],
            weather_mix: [0.0; 7],
        })
    }

    /// 依次尝试几个候选目录：显式环境变量、可执行文件旁的 Resources、开发目录。
    pub fn load_default() -> Option<Self> {
        for dir in candidate_dirs() {
            if dir.is_dir() {
                if let Some(bank) = Self::load(&dir) {
                    if std::env::var("DA_AUDIO_DEBUG").is_ok() {
                        eprintln!("da_audio: 实录循环来自 {dir:?}");
                    }
                    return Some(bank);
                }
            }
        }
        if std::env::var("DA_AUDIO_DEBUG").is_ok() {
            eprintln!("da_audio: 没找到 ambience 素材，退回纯程序合成");
        }
        None
    }

    pub fn has_scene(&self, scene: usize) -> bool {
        self.scenes.get(scene).map(|b| b.is_some()).unwrap_or(false)
    }

    pub fn set_scene_mix(&mut self, mix: [f32; 6]) {
        self.scene_mix = mix;
    }

    pub fn set_weather_mix(&mut self, mix: [f32; 7]) {
        self.weather_mix = mix;
    }

    /// 当前这一采样点的采样层输出（场景床 + 天气床，已按权重加权）。
    pub fn sample(&mut self, dt: f32) -> f32 {
        let mut out = 0.0;
        for (bed, gain) in self.scenes.iter_mut().zip(self.scene_mix) {
            if gain > 0.0 {
                if let Some(b) = bed {
                    out += b.sample(dt) * gain;
                }
            }
        }
        for (bed, gain) in self.weather.iter_mut().zip(self.weather_mix) {
            if gain > 0.0 {
                if let Some(b) = bed {
                    out += b.sample(dt) * gain;
                }
            }
        }
        out
    }
}

fn build_bed(dir: &Path, files: &[&str], rate: f32) -> Option<Bed> {
    let mut loops = Vec::new();
    for (i, name) in files.iter().enumerate() {
        let path: PathBuf = dir.join(format!("{name}.wav"));
        // 两层之间的慢起伏错开相位与速率，避免同步呼吸。
        let lfo_rate = 0.055 + 0.037 * i as f32;
        let gain = if files.len() > 1 { 0.62 } else { 0.92 };
        if let Some(l) = Loop::from_wav(&path, gain, lfo_rate, rate) {
            loops.push(l);
        }
    }
    if loops.is_empty() {
        None
    } else {
        Some(Bed { loops })
    }
}

fn candidate_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Ok(dir) = std::env::var("DA_AMBIENCE_DIR") {
        dirs.push(PathBuf::from(dir));
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(macos) = exe.parent() {
            // .app/Contents/MacOS → .app/Contents/Resources/ambience
            if let Some(contents) = macos.parent() {
                dirs.push(contents.join("Resources/ambience"));
                dirs.push(contents.join("Resources/assets/ambience"));
            }
        }
        if let Some(dir) = exe.parent() {
            dirs.push(dir.join("ambience"));
        }
    }
    // 开发目录：源码里的相对路径（cargo run / test 都能命中）
    dirs.push(Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../assets/ambience"));
    dirs.push(PathBuf::from("../../assets/ambience"));
    dirs.push(PathBuf::from("../assets/ambience"));
    dirs.push(PathBuf::from("assets/ambience"));
    dirs
}

/// 极简 WAV 读取：支持 PCM 16/24/32-bit 与 float32，多声道取第一声道。
fn read_wav_mono(path: &Path) -> Option<Vec<f32>> {
    let bytes = std::fs::read(path).ok()?;
    if bytes.len() < 44 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return None;
    }
    let mut pos = 12usize;
    let mut fmt = (1u16, 1u16, 48_000u32, 16u16);
    let mut data: Option<(usize, usize)> = None;
    while pos + 8 <= bytes.len() {
        let id = &bytes[pos..pos + 4];
        let size = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().ok()?) as usize;
        let body = pos + 8;
        match id {
            b"fmt " => {
                let format = u16::from_le_bytes(bytes[body..body + 2].try_into().ok()?);
                let channels = u16::from_le_bytes(bytes[body + 2..body + 4].try_into().ok()?);
                let rate = u32::from_le_bytes(bytes[body + 4..body + 8].try_into().ok()?);
                let bits = u16::from_le_bytes(bytes[body + 14..body + 16].try_into().ok()?);
                fmt = (format, channels, rate, bits);
            }
            b"data" => data = Some((body, size.min(bytes.len() - body))),
            _ => {}
        }
        pos = body + size + (size & 1);
    }
    let (start, len) = data?;
    let (format, channels, rate, bits) = fmt;
    if channels == 0 || rate == 0 {
        return None;
    }
    let channels = channels as usize;
    let frames = len / (channels * (bits as usize / 8));
    let mut out = Vec::with_capacity(frames);
    let bytes_per = bits as usize / 8;
    for f in 0..frames {
        let i = start + f * channels * bytes_per;
        let s = match (format, bits) {
            (3, 32) => f32::from_le_bytes(bytes[i..i + 4].try_into().ok()?),
            (1, 16) => i16::from_le_bytes(bytes[i..i + 2].try_into().ok()?) as f32 / 32768.0,
            (1, 24) => {
                let v = i32::from_le_bytes([
                    bytes[i],
                    bytes[i + 1],
                    bytes[i + 2],
                    0,
                ]);
                (v >> 8) as f32 / 8_388_608.0
            }
            (1, 32) => i32::from_le_bytes(bytes[i..i + 4].try_into().ok()?) as f32 / 2_147_483_648.0,
            _ => return None,
        };
        out.push(s);
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn loads_generated_assets_if_present() {
        let dir = Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../assets/ambience"));
        if !dir.is_dir() {
            eprintln!("跳过：素材目录不存在 {dir:?}");
            return;
        }
        let bank = SampleBank::load(dir);
        assert!(bank.is_some(), "素材目录里应至少有一张床");
        let bank = bank.unwrap();
        for scene in 0..6 {
            eprintln!("scene {scene}: has_sample={}", bank.has_scene(scene));
        }
    }
}
