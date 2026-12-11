//! 玩法规则从配置里取：角色分配、词对、轮次上限、平票策略、胜负判定。
//!
//! 这一层是"内核不认识具体玩法"的接缝：所有数字与条件都来自 `schema_v2` 的配置，
//! 内核只按配置办事。判定函数（`judge`）是纯函数，房主与客户端拿同一份配置调同一段代码。
//!
//! 现阶段只覆盖隐藏信息类（谁的词是什么、轮次、投票淘汰）；
//! 出牌类（斗地主/UNO）的牌型识别与效果栈在下一步接入，配置格式已经预留。

use crate::model::{Role, Side};
use crate::schema_v2::{V2Config, WinCond};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// 平票策略。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Tie {
    /// 平票重投一次，再平就不淘汰。
    RevoteOnce,
    /// 平票直接不淘汰。
    None,
}

/// 按人数从 `roles.*.by_players` 里查该发几个卧底 / 几个白板。
pub fn role_counts(cfg: &V2Config, n: u8) -> Option<(u8, u8)> {
    let table = |role: &str| -> Option<u8> {
        cfg.roles
            .get(role)?
            .get("by_players")?
            .get(n.to_string())?
            .as_u64()
            .map(|v| v as u8)
    };
    let uc = table("undercover")?;
    let blank = table("blank").unwrap_or(0);
    Some((uc, blank))
}

/// 把 (卧底数, 白板数) 摊到座位：先打乱，再按位置填角色。
pub fn assign_roles(n: u8, undercover: u8, blank: u8, ids: &[u8]) -> Vec<Role> {
    let mut roles = vec![Role::Civilian; n as usize];
    for (pos, seat) in ids.iter().enumerate() {
        let s = *seat as usize;
        if pos < undercover as usize {
            roles[s] = Role::Undercover;
        } else if pos < (undercover + blank) as usize {
            roles[s] = Role::Blank;
        }
    }
    roles
}

/// 词对：v2 的牌是"两个面"，第 0 面给平民，第 1 面给卧底。
pub fn word_pair(cfg: &V2Config, index: usize) -> Option<(String, String)> {
    let card = cfg.cards.pool.get(index)?;
    let faces = card.get("faces")?.as_array()?;
    let word = |i: usize| -> Option<String> {
        faces
            .get(i)?
            .get("word")
            .and_then(Value::as_str)
            .map(str::to_string)
    };
    Some((word(0)?, word(1)?))
}

pub fn word_pool_len(cfg: &V2Config) -> usize {
    cfg.cards.pool.len()
}

/// 轮次上限：先从 `repeat.max_rounds` 读，没有再看 `win.rounds.gte`。
pub fn max_rounds(cfg: &V2Config) -> Option<u32> {
    for p in &cfg.phases {
        if let Some(rep) = &p.repeat {
            if let Some(m) = rep.get("max_rounds").and_then(Value::as_u64) {
                return Some(m as u32);
            }
        }
    }
    cfg.win
        .iter()
        .find_map(|w| w.when.get("rounds")?.get("gte")?.as_u64().map(|v| v as u32))
}

/// 平票策略：看投票阶段有没有"重投"配置。
pub fn tie_policy(cfg: &V2Config) -> Tie {
    let revote = cfg.phases.iter().any(|p| p.id == "revote");
    let explicit_none = cfg
        .phases
        .iter()
        .filter(|p| p.kind == "vote")
        .any(|p| p.tie.as_deref() == Some("none"));
    if explicit_none || !revote {
        Tie::None
    } else {
        Tie::RevoteOnce
    }
}

/// 按配置里的 `win` 列表判定胜负。纯函数：同样的输入永远同样的结果。
///
/// 支持的条件形态：`alive_side{side,count}`（存活阵营人数等于 count）、
/// `side_parity`（卧底存活数 ≥ 其余存活数）、`rounds{gte}`（轮次用尽）。
pub fn judge(win: &[WinCond], alive_undercover: usize, alive: usize, round: u32) -> Option<Side> {
    for w in win {
        let hit = match_win(&w.when, alive_undercover, alive, round)?;
        if hit {
            return match w.winner.as_str() {
                "undercover" => Some(Side::Undercover),
                "civilian" => Some(Side::Civilian),
                _ => None,
            };
        }
    }
    None
}

/// `?` 语义在这里是"条件不完整就别继续"，返回 None 让上层回落到老逻辑。
fn match_win(when: &Value, uc: usize, alive: usize, round: u32) -> Option<bool> {
    if let Some(side) = when.get("alive_side") {
        let want = side.get("count")?.as_u64()? as usize;
        let which = side.get("side")?.as_str()?;
        let actual = if which == "undercover" {
            uc
        } else {
            alive - uc
        };
        return Some(actual == want);
    }
    if when.get("side_parity").is_some() {
        return Some(uc * 2 >= alive && uc > 0);
    }
    if let Some(r) = when.get("rounds") {
        let gte = r.get("gte")?.as_u64()? as u32;
        return Some(round >= gte);
    }
    None
}

