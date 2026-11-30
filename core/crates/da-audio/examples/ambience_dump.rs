//! 把六张场景环境床各渲染成一个 WAV，供离线试听与频带检查。
//!
//! ```text
//! cargo run -p da-audio --example ambience_dump -- [输出目录] [秒数]
//! ```
//! 默认输出到 `../../outputs/ambience`（相对 da-audio 目录），每个文件 20 秒。

use std::io::Write;

use da_audio::ambience::{Ambience, SCENE_COUNT};

const SR: u32 = 48_000;

const NAMES: [(&str, &str); SCENE_COUNT] = [
    ("0-湖-湖水.wav", "山地湖：平静湖水"),
    ("1-沙漠-风沙.wav", "沙漠：风沙"),
    ("2-海洋-海浪.wav", "海洋：海浪"),
    ("3-小岛-林风.wav", "小岛：风吹树林"),
    ("4-乡村-田野虫鸣.wav", "乡村：田野风 + 虫鸣"),
    ("5-城市-街道.wav", "城市：街道"),
];

fn main() -> std::io::Result<()> {
    let mut args = std::env::args().skip(1);
    let out_dir = args.next().unwrap_or_else(|| "../../outputs/ambience".to_string());
    let seconds: f32 = args
        .next()
        .and_then(|s| s.parse().ok())
        .unwrap_or(20.0);

    std::fs::create_dir_all(&out_dir)?;
    let dt = 1.0 / SR as f32;

    for (scene, (file, label)) in NAMES.iter().enumerate() {
        let mut amb = Ambience::new(SR as f32);
        amb.set_scene(scene as u8);
        let frames = (seconds * SR as f32) as usize;
        let mut data = Vec::with_capacity(frames * 4);
        let mut peak = 0.0f32;
        let mut sum = 0.0f64;
        for _ in 0..frames {
            amb.advance(dt);
            let l = amb.sample(0);
            let r = amb.sample(1);
            peak = peak.max(l.abs()).max(r.abs());
            sum += (l as f64) * (l as f64) + (r as f64) * (r as f64);
            for s in [l, r] {
                data.extend_from_slice(&((s.clamp(-1.0, 1.0) * 32_767.0) as i16).to_le_bytes());
            }
        }
        let path = std::path::Path::new(&out_dir).join(file);
        write_wav(&path, &data, SR)?;
        let rms = (sum / (frames as f64 * 2.0)).sqrt();
        println!("{label}: {path:?} peak={peak:.3} rms={rms:.3}");
    }
    Ok(())
}

fn write_wav(path: &std::path::Path, data: &[u8], sample_rate: u32) -> std::io::Result<()> {
    let channels = 2u16;
    let bits = 16u16;
    let byte_rate = sample_rate * channels as u32 * bits as u32 / 8;
    let block_align = channels * bits / 8;
    let data_len = data.len() as u32;
    let mut f = std::io::BufWriter::new(std::fs::File::create(path)?);
    f.write_all(b"RIFF")?;
    f.write_all(&(36 + data_len).to_le_bytes())?;
    f.write_all(b"WAVEfmt ")?;
    f.write_all(&16u32.to_le_bytes())?;
    f.write_all(&1u16.to_le_bytes())?;
    f.write_all(&channels.to_le_bytes())?;
    f.write_all(&sample_rate.to_le_bytes())?;
    f.write_all(&byte_rate.to_le_bytes())?;
    f.write_all(&block_align.to_le_bytes())?;
    f.write_all(&bits.to_le_bytes())?;
    f.write_all(b"data")?;
    f.write_all(&data_len.to_le_bytes())?;
    f.write_all(data)?;
    f.flush()
}
