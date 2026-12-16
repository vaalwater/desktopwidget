//! 台账在两条设备之间的线格式。
//!
//! 不自建通道：载荷挂到 `da-net` 的既有链路上（TCP 或 AWDL 直连），
//! 复用离线队列、分块与 sha256 校验。这套帧只是「信封里的信封」。
//!
//! 与 `send_text` 的 `MAX_TEXT_CHARS = 2000` 无关——台账走的是
//! `PayloadKind::Ledger`（文件式分块），一行的正文上限才是 2000 字。

use crate::model::{Device, Ledger, LedgerState, RowState, Share};
use serde::{Deserialize, Serialize};

/// 载荷前缀。核心收到 `kind = ledger` 的帧时用它二次校验。
pub const MAGIC: &str = "__DA_LEDGER__";
/// 建议的 `Envelope.mime`。
pub const MIME: &str = "application/x-da-ledger+json";
/// 关系消息也走这条通道，体积很小。
pub const PROTO_VERSION: u16 = 1;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum Msg {
    // 每个变体都带 `v`：线上格式一改就得升 `PROTO_VERSION`，收端据此整帧丢弃。
    /// 见面问一句：这张台账你手上是什么版本。
    Hello {
        v: u16,
        ledger_id: String,
        device_id: String,
        device_name: String,
        clock: u64,
        /// 本机上次同步到的那份内容的指纹。对端拿它判断能不能只发增量。
        #[serde(default)]
        base_digest: String,
    },
    /// 行级增量：只带「自上次同步基线以来变过的行」。
    ///
    /// 一条消息装完，不分多条——传输层自己分块，sha256 保证整帧原子，
    /// 不会出现「应用了一半」的中间态。
    Delta {
        v: u16,
        ledger_id: String,
        /// 这批增量是打在哪个基线内容上的。
        #[serde(default)]
        base_digest: String,
        clock: u64,
        rows: Vec<RowState>,
        /// 还要不要把对端自己的增量也发回来（两边的改动都在这轮里换完）。
        #[serde(default)]
        want_peer: bool,
        sent_at: i64,
    },
    /// 整份台账快照。台账是几百行的量级，不做增量。
    Snapshot {
        v: u16,
        ledger_id: String,
        title: String,
        state: LedgerState,
        shares: Vec<Share>,
        /// 对端已删除：本机必须物理删除，不留副本。
        deleted: bool,
        /// 权威快照：用户已经在发起方处置完冲突，对端直接接受，不再自行合并。
        #[serde(default)]
        authoritative: bool,
        sent_at: i64,
    },
    /// 收到快照并落盘后的回执，用于把「上次同步」写实。
    Ack {
        v: u16,
        ledger_id: String,
        device_id: String,
        clock: u64,
        at: i64,
        /// 合并之后我这边的内容指纹。对端拿它判断这一轮是不是真的对齐了。
        #[serde(default)]
        state_digest: String,
    },
    /// 邀请共享。
    Invite {
        v: u16,
        ledger_id: String,
        title: String,
        device: Device,
        at: i64,
    },
    /// 接受共享。
    Accept {
        v: u16,
        ledger_id: String,
        device: Device,
        at: i64,
    },
    /// 停止共享：对端解绑，保留本地副本。
    Revoke {
        v: u16,
        ledger_id: String,
        device_id: String,
        at: i64,
    },
    /// 删除台账：对端物理删除。
    Deleted {
        v: u16,
        ledger_id: String,
        device_id: String,
        at: i64,
    },
}

impl Msg {
    pub fn ledger_id(&self) -> &str {
        match self {
            Msg::Hello { ledger_id, .. }
            | Msg::Snapshot { ledger_id, .. }
            | Msg::Ack { ledger_id, .. }
            | Msg::Invite { ledger_id, .. }
            | Msg::Accept { ledger_id, .. }
            | Msg::Revoke { ledger_id, .. }
            | Msg::Delta { ledger_id, .. }
            | Msg::Deleted { ledger_id, .. } => ledger_id,
        }
    }

    /// 关系类消息（邀请/接受/解绑/删除）不需要载体台账先存在。
    pub fn is_relation(&self) -> bool {
        matches!(
            self,
            Msg::Invite { .. } | Msg::Accept { .. } | Msg::Revoke { .. } | Msg::Deleted { .. }
        )
    }

    pub fn hello(ledger: &Ledger, dev: &Device) -> Self {
        Msg::Hello {
            v: PROTO_VERSION,
            ledger_id: ledger.id.clone(),
            device_id: dev.id.clone(),
            device_name: dev.name.clone(),
            clock: ledger.clock,
            base_digest: ledger.base_digest().unwrap_or_default(),
        }
    }

    /// 请求对端发全量：`clock = 0` 是「我这边没有可用基线」的约定。
    pub fn hello_from_zero(dev: &Device, ledger_id: &str) -> Self {
        Msg::Hello {
            v: PROTO_VERSION,
            ledger_id: ledger_id.to_string(),
            device_id: dev.id.clone(),
            device_name: dev.name.clone(),
            clock: 0,
            base_digest: String::new(),
        }
    }

    pub fn delta(
        ledger: &Ledger,
        base_digest: String,
        rows: Vec<RowState>,
        want_peer: bool,
        at: i64,
    ) -> Self {
        Msg::Delta {
            v: PROTO_VERSION,
            ledger_id: ledger.id.clone(),
            base_digest,
            clock: ledger.clock,
            rows,
            want_peer,
            sent_at: at,
        }
    }

