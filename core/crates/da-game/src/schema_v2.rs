//! schema 2：通用玩法描述格式的加载与静态校验。
//!
//! 格式说明见 `docs/卡牌玩法配置-schema-v2.md`。这里的职责只有两件：
//! 1. 把 JSON 读成结构体；2. 在**开局之前**把配置身份的错全部拦住。
//!
//! 校验的原则：不认识的东西一律报错，不静默忽略。配置是服务端下发的，
//! 忽略一个拼错的字段，等于把一个死局送给正在桌上的人。

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Issue {
    pub path: String,
    pub message: String,
}

impl Issue {
    fn new(path: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            path: path.into(),
            message: message.into(),
        }
    }
}

impl std::fmt::Display for Issue {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.path, self.message)
    }
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct V2Config {
    pub schema: u32,
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub subtitle: String,
    /// 是否在大厅的玩法列表里出现。还没做完、或只想线上留档的玩法设 false：
    /// 能装能用，但桌边的人看不到、也选不到。
    #[serde(default = "default_true")]
    pub show: bool,
    /// 给桌上的人看的短期说明：一句话、几步玩法、几句提醒。下发即展示，不用另做文案。
    #[serde(default)]
    pub intro: Intro,
    pub version: String,
    #[serde(default)]
    pub engine: EngineReq,
    pub players: Players,
    pub cards: Cards,
    pub zones: Vec<Zone>,
    pub deal: Vec<DealStep>,
    #[serde(default)]
    pub phases: Vec<Phase>,
    #[serde(default)]
    pub actions: Vec<Action>,
    #[serde(default)]
    pub roles: BTreeMap<String, Value>,
    #[serde(default)]
    pub patterns: Vec<Pattern>,
    #[serde(default)]
    pub beats: Option<Value>,
    #[serde(default)]
    pub visibility: Option<Value>,
    /// 房间内分数的规则：开局平分、每局输赢如何转移、散桌清空。
    #[serde(default)]
    pub scoring: Value,
    #[serde(default)]
    pub win: Vec<WinCond>,
    #[serde(default)]
    pub presets: Vec<Preset>,
    #[serde(default)]
    pub ui: Value,
    #[serde(default)]
    pub meta: Value,
    /// 未知字段原样留在里面，保证内容哈希覆盖全文。
    #[serde(flatten, default)]
    pub extra: BTreeMap<String, Value>,
}

