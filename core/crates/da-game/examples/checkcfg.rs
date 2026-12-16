//! 校验一份玩法配置：`cargo run -p da-game --example checkcfg <id>`。
//!
//! 写新玩法（尤其是新棋盘玩法）先跑一遍这个，比在真机上"点到一半才发现不对"省事。
//! 不传参数时把仓库里所有配置都过一遍。

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let ids: Vec<String> = if args.is_empty() {
        vec![
            "undercover".into(),
            "doudizhu".into(),
            "uno".into(),
            "holdem".into(),
            "battleship".into(),
            "airplane".to_string(), "gomoku".to_string(),
            "bieqi".to_string(),
        ]
    } else {
        args
    };
    let mut bad = 0;
    for id in ids {
        let path = format!(
            "{}/../../../playcards/{id}.json",
            env!("CARGO_MANIFEST_DIR")
        );
        let text = match std::fs::read_to_string(&path) {
            Ok(t) => t,
            Err(e) => {
                println!("{id}: 读不到 {path}: {e}");
                bad += 1;
                continue;
            }
        };
        match da_game::schema_v2::V2Config::parse(&text) {
            Ok(c) => println!("{id}: ok（{}）", c.name),
            Err(issues) => {
                bad += 1;
                println!("{id}: {} 处问题", issues.len());
                for i in issues {
                    println!("  {i}");
                }
            }
        }
    }
    if bad > 0 {
        std::process::exit(1);
    }
}
