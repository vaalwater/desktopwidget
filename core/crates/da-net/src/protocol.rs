//! 发现包与传输帧的线上格式（DESIGN §8.1 / §8.9.3）。

use std::io::{Read, Write};

use da_types::Envelope;
use serde::{Deserialize, Serialize};

pub const DISCOVERY_PORT: u16 = 47200;
/// 47200 被占时依次往后试这么多个端口，同机多实例/端口被别的程序占用都能落一个。
pub const DISCOVERY_PORT_SPAN: u16 = 10;
pub const MULTICAST_GROUP: [u8; 4] = [239, 255, 72, 0];
pub const HEARTBEAT_SECS: u64 = 3;
pub const OFFLINE_AFTER_SECS: i64 = 10;
pub const CHUNK_BYTES: usize = 256 * 1024;
pub const WINDOW_CHUNKS: usize = 16;
pub const MAX_BODY_BYTES: usize = 1024 * 1024;

pub const FRAME_HELLO: u8 = 0x10;
pub const FRAME_ACCEPT: u8 = 0x11;
pub const FRAME_CHUNK: u8 = 0x12;
pub const FRAME_ACK: u8 = 0x13;
pub const FRAME_BYE: u8 = 0x14;
pub const FRAME_ERROR: u8 = 0x15;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DiscoveryPacket {
    pub v: u16,
    pub id: String,
    pub name: String,
    pub plat: String,
    pub port: u16,
    pub fp: String,
    pub caps: Vec<String>,
    #[serde(default)]
    pub code: bool,
    #[serde(default)]
    pub busy: bool,
    /// 单播应答包，收到后不再回，避免两端无限对刷。
    #[serde(default)]
    pub reply: bool,
    /// 对端聚会（房间）端口；0 = 没开。老版本不认这个字段，正好当 0。
    #[serde(default)]
    pub game_port: u16,
    /// 发送方实际绑定的 UDP 发现端口。0 或缺失 = 老版本，按包的源端口算。
    #[serde(default)]
    pub udp_port: u16,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Hello {
    pub envelope: Envelope,
    #[serde(default)]
    pub want_offset: u64,
    pub code: String,
    pub from_id: String,
    pub from_name: String,
    /// 发送方自己的传输端口：收方添加设备时要拿它建记录，不能只用 TCP 临时端口。
    #[serde(default)]
    pub from_port: u16,
    #[serde(default)]
    pub from_plat: String,
    /// 发送方自己的口令：添加设备时互为对方留一份，双方都能直接发消息。
    #[serde(default)]
    pub from_code: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Accept {
    pub accept: bool,
    #[serde(default)]
    pub offset: u64,
    #[serde(default)]
    pub reason: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Ack {
    pub bytes: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Bye {
    pub ok: bool,
    #[serde(default)]
    pub sha256_ok: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ErrorFrame {
    pub code: String,
    pub message: String,
}

#[derive(Clone, Debug)]
pub enum Frame {
    Hello(Hello),
    Accept(Accept),
    Chunk { seq: u32, data: Vec<u8> },
    Ack(Ack),
    Bye(Bye),
    Error(ErrorFrame),
}

impl Frame {
    pub fn encode(&self) -> Vec<u8> {
        let (kind, body) = match self {
            Frame::Hello(v) => (FRAME_HELLO, serde_json::to_vec(v).unwrap_or_default()),
            Frame::Accept(v) => (FRAME_ACCEPT, serde_json::to_vec(v).unwrap_or_default()),
            Frame::Ack(v) => (FRAME_ACK, serde_json::to_vec(v).unwrap_or_default()),
            Frame::Bye(v) => (FRAME_BYE, serde_json::to_vec(v).unwrap_or_default()),
            Frame::Error(v) => (FRAME_ERROR, serde_json::to_vec(v).unwrap_or_default()),
            Frame::Chunk { seq, data } => {
                let mut b = Vec::with_capacity(4 + data.len());
                b.extend_from_slice(&seq.to_be_bytes());
                b.extend_from_slice(data);
                (FRAME_CHUNK, b)
            }
        };
        let mut out = Vec::with_capacity(5 + body.len());
        out.extend_from_slice(&(body.len() as u32).to_be_bytes());
        out.push(kind);
        out.extend_from_slice(&body);
        out
    }

    pub fn decode(kind: u8, body: &[u8]) -> anyhow::Result<Frame> {
        Ok(match kind {
            FRAME_HELLO => Frame::Hello(serde_json::from_slice(body)?),
            FRAME_ACCEPT => Frame::Accept(serde_json::from_slice(body)?),
            FRAME_ACK => Frame::Ack(serde_json::from_slice(body)?),
            FRAME_BYE => Frame::Bye(serde_json::from_slice(body)?),
            FRAME_ERROR => Frame::Error(serde_json::from_slice(body)?),
            FRAME_CHUNK => {
                anyhow::ensure!(body.len() >= 4, "chunk too short");
                let seq = u32::from_be_bytes([body[0], body[1], body[2], body[3]]);
                Frame::Chunk {
                    seq,
                    data: body[4..].to_vec(),
                }
            }
            other => anyhow::bail!("unknown frame type {other:#x}"),
        })
    }
}

pub fn write_frame<W: Write>(w: &mut W, frame: &Frame) -> anyhow::Result<()> {
    let bytes = frame.encode();
    anyhow::ensure!(bytes.len() >= 5);
    w.write_all(&bytes)?;
    w.flush()?;
    Ok(())
}

pub fn read_frame<R: Read>(r: &mut R) -> anyhow::Result<Frame> {
    let mut head = [0u8; 5];
    r.read_exact(&mut head)?;
    let len = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as usize;
    anyhow::ensure!(len <= MAX_BODY_BYTES, "frame body too large: {len}");
    let mut body = vec![0u8; len];
    r.read_exact(&mut body)?;
    Frame::decode(head[4], &body)
}

pub fn hex(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(s, "{b:02x}");
    }
    s
}

pub fn unhex16(s: &str) -> Option<[u8; 16]> {
    let raw = unhex(s)?;
    raw.try_into().ok()
}

pub fn unhex(s: &str) -> Option<Vec<u8>> {
    let s = s.trim();
    if s.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    let b = s.as_bytes();
    for i in (0..b.len()).step_by(2) {
        let hi = (b[i] as char).to_digit(16)?;
        let lo = (b[i + 1] as char).to_digit(16)?;
        out.push(((hi << 4) | lo) as u8);
    }
    Some(out)
}

/// 4 位口令，允许前导 0。
pub fn random_code() -> String {
    let mut b = [0u8; 2];
    fill_random(&mut b);
    format!("{:04}", u16::from_le_bytes(b) % 10_000)
}

pub fn random_id() -> [u8; 16] {
    let mut b = [0u8; 16];
    fill_random(&mut b);
    b
}

/// 优先 /dev/urandom；没有就退回时间 + pid + 计数器。
pub fn fill_random(out: &mut [u8]) {
    #[cfg(unix)]
    {
        use std::io::Read as _;
        if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
            if f.read_exact(out).is_ok() {
                return;
            }
        }
    }
    use std::sync::atomic::{AtomicU64, Ordering};
    static CTR: AtomicU64 = AtomicU64::new(0x9e37_79b9_7f4a_7c15);
    let mut x = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(1)
        ^ ((std::process::id() as u64) << 32)
        ^ CTR.fetch_add(0x2545_f491_4f6c_dd1d, Ordering::Relaxed);
    for slot in out.iter_mut() {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        *slot = (x & 0xff) as u8;
    }
}

/// 接收端文件名净化：只保留最后一段，去掉控制字符与 Windows 保留符号。
pub fn sanitize_file_name(raw: Option<&str>) -> String {
    let raw = raw.unwrap_or("file");
    let base = raw
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("file")
        .trim()
        .trim_matches('.');
    let mut out = String::new();
    for ch in base.chars() {
        if ch.is_control() || matches!(ch, ':' | '*' | '?' | '"' | '<' | '>' | '|') {
            out.push('_');
        } else {
            out.push(ch);
        }
        if out.chars().count() >= 180 {
            break;
        }
    }
    let out = out.trim().to_string();
    if out.is_empty() || out == "." || out == ".." {
        "file".to_string()
    } else {
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn envelope() -> Envelope {
        Envelope {
            v: 2,
            id: [3u8; 16],
            kind: da_types::PayloadKind::File,
            note: Some("hi".into()),
            name: Some("a.txt".into()),
            size: 12,
            sha256: Some([7u8; 32]),
            ..Default::default()
        }
    }

    #[test]
    fn frame_roundtrip() {
        let frames = vec![
            Frame::Hello(Hello {
                envelope: envelope(),
                want_offset: 8,
                code: "0123".into(),
                from_id: hex(&[1u8; 16]),
                from_name: "mac".into(),
                from_port: 47200,
                from_plat: "macos".into(),
                from_code: "0123".into(),
            }),
            Frame::Accept(Accept {
                accept: true,
                offset: 8,
                reason: None,
            }),
            Frame::Chunk {
                seq: 3,
                data: vec![9, 8, 7],
            },
            Frame::Ack(Ack { bytes: 11 }),
            Frame::Bye(Bye {
                ok: true,
                sha256_ok: true,
            }),
        ];
        for f in frames {
            let bytes = f.encode();
            let mut cur = std::io::Cursor::new(bytes);
            let back = read_frame(&mut cur).unwrap();
            assert_eq!(format!("{:?}", back), format!("{:?}", f));
        }
    }

    #[test]
    fn rejects_oversized_frame() {
        let mut raw = Vec::new();
        raw.extend_from_slice(&(MAX_BODY_BYTES as u32 + 1).to_be_bytes());
        raw.push(FRAME_ACK);
        assert!(read_frame(&mut std::io::Cursor::new(raw)).is_err());
    }

    #[test]
    fn sanitizes_paths() {
        assert_eq!(sanitize_file_name(Some("../../etc/passwd")), "passwd");
        assert_eq!(sanitize_file_name(Some("a:b?.txt")), "a_b_.txt");
        assert_eq!(sanitize_file_name(Some("..")), "file");
    }
}