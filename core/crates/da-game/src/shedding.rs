//! shedding 引擎：跟色跟数、出完即赢的那一类玩法（UNO 就是一份配置）。
//!
//! 与 `table.rs` 的 trick 引擎并列：trick 比的是"牌型+大小"，shedding 比的是
//! "这张牌接不接得上"，并且带一点会改变回合走向的牌（跳过、反转、罚摸、改色）。
//! 所有规则都从 `V2Config` 读，这里不出现任何具体玩法的名字。

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::schema_v2::V2Config;
use crate::table::{Card, Outcome, Stage};

#[derive(Clone, Serialize, Deserialize)]
pub struct Shed {
    cfg: V2Config,
    seats: usize,
    hands: Vec<Vec<Card>>,
    deck: Vec<Card>,
    discard: Vec<Card>,
    /// 当前要跟的颜色；wild 指定后由玩家改。
    suit: String,
    /// +1 顺时针、-1 逆时针。
    dir: i64,
    turn: u8,
    /// 这一回合是否已经摸过牌（摸完还没出，不能连摸）。
    drew: bool,
    /// 已经走了多少个回合，防止配置写错把桌卡死。
    ticks: u32,
    stage: Stage,
    outcome: Option<Outcome>,
    rng: u64,
}

fn card_json(c: &Card) -> Value {
    let mut o = serde_json::Map::new();
    for (k, v) in &c.attrs {
        o.insert(k.clone(), v.clone());
    }
    if !o.contains_key("id") {
        o.insert("id".into(), json!(c.id));
    }
    Value::Object(o)
}

