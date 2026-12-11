//! 无 UI 跑一局，用来验证阶段机与观感。
//!
//! ```bash
//! cargo run -p da-game --example simulate            # 5 人，打印一局完整日志 + 200 局胜负分布
//! cargo run -p da-game --example simulate -- 6 500   # 6 人，500 局
//! ```

use da_game::*;

struct Lcg(u64);

impl Lcg {
    fn next(&mut self) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        self.0 >> 33
    }
    fn pick(&mut self, items: &[u8]) -> u8 {
        items[(self.next() as usize) % items.len()]
    }
}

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
    let mut args = std::env::args().skip(1);
    let players: u8 = args.next().and_then(|s| s.parse().ok()).unwrap_or(5);
    let games: u32 = args.next().and_then(|s| s.parse().ok()).unwrap_or(200);

    let cfg = GameConfig::from_v2(&da_game::fixtures::v2("undercover")).expect("v2 派生");
    let issues = cfg.validate();
    assert!(issues.is_empty(), "{issues:?}");
    println!(
        "配置 {} v{} · hash {} · {} 人 · 词库 {} 组",
        cfg.name,
        cfg.version,
        cfg.hash8(),
        players,
        cfg.deduction_params().unwrap().words.len()
    );

    // 打印第一局的完整事件。
    let k = DeductionKernel;
    let seed = [42u8; 32];
    let mut st = k.start(&cfg, &seats(players), &seed, "demo-1").unwrap();
    println!(
        "\n—— 第一局（seed 42） 卧底 {} 席 ——",
        (0..players)
            .filter(|s| st.roles[*s as usize].is_undercover_side())
            .count()
    );
    let mut rng = Lcg(7);
    let mut step = 0;
    while st.phase != Phase::Settle && step < 1000 {
        step += 1;
        let (seat, act) = match st.phase {
            Phase::Reveal => {
                let seat = (0..players).find(|s| !st.seen[*s as usize]).unwrap();
                (seat, Action::Seen)
            }
            Phase::Speak => (st.speaker().unwrap(), Action::SpeakDone),
            Phase::Vote => {
                let alive = st.alive();
                let seat = alive
                    .iter()
                    .copied()
                    .find(|s| st.pending[*s as usize].is_none())
                    .unwrap();
                let others: Vec<u8> = alive.into_iter().filter(|s| *s != seat).collect();
                (
                    seat,
                    Action::Vote {
                        target: rng.pick(&others),
                    },
                )
            }
            Phase::Settle => break,
        };
        for ev in k.apply(&cfg, &mut st, seat, &act).unwrap() {
            println!("  {}", describe(&st, &ev));
        }
    }
    let out = k.outcome(&st).unwrap();
    println!(
        "  结算：{} 胜（第 {} 轮）  平民词「{}」/ 卧底词「{}」",
        if out.winner == Side::Civilian {
            "平民"
        } else {
            "卧底"
        },
        out.rounds,
        out.pair.a,
        out.pair.b
    );

    // 批量统计：随机投票下的胜率与平均轮数。
    let mut civ = 0;
    let mut uc = 0;
    let mut rounds = 0u32;
    for g in 0..games {
        let mut seed = [0u8; 32];
        seed[..4].copy_from_slice(&g.to_le_bytes());
        let mut st = k
            .start(&cfg, &seats(players), &seed, &format!("sim-{g}"))
            .unwrap();
        let mut rng = Lcg(g as u64 + 1);
        let mut step = 0;
        while st.phase != Phase::Settle && step < 1000 {
            step += 1;
            let (seat, act) = match st.phase {
                Phase::Reveal => (
                    (0..players).find(|s| !st.seen[*s as usize]).unwrap(),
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
                    let others: Vec<u8> = alive.into_iter().filter(|s| *s != seat).collect();
                    (
                        seat,
                        Action::Vote {
                            target: rng.pick(&others),
                        },
                    )
                }
                Phase::Settle => break,
            };
            k.apply(&cfg, &mut st, seat, &act).unwrap();
        }
        let out = k.outcome(&st).unwrap();
        rounds += out.rounds as u32;
        if out.winner == Side::Civilian {
            civ += 1;
        } else {
            uc += 1;
        }
    }
    println!(
        "\n{games} 局：平民 {civ} · 卧底 {uc}（{:.0}% / {:.0}%）· 平均 {:.1} 轮",
        civ as f32 * 100.0 / games as f32,
        uc as f32 * 100.0 / games as f32,
        rounds as f32 / games as f32
    );
}

fn describe(st: &DeductionState, ev: &Event) -> String {
    match ev {
        Event::Deal { seats } => format!("发词（{seats} 人）"),
        Event::Seen { seat } => format!("{} 看完词", st.name_of(*seat)),
        Event::AllSeen => "全部看完，开始描述".into(),
        Event::SpeakStart { round, speaker } => {
            format!("第 {round} 轮 · 轮到 {}", st.name_of(*speaker))
        }
        Event::Spoke { seat } => format!("{} 说完了", st.name_of(*seat)),
        Event::VoteStart { round, revote } => {
            format!("第 {round} 轮投票{}", if *revote { "（重投）" } else { "" })
        }
        Event::Voted { seat, votes_in } => format!("{} 已投（{votes_in} 票）", st.name_of(*seat)),
        Event::VotesRevealed { tally } => {
            let s: Vec<String> = tally
                .iter()
                .filter(|(_, c)| *c > 0)
                .map(|(s, c)| format!("{} {c}", st.name_of(*s)))
                .collect();
            format!("公开票数：{}", s.join(" · "))
        }
        Event::Revote => "平票，重投".into(),
        Event::Eliminated { seat, role } => {
            format!("{} 出局（{}）", st.name_of(*seat), role.label())
        }
        Event::NoElimination => "仍平票，本轮无人出局".into(),
        Event::GameOver { winner } => format!(
            "游戏结束：{} 胜",
            if *winner == Side::Civilian {
                "平民"
            } else {
                "卧底"
            }
        ),
    }
}
