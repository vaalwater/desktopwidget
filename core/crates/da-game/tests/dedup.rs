//! 同一台设备重复进房：只该占一个座位。
//!
//! 单独一个测试二进制：`set_self_id` 是进程级全局，和别的用例共用进程会互相污染。

use std::thread::sleep;
use std::time::Duration;

use da_game::*;

fn cfg() -> GameConfig {
    GameConfig::from_v2(&da_game::fixtures::v2("undercover")).expect("v2 派生")
}

#[test]
fn same_device_joining_twice_keeps_one_seat() {
    da_game::net::set_self_id("device-a");

    let mut host = Host::spawn(cfg(), "房主", "127.0.0.1:0").expect("起房");
    let addr = ("127.0.0.1", host.port);

    let mut first = Client::join(addr, &host.code, "A").expect("第一次进房");
    assert_eq!(first.seat, 1);

    // 同一个设备 id 又连一条（有网时 TCP 与直连可能同时可用）。
    let mut second = Client::join(addr, &host.code, "A").expect("第二次进房");
    assert_eq!(second.seat, 1, "同一台设备应复用同一个座位");

    // 房主已经把旧连接扔掉：这条链路上再来消息就没回应了。
    sleep(Duration::from_millis(400));
    let mut idle = 0;
    for _ in 0..5 {
        if matches!(first.poll(), Ok(None)) {
            idle += 1;
        }
        sleep(Duration::from_millis(100));
    }
    assert!(idle >= 3, "旧连接不该再收到房主的任何帧");

    // 新连接照常能玩：房主还在，座位没被占两次。
    let snap = host.snapshot();
    let seats = snap
        .pointer("/seats")
        .and_then(|s| s.as_array())
        .cloned()
        .unwrap_or_default();
    // 座位表里房主占 0，玩家只该占 1：多出来一个 2 就说明去重没生效。
    let players: Vec<u64> = seats
        .iter()
        .filter_map(|s| s.pointer("/seat").and_then(|v| v.as_u64()))
        .filter(|s| *s != 0)
        .collect();
    assert_eq!(players, vec![1], "同一台设备只该占一个座位");

    host.shutdown();
}