/// 分数规则：开局把房间总额平分，每局按公式转移，散桌清空。
///
/// 只做"房间内的分数"，不碰账户——这是合规边界（格式文档 §18）。
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScoreBook {
    pub stake: i64,
    pub floor: i64,
    /// 「再来一局」是否保留分数。
    pub keep_across_rounds: bool,
}

impl ScoreBook {
    pub fn from_config(cfg: &V2Config) -> Option<Self> {
        let s = cfg.scoring.as_object()?;
        let stake = s.get("stake").and_then(Value::as_i64).unwrap_or(0);
        if stake <= 0 {
            return None;
        }
        let floor = s
            .get("clamp")
            .and_then(|c| c.get("min"))
            .and_then(Value::as_i64)
            .unwrap_or(0);
        let keep = s
            .get("lifecycle")
            .and_then(|l| l.get("lobby_return"))
            .and_then(Value::as_str)
            == Some("keep");
        Some(Self {
            stake,
            floor,
            keep_across_rounds: keep,
        })
    }

    /// 开局平分：`total / n`，余数给房主（房主自己也算一份）。
    pub fn init(&self, total: i64, seats: usize, host: u8) -> Vec<i64> {
        if seats == 0 {
            return Vec::new();
        }
        let per = total / seats as i64;
        let mut out = vec![per; seats];
        let rest = total - per * seats as i64;
        let idx = (host as usize).min(seats - 1);
        out[idx] += rest;
        out
    }

    /// 金额公式。只认白名单，解析失败返回 None 让调用方拒绝结算。
    pub fn amount(
        &self,
        formula: &str,
        multiplier: i64,
        hand_points: i64,
        pot: i64,
    ) -> Option<i64> {
        let v = match formula {
            "stake" => self.stake,
            "stake*multiplier" => self.stake * multiplier.max(1),
            "stake*hand_points" => self.stake * hand_points.max(0),
            "pot" => pot,
            _ => return None,
        };
        Some(v)
    }

    /// 结算：每个输家付 `amount`（受 floor 限制，不允许透支），总额平分给赢家，余数给第一个赢家。
    pub fn settle(
        &self,
        amount: i64,
        losers: &[u8],
        winners: &[u8],
        credits: &mut [i64],
    ) -> Vec<(u8, i64)> {
        if amount <= 0 || winners.is_empty() {
            return Vec::new();
        }
        let mut deltas: BTreeMap<u8, i64> = BTreeMap::new();
        let mut pot = 0i64;
        for &l in losers {
            let cur = credits.get(l as usize).copied().unwrap_or(0);
            let pay = amount.min((cur - self.floor).max(0));
            if pay <= 0 {
                continue;
            }
            *deltas.entry(l).or_insert(0) -= pay;
            pot += pay;
        }
        if pot == 0 {
            return Vec::new();
        }
        let share = pot / winners.len() as i64;
        let rest = pot - share * winners.len() as i64;
        for (i, &w) in winners.iter().enumerate() {
            *deltas.entry(w).or_insert(0) += share;
            if i == 0 {
                *deltas.entry(w).or_insert(0) += rest;
            }
        }
        let out: Vec<(u8, i64)> = deltas.into_iter().collect();
        for (seat, d) in &out {
            if let Some(c) = credits.get_mut(*seat as usize) {
                *c += d;
            }
        }
        out
    }
}

/// 判定用的一小份快照，随牌局一起走，避免每次判定都重新解析配置。
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RuleBook {
    #[serde(default)]
    pub game: String,
    #[serde(default)]
    pub max_rounds: u32,
    #[serde(default = "default_tie")]
    pub tie: Tie,
    #[serde(default)]
    pub win: Vec<WinCond>,
}

fn default_tie() -> Tie {
    Tie::RevoteOnce
}

impl RuleBook {
    pub fn from_config(cfg: &V2Config) -> Self {
        Self {
            game: cfg.id.clone(),
            max_rounds: max_rounds(cfg).unwrap_or(1),
            tie: tie_policy(cfg),
            win: cfg.win.clone(),
        }
    }

