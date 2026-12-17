//! 测试用机器人：自动发现同一局域网里开着的房间，塞几个假玩家进去把一局打完。
//!
//! 这不是 App 的一部分，只在开发机上跑：
//! ```text
//! cargo run -p da-game --example autoplay -- 123456 3
//! cargo run -p da-game --example autoplay -- 123456 3 192.168.1.7:47901
//! ```
//! 第一个参数是房间码，第二个是假人数（默认 3），第三个可选，直接给地址跳过发现。

use std::net::{SocketAddr, UdpSocket};
use std::time::{Duration, Instant};

use da_game::{Client, Msg};
use serde_json::Value;

const DISCOVERY_PORT: u16 = 47200;
const MULTICAST: [u8; 4] = [239, 255, 72, 0];

/// 在 UDP 发现端口上等一个带聚会端口的广播，返回它的 IP + 聚会端口。
fn discover(timeout: Duration) -> Option<SocketAddr> {
    let sock = match UdpSocket::bind(("0.0.0.0", DISCOVERY_PORT)) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("监听 {DISCOVERY_PORT} 失败（可能本机 da-net 在跑）：{e}");
            return None;
        }
    };
    let _ = sock.join_multicast_v4(&MULTICAST.into(), &std::net::Ipv4Addr::UNSPECIFIED);
    sock.set_read_timeout(Some(Duration::from_millis(300))).ok()?;

    // 顺手发一包，让对方单播回一次，省掉等下一个广播周期的几秒。
    let hello = serde_json::json!({
        "v": 2,
        "id": "00112233445566778899aabbccddeeff",
        "name": "autoplay",
        "plat": "mac",
        "port": 0,
        "fp": "0011223344556677",
        "caps": [],
        "code": false,
        "busy": false,
        "reply": false,
        "game_port": 0,
    });
    let _ = sock.send_to(hello.to_string().as_bytes(), ("255.255.255.255", DISCOVERY_PORT));
    let _ = sock.send_to(hello.to_string().as_bytes(), (std::net::Ipv4Addr::from(MULTICAST), DISCOVERY_PORT));

    let start = Instant::now();
    let mut best = None;
    let mut buf = [0u8; 8192];
    while start.elapsed() < timeout {
        let Ok((n, src)) = sock.recv_from(&mut buf) else {
            continue;
        };
        let Ok(v) = serde_json::from_slice::<Value>(&buf[..n]) else {
            continue;
        };
        let port = v.get("game_port").and_then(Value::as_u64).unwrap_or(0) as u16;
        if port == 0 {
            continue; // 对端没开房间
        }
        let name = v.get("name").and_then(Value::as_str).unwrap_or("?");
        println!("发现房间：{name} @ {} · 聚会端口 {port}", src.ip());
        best = Some(SocketAddr::new(src.ip(), port));
    }
    best
}

fn kind(view: &Value) -> &str {
    view.pointer("/phase/kind")
        .and_then(Value::as_str)
        .unwrap_or("")
}

/// 看视图决定这一步做什么：看词 / 说完了 / 投一票。
/// 出牌类（UNO）：轮到自己就出第一张合法的，没有就摸一张；万能牌按手里最多的颜色喊。
fn decide_shed(seat: u8, view: &Value) -> Option<Value> {
    let _ = seat;
    if view
        .get("outcome")
        .map(|o| !o.is_null())
        .unwrap_or(false)
    {
        return None;
    }
    let my_turn = view
        .pointer("/phase/my_turn")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !my_turn {
        return None;
    }
    let legal = view
        .get("legal")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let hand = view
        .get("hand")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if legal.is_empty() {
        let can_draw = view
            .pointer("/phase/can_draw")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        return if can_draw {
            Some(serde_json::json!({"act":"draw_one"}))
        } else {
            None
        };
    }
    let id = legal[0].as_str()?;
    let card = hand
        .iter()
        .find(|c| c.get("id").and_then(Value::as_str) == Some(id));
    let mut act = serde_json::json!({"act":"play_card","cards":[id]});
    // wild / draw4 要报颜色：挑手里剩得最多的那色，没有就红。
    let color = card
        .and_then(|c| c.get("color"))
        .and_then(Value::as_str)
        .unwrap_or("");
    if color.is_empty() || color == "wild" {
        let mut counts = std::collections::HashMap::new();
        for c in &hand {
            if let Some(k) = c.get("color").and_then(Value::as_str) {
                if k != "wild" {
                    *counts.entry(k.to_string()).or_insert(0usize) += 1;
                }
            }
        }
        let best = counts
            .into_iter()
            .max_by_key(|(_, n)| *n)
            .map(|(k, _)| k)
            .unwrap_or_else(|| "red".to_string());
        act["suit"] = serde_json::json!(best);
    }
    Some(act)
}

