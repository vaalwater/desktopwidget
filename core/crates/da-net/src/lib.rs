//! 局域网发现与文件传输（DESIGN §8 / §8.9）。
//!
//! 线程模型：一个 UDP 发现循环、一个 UDP 心跳循环、一个 TCP accept 循环，
//! 每个连接/发送任务各一条线程；共享状态由 `Mutex<Inner>` 保护。

mod protocol;
mod service;

pub use protocol::{
    random_code, random_id, Ack, Accept, Bye, DiscoveryPacket, ErrorFrame, Frame, Hello,
    CHUNK_BYTES, DISCOVERY_PORT, FRAME_ACK, FRAME_BYE, FRAME_CHUNK, FRAME_ERROR, FRAME_HELLO,
    FRAME_ACCEPT, HEARTBEAT_SECS, MAX_BODY_BYTES, MULTICAST_GROUP, OFFLINE_AFTER_SECS,
    WINDOW_CHUNKS,
};
pub use service::{now_unix, Config, Service};

// 旧常量别名，避免上层一次性改完。
pub const DISCOVER_PORT: u16 = DISCOVERY_PORT;
pub const HEARTBEAT: std::time::Duration = std::time::Duration::from_secs(HEARTBEAT_SECS);
pub const OFFLINE_AFTER: std::time::Duration =
    std::time::Duration::from_secs(OFFLINE_AFTER_SECS as u64);

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    struct TempDir(std::path::PathBuf);
    impl TempDir {
        fn new(tag: &str) -> Self {
            let p = std::env::temp_dir().join(format!(
                "da-net-test-{tag}-{}-{}",
                std::process::id(),
                now_unix()
            ));
            std::fs::create_dir_all(&p).unwrap();
            Self(p)
        }
        fn path(&self) -> &std::path::Path {
            &self.0
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn loopback_transfer_end_to_end() {
        let ta = TempDir::new("a");
        let tb = TempDir::new("b");
        let sa = Service::start(Config {
            name: "A".into(),
            receive_dir: ta.path().join("recv"),
            state_dir: ta.path().join("state"),
            discovery_port: 0,
        })
        .unwrap();
        let sb = Service::start(Config {
            name: "B".into(),
            receive_dir: tb.path().join("recv"),
            state_dir: tb.path().join("state"),
            discovery_port: 0,
        })
        .unwrap();

        sa.add_peer_for_test(&sb.id(), "B", sb.tcp_addr());
        let payload = b"hello da-net".repeat(10_000);
        let src = ta.path().join("payload.bin");
        std::fs::write(&src, &payload).unwrap();

        let job = sa.send_file(&sb.id(), &src, &sb.code(), Some("hi".into())).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        loop {
            let snap = sa.snapshot();
            if let Some(j) = snap.jobs.iter().find(|j| j.id == job) {
                if j.state == da_types::TransferState::Received {
                    break;
                }
                if j.state == da_types::TransferState::Failed {
                    panic!("send failed: {:?}", j.error);
                }
            }
            assert!(std::time::Instant::now() < deadline, "transfer timeout");
            std::thread::sleep(std::time::Duration::from_millis(50));
        }

        let out = sb.receive_dir().join("payload.bin");
        let got = std::fs::read(&out).unwrap();
        assert_eq!(got, payload);

        // 错误口令必须被拒。
        let bad = sa.send_file(&sb.id(), &src, "0000", None);
        if sb.code() != "0000" {
            let id = bad.unwrap();
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            loop {
                let snap = sa.snapshot();
                if let Some(j) = snap.jobs.iter().find(|j| j.id == id) {
                    if j.state == da_types::TransferState::Failed {
                        assert!(j.error.as_deref().unwrap_or("").contains("口令"));
                        break;
                    }
                }
                assert!(std::time::Instant::now() < deadline);
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
        }
        let _ = std::io::stdout().flush();
    }

    #[test]
    fn text_message_roundtrip() {
        let ta = TempDir::new("ta");
        let tb = TempDir::new("tb");
        let sa = Service::start(Config {
            name: "A".into(),
            receive_dir: ta.path().join("recv"),
            state_dir: ta.path().join("state"),
            discovery_port: 0,
        })
        .unwrap();
        let sb = Service::start(Config {
            name: "B".into(),
            receive_dir: tb.path().join("recv"),
            state_dir: tb.path().join("state"),
            discovery_port: 0,
        })
        .unwrap();
        sa.add_peer_for_test(&sb.id(), "B", sb.tcp_addr());

        let job = sa
            .send_text(&sb.id(), "你好，这是一条纯文本消息", &sb.code(), None)
            .unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        loop {
            let snap = sa.snapshot();
            if let Some(j) = snap.jobs.iter().find(|j| j.id == job) {
                if j.state == da_types::TransferState::Received {
                    break;
                }
                if j.state == da_types::TransferState::Failed {
                    panic!("send text failed: {:?}", j.error);
                }
            }
            assert!(std::time::Instant::now() < deadline, "text timeout");
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let recv = sb.snapshot();
        let got = recv
            .jobs
            .iter()
            .find(|j| j.kind == da_types::PayloadKind::Text)
            .expect("receiver job");
        assert_eq!(got.text.as_deref(), Some("你好，这是一条纯文本消息"));
        assert_eq!(got.state, da_types::TransferState::Received);
        assert!(got.save_path.is_none());
        assert_eq!(
            std::fs::read_dir(sb.receive_dir()).map(|d| d.count()).unwrap_or(0),
            0
        );
    }
}
