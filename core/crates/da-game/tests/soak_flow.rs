//! 掉线 / 托管 / 回座：这条链路只有真的断一次连接才测得出来，所以单独放在 soak 里。
//!
//! 跑法（约 50 秒）：
//! ```text
//! cargo test -p da-game --test soak_flow -- --ignored --nocapture
//! ```

use std::thread::sleep;
use std::time::{Duration, Instant};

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

fn seat_state(snap: &Value, seat: u64) -> Option<(bool, bool)> {
    let seats = snap.get("seats")?.as_array()?;
    seats
        .iter()
        .find(|s| s.get("seat").and_then(|v| v.as_u64()) == Some(seat))
        .map(|s| {
        (
            s.get("online").and_then(|v| v.as_bool()).unwrap_or(true),
            s.get("auto").and_then(|v| v.as_bool()).unwrap_or(false),
        )
    })
}

/// 掉一台设备：15 秒内应显示离线，30 秒后转托管；同名重连回到原座位。
#[test]
#[ignore = "真等 30 秒的心跳阈值，默认不跑"]
fn dropped_device_goes_offline_then_auto_then_gets_its_seat_back() {
    let mut host = Host::spawn(cfg(), "房主", "127.0.0.1:0").unwrap();
    let addr = ("127.0.0.1", host.port);

    let mut a = Client::join(addr, &host.code, "A").unwrap();
    let mut b = Client::join(addr, &host.code, "B").unwrap();
    assert_eq!(b.seat, 2, "B 应分到 2 号座");

    a.ready(true).unwrap();
    b.ready(true).unwrap();
    sleep(Duration::from_millis(150));
    host.start_game();
    sleep(Duration::from_millis(150));

    // 打几步，让牌局真的在跑（托管是牌局里的行为）。
    for _ in 0..20 {
        for c in [&mut a, &mut b] {
            let seat = c.seat;
            while let Ok(Some(msg)) = c.poll() {
                if let Msg::State { view, .. } = msg {
                    if let Some(act) = act_from_view(seat, &view) {
                        let _ = c.send(act);
                    }
                }
            }
        }
        sleep(Duration::from_millis(30));
    }

    // B 拔线：进程被杀 / Wi-Fi 断了在协议层长这样——连接直接消失。
    drop(b);
    let dropped_at = Instant::now();

    let mut went_offline = None;
    let mut went_auto = None;
    while dropped_at.elapsed() < Duration::from_secs(45) {
        let snap = host.snapshot();
        if let Some((online, auto)) = seat_state(&snap, 2) {
            if !online && went_offline.is_none() {
                went_offline = Some(dropped_at.elapsed());
                println!("离线判定耗时 {:?}", went_offline.unwrap());
            }
            if auto && went_auto.is_none() {
                went_auto = Some(dropped_at.elapsed());
                println!("转托管耗时 {:?}", went_auto.unwrap());
            }
        }

        // A 继续打，房主替 B 出牌，牌局不该卡死。
        let seat = a.seat;
        while let Ok(Some(msg)) = a.poll() {
            if let Msg::State { view, .. } = msg {
                if let Some(act) = act_from_view(seat, &view) {
                    let _ = a.send(act);
                }
            }
        }
        if let Some(view) = snap.get("view") {
            if !view.is_null() {
                if let Some(act) = act_from_view(0, view) {
                    host.action(act);
                }
            }
        }

        if went_auto.is_some() {
            break;
        }
        sleep(Duration::from_millis(500));
    }

    let offline = went_offline.expect("B 掉线后应被判离线");
    let auto = went_auto.expect("离线 30 秒后应转托管");
    assert!(
        offline <= Duration::from_secs(18),
        "离线判定太慢: {offline:?}"
    );
    assert!(
        auto >= Duration::from_secs(25) && auto <= Duration::from_secs(40),
        "托管时机超出 30 秒窗口: {auto:?}"
    );

    // 同名重连：应回到 2 号座，而不是新占一个座位、把旧座位留给别人托管。
    let seat_count_before = host
        .snapshot()
        .get("seats")
        .and_then(|v| v.as_array())
        .map(|a| a.len())
        .unwrap_or(0);
    let b2 = Client::join(addr, &host.code, "B").expect("B 应能重连");
    assert_eq!(b2.seat, 2, "重连应回到原座位");
    sleep(Duration::from_millis(200));
    let snap = host.snapshot();
    assert_eq!(
        snap.get("seats").and_then(|v| v.as_array()).map(|a| a.len()),
        Some(seat_count_before),
        "重连不该多出一个座位"
    );
    assert_eq!(seat_state(&snap, 2), Some((true, false)), "重连后应恢复在线且不再托管");

    drop(b2);
    host.shutdown();
}