/// 斗地主：只会叫分和出单张/对子/三张，压不过就过。
/// 够了——假人只负责把一局推到底，牌技不重要。
fn decide_trick(seat: u8, view: &Value) -> Option<Value> {
    let _ = seat;
    if view.get("over").map(|o| !o.is_null()).unwrap_or(false) {
        return None;
    }
    if view.get("my_turn").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let phase = view.get("phase").and_then(Value::as_str).unwrap_or("");
    let hand: Vec<Value> = view
        .get("hand")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if hand.is_empty() {
        return None;
    }
    if phase == "bid" {
        let top = view
            .get("bids")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_i64).max().unwrap_or(0))
            .unwrap_or(0);
        // 没人叫就 1 分接盘，否则不叫，别让三个人全抢。
        let score = if top == 0 { 1 } else { 0 };
        return Some(serde_json::json!({"act":"bid","score":score}));
    }
    if phase != "play" {
        return None;
    }
    let mut cards: Vec<(i64, String)> = hand
        .iter()
        .filter_map(|c| {
            Some((
                c.get("rank")?.as_i64()?,
                c.get("id")?.as_str()?.to_string(),
            ))
        })
        .collect();
    cards.sort_by_key(|(r, _)| *r);

    let last = view.get("last").filter(|l| !l.is_null());
    let Some(l) = last else {
        // 领出：最小的一张。
        return Some(serde_json::json!({"act":"play_cards","cards":[cards[0].1.clone()]}));
    };
    let pattern = l.get("pattern").and_then(Value::as_str).unwrap_or("");
    let key = l.get("key").and_then(Value::as_i64).unwrap_or(0);
    let need = match pattern {
        "single" => 1,
        "pair" => 2,
        "triple" => 3,
        _ => 0,
    };
    if need > 0 {
        let mut by_rank: std::collections::BTreeMap<i64, Vec<String>> = Default::default();
        for (r, id) in &cards {
            by_rank.entry(*r).or_default().push(id.clone());
        }
        if let Some((_, ids)) = by_rank.iter().find(|(r, ids)| **r > key && ids.len() >= need) {
            let pick = ids[..need].to_vec();
            return Some(serde_json::json!({"act":"play_cards","cards":pick}));
        }
    }
    Some(serde_json::json!({"act":"pass_turn"}))
}

/// 棋盘类（海战棋）：布阵期一键摆完，开炮期沿对手海域行优先瞎轰。
/// 命中与否不重要，假人只负责把整局推到底。
fn decide_board(view: &Value) -> Option<Value> {
    if view.get("over").map(|o| !o.is_null()).unwrap_or(false) {
        return None;
    }
    if view.get("my_turn").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let phase = view.get("phase").and_then(Value::as_str).unwrap_or("");
    if phase == "deploy" {
        // 引擎自带的一键布阵，摆完整支舰队才交。
        return Some(serde_json::json!({"act":"auto_deploy"}));
    }
    let cols = view.get("cols").and_then(Value::as_u64)? as usize;
    let grids = view.get("grids").and_then(Value::as_array)?;
    let act = view
        .get("actions")
        .and_then(Value::as_array)
        .and_then(|a| a.iter().find_map(|x| x.as_str()))
        .filter(|a| *a != "resign" && *a != "pass")
        .unwrap_or("fire");
    // 有射击记录盘就打它；公共盘（五子棋这种）就找自己那张盘上的第一个空格。
    let board = grids
        .iter()
        .find(|g| g.get("role").and_then(Value::as_str) == Some("target"))
        .or_else(|| grids.iter().find(|g| g.get("role").and_then(Value::as_str) == Some("own")))?;
    let cells = board.get("cells").and_then(Value::as_array)?;
    let owners = board.get("owners").and_then(Value::as_array);
    for (i, c) in cells.iter().enumerate() {
        let empty = c.is_null() || c.as_str().map(str::is_empty).unwrap_or(false);
        // 公共盘上别人的子也算占着。
        let taken_by_other = owners
            .and_then(|o| o.get(i))
            .and_then(Value::as_i64)
            .map(|o| o >= 0)
            .unwrap_or(false)
            && empty;
        if empty && !taken_by_other {
            return Some(serde_json::json!({"act": act, "at":[i / cols, i % cols]}));
        }
    }
    Some(serde_json::json!({"act":"pass"}))
}

