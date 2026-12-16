//! 纯数据层。
//!
//! 设计约束（见 DESIGN §3）：**所有跨层结构都在这里，任何 crate 不得自建同义的影子结构**。
//! 这是三端表现漂移的唯一根治手段。

pub mod env;
pub mod music;
pub mod pet;
pub mod transfer;
pub mod world;

pub use env::{weather_from_wmo, EnvironmentState, LiveWeather, PrecipKind};
pub use music::{MusicError, MusicState, Track};
pub use pet::{PetKind, PetPose, PetState};
pub use transfer::{
    Caps, Envelope, NotifyItem, PayloadKind, PeerInfo, PeerStatus, PeerView, Platform,
    TransferDirection, TransferJob, TransferSnapshot, TransferState, MAX_LEDGER_BYTES,
    MAX_TEXT_CHARS,
    PROTO_VERSION,
};
pub use world::WorldDescriptor;

/// 统一错误码。壳只负责把 code 映射成文案，不参与判断（DESIGN §14）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum ErrorCode {
    // E1xxx 发现 / 权限
    LocalNetworkDenied,
    DiscoverySilent,
    // E2xxx 安全 / 握手
    FingerprintMismatch,
    SasMismatch,
    // E3xxx 传输 / 落盘
    DiskDenied,
    ChecksumMismatch,
    FirewallBlocked,
    // E4xxx Jamendo / 音乐解码
    JamendoUnavailable,
    JamendoRateLimited,
    JamendoDecodeFailed,
}

impl ErrorCode {
    /// 数值编号与 DESIGN §8.5 的表格一一对应，便于日志与跨端对账。
    pub fn number(self) -> u16 {
        match self {
            ErrorCode::LocalNetworkDenied => 1001,
            ErrorCode::DiscoverySilent => 1002,
            ErrorCode::FingerprintMismatch => 2001,
            ErrorCode::SasMismatch => 2002,
            ErrorCode::DiskDenied => 3001,
            ErrorCode::ChecksumMismatch => 3002,
            ErrorCode::FirewallBlocked => 3003,
            ErrorCode::JamendoUnavailable => 4001,
            ErrorCode::JamendoRateLimited => 4002,
            ErrorCode::JamendoDecodeFailed => 4003,
        }
    }

    /// 文案 key 由壳负责按语言映射。
    pub fn key(self) -> &'static str {
        match self {
            ErrorCode::LocalNetworkDenied => "err.local_network_denied",
            ErrorCode::DiscoverySilent => "err.discovery_silent",
            ErrorCode::FingerprintMismatch => "err.fingerprint_mismatch",
            ErrorCode::SasMismatch => "err.sas_mismatch",
            ErrorCode::DiskDenied => "err.disk_denied",
            ErrorCode::ChecksumMismatch => "err.checksum_mismatch",
            ErrorCode::FirewallBlocked => "err.firewall_blocked",
            ErrorCode::JamendoUnavailable => "err.jamendo_unavailable",
            ErrorCode::JamendoRateLimited => "err.jamendo_rate_limited",
            ErrorCode::JamendoDecodeFailed => "err.jamendo_decode_failed",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn error_codes_are_unique() {
        let all = [
            ErrorCode::LocalNetworkDenied,
            ErrorCode::DiscoverySilent,
            ErrorCode::FingerprintMismatch,
            ErrorCode::SasMismatch,
            ErrorCode::DiskDenied,
            ErrorCode::ChecksumMismatch,
            ErrorCode::FirewallBlocked,
            ErrorCode::JamendoUnavailable,
            ErrorCode::JamendoRateLimited,
            ErrorCode::JamendoDecodeFailed,
        ];
        let mut nums: Vec<u16> = all.iter().map(|e| e.number()).collect();
        nums.sort_unstable();
        nums.dedup();
        assert_eq!(nums.len(), all.len());
    }
}
