//! 传输信封与设备信息（DESIGN §3 / §8.2）。

/// 一次传输的载荷类型。新增取值只允许追加，不允许删改（DESIGN §9 变更规则）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PayloadKind {
    File,
    Image,
    Voice,
    Text,
    /// 台账同步帧：内部载荷，不进消息列表、不落盘。
    Ledger,
}

impl PayloadKind {
    pub fn as_str(self) -> &'static str {
        match self {
            PayloadKind::File => "file",
            PayloadKind::Image => "image",
            PayloadKind::Voice => "voice",
            PayloadKind::Text => "text",
            PayloadKind::Ledger => "ledger",
        }
    }

    /// 未知 kind 一律按 `File` 兜底 —— 向前兼容的唯一保障（DESIGN §8.2）。
    pub fn from_wire(s: &str) -> Self {
        match s {
            "image" => PayloadKind::Image,
            "voice" => PayloadKind::Voice,
            "text" => PayloadKind::Text,
            "ledger" => PayloadKind::Ledger,
            _ => PayloadKind::File,
        }
    }
}

pub const MAX_NOTE_CHARS: usize = 200;
pub const MAX_TEXT_CHARS: usize = 2_000;
pub const MAX_THUMB_BYTES: usize = 32 * 1024;
/// 台账单帧上限。
///
/// 台账 JSON 是作为 `Envelope.text` 再封一层 JSON 发出去的，二次转义会膨胀
/// 8%–13%（短行越多、引号越密，膨胀越大）。`da-net` 的帧体上限是 1MB，
/// 所以这里只放到 700KB —— 700K × 1.13 ≈ 790K，加上信封其余字段仍在 1MB 内；
/// 900K 那档会直接撞线，接收端 `read_frame` 整帧拒收，表现为「莫名不同步」。
pub const MAX_LEDGER_BYTES: usize = 700 * 1024;
pub const PROTO_VERSION: u16 = 2;

/// 传输元数据头。四类载荷共用同一条通道与同一套校验。
#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
pub struct Envelope {
    pub v: u16,
    /// uuid v4，用于进度对账
    pub id: [u8; 16],
    pub kind: PayloadKind,
    /// "这次传输的留言"，与载荷本身分开
    pub note: Option<String>,
    pub name: Option<String>,
    /// 字节流长度；text 为 0
    pub size: u64,
    pub sha256: Option<[u8; 32]>,
    pub mime: Option<String>,
    pub text: Option<String>,
    pub duration_ms: Option<u32>,
    /// JPEG 缩略图，≤32KB
    pub thumb: Option<Vec<u8>>,
}

impl Default for PayloadKind {
    fn default() -> Self {
        PayloadKind::File
    }
}

impl PayloadKind {
    /// 内部载荷：只给核心自己消费，壳不该在消息列表里看到。
    pub fn is_internal(self) -> bool {
        matches!(self, PayloadKind::Ledger)
    }
}

impl Envelope {
    /// 发送前自检。返回 `Err` 时直接拒发，不进入握手。
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.note.as_deref().map(|s| s.chars().count()).unwrap_or(0) > MAX_NOTE_CHARS {
            return Err("note too long");
        }
        match self.kind {
            PayloadKind::Text => {
                let len = self.text.as_deref().map(|s| s.chars().count()).unwrap_or(0);
                if len == 0 {
                    return Err("empty text");
                }
                if len > MAX_TEXT_CHARS {
                    return Err("text too long");
                }
            }
            PayloadKind::Ledger => {
                let len = self.text.as_deref().map(|s| s.len()).unwrap_or(0);
                if len == 0 {
                    return Err("empty ledger frame");
                }
                if len > MAX_LEDGER_BYTES {
                    return Err("ledger frame too large");
                }
            }
            PayloadKind::File | PayloadKind::Image | PayloadKind::Voice => {
                if self.name.is_none() {
                    return Err("missing name");
                }
                if self.size == 0 && self.kind != PayloadKind::Voice {
                    return Err("empty file");
                }
                if self.sha256.is_none() {
                    return Err("missing sha256");
                }
            }
        }
        if self.thumb.as_ref().map(|t| t.len()).unwrap_or(0) > MAX_THUMB_BYTES {
            return Err("thumb too large");
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Platform {
    Macos,
    Windows,
    Ios,
    Android,
    #[serde(other)]
    Unknown,
}

impl Platform {
    pub fn as_str(self) -> &'static str {
        match self {
            Platform::Macos => "macos",
            Platform::Windows => "windows",
            Platform::Ios => "ios",
            Platform::Android => "android",
            Platform::Unknown => "unknown",
        }
    }

    pub fn from_wire(s: &str) -> Self {
        match s {
            "macos" => Platform::Macos,
            "windows" => Platform::Windows,
            "ios" => Platform::Ios,
            "android" => Platform::Android,
            _ => Platform::Unknown,
        }
    }
}

/// 能力位：用于协商"对方能预览什么"，不用版本号硬拦。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct Caps(pub u16);

impl Caps {
    pub const FILE: Caps = Caps(1 << 0);
    pub const IMAGE: Caps = Caps(1 << 1);
    pub const VOICE: Caps = Caps(1 << 2);
    pub const TEXT: Caps = Caps(1 << 3);
    pub const NOTE: Caps = Caps(1 << 4);
    pub const MPC: Caps = Caps(1 << 5);
    pub const WIFI_DIRECT: Caps = Caps(1 << 6);
    pub const HOTSPOT: Caps = Caps(1 << 7);

