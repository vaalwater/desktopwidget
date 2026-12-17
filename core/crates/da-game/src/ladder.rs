//! 接龙类（ladder）：每门花色一条链，从起始点数往两头接，接不上先摸牌、牌堆空了才过手。
//!
//! 这里只认机制，不认玩法：几门花色、叫什么、从哪个点数起、每人最多几张、
//! 哪张牌必须发给谁、每张剩牌算几分，全在配置的 `ladder` 段里：
//!
//! ```json
//! "ladder": {
//!   "suits": [{"id":"spade","label":"黑桃","sym":"♠"}, ...],
//!   "ranks": 13, "start": 7,
//!   "deal": {"mode":"split","max":13},
//!   "seed": {"suit":"spade","rank":7,"to":"leader"},
//!   "points": 1, "settle": "per_card_plus_stake"
//! }
//! ```
//!
//! `seed` 是"开局发牌约束"：如果发完牌没人拿到这张牌，就把它换给指定座位，
//! 保证第一手一定能开链；换下来的牌回牌堆，整副牌不会凭空少一张。

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::schema_v2::V2Config;
use crate::table::{Card, Stage};

/// 接龙支持的结算公式：都是"输家按手里剩牌付，赢家收池"。
pub const LADDER_SETTLES: [&str; 4] = [
    "per_card",             // 剩牌数 × 每张分
    "per_card_plus_stake",  // 剩牌数 × 每张分 + 每局底分
    "per_card_times_stake", // 剩牌数 × 每张分 × 每局底分
    "stake",                // 每个输家只付一份每局底分
];

/// 一门花色：显示用的名字和符号也来自配置，引擎不认识具体花色。
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SuitDef {
    pub id: String,
    pub label: String,
    pub sym: String,
}

/// 开局发牌约束：这张牌必须落到某家手里，保证第一手打得出去。
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SeedRule {
    pub suit: String,
    pub rank: i64,
    /// 换给谁：目前只有 `leader`（先手）。
    pub to: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LadderSpec {
    pub suits: Vec<SuitDef>,
    /// 每门点数上限（1..=ranks）。
    pub ranks: i64,
    /// 起始点数，链从它往两头接。
    pub start: i64,
    /// 每人最多几张：人多就按人头平分，剩下的进牌堆。
    pub deal_max: usize,
    pub seed: Option<SeedRule>,
    /// 结算时每张剩牌算几分。
    pub points: i64,
    /// 牌堆空了还没牌可接，被憋一手罚几分。
    pub blocked_cost: i64,
    pub settle: String,
}

impl Default for LadderSpec {
    fn default() -> Self {
        Self {
            suits: vec![
                SuitDef { id: "spade".into(), label: "黑桃".into(), sym: "♠".into() },
                SuitDef { id: "heart".into(), label: "红桃".into(), sym: "♥".into() },
                SuitDef { id: "club".into(), label: "梅花".into(), sym: "♣".into() },
                SuitDef { id: "diamond".into(), label: "方块".into(), sym: "♦".into() },
            ],
            ranks: 13,
            start: 7,
            deal_max: 13,
            seed: None,
            points: 1,
            blocked_cost: 1,
            settle: "per_card_plus_stake".into(),
        }
    }
}

impl V2Config {
    /// 有 `ladder` 段就是接龙类玩法。
    pub fn ladder_spec(&self) -> Option<LadderSpec> {
        let v = self.extra.get("ladder")?;
        let num = |k: &str, d: i64| v.get(k).and_then(Value::as_i64).unwrap_or(d);
        let suits = v
            .get("suits")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|s| {
                        if let Some(id) = s.as_str() {
                            // 老写法：只给花色 id，名字符号按内置表补。
                            let (label, sym) = builtin_suit(id);
                            return Some(SuitDef {
                                id: id.to_string(),
                                label: label.to_string(),
                                sym: sym.to_string(),
                            });
                        }
                        Some(SuitDef {
                            id: s.get("id")?.as_str()?.to_string(),
                            label: s
                                .get("label")
                                .and_then(Value::as_str)
                                .unwrap_or_default()
                                .to_string(),
                            sym: s
                                .get("sym")
                                .and_then(Value::as_str)
                                .unwrap_or_default()
                                .to_string(),
                        })
                    })
                    .collect::<Vec<_>>()
            })
            .filter(|a| !a.is_empty())
            .unwrap_or_else(|| LadderSpec::default().suits);
        let seed = v.get("seed").and_then(|s| {
            Some(SeedRule {
                suit: s.get("suit")?.as_str()?.to_string(),
                rank: s.get("rank").and_then(Value::as_i64).unwrap_or(0),
                to: s
                    .get("to")
                    .and_then(Value::as_str)
                    .unwrap_or("leader")
                    .to_string(),
            })
        });
        let deal_max = v
            .get("deal")
            .and_then(|d| d.get("max"))
            .and_then(Value::as_i64)
            .or_else(|| v.get("deal_max").and_then(Value::as_i64))
            .unwrap_or(13);
        // points 可以写成一个数（每张剩牌几分），也可以写成对象把憋牌罚款一起写。
        let points_obj = v.get("points").filter(|p| p.is_object());
        let points = match points_obj {
            Some(o) => o.get("per_card").and_then(Value::as_i64).unwrap_or(1),
            None => num("points", 1),
        };
        let blocked_cost = points_obj
            .and_then(|o| o.get("blocked").and_then(Value::as_i64))
            .or_else(|| v.get("blocked").and_then(Value::as_i64))
            .unwrap_or(1);
        Some(LadderSpec {
            suits,
            ranks: num("ranks", 13).clamp(2, 13),
            start: num("start", 7).clamp(1, 13),
            deal_max: deal_max.clamp(1, 30) as usize,
            seed,
            points: points.max(1),
            blocked_cost: blocked_cost.max(0),
            settle: v
                .get("settle")
                .and_then(Value::as_str)
                .unwrap_or("per_card_plus_stake")
                .to_string(),
        })
    }
}

