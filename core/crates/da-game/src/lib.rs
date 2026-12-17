//! 局域网卡牌回合游戏内核（技术方案见 `docs/网上邻居-局域网游戏-技术方案.md`）。
//!
//! 分层：`config`（配置/校验/哈希）→ `deduction`（谁是卧底）→ `model`（状态/事件/视图）。
//! `rng` 只用一处：房主开局选词与发角色。
//!
//! 双端同源：房主和客户端都编译这个 crate，`legal(view)` 是唯一判定入口；
//! 房主在 `apply` 里用同一函数复核，客户端拿同一函数做即时反馈。

pub mod config;
pub mod config_store;
pub mod board;
pub mod ladder;
pub mod deduction;
pub mod engine;
pub mod fixtures;
pub mod poker;
pub mod model;
pub mod net;
pub mod rng;
pub mod room;
pub mod table;
pub mod schema_v2;
pub mod shedding;

pub use config::{DeductionParams, Family, GameConfig, Issue, WordPair};
pub use deduction::DeductionKernel;
pub use model::{
    Action, DeductionState, DeductionView, Event, Outcome, Phase, Role, RuleError, SeatInfo, Side,
};
pub use net::{Client, Host, HostEvent};
pub use room::{LobbySeat, Msg, Room};

/// 与 App 的 ABI 版本对齐（`da_abi_version` 直接返回它），配置下发用它判断 `min_abi`。
/// 改 FFI 签名时这里和 `da_ffi.h` 一起改。
pub const ABI_VERSION: u32 = 22;

#[cfg(test)]
mod smoke {
    /// 仓库里几份配置都要能解析并通过 v2 静态校验（文件不在二进制里，测试现读）。
    #[test]
    fn shipped_configs_parse_and_validate() {
        for id in ["undercover", "doudizhu", "uno", "holdem", "battleship", "airplane"] {
            let cfg = crate::fixtures::v2(id);
            let issues = cfg.validate();
            assert!(issues.is_empty(), "{id} 校验失败: {issues:?}");
        }
    }

    /// 卧底要能从 v2 派生出一份通过的 v1 配置。
    #[test]
    fn undercover_v1_is_derived_from_v2() {
        let v2 = crate::fixtures::v2("undercover");
        let v1 = crate::GameConfig::from_v2(&v2).expect("能派生");
        assert!(v1.validate().is_empty(), "派生配置校验失败: {:?}", v1.validate());
        assert!(v1.deduction_params().unwrap().words.len() > 100);
        assert!(v1.rules().is_some(), "胜负规则应随配置带过来");
    }
}
