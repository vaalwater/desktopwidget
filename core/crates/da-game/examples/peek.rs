//! 临时探针：连进房间，把收到的每条消息原样打出来（不参与游戏）。
use std::time::{Duration, Instant};

use da_game::{Client, Msg};

fn main() {
    let mut args = std::env::args().skip(1);
    let addr = args.next().expect("ip:port");
    let code = args.next().expect("房间码");
    let mut c = Client::join(addr.as_str(), &code, "探针").expect("进房失败");
    println!("进房成功，座位 {}", c.seat);
    println!("config: {}", serde_json::to_string(&c.config).unwrap_or_default());
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(15) {
        match c.poll() {
            Ok(Some(m)) => println!("{}", serde_json::to_string(&m).unwrap_or_default()),
            Ok(None) => {}
            Err(e) => {
                println!("断开：{e}");
                break;
            }
        }
    }
    let _ = c.bye();
}
