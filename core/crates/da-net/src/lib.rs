//! 局域网发现与文件传输（DESIGN §8 / §8.9）。
//!
//! 线程模型：一个 UDP 发现循环、一个 UDP 心跳循环、一个 TCP accept 循环，
//! 每个连接/发送任务各一条线程；共享状态由 `Mutex<Inner>` 保护。

mod protocol;
mod service;
mod transport;

pub use transport::{pipe, Connector, PipeEnd, Stream};

pub use protocol::{
    hex, random_code, random_id, unhex16, Ack, Accept, Bye, DiscoveryPacket, ErrorFrame, Frame, Hello,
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
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        let sb = Service::start(Config {
            name: "B".into(),
            receive_dir: tb.path().join("recv"),
            state_dir: tb.path().join("state"),
            id: None,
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

        // 自己发出去的文件要能找回原件：job 里保留 source_path，save_path 保持为空。
        let snap = sa.snapshot();
        let sent = snap.jobs.iter().find(|j| j.id == job).unwrap();
        assert_eq!(
            sent.source_path.as_deref(),
            Some(src.to_string_lossy().as_ref()),
            "发出的文件必须记住来源路径"
        );
        assert!(sent.save_path.is_none(), "自己发的不该有接收目录副本");
        assert_eq!(sent.error, None);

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


    /// 没有网卡也要能发：两端用进程内管道代替 TCP，走的是同一套握手与帧协议。
    /// 这就是 C0 的数据面——以后把管道换成 MCSession 的通道即可。
    #[test]
    fn direct_channel_text_roundtrip() {
        struct PipeConnector {
            peer_id: String,
            end: std::sync::Mutex<Option<crate::transport::PipeEnd>>,
        }
        impl crate::transport::Connector for PipeConnector {
            fn open(&self, peer_id: &str) -> std::io::Result<Box<dyn crate::transport::Stream>> {
                if peer_id != self.peer_id {
                    return Err(std::io::Error::new(std::io::ErrorKind::NotFound, "no channel"));
                }
                self.end
                    .lock()
                    .unwrap()
                    .take()
                    .map(|e| Box::new(e) as Box<dyn crate::transport::Stream>)
                    .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::BrokenPipe, "used"))
            }
        }

        let ta = TempDir::new("da");
        let tb = TempDir::new("db");
        let sa = Service::start(Config {
            name: "A".into(),
            receive_dir: ta.path().join("recv"),
            state_dir: ta.path().join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        let sb = Service::start(Config {
            name: "B".into(),
            receive_dir: tb.path().join("recv"),
            state_dir: tb.path().join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();

        let (a_end, b_end) = crate::transport::pipe();
        sa.add_peer_for_test(&sb.id(), "B", sb.tcp_addr());
        sa.set_connector(std::sync::Arc::new(PipeConnector {
            peer_id: sb.id(),
            end: std::sync::Mutex::new(Some(a_end)),
        }));
        sb.serve_stream(Box::new(b_end));

        let job = sa.send_text(&sb.id(), "断网也能发", &sb.code(), None).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        loop {
            let snap = sa.snapshot();
            if let Some(j) = snap.jobs.iter().find(|j| j.id == job) {
                if j.state == da_types::TransferState::Received {
                    break;
                }
                if j.state == da_types::TransferState::Failed {
                    panic!("direct send failed: {:?}", j.error);
                }
            }
            assert!(std::time::Instant::now() < deadline, "direct send timeout");
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let got = sb
            .snapshot()
            .jobs
            .into_iter()
            .find(|j| j.kind == da_types::PayloadKind::Text)
            .expect("receiver job");
        assert_eq!(got.text.as_deref(), Some("断网也能发"));
        assert_eq!(got.state, da_types::TransferState::Received);
    }

    #[test]
    fn text_message_roundtrip() {
        let ta = TempDir::new("ta");
        let tb = TempDir::new("tb");
        let sa = Service::start(Config {
            name: "A".into(),
            receive_dir: ta.path().join("recv"),
            state_dir: ta.path().join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        let sb = Service::start(Config {
            name: "B".into(),
            receive_dir: tb.path().join("recv"),
            state_dir: tb.path().join("state"),
            id: None,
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
    /// 文件读不了（微信容器那种没磁盘权限）时，必须当场报「读不了」，
    /// 不能入队装成「等待对方上线」——那是两回事。
    #[test]
    fn unreadable_file_fails_with_reason() {
        use std::os::unix::fs::PermissionsExt;
        let ta = TempDir::new("ra");
        let tb = TempDir::new("rb");
        let sa = Service::start(Config {
            name: "A".into(),
            receive_dir: ta.path().join("recv"),
            state_dir: ta.path().join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        let sb = Service::start(Config {
            name: "B".into(),
            receive_dir: tb.path().join("recv"),
            state_dir: tb.path().join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        let peer = sb.id();
        sa.add_offline_peer_for_test(&peer, "B", sb.tcp_addr());

        let f = ta.path().join("locked.pdf");
        std::fs::write(&f, b"%PDF-1.4 test").unwrap();
        std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o000)).unwrap();

        let err = sa
            .send_file(&peer, &f, &sb.code(), None)
            .expect_err("读不了的文件不该入队");
        let msg = format!("{err:#}");
        assert!(
            msg.contains("磁盘访问权限") || msg.contains("无法读取"),
            "错误文案不对：{msg}"
        );
        // 不能留下一条假「等待」任务
        assert!(sa.snapshot().jobs.is_empty(), "读失败不该入列");

        let _ = std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o644));
    }

    /// 对方离线时也要能发：消息进列表停在「等待」，设备上线后自动补发。
    #[test]
    fn offline_message_waits_then_flushes() {
        let ta = TempDir::new("qa");
        let tb = TempDir::new("qb");
        let sa = Service::start(Config {
            name: "A".into(),
            receive_dir: ta.path().join("recv"),
            state_dir: ta.path().join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        let sb = Service::start(Config {
            name: "B".into(),
            receive_dir: tb.path().join("recv"),
            state_dir: tb.path().join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();

        let peer = sb.id();
        sa.add_offline_peer_for_test(&peer, "B", sb.tcp_addr());
        let job = sa
            .send_text(&peer, "离线也能发", &sb.code(), None)
            .expect("离线入列不应报错");

        let snap = sa.snapshot();
        let queued = snap.jobs.iter().find(|j| j.id == job).expect("job");
        assert_eq!(queued.state, da_types::TransferState::WaitingConnection);
        assert_eq!(queued.error.as_deref(), Some("等待对方上线"));
        assert!(snap.notifications.iter().all(|n| n.kind != "sent"), "还没发出去不该报已发送");

        // 模拟对方上线：补发应把这条「等待」消息真正送到 B。
        sa.bring_online_for_test(&peer, sb.tcp_addr());
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        loop {
            let snap = sa.snapshot();
            let j = snap.jobs.iter().find(|j| j.id == job).unwrap();
            if j.state == da_types::TransferState::Received {
                break;
            }
            assert!(
                j.state != da_types::TransferState::Failed,
                "补发失败：{:?}",
                j.error
            );
            assert!(std::time::Instant::now() < deadline, "补发超时");
            std::thread::sleep(std::time::Duration::from_millis(50));
        }

        let after = sa.snapshot();
        let done = after.jobs.iter().find(|j| j.id == job).unwrap();
        assert!(done.auto_sent, "补发成功的消息要打 auto_sent 标记");

        let sent = sa
            .snapshot()
            .notifications
            .into_iter()
            .find(|n| n.kind == "sent" && n.title == "已发送")
            .expect("上后补发要留一条「已发送」提醒");
        assert!(sent.body.contains("给 B"), "提醒文案应为「给 B：…」，实际 {}", sent.body);

        let got = sb
            .snapshot()
            .jobs
            .into_iter()
            .find(|j| j.kind == da_types::PayloadKind::Text)
            .expect("receiver job");
        assert_eq!(got.text.as_deref(), Some("离线也能发"));
    }
}
