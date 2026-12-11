//! 房间：座次、准备、开局、心跳、超时代打、逐座位投影。
//!
//! 这里不含 socket。`Room` 只产出「发给谁、发什么」，由 `net` 层负责送达，
//! 这样房间逻辑可以在纯内存里跑测试（`tests/room_flow.rs`）。

use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::config::{GameConfig, WordPair};
use crate::deduction::DeductionKernel;
use crate::engine::ScoreBook;
use crate::model::*;
use crate::schema_v2::V2Config;
use crate::table::{Stage as TableStage, Table};

/// 出牌类玩法里，表引擎已经认识的动作。
pub fn cards_action_known(id: &str) -> bool {
    matches!(id, "bid" | "play_cards" | "pass_turn")
}

/// 这款玩法现在能不能开：有牌型、且动作都在支持范围里（卧底另算，走 v1 内核）。
pub fn cards_playable(cfg: &V2Config) -> bool {
    !cfg.patterns.is_empty() && cfg.actions.iter().all(|a| cards_action_known(&a.id))
}

/// 这一局由谁来跑。
enum Kind {
    /// 卧底：v1 内核（词、描述、投票）。
    Undercover,
    /// 出牌类：表引擎，规则全部来自配置。
    Cards(V2Config),
}

pub const HEARTBEAT_MS: i64 = 5_000;
pub const OFFLINE_MS: i64 = 15_000;
pub const AUTO_MS: i64 = 30_000;
pub const RELEASE_MS: i64 = 5 * 60_000;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LobbySeat {
    pub seat: u8,
    pub name: String,
    pub host: bool,
    pub ready: bool,
    pub online: bool,
    /// 托管中（掉线超过 30s 或主动托管）。
    pub auto: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum Msg {
    /// 客户端 → 房主：我要进房。
    Hello {
        code: String,
        name: String,
    },
    /// 房主 → 客户端：进房结果 + 完整配置（客户端要跑同一份内核做本地判定）。
    Accept {
        ok: bool,
        #[serde(default)]
        seat: Option<u8>,
        #[serde(default)]
        error: Option<String>,
        #[serde(default)]
        config: Option<Value>,
        #[serde(default)]
        hash: Option<String>,
    },
    /// 房主 → 全员：大厅状态。
    Lobby {
        seats: Vec<LobbySeat>,
        phase: String,
        #[serde(default)]
        code: String,
        /// 这间房现在选的玩法（含说明），让后来的人也看得到同一份规则。
        #[serde(default)]
        game: Value,
    },
    /// 房主 → 某座位：个人视图。
    State {
        rev: u64,
        view: Value,
        #[serde(default)]
        deadline_ms: i64,
    },
    /// 客户端 → 房主：动作。
    Cmd {
        act: Value,
    },
    /// 房主 → 全员：谁做了什么（不含私有信息，事件由 `apply` 产生）。
    Event {
        rev: u64,
        ev: Value,
    },
    /// 房主 → 某客户端：大厅里有人退出，你的座位号变了。
    Reseat {
        seat: u8,
    },
    Bye {
        reason: String,
    },
    Ping {
        ts: u64,
    },
    Pong {
        ts: u64,
    },
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

struct Member {
    name: String,
    ready: bool,
    online: bool,
    last_seen: i64,
    /// 掉线起始时刻，用于 30s 托管 / 5min 释放。
    down_since: Option<i64>,
    auto: bool,
}

pub struct Room {
    cfg: GameConfig,
    hash: String,
    code: String,
    match_seq: u32,
    members: Vec<Option<Member>>,
    state: Option<DeductionState>,
    /// 出牌类玩法的这一局。和 `state` 二选一：谁在跑由 `kind()` 决定。
    cards: Option<Table>,
    rev: u64,
    deadline_ms: i64,
    out: Vec<(Option<u8>, Msg)>,
    kernel: DeductionKernel,
    events: Vec<Value>,
    settle_reported: bool,
    /// 座位分数（与 members 同下标）。只在房间内存在，散桌即丢。
    credits: Vec<i64>,
    /// 房主设定的房间总额；0 表示按 `stake × 人数 × 3` 自动算。
    room_total: i64,
    score: Option<ScoreBook>,
    /// 上一局的分数增减，给结算页用。
    last_deltas: Vec<(u8, i64)>,
    /// 上一局用过的词对。熟人连打十局撞同一个词很尬，开局时撞了就换种子重抽。
    last_pair: Option<WordPair>,
    /// 本房当前选的玩法 id。内核只会跑 `cfg.id` 那一款，其余先能选、能看说明、不能开局。
    game_id: String,
    /// 这台设备手上真有的玩法（= 配置目录里已安装的）。空表示还没下过任何玩法。
    games: Vec<(String, crate::schema_v2::V2Config)>,
}

impl Room {
    pub fn new(cfg: GameConfig, code: String, host_name: &str, now: i64) -> Self {
        let hash = cfg.hash8();
        // 计分规则随当前玩法的 v2 配置来，开局时再取（见 `start`）。
        let score = None;
        let mut members = Vec::new();
        members.push(Some(Member {
            name: host_name.to_string(),
            ready: true,
            online: true,
            last_seen: now,
            down_since: None,
            auto: false,
        }));
        Self {
            cfg,
            hash,
            code,
            match_seq: 0,
            members,
            state: None,
            cards: None,
            rev: 0,
            deadline_ms: 0,
            out: Vec::new(),
            kernel: DeductionKernel,
            events: Vec::new(),
            settle_reported: false,
            credits: Vec::new(),
            // 默认不计分：房主开房时明确设了总分才发牌分池。
            room_total: -1,
            score,
            last_deltas: Vec::new(),
            last_pair: None,
            game_id: "undercover".to_string(),
            // 一款都不内置：玩法表只由配置目录灌进来。
            games: Vec::new(),
        }
    }

    /// 开房时设定房间总分；0 表示用配置默认（`stake × 人数 × 3`），负数表示这局不计分。
    pub fn set_room_total(&mut self, total: i64) {
        self.room_total = if total < 0 { -1 } else { total };
    }

    /// 本局开局要分的池子。房主没设就用 `stake × 人数 × 3`。
    fn pool_total(&self, seats: usize) -> i64 {
        if self.room_total > 0 {
            return self.room_total;
        }
        match &self.score {
            Some(b) => b.stake * seats as i64 * 3,
            None => 0,
        }
    }

    /// 本局词对（测试与诊断用）。
    pub fn pair(&self) -> Option<&WordPair> {
        self.state.as_ref().map(|s| &s.pair)
    }

    pub fn credits(&self) -> &[i64] {
        &self.credits
    }

    pub fn code(&self) -> &str {
        &self.code
    }

    pub fn hash(&self) -> &str {
        &self.hash
    }

    pub fn config_value(&self) -> Value {
        serde_json::to_value(&self.cfg).unwrap_or(Value::Null)
    }

    pub fn take_outbox(&mut self) -> Vec<(Option<u8>, Msg)> {
        std::mem::take(&mut self.out)
    }

    fn push(&mut self, to: Option<u8>, msg: Msg) {
        self.out.push((to, msg));
    }

    fn occupied(&self) -> Vec<u8> {
        (0..self.members.len() as u8)
            .filter(|s| self.members[*s as usize].is_some())
            .collect()
    }

    fn lobby_seats(&self) -> Vec<LobbySeat> {
        self.members
            .iter()
            .enumerate()
            .filter_map(|(i, m)| {
                m.as_ref().map(|m| LobbySeat {
                    seat: i as u8,
                    name: m.name.clone(),
                    host: i == 0,
                    ready: m.ready,
                    online: m.online,
                    auto: m.auto,
                })
            })
            .collect()
    }

    /// 当前玩法信息（含说明）。房间抬头、玩家进房时都用这一份，保证大家看到同样的规则。
    /// 换掉"本机有哪些玩法"。由 Host 开房时按配置目录灌进来；空表就是一款都没有。
    /// `show = false` 的玩法（没做完、只想留档）不进这张表：桌边看不到也选不到。
    pub fn set_games(&mut self, games: Vec<(String, crate::schema_v2::V2Config)>) {
        // 空表不清 game_id：房间还得能进人，只是开局会被 start() 挡住。
        // 哪些玩法上桌由清单决定，这里不再过滤。
        let empty = games.is_empty();
        self.games = games;
        if !empty && !self.games.iter().any(|(id, _)| *id == self.game_id) {
            self.game_id = self.games[0].0.clone();
        }
        if !self.is_playing() {
            self.broadcast_lobby();
        }
    }

    fn selected(&self) -> Option<&V2Config> {
        self.games
            .iter()
            .find(|(id, _)| *id == self.game_id)
            .map(|(_, c)| c)
    }

    /// 这一局该谁跑：出牌类走表引擎，卧底走 v1 内核，其余只有配置、开不了局。
    fn kind(&self) -> Result<Kind, String> {
        let Some(v2) = self.selected() else {
            return Err("还没有下载任何玩法".into());
        };
        if !v2.patterns.is_empty() {
            if let Some(bad) = v2
                .actions
                .iter()
                .find(|a| !cards_action_known(&a.id))
            {
                return Err(format!("{} 还没做完（缺 {} 的执行）", v2.name, bad.id));
            }
            return Ok(Kind::Cards(v2.clone()));
        }
        if v2.id == self.cfg.id {
            return Ok(Kind::Undercover);
        }
        Err(format!("{} 还没做完，先玩{}", v2.name, self.cfg.name))
    }

    /// 这一款玩法允许的人数区间；没选到玩法时退回房主配置。
    fn limits(&self) -> (u8, u8) {
        match self.selected() {
            Some(c) => (c.players.min, c.players.max),
            None => (self.cfg.players.min, self.cfg.players.max),
        }
    }

    pub fn game_info(&self) -> Value {
        // 一款都没装：别拿 v1 内置的名字冒充"当前玩法"，界面上会自相矛盾。
        if self.games.is_empty() {
            return Value::Null;
        }
        let cfg = self
            .games
            .iter()
            .find(|(id, _)| *id == self.game_id)
            .map(|(_, c)| c);
        let (name, subtitle, intro, min, max) = match cfg {
            Some(c) => (
                c.name.clone(),
                c.subtitle.clone(),
                c.intro.clone(),
                c.players.min,
                c.players.max,
            ),
            None => (self.cfg.name.clone(), String::new(), Default::default(), self.cfg.players.min, self.cfg.players.max),
        };
        json!({
            "id": self.game_id,
            "name": name,
            "subtitle": subtitle,
            "min": min,
            "max": max,
            "playable": self.kind().is_ok(),
            "intro": {
                "one_line": intro.one_line,
                "steps": intro.steps,
                "tips": intro.tips,
            },
        })
    }

    /// 大厅里换玩法。局中不许换，开局前随便换。
    pub fn select_game(&mut self, id: &str) -> Result<(), String> {
        if self.is_playing() {
            return Err("本局还没结束，打完再换".into());
        }
        if !self.games.iter().any(|(gid, _)| gid == id) {
            return Err(format!("没有这个玩法：{id}"));
        }
        if self.game_id == id {
            return Ok(());
        }
        self.game_id = id.to_string();
        self.broadcast_lobby();
        Ok(())
    }

    pub fn game_id(&self) -> &str {
        &self.game_id
    }

    pub fn broadcast_lobby(&mut self) {
        let phase = if self.state.is_some() {
            "playing"
        } else {
            "lobby"
        };
        let msg = Msg::Lobby {
            seats: self.lobby_seats(),
            phase: phase.to_string(),
            code: self.code.clone(),
            game: self.game_info(),
        };
        self.push(None, msg);
    }

    /// 新玩家进房。返回分到的座位，满了返回 Err。
    pub fn join(&mut self, name: &str, now: i64) -> Result<u8, String> {
        // 同名且已掉线的座位优先还给他：掉一次线换一个座位、旧座位还要别人替他托管，
        // 熟人局里最容易吵起来的就是这个。
        if let Some(i) = self
            .members
            .iter()
            .position(|m| m.as_ref().map(|m| m.name == name && !m.online).unwrap_or(false))
        {
            if let Some(m) = self.members[i].as_mut() {
                m.online = true;
                m.last_seen = now;
                m.down_since = None;
                m.auto = false;
            }
            self.broadcast_lobby();
            return Ok(i as u8);
        }

        let max = self.limits().1 as usize;
        let slot = (0..self.members.len())
            .find(|i| self.members[*i].is_none())
            .map(|i| i as u8);
        let seat = match slot {
            Some(s) => s,
            None if self.members.len() < max => {
                self.members.push(None);
                (self.members.len() - 1) as u8
            }
            None => return Err("房间已满".into()),
        };
        self.members[seat as usize] = Some(Member {
            name: name.to_string(),
            ready: false,
            online: true,
            last_seen: now,
            down_since: None,
            auto: false,
        });
        self.broadcast_lobby();
        Ok(seat)
    }

    pub fn leave(&mut self, seat: u8) {
        if seat as usize >= self.members.len() {
            return;
        }
        if seat == 0 {
            return; // 房主离开由上层拆房间
        }
        if self.is_playing() {
            // 局中退出：保留座位与内核下标，交给「掉线 → 托管」处理，
            // 否则角色数组会错位；等本局结算再清。
            if let Some(m) = self.members[seat as usize].as_mut() {
                m.online = false;
                m.down_since = Some(now_ms());
            }
            self.broadcast_lobby();
            return;
        }
        self.members[seat as usize] = None;
        self.broadcast_lobby();
    }

    pub fn ready(&mut self, seat: u8, ready: bool, now: i64) -> Result<(), String> {
        let m = self
            .members
            .get_mut(seat as usize)
            .and_then(|m| m.as_mut())
            .ok_or("无此座位")?;
        m.ready = ready;
        m.last_seen = now;
        self.broadcast_lobby();
        Ok(())
    }

    /// 房主点开始。人数要落在当前玩法的区间里；熟人面对面局不点准备。
    pub fn start(&mut self, now: i64) -> Result<(), String> {
        if self.is_playing() {
            return Err("本局还在进行".into());
        }
        let kind = self.kind()?;
        // 计分表跟着当前玩法的配置走；散桌即丢，不跨房。
        self.score = self
            .selected()
            .and_then(|c| ScoreBook::from_config(c));
        // 座位必须连续 0..n-1（内核按下标取角色与手牌）。大厅里有人退出会留下空洞，
        // 开局前把后面的人往前填，并逐个通知新座位号。
        let before: Vec<(u8, u8)> = self
            .occupied()
            .into_iter()
            .enumerate()
            .filter_map(|(i, s)| {
                if i as u8 != s {
                    Some((s, i as u8))
                } else {
                    None
                }
            })
            .collect();
        if !before.is_empty() {
            let mut compacted: Vec<Option<Member>> = Vec::new();
            for m in self.members.drain(..) {
                if m.is_some() {
                    compacted.push(m);
                }
            }
            self.members = compacted;
            for (old_seat, new_seat) in before {
                self.push(Some(old_seat), Msg::Reseat { seat: new_seat });
            }
        }

        let seats = self.occupied();
        let n = seats.len() as u8;
        let (min, max) = self.limits();
        if n < min {
            return Err(format!("至少需要 {min} 人"));
        }
        if n > max {
            return Err(format!("这玩法最多 {max} 人，先请人多的人退出"));
        }
        // 熟人面对面局：不做"准备"这一步，人到齐、房主点开始就开局。
        // `ready` 字段保留（协议兼容），但不再拦开局。

        self.match_seq += 1;
        let match_id = format!("{}-{}", self.code, self.match_seq);
        let mut seed = [0u8; 32];
        rand_seed(&mut seed, now, self.match_seq);

        let infos: Vec<SeatInfo> = seats
            .iter()
            .map(|s| SeatInfo {
                seat: *s,
                name: self.members[*s as usize].as_ref().unwrap().name.clone(),
                host: *s == 0,
                online: self.members[*s as usize].as_ref().unwrap().online,
            })
            .collect();

        self.last_deltas.clear();
        self.events.clear();
        self.settle_reported = false;
        self.rev += 1;

        match kind {
            Kind::Cards(cfg) => {
                let mut bytes = [0u8; 8];
                bytes.copy_from_slice(&seed[..8]);
                let mut t = Table::new(cfg, n as usize, u64::from_le_bytes(bytes));
                t.start()?;
                // 出牌类：没设总分就不计分，设了就按人头平分（余数给房主）。
                if self.room_total > 0 {
                    let total = self.room_total;
                    self.split_pool(total, n as usize);
                } else {
                    self.credits.clear();
                    self.last_deltas.clear();
                    self.settle_reported = true;
                }
                self.deadline_ms = now + self.cards_secs() * 1000;
                self.state = None;
                self.cards = Some(t);
                self.push(
                    None,
                    Msg::Event {
                        rev: self.rev,
                        ev: json!({"ev":"deal","seats":n}),
                    },
                );
            }
            Kind::Undercover => {
                let mut st = self
                    .kernel
                    .start(&self.cfg, &infos, &seed, &match_id)
                    .map_err(|e| e.to_string())?;
                // 和上一局同一个词就换个种子重抽，最多试 8 次（词库远大于 8）。
                for _ in 0..8 {
                    let repeated = self.last_pair.as_ref().map(|p| p == &st.pair).unwrap_or(false);
                    if !repeated {
                        break;
                    }
                    seed[0] = seed[0].wrapping_add(1);
                    st = self
                        .kernel
                        .start(&self.cfg, &infos, &seed, &match_id)
                        .map_err(|e| e.to_string())?;
                }
                self.last_pair = Some(st.pair.clone());
                if let Some(book) = &self.score {
                    if self.room_total < 0 {
                        // 房主选了"不计分"：这一局完全不发分。
                        self.credits.clear();
                        self.last_deltas.clear();
                        self.settle_reported = true;
                    } else {
                        let total = self.pool_total(n as usize);
                        let mut wallet = book.init(total, self.members.len(), 0);
                        // 空座位对应 0 分，保持与 members 同长
                        wallet.resize(self.members.len(), 0);
                        for (i, m) in self.members.iter().enumerate() {
                            if m.is_none() {
                                wallet[i] = 0;
                            }
                        }
                        self.credits = wallet;
                    }
                }
                self.deadline_ms = now + self.phase_secs("reveal", 8) * 1000;
                self.cards = None;
                self.state = Some(st);
                self.push(
                    None,
                    Msg::Event {
                        rev: self.rev,
                        ev: json!({"ev":"deal","seats":n}),
                    },
                );
            }
        }
        self.settle_reported = if !self.credits.is_empty() { false } else { self.settle_reported };
        self.broadcast_state();
        self.broadcast_lobby();
        Ok(())
    }

    /// 按人头平分房主设的总额，余数给房主（下标 0）。
    fn split_pool(&mut self, total: i64, seats: usize) {
        if seats == 0 || total <= 0 {
            self.credits.clear();
            return;
        }
        let each = total / seats as i64;
        let mut wallet = vec![each; seats];
        if let Some(first) = wallet.first_mut() {
            *first += total - each * seats as i64;
        }
        wallet.resize(self.members.len(), 0);
        self.credits = wallet;
    }

    /// 出牌类当前阶段的秒数（表引擎自己的阶段表）。
    fn cards_secs(&self) -> i64 {
        self.cards
            .as_ref()
            .map(|t| t.phase_sec().max(1) as i64)
            .unwrap_or(30)
    }

    /// 一局打完回大厅：清掉牌局，保留座位与准备状态（都是刚打完的人，不必再点一遍）。
    pub fn back_to_lobby(&mut self) {
        let keep = self
            .score
            .as_ref()
            .map(|b| b.keep_across_rounds)
            .unwrap_or(false);
        if !keep {
            self.credits.clear();
        }
        self.last_deltas.clear();
        self.state = None;
        self.cards = None;
        self.events.clear();
        self.settle_reported = false;
        self.deadline_ms = 0;
        for m in self.members.iter_mut() {
            if let Some(m) = m.as_mut() {
                m.ready = m.online;
                m.auto = false;
            }
        }
        self.rev += 1;
        self.broadcast_lobby();
    }

    fn phase_secs(&self, kind: &str, fallback: u32) -> i64 {
        self.cfg
            .phases
            .iter()
            .find(|p| p.kind == kind)
            .and_then(|p| p.params.get("sec").and_then(|v| v.as_i64()))
            .unwrap_or(fallback as i64)
    }

    pub fn action(&mut self, seat: u8, act: Value, now: i64) -> Result<(), String> {
        if let Some(t) = self.cards.as_mut() {
            let id = act
                .get("act")
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string();
            let cards: Vec<String> = act
                .get("cards")
                .and_then(|v| v.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|x| x.as_str().map(|s| s.to_string()))
                        .collect()
                })
                .unwrap_or_default();
            t.act(seat, &id, &cards)?;
            let left = t.hand_count(seat);
            let over = t.stage() == TableStage::Over;
            if let Some(m) = self.members.get_mut(seat as usize).and_then(|m| m.as_mut()) {
                m.last_seen = now;
                m.auto = false;
            }
            self.rev += 1;
            let ev = json!({"ev":"play","seat":seat,"act":id,"cards":cards,"left":left});
            self.events.push(ev.clone());
            self.push(
                None,
                Msg::Event {
                    rev: self.rev,
                    ev,
                },
            );
            if over {
                self.deadline_ms = 0;
                let seats = self.lobby_seats();
                let code = self.code.clone();
                self.push(
                    None,
                    Msg::Lobby {
                        seats,
                        phase: "settle".into(),
                        code,
                        game: self.game_info(),
                    },
                );
            } else {
                self.deadline_ms = now + self.cards_secs() * 1000;
            }
            self.broadcast_state();
            return Ok(());
        }
        let st = self.state.as_mut().ok_or("还没开局")?;
        let parsed: Action = serde_json::from_value(act).map_err(|e| format!("动作格式错: {e}"))?;
        let evs = self
            .kernel
            .apply(&self.cfg, st, seat, &parsed)
            .map_err(|e| e.to_string())?;
        if let Some(m) = self.members.get_mut(seat as usize).and_then(|m| m.as_mut()) {
            m.last_seen = now;
            m.auto = false;
        }
        self.rev += 1;
        for ev in &evs {
            self.events.push(json!(ev));
            self.push(
                None,
                Msg::Event {
                    rev: self.rev,
                    ev: json!(ev),
                },
            );
        }
        self.after_change(now);
        Ok(())
    }

    /// 任何状态变化后：推进 deadline、广播个人视图；若已结算则回大厅。
    fn after_change(&mut self, now: i64) {
        if self.cards.is_some() {
            self.deadline_ms = now + self.cards_secs() * 1000;
            self.broadcast_state();
            return;
        }
        let Some(st) = self.state.as_ref() else {
            return;
        };
        match st.phase {
            Phase::Reveal => self.deadline_ms = now + self.phase_secs("reveal", 8) * 1000,
            Phase::Speak => self.deadline_ms = now + self.phase_secs("speak", 45) * 1000,
            Phase::Vote => self.deadline_ms = now + self.phase_secs("vote", 30) * 1000,
            Phase::Settle => {
                self.deadline_ms = 0;
                if self
                    .state
                    .as_ref()
                    .map(|s| s.outcome.is_some())
                    .unwrap_or(false)
                {
                    let seats = self.lobby_seats();
                    let code = self.code.clone();
                    self.push(
                        None,
                        Msg::Lobby {
                            seats,
                            phase: "settle".into(),
                            code,
                            game: self.game_info(),
                        },
                    );
                }
            }
        }
        self.broadcast_state();
    }

    pub fn broadcast_state(&mut self) {
        if let Some(t) = self.cards.as_ref() {
            let rev = self.rev;
            let deadline = self.deadline_ms;
            let seats = self.occupied();
            let credits = self.credits.clone();
            let mut frames = Vec::new();
            for seat in seats {
                let mut view = t.view(seat);
                if !credits.is_empty() {
                    if let Some(obj) = view.as_object_mut() {
                        obj.insert("credits".into(), json!(credits));
                    }
                }
                frames.push((
                    Some(seat),
                    Msg::State {
                        rev,
                        view,
                        deadline_ms: deadline,
                    },
                ));
            }
            self.out.extend(frames);
            return;
        }
        let Some(st) = self.state.as_ref() else {
            return;
        };
        let seats = self.occupied();
        let rev = self.rev;
        let deadline = self.deadline_ms;
        let mut frames = Vec::new();
        for seat in seats {
            let view = self.kernel.view(&self.cfg, st, seat);
            frames.push((
                Some(seat),
                Msg::State {
                    rev,
                    view: serde_json::to_value(view).unwrap_or(Value::Null),
                    deadline_ms: deadline,
                },
            ));
        }
        self.out.extend(frames);
    }

    /// 房主每 250ms 调一次：心跳判死、超时代打、座位释放。
    pub fn tick(&mut self, now: i64) {
        let mut changed = false;
        for i in 0..self.members.len() {
            let Some(m) = self.members[i].as_mut() else {
                continue;
            };
            if m.online && now - m.last_seen > OFFLINE_MS {
                m.online = false;
                m.down_since = Some(now);
                changed = true;
            }
        }
        if changed {
            self.broadcast_lobby();
            if let Some(st) = self.state.as_mut() {
                for (i, m) in self.members.iter().enumerate() {
                    if let Some(m) = m {
                        if let Some(s) = st.seats.get_mut(i) {
                            s.online = m.online;
                        }
                    }
                }
                self.broadcast_state();
            }
        }

        // 掉线 30s → 托管
        for i in 0..self.members.len() {
            let Some(m) = self.members[i].as_mut() else {
                continue;
            };
            if !m.online && !m.auto {
                if let Some(since) = m.down_since {
                    if now - since > AUTO_MS {
                        m.auto = true;
                        changed = true;
                    }
                }
            }
        }
        if changed {
            self.broadcast_lobby();
        }

        // 掉线 5min → 释放座位
        let mut released = Vec::new();
        for (i, m) in self.members.iter().enumerate() {
            if let Some(m) = m {
                if i > 0 && m.down_since.map(|t| now - t > RELEASE_MS).unwrap_or(false) {
                    released.push(i as u8);
                }
            }
        }
        for seat in released {
            self.leave(seat);
        }

        if self.cards.is_some() {
            // 出牌类超时：有上一手就过，第一手就出最小的一张。
            if self.deadline_ms == 0 || now < self.deadline_ms {
                return;
            }
            let Some(t) = self.cards.as_ref() else { return };
            let seat = t.turn();
            let has_trick = t.last_play().is_some();
            let first = t.hand(seat).first().map(|c| c.id.clone());
            let playing = t.stage() == TableStage::Playing;
            if !playing {
                return;
            }
            let ok = if has_trick {
                self.action(seat, json!({"act":"pass_turn"}), now).is_ok()
            } else {
                match first {
                    Some(id) => self
                        .action(seat, json!({"act":"play_cards","cards":[id]}), now)
                        .is_ok(),
                    None => false,
                }
            };
            if !ok {
                // 兜底：硬跳过这个座位，别让一桌人干等。
                if let Some(t) = self.cards.as_mut() {
                    t.force_skip();
                }
                self.deadline_ms = now + self.cards_secs() * 1000;
                self.broadcast_state();
            }
            return;
        }

        if self.state.is_none() || self.deadline_ms == 0 || now < self.deadline_ms {
            return;
        }

        // 到点：按阶段代打，不依赖客户端回报。
        let Some(st) = self.state.as_ref() else {
            return;
        };
        match st.phase {
            Phase::Reveal => {
                let missing: Vec<u8> = st
                    .alive()
                    .into_iter()
                    .filter(|s| !st.seen[*s as usize])
                    .collect();
                for seat in missing {
                    let _ = self.action(seat, json!({"act":"seen"}), now);
                }
            }
            Phase::Speak => {
                if let Some(sp) = st.speaker() {
                    let _ = self.action(sp, json!({"act":"speak_done"}), now);
                }
            }
            Phase::Vote => {
                let seats = st.alive();
                let mut act = Vec::new();
                for seat in seats {
                    if st.pending[seat as usize].is_none() {
                        act.push(seat);
                    }
                }
                for seat in act {
                    let target = self
                        .state
                        .as_ref()
                        .and_then(|s| s.alive().into_iter().find(|t| *t != seat));
                    if let Some(target) = target {
                        let _ = self.action(seat, json!({"act":"vote","target":target}), now);
                    }
                }
            }
            Phase::Settle => {
                self.deadline_ms = 0;
            }
        }
    }

    pub fn heartbeat(&mut self, seat: u8, now: i64) {
        if let Some(m) = self.members.get_mut(seat as usize).and_then(|m| m.as_mut()) {
            m.last_seen = now;
            if !m.online {
                m.online = true;
                m.down_since = None;
                m.auto = false;
                self.broadcast_lobby();
                self.broadcast_state();
            }
        }
    }

    /// 统一入口：准备 / 开始 / 游戏动作。网络层只转发这一层。
    pub fn command(&mut self, seat: u8, act: Value, now: i64) -> Result<(), String> {
        let kind = act.get("act").and_then(|v| v.as_str()).unwrap_or_default();
        match kind {
            "ready" => {
                let ready = act.get("ready").and_then(|v| v.as_bool()).unwrap_or(true);
                self.ready(seat, ready, now)
            }
            "start" => {
                if seat != 0 {
                    return Err("只有房主能开始".into());
                }
                self.start(now)
            }
            _ => self.action(seat, act, now),
        }
    }

    pub fn outcome_json(&self) -> Option<Value> {
        if let Some(t) = &self.cards {
            let o = t.outcome()?;
            return Some(json!({
                "winner": o.winner,
                "reason": o.reason,
            }));
        }
        let outcome = self.state.as_ref()?.outcome.clone()?;
        Some(json!({
            "winner": outcome.winner,
            "pair": {"a": outcome.pair.a, "b": outcome.pair.b},
            "rounds": outcome.rounds,
            "civilians": outcome.civilians,
            "undercovers": outcome.undercovers,
        }))
    }

    /// 把这一局的输赢换成分数变化：赢的一方收，输的一方付，零和。
    fn apply_settlement(&mut self) {
        let Some(st) = self.state.as_ref() else {
            return;
        };
        let Some(outcome) = st.outcome.clone() else {
            return;
        };
        let Some(book) = &self.score else { return };
        if self.credits.len() != self.members.len() {
            return;
        }
        let winner_side = outcome.winner;
        let mut losers = Vec::new();
        let mut winners = Vec::new();
        for (i, role) in st.roles.iter().enumerate() {
            if self.members.get(i).map(|m| m.is_none()).unwrap_or(true) {
                continue;
            }
            let on_winner = match winner_side {
                crate::model::Side::Undercover => role.is_undercover_side(),
                crate::model::Side::Civilian => !role.is_undercover_side(),
            };
            if on_winner {
                winners.push(i as u8);
            } else {
                losers.push(i as u8);
            }
        }
        let formula = self
            .cfg
            .params
            .get("scoring_formula")
            .and_then(Value::as_str)
            .unwrap_or("stake");
        let amount = book.amount(formula, 1, 0, 0).unwrap_or(book.stake);
        self.last_deltas = book.settle(amount, &losers, &winners, &mut self.credits);
    }

    /// 出牌类结算：赢家从每个还在桌上的人手里收 `stake × 倍数`，余额不足就收到 0 为止。
    fn apply_cards_settlement(&mut self) {
        let Some(t) = &self.cards else { return };
        let Some(o) = t.outcome() else { return };
        if self.credits.len() != self.members.len() {
            return;
        }
        let amount = t.stake().max(0) * t.field("multiplier").max(1);
        let winner = o.winner as usize;
        if winner >= self.members.len() {
            return;
        }
        let mut deltas = Vec::new();
        let mut won = 0;
        for i in 0..self.members.len() {
            if i == winner || self.members[i].is_none() {
                continue;
            }
            let pay = self.credits[i].clamp(0, amount);
            self.credits[i] -= pay;
            won += pay;
            deltas.push((i as u8, -pay));
        }
        self.credits[winner] += won;
        deltas.push((winner as u8, won));
        self.last_deltas = deltas;
    }

    /// 结算只上报一次，避免房主轮询时刷屏。
    pub fn settled_view(&mut self) -> Option<Value> {
        if self.cards.is_some() {
            let mut v = self.outcome_json()?;
            if self.settle_reported {
                return None;
            }
            self.apply_cards_settlement();
            self.settle_reported = true;
            if let Some(obj) = v.as_object_mut() {
                obj.insert("credits".into(), json!(self.credits));
                obj.insert(
                    "deltas".into(),
                    json!(self
                        .last_deltas
                        .iter()
                        .map(|(s, d)| json!({"seat": s, "delta": d}))
                        .collect::<Vec<_>>()),
                );
            }
            return Some(v);
        }
        let mut v = self.outcome_json()?;
        if self.settle_reported {
            return None;
        }
        self.apply_settlement();
        self.settle_reported = true;
        if let Some(obj) = v.as_object_mut() {
            obj.insert("credits".into(), json!(self.credits));
            obj.insert(
                "deltas".into(),
                json!(self
                    .last_deltas
                    .iter()
                    .map(|(s, d)| json!({"seat": s, "delta": d}))
                    .collect::<Vec<_>>()),
            );
        }
        Some(v)
    }

    /// 给房主 UI/FFI 的聚合快照。
    pub fn snapshot(&self) -> Value {
        json!({
            "code": self.code,
            "hash": self.hash,
            "phase": if self.is_playing() { "playing" } else { "lobby" },
            "seats": self.seats_json(),
            "view": self.view_for(0),
            "outcome": self.outcome_json(),
            "deadline_ms": self.deadline_ms,
            "game": self.game_info(),
            "credits": self.credits,
            "last_deltas": self.last_deltas,
            "room_total": self.room_total,
            "rev": self.rev,
        })
    }

    pub fn view_for(&self, seat: u8) -> Option<Value> {
        if let Some(t) = &self.cards {
            let mut v = t.view(seat);
            if !self.credits.is_empty() {
                if let Some(obj) = v.as_object_mut() {
                    obj.insert("credits".into(), json!(self.credits));
                }
            }
            return Some(v);
        }
        let st = self.state.as_ref()?;
        let mut v = serde_json::to_value(self.kernel.view(&self.cfg, st, seat)).ok()?;
        if !self.credits.is_empty() {
            if let Some(obj) = v.as_object_mut() {
                obj.insert("credits".into(), json!(self.credits));
            }
        }
        Some(v)
    }

    pub fn phase(&self) -> Phase {
        if self.cards.is_some() {
            return Phase::Settle;
        }
        self.state
            .as_ref()
            .map(|s| s.phase)
            .unwrap_or(Phase::Settle)
    }

    pub fn seat_count(&self) -> usize {
        self.occupied().len()
    }

    pub fn host_seat(&self) -> u8 {
        0
    }

    pub fn events(&self) -> &[Value] {
        &self.events
    }

    pub fn is_playing(&self) -> bool {
        self.state.is_some() || self.cards.is_some()
    }

    pub fn seats_json(&self) -> Value {
        json!(self.lobby_seats())
    }
}