    /// 这条消息本身带着「发给谁」（邀请/解绑/删除这类关系消息）。
    /// 同步类消息没有这个字段，收信人由收发上下文决定。
    pub fn target_peer(&self) -> Option<&str> {
        match self {
            Msg::Invite { device, .. } | Msg::Accept { device, .. } => Some(&device.id),
            Msg::Revoke { device_id, .. } | Msg::Deleted { device_id, .. } => Some(device_id),
            _ => None,
        }
    }

    pub fn snapshot(ledger: &Ledger, at: i64) -> Self {
        Msg::Snapshot {
            v: PROTO_VERSION,
            ledger_id: ledger.id.clone(),
            title: ledger.title.clone(),
            state: ledger.state(),
            shares: ledger.shares().to_vec(),
            deleted: ledger.deleted_at.is_some(),
            authoritative: false,
            sent_at: at,
        }
    }

    /// 用户处置完冲突之后的推送：对端照单全收。
    pub fn authoritative_snapshot(ledger: &Ledger, at: i64) -> Self {
        let mut msg = Msg::snapshot(ledger, at);
        if let Msg::Snapshot {
            authoritative, ..
        } = &mut msg
        {
            *authoritative = true;
        }
        msg
    }

    pub fn deleted(ledger_id: &str, dev_id: &str, at: i64) -> Self {
        Msg::Deleted {
            v: PROTO_VERSION,
            ledger_id: ledger_id.to_string(),
            device_id: dev_id.to_string(),
            at,
        }
    }
}

impl Msg {
    /// 这条消息自报的协议版本。
    pub fn version(&self) -> u16 {
        match self {
            Msg::Hello { v, .. }
            | Msg::Delta { v, .. }
            | Msg::Snapshot { v, .. }
            | Msg::Ack { v, .. }
            | Msg::Accept { v, .. }
            | Msg::Invite { v, .. }
            | Msg::Revoke { v, .. }
            | Msg::Deleted { v, .. } => *v,
        }
    }
}

pub fn encode(msg: &Msg) -> Vec<u8> {
    let body = serde_json::to_vec(msg).unwrap_or_default();
    let mut out = Vec::with_capacity(MAGIC.len() + body.len());
    out.extend_from_slice(MAGIC.as_bytes());
    out.extend_from_slice(&body);
    out
}

/// 同上，但直接给传输层要的 UTF-8 文本（台账帧走文本载荷）。
pub fn encode_str(msg: &Msg) -> String {
    String::from_utf8(encode(msg)).unwrap_or_default()
}

pub fn decode(bytes: &[u8]) -> Option<Msg> {
    let rest = bytes.strip_prefix(MAGIC.as_bytes())?;
    let msg: Msg = serde_json::from_slice(rest).ok()?;
    // 版本对不上就当没收到：字段含义变了还硬解，只会把数据写坏。
    if msg.version() != PROTO_VERSION {
        log::warn!(
            "台账帧版本不符：收到 {}，本机 {PROTO_VERSION}，整帧丢弃",
            msg.version()
        );
        return None;
    }
    Some(msg)
}

/// 给上层判断「这条载荷是不是台账帧」用，避免把文件消息误吞。
pub fn is_ledger_payload(bytes: &[u8]) -> bool {
    bytes.starts_with(MAGIC.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Device, Ledger, RowState};

    #[test]
    fn roundtrip_snapshot() {
        let mut l = Ledger::new("L1", "记账", 100);
        let d = Device::new("A", "我的 iPhone");
        l.add_row("早饭 12", 101, &d);
        l.add_row("打车 30", 102, &d);
        let bytes = encode(&Msg::snapshot(&l, 200));
        assert!(is_ledger_payload(&bytes));
        let back = decode(&bytes).expect("能解回来");
        match back {
            Msg::Snapshot { ledger_id, state, .. } => {
                assert_eq!(ledger_id, "L1");
                assert_eq!(state.rows.len(), 2);
                assert_eq!(state.rows[0].content.text, "早饭 12");
            }
            _ => panic!("解成了别的消息"),
        }
    }

    #[test]
    fn reject_foreign_payload() {
        assert!(decode(b"hello").is_none());
        assert!(decode(b"__DA_VERIFY__{\"x\":1}").is_none());
        assert!(!is_ledger_payload(b"file-bytes"));
    }

    #[test]
    fn roundtrip_delta() {
        let mut l = Ledger::new("L1", "记账", 100);
        let d = Device::new("A", "我的 iPhone");
        l.add_row("早饭 12", 101, &d);
        let rows: Vec<RowState> = l.state().rows;
        let base = l.base_digest().unwrap_or_else(|| "none".into());
        let bytes = encode(&Msg::delta(&l, base.clone(), rows, true, 200));
        match decode(&bytes).unwrap() {
            Msg::Delta { base_digest, rows, .. } => {
                assert_eq!(base_digest, base);
                assert_eq!(rows.len(), 1);
                assert!(rows[0].changed_clock > 1);
            }
            _ => panic!("解成了别的消息"),
        }
    }

    #[test]
    fn relation_flag() {
        let dev = Device::new("A", "A");
        assert!(Msg::deleted("L1", &dev.id, 1).is_relation());
        assert!(!Msg::hello(&Ledger::new("L1", "t", 1), &dev).is_relation());
    }
}
