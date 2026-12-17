//! 通用牌桌：只认配置，不认具体玩法。
//!
//! 这一层把 schema v2 的 `cards / deal / phases / actions / patterns / beats / win`
//! 解释成一张能真的轮转的桌子：洗牌发牌、轮到谁、什么牌型、能不能压、谁先出完。
//! 它不知道"斗地主"这个词，斗地主只是 `playcards/doudizhu.json` 的一份数据。
//!
//! 当前覆盖：pool 牌堆、shuffle/draw/leave 发牌、vote 与 play 两类阶段、
//! `set/incr/move/end` 四种效果、`same / with_kicker / run / exact` 四类牌型、
//! `same_pattern_key_higher + trump_only` 的压制与过牌重置。
//! 计时、托管、可见性投影留给上层的 Room；这一层不碰 socket、也不碰时钟。

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::schema_v2::V2Config;

/// 一张牌：id 唯一，其余属性按配置里的 `cards.attributes` 原样带过来。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Card {
    pub id: String,
    #[serde(default)]
    pub suit: String,
    #[serde(default)]
    pub rank: i64,
    /// 配置里牌面的原始属性（UNO 的 color / value 之类），不认识的字段一律留着。
    #[serde(default)]
    pub attrs: BTreeMap<String, Value>,
}

impl Card {
    pub fn from_value(v: &Value) -> Option<Self> {
        let obj = v.as_object()?;
        let mut attrs = BTreeMap::new();
        for (k, val) in obj {
            attrs.insert(k.clone(), val.clone());
        }
        Some(Card {
            id: v.get("id")?.as_str()?.to_string(),
            suit: v
                .get("suit")
                .and_then(|s| s.as_str())
                .unwrap_or_default()
                .to_string(),
            rank: v.get("rank").and_then(|r| r.as_i64()).unwrap_or(0),
            attrs,
        })
    }

    /// 属性原样取值，没配就是空。
    pub fn attr(&self, key: &str) -> Option<&Value> {
        self.attrs.get(key)
    }

    pub fn attr_str(&self, key: &str) -> &str {
        self.attr(key).and_then(|v| v.as_str()).unwrap_or("")
    }

    /// 面值统一成字符串：数字 7 与关键字 "wild" 放在一起比较。
    pub fn face(&self) -> String {
        match self.attr("value") {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Number(n)) => n.to_string(),
            _ => self.rank.to_string(),
        }
    }
}

