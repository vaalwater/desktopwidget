//! holdem 引擎：两张底牌 + 五张公共牌的比牌玩法（德州扑克）。
//!
//! 只做熟人桌够用的那一档：小盲/大盲、翻牌前到河牌四轮下注、弃牌、摊牌比大小。
//! 不做分池（有人 all-in 时按整池给最强的那手），也不做盲注升级。
//! 数字全部来自配置的 `holdem` 段。

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::schema_v2::V2Config;
use crate::table::{Card, Stage};

#[derive(Clone, Serialize, Deserialize)]
pub struct HoldemOutcome {
    pub winners: Vec<u8>,
    pub hand: String,
    pub pot: i64,
    pub won: i64,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Holdem {
    seats: usize,
    small_blind: i64,
    big_blind: i64,
    hands: Vec<Vec<Card>>,
    deck: Vec<Card>,
    community: Vec<Card>,
    stacks: Vec<i64>,
    bets: Vec<i64>,
    /// 这一局每个座位投进来多少（跨轮累计，结算扣分用）。
    paid: Vec<i64>,
    folded: Vec<bool>,
    acted: Vec<bool>,
    pot: i64,
    round: u8,
    turn: u8,
    button: u8,
    stage: Stage,
    outcome: Option<HoldemOutcome>,
    rng: u64,
}

fn rank_label(r: i64) -> &'static str {
    match r {
        1 => "A",
        11 => "J",
        12 => "Q",
        13 => "K",
        _ => "",
    }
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
    let _ = rank_label(c.rank);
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

/// 一手牌的强弱：先比类别，再比踢脚。返回可比较的分数。
fn score5(cards: &[Card]) -> (u8, Vec<i64>) {
    let mut ranks: Vec<i64> = cards.iter().map(|c| c.rank).collect();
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
    let mut straight_high = 0i64;
    let mut uniq: Vec<i64> = ranks.clone();
    uniq.dedup();
    if uniq.len() == 5 {
        if uniq[0] - uniq[4] == 4 {
            straight_high = uniq[0];
        } else if uniq[0] == 13 && uniq[1] == 4 {
            // A2345
            straight_high = 5;
        }
    }
    if flush && straight_high > 0 {
        return (8, vec![straight_high]);
    }
    if counts[0].1 == 4 {
        return (7, vec![counts[0].0, counts[1].0]);
    }
    if counts[0].1 == 3 && counts[1].1 == 2 {
        return (6, vec![counts[0].0, counts[1].0]);
    }
    if flush {
        return (5, ranks);
    }
    if straight_high > 0 {
        return (4, vec![straight_high]);
    }
    if counts[0].1 == 3 {
        return (3, vec![counts[0].0, counts[1].0, counts[2].0]);
    }
    if counts[0].1 == 2 && counts[1].1 == 2 {
        return (
            2,
            vec![counts[0].0, counts[1].0, counts[2].0],
        );
    }
    if counts[0].1 == 2 {
        let mut kick: Vec<i64> = counts[1..].iter().map(|c| c.0).collect();
        kick.sort_unstable_by(|a, b| b.cmp(a));
        return (1, vec![counts[0].0, kick[0], kick[1], kick[2]]);
    }
    (0, ranks)
}

fn category_name(score: u8) -> &'static str {
    match score {
        8 => "同花顺",
        7 => "四条",
        6 => "葫芦",
        5 => "同花",
        4 => "顺子",
        3 => "三条",
        2 => "两对",
        1 => "一对",
        _ => "高牌",
    }
}

/// 从 7 张里挑最好的 5 张。
pub fn best_hand(cards: &[Card]) -> (u8, Vec<i64>, Vec<Card>) {
    let n = cards.len();
    let mut best: (u8, Vec<i64>, Vec<Card>) = (0, vec![0], Vec::new());
    for a in 0..n {
        for b in (a + 1)..n {
            for c in (b + 1)..n {
                for d in (c + 1)..n {
                    for e in (d + 1)..n {
                        let idx = [a, b, c, d, e];
                        let five: Vec<Card> = idx.iter().map(|i| cards[*i].clone()).collect();
                        let (cat, kick) = score5(&five);
                        let better = cat > best.0
                            || (cat == best.0 && {
                                let mut lhs = kick.clone();
                                let mut rhs = best.1.clone();
                                lhs.resize(5, 0);
                                rhs.resize(5, 0);
                                lhs > rhs
                            });
                        if better {
                            best = (cat, kick, five);
                        }
                    }
                }
            }
        }
    }
    best
}

