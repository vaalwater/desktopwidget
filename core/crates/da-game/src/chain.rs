//! chain 引擎：四条花色链、从 7 起双向接牌、接不上就憋一手的那一类（憋七）。
//!
//! 和 trick / shedding 的区别：这里没有"牌型比大小"，也没有跟色跟数，
//! 只有一件事——这张牌能不能接到某条链的头上。规则全从配置的 `chain` 段读。

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::schema_v2::V2Config;
use crate::table::{Card, Stage};

/// 一条链：已经连到 [low, high]，started 之前谁都接不上。
#[derive(Clone, Serialize, Deserialize)]
struct Slot {
    low: i64,
    high: i64,
    started: bool,
    played: Vec<i64>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct ChainOutcome {
    pub remaining: Vec<i64>,
    pub winners: Vec<u8>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Chain {
    seats: usize,
    suits: Vec<String>,
    start: i64,
    per_card: i64,
    hand_size: usize,
    hands: Vec<Vec<Card>>,
    /// 没发完的那摞：接不上时先从这里摸一张，摸空了才允许憋。
    #[serde(default)]
    pile: Vec<Card>,
    chains: Vec<Slot>,
    turn: u8,
    passes: u32,
    stage: Stage,
    outcome: Option<ChainOutcome>,
    rng: u64,
}

fn suit_label(s: &str) -> &'static str {
    match s {
        "spade" => "黑桃",
        "heart" => "红桃",
        "club" => "梅花",
        "diamond" => "方块",
        _ => "?",
    }
}

fn suit_symbol(s: &str) -> &'static str {
    match s {
        "spade" => "♠",
        "heart" => "♥",
        "club" => "♣",
        "diamond" => "♦",
        _ => "?",
    }
}

fn rank_label(r: i64) -> String {
    match r {
        1 => "A".into(),
        11 => "J".into(),
        12 => "Q".into(),
        13 => "K".into(),
        n => n.to_string(),
    }
}

fn card_json(c: &Card) -> Value {
    json!({
        "id": c.id,
        "suit": c.suit,
        "rank": c.rank,
        "label": rank_label(c.rank),
        "sym": suit_symbol(&c.suit),
    })
}

