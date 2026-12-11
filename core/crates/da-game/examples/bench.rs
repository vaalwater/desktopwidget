//! 粗粒度性能基线：回答「房主多做的那部分到底多贵」。
//!
//! ```bash
//! cargo run --release -p da-game --example bench
//! ```

use da_game::*;
use std::time::Instant;

fn seats(n: u8) -> Vec<SeatInfo> {
    (0..n)
        .map(|i| SeatInfo {
            seat: i,
            name: format!("P{}", i + 1),
            host: i == 0,
            online: true,
        })
        .collect()
}

fn main() {
    let cfg = GameConfig::from_v2(&da_game::fixtures::v2("undercover")).unwrap();
    let k = DeductionKernel;
    let s8 = seats(8);

    // 1. 开一局：洗牌 + 选词 + 发角色。每局只做一次。
    let t = Instant::now();
    let rounds = 2000;
    for i in 0..rounds {
        let mut seed = [0u8; 32];
        seed[..4].copy_from_slice(&(i as u32).to_le_bytes());
        let _ = k.start(&cfg, &s8, &seed, "bench").unwrap();
    }
    println!(
        "start()          {:>8.1} µs/次",
        t.elapsed().as_secs_f64() * 1e6 / rounds as f64
    );

    // 2. 一次状态变化后，房主要给 8 个座位各投影一份并序列化再发。
    let st = k.start(&cfg, &s8, &[1u8; 32], "bench").unwrap();
    let t = Instant::now();
    let iters = 20_000;
    let mut bytes = 0usize;
    for _ in 0..iters {
        for seat in 0..8u8 {
            let v = k.view(&cfg, &st, seat);
            bytes += serde_json::to_string(&v).unwrap().len();
        }
    }
    let per_bcast = t.elapsed().as_secs_f64() * 1e6 / iters as f64;
    println!("project+encode 8 座位  {:>8.1} µs/次广播", per_bcast);
    println!("单帧平均        {:>8} B（8 人房）", bytes / (iters * 8));

    // 3. 整局跑完：含每次 apply 的复核、状态推进与事件生成。
    let t = Instant::now();
    let games = 2000u32;
    let mut actions = 0u64;
    for g in 0..games {
        let mut seed = [0u8; 32];
        seed[..4].copy_from_slice(&g.to_le_bytes());
        let mut st = k.start(&cfg, &s8, &seed, "bench").unwrap();
        let mut step = 0;
        while st.phase != Phase::Settle && step < 1000 {
            step += 1;
            let (seat, act) = match st.phase {
                Phase::Reveal => (
                    (0..8u8).find(|s| !st.seen[*s as usize]).unwrap(),
                    Action::Seen,
                ),
                Phase::Speak => (st.speaker().unwrap(), Action::SpeakDone),
                Phase::Vote => {
                    let alive = st.alive();
                    let seat = alive
                        .iter()
                        .copied()
                        .find(|s| st.pending[*s as usize].is_none())
                        .unwrap();
                    let target = alive.into_iter().find(|s| *s != seat).unwrap();
                    (seat, Action::Vote { target })
                }
                Phase::Settle => break,
            };
            k.apply(&cfg, &mut st, seat, &act).unwrap();
            actions += 1;
        }
    }
    let total = t.elapsed().as_secs_f64();
    println!(
        "整局（{games} 局 / {actions} 次 apply）  {:>8.1} µs/局 · {:.2} µs/动作",
        total * 1e6 / games as f64,
        total * 1e6 / actions as f64
    );

    // 4. 换算：按「每 2 秒一次动作」的峰值算，房主每秒多花多少 CPU。
    println!(
        "\n8 人房、每 2s 一次动作：房主额外 CPU ≈ {:.3}%（单核），带宽 ≈ {:.1} KB/s",
        per_bcast / 2.0 / 10_000.0,
        (bytes as f64 / iters as f64) / 2.0 / 1024.0
    );
}