    pub const fn all() -> Caps {
        Caps(Self::FILE.0 | Self::IMAGE.0 | Self::VOICE.0 | Self::TEXT.0 | Self::NOTE.0)
    }

    pub fn contains(self, other: Caps) -> bool {
        self.0 & other.0 == other.0
    }

    pub fn to_wire(self) -> Vec<String> {
        let mut out = Vec::new();
        for (cap, name) in [
            (Caps::FILE, "file"),
            (Caps::IMAGE, "image"),
            (Caps::VOICE, "voice"),
            (Caps::TEXT, "text"),
            (Caps::NOTE, "note"),
            (Caps::MPC, "mpc"),
            (Caps::WIFI_DIRECT, "wifidirect"),
            (Caps::HOTSPOT, "hotspot"),
        ] {
            if self.contains(cap) {
                out.push(name.to_string());
            }
        }
        out
    }

    pub fn from_wire(items: &[String]) -> Caps {
        let mut caps = Caps(0);
        for item in items {
            caps.0 |= match item.as_str() {
                "file" => Caps::FILE.0,
                "image" => Caps::IMAGE.0,
                "voice" => Caps::VOICE.0,
                "text" => Caps::TEXT.0,
                "note" => Caps::NOTE.0,
                _ => 0,
            };
        }
        caps
    }
}

/// 发现阶段看到的设备。`trusted=false` 时 UI 必须标注"未验证"。
///
/// TODO(P0-5/P4)：当前未派生 serde；上线发现包前需补 `Serialize`/`Deserialize`，
/// 并为 `SocketAddr`、`Caps`、`[u8; 32]` 定义 wire 表示。
#[derive(Clone, Debug)]
pub struct PeerInfo {
    pub device_id: [u8; 16],
    pub name: String,
    pub platform: Platform,
    /// 多网卡各自一条；连接时逐个尝试（DESIGN §8.1）
    pub endpoints: Vec<std::net::SocketAddr>,
    pub pubkey_fp: [u8; 32],
    pub caps: Caps,
    /// unix 秒
    pub last_seen: i64,
    pub trusted: bool,
}

/// 设备列表里的在线状态。`Busy` 不改变在线判定，只影响发送建议。
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PeerStatus {
    Online,
    Offline,
    Busy,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TransferDirection {
    Send,
    Receive,
}

/// 任务状态：内部状态，UI 合并成「未连接 / 发送中 / 已接收 / 失败」四态。
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TransferState {
    Queued,
    WaitingConnection,
    Sending,
    Receiving,
    Received,
    Failed,
    Canceled,
}

impl TransferState {
    pub fn is_finished(self) -> bool {
        matches!(
            self,
            TransferState::Received | TransferState::Failed | TransferState::Canceled
        )
    }

    /// 用户可见的四态文案 key。
    pub fn label_key(self) -> &'static str {
        match self {
            TransferState::Queued | TransferState::WaitingConnection => "transfer.waiting",
            TransferState::Sending | TransferState::Receiving => "transfer.sending",
            TransferState::Received => "transfer.received",
            TransferState::Failed | TransferState::Canceled => "transfer.failed",
        }
    }
}

/// 一条发送/接收任务。id 用 16 字节随机数的 hex，便于 FFI/UI 直接引用。
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct TransferJob {
    pub id: String,
    pub peer_id: String,
    pub peer_name: String,
    pub direction: TransferDirection,
    pub state: TransferState,
    pub file_name: String,
    pub size: u64,
    pub transferred: u64,
    pub sha256_ok: Option<bool>,
    pub error: Option<String>,
    pub note: Option<String>,
    pub save_path: Option<String>,
    /// 离线排队时的源文件路径：对方上线后靠它自动补发，发完清空。
    #[serde(default)]
    pub source_path: Option<String>,
    /// 离线排队时暂存的连接口令：对方上线后自动补发用，发完清空。
    #[serde(default)]
    pub queued_code: Option<String>,
    /// 载荷类型；旧快照缺省按文件处理。
    #[serde(default)]
    pub kind: PayloadKind,
    /// 纯文本消息正文；文件任务为 None。
    #[serde(default)]
    pub text: Option<String>,
    pub created_at: i64,
    pub updated_at: i64,
    /// 这条任务的信封 id（16 字节 hex）。重发沿用同一个 id，对方按 id 覆盖而不是再存一条，
    /// 断线重试就不会在对面出现两条一样的话。
    #[serde(default)]
    pub envelope_id: Option<String>,
    /// 用户收藏：收藏的消息不会被保留期清理掉，收藏的文件也不会被物理删除。
    #[serde(default)]
    pub favorite: bool,
    /// 这条是「离线排队、对方上线后自动补发」的：壳子据此在提醒里列一条「已发送」。
    #[serde(default)]
    pub auto_sent: bool,
    /// 已从「文件」页清空：只在文件列表里隐藏，聊天记录照常保留，等保留期到期再清理。
    #[serde(default)]
    pub files_cleared: bool,
}

/// 设备列表项（快照 / UI 用，不含密钥材料）。
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct PeerView {
    pub id: String,
    pub name: String,
    pub platform: String,
    pub status: PeerStatus,
    pub trusted: bool,
    pub last_seen: i64,
    pub address: Option<String>,
    pub caps: Vec<String>,
    /// 用户给设备选的分组；未验证设备为空。
    #[serde(default)]
    pub group: String,
    /// 用户给设备写的备注（只存在本机，不发给对方）。
    #[serde(default)]
    pub note: String,
    /// 对端聚会（房间）端口；0 = 对端没开聚会，不要拿它去连。
    #[serde(default)]
    pub game_port: u16,
    /// 已配对设备在配对时互存下来的对端口令；未配对为空。
    /// 壳子据此直接发消息，不该再弹「请输入口令」。
    #[serde(default)]
    pub code: Option<String>,
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct NotifyItem {
    pub seq: u64,
    pub kind: String,
    pub title: String,
    pub body: String,
    pub at: i64,
}

/// FFI 一次返回的完整界面状态。
#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
pub struct TransferSnapshot {
    pub self_id: String,
    pub self_name: String,
    pub code: String,
    pub running: bool,
    pub receive_dir: String,
    pub peers: Vec<PeerView>,
    pub jobs: Vec<TransferJob>,
    pub notifications: Vec<NotifyItem>,
    pub event_seq: u64,
    pub error: Option<String>,
    /// 消息保留天数（0 = 永久保留）。默认 90 天，可在通用设置里改。
    #[serde(default)]
    pub retention_days: u32,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn base_env(kind: PayloadKind) -> Envelope {
        Envelope {
            v: PROTO_VERSION,
            id: [7u8; 16],
            kind,
            note: None,
            name: Some("a.txt".into()),
            size: 10,
            sha256: Some([9u8; 32]),
            mime: None,
            text: None,
            duration_ms: None,
            thumb: None,
        }
    }

    #[test]
    fn unknown_kind_falls_back_to_file() {
        assert_eq!(PayloadKind::from_wire("hologram"), PayloadKind::File);
    }

    #[test]
    fn note_limit_is_enforced() {
        let mut e = base_env(PayloadKind::File);
        e.note = Some("字".repeat(MAX_NOTE_CHARS + 1));
        assert!(e.validate().is_err());
        e.note = Some("字".repeat(MAX_NOTE_CHARS));
        assert!(e.validate().is_ok());
    }

    #[test]
    fn text_must_have_body() {
        let mut e = base_env(PayloadKind::Text);
        e.text = None;
        assert!(e.validate().is_err());
        e.text = Some("hi".into());
        assert!(e.validate().is_ok());
    }

    #[test]
    fn caps_roundtrip() {
        let caps = Caps::all();
        let wire = caps.to_wire();
        assert_eq!(Caps::from_wire(&wire), caps);
    }
}