impl Shed {
    pub fn new(cfg: V2Config, seats: usize, seed: u64) -> Self {
        let seats = seats.clamp(cfg.players.min as usize, cfg.players.max as usize);
        Self {
            cfg,
            seats,
            hands: vec![Vec::new(); seats],
            deck: Vec::new(),
            discard: Vec::new(),
            suit: "red".into(),
            dir: 1,
            turn: 0,
            drew: false,
            ticks: 0,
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

    fn shuffle(&mut self, list: &mut Vec<Card>) {
        for i in (1..list.len()).rev() {
            let j = (self.next_rand() % (i as u64 + 1)) as usize;
            list.swap(i, j);
        }
    }

    /// 每人发几张：取 `deal` 里第一条 `per_seat` 的摸牌。
    fn deal_per_seat(&self) -> usize {
        self.cfg
            .deal
            .iter()
            .find(|d| d.op == "draw" && d.per_seat)
            .map(|d| d.count as usize)
            .unwrap_or(7)
            .max(1)
    }

    fn max_turns(&self) -> u32 {
        self.cfg
            .phases
            .iter()
            .filter_map(|p| p.repeat.as_ref())
            .filter_map(|r| r.get("max_turns").and_then(|v| v.as_u64()))
            .next()
            .unwrap_or(400) as u32
    }

    pub fn start(&mut self) -> Result<(), String> {
        let mut pool: Vec<Card> = Vec::new();
        for _ in 0..self.cfg.cards.replicate.max(1) {
            for v in &self.cfg.cards.pool {
                if let Some(c) = Card::from_value(v) {
                    pool.push(c);
                }
            }
        }
        if pool.is_empty() {
            return Err("配置里没有牌".into());
        }
        self.shuffle(&mut pool);
        self.deck = pool;
        self.hands = vec![Vec::new(); self.seats];
        let per = self.deal_per_seat();
        for _ in 0..per {
            for s in 0..self.seats {
                if let Some(c) = self.deck.pop() {
                    self.hands[s].push(c);
                }
            }
        }
        // 起始弃牌：wild / +4 这种没颜色的牌放回底，抽到有色的为止。
        let mut top: Option<Card> = None;
        while let Some(c) = self.deck.pop() {
            let f = c.face();
            if f == "wild" || f == "draw4" {
                self.deck.insert(0, c);
            } else {
                top = Some(c);
                break;
            }
        }
        let top = top.ok_or("没有能当起始弃牌的牌")?;
        let color = top.attr_str("color").to_string();
        if !color.is_empty() {
            self.suit = color;
        }
        self.discard.push(top);
        self.stage = Stage::Playing;
        self.turn = 0;
        self.drew = false;
        self.ticks = 0;
        Ok(())
    }

    // 回合 ------------------------------------------------------------------

    fn step(&self, k: i64) -> u8 {
        let n = self.seats as i64;
        (self.turn as i64 + self.dir * k).rem_euclid(n) as u8
    }

    fn next_from(&self, seat: u8, k: i64) -> u8 {
        let n = self.seats as i64;
        (seat as i64 + self.dir * k).rem_euclid(n) as u8
    }

    fn end_turn(&mut self, k: i64) {
        self.turn = self.step(k);
        self.drew = false;
        self.ticks = self.ticks.saturating_add(1);
        if self.ticks > self.max_turns() {
            self.finish_lowest("回合上限");
        }
    }

    /// 手上颜色最多的那种，出 wild 没指定颜色时用它兜底。
    fn dominant(&self, seat: u8) -> String {
        let mut tally: Vec<(String, usize)> = Vec::new();
        for c in &self.hands[seat as usize] {
            let color = c.attr_str("color");
            if color.is_empty() {
                continue;
            }
            match tally.iter_mut().find(|(k, _)| k == color) {
                Some((_, n)) => *n += 1,
                None => tally.push((color.to_string(), 1)),
            }
        }
        tally
            .into_iter()
            .max_by_key(|(_, n)| *n)
            .map(|(k, _)| k)
            .unwrap_or_else(|| self.suit.clone())
    }

    fn draw_to(&mut self, seat: u8, count: usize) {
        for _ in 0..count {
            if self.deck.is_empty() {
                // 弃牌堆除顶牌外洗回牌堆，这是通常规则，也避免中途没牌摸。
                if self.discard.len() > 1 {
                    let top = self.discard.pop().unwrap();
                    let mut rest = std::mem::take(&mut self.discard);
                    self.shuffle(&mut rest);
                    self.deck = rest;
                    self.discard.push(top);
                }
            }
            match self.deck.pop() {
                Some(c) => self.hands[seat as usize].push(c),
                None => break,
            }
        }
    }

    pub fn can_play(&self, c: &Card) -> bool {
        let face = c.face();
        if face == "wild" || face == "draw4" {
            return true;
        }
        if c.attr_str("color") == self.suit {
            return true;
        }
        self.discard
            .last()
            .map(|t| t.face() == face)
            .unwrap_or(true)
    }

    fn playable_ids(&self, seat: u8) -> Vec<String> {
        self.hands
            .get(seat as usize)
            .map(|h| {
                h.iter()
                    .filter(|c| self.can_play(c))
                    .map(|c| c.id.clone())
                    .collect()
            })
            .unwrap_or_default()
    }

    fn finish(&mut self, winner: u8, reason: &str) {
        self.stage = Stage::Over;
        self.outcome = Some(Outcome {
            side: None,
            winner,
            reason: reason.to_string(),
        });
    }

    fn finish_lowest(&mut self, reason: &str) {
        let winner = (0..self.seats)
            .min_by_key(|s| self.hands[*s].len())
            .unwrap_or(0) as u8;
        self.finish(winner, reason);
    }

    fn apply_play(&mut self, seat: u8, card: Card, opts: &Value) {
        let face = card.face();
        let color = card.attr_str("color").to_string();
        self.discard.push(card);
        if face == "wild" || face == "draw4" {
            let pick = opts.get("suit").and_then(|v| v.as_str()).unwrap_or("");
            self.suit = if pick.is_empty() {
                self.dominant(seat)
            } else {
                pick.to_string()
            };
        } else if !color.is_empty() {
            self.suit = color;
        }
        self.drew = false;

        if self.hands[seat as usize].is_empty() {
            self.finish(seat, "手牌出完");
            return;
        }
        match face.as_str() {
            "skip" => self.end_turn(2),
            "reverse" => {
                self.dir = -self.dir;
                // 两人局反转等于跳过对方
                self.end_turn(if self.seats == 2 { 2 } else { 1 });
            }
            "draw2" => {
                let victim = self.next_from(seat, 1);
                self.draw_to(victim, 2);
                self.end_turn(2);
            }
            "draw4" => {
                let victim = self.next_from(seat, 1);
                self.draw_to(victim, 4);
                self.end_turn(2);
            }
            _ => self.end_turn(1),
        }
    }

    // 对外接口 --------------------------------------------------------------

    pub fn act(
        &mut self,
        seat: u8,
        action: &str,
        cards: &[String],
        opts: &Value,
    ) -> Result<(), String> {
        if self.stage != Stage::Playing {
            return Err("这一局已经结束".into());
        }
        match action {
            "call_uno" => Ok(()),
            "draw_one" => {
                if seat != self.turn {
                    return Err("还没轮到你".into());
                }
                if self.drew {
                    return Err("这一轮已经摸过了".into());
                }
                self.draw_to(seat, 1);
                self.drew = true;
                // 摸到能出的牌就停在这儿，给玩家出；不然直接过。
                if self.playable_ids(seat).is_empty()
                    || self.hands[seat as usize].is_empty()
                    || self.deck.is_empty() && self.discard.len() < 2
                {
                    self.end_turn(1);
                }
                Ok(())
            }
            "play_card" => {
                if seat != self.turn {
                    return Err("还没轮到你".into());
                }
                let id = cards.first().ok_or("没选中牌")?;
                let idx = self.hands[seat as usize]
                    .iter()
                    .position(|c| &c.id == id)
                    .ok_or("手上没有这张牌")?;
                if !self.can_play(&self.hands[seat as usize][idx]) {
                    return Err("这张牌接不上".into());
                }
                let card = self.hands[seat as usize].remove(idx);
                self.apply_play(seat, card, opts);
                Ok(())
            }
            other => Err(format!("不认识的玩法动作: {other}")),
        }
    }

    /// 托管：能出就出第一张，出不了就摸；摸过了还出不了就跳过。
    pub fn auto_move(&self) -> Option<(String, Vec<String>, Value)> {
        if self.stage != Stage::Playing {
            return None;
        }
        let seat = self.turn;
        if let Some(id) = self.playable_ids(seat).first() {
            let suit = self.dominant(seat);
            return Some(("play_card".into(), vec![id.clone()], json!({"suit": suit})));
        }
        if !self.drew {
            return Some(("draw_one".into(), Vec::new(), Value::Null));
        }
        Some(("skip".into(), Vec::new(), Value::Null))
    }

    pub fn view(&self, seat: u8) -> Value {
        let mine: Vec<Value> = self
            .hands
            .get(seat as usize)
            .map(|h| h.iter().map(card_json).collect())
            .unwrap_or_default();
        let others: Vec<Value> = (0..self.seats)
            .filter(|s| *s != seat as usize)
            .map(|s| json!({"seat": s, "count": self.hands[s].len()}))
            .collect();
        let legal = if seat == self.turn {
            self.playable_ids(seat)
        } else {
            Vec::new()
        };
        json!({
            "seat": seat,
            "phase": {
                "id": "play",
                "label": "出牌",
                "turn": self.turn,
                "sec": self.phase_sec(),
                "my_turn": seat == self.turn,
                "can_draw": seat == self.turn && !self.drew,
            },
            "hand": mine,
            "legal": legal,
            "table": {
                "top": self.discard.last().map(card_json),
                "suit": self.suit,
                "dir": self.dir,
                "deck": self.deck.len(),
                "discard": self.discard.len(),
            },
            "others": others,
            "outcome": self.outcome.as_ref().map(|o| json!({"winner": o.winner, "reason": o.reason})),
        })
    }

    pub fn hand_count(&self, seat: u8) -> usize {
        self.hands.get(seat as usize).map(|h| h.len()).unwrap_or(0)
    }

    pub fn allowed_actions(&self) -> Vec<String> {
        let mut out = vec!["draw_one".to_string()];
        if !self.playable_ids(self.turn).is_empty() {
            out.insert(0, "play_card".to_string());
        }
        out
    }

    pub fn phase_id(&self) -> &str {
        "play"
    }

    pub fn turn(&self) -> u8 {
        self.turn
    }

    pub fn stage(&self) -> Stage {
        self.stage
    }

    pub fn outcome(&self) -> Option<&Outcome> {
        self.outcome.as_ref()
    }

    pub fn stake(&self) -> i64 {
        self.cfg
            .scoring
            .get("stake")
            .and_then(|v| v.as_i64())
            .unwrap_or(0)
    }

    pub fn phase_sec(&self) -> u32 {
        self.cfg
            .phases
            .iter()
            .find(|p| p.id == "play")
            .map(|p| p.sec)
            .unwrap_or(30)
    }

    pub fn force_skip(&mut self) {
        self.end_turn(1);
    }
}

/// 这份配置该用哪台引擎。
///
/// 判据只能是动作集合：斗地主的 `ui.table` 也是 shedding（都要"出完手牌"），
/// 但它比牌型、要叫地主，走的是 trick 引擎。UNO 这类只认 `play_card`。
pub fn is_shedding(cfg: &V2Config) -> bool {
    cfg.actions.iter().any(|a| a.id == "play_card")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::table::Table;

    fn uno() -> V2Config {
        let raw = std::fs::read_to_string(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../playcards/uno.json"
        ))
        .expect("读不到 playcards/uno.json");
        serde_json::from_str(&raw).expect("uno.json 解析失败")
    }

    #[test]
    fn uno_is_detected_as_shedding() {
        assert!(is_shedding(&uno()));
    }

    #[test]
    fn uno_deals_seven_and_flips_a_colored_card() {
        let cfg = uno();
        let mut t = Table::new(cfg, 4, 9);
        t.start().unwrap();
        for s in 0..4 {
            assert_eq!(t.hand_count(s as u8), 7);
        }
        let view = t.view(0);
        let top = &view["table"]["top"];
        assert!(top.is_object(), "起始弃牌必须翻出来");
        let color = top["color"].as_str().unwrap_or("");
        assert!(!color.is_empty(), "起始弃牌必须是有颜色的牌");
        assert_eq!(view["table"]["suit"], json!(color));
    }

    #[test]
    fn a_play_must_match_color_or_face() {
        let cfg = uno();
        let mut t = Table::new(cfg, 2, 3);
        t.start().unwrap();
        // 反复换种子直到手上同时有"接不上"的牌，直接构造更干脆
        let seat = t.turn();
        let hand = t.view(seat);
        let suit = hand["table"]["suit"].as_str().unwrap().to_string();
        let top_face = hand["table"]["top"]["value"].to_string();
        let mut bad: Option<String> = None;
        for c in hand["hand"].as_array().unwrap() {
            let color = c["color"].as_str().unwrap_or("");
            let face = c["value"].to_string();
            let wild = face.contains("wild") || face.contains("draw4");
            if !wild && color != suit && face != top_face {
                bad = Some(c["id"].as_str().unwrap().to_string());
                break;
            }
        }
        if let Some(id) = bad {
            let err = t.act(seat, "play_card", &[id]).unwrap_err();
            assert!(err.contains("接不上"), "不该允许接不上的牌：{err}");
        }
    }

    #[test]
    fn a_full_uno_game_reaches_an_outcome() {
        let cfg = uno();
        let mut t = Table::new(cfg, 4, 11);
        t.start().unwrap();
        for _ in 0..4000 {
            if t.stage() != Stage::Playing {
                break;
            }
            let seat = t.turn();
            match t.auto_move() {
                Some((id, cards, opts)) if id == "skip" => t.force_skip(),
                Some((id, cards, opts)) => {
                    t.act_opt(seat, &id, &cards, &opts).expect("托管动作为什么不合法");
                }
                None => break,
            }
        }
        assert_eq!(t.stage(), Stage::Over, "一局 UNO 应该能打到结束");
        let o = t.outcome().expect("结算结果不能空");
        assert!((o.winner as usize) < 4);
        // 赢家要么出完，要么是回合/牌堆兜底里手牌最少的
        assert!(o.reason == "手牌出完" || o.reason.contains("回合") || o.reason.contains("牌堆"));
    }
}