fn decide_chain(seat: u8, view: &Value) -> Option<Value> {
    let _ = seat;
    if view.get("over").map(|o| !o.is_null()).unwrap_or(false) {
        return None;
    }
    if view.get("my_turn").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let legal: Vec<String> = view
        .get("legal")
        .and_then(Value::as_array)?
        .iter()
        .filter_map(Value::as_str)
        .map(str::to_string)
        .collect();
    match legal.first() {
        Some(id) => Some(serde_json::json!({"act":"play","card":id})),
        None => Some(serde_json::json!({"act":"pass"})),
    }
}

fn decide_holdem(seat: u8, view: &Value) -> Option<Value> {
    let _ = seat;
    if view.get("over").map(|o| !o.is_null()).unwrap_or(false) {
        return None;
    }
    if view.get("my_turn").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    let to_call = view.get("to_call").and_then(Value::as_i64).unwrap_or(0);
    if to_call > 0 {
        Some(serde_json::json!({"act":"call"}))
    } else {
        Some(serde_json::json!({"act":"check"}))
    }
}

fn decide(seat: u8, view: &Value) -> Option<Value> {
    if view.get("kind").and_then(Value::as_str) == Some("board") {
        return decide_board(view);
    }
    if view.get("layout").and_then(Value::as_str) == Some("runs") {
        return decide_chain(seat, view);
    }
    if view.get("layout").and_then(Value::as_str) == Some("ring") {
        return decide_holdem(seat, view);
    }
    if view.get("kind").and_then(Value::as_str) == Some("trick") {
        return decide_trick(seat, view);
    }
    // 出牌类的视图带 others；卧底那套没有。
    if view.get("others").is_some() {
        return decide_shed(seat, view);
    }
    match kind(view) {
        "reveal" => {
            if view.pointer("/self/seen").and_then(Value::as_bool) == Some(false) {
                Some(serde_json::json!({"act":"seen"}))
            } else {
                None
            }
        }
        "speak" => {
            if view.pointer("/phase/speaker").and_then(Value::as_u64) == Some(seat as u64) {
                Some(serde_json::json!({"act":"speak_done"}))
            } else {
                None
            }
        }
        "vote" => {
            if view.pointer("/self/voted").and_then(Value::as_bool) == Some(true) {
                return None;
            }
            let alive: Vec<u64> = view
                .pointer("/table/alive")?
                .as_array()?
                .iter()
                .filter_map(Value::as_u64)
                .collect();
            let candidates: Vec<u64> = alive.into_iter().filter(|s| *s != seat as u64).collect();
            if candidates.is_empty() {
                return None;
            }
            // 每个机器人按座位错开投，免得三个人整整齐齐投同一个。
            let target = candidates[(seat as usize) % candidates.len()];
            Some(serde_json::json!({"act":"vote","target":target}))
        }
        _ => None,
    }
}

