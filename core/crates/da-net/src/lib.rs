//! 局域网传输（DESIGN §8）。P4 实现。
//!
//! 本阶段只放**协议常量与帧类型**，让上层与测试先有唯一真相源；
//! 真正的 socket / Noise / 分块逻辑在 P4 补齐。

use da_types::PeerInfo;

/// 发现端口。每进程的 TCP 端口另行随机分配，通过发现包广播出去。
pub const DISCOVER_PORT: u16 = 47200;
/// 组播组（TTL=1，不出子网）。
pub const MULTICAST_GROUP: &str = "239.255.72.0";
/// 心跳间隔。
pub const HEARTBEAT: std::time::Duration = std::time::Duration::from_secs(3);
/// 判定离线。
pub const OFFLINE_AFTER: std::time::Duration = std::time::Duration::from_secs(10);

/// 传输帧类型（DESIGN §8.3）。`u32 len | u8 type | body`。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum FrameType {
    Hello = 0x01,
    Response = 0x02,
    Chunk = 0x03,
    Ack = 0x04,
    Ping = 0x05,
    Pong = 0x06,
    Bye = 0x07,
}

impl FrameType {
    pub fn from_u8(v: u8) -> Option<Self> {
        Some(match v {
            0x01 => Self::Hello,
            0x02 => Self::Response,
            0x03 => Self::Chunk,
            0x04 => Self::Ack,
            0x05 => Self::Ping,
            0x06 => Self::Pong,
            0x07 => Self::Bye,
            _ => return None,
        })
    }
}

/// 分块大小与窗口（窗口 16 块 = 4MB）。
pub const CHUNK_BYTES: u64 = 256 * 1024;
pub const WINDOW_CHUNKS: u32 = 16;

/// 发现结果的只读视图。
#[derive(Default, Debug)]
pub struct Discovery {
    peers: Vec<PeerInfo>,
}

impl Discovery {
    /// P4 之前是空实现：不广播、不监听，返回空列表。
    /// 这样上层（UI、测试）可以先接上，不会在 P0 就崩。
    pub fn start() -> anyhow::Result<Self> {
        log::warn!("da-net: 发现模块尚未实现（P4），当前返回空设备表");
        Ok(Self::default())
    }

    pub fn peers(&self) -> &[PeerInfo] {
        &self.peers
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_type_roundtrip() {
        for t in [
            FrameType::Hello,
            FrameType::Response,
            FrameType::Chunk,
            FrameType::Ack,
            FrameType::Ping,
            FrameType::Pong,
            FrameType::Bye,
        ] {
            assert_eq!(FrameType::from_u8(t as u8), Some(t));
        }
        assert_eq!(FrameType::from_u8(0xEE), None);
    }

    #[test]
    fn window_is_four_megabytes() {
        assert_eq!(CHUNK_BYTES * WINDOW_CHUNKS as u64, 4 * 1024 * 1024);
    }
}
