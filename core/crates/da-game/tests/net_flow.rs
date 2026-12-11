//! 真跑一遍网络：房主起 TCP 服务，两个客户端进来打一局谁是卧底。

use std::thread::sleep;
use std::time::Duration;

use da_game::*;
use serde_json::Value;

fn cfg() -> GameConfig {
    GameConfig::from_v2(&da_game::fixtures::v2("undercover")).expect("v2 派生")
}

fn kind(v: &Value) -> &str {
    v.pointer("/phase/kind")
        .and_then(|x| x.as_str())
        .unwrap_or("")
}

fn act_from_view(seat: u8, view: &Value) -> Option<Value> {
    match kind(view) {
        "reveal" => {
            if view.pointer("/self/seen").and_then(|v| v.as_bool()) == Some(false) {
                Some(serde_json::json!({"act":"seen"}))
            } else {
                None
            }
        }
        "speak" => {
            if view.pointer("/phase/speaker").and_then(|v| v.as_u64()) == Some(seat as u64) {
                Some(serde_json::json!({"act":"speak_done"}))
            } else {
                None
            }
        }
        "vote" => {
            if view.pointer("/self/voted").and_then(|v| v.as_bool()) == Some(true) {
                return None;
            }
            let target = view
                .pointer("/table/alive")?
                .as_array()?
                .iter()
                .filter_map(|v| v.as_u64())
                .find(|s| *s != seat as u64)?;
            Some(serde_json::json!({"act":"vote","target":target}))
        }
        _ => None,
    }
}

#[test]
fn three_devices_play_a_full_match_over_tcp() {
    let mut host = Host::spawn(cfg(), "房主", "127.0.0.1:0").expect("起房");
    host.set_games(da_game::fixtures::v2_games(&["undercover"]));
    let addr = ("127.0.0.1", host.port);

    let mut a = Client::join(addr, &host.code, "A").expect("A 进房");
    let mut b = Client::join(addr, &host.code, "B").expect("B 进房");
    assert_eq!(a.seat, 1);
    assert_eq!(b.seat, 2);
    assert_eq!(a.hash.len(), 8);

    a.ready(true).unwrap();
    b.ready(true).unwrap();
    sleep(Duration::from_millis(120));
    host.start_game();
    sleep(Duration::from_millis(120));

    let mut saw_hidden_word = false;
    let mut settled: Option<Value> = None;

    for _ in 0..600 {
        let snap = host.snapshot();
        if !snap.is_null() {
            if let Some(view) = snap.get("view").filter(|v| !v.is_null()) {
                if let Some(act) = act_from_view(0, view) {
                    host.action(act);
                }
                // 房主自己的视图里只应该有自己那一份词。
                if let Some(w) = view.pointer("/self/word").and_then(|v| v.as_str()) {
                    saw_hidden_word |= !w.is_empty();
                }
            }
            if let Some(out) = snap.get("outcome").filter(|v| !v.is_null()) {
                settled = Some(out.clone());
            }
        }
        if settled.is_some() {
            break;
        }

        for c in [&mut a, &mut b] {
            let seat = c.seat;
            while let Ok(Some(msg)) = c.poll() {
                if let Msg::State { view, .. } = msg {
                    // 视图里绝不能出现别人的词：只有 self.word 一个词字段。
                    let words = view.pointer("/self/word").is_some() as u8
                        + view.pointer("/table/words").is_some() as u8;
                    assert!(words <= 1, "状态帧里出现了多余词字段: {view}");
                    if let Some(act) = act_from_view(seat, &view) {
                        let _ = c.send(act);
                    }
                }
            }
        }
        sleep(Duration::from_millis(25));
    }

    let out = settled.expect("应在 15 秒内打完一局");
    assert!(saw_hidden_word, "房主没见过自己的词");
    assert!(
        out.get("pair").is_some() && out.get("winner").is_some(),
        "结算字段缺失: {out}"
    );

    host.shutdown();
}

#[test]
fn wrong_code_is_rejected() {
    let mut host = Host::spawn(cfg(), "房主", "127.0.0.1:0").unwrap();
    let addr = ("127.0.0.1", host.port);
    let bad = if host.code == "000000" {
        "000001"
    } else {
        "000000"
    };
    let err = match Client::join(addr, bad, "陌生人") {
        Ok(_) => panic!("错误房间码不该进得来"),
        Err(e) => e,
    };
    assert_eq!(err.kind(), std::io::ErrorKind::PermissionDenied);
    host.shutdown();
}

#[test]
fn room_capacity_is_enforced_over_wire() {
    let mut host = Host::spawn(cfg(), "房主", "127.0.0.1:0").unwrap();
    let addr = ("127.0.0.1", host.port);
    let mut clients = Vec::new();
    for i in 0..7 {
        clients.push(Client::join(addr, &host.code, &format!("P{i}")).expect("前 7 个能进"));
    }
    let err = match Client::join(addr, &host.code, "第 9 个") {
        Ok(_) => panic!("满员后不该还能进"),
        Err(e) => e,
    };
    assert_eq!(err.kind(), std::io::ErrorKind::PermissionDenied);
    drop(clients);
    host.shutdown();
}