fn main() {
    let mut args = std::env::args().skip(1);
    let Some(code) = args.next() else {
        eprintln!("用法：autoplay <房间码> [假人数=3] [ip:port]");
        std::process::exit(2);
    };
    let bots: usize = args.next().and_then(|s| s.parse().ok()).unwrap_or(3);
    let addr: SocketAddr = match args.next() {
        Some(s) => s.parse().unwrap_or_else(|e| panic!("地址不对 {s}: {e}")),
        None => discover(Duration::from_secs(8)).unwrap_or_else(|| {
            eprintln!("8 秒内没发现开着的房间；确认手机在同一 Wi-Fi 且已开房，或直接给 ip:port");
            std::process::exit(1);
        }),
    };
    println!("连接 {addr}，房间号 {code}，假人 {bots} 个");

    let names = ["小明", "小红", "小刚", "小美", "小李", "小王", "小张", "小刘"];
    let mut clients: Vec<(u8, Client)> = Vec::new();
    for i in 0..bots {
        let name = names.get(i).copied().unwrap_or("路人");
        match Client::join(addr, &code, name) {
            Ok(mut c) => {
                println!("{name} 进房，座位 {}", c.seat);
                let _ = c.ready(true);
                clients.push((c.seat, c));
            }
            Err(e) => {
                eprintln!("{name} 进房失败：{e}");
                std::process::exit(1);
            }
        }
    }

    let start = Instant::now();
    let mut last_phase = String::new();
    let mut last_move = Instant::now();
    let mut last_tally: Option<Value> = None;
    let mut last_seen_phase = String::new();
    let mut lobby_key = String::new();
    loop {
        if start.elapsed() > Duration::from_secs(20 * 60) {
            println!("二十分钟没打完，停下");
            break;
        }
        let mut done = false;
        let mut settled = false;
        for (seat, c) in clients.iter_mut() {
            loop {
                match c.poll() {
                    Ok(Some(Msg::State { view, .. })) => {
                        // 棋盘类的 phase 是个字符串（deploy/fire），跟卡牌那套结构不一样。
                        if view.get("kind").and_then(Value::as_str) == Some("board") {
                            let key = format!(
                                "board/{}/turn{:?}/sub{:?}/last{}",
                                view.get("phase").and_then(Value::as_str).unwrap_or(""),
                                view.get("turn").and_then(Value::as_u64),
                                view.get("submitted").and_then(Value::as_bool),
                                view.get("last").map(|l| l.to_string()).unwrap_or_default()
                            );
                            if key != last_phase {
                                println!(
                                    "—— 棋盘 {}（轮到 {:?}，我已交 {:?}）{}",
                                    view.get("phase").and_then(Value::as_str).unwrap_or(""),
                                    view.get("turn").and_then(Value::as_u64),
                                    view.get("submitted").and_then(Value::as_bool),
                                    view.get("last")
                                        .filter(|l| !l.is_null())
                                        .map(|l| format!(" · 上一发 {l}"))
                                        .unwrap_or_default()
                                );
                                last_phase = key;
                            }
                        }
                        let phase = view
                            .pointer("/phase/kind")
                            .and_then(Value::as_str)
                            .or_else(|| view.pointer("/phase/id").and_then(Value::as_str))
                            .unwrap_or("?")
                            .to_string();
                        let sp = view
                            .pointer("/phase/speaker")
                            .and_then(Value::as_u64)
                            .map(|s| s.to_string())
                            .unwrap_or_else(|| "-".into());
                        let votes = view
                            .pointer("/phase/votes_in")
                            .and_then(Value::as_u64)
                            .unwrap_or(0);
                        let key = format!("{phase}/{sp}/{votes}");
                        if key != last_phase && view.get("kind").and_then(Value::as_str) != Some("board") {
                            println!("—— {phase}（说话人 {sp}，已投 {votes}）");
                            last_phase = key;
                        }
                        let tally = view.pointer("/table/tally").cloned();
                        if tally != last_tally && tally.is_some() {
                            last_tally = tally.clone();
                        }
                        if let Some(act) = decide(*seat, &view) {
                            let _ = c.send(act);
                        }
                        // 结算了也别退出：房主一开新局，机器人还得跟着打。
                        if view.get("outcome").map(|o| !o.is_null()).unwrap_or(false) && !settled {
                            println!("—— 本局结束，等下一局");
                            settled = true;
                        }
                        if view.get("outcome").map(|o| o.is_null()).unwrap_or(false) {
                            settled = false;
                        }
                    }
                    Ok(Some(Msg::Lobby { phase, game, .. })) => {
                        let gid = game.get("id").and_then(Value::as_str).unwrap_or("-");
                        let key = format!("lobby/{gid}/{phase}");
                        if key != lobby_key {
                            println!("—— 大厅：玩法 {gid}，状态 {phase}");
                            lobby_key = key;
                        }
                        if phase == "settle" && !settled {
                            println!("—— 结算");
                            settled = true;
                        }
                        if phase == "playing" {
                            settled = false;
                        }
                    }
                    Ok(Some(Msg::Bye { reason })) => {
                        println!("—— 被请出房间：{reason}");
                        done = true;
                    }
                    Ok(Some(_)) => {}
                    Ok(None) => break,
                    Err(e) => {
                        println!("—— 座位 {seat} 连接断开：{e}");
                        done = true;
                        break;
                    }
                }
            }
        }
        if done {
            break;
        }
        if last_phase != last_seen_phase {
            last_seen_phase = last_phase.clone();
            last_move = Instant::now();
        } else if last_move.elapsed() > Duration::from_secs(75) {
            eprintln!("⚠️ 75 秒没有任何状态变化，可能卡住了");
            last_move = Instant::now();
        }
        // 机器人要快：局域网往返几毫秒，等太久就是肉眼可见的拖沓。
        std::thread::sleep(Duration::from_millis(5));
    }
    println!("结束，用时 {:?}", start.elapsed());
}
