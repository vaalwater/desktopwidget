//! 端到端：一局 5 人谁是卧底，从看词走到结算；外加隐私与平票两条边界。

use da_game::*;

fn seats(n: u8) -> Vec<SeatInfo> {
    (0..n)
        .map(|i| SeatInfo {
            seat: i,
            name: format!("玩家{}", i + 1),
            host: i == 0,
            online: true,
        })
        .collect()
}

fn cfg() -> GameConfig {
    GameConfig::from_v2(&da_game::fixtures::v2("undercover")).expect("v2 派生")
}

fn seen_all(k: &DeductionKernel, cfg: &GameConfig, st: &mut DeductionState) {
    for s in 0..st.n() as u8 {
        k.apply(cfg, st, s, &Action::Seen).expect("看词");
    }
}

fn speak_all(k: &DeductionKernel, cfg: &GameConfig, st: &mut DeductionState) {
    let mut guard = 0;
    while st.phase == Phase::Speak {
        let sp = st.speaker().expect("当前发言者");
        k.apply(cfg, st, sp, &Action::SpeakDone).expect("发言");
        guard += 1;
        assert!(guard < 100, "发言没有收敛");
    }
}

#[test]
fn five_players_full_round_civilian_wins() {
    let cfg = cfg();
    let k = DeductionKernel;
    let mut st = k.start(&cfg, &seats(5), &[7u8; 32], "m-1").expect("开局");

    // 5 人局 1 个卧底，卧底拿到 b 词、其余拿 a 词，且每人词都不为空。
    assert_eq!(
        st.roles.iter().filter(|r| **r == Role::Undercover).count(),
        1
    );
    assert!(st.words.iter().all(|w| w.is_some()));

    seen_all(&k, &cfg, &mut st);
    assert_eq!(st.phase, Phase::Speak);

    speak_all(&k, &cfg, &mut st);
    assert_eq!(st.phase, Phase::Vote);

    let uc = (0..5u8)
        .find(|s| st.roles[*s as usize] == Role::Undercover)
        .unwrap();
    for s in 0..5u8 {
        let target = if s == uc { (uc + 1) % 5 } else { uc };
        k.apply(&cfg, &mut st, s, &Action::Vote { target })
            .expect("投票");
    }

    let out = k.outcome(&st).expect("应已结算");
    assert_eq!(out.winner, Side::Civilian);
    assert_eq!(st.eliminated, vec![uc]);
    assert_eq!(st.phase, Phase::Settle);
}

#[test]
fn view_never_leaks_other_words_or_roles() {
    let cfg = cfg();
    let k = DeductionKernel;
    let st = k.start(&cfg, &seats(6), &[3u8; 32], "m-2").expect("开局");

    let civilian = (0..6u8)
        .find(|s| st.roles[*s as usize] == Role::Civilian)
        .unwrap();
    let v = k.view(&cfg, &st, civilian);
    let json = serde_json::to_string(&v).unwrap();

    // 自己的词在，卧底词不在；别人名字之外没有任何角色字段。
    assert_eq!(v.me.word.as_deref(), Some(st.pair.a.as_str()));
    assert!(!json.contains(&st.pair.b), "视图泄露了卧底词: {json}");
    assert!(!json.contains("undercover"), "视图泄露了角色: {json}");
    assert!(!json.contains("pending"), "视图泄露了未公开的票");
}

#[test]
fn dead_player_cannot_act() {
    let cfg = cfg();
    let k = DeductionKernel;
    let mut st = k.start(&cfg, &seats(5), &[11u8; 32], "m-3").unwrap();
    seen_all(&k, &cfg, &mut st);
    speak_all(&k, &cfg, &mut st);

    let uc = (0..5u8)
        .find(|s| st.roles[*s as usize] == Role::Undercover)
        .unwrap();
    for s in 0..5u8 {
        let t = if s == uc { (uc + 1) % 5 } else { uc };
        k.apply(&cfg, &mut st, s, &Action::Vote { target: t })
            .unwrap();
    }

    // 已出局的人再投票要被拒。
    let err = k
        .apply(&cfg, &mut st, uc, &Action::Vote { target: 0 })
        .unwrap_err();
    assert!(matches!(
        err,
        RuleError::Dead | RuleError::WrongPhase { .. }
    ));
}