/// 玩法说明。配置下发的玩法必须自带这一块，否则界面上只有个名字，没人知道怎么玩。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Intro {
    /// 一句话说清这局在干什么，列表和房间抬头用。
    #[serde(default)]
    pub one_line: String,
    /// 怎么玩，按顺序几步，每条不超过一屏宽。
    #[serde(default)]
    pub steps: Vec<String>,
    /// 容易吵起来的点（判负条件、能不能弃权之类）。
    #[serde(default)]
    pub tips: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct EngineReq {
    #[serde(default)]
    pub min: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Players {
    pub min: u8,
    pub max: u8,
    pub default: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Cards {
    pub shape: String,
    #[serde(default)]
    pub attributes: Vec<String>,
    pub pool: Vec<Value>,
    #[serde(default = "one")]
    pub replicate: u32,
}

fn one() -> u32 {
    1
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Zone {
    pub id: String,
    #[serde(default)]
    pub label: String,
    pub owner: String,
    pub visibility: String,
    #[serde(default = "none_order")]
    pub order: String,
}

fn none_order() -> String {
    "none".into()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DealStep {
    pub op: String,
    #[serde(default)]
    pub zone: String,
    #[serde(default)]
    pub from: String,
    #[serde(default)]
    pub to: String,
    #[serde(default)]
    pub count: u32,
    #[serde(default)]
    pub per_seat: bool,
    #[serde(default)]
    pub by_role: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Phase {
    pub id: String,
    pub kind: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub sec: u32,
    #[serde(default)]
    pub open: Vec<String>,
    #[serde(default)]
    pub advance: String,
    #[serde(default)]
    pub timeout: String,
    #[serde(default)]
    pub next: Option<String>,
    #[serde(default)]
    pub repeat: Option<Value>,
    #[serde(default)]
    pub only_if: Option<Value>,
    /// 平票策略：`revote_once` / `none`。只对 vote 阶段有意义。
    #[serde(default)]
    pub tie: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Action {
    pub id: String,
    #[serde(default)]
    pub label: String,
    pub phase: String,
    pub who: String,
    #[serde(default = "none_target")]
    pub target: String,
    #[serde(default)]
    pub check: Vec<Value>,
    #[serde(default)]
    pub effects: Vec<Value>,
    #[serde(default)]
    pub once: bool,
    #[serde(default)]
    pub limits: Option<Value>,
}

fn none_target() -> String {
    "none".into()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Pattern {
    pub id: String,
    #[serde(rename = "match")]
    pub matcher: Value,
    #[serde(default)]
    pub trump: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WinCond {
    pub id: String,
    pub when: Value,
    pub winner: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Preset {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub overrides: BTreeMap<String, Value>,
}

pub const PHASE_KINDS: &[&str] = &["deal", "reveal", "speak", "play", "vote", "score", "end"];
pub const ADVANCE: &[&str] = &[
    "all_open_consumed",
    "all_ready",
    "host",
    "pred",
    "next_after_sec",
];
pub const TIMEOUT: &[&str] = &["advance", "auto", "skip"];
pub const WHO: &[&str] = &["current", "any_alive", "host", "self"];
pub const TARGET: &[&str] = &["none", "seat", "card", "pattern", "amount"];
pub const DEAL_OPS: &[&str] = &["shuffle", "draw", "deal_all", "leave", "assign_face"];
pub const EFFECT_OPS: &[&str] = &[
    "move",
    "draw",
    "discard",
    "skip",
    "reverse",
    "set",
    "incr",
    "eliminate",
    "reveal",
    "score",
    "end",
    // 隐藏信息类：翻自己手里的牌（卧底看词、德扑看底牌）
    "peek",
    // 筹码类：栈 → 底池
    "transfer",
    // 主动弃牌
    "fold",
];
pub const PRED_OPS: &[&str] = &[
    "all",
    "any",
    "not",
    "cmp",
    "eq",
    "neq",
    "has_pattern",
    "alive",
    "phase",
    "turn",
    "match_color_or_value",
    "hand_not_empty",
    "first_of_trick",
    "zone_empty",
];
pub const MATCH_OPS: &[&str] = &["same", "run", "exact", "with_kicker", "hand_class"];
pub const FOLLOW: &[&str] = &[
    "same_pattern_key_higher",
    "match_color_or_value",
    "any",
    "none",
];
pub const FORMULA: &[&str] = &["stake", "stake*multiplier", "stake*hand_points", "pot"];
pub const ZONE_OWNER: &[&str] = &["table", "seat"];
pub const ZONE_VIS: &[&str] = &["public", "self", "hidden"];
pub const ZONE_ORDER: &[&str] = &["none", "insert", "sorted", "shuffle"];

impl V2Config {
    /// 解析 + 校验。任何一条不过就整体失败，调用方应回落到内置版。
    pub fn parse(text: &str) -> Result<Self, Vec<Issue>> {
        let cfg: Self = match serde_json::from_str(text) {
            Ok(c) => c,
            Err(e) => return Err(vec![Issue::new("$", format!("JSON 解析失败: {e}"))]),
        };
        let issues = cfg.validate();
        if issues.is_empty() {
            Ok(cfg)
        } else {
            Err(issues)
        }
    }

    pub fn validate(&self) -> Vec<Issue> {
        let mut out = Vec::new();
        {
            let mut push = |p: &str, m: String| out.push(Issue::new(p, m));

            if self.schema != 2 {
                push("$.schema", format!("只认 schema 2，收到 {}", self.schema));
            }
            if self.id.is_empty()
                || !self
                    .id
                    .chars()
                    .all(|c| c.is_ascii_lowercase() || c == '_' || c.is_ascii_digit())
            {
                push("$.id", "id 必须是小写字母/数字/下划线".into());
            }
            if self.name.trim().is_empty() {
                push("$.name", "name 不能为空".into());
            }
            if self.version.trim().is_empty() {
                push("$.version", "version 不能为空".into());
            }
            // 玩法说明是界面上唯一告诉人"这局怎么玩"的地方，不许留空。
            if self.intro.one_line.trim().is_empty() {
                push("$.intro.one_line", "缺少一句话说明".into());
            }
            if self.intro.steps.is_empty() {
                push("$.intro.steps", "缺少玩法步骤".into());
            }
            for (i, step) in self.intro.steps.iter().enumerate() {
                if step.trim().is_empty() {
                    push(&format!("$.intro.steps[{i}]"), "步骤不能为空".into());
                }
            }
            if !(self.players.min >= 1
                && self.players.min <= self.players.default
                && self.players.default <= self.players.max)
            {
                push(
                    "$.players",
                    format!(
                        "要求 min ≤ default ≤ max，收到 {}/{}/{}",
                        self.players.min, self.players.default, self.players.max
                    ),
                );
            }

            self.check_cards(&mut push);
            let zones = self.check_zones(&mut push);
            let per_seat = self.check_deal(&zones, &mut push);
            self.check_capacity(per_seat, &mut push);
            self.check_roles(&mut push);
            self.check_phases(&mut push);
            self.check_actions(&mut push);
            self.check_patterns(&mut push);
            self.check_scoring(&mut push);
            self.check_win(&mut push);
            self.check_presets(&mut push);
        }
        out
    }

    fn check_cards(&self, push: &mut impl FnMut(&str, String)) {
        let attrs: BTreeSet<&str> = self.cards.attributes.iter().map(|s| s.as_str()).collect();
        if attrs.is_empty() {
            push("$.cards.attributes", "必须声明可读的属性白名单".into());
        }
        if self.cards.replicate == 0 {
            push("$.cards.replicate", "至少 1".into());
        }
        match self.cards.shape.as_str() {
            "pool" => {
                if self.cards.pool.is_empty() {
                    push("$.cards.pool", "牌堆不能为空".into());
                }
                let mut seen = BTreeSet::new();
                for (i, c) in self.cards.pool.iter().enumerate() {
                    let path = format!("$.cards.pool[{i}]");
                    let id = c.get("id").and_then(Value::as_str).unwrap_or("");
                    if id.is_empty() {
                        push(&path, "缺少 id".into());
                    } else if !seen.insert(id.to_string()) {
                        push(&path, format!("id 重复: {id}"));
                    }
                    if let Some(obj) = c.as_object() {
                        for k in obj.keys() {
                            if k == "id" || k == "faces" {
                                continue;
                            }
                            if !attrs.contains(k.as_str()) {
                                push(&path, format!("属性 `{k}` 没在 attributes 里声明"));
                            }
                        }
                        if obj.contains_key("faces") {
                            push(&path, "shape=pool 的牌不能带 faces".into());
                        }
                    }
                }
            }
            "variants" => {
                if self.cards.pool.is_empty() {
                    push("$.cards.pool", "牌池不能为空".into());
                }
                let mut seen = BTreeSet::new();
                for (i, c) in self.cards.pool.iter().enumerate() {
                    let path = format!("$.cards.pool[{i}]");
                    let id = c.get("id").and_then(Value::as_str).unwrap_or("");
                    if id.is_empty() {
                        push(&path, "缺少 id".into());
                    } else if !seen.insert(id.to_string()) {
                        push(&path, format!("id 重复: {id}"));
                    }
                    let faces = c.get("faces").and_then(Value::as_array);
                    match faces {
                        None => push(&path, "shape=variants 必须带 faces".into()),
                        Some(f) if f.len() < 2 => {
                            push(&path, format!("faces 至少 2 个面，收到 {}", f.len()))
                        }
                        Some(f) => {
                            for (j, face) in f.iter().enumerate() {
                                let Some(obj) = face.as_object() else {
                                    push(&format!("{path}.faces[{j}]"), "面必须是对象".into());
                                    continue;
                                };
                                for k in obj.keys() {
                                    if !attrs.contains(k.as_str()) {
                                        push(
                                            &format!("{path}.faces[{j}]"),
                                            format!("属性 `{k}` 没在 attributes 里声明"),
                                        );
                                    }
                                }
                            }
                        }
                    }
                    if let Some(obj) = c.as_object() {
                        for k in obj.keys() {
                            if k == "id" || k == "faces" {
                                continue;
                            }
                            if !attrs.contains(k.as_str()) {
                                push(&path, format!("属性 `{k}` 没在 attributes 里声明"));
                            }
                        }
                    }
                }
            }
            other => push(
                "$.cards.shape",
                format!("未知形态 `{other}`，只支持 pool/variants"),
            ),
        }
        // 变体玩法的卧底人数不能超过人数下限，否则一定有座位拿不到面
        if self.cards.shape == "variants" && self.players.min < 2 {
            push("$.players.min", "变体玩法至少 2 人".into());
        }
    }

    fn check_zones(&self, push: &mut impl FnMut(&str, String)) -> BTreeSet<String> {
        let mut ids = BTreeSet::new();
        for (i, z) in self.zones.iter().enumerate() {
            let path = format!("$.zones[{i}]");
            if z.id.is_empty() {
                push(&path, "缺少 id".into());
                continue;
            }
            if !ids.insert(z.id.clone()) {
                push(&path, format!("zone id 重复: {}", z.id));
            }
            if !ZONE_OWNER.contains(&z.owner.as_str()) {
                push(
                    &path,
                    format!("owner 只能是 table/seat，收到 `{}`", z.owner),
                );
            }
            if !ZONE_VIS.contains(&z.visibility.as_str()) {
                push(
                    &path,
                    format!(
                        "visibility 只能是 public/self/hidden，收到 `{}`",
                        z.visibility
                    ),
                );
            }
            if !ZONE_ORDER.contains(&z.order.as_str()) {
                push(
                    &path,
                    format!(
                        "order 只能是 none/insert/sorted/shuffle，收到 `{}`",
                        z.order
                    ),
                );
            }
        }
        if self.zones.is_empty() {
            push("$.zones", "至少要有一个区".into());
        }
        ids
    }

    /// 返回"每人发几张"，供容量检查用。
    fn check_deal(&self, zones: &BTreeSet<String>, push: &mut impl FnMut(&str, String)) -> u32 {
        let mut per_seat = 0u32;
        let mut first = true;
        for (i, s) in self.deal.iter().enumerate() {
            let path = format!("$.deal[{i}]");
            if !DEAL_OPS.contains(&s.op.as_str()) {
                push(&path, format!("未知 op `{}`", s.op));
                continue;
            }
            if s.op == "shuffle" || s.op == "leave" {
                if !zones.contains(&s.zone) {
                    push(&path, format!("zone `{}` 不存在", s.zone));
                }
            }
            if matches!(s.op.as_str(), "draw" | "deal_all") {
                if !zones.contains(&s.from) {
                    push(&path, format!("from `{}` 不存在", s.from));
                }
                if !zones.contains(&s.to) {
                    push(&path, format!("to `{}` 不存在", s.to));
                }
                if s.count == 0 {
                    push(&path, "count 必须 > 0".into());
                }
                if s.per_seat {
                    per_seat += s.count;
                }
            }
            if s.op == "assign_face" {
                if !zones.contains(&s.to) {
                    push(&path, format!("to `{}` 不存在", s.to));
                }
                if s.by_role.is_none() {
                    push(&path, "assign_face 需要 by_role".into());
                } else if self.cards.shape == "variants" {
                    let faces = self
                        .cards
                        .pool
                        .first()
                        .and_then(|c| c.get("faces"))
                        .and_then(Value::as_array)
                        .map(|a| a.len())
                        .unwrap_or(0);
                    if let Some(m) = s.by_role.as_ref().and_then(Value::as_object) {
                        for (role, idx) in m {
                            let bad = match idx {
                                Value::Null => false,
                                Value::String(v) => v != "none" && v != "random",
                                Value::Number(n) => {
                                    n.as_u64().map(|n| n as usize >= faces).unwrap_or(true)
                                }
                                _ => true,
                            };
                            if bad {
                                push(&path, format!("角色 `{role}` 的面索引越界或非法: {idx}"));
                            }
                        }
                    }
                }
            }
            if first && s.op != "shuffle" && self.cards.shape == "pool" {
                // 只是在提醒配置作者：没洗牌就发牌
                push(
                    &path,
                    "第一个步骤不是 shuffle，牌序会是配置里的静态顺序".into(),
                );
            }
            first = false;
        }
        if self.deal.is_empty() {
            push("$.deal", "至少要有一个发牌步骤".into());
        }
        per_seat
    }

    fn check_capacity(&self, per_seat: u32, push: &mut impl FnMut(&str, String)) {
        let total = self.cards.pool.len() as u32 * self.cards.replicate.max(1);
        let mut leave = 0u32;
        let mut side = 0u32;
        for s in &self.deal {
            match s.op.as_str() {
                "leave" => leave += s.count,
                "draw" if !s.per_seat => side += s.count,
                _ => {}
            }
        }
        let need = per_seat * self.players.max as u32 + leave + side;
        if total < need {
            push(
                "$.cards",
                format!(
                    "牌不够发：{total} 张，{max} 人每人 {per_seat} 张 + 预留 {rest} 张 = {need} 张",
                    max = self.players.max,
                    rest = leave + side
                ),
            );
        }
    }

    fn check_roles(&self, push: &mut impl FnMut(&str, String)) {
        let Some(uc) = self.roles.get("undercover") else {
            return; // 出牌类玩法没有角色表
        };
        let Some(table) = uc.get("by_players").and_then(Value::as_object) else {
            push("$.roles.undercover.by_players", "必须是人数字典".into());
            return;
        };
        for (k, v) in table {
            let Ok(n) = k.parse::<u8>() else {
                push(
                    "$.roles.undercover.by_players",
                    format!("键必须是人数，收到 `{k}`"),
                );
                continue;
            };
            if n < self.players.min || n > self.players.max {
                push(
                    "$.roles.undercover.by_players",
                    format!("人数 {n} 超出 players 范围"),
                );
            }
            let Some(c) = v.as_u64() else {
                push(
                    "$.roles.undercover.by_players",
                    format!("{k} 的人数值不是整数"),
                );
                continue;
            };
            let blank = self
                .roles
                .get("blank")
                .and_then(|b| b.get("by_players"))
                .and_then(|b| b.get(k))
                .and_then(Value::as_u64)
                .unwrap_or(0);
            if c + blank >= n as u64 {
                push(
                    "$.roles.undercover.by_players",
                    format!("{k} 人时卧底+白板占满了所有座位"),
                );
            }
            if c == 0 {
                push(
                    "$.roles.undercover.by_players",
                    format!("{k} 人时至少要有 1 个卧底"),
                );
            }
        }
    }

    fn check_phases(&self, push: &mut impl FnMut(&str, String)) {
        let mut ids = BTreeSet::new();
        let action_ids: BTreeSet<&str> = self.actions.iter().map(|a| a.id.as_str()).collect();
        let mut has_end = false;
        for (i, p) in self.phases.iter().enumerate() {
            let path = format!("$.phases[{i}]");
            if p.id.is_empty() {
                push(&path, "缺少 id".into());
                continue;
            }
            if !ids.insert(p.id.clone()) {
                push(&path, format!("phase id 重复: {}", p.id));
            }
            if !PHASE_KINDS.contains(&p.kind.as_str()) {
                push(
                    &path,
                    format!("kind 只能是 {}，收到 `{}`", PHASE_KINDS.join("/"), p.kind),
                );
            }
            if p.kind == "end" {
                has_end = true;
            } else if p.advance.is_empty() {
                push(&path, "非 end 阶段必须声明 advance".into());
            }
            if !p.advance.is_empty() && !ADVANCE.contains(&p.advance.as_str()) {
                push(&path, format!("advance `{}` 不认识", p.advance));
            }
            if let Some(t) = &p.tie {
                if t != "revote_once" && t != "none" {
                    push(&path, format!("tie 只能是 revote_once/none，收到 `{t}`"));
                }
                if p.kind != "vote" {
                    push(&path, "tie 只对 kind=vote 的阶段有意义".into());
                }
            }
            if !p.timeout.is_empty() && !TIMEOUT.contains(&p.timeout.as_str()) {
                push(&path, format!("timeout `{}` 不认识", p.timeout));
            }
            for a in &p.open {
                if !action_ids.contains(a.as_str()) {
                    push(&path, format!("open 引用了不存在的 action `{a}`"));
                }
            }
            if let Some(next) = &p.next {
                if !self.phases.iter().any(|q| &q.id == next) {
                    push(&path, format!("next 指向不存在的阶段 `{next}`"));
                }
            }
            if let Some(rep) = &p.repeat {
                let bounded = rep
                    .get("max_rounds")
                    .or_else(|| rep.get("max_turns"))
                    .is_some();
                if !bounded {
                    push(
                        &path,
                        "repeat 必须带 max_rounds 或 max_turns，否则可能打不完".into(),
                    );
                }
            } else if p.kind != "end" && p.advance == "all_open_consumed" && p.kind == "play" {
                push(
                    &path,
                    "出牌阶段要 repeat（或显式 next），否则只转一圈就结束".into(),
                );
            }
        }
        if self.phases.is_empty() {
            push("$.phases", "至少要有阶段".into());
        }
        if !has_end {
            push("$.phases", "缺少 kind=end 的收尾阶段".into());
        }
        // 每个 action 的 phase 必须反向对得上
        for (i, a) in self.actions.iter().enumerate() {
            let Some(p) = self.phases.iter().find(|p| p.id == a.phase) else {
                push(
                    &format!("$.actions[{i}].phase"),
                    format!("阶段 `{}` 不存在", a.phase),
                );
                continue;
            };
            if !p.open.contains(&a.id) {
                push(
                    &format!("$.actions[{i}]"),
                    format!("挂在阶段 `{}` 上，但该阶段的 open 里没有它", a.phase),
                );
            }
        }
    }

    fn check_actions(&self, push: &mut impl FnMut(&str, String)) {
        let mut ids = BTreeSet::new();
        for (i, a) in self.actions.iter().enumerate() {
            let path = format!("$.actions[{i}]");
            if a.id.is_empty() {
                push(&path, "缺少 id".into());
                continue;
            }
            if !ids.insert(a.id.clone()) {
                push(&path, format!("action id 重复: {}", a.id));
            }
            if !WHO.contains(&a.who.as_str()) {
                push(
                    &path,
                    format!("who 只能是 {}，收到 `{}`", WHO.join("/"), a.who),
                );
            }
            if !TARGET.contains(&a.target.as_str()) {
                push(
                    &path,
                    format!("target 只能是 {}，收到 `{}`", TARGET.join("/"), a.target),
                );
            }
            if a.effects.is_empty() {
                push(&path, "action 至少要有一个效果，否则点了没反应".into());
            }
            for (j, e) in a.effects.iter().enumerate() {
                self.check_effect(&format!("{path}.effects[{j}]"), e, push);
            }
            for (j, p) in a.check.iter().enumerate() {
                check_pred(&format!("{path}.check[{j}]"), p, push);
            }
        }
    }

    fn check_effect(&self, path: &str, e: &Value, push: &mut impl FnMut(&str, String)) {
        let Some(op) = e.get("op").and_then(Value::as_str) else {
            push(path, "effect 缺少 op".into());
            return;
        };
        if !EFFECT_OPS.contains(&op) {
            push(path, format!("未知 effect op `{op}`"));
            return;
        }
        if matches!(op, "move" | "discard") {
            for key in ["from", "to"] {
                if let Some(z) = e.get(key).and_then(Value::as_str) {
                    if !self.zones.iter().any(|x| x.id == z) {
                        push(path, format!("{key} 引用了不存在的区 `{z}`"));
                    }
                }
            }
        }
        if op == "draw" && e.get("seat").is_none() && e.get("to").is_none() {
            push(path, "draw 需要 seat 或 to".into());
        }
        if op == "transfer" {
            for key in ["from", "to", "amount"] {
                if e.get(key).is_none() {
                    push(path, format!("transfer 需要 {key}"));
                }
            }
        }
    }

    fn check_patterns(&self, push: &mut impl FnMut(&str, String)) {
        let mut ids = BTreeSet::new();
        for (i, p) in self.patterns.iter().enumerate() {
            let path = format!("$.patterns[{i}]");
            if p.id.is_empty() {
                push(&path, "缺少 id".into());
                continue;
            }
            if !ids.insert(p.id.clone()) {
                push(&path, format!("pattern id 重复: {}", p.id));
            }
            let Some(obj) = p.matcher.as_object() else {
                push(&path, "match 必须是对象".into());
                continue;
            };
            if obj.is_empty() {
                push(&path, "match 为空".into());
            }
            for k in obj.keys() {
                if !MATCH_OPS.contains(&k.as_str()) {
                    push(&path, format!("未知 match 原语 `{k}`"));
                }
            }
        }
        let Some(beats) = &self.beats else {
            return;
        };
        let Some(b) = beats.as_object() else {
            push("$.beats", "必须是对象".into());
            return;
        };
        if b.is_empty() {
            // 空对象 = 本玩法不比大小（隐藏信息类），直接跳过
            return;
        }
        if self.family_shedding() && self.patterns.len() < 2 {
            push("$.beats", "声明了比大小规则，但 patterns 少于 2 种".into());
        }
        if let Some(f) = b.get("follow").and_then(Value::as_str) {
            if !FOLLOW.contains(&f) {
                push("$.beats.follow", format!("未知 follow `{f}`"));
            }
        }
        if let Some(order) = b.get("order").and_then(Value::as_array) {
            for o in order {
                let Some(id) = o.as_str() else { continue };
                if !ids.contains(id) {
                    push("$.beats.order", format!("引用了不存在的牌型 `{id}`"));
                }
            }
        }
        if self.family_shedding() {
            if !self.patterns.iter().any(|p| p.trump) {
                push(
                    "$.patterns",
                    "出牌类玩法至少要有一个 trump 牌型（炸弹/王炸）".into(),
                );
            }
            if b.get("order").is_none() {
                push("$.beats.order", "出牌类玩法必须声明牌型顺序".into());
            }
        }
    }

    fn family_shedding(&self) -> bool {
        self.beats
            .as_ref()
            .and_then(|b| b.get("follow"))
            .and_then(Value::as_str)
            .map(|f| f == "same_pattern_key_higher")
            .unwrap_or(false)
    }

    fn check_scoring(&self, push: &mut impl FnMut(&str, String)) {
        if self.scoring.is_null() {
            return; // 不计分的玩法
        }
        let Some(s) = self.scoring.as_object() else {
            push("$.scoring", "必须是对象".into());
            return;
        };
        if let Some(stake) = s.get("stake") {
            match stake.as_i64() {
                Some(v) if v > 0 => {}
                _ => push("$.scoring.stake", "必须是正整数".into()),
            }
        }
        if let Some(init) = s.get("wallet").and_then(|w| w.get("init")) {
            if init.get("from").and_then(Value::as_str) != Some("room.credits") {
                push(
                    "$.scoring.wallet.init.from",
                    "一期只支持从房间总额分".into(),
                );
            }
            let split = init.get("split").and_then(Value::as_str).unwrap_or("");
            if !matches!(split, "even" | "winner_takes_all") {
                push("$.scoring.wallet.init.split", format!("未知分法 `{split}`"));
            }
            let rem = init
                .get("remainder")
                .and_then(Value::as_str)
                .unwrap_or("host");
            if !matches!(rem, "host" | "first") {
                push(
                    "$.scoring.wallet.init.remainder",
                    format!("余数只能给 host/first，收到 `{rem}`"),
                );
            }
        }
        let Some(settle) = s.get("settle").and_then(Value::as_array) else {
            push("$.scoring.settle", "至少要有一种结算方式".into());
            return;
        };
        for (i, rule) in settle.iter().enumerate() {
            let path = format!("$.scoring.settle[{i}]");
            let Some(obj) = rule.as_object() else {
                push(&path, "必须是对象".into());
                continue;
            };
            if !obj.contains_key("on_win") && !obj.contains_key("on_tie") {
                push(&path, "需要 on_win 或 on_tie".into());
            }
            if let Some(pay) = obj.get("pay") {
                for key in ["from", "to", "amount"] {
                    if pay.get(key).is_none() {
                        push(&path, format!("pay 需要 {key}"));
                    }
                }
                if let Some(amount) = pay.get("amount").and_then(Value::as_str) {
                    if !FORMULA.contains(&amount) {
                        push(
                            &path,
                            format!("未知金额公式 `{amount}`，只支持 {FORMULA:?}"),
                        );
                    }
                }
                if let Some(div) = pay.get("divide").and_then(Value::as_str) {
                    if !matches!(div, "even" | "winner_takes_all") {
                        push(&path, format!("未知分法 `{div}`"));
                    }
                }
            }
        }
        if let Some(c) = s.get("clamp") {
            if let Some(min) = c.get("min").and_then(Value::as_i64) {
                if min < 0 {
                    push("$.scoring.clamp.min", "不能为负：分数不允许透支".into());
                }
            }
        }
        if let Some(l) = s.get("lifecycle") {
            for key in ["lobby_return", "room_close"] {
                if let Some(v) = l.get(key).and_then(Value::as_str) {
                    let ok = match key {
                        "lobby_return" => matches!(v, "keep" | "reset"),
                        _ => matches!(v, "clear" | "keep"),
                    };
                    if !ok {
                        push(
                            &format!("$.scoring.lifecycle.{key}"),
                            format!("非法取值 `{v}`"),
                        );
                    }
                }
            }
            if l.get("room_close").and_then(Value::as_str) == Some("keep") {
                push(
                    "$.scoring.lifecycle.room_close",
                    "散桌必须清空（keep 会让分数跨房累积）".into(),
                );
            }
        }
    }

    fn check_win(&self, push: &mut impl FnMut(&str, String)) {
        if self.win.is_empty() {
            push("$.win", "至少要有一个胜负条件".into());
            return;
        }
        let mut ids = BTreeSet::new();
        for (i, w) in self.win.iter().enumerate() {
            let path = format!("$.win[{i}]");
            if w.id.is_empty() {
                push(&path, "缺少 id".into());
            } else if !ids.insert(w.id.clone()) {
                push(&path, format!("win id 重复: {}", w.id));
            }
            if !w.when.is_object() && !w.when.is_array() {
                push(&path, "when 必须是对象或数组".into());
            }
            if w.winner.trim().is_empty() {
                push(&path, "winner 不能为空".into());
            }
        }
    }

    fn check_presets(&self, push: &mut impl FnMut(&str, String)) {
        let root = serde_json::to_value(self).unwrap_or(Value::Null);
        for (i, p) in self.presets.iter().enumerate() {
            for (k, _) in &p.overrides {
                let path = format!("$.presets[{i}].overrides.{k}");
                if resolve(&root, k).is_none() {
                    push(&path, "点路径落不到真实字段".into());
                }
            }
        }
    }

    /// 内容哈希：规范化 JSON + sha256，跟 v1 保持同一套算法，方便和既有 `seed_commit` 兼容。
    pub fn content_hash(&self) -> String {
        use sha2::{Digest, Sha256};
        let text =
            crate::config::canonical_json(&serde_json::to_value(self).unwrap_or(Value::Null));
        let mut h = Sha256::new();
        h.update(text.as_bytes());
        h.finalize().iter().map(|b| format!("{b:02x}")).collect()
    }

    pub fn hash8(&self) -> String {
        self.content_hash()[..8].to_string()
    }
}

/// `resolve` / `pipe_sha256` 的小工具，避免在别处重复实现。
fn resolve<'a>(root: &'a Value, path: &str) -> Option<&'a Value> {
    let mut cur = root;
    for seg in path.split('.') {
        if seg.is_empty() {
            return None;
        }
        cur = match cur {
            Value::Object(m) => m.get(seg)?,
            Value::Array(a) => a.get(seg.parse::<usize>().ok()?)?,
            _ => return None,
        };
    }
    Some(cur)
}

fn check_pred(path: &str, p: &Value, push: &mut impl FnMut(&str, String)) {
    if let Some(arr) = p.as_array() {
        for (i, x) in arr.iter().enumerate() {
            check_pred(&format!("{path}[{i}]"), x, push);
        }
        return;
    }
    let Some(obj) = p.as_object() else {
        push(path, "谓词必须是对象或数组".into());
        return;
    };
    for (k, v) in obj {
        match k.as_str() {
            "all" | "any" => {
                let Some(arr) = v.as_array() else {
                    push(path, format!("{k} 需要数组"));
                    continue;
                };
                for (i, x) in arr.iter().enumerate() {
                    check_pred(&format!("{path}.{k}[{i}]"), x, push);
                }
            }
            "not" => check_pred(&format!("{path}.not"), v, push),
            "cmp" => {
                let ok = v.get("lhs").is_some() && v.get("op").is_some() && v.get("rhs").is_some();
                if !ok {
                    push(path, "cmp 需要 lhs/op/rhs".into());
                }
            }
            "match_color_or_value" => {
                if v.get("top").and_then(Value::as_str).is_none() {
                    push(path, "match_color_or_value 需要 top".into());
                }
            }
            "eq" | "neq" | "alive" | "phase" | "turn" | "has_pattern" | "hand_not_empty"
            | "first_of_trick" | "zone_empty" => {}
            other => push(path, format!("未知谓词 `{other}`")),
        }
    }
}

/// 从仓库/磁盘读一份配置（测试与示例用，应用运行时不走这里）。
pub fn read_from_dir(id: &str) -> Option<V2Config> {
    let path = format!("{}/../../../playcards/{id}.json", env!("CARGO_MANIFEST_DIR"));
    std::fs::read_to_string(path)
        .ok()
        .and_then(|t| V2Config::parse(&t).ok())
}
