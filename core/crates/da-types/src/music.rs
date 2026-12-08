//! 音乐播放的跨层数据结构（DESIGN §7.4）。
//!
//! 壳只读这些字段做 UI 与 Now Playing，不在这里重新定义同义结构。

use serde::{Deserialize, Serialize};

/// 一首 Jamendo 曲目。全部字段原样来自 API，便于署名与溯源。
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Track {
    pub id: String,
    pub name: String,
    pub artist_name: String,
    #[serde(default)]
    pub album_name: String,
    #[serde(default)]
    pub duration_secs: u32,
    #[serde(default)]
    pub audio_url: String,
    #[serde(default)]
    pub image_url: String,
    /// `license_ccurl`，用于展示 CC 协议。
    #[serde(default)]
    pub license_url: String,
    /// `shareurl`，用于"去 Jamendo 听原曲"。
    #[serde(default)]
    pub share_url: String,
}

impl Track {
    /// 从 CC URL 提取简短署名，例如 `CC BY-NC-ND`。
    pub fn license_label(&self) -> &'static str {
        let url = self.license_url.to_ascii_lowercase();
        if url.contains("by-nc-nd") {
            "CC BY-NC-ND"
        } else if url.contains("by-nc-sa") {
            "CC BY-NC-SA"
        } else if url.contains("by-nc") {
            "CC BY-NC"
        } else if url.contains("by-sa") {
            "CC BY-SA"
        } else if url.contains("by-nd") {
            "CC BY-ND"
        } else if url.contains("/by/") {
            "CC BY"
        } else {
            "Jamendo"
        }
    }

    /// 菜单/Now Playing 的署名串：`艺术家 · 曲名 · CC ...`。
    pub fn credit(&self) -> String {
        format!("{} · {} · {}", self.artist_name, self.name, self.license_label())
    }
}

/// 播放器状态，数值稳定供 C ABI 使用。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MusicState {
    Idle = 0,
    Loading = 1,
    Playing = 2,
    Paused = 3,
    Error = 4,
}

/// 无 client_id / 网络 / 解码等失败原因，数值稳定供 C ABI 使用。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MusicError {
    None = 0,
    NoClientId = 1,
    Api = 2,
    Network = 3,
    RateLimited = 4,
    Decode = 5,
    InvalidClient = 6,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn license_label_reads_cc_url() {
        let mut t = Track::default();
        t.license_url = "https://creativecommons.org/licenses/by-nc-nd/3.0/".into();
        assert_eq!(t.license_label(), "CC BY-NC-ND");
    }

    #[test]
    fn credit_contains_artist_and_track() {
        let t = Track {
            artist_name: "A".into(),
            name: "B".into(),
            license_url: "https://creativecommons.org/licenses/by/3.0/".into(),
            ..Default::default()
        };
        assert_eq!(t.credit(), "A · B · CC BY");
    }
}