fn rand_seed(out: &mut [u8; 32], now: i64, seq: u32) {
    // 房主本地种子：时间 + 进程内计数，够用；不做密码学用途。
    let mut h = std::collections::hash_map::DefaultHasher::new();
    use std::hash::{Hash, Hasher};
    now.hash(&mut h);
    seq.hash(&mut h);
    std::process::id().hash(&mut h);
    let v = h.finish().to_le_bytes();
    for (i, b) in out.iter_mut().enumerate() {
        *b = v[i % v.len()] ^ (i as u8).wrapping_mul(37);
    }
}

/// 供上层查：房间里哪些座位是空的。UI 画空位用。
pub fn empty_slots(room: &Room, max: u8) -> Vec<u8> {
    let mut used: HashMap<u8, bool> = HashMap::new();
    for s in room.occupied() {
        used.insert(s, true);
    }
    (0..max).filter(|s| !used.contains_key(s)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg() -> GameConfig {
        let v2 = crate::fixtures::v2("undercover");
        GameConfig::from_v2(&v2).unwrap()
    }

    /// 大厅里装上仓库那两份：卧底（能玩）+ 斗地主（出牌类）。
    fn new_room(code: &str) -> Room {
        let mut r = Room::new(cfg(), code.into(), "房主", 0);
        r.set_games(crate::fixtures::v2_games(&["undercover", "doudizhu"]));
        r
    }

    #[test]
    fn next_round_does_not_repeat_the_same_word_pair() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.ready(1, true, 3).unwrap();
        room.ready(2, true, 3).unwrap();

        let mut seen = Vec::new();
        for round in 0..12 {
            room.start(1_000 + round * 7).unwrap();
            let pair = room.pair().expect("开局后应有词对").clone();
            if let Some(prev) = seen.last() {
                assert_ne!(&pair, prev, "第 {round} 局重复了上一局的词");
            }
            seen.push(pair);
            room.back_to_lobby();
        }
    }

    #[test]
    fn dropped_player_gets_its_seat_back_by_name() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        assert_eq!(room.join("甲", 3).unwrap(), 3, "在线同名算另一个人，不能顶掉现有座位");

        // 时间推过心跳阈值，模拟 Wi-Fi 断开
        room.tick(100_000);
        let offline = room
            .snapshot()
            .get("seats")
            .and_then(|v| v.as_array())
            .and_then(|a| {
                a.iter()
                    .find(|s| {
                        s.get("name").and_then(|v| v.as_str()) == Some("乙")
                            && s.get("online").and_then(|v| v.as_bool()) == Some(false)
                    })
                    .and_then(|s| s.get("seat").and_then(|v| v.as_u64()))
            })
            .expect("应有成员被判离线") as u8;

        let seat = room.join("乙", 100_001).unwrap();
        assert_eq!(seat, offline, "重连应回到原座位");
        let online = room
            .snapshot()
            .get("seats")
            .and_then(|v| v.as_array())
            .map(|a| {
                a.iter().any(|s| {
                    s.get("seat").and_then(|v| v.as_u64()) == Some(seat as u64)
                        && s.get("online").and_then(|v| v.as_bool()) == Some(true)
                })
            })
            .unwrap_or(false);
        assert!(online, "重连后应恢复在线");
    }

    #[test]
    fn game_can_be_switched_in_lobby_only() {
        let mut room = new_room("123456");
        assert_eq!(room.game_id(), "undercover");

        // 出牌类现在能开局了：3 人桌，斗地主要求恰好 3 人。
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.select_game("doudizhu").unwrap();
        assert_eq!(room.game_id(), "doudizhu");
        let info = room.game_info();
        assert_eq!(info["name"], "斗地主");
        assert_eq!(info["playable"], true);
        assert!(!info["intro"]["one_line"].as_str().unwrap().is_empty(), "玩法说明不该为空");
        // 3 人正好开局：每人 17 张，地主先出。
        room.start(10).unwrap();
        let v0 = room.view_for(0).expect("座位 0 应收到视图");
        assert_eq!(v0["hand"].as_array().map(|a| a.len()), Some(17));
        room.back_to_lobby();

        // 切回能玩的，开局；局中再换要被拒。
        room.select_game("undercover").unwrap();
        room.start(11).unwrap();
        assert!(room.select_game("uno").is_err(), "局中不该换玩法");
        assert_eq!(room.game_id(), "undercover");

        // 不存在的玩法直接拒。
        let mut lobby = new_room("654321");
        assert!(lobby.select_game("mahjong").is_err());
        assert_eq!(lobby.game_id(), "undercover");
    }

    #[test]
    fn credits_can_be_turned_off_per_room() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.ready(1, true, 3).unwrap();
        room.ready(2, true, 3).unwrap();
        room.set_room_total(-1);
        room.start(10).unwrap();
        assert!(room.credits().is_empty(), "不计分的房间不应有分数");
    }

    #[test]
    fn credits_are_split_on_start_and_survive_rematch() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.ready(1, true, 3).unwrap();
        room.ready(2, true, 3).unwrap();
        // 房主设总额 300
        room.set_room_total(300);
        room.start(10).unwrap();
        let c = room.credits().to_vec();
        assert_eq!(c, vec![100, 100, 100], "平分，余数给房主");
        assert_eq!(c.iter().sum::<i64>(), 300);

        // 再来一局：配置是 lobby_return=keep，分数带进下一局
        room.back_to_lobby();
        assert_eq!(room.credits(), &[100, 100, 100]);
    }

    #[test]
    fn no_pool_unless_host_sets_total() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.ready(1, true, 3).unwrap();
        room.ready(2, true, 3).unwrap();
        // 开房时没设总分：这局就没有分数池。
        room.start(10).unwrap();
        assert!(room.credits().is_empty(), "没设总分不该冒出分数");
    }

    #[test]
    fn explicit_zero_means_stake_times_seats_times_three() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.ready(1, true, 3).unwrap();
        room.ready(2, true, 3).unwrap();
        room.set_room_total(0);
        room.start(10).unwrap();
        // 显式设 0 = 按玩法默认：stake 10 × 3 人 × 3 局 = 90，平分正好 30
        assert_eq!(room.credits(), &[30, 30, 30]);
    }

    #[test]
    fn doudizhu_room_deals_and_enforces_turns() {
        let mut room = new_room("888888");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.select_game("doudizhu").unwrap();
        room.start(0).unwrap();

        // 叫分：三家轮流叫一次，之后进入出牌。
        for _ in 0..3 {
            let turn = room.view_for(0).unwrap()["turn"].as_u64().unwrap() as u8;
            room.action(turn, json!({"act":"bid"}), 1).unwrap();
        }
        let v0 = room.view_for(0).unwrap();
        assert_eq!(v0["phase"], "play", "叫完该进出牌");

        // 54 张全在手上：地主 20（含底牌），另外两家各 17。
        let counts: Vec<usize> = (0..3)
            .map(|s| room.view_for(s).unwrap()["hand"].as_array().unwrap().len())
            .collect();
        assert_eq!(counts.iter().sum::<usize>(), 54, "{counts:?}");
        assert_eq!(counts.iter().filter(|c| **c == 20).count(), 1, "只有地主拿底牌");

        // 别人的手牌只给张数，不给牌。
        assert!(v0["seats"][1].get("hand").is_none());
        assert_eq!(v0["seats"][1]["count"].as_u64(), Some(17));

        // 轮到谁，谁才能出；出自己手上最小的一张单牌。
        let turn = v0["turn"].as_u64().unwrap() as u8;
        let card = room.view_for(turn).unwrap()["hand"].as_array().unwrap()[0]["id"]
            .as_str()
            .unwrap()
            .to_string();
        assert!(room
            .action((turn + 1) % 3, json!({"act":"play_cards","cards":[card.clone()]}), 2)
            .is_err(), "没轮到的人不能出");
        room.action(turn, json!({"act":"play_cards","cards":[card]}), 2)
            .unwrap();

        // 超时不响应：房主 250ms 一跳，到点替当前人过牌，牌桌不卡死。
        room.tick(100_000);
        let after = room.view_for(0).unwrap();
        assert_eq!(after["turn"].as_u64().unwrap() as usize, (turn as usize + 2) % 3);
    }

    #[test]
    fn join_assigns_seats_and_caps_room() {
        let mut room = new_room("123456");
        for i in 0..7 {
            assert_eq!(room.join(&format!("P{i}"), 0).unwrap(), i + 1);
        }
        assert!(room.join("挤不进", 0).is_err());
        assert_eq!(room.seat_count(), 8);
    }

    #[test]
    fn back_to_lobby_clears_match_and_resets_ready() {
        let mut room = new_room("123456");
        room.join("A", 0).unwrap();
        room.join("B", 0).unwrap();
        room.ready(1, true, 0).unwrap();
        room.ready(2, true, 0).unwrap();
        room.start(0).unwrap();
        assert!(room.is_playing());
        room.back_to_lobby();
        assert!(!room.is_playing());
        assert!(room.outcome_json().is_none());
        // 在线的人保留准备状态，直接能再开一局。
        assert!(room.lobby_seats()[1].ready);
        assert!(room.start(0).is_ok(), "回大厅后应该还能再开一局");
    }

    #[test]
    fn start_only_needs_enough_players() {
        let mut room = new_room("123456");
        room.join("A", 0).unwrap();
        // 人不够：挡住。
        assert!(room.start(0).is_err());
        room.join("B", 0).unwrap();
        // 人到齐就够了，不需要谁点"准备"。
        room.start(0).unwrap();
        assert!(room.is_playing());
    }
}