#[test]
fn tie_triggers_one_revote_then_no_elimination() {
    let cfg = cfg();
    let k = DeductionKernel;
    let mut st = k.start(&cfg, &seats(4), &[5u8; 32], "m-4").unwrap();
    seen_all(&k, &cfg, &mut st);
    speak_all(&k, &cfg, &mut st);

    // 2:2 平票 → 重投一次。
    let a = st.alive();
    k.apply(&cfg, &mut st, a[0], &Action::Vote { target: a[1] })
        .unwrap();
    k.apply(&cfg, &mut st, a[1], &Action::Vote { target: a[0] })
        .unwrap();
    k.apply(&cfg, &mut st, a[2], &Action::Vote { target: a[3] })
        .unwrap();
    let ev = k
        .apply(&cfg, &mut st, a[3], &Action::Vote { target: a[2] })
        .unwrap();
    assert!(ev.contains(&Event::Revote));
    assert_eq!(st.phase, Phase::Vote);
    assert!(st.revote);
    assert!(st.eliminated.is_empty());

    // 再平一次 → 本轮无人出局，直接进入下一轮发言。
    let a = st.alive();
    k.apply(&cfg, &mut st, a[0], &Action::Vote { target: a[1] })
        .unwrap();
    k.apply(&cfg, &mut st, a[1], &Action::Vote { target: a[0] })
        .unwrap();
    k.apply(&cfg, &mut st, a[2], &Action::Vote { target: a[3] })
        .unwrap();
    let ev = k
        .apply(&cfg, &mut st, a[3], &Action::Vote { target: a[2] })
        .unwrap();
    assert!(ev.contains(&Event::NoElimination));
    assert_eq!(st.phase, Phase::Speak);
    assert_eq!(st.round, 2);
    assert!(st.eliminated.is_empty());
}

#[test]
fn undercover_wins_at_parity() {
    let cfg = cfg();
    let k = DeductionKernel;
    let mut st = k.start(&cfg, &seats(4), &[13u8; 32], "m-5").unwrap();
    let uc = (0..4u8)
        .find(|s| st.roles[*s as usize] == Role::Undercover)
        .unwrap();

    // 连投两轮平民：4 → 3（1 vs 2）→ 2（1 vs 1，卧底达标）。
    // 第二轮的看词在房主开局时就完成了，`next_round` 直接进发言。
    for _ in 0..2 {
        if st.phase == Phase::Reveal {
            seen_all(&k, &cfg, &mut st);
        }
        speak_all(&k, &cfg, &mut st);
        let target = st.alive().into_iter().find(|s| *s != uc).unwrap();
        for s in st.alive() {
            // 被投的人不能投自己。
            let t = if s == target { uc } else { target };
            k.apply(&cfg, &mut st, s, &Action::Vote { target: t })
                .unwrap();
        }
    }

    let out = k.outcome(&st).expect("应已结算");
    assert_eq!(out.winner, Side::Undercover);
}

#[test]
fn legal_view_matches_host_recheck() {
    // 同一视图在「客户端路径」和「房主路径」上必须给出同一组动作。
    let cfg = cfg();
    let k = DeductionKernel;
    let st = k.start(&cfg, &seats(6), &[17u8; 32], "m-6").unwrap();
    for seat in 0..6u8 {
        let v = k.view(&cfg, &st, seat);
        let legal_client = k.legal(&cfg, &v);
        // 模拟一次序列化往返：客户端只看得到 JSON。
        let round_trip: DeductionView =
            serde_json::from_str(&serde_json::to_string(&v).unwrap()).unwrap();
        let legal_after_wire = k.legal(&cfg, &round_trip);
        assert_eq!(legal_client, legal_after_wire);
    }
}

#[test]
fn seed_commit_is_stable_and_seed_sensitive() {
    let a = da_game::rng::seed_commit(&[1u8; 32], "abcd1234", "m-1");
    let b = da_game::rng::seed_commit(&[1u8; 32], "abcd1234", "m-1");
    let c = da_game::rng::seed_commit(&[2u8; 32], "abcd1234", "m-1");
    assert_eq!(a, b);
    assert_ne!(a, c);
    assert_eq!(a.len(), 64);
}

#[test]
fn same_seed_replays_identically() {
    let cfg = cfg();
    let k = DeductionKernel;
    let a = k.start(&cfg, &seats(6), &[99u8; 32], "m-7").unwrap();
    let b = k.start(&cfg, &seats(6), &[99u8; 32], "m-7").unwrap();
    let json = |st: &DeductionState| serde_json::to_string(st).unwrap();
    assert_eq!(json(&a), json(&b));
    assert_eq!(a.pair, b.pair);
    assert_eq!(a.roles, b.roles);
}

#[test]
fn vote_cannot_be_changed_after_cast() {
    // 允许改票的话，最后一个投票的人就能看着票数改，等于开天眼。
    let cfg = cfg();
    let k = DeductionKernel;
    let mut st = k.start(&cfg, &seats(5), &[21u8; 32], "m-8").unwrap();
    seen_all(&k, &cfg, &mut st);
    speak_all(&k, &cfg, &mut st);

    let alive = st.alive();
    k.apply(&cfg, &mut st, alive[0], &Action::Vote { target: alive[1] })
        .unwrap();
    let err = k
        .apply(&cfg, &mut st, alive[0], &Action::Vote { target: alive[2] })
        .unwrap_err();
    assert_eq!(err, RuleError::NotAllowed);
    assert_eq!(st.pending[alive[0] as usize], Some(alive[1]));
}
