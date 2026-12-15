//! 直连（注入 connector）路径的端到端握手：房主 push 一条进程内管道，
//! 客人用注入的 connector 拨进来，应该拿到座位。
//!
//! connector 是进程级全局、只能设一次，所以这条用例必须单独成二进制。

use da_game::{Client, GameConfig, Host};
use da_net::{pipe, Connector, PipeEnd, Stream};
use std::io;
use std::sync::{Arc, Mutex};
use std::time::Duration;

struct Endpoint(Mutex<Option<PipeEnd>>);

impl Connector for Endpoint {
    fn open(&self, _peer_id: &str) -> io::Result<Box<dyn Stream>> {
        let end = self
            .0
            .lock()
            .unwrap()
            .take()
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotConnected, "已经开过一条了"))?;
        Ok(Box::new(end))
    }
}

#[test]
fn join_over_injected_direct_channel() {
    let host = Host::spawn_direct(
        GameConfig::from_v2(&da_game::fixtures::v2("undercover")).expect("v2 派生"),
        "房主",
    )
    .expect("开房");
    let code = host.code.clone();

    let (guest_end, host_end) = pipe();
    host.push(Box::new(host_end));
    da_game::net::set_connector(Arc::new(Endpoint(Mutex::new(Some(guest_end)))));

    let client = Client::join_peer("peer-test", &code, "客人", Duration::from_millis(900))
        .expect("直连握手应成功");
    assert_eq!(client.seat, 1, "第一个进来的客人应该坐 1 号位");
}