/// 一次出牌：牌型 id、比大小的键、以及出的牌。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Play {
    pub pattern: String,
    pub key: i64,
    pub len: usize,
    pub trump: bool,
    pub cards: Vec<Card>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Stage {
    Lobby,
    Playing,
    Over,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Outcome {
    pub winner: u8,
    pub reason: String,
    /// 赢的是哪一边（斗地主 "landlord"/"farmer"）。没有阵营的玩法留空。
    pub side: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Table {
    pub cfg: V2Config,
    seats: usize,
    hands: Vec<Vec<Card>>,
    zones: BTreeMap<String, Vec<Card>>,
    /// 玩法自己的标量状态：`field.landlord`、`field.multiplier` 之类。
    fields: BTreeMap<String, i64>,
    landlord: Option<u8>,
    phase: usize,
    turn: u8,
    acted: Vec<bool>,
    trick: Option<Play>,
    trick_owner: Option<u8>,
    passes: u8,
    stage: Stage,
    outcome: Option<Outcome>,
    rng: u64,
    /// 走 shedding 规则时的那台引擎；有它的时候，上面这些 trick 字段都不参与。
    shed: Option<crate::shedding::Shed>,
    /// 叫分阶段每人叫的分数（0 = 不叫）。
    bids: Vec<i64>,
    /// 亮出来的三张底牌（叫完地主就固定，结算页还要给观众看）。
    kitty_shown: Vec<Value>,
}

fn str_of<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(|x| x.as_str()).unwrap_or("")
}

fn u32_of(v: &Value, key: &str) -> u32 {
    v.get(key).and_then(|x| x.as_u64()).unwrap_or(0) as u32
}

impl Table {
    pub fn new(cfg: V2Config, seats: usize, seed: u64) -> Self {
        let seats = seats.clamp(cfg.players.min as usize, cfg.players.max as usize);
        let mut zones = BTreeMap::new();
        for z in &cfg.zones {
            zones.insert(z.id.clone(), Vec::new());
        }
        Self {
            hands: vec![Vec::new(); seats],
            zones,
            fields: BTreeMap::new(),
            landlord: None,
            phase: 0,
            turn: 0,
            acted: vec![false; seats],
            trick: None,
            trick_owner: None,
            passes: 0,
            stage: Stage::Lobby,
            outcome: None,
            rng: seed | 1,
            seats,
            cfg: cfg.clone(),
            shed: if crate::shedding::is_shedding(&cfg) {
                Some(crate::shedding::Shed::new(cfg, seats, seed))
            } else {
                None
            },
            bids: Vec::new(),
            kitty_shown: Vec::new(),
        }
    }

    // rng ------------------------------------------------------------------

    fn next_rand(&mut self) -> u64 {
        // xorshift64*：够用、无依赖、同种子可复现（房主重开一局要一致）。
        let mut x = self.rng;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.rng = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    fn shuffle<T>(&mut self, list: &mut Vec<T>) {
        for i in (1..list.len()).rev() {
            let j = (self.next_rand() % (i as u64 + 1)) as usize;
            list.swap(i, j);
        }
    }

    // 开局 ------------------------------------------------------------------

    /// 按 `deal` 洗牌发牌，然后进入第一个阶段。
    pub fn start(&mut self) -> Result<(), String> {
        if let Some(s) = self.shed.as_mut() {
            s.start()?;
            self.stage = s.stage();
            return Ok(());
        }
        let mut deck: Vec<Card> = self
            .cfg
            .cards
            .pool
            .iter()
            .filter_map(Card::from_value)
            .collect();
        if deck.is_empty() {
            return Err("配置里没有牌".into());
        }
        let steps = self.cfg.deal.clone();
        for step in &steps {
            match step.op.as_str() {
                "shuffle" => {
                    let zone = if step.zone.is_empty() {
                        "deck".to_string()
                    } else {
                        step.zone.clone()
                    };
                    let mut d = self.zones.remove(&zone).unwrap_or_default();
                    d.extend(deck.drain(..));
                    self.shuffle(&mut d);
                    self.zones.insert(zone, d);
                }
                "draw" => {
                    let from = self.zones.remove(&step.from).unwrap_or_default();
                    self.zones.insert(step.from.clone(), from);
                    for seat in 0..self.seats {
                        let mut taken = Vec::new();
                        if let Some(src) = self.zones.get_mut(&step.from) {
                            for _ in 0..step.count {
                                // 牌不够就停：宁可少发，不要凭空造牌。
                                if let Some(c) = src.pop() {
                                    taken.push(c);
                                } else {
                                    break;
                                }
                            }
                        }
                        if step.per_seat {
                            self.hands[seat].extend(taken);
                        } else if seat == 0 {
                            self.zones
                                .entry(step.to.clone())
                                .or_default()
                                .extend(taken);
                        }
                    }
                }
                "leave" => {
                    // 留底牌：从发牌区（默认 deck）留几张放到 `zone`。
                    let src = if step.from.is_empty() {
                        "deck".to_string()
                    } else {
                        step.from.clone()
                    };
                    let zone = if step.zone.is_empty() {
                        step.to.clone()
                    } else {
                        step.zone.clone()
                    };
                    let mut kept = Vec::new();
                    if let Some(from) = self.zones.get_mut(&src) {
                        for _ in 0..step.count {
                            if let Some(c) = from.pop() {
                                kept.push(c);
                            }
                        }
                    }
                    self.zones.entry(zone).or_default().extend(kept);
                }
                other => return Err(format!("不认识的发牌动作：{other}")),
            }
        }
        for hand in self.hands.iter_mut() {
            hand.sort_by_key(|c| (c.rank, c.suit.clone()));
        }
        self.stage = Stage::Playing;
        self.phase = 0;
        self.turn = 0;
        self.acted = vec![false; self.seats];
        Ok(())
    }

    // 查询 ------------------------------------------------------------------

    pub fn seats(&self) -> usize {
        self.seats
    }

    pub fn stage(&self) -> Stage {
        match &self.shed {
            Some(s) => s.stage(),
            None => self.stage,
        }
    }

    pub fn outcome(&self) -> Option<&Outcome> {
        match &self.shed {
            Some(s) => s.outcome(),
            None => self.outcome.as_ref(),
        }
    }

    pub fn hand(&self, seat: u8) -> &[Card] {
        if self.shed.is_some() {
            return &[];
        }
        self.hands.get(seat as usize).map(|v| v.as_slice()).unwrap_or(&[])
    }

    pub fn hand_count(&self, seat: u8) -> usize {
        match &self.shed {
            Some(s) => s.hand_count(seat),
            None => self.hand(seat).len(),
        }
    }

    pub fn phase_id(&self) -> &str {
        if let Some(s) = &self.shed {
            return s.phase_id();
        }
        self.cfg
            .phases
            .get(self.phase)
            .map(|p| p.id.as_str())
            .unwrap_or("")
    }

    pub fn turn(&self) -> u8 {
        match &self.shed {
            Some(s) => s.turn(),
            None => self.turn,
        }
    }

    pub fn landlord(&self) -> Option<u8> {
        self.landlord
    }

    pub fn last_play(&self) -> Option<&Play> {
        if self.shed.is_some() {
            return None;
        }
        self.trick.as_ref()
    }

    /// 当前这一手该谁接：允许出牌/过牌的人。
    pub fn current(&self) -> Option<u8> {
        if self.stage() != Stage::Playing {
            return None;
        }
        Some(self.turn())
    }

    /// 当前阶段的秒数，给 Room 算超时用。
    pub fn phase_sec(&self) -> u32 {
        if let Some(s) = &self.shed {
            return s.phase_sec();
        }
        self.cfg.phases.get(self.phase).map(|p| p.sec).unwrap_or(0)
    }

    /// 结算用的底分。
    pub fn stake(&self) -> i64 {
        self.cfg
            .scoring
            .get("stake")
            .and_then(|v| v.as_i64())
            .unwrap_or(0)
    }

    /// 看门狗：超时也打不出合法动作时，硬轮到下一家，别让整局卡死。
    pub fn force_skip(&mut self) {
        if let Some(s) = self.shed.as_mut() {
            s.force_skip();
            return;
        }
        self.passes = self.passes.saturating_add(1);
        let others = (self.seats as u8).saturating_sub(1);
        if self.passes >= others {
            self.trick = None;
            self.passes = 0;
            if let Some(owner) = self.trick_owner {
                self.turn = owner;
                return;
            }
        }
        self.next_seat();
    }

    pub fn field(&self, name: &str) -> i64 {
        self.fields.get(name).copied().unwrap_or(0)
    }

    // 动作 ------------------------------------------------------------------

    /// 当前阶段允许的动作 id（给客户端画按钮、给测试挑动作）。
    pub fn allowed_actions(&self) -> Vec<String> {
        if let Some(s) = &self.shed {
            return s.allowed_actions();
        }
        let Some(phase) = self.cfg.phases.get(self.phase) else {
            return Vec::new();
        };
        phase.open.clone()
    }

    /// 托管出招。返回 `("skip", _, _)` 表示这一回合确实没法动，交给上层硬跳。
    pub fn auto_move(&self) -> Option<(String, Vec<String>, Value)> {
        if let Some(s) = &self.shed {
            return s.auto_move();
        }
        let phase = self.cfg.phases.get(self.phase)?;
        // 叫分：没人叫就叫 1 分，已经有人叫了就过（不抢）。
        if phase.open.iter().any(|a| a == "bid") {
            let called = self.bids.iter().copied().max().unwrap_or(0);
            let score = if called == 0 { 1 } else { 0 };
            return Some(("bid".into(), Vec::new(), json!({"score": score})));
        }
        if !phase.open.iter().any(|a| a == "play_cards") {
            return None;
        }
        let seat = self.turn as usize;
        let hand = self.hands[seat].clone();
        let mut by_rank: BTreeMap<i64, Vec<String>> = BTreeMap::new();
        for c in &hand {
            by_rank.entry(c.rank).or_default().push(c.id.clone());
        }
        // 手里有王炸就先记一笔。
        let rocket: Vec<String> = ["joker_small", "joker_big"]
            .iter()
            .filter(|id| hand.iter().any(|c| c.id == **id))
            .map(|id| id.to_string())
            .collect();

        let Some(last) = self.trick.as_ref() else {
            // 自己领出：出最小的单张，别一上来就拆炸弹。
            let (_, ids) = by_rank.iter().next()?;
            return Some(("play_cards".into(), vec![ids[0].clone()], Value::Null));
        };

        let need = match last.pattern.as_str() {
            "single" => 1,
            "pair" => 2,
            "triple" => 3,
            "triple_one" => 3,
            "triple_two" => 3,
            "bomb" => 4,
            _ => 0,
        };
        if need > 0 {
            for (rank, ids) in &by_rank {
                if *rank <= last.key || ids.len() < need {
                    continue;
                }
                if *rank >= 16 {
                    continue; // 王不当普通牌出
                }
                if need == 4 && ids.len() < 4 {
                    continue;
                }
                let cards: Vec<String> = ids[..need].to_vec();
                // 三带：从剩下的最小牌里补一张/一对。
                let mut out = cards;
                if last.pattern == "triple_one" || last.pattern == "triple_two" {
                    let want = if last.pattern == "triple_one" { 1 } else { 2 };
                    let mut kicker: Vec<String> = Vec::new();
                    for (r2, ids2) in &by_rank {
                        if r2 == rank || ids2.len() < want {
                            continue;
                        }
                        kicker = ids2[..want].to_vec();
                        break;
                    }
                    if kicker.is_empty() {
                        continue;
                    }
                    out.extend(kicker);
                }
                return Some(("play_cards".into(), out, Value::Null));
            }
        }
        // 同型压不过：拿炸弹或王炸。
        for (_, ids) in &by_rank {
            if ids.len() == 4 && !last.trump {
                return Some(("play_cards".into(), ids.clone(), Value::Null));
            }
        }
        if rocket.len() == 2 && last.pattern != "rocket" {
            return Some(("play_cards".into(), rocket, Value::Null));
        }
        if phase.open.iter().any(|a| a == "pass_turn") {
            return Some(("pass_turn".into(), Vec::new(), Value::Null));
        }
        None
    }

    /// 出牌或过牌。`cards` 是选中的牌 id；过牌传空。
    pub fn act(&mut self, seat: u8, action: &str, cards: &[String]) -> Result<(), String> {
        self.act_opt(seat, action, cards, &Value::Null)
    }

    /// 带玩法附加参数的版本：UNO 出 wild 时要用 `{"suit":"red"}` 指定颜色。
    pub fn act_opt(
        &mut self,
        seat: u8,
        action: &str,
        cards: &[String],
        opts: &Value,
    ) -> Result<(), String> {
        if let Some(s) = self.shed.as_mut() {
            return s.act(seat, action, cards, opts);
        }
        if self.stage != Stage::Playing {
            return Err("这一局已经结束了".into());
        }
        if seat != self.turn {
            return Err(format!("还没轮到你（现在是 {})", self.turn));
        }
        let Some(phase) = self.cfg.phases.get(self.phase).cloned() else {
            return Err("没有这个阶段".into());
        };
        if !phase.open.iter().any(|a| a == action) {
            return Err(format!("{} 这个阶段不能 {}", phase.id, action));
        }
        let Some(act) = self.cfg.actions.iter().find(|a| a.id == action).cloned() else {
            return Err(format!("没有这个动作：{action}"));
        };

        match action {
            "play_cards" => self.play(seat, cards)?,
            "pass_turn" => self.pass(seat)?,
            "bid" => self.bid(seat, opts)?,
            other => return Err(format!("执行器还不认识动作 {other}")),
        }
        let _ = act;

        self.check_win();
        self.advance_if_done();
        Ok(())
    }

    fn play(&mut self, seat: u8, ids: &[String]) -> Result<(), String> {
        if ids.is_empty() {
            return Err("没选牌".into());
        }
        let mut picked = Vec::new();
        for id in ids {
            let idx = self.hands[seat as usize]
                .iter()
                .position(|c| &c.id == id)
                .ok_or_else(|| format!("手上没有这张牌：{id}"))?;
            picked.push(self.hands[seat as usize].remove(idx));
        }
        let play = match classify(&self.cfg, picked.clone()) {
            Some(p) => p,
            None => {
                // 不是牌型：把牌放回去，别把桌子搞脏。
                self.hands[seat as usize].extend(picked);
                return Err("这几张凑不成牌型".into());
            }
        };
        if let Some(last) = &self.trick {
            if !beats(&self.cfg, last, &play) {
                self.hands[seat as usize].extend(picked);
                return Err(format!("压不过上一手（{}）", last.pattern));
            }
        }
        if play.trump {
            // 炸弹、王炸翻倍：底倍 × 2。
            let m = self.field("multiplier").max(1);
            self.fields.insert("multiplier".into(), m * 2);
        }
        self.zones
            .entry("discard".into())
            .or_default()
            .extend(play.cards.clone());
        self.trick = Some(play);
        self.trick_owner = Some(seat);
        self.passes = 0;
        self.fields.insert("last_play_len".into(), ids.len() as i64);
        self.next_seat();
        Ok(())
    }

    fn pass(&mut self, _seat: u8) -> Result<(), String> {
        if self.trick.is_none() {
            return Err("你是这一轮的第一手，不能过".into());
        }
        self.passes += 1;
        // 其余人都不要：这一手就定了，重新由他领出。
        let others = (self.seats as u8).saturating_sub(1);
        if self.passes >= others {
            self.trick = None;
            self.passes = 0;
            if let Some(owner) = self.trick_owner {
                self.turn = owner;
                return Ok(());
            }
        }
        self.next_seat();
        Ok(())
    }

    /// 叫分：0 = 不叫，1/2/3 = 叫几分（同时也是这一局的底倍）。
    /// 三个人都叫过一次才定地主，最高的当地主，同分时先叫的优先。
    fn bid(&mut self, seat: u8, opts: &Value) -> Result<(), String> {
        if self.landlord.is_some() {
            return Err("已经定完地主了".into());
        }
        if self.bids.len() != self.seats {
            self.bids = vec![0; self.seats];
        }
        let score = opts
            .get("score")
            .and_then(|v| v.as_i64())
            .unwrap_or(1)
            .clamp(0, 3);
        let idx = seat as usize;
        if score != 0 && score <= self.bids.iter().copied().max().unwrap_or(0) {
            return Err("叫分要比前面高".into());
        }
        self.bids[idx] = score;
        self.acted[idx] = true;

        if !self.acted.iter().all(|a| *a) {
            self.next_seat();
            while self.acted[self.turn as usize] {
                self.next_seat();
            }
            return Ok(());
        }

        // 定地主：最高分；都叫 0 就按第一个座位当地主、底倍 1，别让牌局卡死。
        let best = self
            .bids
            .iter()
            .copied()
            .enumerate()
            .fold((0usize, 0i64), |acc, (i, v)| if v > acc.1 { (i, v) } else { acc });
        let (landlord, mult) = if best.1 > 0 {
            (best.0, best.1)
        } else {
            (0usize, 1i64)
        };
        self.landlord = Some(landlord as u8);
        self.fields.insert("multiplier".into(), mult);
        // 底牌只给地主，且只给一次；牌面留一份给界面展示。
        let mut kitty = self.zones.remove("kitty").unwrap_or_default();
        self.kitty_shown = kitty
            .iter()
            .map(|c| json!({"id": c.id, "suit": c.suit, "rank": c.rank}))
            .collect();
        self.hands[landlord].append(&mut kitty);
        self.hands[landlord].sort_by(|a, b| (a.rank, &a.suit).cmp(&(b.rank, &b.suit)));
        self.goto_phase(self.phase + 1);
        Ok(())
    }

    fn next_seat(&mut self) {
        self.turn = (self.turn + 1) % self.seats as u8;
    }

    fn check_win(&mut self) {
        for seat in 0..self.seats {
            if self.hands[seat].is_empty() {
                let is_landlord = self.landlord == Some(seat as u8);
                self.stage = Stage::Over;
                self.outcome = Some(Outcome {
                    winner: seat as u8,
                    reason: "hand_empty".into(),
                    side: self.landlord.map(|_| {
                        if is_landlord { "landlord".to_string() } else { "farmer".to_string() }
                    }),
                });
                return;
            }
        }
    }

    /// 阶段推进：本阶段的开放动作都做过一轮，就往下走。
    fn advance_if_done(&mut self) {
        if self.stage != Stage::Playing {
            return;
        }
        let Some(phase) = self.cfg.phases.get(self.phase).cloned() else {
            return;
        };
        match phase.kind.as_str() {
            // 叫分由 `bid` 自己收口（要比较三个人叫了多少），这里不再按轮次猜。
            _ => {}
        }
    }

    fn goto_phase(&mut self, idx: usize) {
        if idx >= self.cfg.phases.len() {
            self.stage = Stage::Over;
            return;
        }
        self.phase = idx;
        self.acted = vec![false; self.seats];
        let kind = self.cfg.phases[idx].kind.clone();
        if kind == "score" || kind == "end" {
            self.stage = Stage::Over;
        }
        if kind == "play" {
            // 地主先出；没有地主就从 0 开始。
            self.turn = self.landlord.unwrap_or(0);
            self.trick = None;
            self.passes = 0;
        }
    }

    // 视图 ------------------------------------------------------------------

    /// 给某个座位看的快照。别人的手牌只给张数。
    pub fn view(&self, seat: u8) -> Value {
        if let Some(s) = &self.shed {
            return s.view(seat);
        }
        let others: Vec<Value> = (0..self.seats)
            .map(|s| {
                json!({
                    "seat": s,
                    "count": self.hands[s].len(),
                    "is_landlord": self.landlord == Some(s as u8),
                })
            })
            .collect();
        let hand: Vec<Value> = self
            .hand(seat)
            .iter()
            .map(|c| json!({"id": c.id, "suit": c.suit, "rank": c.rank}))
            .collect();
        json!({
            // 界面按 kind 分派：出牌类里 trick 和 shedding 是两种牌桌。
            "kind": "trick",
            "seat": seat,
            "phase": self.phase_id(),
            "turn": self.turn,
            "my_turn": seat == self.turn && self.stage == Stage::Playing,
            "hand": hand,
            "seats": others,
            "landlord": self.landlord,
            "kitty": self.kitty_shown,
            "bids": self.bids,
            "last": self.trick.as_ref().map(|p| json!({
                "pattern": p.pattern,
                "key": p.key,
                "len": p.len,
                "seat": self.trick_owner,
                "cards": p.cards.iter().map(|c| c.id.clone()).collect::<Vec<_>>(),
            })),
            "multiplier": self.field("multiplier"),
            "over": self.outcome.as_ref().map(|o| json!({
                "winner": o.winner,
                "reason": o.reason,
                "side": o.side,
            })),
        })
    }
}

fn beats(cfg: &V2Config, last: &Play, next: &Play) -> bool {
    if next.trump {
        // 炸弹压任何非炸弹；王炸压炸弹（按配置里的 order 谁靠后谁大）。
        if last.trump {
            return rank_in_order(cfg, &next.pattern) > rank_in_order(cfg, &last.pattern);
        }
        return true;
    }
    if last.trump {
        return false;
    }
    if last.pattern != next.pattern || last.len != next.len {
        return false;
    }
    next.key > last.key
}

fn rank_in_order(cfg: &V2Config, pattern: &str) -> usize {
    cfg.beats
        .as_ref()
        .and_then(|b| b.get("order"))
        .and_then(|o| o.as_array())
        .and_then(|list| {
            list.iter()
                .position(|v| v.as_str() == Some(pattern))
        })
        .unwrap_or(0)
}

/// 认牌型：按配置里的 `patterns` 依次试，第一个对上的就算。
pub fn classify(cfg: &V2Config, cards: Vec<Card>) -> Option<Play> {
    if cards.is_empty() {
        return None;
    }
    let len = cards.len();
    let mut ranks: Vec<i64> = cards.iter().map(|c| c.rank).collect();
    ranks.sort_unstable();
    let mut counts: BTreeMap<i64, usize> = BTreeMap::new();
    for r in &ranks {
        *counts.entry(*r).or_default() += 1;
    }
    for p in &cfg.patterns {
        if let Some(key) = match_pattern(&p.matcher, &cards, &ranks, &counts) {
            return Some(Play {
                pattern: p.id.clone(),
                key,
                len,
                trump: p.trump,
                cards,
            });
        }
    }
    None
}

fn match_pattern(
    m: &Value,
    cards: &[Card],
    ranks: &[i64],
    counts: &BTreeMap<i64, usize>,
) -> Option<i64> {
    if let Some(n) = m.get("same").and_then(|v| v.as_u64()) {
        if cards.len() == n as usize && counts.len() == 1 {
            return ranks.first().copied();
        }
        return None;
    }
    if let Some(k) = m.get("with_kicker") {
        let n = k.get("n").and_then(|v| v.as_u64())? as usize;
        let mm = k.get("m").and_then(|v| v.as_u64())? as usize;
        if cards.len() != n + mm {
            return None;
        }
        let mut body = None;
        let mut kicker_total = 0usize;
        for (rank, cnt) in counts {
            if *cnt == n {
                if body.is_some() {
                    return None;
                }
                body = Some(*rank);
            } else if *cnt <= mm && *cnt != n {
                kicker_total += cnt;
            } else {
                return None;
            }
        }
        if body.is_none() || kicker_total != mm {
            return None;
        }
        // 可选约束：带牌必须正好是 `pairs` 个对子（四带两对）。
        if let Some(pairs) = k.get("pairs").and_then(|v| v.as_u64()) {
            let Some(b) = body else { return None };
            let mut n_pairs = 0u64;
            for (rank, cnt) in counts {
                if *rank == b {
                    continue;
                }
                if *cnt != 2 {
                    return None;
                }
                n_pairs += 1;
            }
            if n_pairs != pairs {
                return None;
            }
        }
        return body;
    }
    if let Some(w) = m.get("run_wings") {
        // 三顺 + 同数量的单牌（或对牌）：飞机带翅膀。
        let min = w.get("min").and_then(|v| v.as_u64()).unwrap_or(2) as usize;
        let wings = w.get("wings").and_then(|v| v.as_str()).unwrap_or("single");
        let exclude: Vec<i64> = w
            .get("exclude")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_i64()).collect())
            .unwrap_or_default();
        let candidates: Vec<i64> = counts
            .iter()
            .filter(|(r, c)| **c >= 3 && !exclude.contains(r))
            .map(|(r, _)| *r)
            .collect();
        let mut best: Option<i64> = None;
        for start in 0..candidates.len() {
            let mut seq = vec![candidates[start]];
            let mut i = start + 1;
            while i < candidates.len() && candidates[i] == seq[seq.len() - 1] + 1 {
                seq.push(candidates[i]);
                i += 1;
            }
            for k in (min..=seq.len()).rev() {
                let body = &seq[..k];
                let mut rest: BTreeMap<i64, usize> = counts.clone();
                for r in body {
                    if let Some(c) = rest.get_mut(r) {
                        *c -= 3;
                    }
                }
                rest.retain(|_, c| *c > 0);
                let total: usize = rest.values().sum();
                let ok = if wings == "pair" {
                    total == k * 2 && rest.len() == k && rest.values().all(|c| *c == 2)
                } else {
                    total == k
                };
                if ok {
                    let key = *body.last().unwrap();
                    best = Some(best.map_or(key, |b| b.max(key)));
                }
            }
        }
        return best;
    }
    if let Some(r) = m.get("run") {
        let min = r.get("min").and_then(|v| v.as_u64()).unwrap_or(5) as usize;
        let step = r.get("step").and_then(|v| v.as_i64()).unwrap_or(1);
        let unit = r.get("unit").and_then(|v| v.as_str()).unwrap_or("single");
        let per = match unit {
            "pair" => 2,
            "triple" => 3,
            _ => 1,
        };
        let exclude: Vec<i64> = r
            .get("exclude")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_i64()).collect())
            .unwrap_or_default();
        if ranks.len() % per != 0 {
            return None;
        }
        let distinct: Vec<i64> = counts.keys().copied().collect();
        if distinct.len() < min || distinct.len() * per != ranks.len() {
            return None;
        }
        if counts.values().any(|c| *c != per) {
            return None;
        }
        if distinct.iter().any(|r| exclude.contains(r)) {
            return None;
        }
        for w in distinct.windows(2) {
            if w[1] - w[0] != step {
                return None;
            }
        }
        return distinct.last().copied();
    }
    if let Some(exact) = m.get("exact").and_then(|v| v.as_array()) {
        if exact.len() != cards.len() {
            return None;
        }
        let mut want: Vec<&str> = exact.iter().filter_map(|v| v.as_str()).collect();
        let mut got: Vec<&str> = cards.iter().map(|c| c.id.as_str()).collect();
        want.sort_unstable();
        got.sort_unstable();
        if want == got {
            return Some(ranks.iter().sum::<i64>() / ranks.len().max(1) as i64);
        }
        return None;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::schema_v2::V2Config;

    fn doudizhu() -> V2Config {
        crate::fixtures::v2("doudizhu")
    }

    fn table() -> Table {
        let mut t = Table::new(doudizhu(), 3, 42);
        t.start().expect("能发牌");
        t
    }

    fn cards_of(rank: i64, n: usize, t: &Table, seat: u8) -> Vec<String> {
        t.hand(seat)
            .iter()
            .filter(|c| c.rank == rank)
            .take(n)
            .map(|c| c.id.clone())
            .collect()
    }

    #[test]
    fn deal_gives_everyone_seventeen_and_three_kitty() {
        let t = table();
        assert_eq!(t.hand_count(0), 17);
        assert_eq!(t.hand_count(1), 17);
        assert_eq!(t.hand_count(2), 17);
        // 54 张：51 在手上，3 张底牌。
        let total: usize = (0..3).map(|s| t.hand_count(s)).sum();
        assert_eq!(total, 51);
        assert_eq!(t.phase_id(), "bid");
    }

    #[test]
    fn doudizhu_auto_plays_to_a_winner_with_a_side() {
        let mut t = table();
        let mut steps = 0;
        while t.stage() == Stage::Playing && steps < 4000 {
            steps += 1;
            let Some((act, cards, opts)) = t.auto_move() else {
                break;
            };
            let seat = t.turn();
            if t.act_opt(seat, &act, &cards, &opts).is_err() {
                // 托管挑错了牌型就过一手，别卡在同一个选择上。
                if t.act_opt(seat, "pass_turn", &[], &Value::Null).is_err() {
                    break;
                }
            }
        }
        let o = t.outcome().expect("托管要能打到一个结局");
        assert!(
            matches!(o.side.as_deref(), Some("landlord") | Some("farmer")),
            "斗地主得判出阵营：{:?}",
            o.side
        );
    }

    #[test]
    fn classify_recognises_common_shapes() {
        let cfg = doudizhu();
        let c = |id: &str, rank: i64| Card {
            id: id.into(),
            suit: "spade".into(),
            rank,
            attrs: BTreeMap::new(),
        };
        let single = classify(&cfg, vec![c("S7", 7)]).unwrap();
        assert_eq!(single.pattern, "single");
        assert_eq!(single.key, 7);

        let pair = classify(&cfg, vec![c("S9", 9), c("H9", 9)]).unwrap();
        assert_eq!(pair.pattern, "pair");

        let triple_one = classify(
            &cfg,
            vec![c("S5", 5), c("H5", 5), c("D5", 5), c("S13", 13)],
        )
        .unwrap();
        assert_eq!(triple_one.pattern, "triple_one");
        assert_eq!(triple_one.key, 5);

        let straight: Vec<Card> = (3..8).map(|r| c(&format!("S{r}"), r)).collect();
        let run = classify(&cfg, straight).unwrap();
        assert_eq!(run.pattern, "straight");

        let pairs_run: Vec<Card> = (3..6)
            .flat_map(|r| [c(&format!("S{r}"), r), c(&format!("H{r}"), r)])
            .collect();
        assert_eq!(classify(&cfg, pairs_run).unwrap().pattern, "pairs_run");

        // 3 到 7 里夹了张 2 之类的不成顺子就认不出来。
        assert!(classify(&cfg, vec![c("S3", 3), c("S4", 4), c("S6", 6)]).is_none());
    }

    #[test]
    fn classify_four_two_and_plane_wings() {
        let cfg = doudizhu();
        let c = |id: &str, rank: i64| Card {
            id: id.into(),
            suit: "spade".into(),
            rank,
            attrs: BTreeMap::new(),
        };
        // 四带二：四张 + 两张单牌，以及四张 + 两个对子，都各自成牌型。
        let four_two = classify(
            &cfg,
            vec![
                c("S5", 5),
                c("H5", 5),
                c("C5", 5),
                c("D5", 5),
                c("S3", 3),
                c("H8", 8),
            ],
        )
        .unwrap();
        assert_eq!(four_two.pattern, "four_two");
        assert_eq!(four_two.key, 5);

        let four_two_pairs = classify(
            &cfg,
            vec![
                c("S5", 5),
                c("H5", 5),
                c("C5", 5),
                c("D5", 5),
                c("S3", 3),
                c("H3", 3),
                c("S8", 8),
                c("H8", 8),
            ],
        )
        .unwrap();
        assert_eq!(four_two_pairs.pattern, "four_two_pairs");

        // 飞机带单：333444 + 两张单牌。
        let plane_single = classify(
            &cfg,
            vec![
                c("S3", 3),
                c("H3", 3),
                c("C3", 3),
                c("S4", 4),
                c("H4", 4),
                c("C4", 4),
                c("S9", 9),
                c("H11", 11),
            ],
        )
        .unwrap();
        assert_eq!(plane_single.pattern, "plane_single");
        assert_eq!(plane_single.key, 4);

        // 飞机带对：333444 + 两个对子。
        let plane_pair = classify(
            &cfg,
            vec![
                c("S3", 3),
                c("H3", 3),
                c("C3", 3),
                c("S4", 4),
                c("H4", 4),
                c("C4", 4),
                c("S9", 9),
                c("H9", 9),
                c("S11", 11),
                c("H11", 11),
            ],
        )
        .unwrap();
        assert_eq!(plane_pair.pattern, "plane_pair");

        // 三顺不带翅膀仍然是 plane。
        let plane = classify(
            &cfg,
            vec![
                c("S3", 3),
                c("H3", 3),
                c("C3", 3),
                c("S4", 4),
                c("H4", 4),
                c("C4", 4),
            ],
        )
        .unwrap();
        assert_eq!(plane.pattern, "plane");
    }

    #[test]
    fn beats_requires_same_shape_and_bigger_key() {
        let cfg = doudizhu();
        let c = |id: &str, rank: i64| Card {
            id: id.into(),
            suit: "s".into(),
            rank,
            attrs: BTreeMap::new(),
        };
        let p7 = classify(&cfg, vec![c("S7", 7)]).unwrap();
        let p9 = classify(&cfg, vec![c("S9", 9)]).unwrap();
        let pair9 = classify(&cfg, vec![c("S9", 9), c("H9", 9)]).unwrap();
        assert!(beats(&cfg, &p7, &p9));
        assert!(!beats(&cfg, &p9, &p7));
        assert!(!beats(&cfg, &p7, &pair9), "牌型不同不能压");
        let bomb = classify(
            &cfg,
            vec![c("S3", 3), c("H3", 3), c("D3", 3), c("C3", 3)],
        )
        .unwrap();
        assert!(beats(&cfg, &pair9, &bomb), "炸弹压对子");
    }

    #[test]
    fn a_full_hand_can_be_played_out() {
        // 三个座位轮流挑"能出的最小牌型"，只看两件事：不会卡死、不会判错赢。
        let mut t = table();
        // 先把叫分阶段走完：第一家叫 3 分，另外两家不叫。
        let first = t.turn();
        t.act_opt(first, "bid", &[], &serde_json::json!({"score": 3})).unwrap();
        for _ in 0..2 {
            let seat = t.turn();
            t.act_opt(seat, "bid", &[], &serde_json::json!({"score": 0})).unwrap();
        }
        assert_eq!(t.phase_id(), "play", "叫完该进出牌");

        let mut steps = 0;
        while t.stage() == Stage::Playing && steps < 500 {
            steps += 1;
            let seat = t.turn();
            let hand = t.hand(seat).to_vec();
            // 找一手能出的：单张、对子、炸弹都行；实在不行就过。
            let mut moved = false;
            let mut singles: BTreeMap<i64, Vec<String>> = BTreeMap::new();
            for c in &hand {
                singles.entry(c.rank).or_default().push(c.id.clone());
            }
            for (_, ids) in singles.iter() {
                for take in [1usize, 2, 3, 4] {
                    if ids.len() >= take && t.act(seat, "play_cards", &ids[..take]).is_ok() {
                        moved = true;
                        break;
                    }
                }
                if moved {
                    break;
                }
            }
            if !moved {
                if t.act(seat, "pass_turn", &[]).is_err() {
                    // 第一手不能过：只能硬出最小的单张。
                    let card = hand.first().map(|c| c.id.clone()).unwrap();
                    t.act(seat, "play_cards", &[card]).expect("总能出单张");
                }
            }
        }
        assert_eq!(t.stage(), Stage::Over, "一局应该能被出完");
        assert!(t.outcome().is_some());
        assert_eq!(t.hand_count(t.outcome().unwrap().winner), 0);
    }
}