impl Holdem {
    pub fn new(cfg: &V2Config, seats: usize, seed: u64) -> Self {
        let spec = cfg.holdem_spec();
        let stack = spec.stack.max(spec.big_blind * 4).max(20);
        Self {
            seats,
            small_blind: spec.small_blind.max(1),
            big_blind: spec.big_blind.max(spec.small_blind.max(1)),
            hands: vec![Vec::new(); seats],
            deck: Vec::new(),
            community: Vec::new(),
            stacks: vec![stack; seats],
            bets: vec![0; seats],
            paid: vec![0; seats],
            folded: vec![false; seats],
            acted: vec![false; seats],
            pot: 0,
            round: 0,
            turn: 0,
            button: 0,
            stage: Stage::Lobby,
            outcome: None,
            rng: seed | 1,
        }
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

    pub fn start(&mut self) -> Result<(), String> {
        let mut deck: Vec<Card> = Vec::new();
        for s in ["spade", "heart", "club", "diamond"] {
            for r in 1..=13i64 {
                let sym = &s[..1];
                deck.push(Card {
                    id: format!("{}{}", r, sym.to_uppercase()),
                    suit: s.to_string(),
                    rank: r,
                    attrs: Default::default(),
                });
            }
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
        self.round = 0;
        self.outcome = None;
        self.stage = Stage::Playing;
        for _ in 0..2 {
            for s in 0..self.seats {
                if let Some(c) = self.deck.pop() {
                    self.hands[s].push(c);
                }
            }
        }
        // 小盲 = 庄家下家，大盲再下一个；翻牌前从大盲下家开始说话。
        let sb = (self.button as usize + 1) % self.seats;
        let bb = (sb + 1) % self.seats;
        self.post(sb as u8, self.small_blind);
        self.post(bb as u8, self.big_blind);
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
            self.outcome = Some(HoldemOutcome {
                winners: vec![w],
                hand: "其他人都弃牌了".into(),
                pot,
                won: pot,
            });
            return Ok(());
        }
        // 摊牌：补满五张公共牌再比。
        while self.community.len() < 5 {
            if let Some(c) = self.deck.pop() {
                self.community.push(c);
            } else {
                break;
            }
        }
        let mut best: (u8, Vec<i64>, u8) = (0, vec![0], alive[0] as u8);
        let mut label = String::new();
        let mut winners: Vec<u8> = Vec::new();
        for s in &alive {
            let mut all = self.hands[*s].clone();
            all.extend(self.community.clone());
            let (cat, kick, five) = best_hand(&all);
            let better = cat > best.0
                || (cat == best.0 && {
                    let mut lhs = kick.clone();
                    let mut rhs = best.1.clone();
                    lhs.resize(5, 0);
                    rhs.resize(5, 0);
                    lhs > rhs
                });
            if better {
                best = (cat, kick, *s as u8);
                let cards: Vec<String> = five.iter().map(card_label).collect();
                label = format!("{} {}", category_name(cat), cards.join(" "));
                winners = vec![*s as u8];
            } else if cat == best.0 && kick == best.1 {
                winners.push(*s as u8);
            }
        }
        let share = pot / winners.len() as i64;
        let rest = pot - share * winners.len() as i64;
        for (i, w) in winners.iter().enumerate() {
            self.stacks[*w as usize] += share + if i == 0 { rest } else { 0 };
        }
        self.outcome = Some(HoldemOutcome {
            winners,
            hand: label,
            pot,
            won: share + rest,
        });
        Ok(())
    }

    fn round_done(&self) -> bool {
        let alive: Vec<usize> = self.alive();
        if alive.len() <= 1 {
            return true;
        }
        let max = self.max_bet();
        alive.iter().all(|s| {
            self.acted[*s] && (self.bets[*s] >= max || self.stacks[*s] == 0)
        })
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

    fn advance_round(&mut self) -> Result<(), String> {
        if self.alive().len() <= 1 {
            return self.finish();
        }
        if self.round >= 3 {
            return self.finish();
        }
        self.round += 1;
        // 翻牌 3 张、转牌 1 张、河牌 1 张。
        let n = if self.round == 1 { 3 } else { 1 };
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
            return self.advance_round();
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
                if call <= 0 {
                    self.acted[seat as usize] = true;
                } else {
                    let pay = call.min(self.stacks[seat as usize]);
                    self.stacks[seat as usize] -= pay;
                    self.bets[seat as usize] += pay;
                    self.paid[seat as usize] += pay;
                    self.pot += pay;
                    self.acted[seat as usize] = true;
                }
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
            }
            other => return Err(format!("不认识的动作 {other}")),
        }
        self.settle_turn()
    }

    pub fn auto_move(&self) -> Option<(String, i64)> {
        if self.stage != Stage::Playing {
            return None;
        }
        let call = self.to_call(self.turn);
        if call <= 0 {
            Some(("check".into(), 0))
        } else {
            Some(("call".into(), 0))
        }
    }

    pub fn view(&self, seat: u8) -> Value {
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
            "kind": "holdem",
            "seat": seat,
            "turn": self.turn,
            "my_turn": seat == self.turn && self.stage == Stage::Playing,
            "round": self.round,
            "pot": self.pot,
            "to_call": self.to_call(seat),
            "min_raise": self.max_bet() + self.big_blind,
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
            "kind": "holdem",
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
