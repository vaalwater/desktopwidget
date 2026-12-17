//! 扑克类的通用牌桌：底牌 + 公共牌 + 若干下注轮。
//!
//! 这一层不认具体玩法：发几张底牌、分几条街、每条街翻几张公共牌、牌型从大到小
//! 怎么排、盲注和起始筹码是多少，全部来自 `playcards` 配置里的 `poker` 段与
//! `cards.pool`：
//!
//! ```json
//! "poker": {
//!   "hole": 2,
//!   "small_blind": 5, "big_blind": 10, "stack": 200,
//!   "streets": [ {"id":"preflop","community":0}, {"id":"flop","community":3},
//!                {"id":"turn","community":1}, {"id":"river","community":1} ],
//!   "ranks": [ {"id":"royal_flush","name":"皇家同花顺","eval":"straight_flush","high":14},
//!              {"id":"straight_flush","name":"同花顺","eval":"straight_flush"}, ... ]
//! }
//! ```
//!
//! 引擎只提供九种牌力原语（straight_flush / four / full_house / flush / straight /
//! three / two_pair / one_pair / high），谁大谁小、叫什么名字由配置的 `ranks` 顺序决定。

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::schema_v2::V2Config;
use crate::table::{Card, Stage};

/// 牌力原语：引擎认识这九种，配置按自己的顺序引用。
pub const EVALS: [&str; 9] = [
    "straight_flush",
    "four",
    "full_house",
    "flush",
    "straight",
    "three",
    "two_pair",
    "one_pair",
    "high",
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RankDef {
    pub name: String,
    pub eval: String,
    /// 只认这个牌力里"高张正好是这么多"的那一档，比如皇家同花顺 = straight_flush + 14。
    pub high: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Street {
    pub id: String,
    pub community: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PokerSpec {
    pub hole: usize,
    pub small_blind: i64,
    pub big_blind: i64,
    pub stack: i64,
    pub streets: Vec<Street>,
    /// 从强到弱的牌型表。
    pub ranks: Vec<RankDef>,
    /// 结算公式：目前只有"按投入算"这一种。
    pub settle: String,
}

fn default_streets() -> Vec<Street> {
    [("preflop", 0usize), ("flop", 3), ("turn", 1), ("river", 1)]
        .iter()
        .map(|(id, n)| Street {
            id: (*id).to_string(),
            community: *n,
        })
        .collect()
}

fn default_ranks() -> Vec<RankDef> {
    [
        ("皇家同花顺", "straight_flush", Some(14i64)),
        ("同花顺", "straight_flush", None),
        ("四条", "four", None),
        ("葫芦", "full_house", None),
        ("同花", "flush", None),
        ("顺子", "straight", None),
        ("三条", "three", None),
        ("两对", "two_pair", None),
        ("一对", "one_pair", None),
        ("高牌", "high", None),
    ]
    .iter()
    .map(|(name, eval, high)| RankDef {
        name: (*name).to_string(),
        eval: (*eval).to_string(),
        high: *high,
    })
    .collect()
}

impl Default for PokerSpec {
    fn default() -> Self {
        Self {
            hole: 2,
            small_blind: 5,
            big_blind: 10,
            stack: 200,
            streets: default_streets(),
            ranks: default_ranks(),
            settle: "paid".into(),
        }
    }
}

impl V2Config {
    /// 有 `poker` 段就是扑克类玩法；返回解析好的参数，段缺失返回 None。
    pub fn poker_spec(&self) -> Option<PokerSpec> {
        let v = self.extra.get("poker")?;
        let num = |k: &str, d: i64| v.get(k).and_then(Value::as_i64).unwrap_or(d);
        let streets = v
            .get("streets")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|s| {
                        Some(Street {
                            id: s.get("id")?.as_str()?.to_string(),
                            community: s
                                .get("community")
                                .and_then(Value::as_i64)
                                .unwrap_or(0)
                                .clamp(0, 5) as usize,
                        })
                    })
                    .collect::<Vec<_>>()
            })
            .filter(|a| !a.is_empty())
            .unwrap_or_else(default_streets);
        let ranks = v
            .get("ranks")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|r| {
                        let eval = r.get("eval")?.as_str()?.to_string();
                        if !EVALS.contains(&eval.as_str()) {
                            return None;
                        }
                        Some(RankDef {
                            name: r.get("name")?.as_str()?.to_string(),
                            eval,
                            high: r.get("high").and_then(Value::as_i64),
                        })
                    })
                    .collect::<Vec<_>>()
            })
            .filter(|a| !a.is_empty())
            .unwrap_or_else(default_ranks);
        Some(PokerSpec {
            hole: num("hole", 2).clamp(1, 5) as usize,
            small_blind: num("small_blind", 5).max(1),
            big_blind: num("big_blind", 10).max(1),
            stack: num("stack", 200).max(20),
            streets,
            ranks,
            settle: v
                .get("settle")
                .and_then(Value::as_str)
                .unwrap_or("paid")
                .to_string(),
        })
    }
}

