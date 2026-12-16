//! # da-ledger —— 共享台账
//!
//! 同一本台账装在两台设备里，平时各记各的，碰面时自动对一次表。
//! 没有云端、没有中继、没有实时协同：数据只在两台设备同时在线的那一刻流动。
//!
//! ## 边界
//!
//! - 不联网：收发全交给 `da-net`，本 crate 只产出/消费 [`Msg`] 字节。
//! - 不读系统时钟：所有 `now` 由调用方传入，保证可测。
//! - 不依赖 UI：行序、冲突、状态文案都在这里定，两套壳只做渲染。
//!
//! ## 三条铁律
//!
//! 1. 行 id 稳定，禁止用下标当身份；
//! 2. 删行是墓碑，参与合并；
//! 3. 行序按 `seq` 升序，新行追加到末尾。
//!
//! 设计口径见 `docs/共享台账-产品与技术方案.md`。

pub mod model;
pub mod proto;
pub mod service;
pub mod store;

pub use model::{
    new_id, states_equal, Choice, Conflict, ConflictField, Device, EditRecord, Ledger, LedgerState,
    MergeReport, Row, RowContent, RowState, Share, MAX_ROWS, MAX_ROW_TEXT_CHARS,
};
pub use proto::{decode, encode, encode_str, is_ledger_payload, Msg, MAGIC, MIME};
pub use service::LedgerService;
pub use store::{LedgerMeta, LedgerStore, TRASH_RETENTION_DAYS};

const MINUTE: i64 = 60;
const HOUR: i64 = 3_600;
const DAY: i64 = 86_400;

/// 表头状态的第一行：新鲜度。
///
/// 主状态是「多久没对过表」，不是连接状态。两套壳共用这一份文案，
/// 避免 macOS 写「3天前」、iOS 写「3 天前 · 离线」这种漂移。
pub fn freshness_label(last_sync_at: Option<i64>, now: i64) -> String {
    let Some(at) = last_sync_at else {
        return "未同步".to_string();
    };
    let d = (now - at).max(0);
    let text = if d < MINUTE {
        "刚刚".to_string()
    } else if d < HOUR {
        format!("{} 分钟前", d / MINUTE)
    } else if d < DAY {
        format!("{} 小时前", d / HOUR)
    } else {
        format!("{} 天前", d / DAY)
    };
    format!("已同步 · {}", text)
}

/// 表头的第二行：冲突计数。没有冲突返回 `None`，UI 就不显示。
pub fn conflict_label(count: usize) -> Option<String> {
    if count == 0 {
        None
    } else {
        Some(format!("{} 处待处理", count))
    }
}

/// 冲突对照页里一行的归属标签。
pub fn owner_label(by_name: &str, mine: bool) -> String {
    if mine {
        "本机".to_string()
    } else if by_name.trim().is_empty() {
        "对端".to_string()
    } else {
        by_name.to_string()
    }
}

#[cfg(test)]
mod label_tests {
    use super::*;

    #[test]
    fn freshness() {
        assert_eq!(freshness_label(None, 1000), "未同步");
        assert_eq!(freshness_label(Some(1000), 1030), "已同步 · 刚刚");
        assert_eq!(freshness_label(Some(1000), 1000 + 5 * 60), "已同步 · 5 分钟前");
        assert_eq!(freshness_label(Some(1000), 1000 + 3 * 3600), "已同步 · 3 小时前");
        assert_eq!(freshness_label(Some(1000), 1000 + 3 * 86400), "已同步 · 3 天前");
        // 时钟回拨也不能出现负数
        assert_eq!(freshness_label(Some(2000), 1000), "已同步 · 刚刚");
    }

    #[test]
    fn conflicts() {
        assert_eq!(conflict_label(0), None);
        assert_eq!(conflict_label(2).as_deref(), Some("2 处待处理"));
    }

    #[test]
    fn owners() {
        assert_eq!(owner_label("老婆的 iPhone", true), "本机");
        assert_eq!(owner_label("老婆的 iPhone", false), "老婆的 iPhone");
        assert_eq!(owner_label("  ", false), "对端");
    }
}