/// 老配置只写花色 id 时的补名表；新配置直接给 label/sym。
fn builtin_suit(id: &str) -> (&'static str, &'static str) {
    match id {
        "spade" => ("黑桃", "♠"),
        "heart" => ("红桃", "♥"),
        "club" => ("梅花", "♣"),
        "diamond" => ("方块", "♦"),
        _ => ("?", "?"),
    }
}

/// 一条链：已经连到 [low, high]，started 之前谁都接不上。
#[derive(Clone, Serialize, Deserialize)]
struct Slot {
    low: i64,
    high: i64,
    started: bool,
    played: Vec<i64>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct LadderOutcome {
    pub remaining: Vec<i64>,
    pub winners: Vec<u8>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Ladder {
    spec: LadderSpec,
    seats: usize,
    hands: Vec<Vec<Card>>,
    /// 没发完的那摞：接不上时先从这里摸一张，摸空了才允许过手。
    #[serde(default)]
    pile: Vec<Card>,
    chains: Vec<Slot>,
    turn: u8,
    passes: u32,
    /// 每家被憋了几手（牌堆空了还没牌可接），结算时按配置罚款。
    #[serde(default)]
    blocked: Vec<i64>,
    stage: Stage,
    outcome: Option<LadderOutcome>,
    rng: u64,
    /// 界面按这两个挑渲染，跟玩法名无关。
    #[serde(default)]
    ui_kind: Option<String>,
    #[serde(default)]
    ui_layout: Option<String>,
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

fn card_json(c: &Card, suits: &[SuitDef]) -> Value {
    let def = suits.iter().find(|s| s.id == c.suit);
    json!({
        "id": c.id,
        "suit": c.suit,
        "rank": c.rank,
        "label": rank_label(c.rank),
        "sym": def.map(|d| d.sym.clone()).unwrap_or_default(),
    })
}

impl Ladder {
    pub fn new(cfg: &V2Config, seats: usize, seed: u64) -> Self {
        let spec = cfg.ladder_spec().unwrap_or_default();
        let slots = spec
            .suits
            .iter()
            .map(|_| Slot {
                low: spec.start,
                high: spec.start,
                started: false,
                played: Vec::new(),
            })
            .collect();
        Self {
            seats,
            hands: vec![Vec::new(); seats],
            pile: Vec::new(),
            chains: slots,
            turn: 0,
            passes: 0,
            blocked: vec![0; seats],
            stage: Stage::Lobby,
            outcome: None,
            spec,
            rng: seed | 1,
            ui_kind: cfg
                .ui
                .get("kind")
                .and_then(Value::as_str)
                .map(str::to_string),
            ui_layout: cfg
                .ui
                .get("layout")
                .and_then(Value::as_str)
                .map(str::to_string),
        }
    }

    pub fn spec(&self) -> &LadderSpec {
        &self.spec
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
        for s in &self.spec.suits {
            for r in 1..=self.spec.ranks {
                deck.push(Card {
                    id: format!("{}-{}", s.id, r),
                    suit: s.id.clone(),
                    rank: r,
                    attrs: Default::default(),
                });
            }
        }
        if deck.is_empty() {
            return Err("配置里没有花色".into());
        }
        let total = deck.len();
        for i in (1..deck.len()).rev() {
            let j = (self.next_rand() % (i as u64 + 1)) as usize;
            deck.swap(i, j);
        }
        // 按人头平分，每人不超过 deal.max：整副发完的话四门链总会一路接到底，
        // 谁都不用憋，剩牌永远为零，这游戏就没输赢了，所以留一摞在桌上。
        let per = (total / self.seats).min(self.spec.deal_max);
        self.hands = vec![Vec::new(); self.seats];
        let mut it = deck.into_iter();
        for _ in 0..per {
            for s in 0..self.seats {
                if let Some(c) = it.next() {
                    self.hands[s].push(c);
                }
            }
        }
        let mut rest: Vec<Card> = it.collect();

        // 开局发牌约束：没人拿到起始牌就把它换给先手，换下来的回牌堆。
        if let Some(seed) = self.spec.seed.clone() {
            let held = self
                .hands
                .iter()
                .flatten()
                .any(|c| c.suit == seed.suit && c.rank == seed.rank);
            if !held {
                let from_pile = rest
                    .iter()
                    .position(|c| c.suit == seed.suit && c.rank == seed.rank);
                if let Some(pos) = from_pile {
                    let tile = rest.remove(pos);
                    if self.hands[0].is_empty() {
                        self.hands[0].push(tile);
                    } else {
                        let old = std::mem::replace(&mut self.hands[0][0], tile);
                        rest.push(old);
                    }
                } else {
                    // 牌在别人手里：和先手换一张，别把牌弄丢。
                    let holder = self
                        .hands
                        .iter()
                        .position(|h| h.iter().any(|c| c.suit == seed.suit && c.rank == seed.rank));
                    if let Some(h) = holder {
                        let pos = self.hands[h]
                            .iter()
                            .position(|c| c.suit == seed.suit && c.rank == seed.rank)
                            .expect("刚查过");
                        let tile = self.hands[h].remove(pos);
                        if self.hands[0].is_empty() {
                            self.hands[0].push(tile);
                        } else {
                            let old = std::mem::replace(&mut self.hands[0][0], tile);
                            self.hands[h].push(old);
                        }
                    }
                }
            }
        }

        self.pile = rest;
        for h in self.hands.iter_mut() {
            h.sort_by_key(|c| (c.suit.clone(), c.rank));
        }
        self.chains = self
            .spec
            .suits
            .iter()
            .map(|_| Slot {
                low: self.spec.start,
                high: self.spec.start,
                started: false,
                played: Vec::new(),
            })
            .collect();
        // 先手给拿着起始牌的人，没有就顺延到 0。
        self.turn = self
            .spec
            .seed
            .as_ref()
            .and_then(|seed| {
                self.hands
                    .iter()
                    .position(|h| h.iter().any(|c| c.suit == seed.suit && c.rank == seed.rank))
            })
            .unwrap_or(0) as u8;
        self.passes = 0;
        self.blocked = vec![0; self.seats];
        self.outcome = None;
        self.stage = Stage::Playing;
        Ok(())
    }

    fn suit_index(&self, suit: &str) -> Option<usize> {
        self.spec.suits.iter().position(|s| s.id == suit)
    }

    fn legal_rank(&self, suit: &str, rank: i64) -> bool {
        let Some(i) = self.suit_index(suit) else {
            return false;
        };
        let slot = &self.chains[i];
        if !slot.started {
            return rank == self.spec.start;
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
        self.outcome = Some(LadderOutcome { remaining, winners });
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
            let label = self
                .spec
                .suits
                .iter()
                .find(|s| s.id == card.suit)
                .map(|s| s.label.clone())
                .unwrap_or_default();
            return Err(format!("{label} {} 接不上", rank_label(card.rank)));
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

    /// 过手：手里接不上、牌堆又空了才允许过，连着过完一圈这局就散。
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
        if let Some(b) = self.blocked.get_mut(seat as usize) {
            *b += 1;
        }
        if self.passes as usize >= self.seats {
            self.finish();
            return Ok(());
        }
        self.advance();
        Ok(())
    }

    /// 摸一张：接不上时从牌堆补一张，摸完就轮到下一家。
    /// 摸到的牌就算能接，也得等下一圈才轮到自己出。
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
            return Err("牌堆空了，只能过手".into());
        }
        let card = self.pile.remove(0);
        let hand = &mut self.hands[seat as usize];
        hand.push(card);
        hand.sort_by_key(|c| (c.suit.clone(), c.rank));
        self.passes = 0;
        self.advance();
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
            .map(|h| h.iter().map(|c| card_json(c, &self.spec.suits)).collect())
            .unwrap_or_default();
        let others: Vec<Value> = (0..self.seats)
            .filter(|s| *s != seat as usize)
            .map(|s| json!({"seat": s, "count": self.hands[s].len()}))
            .collect();
        let chains: Vec<Value> = self
            .spec
            .suits
            .iter()
            .enumerate()
            .map(|(i, s)| {
                let slot = &self.chains[i];
                json!({
                    "suit": s.id,
                    "label": s.label,
                    "sym": s.sym,
                    "started": slot.started,
                    "low": if slot.started { json!(slot.low) } else { Value::Null },
                    "high": if slot.started { json!(slot.high) } else { Value::Null },
                    "cards": slot.played,
                    // 一门从头接到底，这条通道就算走完了，界面可以收起来。
                    "done": slot.played.len() as i64 >= self.spec.ranks,
                })
            })
            .collect();
        let over = self.outcome.as_ref().map(|o| {
            json!({
                "remaining": o.remaining,
                "winners": o.winners,
                "blocked": self.blocked,
            })
        });
        // kind 跟配置的 ui.kind 走，界面按它挑渲染。
        let kind = self.ui_kind.clone().unwrap_or_else(|| "ladder".into());
        json!({
            "kind": kind,
            "layout": self.ui_layout.clone().unwrap_or_default(),
            "seat": seat,
            "turn": self.turn,
            "my_turn": seat == self.turn && self.stage == Stage::Playing,
            "start": self.spec.start,
            "per_card": self.spec.points,
            "blocked_cost": self.spec.blocked_cost,
            "blocked": self.blocked,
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
        Some((o.remaining.clone(), o.winners.clone(), self.spec.points))
    }

    /// 结算用：每家被憋了几手。
    pub fn blocked_counts(&self) -> &[i64] {
        &self.blocked
    }

    /// 结算用：憋一手罚几分。
    pub fn blocked_cost(&self) -> i64 {
        self.spec.blocked_cost
    }

    pub fn outcome_json(&self) -> Option<Value> {
        let o = self.outcome.as_ref()?;
        Some(json!({
            "kind": self.ui_kind.clone().unwrap_or_else(|| "ladder".into()),
            "winners": o.winners,
            "remaining": o.remaining,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg() -> V2Config {
        let v = json!({
            "schema": 2,
            "id": "tladder",
            "name": "测试接龙",
            "version": "1.0.0",
            "players": {"min": 2, "max": 8, "default": 2},
            "ladder": {
                "suits": [
                    {"id":"spade","label":"黑桃","sym":"♠"},
                    {"id":"heart","label":"红桃","sym":"♥"}
                ],
                "ranks": 13,
                "start": 7,
                "deal": {"mode":"split","max":1},
                "points": {"per_card": 1, "blocked": 2},
                "settle": "per_card"
            }
        });
        serde_json::from_value(v).expect("测试配置要能解析")
    }

    fn card(suit: &str, rank: i64) -> Card {
        Card { id: format!("{suit}-{rank}"), suit: suit.into(), rank, attrs: Default::default() }
    }

    #[test]
    fn draw_always_hands_over_turn() {
        // 撑不住先摸一张：摸到的牌就算能接，也得等下一圈再出。
        let mut g = Ladder::new(&cfg(), 2, 7);
        g.start().unwrap();
        g.turn = 0;
        g.hands[0].clear();
        g.pile = vec![card("spade", 7)];
        g.draw(0).unwrap();
        assert_eq!(g.hands[0].len(), 1, "摸到的牌要进手牌");
        assert_eq!(g.turn(), 1, "摸完就轮到下一家");
        assert!(!g.legal_ids(0).is_empty(), "这张牌本身是能接的，但这轮不该轮到他");
    }

    #[test]
    fn blocked_pass_is_counted_and_charged() {
        // 牌堆空了还接不上：过一手要被记一笔，结算时按配置罚款。
        let mut g = Ladder::new(&cfg(), 2, 7);
        g.start().unwrap();
        g.turn = 0;
        // 两家手里都只有接不上的牌（链还没开，只有 7 能出）。
        g.hands[0] = vec![card("spade", 1)];
        g.hands[1] = vec![card("heart", 1)];
        g.pile.clear();
        g.pass(0).unwrap();
        assert_eq!(g.blocked_counts()[0], 1);
        assert_eq!(g.blocked_cost(), 2);
        g.pass(1).unwrap();
        assert_eq!(g.blocked_counts()[1], 1);
        assert_eq!(g.stage(), Stage::Over, "一圈都憋住，这局就收了");
    }
}