/// 一手五张牌的牌力：原语名、比大小的高张、踢脚。
fn eval5(cards: &[Card]) -> (&'static str, i64, Vec<i64>) {
    // 牌堆里 A 记 1，比大小时一律按 14 算。
    let norm = |r: i64| if r == 1 { 14 } else { r };
    let mut ranks: Vec<i64> = cards.iter().map(|c| norm(c.rank)).collect();
    ranks.sort_unstable_by(|a, b| b.cmp(a));
    let mut counts: Vec<(i64, usize)> = Vec::new();
    for r in &ranks {
        if let Some(e) = counts.iter_mut().find(|(v, _)| v == r) {
            e.1 += 1;
        } else {
            counts.push((*r, 1));
        }
    }
    counts.sort_by(|a, b| b.1.cmp(&a.1).then(b.0.cmp(&a.0)));
    let flush = cards.iter().all(|c| c.suit == cards[0].suit);
    let mut uniq: Vec<i64> = ranks.clone();
    uniq.dedup();
    let mut straight_high = 0i64;
    if uniq.len() == 5 {
        if uniq[0] - uniq[4] == 4 {
            straight_high = uniq[0];
        } else if uniq == vec![14, 5, 4, 3, 2] {
            // A2345（轮子顺）：按 5 高，比任何真顺子都小。
            straight_high = 5;
        }
    }
    if flush && straight_high > 0 {
        return ("straight_flush", straight_high, vec![straight_high]);
    }
    if counts[0].1 == 4 {
        return ("four", counts[0].0, vec![counts[1].0]);
    }
    if counts[0].1 == 3 && counts[1].1 == 2 {
        return ("full_house", counts[0].0, vec![counts[1].0]);
    }
    if flush {
        return ("flush", ranks[0], ranks);
    }
    if straight_high > 0 {
        return ("straight", straight_high, vec![straight_high]);
    }
    if counts[0].1 == 3 {
        return ("three", counts[0].0, vec![counts[1].0, counts[2].0]);
    }
    if counts[0].1 == 2 && counts[1].1 == 2 {
        return ("two_pair", counts[0].0, vec![counts[1].0, counts[2].0]);
    }
    if counts[0].1 == 2 {
        let mut kick: Vec<i64> = counts[1..].iter().map(|c| c.0).collect();
        kick.sort_unstable_by(|a, b| b.cmp(a));
        return ("one_pair", counts[0].0, kick);
    }
    ("high", ranks[0], ranks)
}

/// 配置里的牌型表：把牌力原语翻成强弱分，并给出显示名。
fn rank_of(spec: &PokerSpec, eval: &str, high: i64) -> Option<(i64, String)> {
    let total = spec.ranks.len() as i64;
    spec.ranks.iter().enumerate().find_map(|(i, r)| {
        if r.eval != eval {
            return None;
        }
        match r.high {
            Some(h) if h != high => None,
            _ => Some((total - i as i64, r.name.clone())),
        }
    })
}