    /// 没配置时的兜底：卧底出光平民赢、卧底过半卧底赢。
    pub fn judge(&self, uc: usize, alive: usize, round: u32) -> Option<Side> {
        if let Some(s) = judge(&self.win, uc, alive, round) {
            return Some(s);
        }
        if uc == 0 {
            Some(Side::Civilian)
        } else if uc * 2 >= alive {
            Some(Side::Undercover)
        } else {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg() -> V2Config {
        crate::fixtures::v2("undercover")
    }

    #[test]
    fn reads_roles_words_and_rounds_from_config() {
        let c = cfg();
        assert_eq!(role_counts(&c, 5), Some((1, 0)));
        assert_eq!(role_counts(&c, 6), Some((2, 0)));
        assert_eq!(word_pool_len(&c), 146);
        let (a, b) = word_pair(&c, 0).unwrap();
        assert_ne!(a, b);
        assert_eq!(max_rounds(&c), Some(6));
        assert_eq!(tie_policy(&c), Tie::RevoteOnce);
    }

    #[test]
    fn judge_follows_configured_conditions() {
        let book = RuleBook::from_config(&cfg());
        // 卧底全出局 → 平民赢
        assert_eq!(book.judge(0, 4, 3), Some(Side::Civilian));
        // 卧底 1 人、存活 2 人 → 卧底过半
        assert_eq!(book.judge(1, 2, 3), Some(Side::Undercover));
        // 还在中局
        assert_eq!(book.judge(1, 5, 2), None);
        // 打满 6 轮 → 平民赢
        assert_eq!(book.judge(1, 5, 6), Some(Side::Civilian));
    }

    #[test]
    fn tie_policy_can_be_turned_off_by_config() {
        let mut c = cfg();
        for p in &mut c.phases {
            if p.kind == "vote" {
                p.tie = Some("none".into());
            }
        }
        assert_eq!(tie_policy(&c), Tie::None);
    }

    #[test]
    fn round_limit_comes_from_config_not_code() {
        let mut c = cfg();
        for p in &mut c.phases {
            if let Some(rep) = p.repeat.as_mut() {
                rep["max_rounds"] = serde_json::json!(2);
            }
        }
        for w in &mut c.win {
            if w.id == "rounds_out" {
                w.when = serde_json::json!({ "rounds": { "gte": 2 } });
            }
        }
        let book = RuleBook::from_config(&c);
        assert_eq!(book.max_rounds, 2);
        // 同一局面：配置说 2 轮封顶，第 2 轮就判平民赢
        assert_eq!(book.judge(1, 5, 2), Some(Side::Civilian));
        // 原配置是 6 轮封顶，第 2 轮还在中局
        let base = RuleBook::from_config(&cfg());
        assert_eq!(base.judge(1, 5, 2), None);
    }

    fn scorebook() -> ScoreBook {
        ScoreBook::from_config(&cfg()).expect("卧底配了 scoring")
    }

    #[test]
    fn credits_split_evenly_with_remainder_to_host() {
        let b = scorebook();
        assert_eq!(b.init(500, 5, 0), vec![100; 5]);
        // 除不尽时余数给房主
        assert_eq!(b.init(503, 5, 2), vec![100, 100, 103, 100, 100]);
        assert_eq!(b.stake, 10);
        assert!(b.keep_across_rounds);
    }

    #[test]
    fn settle_is_zero_sum() {
        let b = scorebook();
        let mut credits = b.init(500, 5, 0); // 每人 100
                                             // 4 个平民各付 10 给 1 个卧底
        let deltas = b.settle(10, &[1, 2, 3, 4], &[0], &mut credits);
        assert_eq!(credits[0], 140);
        assert_eq!(credits[1], 90);
        assert_eq!(deltas.iter().map(|(_, d)| d).sum::<i64>(), 0, "分数守恒");
    }

    #[test]
    fn settle_stops_at_floor() {
        let b = scorebook();
        let mut credits = vec![5, 100, 100];
        let deltas = b.settle(10, &[0], &[1], &mut credits);
        assert_eq!(credits[0], 0, "只剩 5 分就只付 5 分，不透支");
        assert_eq!(credits[1], 105);
        assert_eq!(deltas.iter().map(|(_, d)| d).sum::<i64>(), 0);
    }

    #[test]
    fn amount_formulas_are_whitelisted() {
        let b = scorebook();
        assert_eq!(b.amount("stake", 1, 0, 0), Some(10));
        assert_eq!(b.amount("stake*multiplier", 3, 0, 0), Some(30));
        assert_eq!(b.amount("stake*hand_points", 1, 7, 0), Some(70));
        assert_eq!(b.amount("stake^2", 1, 0, 0), None);
    }

    #[test]
    fn roles_do_not_overlap() {
        let c = cfg();
        let (uc, blank) = role_counts(&c, 8).unwrap();
        let ids: Vec<u8> = (0..8).collect();
        let roles = assign_roles(8, uc, blank, &ids);
        assert_eq!(
            roles.iter().filter(|r| **r == Role::Undercover).count(),
            uc as usize
        );
        assert_eq!(
            roles.iter().filter(|r| **r == Role::Blank).count(),
            blank as usize
        );
    }
}
