//! 房间：座次、准备、开局、心跳、超时代打、逐座位投影。
//!
//! 这里不含 socket。`Room` 只产出「发给谁、发什么」，由 `net` 层负责送达，
//! 这样房间逻辑可以在纯内存里跑测试（`tests/room_flow.rs`）。

use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::config::{GameConfig, WordPair};
use crate::board::{BoardGame, Stage as BoardStage};
use crate::deduction::DeductionKernel;
use crate::engine::ScoreBook;
use crate::model::*;
use crate::schema_v2::V2Config;
use crate::ladder::Ladder;
use crate::poker::Poker;
use crate::table::{Stage as TableStage, Table};

/// 出牌类玩法里，表引擎已经认识的动作。
pub fn cards_action_known(id: &str) -> bool {
    matches!(
        id,
        "bid" | "play_cards" | "pass_turn" | "play_card" | "draw_one" | "call_uno"
    )
}

/// 这款玩法现在能不能开：有牌型、且动作都在支持范围里（卧底另算，走 v1 内核）。
pub fn cards_playable(cfg: &V2Config) -> bool {
    !cfg.patterns.is_empty() && cfg.actions.iter().all(|a| cards_action_known(&a.id))
}

/// 一份配置到底能不能开：列表页和房间用同一个判定，别两处各说各话。
pub fn config_playable(cfg: &V2Config) -> bool {
    if cfg.extra.get("ladder").is_some() || cfg.extra.get("poker").is_some() {
        return true;
    }
    if cfg.board.is_some() {
        return crate::board::board_playable(cfg);
    }
    if !cfg.patterns.is_empty() {
        return cards_playable(cfg);
    }
    true
}

