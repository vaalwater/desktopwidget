//! 游戏状态、动作、事件、视图。
//!
//! 一条硬规矩：**视图里不出现别人的词、角色和未公开的票**。所有投影都走
//! `DeductionKernel::view`，别处不许自己拼 JSON。

use crate::config::WordPair;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SeatInfo {
    pub seat: u8,
    pub name: String,
    #[serde(default)]
    pub host: bool,
    #[serde(default = "d_true")]
    pub online: bool,
}

fn d_true() -> bool {
    true
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Role {
    /// 拿到平民词。
    Civilian,
    /// 拿到卧底词。
    Undercover,
    /// 白板：没有词（一期配置默认关闭）。
    Blank,
}

impl Role {
    pub fn is_undercover_side(self) -> bool {
        matches!(self, Role::Undercover | Role::Blank)
    }

    pub fn label(self) -> &'static str {
        match self {
            Role::Civilian => "平民",
            Role::Undercover => "卧底",
            Role::Blank => "白板",
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Side {
    Civilian,
    Undercover,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Reveal,
    Speak,
    Vote,
    Settle,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "act", rename_all = "snake_case")]
pub enum Action {
    /// 看词完毕。
    Seen,
    /// 当前发言者说完了。
    SpeakDone,
    /// 投票给某座位。
    Vote { target: u8 },
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "ev", rename_all = "snake_case")]
pub enum Event {
    /// 发词完成。不带词、不带角色——这两个是私有数据。
    Deal {
        seats: u8,
    },
    Seen {
        seat: u8,
    },
    AllSeen,
    SpeakStart {
        round: u8,
        speaker: u8,
    },
    Spoke {
        seat: u8,
    },
    VoteStart {
        round: u8,
        revote: bool,
    },
    /// 有人投票，但**不暴露投给谁**，只公开进度。
    Voted {
        seat: u8,
        votes_in: u8,
    },
    VotesRevealed {
        tally: Vec<(u8, u8)>,
    },
    Revote,
    Eliminated {
        seat: u8,
        role: Role,
    },
    NoElimination,
    GameOver {
        winner: Side,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeductionState {
    pub match_id: String,
    pub seats: Vec<SeatInfo>,
    pub roles: Vec<Role>,
    /// 每人的词；白板为 `None`。
    pub words: Vec<Option<String>>,
    pub pair: WordPair,
    pub phase: Phase,
    pub round: u8,
    pub seen: Vec<bool>,
    /// 本轮发言顺序（座位号）。
    pub order: Vec<u8>,
    pub turn_idx: usize,
    /// 未公开的票：`pending[seat] = target`。
    pub pending: Vec<Option<u8>>,
    pub revote: bool,
    pub tally: Option<Vec<(u8, u8)>>,
    /// 上一轮公开的票：`(投票人, 被投人)`。留到下一轮开始投票为止，用来在桌面画箭头。
    #[serde(default)]
    pub ballots: Vec<(u8, u8)>,
    pub eliminated: Vec<u8>,
    pub revealed: Vec<(u8, Role)>,
    pub outcome: Option<Outcome>,
    /// 判定规则快照：轮次上限、平票策略、胜负条件。全部来自玩法配置。
    #[serde(default)]
    pub rules: Option<crate::engine::RuleBook>,
}

impl DeductionState {
    pub fn n(&self) -> usize {
        self.seats.len()
    }

    pub fn is_alive(&self, seat: u8) -> bool {
        self.seats.iter().any(|s| s.seat == seat) && !self.eliminated.contains(&seat)
    }

    pub fn alive(&self) -> Vec<u8> {
        self.seats
            .iter()
            .map(|s| s.seat)
            .filter(|s| self.is_alive(*s))
            .collect()
    }

    pub fn speaker(&self) -> Option<u8> {
        if self.phase != Phase::Speak {
            return None;
        }
        self.order.get(self.turn_idx).copied()
    }

    pub fn votes_in(&self) -> u8 {
        self.pending.iter().filter(|v| v.is_some()).count() as u8
    }

    pub fn name_of(&self, seat: u8) -> &str {
        self.seats
            .iter()
            .find(|s| s.seat == seat)
            .map(|s| s.name.as_str())
            .unwrap_or("?")
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Outcome {
    pub winner: Side,
    pub pair: WordPair,
    pub rounds: u8,
    pub civilians: Vec<u8>,
    pub undercovers: Vec<u8>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeductionView {
    pub seat: u8,
    pub round: u8,
    #[serde(rename = "self")]
    pub me: MeView,
    pub phase: PhaseView,
    pub table: TableView,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MeView {
    pub word: Option<String>,
    pub role: Role,
    pub seen: bool,
    pub voted: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PhaseView {
    pub kind: String,
    pub speaker: Option<u8>,
    pub votes_in: u8,
    pub alive_count: u8,
    pub revote: bool,
    pub winner: Option<Side>,
    pub order: Vec<u8>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TableView {
    pub seats: Vec<SeatPublic>,
    pub alive: Vec<u8>,
    pub spoken: Vec<u8>,
    pub tally: Option<Vec<(u8, u8)>>,
    /// 刚揭晓的票：谁投了谁，客户端据此画箭头。
    #[serde(default)]
    pub ballots: Vec<(u8, u8)>,
    pub eliminated: Vec<u8>,
    pub revealed: Vec<(u8, Role)>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SeatPublic {
    pub seat: u8,
    pub name: String,
    pub host: bool,
    pub online: bool,
    pub alive: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RuleError {
    WrongPhase { want: &'static str },
    NotYourTurn,
    NotAllowed,
    UnknownSeat,
    Dead,
    BadTarget,
    Config(String),
}

impl std::fmt::Display for RuleError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            RuleError::WrongPhase { want } => write!(f, "当前阶段不允许该操作（需要 {want}）"),
            RuleError::NotYourTurn => write!(f, "还没轮到你"),
            RuleError::NotAllowed => write!(f, "房主判定该动作不合法"),
            RuleError::UnknownSeat => write!(f, "座位不存在"),
            RuleError::Dead => write!(f, "该玩家已出局"),
            RuleError::BadTarget => write!(f, "投票目标不合法"),
            RuleError::Config(m) => write!(f, "配置错误：{m}"),
        }
    }
}

impl std::error::Error for RuleError {}