fn card_label(c: &Card) -> String {
    let sym = match c.suit.as_str() {
        "spade" => "♠",
        "heart" => "♥",
        "club" => "♣",
        "diamond" => "♦",
        _ => "",
    };
    let r = match c.rank {
        1 => "A".to_string(),
        11 => "J".to_string(),
        12 => "Q".to_string(),
        13 => "K".to_string(),
        n => n.to_string(),
    };
    format!("{r}{sym}")
}

fn card_json(c: &Card) -> Value {
    json!({
        "id": c.id,
        "suit": c.suit,
        "rank": c.rank,
        "label": card_label(c),
    })
}

/// 比大小的键：牌型强弱 → 主牌点（对子/三条/葫芦/四条的那组点）→ 踢脚。
/// 主牌点必须参与比较，否则 A-A-2-3-4 会被判输给 K-K-Q-J-9。
fn hand_key(strength: i64, high: i64, kick: &[i64]) -> Vec<i64> {
    let mut key = vec![strength, high];
    key.extend_from_slice(kick);
    key.resize(8, 0);
    key
}

/// 从 7 张（或更多）里挑最好的 5 张：返回强弱分、主牌点、踢脚、选中那五张、牌型名。
fn best_hand(spec: &PokerSpec, cards: &[Card]) -> (i64, i64, Vec<i64>, Vec<Card>, String) {
    let n = cards.len();
    let mut best: (i64, i64, Vec<i64>, Vec<Card>, String) =
        (0, 0, vec![0], Vec::new(), "高牌".into());
    let mut first = true;
    for a in 0..n {
        for b in (a + 1)..n {
            for c in (b + 1)..n {
                for d in (c + 1)..n {
                    for e in (d + 1)..n {
                        let five: Vec<Card> = [a, b, c, d, e].iter().map(|i| cards[*i].clone()).collect();
                        let (eval, high, kick) = eval5(&five);
                        let Some((strength, name)) = rank_of(spec, eval, high) else {
                            continue;
                        };
                        let better = first
                            || hand_key(strength, high, &kick)
                                > hand_key(best.0, best.1, &best.2);
                        if better {
                            best = (strength, high, kick, five, name);
                            first = false;
                        }
                    }
                }
            }
        }
    }
    best
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PokerOutcome {
    pub winners: Vec<u8>,
    pub hand: String,
    pub pot: i64,
    pub won: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Poker {
    pub cfg: V2Config,
    spec: PokerSpec,
    seats: usize,
    hands: Vec<Vec<Card>>,
    deck: Vec<Card>,
    community: Vec<Card>,
    stacks: Vec<i64>,
    bets: Vec<i64>,
    paid: Vec<i64>,
    folded: Vec<bool>,
    acted: Vec<bool>,
    pot: i64,
    street: usize,
    turn: u8,
    button: u8,
    stage: Stage,
    outcome: Option<PokerOutcome>,
    rng: u64,
}

impl Poker {
    pub fn new(cfg: &V2Config, seats: usize, seed: u64) -> Self {
        let spec = cfg.poker_spec().unwrap_or_default();
        let stack = spec.stack.max(spec.big_blind * 4);
        Self {
            cfg: cfg.clone(),
            seats,
            hands: vec![Vec::new(); seats],
            deck: Vec::new(),
            community: Vec::new(),
            stacks: vec![stack; seats],
            bets: vec![0; seats],
            paid: vec![0; seats],
            folded: vec![false; seats],
            acted: vec![false; seats],
            pot: 0,
            street: 0,
            turn: 0,
            button: 0,
            stage: Stage::Lobby,
            outcome: None,
            spec,
            rng: seed | 1,
        }
    }

    pub fn spec(&self) -> &PokerSpec {
        &self.spec
    }

    pub fn seats(&self) -> usize {
        self.seats
    }

    fn next_rand(&mut self) -> u64 {
        let mut x = self.rng;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.rng = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    pub fn stage(&self) -> Stage {
        self.stage
    }

    pub fn turn(&self) -> u8 {
        self.turn
    }

    /// 当前是第几条街（0 = 翻牌前）。
    pub fn street(&self) -> usize {
        self.street
    }

    pub fn pot(&self) -> i64 {
        self.pot
    }

    pub fn stack(&self, seat: u8) -> i64 {
        self.stacks[seat as usize]
    }

    pub fn bet(&self, seat: u8) -> i64 {
        self.bets[seat as usize]
    }

    pub fn folded(&self, seat: u8) -> bool {
        self.folded[seat as usize]
    }

    pub fn min_raise(&self) -> i64 {
        self.max_bet() + self.spec.big_blind
    }

    pub fn start(&mut self) -> Result<(), String> {
        // 牌堆完全来自配置：每张牌的 suit / rank 都在 `cards.pool` 里写好。
        let mut deck: Vec<Card> = self
            .cfg
            .cards
            .pool
            .iter()
            .filter_map(Card::from_value)
            .collect();
        if deck.len() < self.seats * self.spec.hole + 5 {
            return Err(format!("牌不够发：{} 张", deck.len()));
        }
        for i in (1..deck.len()).rev() {
            let j = (self.next_rand() % (i as u64 + 1)) as usize;
            deck.swap(i, j);
        }
        self.deck = deck;
        self.hands = vec![Vec::new(); self.seats];
        self.bets = vec![0; self.seats];
        self.paid = vec![0; self.seats];
        self.folded = vec![false; self.seats];
        self.acted = vec![false; self.seats];
        self.community.clear();
        self.pot = 0;
        self.street = 0;
        self.outcome = None;
        self.stage = Stage::Playing;
        for _ in 0..self.spec.hole {
            for s in 0..self.seats {
                if let Some(c) = self.deck.pop() {
                    self.hands[s].push(c);
                }
            }
        }
        // 小盲 = 庄家下家，大盲再下一个；翻牌前从大盲下家开始说话。
        let sb = (self.button as usize + 1) % self.seats;
        let bb = (sb + 1) % self.seats;
        let small = self.spec.small_blind;
        let big = self.spec.big_blind;
        self.post(sb as u8, small);
        self.post(bb as u8, big);
        self.turn = ((bb + 1) % self.seats) as u8;
        Ok(())
    }

    fn post(&mut self, seat: u8, amount: i64) {
        let pay = amount.min(self.stacks[seat as usize]);
        self.stacks[seat as usize] -= pay;
        self.bets[seat as usize] += pay;
        self.paid[seat as usize] += pay;
        self.pot += pay;
    }

    fn max_bet(&self) -> i64 {
        self.bets.iter().copied().max().unwrap_or(0)
    }

    pub fn to_call(&self, seat: u8) -> i64 {
        (self.max_bet() - self.bets[seat as usize]).max(0)
    }

    fn alive(&self) -> Vec<usize> {
        (0..self.seats).filter(|s| !self.folded[*s]).collect()
    }

    fn finish(&mut self) -> Result<(), String> {
        self.stage = Stage::Over;
        let alive = self.alive();
        let pot = self.pot;
        if alive.len() == 1 {
            let w = alive[0] as u8;
            self.stacks[w as usize] += pot;
            self.outcome = Some(PokerOutcome {
                winners: vec![w],
                hand: "其他人都弃牌了".into(),
                pot,
                won: pot,
            });
            return Ok(());
        }
        // 摊牌：按配置把所有街该发的公共牌补齐再比。
        let total: usize = self.spec.streets.iter().map(|s| s.community).sum();
        while self.community.len() < total.min(5) {
            if let Some(c) = self.deck.pop() {
                self.community.push(c);
            } else {
                break;
            }
        }
        let mut best: Option<(Vec<i64>, u8)> = None;
        let mut label = String::new();
        let mut winners: Vec<u8> = Vec::new();
        for s in &alive {
            let mut all = self.hands[*s].clone();
            all.extend(self.community.clone());
            let (strength, high, kick, five, name) = best_hand(&self.spec, &all);
            let key = hand_key(strength, high, &kick);
            let better = match &best {
                None => true,
                Some((bk, _)) => key > *bk,
            };
            if better {
                best = Some((key, *s as u8));
                let cards: Vec<String> = five.iter().map(card_label).collect();
                label = format!("{} {}", name, cards.join(" "));
                winners = vec![*s as u8];
            } else if best.as_ref().map(|b| &b.0) == Some(&key) {
                winners.push(*s as u8);
            }
        }
        let share = pot / winners.len() as i64;
        let rest = pot - share * winners.len() as i64;
        for (i, w) in winners.iter().enumerate() {
            self.stacks[*w as usize] += share + if i == 0 { rest } else { 0 };
        }
        self.outcome = Some(PokerOutcome {
            winners,
            hand: label,
            pot,
            won: share + rest,
        });
        Ok(())
    }

    fn round_done(&self) -> bool {
        let alive = self.alive();
        if alive.len() <= 1 {
            return true;
        }
        let max = self.max_bet();
        alive
            .iter()
            .all(|s| self.acted[*s] && (self.bets[*s] >= max || self.stacks[*s] == 0))
    }

    fn next_turn(&mut self) -> Result<(), String> {
        for step in 1..=self.seats {
            let s = (self.turn as usize + step) % self.seats;
            if !self.folded[s] {
                self.turn = s as u8;
                return Ok(());
            }
        }
        Err("桌上没人了".into())
    }

    fn advance_street(&mut self) -> Result<(), String> {
        if self.alive().len() <= 1 {
            return self.finish();
        }
        let next = self.street + 1;
        if next >= self.spec.streets.len() {
            return self.finish();
        }
        self.street = next;
        let n = self.spec.streets[next].community;
        for _ in 0..n {
            if let Some(c) = self.deck.pop() {
                self.community.push(c);
            }
        }
        self.bets = vec![0; self.seats];
        self.acted = vec![false; self.seats];
        // 翻牌后从庄家下家开始。
        self.turn = self.button;
        self.next_turn()?;
        Ok(())
    }

    fn settle_turn(&mut self) -> Result<(), String> {
        if self.alive().len() <= 1 {
            return self.finish();
        }
        if self.round_done() {
            return self.advance_street();
        }
        self.next_turn()
    }

    pub fn act(&mut self, seat: u8, act: &str, arg: i64) -> Result<(), String> {
        if self.stage != Stage::Playing {
            return Err("这局已经结束了".into());
        }
        if seat != self.turn {
            return Err("还没轮到你".into());
        }
        if self.folded[seat as usize] {
            return Err("你已经弃牌了".into());
        }
        let call = self.to_call(seat);
        match act {
            "fold" => {
                self.folded[seat as usize] = true;
                self.acted[seat as usize] = true;
            }
            "check" => {
                if call > 0 {
                    return Err(format!("要跟 {call}，不能过牌"));
                }
                self.acted[seat as usize] = true;
            }
            "call" => {
                let pay = call.min(self.stacks[seat as usize]);
                self.stacks[seat as usize] -= pay;
                self.bets[seat as usize] += pay;
                self.paid[seat as usize] += pay;
                self.pot += pay;
                self.acted[seat as usize] = true;
            }
            "raise" => {
                let to = arg.max(0);
                let max = self.max_bet();
                if to <= max {
                    return Err(format!("加注要到 {} 以上", max));
                }
                let need = to - self.bets[seat as usize];
                if need > self.stacks[seat as usize] {
                    return Err("筹码不够".into());
                }
                self.stacks[seat as usize] -= need;
                self.bets[seat as usize] += need;
                self.paid[seat as usize] += need;
                self.pot += need;
                self.acted[seat as usize] = true;
                // 别人得重新表态。
                for s in 0..self.seats {
                    if s != seat as usize && !self.folded[s] {
                        self.acted[s] = false;
                    }
                }
            }
            "allin" => {
                let all = self.stacks[seat as usize];
                if all <= 0 {
                    return Err("没有筹码了".into());
                }
                self.stacks[seat as usize] = 0;
                self.bets[seat as usize] += all;
                self.paid[seat as usize] += all;
                self.pot += all;
                self.acted[seat as usize] = true;
                for s in 0..self.seats {
                    if s != seat as usize && !self.folded[s] {
                        self.acted[s] = false;
                    }
                }
            }
            other => return Err(format!("不认识的动作 {other}")),
        }
        self.settle_turn()
    }

    pub fn auto_move(&self) -> Option<(String, i64)> {
        if self.stage != Stage::Playing {
            return None;
        }
        if self.to_call(self.turn) <= 0 {
            Some(("check".into(), 0))
        } else {
            Some(("call".into(), 0))
        }
    }

    /// 一帧牌桌视图。`kind` 跟配置的 `ui.kind` 走，界面按它挑渲染。
    pub fn view(&self, seat: u8) -> Value {
        let kind = self
            .cfg
            .ui
            .get("kind")
            .and_then(Value::as_str)
            .unwrap_or("poker");
        let mine: Vec<Value> = self
            .hands
            .get(seat as usize)
            .map(|h| h.iter().map(card_json).collect())
            .unwrap_or_default();
        let community: Vec<Value> = self.community.iter().map(card_json).collect();
        let seats: Vec<Value> = (0..self.seats)
            .map(|s| {
                json!({
                    "seat": s,
                    "stack": self.stacks[s],
                    "bet": self.bets[s],
                    "folded": self.folded[s],
                    "count": self.hands[s].len(),
                })
            })
            .collect();
        let over = self.outcome.as_ref().map(|o| {
            json!({
                "winners": o.winners,
                "hand": o.hand,
                "pot": o.pot,
                "won": o.won,
            })
        });
        json!({
            "kind": kind,
            "layout": self
                .cfg
                .ui
                .get("layout")
                .and_then(Value::as_str)
                .unwrap_or("ring"),
            "seat": seat,
            "turn": self.turn,
            "my_turn": seat == self.turn && self.stage == Stage::Playing,
            "round": self.street,
            "street": self.spec.streets.get(self.street).map(|s| s.id.clone()).unwrap_or_default(),
            "pot": self.pot,
            "to_call": self.to_call(seat),
            "min_raise": self.min_raise(),
            "hand": mine,
            "community": community,
            "seats": seats,
            "over": over,
        })
    }

    /// 结算：赢家、底池、每人投进去多少。
    pub fn result(&self) -> Option<(Vec<u8>, i64, Vec<i64>)> {
        let o = self.outcome.as_ref()?;
        Some((o.winners.clone(), o.pot, self.paid.clone()))
    }

    pub fn outcome_json(&self) -> Option<Value> {
        let o = self.outcome.as_ref()?;
        Some(json!({
            "kind": self.cfg.ui.get("kind").and_then(Value::as_str).unwrap_or("poker"),
            "winners": o.winners,
            "hand": o.hand,
            "pot": o.pot,
        }))
    }

    /// 每个座位这一局投进去多少（结算时扣分用）。
    pub fn contributed(&self) -> Vec<i64> {
        self.paid.clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn card(id: &str, suit: &str, rank: i64) -> Card {
        Card {
            id: id.into(),
            suit: suit.into(),
            rank,
            attrs: Default::default(),
        }
    }

    fn spec() -> PokerSpec {
        PokerSpec::default()
    }

    /// 比大小要带主牌点和踢脚，不然同级牌型永远算平。
    fn strength(cards: &[Card]) -> Vec<i64> {
        let (strength, high, kick, _, _) = best_hand(&spec(), cards);
        hand_key(strength, high, &kick)
    }

    #[test]
    fn ace_is_high_not_low() {
        let a_high = vec![
            card("A", "spade", 1),
            card("K", "heart", 13),
            card("7", "club", 7),
            card("3", "diamond", 3),
            card("2", "spade", 2),
        ];
        let k_high = vec![
            card("K", "heart", 13),
            card("Q", "spade", 12),
            card("J", "club", 11),
            card("9", "diamond", 9),
            card("8", "heart", 8),
        ];
        assert!(strength(&a_high) > strength(&k_high), "A 高的散牌要更大");
    }

    #[test]
    fn royal_flush_counts_as_straight_flush() {
        let hand = vec![
            card("10", "heart", 10),
            card("J", "heart", 11),
            card("Q", "heart", 12),
            card("K", "heart", 13),
            card("A", "heart", 1),
        ];
        let (_, _, _, _, name) = best_hand(&spec(), &hand);
        assert_eq!(name, "皇家同花顺");
    }

    #[test]
    fn wheel_is_five_high_and_loses_to_six_high() {
        let wheel = vec![
            card("A", "spade", 1),
            card("2", "heart", 2),
            card("3", "club", 3),
            card("4", "diamond", 4),
            card("5", "spade", 5),
        ];
        let six = vec![
            card("2", "spade", 2),
            card("3", "heart", 3),
            card("4", "club", 4),
            card("5", "diamond", 5),
            card("6", "spade", 6),
        ];
        assert!(strength(&six) > strength(&wheel), "23456 压过轮子顺");
    }

    #[test]
    fn same_shape_compares_main_rank() {
        // 一对：主牌点先比，A 对永远大过 K 对（踢脚再大也没用）。
        let aces = vec![
            card("A", "spade", 1),
            card("A", "heart", 1),
            card("2", "club", 2),
            card("3", "diamond", 3),
            card("4", "spade", 4),
        ];
        let kings = vec![
            card("K", "spade", 13),
            card("K", "heart", 13),
            card("Q", "club", 12),
            card("J", "diamond", 11),
            card("9", "spade", 9),
        ];
        assert!(strength(&aces) > strength(&kings), "A 对要压过 K 对");

        // 葫芦：三条的点先比，AAA22 大于 KKKAA。
        let a_full = vec![
            card("A", "spade", 1),
            card("A", "heart", 1),
            card("A", "club", 1),
            card("2", "diamond", 2),
            card("2", "spade", 2),
        ];
        let k_full = vec![
            card("K", "spade", 13),
            card("K", "heart", 13),
            card("K", "club", 13),
            card("A", "diamond", 1),
            card("A", "spade", 1),
        ];
        assert!(strength(&a_full) > strength(&k_full), "AAA22 要压过 KKKAA");

        // 四条：四条的点先比。
        let a_quads = vec![
            card("A", "spade", 1),
            card("A", "heart", 1),
            card("A", "club", 1),
            card("A", "diamond", 1),
            card("9", "spade", 9),
        ];
        let k_quads = vec![
            card("K", "spade", 13),
            card("K", "heart", 13),
            card("K", "club", 13),
            card("K", "diamond", 13),
            card("A", "spade", 1),
        ];
        assert!(strength(&a_quads) > strength(&k_quads), "A 四条要压过 K 四条");
    }

    #[test]
    fn rank_order_comes_from_config() {
        // 配置把"一对"排到"顺子"前面，引擎就按配置比。
        let mut s = spec();
        let pos = s.ranks.iter().position(|r| r.eval == "one_pair").unwrap();
        let one_pair = s.ranks.remove(pos);
        s.ranks.insert(0, one_pair);
        let pair = vec![
            card("A", "spade", 1),
            card("A", "heart", 1),
            card("7", "club", 7),
            card("3", "diamond", 3),
            card("2", "spade", 2),
        ];
        let straight = vec![
            card("5", "spade", 5),
            card("6", "heart", 6),
            card("7", "club", 7),
            card("8", "diamond", 8),
            card("9", "spade", 9),
        ];
        assert!(
            best_hand(&s, &pair).0 > best_hand(&s, &straight).0,
            "一对被配置提到最前，就该赢顺子"
        );
    }
}
