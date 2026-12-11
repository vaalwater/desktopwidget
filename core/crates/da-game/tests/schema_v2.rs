use da_game::schema_v2::{Issue, V2Config};

/// 从仓库文件读，不再有随包配置。
fn builtin(id: &str) -> V2Config {
    V2Config::parse(&da_game::fixtures::read_v2(id))
        .unwrap_or_else(|e| panic!("{id} 校验失败: {e:?}"))
}

fn errors(text: &str) -> Vec<Issue> {
    V2Config::parse(text).expect_err("本应校验失败")
}

fn has(issues: &[Issue], needle: &str) -> bool {
    issues
        .iter()
        .any(|i| i.message.contains(needle) || i.path.contains(needle))
}

#[test]
fn three_games_load_and_validate() {
    for id in ["undercover", "doudizhu", "uno", "holdem"] {
        let cfg = builtin(id);
        assert_eq!(cfg.id, id);
        assert!(cfg.validate().is_empty());
    }
    // 卧底 146 组词对，一张牌两个面
    let uc = builtin("undercover");
    assert_eq!(uc.cards.pool.len(), 146);
    assert_eq!(uc.cards.shape, "variants");
    // 斗地主 54 张、UNO 108 张
    assert_eq!(builtin("doudizhu").cards.pool.len(), 54);
    assert_eq!(builtin("uno").cards.pool.len(), 108);
    // 德扑 52 张，九档牌力
    assert_eq!(builtin("holdem").cards.pool.len(), 52);
    assert_eq!(builtin("holdem").patterns.len(), 9);
}

#[test]
fn doudizhu_has_full_pattern_ladder() {
    let d = builtin("doudizhu");
    let ids: Vec<&str> = d.patterns.iter().map(|p| p.id.as_str()).collect();
    for need in ["single", "pair", "triple", "straight", "bomb", "rocket"] {
        assert!(ids.contains(&need), "缺少牌型 {need}");
    }
    assert!(
        d.patterns.iter().filter(|p| p.trump).count() >= 2,
        "王炸/炸弹都要能压"
    );
}

#[test]
fn uno_follows_color_or_value() {
    let u = builtin("uno");
    let beats = u.beats.as_ref().unwrap();
    assert_eq!(beats["follow"], "match_color_or_value");
}

#[test]
fn holdem_bets_and_peeks_are_declarative() {
    let h = builtin("holdem");
    let ids: Vec<&str> = h.actions.iter().map(|a| a.id.as_str()).collect();
    for need in ["fold", "call", "raise", "check", "peek"] {
        assert!(ids.contains(&need), "缺少动作 {need}");
    }
    // 公共牌区是 table 的、公开的；底牌是 seat 的、只有自己看
    let community = h.zones.iter().find(|z| z.id == "community").unwrap();
    assert_eq!(
        (community.owner.as_str(), community.visibility.as_str()),
        ("table", "public")
    );
    let hand = h.zones.iter().find(|z| z.id == "hand").unwrap();
    assert_eq!(
        (hand.owner.as_str(), hand.visibility.as_str()),
        ("seat", "self")
    );
}

#[test]
fn hash_is_stable_and_sensitive() {
    let a = builtin("undercover");
    let b = builtin("undercover");
    assert_eq!(a.content_hash(), b.content_hash());
    let mut c = builtin("undercover");
    c.name = "谁是卧底2".into();
    assert_ne!(a.content_hash(), c.content_hash());
}

#[test]
fn rejects_unknown_effect_op() {
    let text = include_str!("../../../../playcards/undercover.json")
        .replace("\"op\": \"incr\"", "\"op\": \"teleport\"");
    let e = errors(&text);
    assert!(has(&e, "未知 effect op"), "{e:?}");
}

#[test]
fn rejects_undeclared_attribute() {
    let mut cfg: serde_json::Value =
        serde_json::from_str(include_str!("../../../../playcards/undercover.json")).unwrap();
    cfg["cards"]["pool"][0]["catt"] = serde_json::json!("食物");
    let e = errors(&serde_json::to_string(&cfg).unwrap());
    assert!(has(&e, "没在 attributes 里声明"), "{e:?}");
}

#[test]
fn rejects_cards_not_enough() {
    let mut cfg: serde_json::Value =
        serde_json::from_str(include_str!("../../../../playcards/doudizhu.json")).unwrap();
    // 只剩 20 张牌，三人各 17 张根本发不出来
    let pool = cfg["cards"]["pool"].as_array_mut().unwrap();
    pool.truncate(20);
    let e = errors(&serde_json::to_string(&cfg).unwrap());
    assert!(has(&e, "牌不够发"), "{e:?}");
}

#[test]
fn rejects_loop_without_bound() {
    let mut cfg: serde_json::Value =
        serde_json::from_str(include_str!("../../../../playcards/uno.json")).unwrap();
    cfg["phases"][0]["repeat"] = serde_json::json!({ "over": "seat" });
    let e = errors(&serde_json::to_string(&cfg).unwrap());
    assert!(has(&e, "max_rounds 或 max_turns"), "{e:?}");
}

#[test]
fn rejects_unknown_predicate() {
    let mut cfg: serde_json::Value =
        serde_json::from_str(include_str!("../../../../playcards/doudizhu.json")).unwrap();
    cfg["actions"][1]["check"] = serde_json::json!([{ "hand_is_empty": true }]);
    let e = errors(&serde_json::to_string(&cfg).unwrap());
    assert!(has(&e, "未知谓词"), "{e:?}");
}

#[test]
fn rejects_action_not_opened_by_phase() {
    let mut cfg: serde_json::Value =
        serde_json::from_str(include_str!("../../../../playcards/uno.json")).unwrap();
    cfg["phases"][0]["open"] = serde_json::json!(["play_card"]);
    let e = errors(&serde_json::to_string(&cfg).unwrap());
    assert!(has(&e, "open 里没有它"), "{e:?}");
}

#[test]
fn rejects_bad_preset_path() {
    let mut cfg: serde_json::Value =
        serde_json::from_str(include_str!("../../../../playcards/undercover.json")).unwrap();
    cfg["presets"][1]["overrides"] = serde_json::json!({ "phases.1.nope": 30 });
    let e = errors(&serde_json::to_string(&cfg).unwrap());
    assert!(has(&e, "点路径落不到真实字段"), "{e:?}");
}

#[test]
fn rejects_variants_with_single_face() {
    let mut cfg: serde_json::Value =
        serde_json::from_str(include_str!("../../../../playcards/undercover.json")).unwrap();
    cfg["cards"]["pool"][0]["faces"] = serde_json::json!([{ "word": "牛奶" }]);
    let e = errors(&serde_json::to_string(&cfg).unwrap());
    assert!(has(&e, "至少 2 个面"), "{e:?}");
}

#[test]
fn rejects_shedding_without_trump() {
    let mut cfg: serde_json::Value =
        serde_json::from_str(include_str!("../../../../playcards/doudizhu.json")).unwrap();
    let pats = cfg["patterns"].as_array_mut().unwrap();
    for p in pats.iter_mut() {
        p.as_object_mut().unwrap().remove("trump");
    }
    let e = errors(&serde_json::to_string(&cfg).unwrap());
    assert!(has(&e, "trump"), "{e:?}");
}