/// 这一局由谁来跑。
enum Kind {
    /// 卧底：v1 内核（词、描述、投票）。
    Undercover,
    /// 出牌类：表引擎，规则全部来自配置。
    Cards(V2Config),
    /// 棋盘类（海战棋…）：棋盘引擎，规则全部来自配置的 `board` 段。
    Board(V2Config),
    /// 接龙类：链引擎，参数来自配置的 `ladder` 段。
    Ladder(V2Config),
    /// 扑克类（底牌 + 公共牌 + 下注轮）：参数来自配置的 `poker` 段。
    Poker(V2Config),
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
    /// 自己按了「暂停」，界面不在牌桌上。
    #[serde(default)]
    pub paused: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum Msg {
    /// 客户端 → 房主：我要进房。
    Hello {
        code: String,
        name: String,
        /// 本机设备 id。有网时同一条链路可能同时走 TCP 和直连，
        /// 房主靠它认出「这是同一个人」，不会让他占两个座位。
        /// 老版本不带这个字段，缺省为空串。
        #[serde(default)]
        device: String,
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

#[derive(Clone, Serialize, Deserialize)]
struct Member {
    name: String,
    ready: bool,
    online: bool,
    last_seen: i64,
    /// 掉线起始时刻，用于 30s 托管 / 5min 释放。
    down_since: Option<i64>,
    auto: bool,
    /// 临时挂起：人在，但界面收起来了（去看消息）。计时器跟着停。
    #[serde(default)]
    paused: bool,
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
    /// 棋盘类玩法的这一局。以下几项互斥。
    board: Option<BoardGame>,
    /// 憋七这类链接龙。
    ladder: Option<Ladder>,
    /// 扑克类（底牌 + 公共牌 + 下注轮）。
    poker: Option<Poker>,
    rev: u64,
    deadline_ms: i64,
    /// 有人挂起时的时刻；None = 没人暂停。恢复时把 deadline 顺延这段。
    paused_at: Option<i64>,
    out: Vec<(Option<u8>, Msg)>,
    kernel: DeductionKernel,
    events: Vec<Value>,
    settle_reported: bool,
    /// 座位分数（与 members 同下标）。只在房间内存在，散桌即丢。
    credits: Vec<i64>,
    /// 每局底分：输家每人付这么多给赢家。负数 = 这局不计分。
    room_total: i64,
    /// 每人开局时的初始积分（房间内累计，散桌清零）。
    start_credits: i64,
    score: Option<ScoreBook>,
    /// 上一局的分数增减，给结算页用。
    last_deltas: Vec<(u8, i64)>,
    /// 上一局用过的词对。熟人连打十局撞同一个词很尬，开局时撞了就换种子重抽。
    last_pair: Option<WordPair>,
    /// 本房当前选的玩法 id。内核只会跑 `cfg.id` 那一款，其余先能选、能看说明、不能开局。
    game_id: String,
    /// 这台设备手上真有的玩法（= 配置目录里已安装的）。空表示还没下过任何玩法。
    games: Vec<(String, crate::schema_v2::V2Config)>,
    /// 上一次被拒的操作说了什么。界面拿它当 toast，别再让"点了没反应"复现。
    pub notice: Option<String>,
}

/// 落盘用的房间快照：够把「正在打的那一局」原样接回来。
/// 不含网络连接（成员一律先按掉线处理，回来按名字认领原座位）。
#[derive(Serialize, Deserialize)]
pub struct RoomSnap {
    pub code: String,
    pub game_id: String,
    pub members: Vec<Option<Member>>,
    pub credits: Vec<i64>,
    pub room_total: i64,
    pub start_credits: i64,
    pub rev: u64,
    pub deadline_ms: i64,
    /// 有人挂起时的时间戳：恢复后要继续停表，不然倒计时会趁 App 被杀偷偷跑掉。
    #[serde(default)]
    pub paused_at: Option<i64>,
    pub settle_reported: bool,
    pub match_seq: u32,
    pub last_deltas: Vec<(u8, i64)>,
    pub last_pair: Option<WordPair>,
    pub state: Option<DeductionState>,
    pub cards: Option<Table>,
    pub board: Option<crate::board::BoardGame>,
    #[serde(default)]
    pub ladder: Option<Ladder>,
    #[serde(default)]
    pub poker: Option<Poker>,
    pub score: Option<ScoreBook>,
    pub events: Vec<Value>,
}

impl Room {
    /// 打一份快照（房主 app 被系统杀掉后靠它恢复）。
    pub fn dump(&self) -> Value {
        let snap = RoomSnap {
            code: self.code.clone(),
            game_id: self.game_id.clone(),
            members: self.members.clone(),
            credits: self.credits.clone(),
            room_total: self.room_total,
            start_credits: self.start_credits,
            rev: self.rev,
            deadline_ms: self.deadline_ms,
            paused_at: self.paused_at,
            settle_reported: self.settle_reported,
            match_seq: self.match_seq,
            last_deltas: self.last_deltas.clone(),
            last_pair: self.last_pair.clone(),
            state: self.state.clone(),
            cards: self.cards.clone(),
            board: self.board.clone(),
            ladder: self.ladder.clone(),
            poker: self.poker.clone(),
            score: self.score.clone(),
            events: self.events.clone(),
        };
        serde_json::to_value(snap).unwrap_or(Value::Null)
    }

    /// 用快照接回房间：房间码、玩法、每个座位的分数与正在打的那一局全部还原。
    /// 恢复出来的成员先算掉线，谁回来按名字认领座位。
    pub fn restore(cfg: GameConfig, snap: Value, host_name: &str, now: i64) -> Result<Self, String> {
        let snap: RoomSnap =
            serde_json::from_value(snap).map_err(|e| format!("房间快照读不懂：{e}"))?;
        let mut room = Room::new(cfg, snap.code.clone(), host_name, now);
        room.code = snap.code;
        room.game_id = snap.game_id;
        room.credits = snap.credits;
        room.room_total = snap.room_total;
        room.start_credits = snap.start_credits;
        room.rev = snap.rev;
        room.deadline_ms = snap.deadline_ms;
        room.settle_reported = snap.settle_reported;
        room.match_seq = snap.match_seq;
        room.last_deltas = snap.last_deltas;
        room.last_pair = snap.last_pair;
        room.state = snap.state;
        room.cards = snap.cards;
        room.board = snap.board;
        room.ladder = snap.ladder;
        room.poker = snap.poker;
        room.score = snap.score;
        room.events = snap.events;
        // 座位：房主自己算在线，其余先按掉线处理，30 秒后自动托管。
        let mut members = snap.members;
        // 只有开了分数池的房间才有每人分数，别给临时的局凭空造出积分。
        if !room.credits.is_empty() && members.len() > room.credits.len() {
            room.credits.resize(members.len(), room.start_credits);
        }
        for (i, m) in members.iter_mut().enumerate() {
            if let Some(m) = m {
                m.online = i == 0;
                m.down_since = if i == 0 { None } else { Some(now) };
                m.last_seen = now;
                m.auto = i != 0;
                if i == 0 {
                    m.name = host_name.to_string();
                }
            }
        }
        // 暂停时钟跟座位上的暂停标记必须一致：有人挂着就继续停表，
        // 没人挂着（快照里标记丢了）就别留一个假的暂停时刻。
        let any_paused = members.iter().flatten().any(|m| m.paused);
        room.paused_at = if any_paused {
            Some(snap.paused_at.unwrap_or(now))
        } else {
            None
        };
        room.members = members;
        Ok(room)
    }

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
            paused: false,
        }));
        Self {
            cfg,
            hash,
            code,
            match_seq: 0,
            members,
            state: None,
            cards: None,
            board: None,
            ladder: None,
            poker: None,
            rev: 0,
            deadline_ms: 0,
            paused_at: None,
            out: Vec::new(),
            kernel: DeductionKernel,
            events: Vec::new(),
            settle_reported: false,
            credits: Vec::new(),
            // 默认不计分：房主开房时明确设了底分才记账。
            room_total: -1,
            start_credits: 0,
            score,
            last_deltas: Vec::new(),
            last_pair: None,
            game_id: "undercover".to_string(),
            // 一款都不内置：玩法表只由配置目录灌进来。
            games: Vec::new(),
            notice: None,
        }
    }

    /// 开房时设定「每局基础分」：输家每人付这么多给赢家。0/负数 = 这局不计分。
    ///
    /// 早期版本这里是「房间总分池、开局平分」，熟人局里一人输一把就没了，
    /// 改成每局结算的底分，账本只累计净输赢（可以为负）。
    pub fn set_room_total(&mut self, total: i64) {
        self.room_total = if total <= 0 { -1 } else { total };
    }

    /// 每局基础分；0 表示不计分。
    pub fn stake(&self) -> i64 {
        self.room_total.max(0)
    }

    /// 每人初始积分（开局按这个发，之后每局按底分流动）。
    pub fn set_start_credits(&mut self, credits: i64) {
        self.start_credits = credits.max(0);
    }

    pub fn start_credits(&self) -> i64 {
        self.start_credits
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

    /// 房主关房：先跟每个人道个别，别让人干等一个"连接断了"。
    pub fn farewell(&mut self, reason: &str) {
        self.push(
            None,
            Msg::Bye {
                reason: reason.to_string(),
            },
        );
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
                    paused: m.paused,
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
        // 同一批玩法重灌（每次切换都会调一次）：内容没变就别重建、别广播，
        // 否则大厅会跟着抖一下，看起来像"点了没反应"。
        if !empty
            && games.len() == self.games.len()
            && games.iter().zip(self.games.iter()).all(|((a, _), (b, _))| a == b)
        {
            return;
        }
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

    /// 这一局该谁跑：出牌类走表引擎，棋盘类走棋盘引擎，卧底走 v1 内核，
    /// 其余只有配置、开不了局。
    fn kind(&self) -> Result<Kind, String> {
        let Some(v2) = self.selected() else {
            return Err("还没有下载任何玩法".into());
        };
        if v2.extra.get("ladder").is_some() {
            return Ok(Kind::Ladder(v2.clone()));
        }
        if v2.extra.get("poker").is_some() {
            return Ok(Kind::Poker(v2.clone()));
        }
        if v2.board.is_some() {
            if !crate::board::board_playable(v2) {
                return Err(format!("{} 里有引擎还不认识的动作", v2.name));
            }
            return Ok(Kind::Board(v2.clone()));
        }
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
                "ranks": intro.ranks,
            },
        })
    }

    /// 大厅里换玩法。局中不许换，开局前随便换。
    pub fn select_game(&mut self, id: &str) -> Result<(), String> {
        let r = self.select_game_inner(id);
        match &r {
            Ok(()) => self.notice = None,
            Err(e) => self.notice = Some(e.clone()),
        }
        r
    }

    fn select_game_inner(&mut self, id: &str) -> Result<(), String> {
        if !self.games.iter().any(|(gid, _)| gid == id) {
            return Err(format!("没有这个玩法：{id}"));
        }
        if self.game_id == id {
            return Ok(());
        }
        // 局中换玩法：先把这一局收掉回大厅再换，别让人对着点不动的菜单。
        if self.is_playing() {
            self.back_to_lobby();
        }
        self.game_id = id.to_string();
        self.broadcast_lobby();
        Ok(())
    }

    pub fn game_id(&self) -> &str {
        &self.game_id
    }

    pub fn broadcast_lobby(&mut self) {
        let phase = if self.is_playing() {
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
            paused: false,
        });
        // 房间已经在记账：新来的补一份初始分，别让他一进来就是 0。
        if !self.credits.is_empty() {
            self.credits.resize(self.members.len(), 0);
            if self.credits[seat as usize] == 0 {
                self.credits[seat as usize] = self.start_credits;
            }
        }
        self.broadcast_lobby();
        Ok(seat)
    }

    /// 临时挂起（人还在，只是切出去看消息）：计时器一起停，别人能看到「暂停」。
    /// 最后一个挂起的人回来时才把 deadline 顺延，避免来回切把倒计时吃掉。
    pub fn set_paused(&mut self, seat: u8, on: bool, now: i64) {
        let Some(m) = self.members.get_mut(seat as usize).and_then(|m| m.as_mut()) else {
            return;
        };
        if m.paused == on {
            return;
        }
        let name = m.name.clone();
        m.paused = on;
        m.last_seen = now;
        let any_paused = self
            .members
            .iter()
            .flatten()
            .any(|m| m.paused);
        if any_paused {
            if self.paused_at.is_none() {
                self.paused_at = Some(now);
            }
        } else if let Some(at) = self.paused_at.take() {
            if self.deadline_ms > 0 {
                self.deadline_ms += now - at;
            }
        }
        self.rev += 1;
        // 别人得知道他是暂时离桌、不是掉线：给一句人话提示。
        self.push(
            None,
            Msg::Event {
                rev: self.rev,
                ev: json!({
                    "ev": if on { "pause" } else { "resume" },
                    "seat": seat,
                    "name": name,
                }),
            },
        );
        if seat != 0 {
            self.notice = Some(if on {
                format!("{name} 暂时离桌了")
            } else {
                format!("{name} 回来了")
            });
        }
        self.broadcast_lobby();
        if self.is_playing() {
            self.broadcast_state();
        }
    }

    /// 没人挂着了：把暂停这段从 deadline 里还回去。
    fn resume_clock_if_idle(&mut self) {
        let any = self.members.iter().flatten().any(|m| m.paused);
        if any {
            return;
        }
        if let Some(at) = self.paused_at.take() {
            if self.deadline_ms > 0 {
                self.deadline_ms += now_ms() - at;
            }
        }
    }

    /// 现在挂着的人（座位号）。
    fn inject_pause(&self, view: &mut Value) {
        if let Some(obj) = view.as_object_mut() {
            obj.insert("paused".into(), json!(self.paused_seats()));
            obj.insert(
                "paused_ms".into(),
                json!(self.paused_at.map(|at| now_ms() - at).unwrap_or(0)),
            );
            // 牌桌视图自身不带大厅座位，谁暂停、谁掉线就更新不了头像状态。
            // 顺手塞一份座位表，各端按它刷头像。
            obj.insert("members".into(), json!(self.lobby_seats()));
        }
    }

    fn paused_seats(&self) -> Vec<u8> {
        self.members
            .iter()
            .enumerate()
            .filter_map(|(i, m)| m.as_ref().filter(|m| m.paused).map(|_| i as u8))
            .collect()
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
            let name = self.members[seat as usize]
                .as_ref()
                .map(|m| m.name.clone())
                .unwrap_or_default();
            if let Some(m) = self.members[seat as usize].as_mut() {
                m.online = false;
                m.down_since = Some(now_ms());
                // 人走了就别一直挂着「暂停」，否则整桌时钟都停着。
                let was_paused = std::mem::replace(&mut m.paused, false);
                if was_paused {
                    self.resume_clock_if_idle();
                }
            }
            // 局中走人：牌桌上其他人得马上看到，不然还以为在等他出牌。
            self.push(
                None,
                Msg::Event {
                    rev: self.rev,
                    ev: json!({"ev":"left","seat":seat,"name":name}),
                },
            );
            self.notice = Some(format!("{name} 离开了牌桌"));
            self.broadcast_lobby();
            if self.is_playing() {
                self.broadcast_state();
            }
            return;
        }
        let (was_paused, name) = self.members[seat as usize]
            .as_ref()
            .map(|m| (m.paused, m.name.clone()))
            .unwrap_or((false, String::new()));
        self.members[seat as usize] = None;
        if !name.is_empty() {
            self.push(
                None,
                Msg::Event {
                    rev: self.rev,
                    ev: json!({"ev":"left","seat":seat,"name":name}),
                },
            );
            self.notice = Some(format!("{name} 离开了房间"));
        }
        if was_paused {
            self.resume_clock_if_idle();
        }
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
            let mut purse: Vec<i64> = Vec::new();
            let old_credits = std::mem::take(&mut self.credits);
            for (i, m) in self.members.drain(..).enumerate() {
                if m.is_some() {
                    compacted.push(m);
                    purse.push(old_credits.get(i).copied().unwrap_or(0));
                }
            }
            self.members = compacted;
            self.credits = purse;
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
                self.prime_credits();
                self.deadline_ms = now + self.cards_secs() * 1000;
                self.state = None;
                self.cards = Some(t);
                self.board = None;
                self.push(
                    None,
                    Msg::Event {
                        rev: self.rev,
                        ev: json!({"ev":"deal","seats":n}),
                    },
                );
            }
            Kind::Board(cfg) => {
                let mut bytes = [0u8; 8];
                bytes.copy_from_slice(&seed[..8]);
                let mut b = BoardGame::new(cfg, n as usize, u64::from_le_bytes(bytes));
                b.start()?;
                self.prime_credits();
                self.deadline_ms = now + b.phase_sec() as i64 * 1000;
                self.state = None;
                self.cards = None;
                self.board = Some(b);
                self.push(
                    None,
                    Msg::Event {
                        rev: self.rev,
                        ev: json!({"ev":"deal","seats":n}),
                    },
                );
            }
            Kind::Ladder(cfg) => {
                let mut bytes = [0u8; 8];
                bytes.copy_from_slice(&seed[..8]);
                let mut g = Ladder::new(&cfg, n as usize, u64::from_le_bytes(bytes));
                g.start()?;
                self.prime_credits();
                self.deadline_ms = now + 45_000;
                self.state = None;
                self.cards = None;
                self.board = None;
                self.poker = None;
                self.ladder = Some(g);
                self.push(
                    None,
                    Msg::Event {
                        rev: self.rev,
                        ev: json!({"ev":"deal","seats":n}),
                    },
                );
            }
            Kind::Poker(cfg) => {
                let mut bytes = [0u8; 8];
                bytes.copy_from_slice(&seed[..8]);
                let mut g = Poker::new(&cfg, n as usize, u64::from_le_bytes(bytes));
                g.start()?;
                self.prime_credits();
                self.deadline_ms = now + 30_000;
                self.state = None;
                self.cards = None;
                self.board = None;
                self.ladder = None;
                self.poker = Some(g);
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
                self.prime_credits();
                self.deadline_ms = now + self.phase_secs("reveal", 8) * 1000;
                self.cards = None;
                self.board = None;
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

    /// 开局发伞下的分：第一局每人一份初始积分，之后沿用房间账本，
    /// 只有新搬进来的座位补一份。没设底分就完全不计分。
    fn prime_credits(&mut self) {
        if self.room_total > 0 {
            let start = self.start_credits;
            self.credits.resize(self.members.len(), start);
            for (i, m) in self.members.iter().enumerate() {
                if m.is_none() {
                    self.credits[i] = 0;
                }
            }
            self.last_deltas.clear();
            self.settle_reported = false;
        } else {
            self.credits.clear();
            self.last_deltas.clear();
            self.settle_reported = true;
        }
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
        // 房间账本跨局保留：熟人连打几局，积分要累着看，散桌才清零。
        self.last_deltas.clear();
        self.state = None;
        self.cards = None;
        self.board = None;
        self.ladder = None;
        self.poker = None;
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

    /// 有人动了手之后的统一收尾：记心跳、推事件、按是否结束重启倒计时、广播牌桌。
    fn after_table_move(&mut self, seat: u8, _id: &str, over: bool, now: i64, _secs: i64, ev: Value) {
        if let Some(m) = self.members.get_mut(seat as usize).and_then(|m| m.as_mut()) {
            m.last_seen = now;
            m.auto = false;
        }
        self.rev += 1;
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
            self.deadline_ms = now + _secs * 1000;
        }
        self.broadcast_state();
    }

    pub fn action(&mut self, seat: u8, act: Value, now: i64) -> Result<(), String> {
        if self.board.is_some() {
            let id = act
                .get("act")
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string();
            let (over, secs) = {
                let b = self.board.as_mut().expect("刚查过");
                match id.as_str() {
                    // 布阵期两个便手：摆歪了清空重摆、懒得摆就一键铺。
                    "reset_deploy" => b.reset_deploy(seat)?,
                    "auto_deploy" => b.auto_deploy(seat)?,
                    _ => b.act(seat, &act)?,
                }
                (b.stage() == BoardStage::Over, b.phase_sec() as i64)
            };
            if let Some(m) = self.members.get_mut(seat as usize).and_then(|m| m.as_mut()) {
                m.last_seen = now;
                m.auto = false;
            }
            self.rev += 1;
            let ev = json!({"ev":"board","seat":seat,"act":id});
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
                self.deadline_ms = now + secs * 1000;
            }
            self.broadcast_state();
            return Ok(());
        }
        if self.ladder.is_some() {
            let id = act
                .get("act")
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string();
            let card = act
                .get("card")
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string();
            let left;
            let over = {
                let g = self.ladder.as_mut().expect("刚查过");
                match id.as_str() {
                    "play" => g.play(seat, &card)?,
                    "draw" => g.draw(seat)?,
                    "pass" => g.pass(seat)?,
                    other => return Err(format!("不认识的动作 {other}")),
                }
                left = g.view(seat)["hand"].as_array().map(|a| a.len()).unwrap_or(0);
                g.stage() == TableStage::Over
            };
            self.after_table_move(
                seat,
                &id,
                over,
                now,
                45,
                json!({"ev":"ladder","seat":seat,"act":id,"left":left}),
            );
            return Ok(());
        }
        if self.poker.is_some() {
            let id = act
                .get("act")
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string();
            let arg = act.get("amount").and_then(|v| v.as_i64()).unwrap_or(0);
            let over = {
                let g = self.poker.as_mut().expect("刚查过");
                g.act(seat, &id, arg)?;
                g.stage() == TableStage::Over
            };
            self.after_table_move(
                seat,
                &id,
                over,
                now,
                30,
                json!({"ev":"poker","seat":seat,"act":id,"amount":arg}),
            );
            return Ok(());
        }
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
            t.act_opt(seat, &id, &cards, &act)?;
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
        if let Some(b) = self.board.as_ref() {
            let rev = self.rev;
            let deadline = self.deadline_ms;
            let seats = self.occupied();
            let credits = self.credits.clone();
            let mut frames = Vec::new();
            for seat in seats {
                let mut view = b.view(seat);
                self.inject_pause(&mut view);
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
        if let Some(g) = self.ladder.as_ref() {
            let rev = self.rev;
            let deadline = self.deadline_ms;
            let seats = self.occupied();
            let credits = self.credits.clone();
            let deltas: Vec<serde_json::Value> = self
                .last_deltas
                .iter()
                .map(|(s, d)| json!({"seat": s, "delta": d}))
                .collect();
            let mut frames = Vec::new();
            for seat in seats {
                let mut view = g.view(seat);
                self.inject_pause(&mut view);
                if let Some(obj) = view.as_object_mut() {
                    if !credits.is_empty() {
                        obj.insert("credits".into(), json!(credits));
                    }
                    // 结算帧要把每家增减一起推给客人，不然客人端没法飞分。
                    if !deltas.is_empty() {
                        obj.insert("deltas".into(), json!(deltas));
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
        if let Some(h) = self.poker.as_ref() {
            let rev = self.rev;
            let deadline = self.deadline_ms;
            let seats = self.occupied();
            let credits = self.credits.clone();
            let deltas: Vec<serde_json::Value> = self
                .last_deltas
                .iter()
                .map(|(s, d)| json!({"seat": s, "delta": d}))
                .collect();
            let mut frames = Vec::new();
            for seat in seats {
                let mut view = h.view(seat);
                self.inject_pause(&mut view);
                if let Some(obj) = view.as_object_mut() {
                    if !credits.is_empty() {
                        obj.insert("credits".into(), json!(credits));
                    }
                    // 结算帧要把每家增减一起推给客人，不然客人端没法飞分。
                    if !deltas.is_empty() {
                        obj.insert("deltas".into(), json!(deltas));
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
        if let Some(t) = self.cards.as_ref() {
            let rev = self.rev;
            let deadline = self.deadline_ms;
            let seats = self.occupied();
            let credits = self.credits.clone();
            let mut frames = Vec::new();
            for seat in seats {
                let mut view = t.view(seat);
                self.inject_pause(&mut view);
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
            let mut value = serde_json::to_value(view).unwrap_or(Value::Null);
            self.inject_pause(&mut value);
            frames.push((
                Some(seat),
                Msg::State {
                    rev,
                    view: value,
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
            // 座位 0 是房主自己：他没客户端连着，靠 15 秒没心跳判死会把自己判掉线。
            if i == 0 {
                if let Some(Some(m)) = self.members.get_mut(0) {
                    m.last_seen = now;
                    if !m.online {
                        m.online = true;
                    }
                }
                continue;
            }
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
            let gone: Vec<(u8, String)> = self
                .members
                .iter()
                .enumerate()
                .filter_map(|(i, m)| {
                    m.as_ref()
                        .filter(|m| !m.online && m.down_since.map(|t| now - t <= 2_000).unwrap_or(false))
                        .map(|m| (i as u8, m.name.clone()))
                })
                .collect();
            for (seat, name) in gone {
                self.push(
                    None,
                    Msg::Event {
                        rev: self.rev,
                        ev: json!({"ev":"offline","seat":seat,"name":name}),
                    },
                );
                self.notice = Some(format!("{name} 掉线了，30 秒后自动托管"));
            }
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

        // 有人挂起：时钟停住，托管也先不动手。
        if self.paused_at.is_some() {
            return;
        }

        // 棋类不代打：超时只更新 deadline（界面拿来显示），绝不替人落子。
        // 面对面下棋本来就是商量着来，代打一子可能直接把棋局搞死。
        if self.board.is_some() {
            return;
        }
        // 憋七/德州：到点替当前这人动一手（能接就接、接不上就过；能过牌就过、不然跟注）。
        if self.ladder.is_some() || self.poker.is_some() {
            // 已经打完的局不要再自动动作：auto_move 会返回 None，然后被当成"过牌"重试。
            let over = if let Some(g) = &self.ladder {
                g.result().is_some()
            } else if let Some(g) = &self.poker {
                g.stage() != crate::table::Stage::Playing
            } else {
                false
            };
            if over {
                return;
            }
            if self.deadline_ms == 0 || now < self.deadline_ms {
                return;
            }
            let seat = if let Some(g) = &self.ladder {
                g.turn()
            } else if let Some(g) = &self.poker {
                g.turn()
            } else {
                return;
            };
            let act = if let Some(g) = &self.ladder {
                match g.auto_move() {
                    Some((id, opts)) => {
                        let mut v = json!({"act": id});
                        if let Some(card) = opts.get("card") {
                            v["card"] = card.clone();
                        }
                        v
                    }
                    None => json!({"act":"pass"}),
                }
            } else if let Some(g) = &self.poker {
                match g.auto_move() {
                    Some((id, _)) => json!({"act": id}),
                    None => json!({"act":"check"}),
                }
            } else {
                return;
            };
            let _ = self.action(seat, act, now);
            if self.deadline_ms == 0 {
                self.deadline_ms = now + 30_000;
            }
            return;
        }
        if self.cards.is_some() {
            if self.deadline_ms == 0 || now < self.deadline_ms {
                return;
            }
            let Some(t) = self.cards.as_ref() else { return };
            let seat = t.turn();
            let auto = t.auto_move();
            let has_trick = t.last_play().is_some();
            let first = t.hand(seat).first().map(|c| c.id.clone());
            let playing = t.stage() == TableStage::Playing;
            if !playing {
                return;
            }
            let ok = if let Some((id, cards, opts)) = auto {
                if id == "skip" {
                    false
                } else {
                    // 托管给的附加参数（UNO 的选色、斗地主的叫分）要原样带给引擎。
                    let mut act = json!({"act": id, "cards": cards});
                    if let (Some(src), Some(dst)) = (opts.as_object(), act.as_object_mut()) {
                        for (k, v) in src {
                            dst.insert(k.clone(), v.clone());
                        }
                    }
                    self.action(seat, act, now).is_ok()
                }
            } else if has_trick {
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
                let sp = st.speaker();
                let ok = sp
                    .map(|s| self.action(s, json!({"act":"speak_done"}), now).is_ok())
                    .unwrap_or(false);
                if !ok {
                    // 说话人掉线后内核会拒收他的动作，这里硬跳一位，
                    // 否则整桌人在「听某人描述」上无限等下去。
                    self.force_skip_speaker(now);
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
        let r = self.command_inner(seat, act, now);
        // 被拒的动作要能被看到：出牌不合法、还没轮到你，光在日志里没人知道。
        // 动作一旦成功就把它清掉，否则每轮快照都会把它带回去，界面上一直挂着。
        match &r {
            Ok(()) => self.notice = None,
            Err(e) => self.notice = Some(e.clone()),
        }
        r
    }

    fn command_inner(&mut self, seat: u8, act: Value, now: i64) -> Result<(), String> {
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
            "pause" => {
                let on = act.get("paused").and_then(|v| v.as_bool()).unwrap_or(true);
                self.set_paused(seat, on, now);
                Ok(())
            }
            "set_speaker" => self.set_speaker(seat, act, now),
            "end_speak" => self.end_speak(seat, now),
            _ => self.action(seat, act, now),
        }
    }

    /// 房主手动指定下一位发言人：面对面局里常有人抢话、有人走神，
    /// 与其等 45 秒超时，不如房主点了名就换。
    fn set_speaker(&mut self, seat: u8, act: Value, now: i64) -> Result<(), String> {
        if seat != 0 {
            return Err("只有房主能指定发言人".into());
        }
        let target = act
            .get("target")
            .and_then(Value::as_u64)
            .ok_or("缺少 target")? as u8;
        let secs = self.phase_secs("speak", 45);
        let st = self.state.as_mut().ok_or("还没开局")?;
        if st.phase != Phase::Speak {
            return Err("现在不是描述阶段".into());
        }
        if !st.alive().contains(&target) {
            return Err("这个人已经出局".into());
        }
        let idx = st
            .order
            .iter()
            .position(|s| *s == target)
            .ok_or("没有这个座位")?;
        st.turn_idx = idx;
        self.rev += 1;
        self.deadline_ms = now + secs * 1000;
        self.broadcast_state();
        Ok(())
    }

    /// 房主替当前发言人收尾（"说完了"）。
    fn end_speak(&mut self, seat: u8, now: i64) -> Result<(), String> {
        if seat != 0 {
            return Err("只有房主能结束发言".into());
        }
        let sp = self
            .state
            .as_ref()
            .and_then(|s| s.speaker())
            .ok_or("现在不是描述阶段")?;
        self.action(sp, json!({"act":"speak_done"}), now)
    }

    /// 说话人已经说不出来（掉线 / 内核拒收）时，硬把他跳过，别把一桌人锁死。
    fn force_skip_speaker(&mut self, now: i64) {
        let evs = {
            let Some(st) = self.state.as_mut() else { return };
            crate::deduction::skip_speaker(st)
        };
        if evs.is_empty() {
            return;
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
        self.broadcast_state();
    }

    pub fn outcome_json(&self) -> Option<Value> {
        if let Some(g) = &self.ladder {
            return g.outcome_json();
        }
        if let Some(g) = &self.poker {
            return g.outcome_json();
        }
        if let Some(b) = &self.board {
            let o = b.outcome()?;
            return Some(json!({
                "winner": o.winner,
                "reason": o.reason,
                "side": Value::Null,
            }));
        }
        if let Some(t) = &self.cards {
            let o = t.outcome()?;
            // side 是斗地主这类分阵营玩法的胜负归属（landlord / farmer），
            // 出牌类结算要靠它决定谁付谁收。
            return Some(json!({
                "winner": o.winner,
                "reason": o.reason,
                "side": o.side,
            }));
        }
        let outcome = self.state.as_ref()?.outcome.clone()?;
        Some(json!({
            "winner": outcome.winner,
            "pair": {"a": outcome.pair.a, "b": outcome.pair.b},
            "rounds": outcome.rounds,
            // 名单留给揭晓用，人数单列一份，前端不用数数组。
            "civilians": outcome.civilians,
            "undercovers": outcome.undercovers,
            "civilian_count": outcome.civilians.len(),
            "undercover_count": outcome.undercovers.len(),
        }))
    }

    /// 把这一局的输赢换成分数变化：每个输家付 `stake`，总额平分给赢家。
    ///
    /// 熟人局不做余额上限，账本允许为负；赢家不止一个时按人头均分，余数给第一个赢家。
    fn apply_settlement(&mut self) {
        let Some(st) = self.state.as_ref() else {
            return;
        };
        let Some(outcome) = st.outcome.clone() else {
            return;
        };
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
        self.settle_zero_sum(&winners, &losers);
    }

    /// 零和结算：输家每人 −stake，赢家均分（余数给第一个赢家）。
    /// `losers` 里同一个座位可以出现两次（斗地主里地主一个人付两家的钱）。
    fn settle_zero_sum(&mut self, winners: &[u8], losers: &[u8]) {
        self.last_deltas.clear();
        let stake = self.stake();
        if stake <= 0 || winners.is_empty() || losers.is_empty() {
            return;
        }
        if self.credits.len() != self.members.len() {
            self.credits = vec![0; self.members.len()];
        }
        // 同一个座位付多次（地主一付二）要合并成一行，客户端按座位建字典，重复 key 会炸。
        let mut acc: std::collections::BTreeMap<u8, i64> = std::collections::BTreeMap::new();
        let mut pot_actual = 0i64;
        for &l in losers {
            if let Some(c) = self.credits.get_mut(l as usize) {
                // 输光为止：有初始分就不再透支，输家付得起多少付多少。
                let pay = stake.min((*c).max(0));
                if pay <= 0 {
                    continue;
                }
                *c -= pay;
                pot_actual += pay;
                *acc.entry(l).or_insert(0) -= pay;
            }
        }
        if pot_actual <= 0 {
            return;
        }
        let share = pot_actual / winners.len() as i64;
        let rest = pot_actual - share * winners.len() as i64;
        for (i, &w) in winners.iter().enumerate() {
            let d = share + if i == 0 { rest } else { 0 };
            if let Some(c) = self.credits.get_mut(w as usize) {
                *c += d;
                *acc.entry(w).or_insert(0) += d;
            }
        }
        self.last_deltas = acc.into_iter().filter(|(_, d)| *d != 0).collect();
    }

    /// 接龙 / 扑克的结算：按各自引擎算出来的账走，都是零和。
    /// 憋七=每张剩牌 1 分，赢家（剩得最少的）收池；德州=赢家收底池，其他人付自己投进去的。
    fn apply_round_settlement(&mut self) {
        self.last_deltas.clear();
        if self.credits.len() != self.members.len() {
            return;
        }
        let mut debts: Vec<(u8, i64)> = Vec::new();
        let mut winners: Vec<u8> = Vec::new();
        // 结算公式由配置的 `ladder.settle` 决定，底分在这里只当参数用。
        let stake = self.stake().max(0);
        let mode = self
            .selected()
            .map(|c| c.ladder_spec()
                .map(|s| s.settle)
                .unwrap_or_else(|| "per_card_plus_stake".into()))
            .unwrap_or_else(|| "per_card_plus_stake".into());
        if let Some(g) = &self.ladder {
            let Some((remaining, win, per)) = g.result() else {
                return;
            };
            // 憋一手（牌堆空了还没牌可接）按配置另罚，跟剩牌分开算。
            let blocked_cost = g.blocked_cost();
            let blocked = g.blocked_counts();
            for (seat, left) in remaining.iter().enumerate() {
                let base = match mode.as_str() {
                    "per_card" => left * per,
                    "per_card_times_stake" => left * per * stake,
                    "stake" => stake,
                    _ => left * per + stake,
                };
                let stuck = blocked.get(seat).copied().unwrap_or(0) * blocked_cost;
                let owe = base + stuck;
                if owe > 0 {
                    debts.push((seat as u8, owe));
                }
            }
            winners = win;
        } else if let Some(g) = &self.poker {
            let Some((win, _pot, paid)) = g.result() else {
                return;
            };
            for (seat, p) in paid.iter().enumerate() {
                if *p > 0 {
                    debts.push((seat as u8, *p));
                }
            }
            winners = win;
        }
        winners.retain(|w| (*w as usize) < self.credits.len());
        if winners.is_empty() {
            return;
        }
        // 输家付得起多少付多少，池子只发实到的部分，保证账本永远零和。
        let mut pot = 0i64;
        let mut acc: std::collections::BTreeMap<u8, i64> = std::collections::BTreeMap::new();
        for (seat, owe) in debts {
            if winners.contains(&seat) {
                continue;
            }
            let pay = owe.min(self.credits[seat as usize].max(0));
            if pay <= 0 {
                continue;
            }
            self.credits[seat as usize] -= pay;
            pot += pay;
            *acc.entry(seat).or_insert(0) -= pay;
        }
        if pot <= 0 {
            self.last_deltas = acc.into_iter().filter(|(_, d)| *d != 0).collect();
            return;
        }
        let share = pot / winners.len() as i64;
        let rest = pot - share * winners.len() as i64;
        for (i, w) in winners.iter().enumerate() {
            let d = share + if i == 0 { rest } else { 0 };
            self.credits[*w as usize] += d;
            *acc.entry(*w).or_insert(0) += d;
        }
        self.last_deltas = acc.into_iter().filter(|(_, d)| *d != 0).collect();
    }

    /// 棋盘类结算：只有一个赢家，其余每个座位各付一份底分。
    fn apply_board_settlement(&mut self) {
        let Some(b) = &self.board else { return };
        let Some(o) = b.outcome() else { return };
        if self.stake() <= 0 {
            self.last_deltas.clear();
            return;
        }
        let winner = o.winner;
        let losers: Vec<u8> = (0..self.members.len() as u8)
            .filter(|i| *i != winner && self.members[*i as usize].is_some())
            .collect();
        if losers.is_empty() {
            self.last_deltas.clear();
            return;
        }
        self.settle_zero_sum(&[winner], &losers);
    }

    /// 出牌类结算：按阵营分钱。
    /// - 没有阵营（UNO）：其余每人都付 `stake × 倍数` 给赢家。
    /// - 斗地主地主赢：两个农民各付一份；农民赢：地主付两份，两个农民平分。
    fn apply_cards_settlement(&mut self) {
        let Some(t) = &self.cards else { return };
        let Some(o) = t.outcome() else { return };
        let stake = self.stake().max(0) * t.field("multiplier").max(1);
        if stake <= 0 {
            self.last_deltas.clear();
            return;
        }
        let seats = self.members.len();
        let landlord = t.landlord().map(|s| s as usize);
        let (winners, losers): (Vec<u8>, Vec<u8>) = match o.side.as_deref() {
            Some("landlord") => {
                let l = landlord.unwrap_or(o.winner as usize);
                (
                    vec![l as u8],
                    (0..seats)
                        .filter(|i| *i != l && self.members[*i].is_some())
                        .map(|i| i as u8)
                        .collect(),
                )
            }
            Some("farmer") => {
                let Some(l) = landlord else {
                    self.last_deltas.clear();
                    return;
                };
                (
                    (0..seats)
                        .filter(|i| *i != l && self.members[*i].is_some())
                        .map(|i| i as u8)
                        .collect(),
                    // 地主一个人付两份。
                    vec![l as u8, l as u8],
                )
            }
            _ => {
                let winner = o.winner as usize;
                if winner >= seats {
                    self.last_deltas.clear();
                    return;
                }
                (
                    vec![winner as u8],
                    (0..seats)
                        .filter(|i| *i != winner && self.members[*i].is_some())
                        .map(|i| i as u8)
                        .collect(),
                )
            }
        };
        self.settle_zero_sum(&winners, &losers);
    }

    /// 结算只上报一次，避免房主轮询时刷屏。
    pub fn settled_view(&mut self) -> Option<Value> {
        if self.board.is_some() {
            if self.settle_reported {
                return None;
            }
            let mut v = self.outcome_json()?;
            self.apply_board_settlement();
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
            // 结算后的最终余额与增减要立刻推给客人：他们靠 State 帧画飞分和余额。
            self.broadcast_state();
            return Some(v);
        }
        if self.ladder.is_some() || self.poker.is_some() {
            if self.settle_reported {
                return None;
            }
            let mut v = self.outcome_json()?;
            self.apply_round_settlement();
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
            // 客人靠 State 帧画结算：最终余额和增减要马上推过去。
            self.broadcast_state();
            return Some(v);
        }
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
            "last_deltas": self
                .last_deltas
                .iter()
                .map(|(s, d)| json!({"seat": s, "delta": d}))
                .collect::<Vec<_>>(),
            "room_total": self.room_total,
            "stake": self.stake(),
            "start_credits": self.start_credits,
            "rev": self.rev,
            "notice": self.notice,
            // 谁挂着（座位号）。房主自己判断「回来要不要摘暂停」全靠这一条，
            // 少了它就永远不知自己在暂停里，人回来了还一直标着暂停。
            "paused": self.paused_seats(),
            "paused_ms": self.paused_at.map(|at| now_ms() - at).unwrap_or(0),
        })
    }

    pub fn view_for(&self, seat: u8) -> Option<Value> {
        let mut v = self.view_for_inner(seat)?;
        self.inject_pause(&mut v);
        Some(v)
    }

    fn view_for_inner(&self, seat: u8) -> Option<Value> {
        if let Some(b) = &self.board {
            let mut v = b.view(seat);
            if !self.credits.is_empty() {
                if let Some(obj) = v.as_object_mut() {
                    obj.insert("credits".into(), json!(self.credits));
                }
            }
            return Some(v);
        }
        if let Some(g) = &self.ladder {
            let mut v = g.view(seat);
            if !self.credits.is_empty() {
                if let Some(obj) = v.as_object_mut() {
                    obj.insert("credits".into(), json!(self.credits));
                }
            }
            return Some(v);
        }
        if let Some(g) = &self.poker {
            let mut v = g.view(seat);
            if !self.credits.is_empty() {
                if let Some(obj) = v.as_object_mut() {
                    obj.insert("credits".into(), json!(self.credits));
                }
            }
            return Some(v);
        }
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
        if self.cards.is_some() || self.board.is_some() || self.ladder.is_some() || self.poker.is_some()
        {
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
        self.state.is_some()
            || self.cards.is_some()
            || self.board.is_some()
            || self.ladder.is_some()
            || self.poker.is_some()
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

    #[test]
    fn host_undercover_rate_is_fair() {
        let mut room = new_room("111111");
        for i in 1..=3u8 {
            room.join(&format!("客{i}"), 1_000).unwrap();
        }
        let mut count = 0;
        let mut rounds = 0;
        for i in 0..200i64 {
            let now = 1_700_000_000_000 + i * 977;
            if room.start(now).is_err() {
                break;
            }
            if room
                .state
                .as_ref()
                .map(|s| s.roles[0] == Role::Undercover)
                .unwrap_or(false)
            {
                count += 1;
            }
            rounds += 1;
            room.back_to_lobby();
        }
        println!("房主当卧底 {count}/{rounds}");
        assert!(rounds > 50, "样本太少");
        assert!(count > 15 && count * 2 < rounds, "房主角色偏差太大");
    }

    /// 说话人掉线后到点必须自动跳过，不能把一桌人锁死。
    #[test]
    fn speak_timeout_skips_offline_speaker() {
        let mut room = new_room("654321");
        for i in 1..=4u8 {
            room.join(&format!("客{i}"), 1_000).unwrap();
        }
        let mut now = 10_000;
        room.start(now).unwrap();
        for seat in 0..=4u8 {
            let _ = room.action(seat, serde_json::json!({"act":"seen"}), now);
        }
        // 让 0..3 依次说完，轮到 4。
        for _ in 0..5 {
            let sp = room.state.as_ref().and_then(|s| s.speaker());
            let Some(sp) = sp else { break };
            if sp == 4 {
                break;
            }
            room.action(sp, serde_json::json!({"act":"speak_done"}), now)
                .unwrap();
        }
        assert_eq!(room.state.as_ref().and_then(|s| s.speaker()), Some(4));
        // 4 号掉线（局中退出只是标离线）
        room.leave(4);
        now += 60_000;
        room.tick(now);
        let phase = room.state.as_ref().map(|s| s.phase.clone());
        assert_ne!(phase, Some(Phase::Speak), "掉线的说话人应该被跳过");
    }

    #[test]
    fn holdem_settlement_reaches_guests() {
        // 客人端全靠 State 帧画结算：结算后必须推一帧带最终 credits + deltas 的视图。
        let mut room = Room::new(cfg(), "141414".into(), "房主", 0);
        room.set_games(crate::fixtures::v2_games(&["holdem"]));
        room.select_game("holdem").unwrap();
        room.set_start_credits(100);
        room.set_room_total(10);
        room.join("客1", 10).unwrap();
        let mut now = 1_000i64;
        room.start(now).unwrap();
        for _ in 0..400 {
            let (seat, act) = {
                let g = match room.poker.as_ref() {
                    Some(g) => g,
                    None => break,
                };
                if g.stage() != TableStage::Playing {
                    break;
                }
                let turn = g.turn();
                match g.auto_move() {
                    Some((id, _)) => (turn, json!({"act": id})),
                    None => break,
                }
            };
            now += 500;
            let _ = room.action(seat, act, now);
        }
        assert!(
            room.poker.as_ref().map(|g| g.stage()) == Some(TableStage::Over),
            "两家一直过牌也该走到摊牌"
        );
        room.out.clear();
        assert!(room.settled_view().is_some(), "结算视图要有");
        // 平池（两家牌一样大）时没有增减可推，所以只硬性要求最终余额；
        // 有增减的局，增减也必须一帧带过去。
        let had_deltas = !room.last_deltas.is_empty();
        let mut seen = false;
        for (_, msg) in room.out.drain(..) {
            if let Msg::State { view, .. } = msg {
                if view.get("credits").is_some()
                    && (!had_deltas || view.get("deltas").is_some())
                {
                    seen = true;
                }
            }
        }
        assert!(seen, "结算后得给客人推一帧带最终余额（和增减）的牌桌");
    }

    #[test]
    fn bieqi_seven_swap_keeps_whole_deck() {
        // 人多牌少时牌堆非空：开局换黑桃 7 不能把换下来的那张吞掉，整副还是 52 张。
        let mut room = Room::new(cfg(), "131313".into(), "房主", 0);
        room.set_games(crate::fixtures::v2_games(&["bieqi"]));
        room.select_game("bieqi").unwrap();
        for i in 1..=5u8 {
            room.join(&format!("客{i}"), i as i64 * 10).unwrap();
        }
        room.start(1_000).unwrap();
        let g = room.ladder.as_ref().unwrap();
        let hand: usize = (0..6u8)
            .map(|s| g.view(s)["hand"].as_array().unwrap().len())
            .sum();
        assert_eq!(hand + g.pile_len(), 52, "发牌 + 牌堆还是 52 张");
        assert!(
            (0..6u8).any(|s| g
                .view(s)["hand"]
                .as_array()
                .unwrap()
                .iter()
                .any(|c| c["rank"] == 7)),
            "发完牌桌上得有一张 7，才能开链"
        );
    }

    #[test]
    fn bieqi_deals_everything_and_settles_zero_sum() {
        let mut room = Room::new(cfg(), "121212".into(), "房主", 0);
        room.set_games(crate::fixtures::v2_games(&["bieqi"]));
        room.select_game("bieqi").unwrap();
        room.set_start_credits(100);
        room.set_room_total(10);
        for i in 1..=3u8 {
            room.join(&format!("客{i}"), i as i64 * 10).unwrap();
        }
        let mut now = 1_000i64;
        room.start(now).unwrap();
        // 4 人平分整副：每人 13 张，一共 52 张。
        let total: usize = (0..4u8)
            .map(|s| room.view_for(s).unwrap()["hand"].as_array().unwrap().len())
            .sum();
        assert_eq!(total, 52, "每人 13 张");

        // 四个人轮流按引擎给的合法牌走，直到谁也接不上。
        for _ in 0..2_000 {
            let turn = room.ladder.as_ref().unwrap().turn();
            let legal = room.ladder.as_ref().unwrap().legal_ids(turn);
            let act = match legal.first() {
                Some(id) => json!({"act":"play","card":id}),
                None if room.ladder.as_ref().unwrap().pile_len() > 0 => json!({"act":"draw"}),
                None => json!({"act":"pass"}),
            };
            now += 1_000;
            let _ = room.action(turn, act, now);
            if room.ladder.as_ref().map(|g| g.stage()) == Some(TableStage::Over) {
                break;
            }
        }
        assert_eq!(
            room.ladder.as_ref().map(|g| g.stage()),
            Some(TableStage::Over),
            "全部接不上就该收局"
        );
        // 结算前把该付的账算出来：每家 min(剩牌数 × 1 + 憋牌罚分 + 底分 10, 手头积分)。
        let (remaining, winners, blocked) = {
            let g = room.ladder.as_ref().unwrap();
            let (r, w, _) = g.result().unwrap();
            (r, w, g.blocked_counts().to_vec())
        };
        let before_credits = room.credits.clone();
        let expected: i64 = remaining
            .iter()
            .enumerate()
            .filter(|(i, _)| !winners.contains(&(*i as u8)))
            .map(|(i, left)| (left + blocked[i] + 10).min(before_credits[i].max(0)))
            .sum();
        let before: i64 = room.credits.iter().sum();
        let _ = room.settled_view();
        let after: i64 = room.credits.iter().sum();
        assert_eq!(before, after, "结算必须零和");
        assert!(!room.last_deltas.is_empty(), "剩牌的人要被扣分");
        let pot: i64 = room.last_deltas.iter().map(|(_, d)| *d).filter(|d| *d > 0).sum();
        assert_eq!(pot, expected, "底分要加进每一家的扣分：{:?}", room.last_deltas);
        assert!(room.last_deltas.iter().any(|(_, d)| *d < 0), "得有输家付钱");
    }

    #[test]
    fn holdem_runs_to_showdown_without_losing_credits() {
        let mut room = Room::new(cfg(), "343434".into(), "房主", 0);
        room.set_games(crate::fixtures::v2_games(&["holdem"]));
        room.select_game("holdem").unwrap();
        room.set_start_credits(100);
        room.set_room_total(10);
        for i in 1..=2u8 {
            room.join(&format!("客{i}"), i as i64 * 10).unwrap();
        }
        let mut now = 1_000i64;
        room.start(now).unwrap();
        for _ in 0..500 {
            let turn = room.poker.as_ref().unwrap().turn();
            let call = room.poker.as_ref().unwrap().to_call(turn);
            let act = if call > 0 { json!({"act":"call"}) } else { json!({"act":"check"}) };
            now += 1_000;
            let _ = room.action(turn, act, now);
            if room.poker.as_ref().map(|g| g.stage()) == Some(TableStage::Over) {
                break;
            }
        }
        let over = room.poker.as_ref().map(|g| g.stage()) == Some(TableStage::Over);
        assert!(over, "一路过牌/跟注也该走到摊牌");
        let before: i64 = room.credits.iter().sum();
        let _ = room.settled_view();
        assert_eq!(before, room.credits.iter().sum::<i64>(), "结算必须零和");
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
    fn credits_start_from_host_set_purse() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.ready(1, true, 3).unwrap();
        room.ready(2, true, 3).unwrap();
        // 房主设「每人初始 100、每局底分 10」
        room.set_room_total(10);
        room.set_start_credits(100);
        room.start(10).unwrap();
        assert_eq!(room.credits(), &[100, 100, 100], "开局每人一份初始积分");

        // 再来一局：账本留在房间里，不重新发
        room.back_to_lobby();
        assert_eq!(room.credits(), &[100, 100, 100]);
    }

    #[test]
    fn loser_never_pays_more_than_they_have() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.set_room_total(50);
        room.set_start_credits(20);
        room.start(10).unwrap();
        assert_eq!(room.credits(), &[20, 20, 20]);
        // 底分比余额还大：按余额付，不出现负分
        let w: Vec<u8> = vec![0];
        let l: Vec<u8> = vec![1, 2];
        let mut winners = vec![];
        let mut losers = vec![];
        let st = room.state.as_ref().unwrap();
        for s in 0..3u8 {
            if st.roles[s as usize].is_undercover_side() {
                winners.push(s);
            } else {
                losers.push(s);
            }
        }
        let _ = (w, l);
        room.settle_zero_sum(&winners, &losers);
        let credits = room.credits().to_vec();
        assert!(credits.iter().all(|c| *c >= 0), "不该出现负分");
        assert_eq!(credits.iter().sum::<i64>(), 60, "总分守恒");
    }

    #[test]
    fn settlement_moves_stake_from_losers_to_winners() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.set_room_total(10);
        room.set_start_credits(100);
        room.start(10).unwrap();
        // 这一局谁赢由角色决定：按角色把输赢双方算清楚再对账。
        let st = room.state.as_ref().unwrap();
        let winners: Vec<u8> = (0..3u8)
            .filter(|s| st.roles[*s as usize].is_undercover_side())
            .collect();
        let losers: Vec<u8> = (0..3u8)
            .filter(|s| !st.roles[*s as usize].is_undercover_side())
            .collect();
        // 相遇就结束这一局，让结算只跑一次
        room.state.as_mut().unwrap().outcome = Some(crate::model::Outcome {
            winner: crate::model::Side::Undercover,
            pair: st.pair.clone(),
            rounds: 1,
            civilians: losers.clone(),
            undercovers: winners.clone(),
        });
        let _ = room.settled_view();
        let credits = room.credits().to_vec();
        assert_eq!(credits.iter().sum::<i64>(), 300, "零和：总分守恒");
        for s in &losers {
            assert_eq!(credits[*s as usize], 100 - 10);
        }
        for s in &winners {
            assert_eq!(credits[*s as usize], 100 + 10 * losers.len() as i64);
        }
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
    fn explicit_zero_means_no_scoring() {
        let mut room = new_room("123456");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.ready(1, true, 3).unwrap();
        room.ready(2, true, 3).unwrap();
        room.set_room_total(0);
        room.start(10).unwrap();
        // 显式设 0 = 不计分
        assert!(room.credits().is_empty());
    }

    #[test]
    fn doudizhu_room_auto_runs_to_settlement() {
        // 三个人都不操作，只靠超时托管，也要能打到底并结账。
        let mut room = new_room("777781");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.set_start_credits(100);
        room.set_room_total(10);
        room.select_game("doudizhu").unwrap();
        let mut now = 1_000i64;
        room.start(now).unwrap();
        let mut settled = None;
        for _ in 0..3000 {
            now += 21_000;
            room.tick(now);
            if let Some(v) = room.settled_view() {
                settled = Some(v);
                break;
            }
        }
        let v = settled.expect("托管要能把一局斗地主打到结算");
        assert!(v.get("winner").is_some(), "结算里要有赢家：{v}");
        assert!(v.get("side").is_some(), "结算里要说明地主还是农民赢：{v}");
        assert_eq!(room.credits.iter().sum::<i64>(), 300, "结账后总分不变");
        assert!(room.credits.iter().any(|c| *c != 100), "得真的转账：{:?}", room.credits);
    }

    #[test]
    fn farmers_win_charges_the_landlord_twice() {
        // 农民赢：地主一个人付两份底分，两个农民平分；账本里每个座位只出现一行。
        let mut room = new_room("777777");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.set_start_credits(100);
        room.set_room_total(10);
        room.prime_credits();
        room.settle_zero_sum(&[1, 2], &[0, 0]);
        assert_eq!(room.credits, vec![80, 110, 110]);
        let seats: Vec<u8> = room.last_deltas.iter().map(|(s, _)| *s).collect();
        let mut uniq = seats.clone();
        uniq.dedup();
        assert_eq!(seats, uniq, "同一座位只能有一行增减");
        assert_eq!(room.credits.iter().sum::<i64>(), 300);
    }

    #[test]
    fn landlord_win_collects_one_stake_from_each_farmer() {
        let mut room = new_room("777778");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.set_start_credits(100);
        room.set_room_total(10);
        room.prime_credits();
        room.settle_zero_sum(&[0], &[1, 2]);
        assert_eq!(room.credits, vec![120, 90, 90]);
    }

    #[test]
    fn doudizhu_room_deals_and_enforces_turns() {
        let mut room = new_room("888888");
        room.join("甲", 1).unwrap();
        room.join("乙", 2).unwrap();
        room.select_game("doudizhu").unwrap();
        room.start(0).unwrap();

        // 叫分：第一家叫 3 分，另外两家不叫，之后进入出牌。
        let first = room.view_for(0).unwrap()["turn"].as_u64().unwrap() as u8;
        room.action(first, json!({"act":"bid","score":3}), 1).unwrap();
        for _ in 0..2 {
            let turn = room.view_for(0).unwrap()["turn"].as_u64().unwrap() as u8;
            room.action(turn, json!({"act":"bid","score":0}), 1).unwrap();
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
    fn snapshot_keeps_pause_state_and_clock() {
        // App 被杀再拉起来：暂停标记和暂停时钟要一起活过来，不然牌桌停着、计时器却在跑。
        let mut room = Room::new(cfg(), "112233".into(), "房主", 0);
        room.set_games(crate::fixtures::v2_games(&["uno"]));
        room.join("客1", 0).unwrap();
        room.select_game("uno").unwrap();
        room.start(1_000).unwrap();
        room.set_paused(1, true, 2_000);
        assert!(room.paused_at.is_some());

        let snap = room.dump();
        let restored = Room::restore(room.cfg.clone(), snap, "房主", 5_000).unwrap();
        assert!(
            restored.members[1].as_ref().map(|m| m.paused).unwrap_or(false),
            "快照里暂停的人，恢复后还是暂停"
        );
        assert!(restored.paused_at.is_some(), "暂停时钟要跟着恢复");

        // 反方向：没人暂停的房间恢复后不能留下假暂停。
        let mut room = Room::new(cfg(), "445566".into(), "房主", 0);
        room.set_games(crate::fixtures::v2_games(&["uno"]));
        room.join("客1", 0).unwrap();
        room.select_game("uno").unwrap();
        room.start(1_000).unwrap();
        let restored = Room::restore(room.cfg.clone(), room.dump(), "房主", 5_000).unwrap();
        assert!(restored.paused_at.is_none(), "没人暂停就别开着一个停表时刻");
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

#[cfg(test)]
mod uno_room_tests {
    use super::*;

    fn room_with_uno() -> Room {
        let cfg = GameConfig::from_v2(&crate::fixtures::v2("undercover")).unwrap();
        let mut room = Room::new(cfg, "654321".into(), "房主", 0);
        room.set_games(crate::fixtures::v2_games(&["uno"]));
        room.join("甲", 2).unwrap();
        room.join("乙", 3).unwrap();
        room.join("丙", 4).unwrap();
        room.select_game("uno").unwrap();
        room
    }

    #[test]
    fn uno_room_plays_to_settlement() {
        let mut room = room_with_uno();
        room.set_start_credits(100);
        room.set_room_total(10);
        room.start(0).unwrap();

        for seat in 0..4u8 {
            let v = room.view_for(seat).unwrap();
            assert_eq!(v["hand"].as_array().unwrap().len(), 7, "座位 {seat}");
            assert!(v["table"]["top"].is_object());
            assert!(!v["table"]["suit"].as_str().unwrap().is_empty());
        }

        for _ in 0..6000 {
            let Some(v) = room.view_for(0) else { break };
            if v["outcome"].is_object() {
                break;
            }
            let turn = v["phase"]["turn"].as_u64().unwrap() as u8;
            let tv = room.view_for(turn).unwrap();
            let legal = tv["legal"].as_array().cloned().unwrap_or_default();
            if legal.is_empty() {
                room.action(turn, json!({"act":"draw_one"}), 1).ok();
            } else {
                let card = legal[0].as_str().unwrap().to_string();
                room.action(turn, json!({"act":"play_card","cards":[card],"suit":"red"}), 1)
                    .ok();
            }
        }

        let snapshot = room.snapshot();
        assert!(snapshot["outcome"].is_object(), "UNO 应该能打到结算");
        assert!(room.settled_view().is_some(), "结算只上报一次");
        let credits = room.credits().to_vec();
        assert_eq!(credits.iter().sum::<i64>(), 400, "底分只在桌上流动，总分守恒");
    }
}

#[cfg(test)]
mod board_room_tests {
    use super::*;

    fn room_with_board() -> Room {
        let cfg = GameConfig::from_v2(&crate::fixtures::v2("undercover")).unwrap();
        let mut room = Room::new(cfg, "246810".into(), "房主", 0);
        room.set_games(crate::fixtures::v2_games(&["battleship"]));
        room.join("甲", 2).unwrap();
        room.select_game("battleship").unwrap();
        room
    }

    #[test]
    fn battleship_room_deploys_in_parallel_then_alternates() {
        let mut room = room_with_board();
        room.start(0).unwrap();
        let v0 = room.view_for(0).unwrap();
        assert_eq!(v0["kind"], "board");
        assert_eq!(v0["phase"], "deploy");
        assert_eq!(v0["parallel"], true);
        assert_eq!(v0["my_turn"], true);
        assert_eq!(v0["fleet"].as_array().unwrap().len(), 5);

        // 1 号还没摆，0 号开炮要被拒
        let err = room
            .action(0, json!({"act":"fire","at":[0,0]}), 1)
            .unwrap_err();
        assert!(err.contains("布阵"), "{err}");

        for (ship, r) in [("carrier", 0), ("battleship", 1), ("cruiser", 2), ("submarine", 3), ("destroyer", 4)] {
            room.action(
                0,
                json!({"act":"deploy","ship":ship,"at":[r,0],"dir":"h"}),
                1,
            )
            .unwrap();
        }
        // 0 号摆完了，1 号还没：阶段还是布阵
        assert_eq!(room.view_for(0).unwrap()["phase"], "deploy");
        assert_eq!(room.view_for(0).unwrap()["submitted"], true);
        assert_eq!(room.view_for(1).unwrap()["submitted"], false);
        assert!(room.view_for(1).unwrap()["grids"].as_array().unwrap().iter()
            .find(|g| g["role"] == "own").unwrap()["cells"]
            .as_array().unwrap().iter().all(|c| c.is_null()), "1 号自己的海域还是空的");

        for (ship, r) in [("carrier", 5), ("battleship", 6), ("cruiser", 7), ("submarine", 8), ("destroyer", 9)] {
            room.action(
                1,
                json!({"act":"deploy","ship":ship,"at":[r,0],"dir":"h"}),
                1,
            )
            .unwrap();
        }
        let v = room.view_for(0).unwrap();
        assert_eq!(v["phase"], "fire");
        assert_eq!(v["turn"], 0);
        // 轮流：1 号现在不能开炮
        assert!(room.action(1, json!({"act":"fire","at":[5,5]}), 2).is_err());
        room.action(0, json!({"act":"fire","at":[5,0]}), 2).unwrap();
        assert_eq!(room.view_for(0).unwrap()["turn"], 1);
    }

    #[test]
    fn board_room_never_auto_moves_on_timeout() {
        // 棋类不代打：把时钟推过十几次超时，盘面也得原样等着真人动手。
        let mut room = room_with_board();
        room.set_start_credits(100);
        room.set_room_total(10);
        let mut now = 1_000i64;
        room.start(now).unwrap();
        for _ in 0..600 {
            now += 1_000;
            room.tick(now);
        }
        assert!(room.settled_view().is_none(), "没人落子就不该结算");
        let v = room.view_for(0).expect("座位 0 要有视图");
        assert_eq!(v["acted"].as_u64().unwrap_or(0), 0, "超时不能替他落子");
    }

    #[test]
    fn room_snapshot_restores_the_running_match() {
        use crate::board::BoardGame;
        let cfg = crate::fixtures::v2("airplane");
        let game = GameConfig::from_v2(&cfg).unwrap();
        let mut room = Room::new(game.clone(), "456789".into(), "房主", 1000);
        room.join("甲", 1100).unwrap();
        room.set_room_total(30);
        let mut bg = BoardGame::new(cfg.clone(), 2, 3);
        bg.start().unwrap();
        bg.act(0, &json!({"act":"deploy","ship":"plane","at":[1,1],"rot":0}))
            .unwrap();
        room.board = Some(bg);
        let before = room.snapshot();
        let credits_before = room.credits.clone();

        let snap = room.dump();
        let mut back = Room::restore(game, snap, "房主", 2000).unwrap();
        assert_eq!(back.code(), "456789", "房间码要照搬，客人还得用原来的码进");
        assert_eq!(back.credits, credits_before, "分数要一起回来");
        let bg = back.board.as_mut().expect("棋盘要还原");
        assert_eq!(bg.phase_id(), "deploy", "还在布阵期");
        // 掉线的座位由房主托管打完，说明状态真的接上了。
        bg.auto_deploy(1);
        assert_eq!(bg.phase_id(), "fire", "两人都摆好后能开战");
        // 房主座位在线、其余先算掉线。
        let after = back.snapshot();
        assert_eq!(after["phase"], before["phase"]);
        assert!(back.members[0].as_ref().unwrap().online);
        if let Some(m) = back.members.get(1) {
            if let Some(m) = m {
                assert!(!m.online);
            }
        }
    }
}