impl Chain {
    pub fn new(cfg: &V2Config, seats: usize, seed: u64) -> Self {
        let spec = cfg.chain_spec();
        let suits = spec.suits.clone();
        let start = spec.start;
        let slots = suits
            .iter()
            .map(|_| Slot {
                low: start,
                high: start,
                started: false,
                played: Vec::new(),
            })
            .collect();
        Self {
            seats,
            suits,
            start,
            per_card: spec.points.max(1),
            hand_size: spec.hand.max(1) as usize,
            hands: vec![Vec::new(); seats],
            pile: Vec::new(),
            chains: slots,
            turn: 0,
            passes: 0,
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

    pub fn seats(&self) -> usize {
        self.seats
    }

    pub fn stage(&self) -> Stage {
        self.stage
    }

    pub fn turn(&self) -> u8 {
        self.turn
    }

    pub fn start(&mut self) -> Result<(), String> {
        let mut deck: Vec<Card> = Vec::new();
        for s in &self.suits {
            for r in 1..=13i64 {
                deck.push(Card {
                    id: format!("{}-{}", s, r),
                    suit: s.clone(),
                    rank: r,
                    attrs: Default::default(),
                });
            }
        }
        if deck.is_empty() {
            return Err("配置里没有花色".into());
        }
        for i in (1..deck.len()).rev() {
            let j = (self.next_rand() % (i as u64 + 1)) as usize;
            deck.swap(i, j);
        }
        // 人数少的时候整副平分：4 人及以下每人 13 张，人多就按人头平分，余下的进牌堆。
        let total = self.suits.len() as usize * 13;
        self.hand_size = if self.seats <= 4 {
            (total / self.seats).min(13)
        } else {
            total / self.seats
        };
        self.hands = vec![Vec::new(); self.seats];
        // 只发每人一小把，剩下的压在桌上：整副发完的话四门链总会一路接到底，
        // 谁都不用憋，剩牌永远为零，这游戏就没输赢了。
        let mut it = deck.into_iter();
        for _ in 0..self.hand_size {
            for s in 0..self.seats {
                if let Some(c) = it.next() {
                    self.hands[s].push(c);
                }
            }
        }
        // 剩下的那摞留在桌上当牌堆，接不上就来摸。
        let mut rest: Vec<Card> = it.collect();
        // 手里一张 7 都没有就开不了链：把黑桃 7 换给先手。
        if !self
            .hands
            .iter()
            .flatten()
            .any(|c| c.rank == self.start)
        {
            if let Some(pos) = rest
                .iter()
                .position(|c| c.suit == "spade" && c.rank == self.start)
            {
                let seven = rest.remove(pos);
                if !self.hands[0].is_empty() {
                    // 换出来的那张回牌堆，别凭空少一张。
                    let old = std::mem::replace(&mut self.hands[0][0], seven);
                    rest.push(old);
                } else {
                    self.hands[0].push(seven);
                }
            }
        }
        self.pile = rest;
        for h in self.hands.iter_mut() {
            h.sort_by_key(|c| (c.suit.clone(), c.rank));
        }
        self.chains = self
            .suits
            .iter()
            .map(|_| Slot {
                low: self.start,
                high: self.start,
                started: false,
                played: Vec::new(),
            })
            .collect();
        // 先手给拿着黑桃 7 的人，没有就顺延到 0。
        self.turn = self
            .hands
            .iter()
            .position(|h| h.iter().any(|c| c.suit == "spade" && c.rank == self.start))
            .unwrap_or(0) as u8;
        self.passes = 0;
        self.outcome = None;
        self.stage = Stage::Playing;
        Ok(())
    }

    fn suit_index(&self, suit: &str) -> Option<usize> {
        self.suits.iter().position(|s| s == suit)
    }

    fn legal_rank(&self, suit: &str, rank: i64) -> bool {
        let Some(i) = self.suit_index(suit) else {
            return false;
        };
        let slot = &self.chains[i];
        if !slot.started {
            return rank == self.start;
        }
        rank == slot.low - 1 || rank == slot.high + 1
    }

    pub fn legal_ids(&self, seat: u8) -> Vec<String> {
        let Some(h) = self.hands.get(seat as usize) else {
            return Vec::new();
        };
        h.iter()
            .filter(|c| self.legal_rank(&c.suit, c.rank))
            .map(|c| c.id.clone())
            .collect()
    }

    fn advance(&mut self) {
        for step in 1..=self.seats {
            let s = (self.turn as usize + step) % self.seats;
            if !self.hands[s].is_empty() {
                self.turn = s as u8;
                return;
            }
        }
    }

    fn finish(&mut self) {
        self.stage = Stage::Over;
        let remaining: Vec<i64> = self.hands.iter().map(|h| h.len() as i64).collect();
        let min = remaining.iter().copied().min().unwrap_or(0);
        let winners: Vec<u8> = remaining
            .iter()
            .enumerate()
            .filter(|(_, r)| **r == min)
            .map(|(i, _)| i as u8)
            .collect();
        self.outcome = Some(ChainOutcome { remaining, winners });
    }

    /// 出一张牌。合不合法由这里判，驳回原话给上层当提示。
    pub fn play(&mut self, seat: u8, card_id: &str) -> Result<(), String> {
        if self.stage != Stage::Playing {
            return Err("这局已经结束了".into());
        }
        if seat != self.turn {
            return Err("还没轮到你".into());
        }
        let idx = self
            .hands
            .get(seat as usize)
            .and_then(|h| h.iter().position(|c| c.id == card_id))
            .ok_or_else(|| "手里没有这张牌".to_string())?;
        let card = self.hands[seat as usize][idx].clone();
        if !self.legal_rank(&card.suit, card.rank) {
            return Err(format!("{} {} 接不上", suit_label(&card.suit), rank_label(card.rank)));
        }
        let si = self.suit_index(&card.suit).expect("刚判过");
        self.hands[seat as usize].remove(idx);
        let slot = &mut self.chains[si];
        if !slot.started {
            slot.started = true;
            slot.low = card.rank;
            slot.high = card.rank;
        } else if card.rank < slot.low {
            slot.low = card.rank;
        } else {
            slot.high = card.rank;
        }
        slot.played.push(card.rank);
        self.passes = 0;
        self.advance();
        // 谁先把牌出完谁就赢：剩下的按手里几张付账。
        if self.hands[seat as usize].is_empty() {
            self.finish();
        }
        Ok(())
    }

    /// 憋一手：手里接不上就过，四个人连着过完这局就散。
    pub fn pass(&mut self, seat: u8) -> Result<(), String> {
        if self.stage != Stage::Playing {
            return Err("这局已经结束了".into());
        }
        if seat != self.turn {
            return Err("还没轮到你".into());
        }
        if !self.legal_ids(seat).is_empty() {
            return Err("手里还有能接的牌".into());
        }
        if !self.pile.is_empty() {
            return Err("牌堆还有牌，先摸一张".into());
        }
        self.passes += 1;
        if self.passes as usize >= self.seats {
            self.finish();
            return Ok(());
        }
        self.advance();
        Ok(())
    }

    /// 摸一张：接不上时从牌堆补一张。摸到能接的就轮到自己继续出，
    /// 摸完还是接不上就自动交给下一家。
    pub fn draw(&mut self, seat: u8) -> Result<(), String> {
        if self.stage != Stage::Playing {
            return Err("这局已经结束了".into());
        }
        if seat != self.turn {
            return Err("还没轮到你".into());
        }
        if !self.legal_ids(seat).is_empty() {
            return Err("手里还有能接的牌，不用摸".into());
        }
        if self.pile.is_empty() {
            return Err("牌堆空了，只能憋一手".into());
        }
        let card = self.pile.remove(0);
        let hand = &mut self.hands[seat as usize];
        hand.push(card);
        hand.sort_by_key(|c| (c.suit.clone(), c.rank));
        self.passes = 0;
        if self.legal_ids(seat).is_empty() {
            self.advance();
        }
        Ok(())
    }

    /// 牌堆还剩几张，给界面显示。
    pub fn pile_len(&self) -> usize {
        self.pile.len()
    }

    pub fn auto_move(&self) -> Option<(String, Value)> {
        if self.stage != Stage::Playing {
            return None;
        }
        let seat = self.turn;
        if let Some(id) = self.legal_ids(seat).first() {
            return Some(("play".into(), json!({"card": id})));
        }
        if !self.pile.is_empty() {
            return Some(("draw".into(), Value::Null));
        }
        Some(("pass".into(), Value::Null))
    }

    pub fn view(&self, seat: u8) -> Value {
        let hand: Vec<Value> = self
            .hands
            .get(seat as usize)
            .map(|h| h.iter().map(card_json).collect())
            .unwrap_or_default();
        let others: Vec<Value> = (0..self.seats)
            .filter(|s| *s != seat as usize)
            .map(|s| json!({"seat": s, "count": self.hands[s].len()}))
            .collect();
        let chains: Vec<Value> = self
            .suits
            .iter()
            .enumerate()
            .map(|(i, s)| {
                let slot = &self.chains[i];
                json!({
                    "suit": s,
                    "label": suit_label(s),
                    "sym": suit_symbol(s),
                    "started": slot.started,
                    "low": if slot.started { json!(slot.low) } else { Value::Null },
                    "high": if slot.started { json!(slot.high) } else { Value::Null },
                    "cards": slot.played,
                    // 一门从 A 接到底，这条通道就算走完了，界面可以收起来。
                    "done": slot.played.len() >= 13,
                })
            })
            .collect();
        let over = self.outcome.as_ref().map(|o| {
            json!({
                "remaining": o.remaining,
                "winners": o.winners,
            })
        });
        json!({
            "kind": "chain",
            "seat": seat,
            "turn": self.turn,
            "my_turn": seat == self.turn && self.stage == Stage::Playing,
            "start": self.start,
            "per_card": self.per_card,
            "hand": hand,
            "legal": if seat == self.turn { self.legal_ids(seat) } else { Vec::new() },
            "chains": chains,
            "others": others,
            "passes": self.passes,
            "pile": self.pile.len(),
            "can_draw": self.pile_len() > 0 && self.stage == Stage::Playing,
            "over": over,
        })
    }

    /// 结算要用的三条：每人剩几张、赢家、每张算几分。
    pub fn result(&self) -> Option<(Vec<i64>, Vec<u8>, i64)> {
        let o = self.outcome.as_ref()?;
        Some((o.remaining.clone(), o.winners.clone(), self.per_card))
    }

    pub fn outcome_json(&self) -> Option<Value> {
        let o = self.outcome.as_ref()?;
        Some(json!({
            "kind": "chain",
            "winners": o.winners,
            "remaining": o.remaining,
        }))
    }
}
