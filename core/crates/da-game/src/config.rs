//! 配置：加载、校验、预设合并、内容哈希。
//!
//! 配置是玩法差异的唯一来源（技术方案 §6）。内核不出现任何「斗地主专属常数」，
//! 所有数字都从这里的字段读。

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Family {
    Shedding,
    Deduction,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Players {
    pub min: u8,
    pub max: u8,
    #[serde(default)]
    pub default: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Turn {
    #[serde(default = "d_clockwise")]
    pub order: String,
    #[serde(default = "d_host")]
    pub first: String,
    #[serde(default = "d_45")]
    pub timer_sec: u32,
    #[serde(default = "d_next_speaker")]
    pub timeout: String,
}

fn d_clockwise() -> String {
    "clockwise".into()
}
fn d_host() -> String {
    "host".into()
}
fn d_45() -> u32 {
    45
}
fn d_next_speaker() -> String {
    "next_speaker".into()
}

impl Default for Turn {
    fn default() -> Self {
        Self {
            order: d_clockwise(),
            first: d_host(),
            timer_sec: d_45(),
            timeout: d_next_speaker(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PhaseCfg {
    pub id: String,
    pub label: String,
    pub kind: String,
    #[serde(default)]
    pub params: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Preset {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub overrides: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GameConfig {
    pub schema: u32,
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub subtitle: String,
    pub family: Family,
    pub version: String,
    #[serde(default)]
    pub engine: Option<EngineReq>,
    pub players: Players,
    #[serde(default)]
    pub turn: Turn,
    #[serde(default)]
    pub phases: Vec<PhaseCfg>,
    #[serde(default)]
    pub params: Value,
    #[serde(default)]
    pub presets: Vec<Preset>,
    #[serde(default)]
    pub ui: Value,
    /// 未知顶层字段原样保留——否则哈希会漏掉它们，两份不同的配置会算出同一个 hash。
    #[serde(flatten, default)]
    pub extra: BTreeMap<String, Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EngineReq {
    pub min: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Issue {
    pub path: String,
    pub message: String,
}

impl Issue {
    fn new(path: &str, message: impl Into<String>) -> Self {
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

impl GameConfig {
    pub fn parse(text: &str) -> Result<Self, Vec<Issue>> {
        serde_json::from_str::<GameConfig>(text).map_err(|e| vec![Issue::new("$", e.to_string())])
    }

    /// 一款玩法都没装上时的空壳：只用来占住 Room 的"房主配置"字段，
    /// 不含任何玩法内容，也永远走不到开局（大厅会先挡住）。
    pub fn stub() -> Self {
        Self {
            schema: 1,
            id: "undercover".into(),
            name: "—".into(),
            subtitle: String::new(),
            family: Family::Deduction,
            version: "0".into(),
            engine: None,
            players: Players {
                min: 3,
                max: 8,
                default: 5,
            },
            turn: Turn::default(),
            phases: Vec::new(),
            params: serde_json::json!({"words": [], "undercover_by_players": {}}),
            presets: Vec::new(),
            ui: Value::Null,
            extra: BTreeMap::new(),
        }
    }

    /// 从一份 v2 配置拼出等价的 v1 卧底配置：词表取 `cards.pool` 的两个 face，
    /// 卧底人数取 `roles.undercover.by_players`，阶段秒数取 `phases`。
    /// 这样卧底内核不必再随包带一份配置。
    pub fn from_v2(v2: &crate::schema_v2::V2Config) -> Result<Self, Vec<Issue>> {
        let word_at = |item: &Value, i: usize| -> String {
            item.get("faces")
                .and_then(|f| f.as_array())
                .and_then(|f| f.get(i))
                .and_then(|f| f.get("word"))
                .and_then(|w| w.as_str())
                .unwrap_or_default()
                .to_string()
        };
        let mut words = Vec::new();
        for item in &v2.cards.pool {
            let (a, b) = (word_at(item, 0), word_at(item, 1));
            if a.is_empty() || b.is_empty() {
                continue;
            }
            words.push(serde_json::json!({
                "a": a,
                "b": b,
                "tier": item.get("tier").and_then(|t| t.as_str()).unwrap_or_default(),
                "cat": item.get("cat").and_then(|t| t.as_str()).unwrap_or_default(),
            }));
        }
        let role_map = |name: &str| -> Value {
            v2.roles
                .get(name)
                .and_then(|r| r.get("by_players"))
                .cloned()
                .unwrap_or_else(|| serde_json::json!({}))
        };
        let phases: Vec<Value> = v2
            .phases
            .iter()
            .map(|p| {
                serde_json::json!({
                    "id": p.id,
                    "label": p.label,
                    "kind": p.kind,
                    "params": {"sec": p.sec, "timeout": p.timeout},
                })
            })
            .collect();
        // v2 的阶段参数是平铺的（`phases.1.sec`），v1 放进 `params` 里，
        // 所以预设里的点路径要跟着挪一层，否则合并时会找不到字段。
        let presets: Vec<Value> = v2
            .presets
            .iter()
            .map(|p| {
                let mut overrides = serde_json::Map::new();
                {
                    for (path, val) in &p.overrides {
                        let mut parts: Vec<&str> = path.split('.').collect();
                        let ours = parts.first() == Some(&"phases")
                            && parts.len() == 3
                            && parts[2] != "params";
                        if ours {
                            parts.insert(2, "params");
                        }
                        let fixed = if ours {
                            parts.join(".")
                        } else {
                            path.clone()
                        };
                        overrides.insert(fixed, val.clone());
                    }
                }
                serde_json::json!({
                    "id": p.id,
                    "name": p.name,
                    "overrides": overrides,
                })
            })
            .collect();
        let max_rounds = v2
            .phases
            .iter()
            .find(|p| p.kind == "speak")
            .and_then(|p| p.repeat.as_ref())
            .and_then(|r| r.get("max_rounds"))
            .and_then(|v| v.as_u64())
            .unwrap_or(6);
        let json = serde_json::json!({
            "schema": 1,
            "id": v2.id,
            "name": v2.name,
            "subtitle": v2.subtitle,
            "family": "deduction",
            "version": v2.version,
            "engine": {"min": v2.engine.min},
            "players": {
                "min": v2.players.min,
                "max": v2.players.max,
                "default": v2.players.default,
            },
            "phases": phases,
            "params": {
                "words": words,
                "undercover_by_players": role_map("undercover"),
                "blank_by_players": role_map("blank"),
                "max_rounds": max_rounds,
                "scoring_formula": "stake",
            },
            "presets": presets,
            "ui": v2.ui,
            "deduction_rules": serde_json::to_value(crate::engine::RuleBook::from_config(v2))
                .unwrap_or(Value::Null),
        });
        serde_json::from_value(json).map_err(|e| vec![Issue::new("$", e.to_string())])
    }

    /// 应用一个预设（点路径深合并）。不改自身，返回合并后的配置。
    pub fn with_preset(&self, preset_id: &str) -> Result<Self, Vec<Issue>> {
        let Some(p) = self.presets.iter().find(|p| p.id == preset_id) else {
            return Err(vec![Issue::new("presets", format!("未知预设 {preset_id}"))]);
        };
        let mut root =
            serde_json::to_value(self).map_err(|e| vec![Issue::new("$", e.to_string())])?;
        if let Value::Object(map) = &p.overrides {
            for (path, val) in map {
                apply_override(&mut root, path, val.clone())
                    .map_err(|m| vec![Issue::new(&format!("presets.{preset_id}.{path}"), m)])?;
            }
        }
        serde_json::from_value::<GameConfig>(root).map_err(|e| vec![Issue::new("$", e.to_string())])
    }

    /// 规范化 JSON 的 sha256（十六进制全量）。
    pub fn content_hash(&self) -> String {
        use sha2::{Digest, Sha256};
        let v = serde_json::to_value(self).unwrap_or(Value::Null);
        let text = canonical_json(&v);
        let mut h = Sha256::new();
        h.update(text.as_bytes());
        crate::rng::hex32(&h.finalize())
    }

    /// 房间页显示的 8 位哈希。
    pub fn hash8(&self) -> String {
        self.content_hash()[..8].to_string()
    }

    /// v2 派生时附带的判定规则（胜负条件 / 平票策略 / 轮次上限）。
    pub fn rules(&self) -> Option<crate::engine::RuleBook> {
        let v = self.extra.get("deduction_rules")?;
        serde_json::from_value(v.clone()).ok()
    }

    pub fn deduction_params(&self) -> Result<DeductionParams, Vec<Issue>> {
        serde_json::from_value::<DeductionParams>(self.params.clone())
            .map_err(|e| vec![Issue::new("params", e.to_string())])
    }

    pub fn validate(&self) -> Vec<Issue> {
        let mut out = Vec::new();
        if self.schema != 1 {
            out.push(Issue::new("schema", "当前只支持 schema=1"));
        }
        if self.id.is_empty()
            || !self
                .id
                .chars()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
        {
            out.push(Issue::new("id", "只允许小写字母、数字、下划线"));
        }
        if self.name.trim().is_empty() {
            out.push(Issue::new("name", "不能为空"));
        }
        if self.players.min < 2 || self.players.max > 12 || self.players.min > self.players.max {
            out.push(Issue::new("players", "需满足 2 ≤ min ≤ max ≤ 12"));
        }
        if self.players.default < self.players.min || self.players.default > self.players.max {
            out.push(Issue::new("players.default", "必须落在 [min, max] 内"));
        }

        match self.family {
            Family::Deduction => {
                let params = match self.deduction_params() {
                    Ok(p) => p,
                    Err(e) => {
                        out.extend(e);
                        return out;
                    }
                };
                if params.words.is_empty() {
                    out.push(Issue::new("params.words", "至少需要一组词"));
                }
                let mut seen: BTreeMap<(&str, &str), usize> = BTreeMap::new();
                for (i, w) in params.words.iter().enumerate() {
                    if w.a.trim().is_empty() || w.b.trim().is_empty() {
                        out.push(Issue::new(&format!("params.words[{i}]"), "词不能为空"));
                    }
                    if w.a == w.b {
                        out.push(Issue::new(
                            &format!("params.words[{i}]"),
                            "平民词与卧底词不能相同",
                        ));
                    }
                    let key = if w.a <= w.b {
                        (w.a.as_str(), w.b.as_str())
                    } else {
                        (w.b.as_str(), w.a.as_str())
                    };
                    if let Some(prev) = seen.insert(key, i) {
                        out.push(Issue::new(
                            &format!("params.words[{i}]"),
                            format!("与 words[{prev}] 重复"),
                        ));
                    }
                }
                if !params.tiers.is_empty() {
                    for (i, w) in params.words.iter().enumerate() {
                        if !params.tiers.iter().any(|t| t == &w.tier) {
                            out.push(Issue::new(
                                &format!("params.words[{i}].tier"),
                                format!("未知难度 {}", w.tier),
                            ));
                        }
                    }
                }
                for n in self.players.min..=self.players.max {
                    let key = n.to_string();
                    match params.undercover_by_players.get(&key) {
                        None => out.push(Issue::new(
                            "params.undercover_by_players",
                            format!("缺少 {n} 人局的卧底人数"),
                        )),
                        Some(&k) if k == 0 || k * 2 >= n => out.push(Issue::new(
                            "params.undercover_by_players",
                            format!("{n} 人局的卧底人数 {k} 不合法（需 1 ≤ k < n/2）"),
                        )),
                        _ => {}
                    }
                    if let Some(&b) = params.blank_by_players.get(&key) {
                        if b > 0 {
                            out.push(Issue::new(
                                "params.blank_by_players",
                                format!("{n} 人局白板数为 {b}，一期不支持白板"),
                            ));
                        }
                    }
                }
                if params.max_rounds == 0 {
                    out.push(Issue::new("params.max_rounds", "至少 1 轮"));
                }
                for need in ["speak", "vote"] {
                    if !self.phases.iter().any(|p| p.kind == need) {
                        out.push(Issue::new("phases", format!("缺少 kind={need} 的阶段")));
                    }
                }
            }
            Family::Shedding => {
                out.push(Issue::new("family", "shedding 内核尚未实现"));
            }
        }
        out
    }
}

/// `params` 里 deduction 专属的字段。未知字段一律忽略，便于配置先行。
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeductionParams {
    pub words: Vec<WordPair>,
    #[serde(default)]
    pub tiers: Vec<String>,
    #[serde(default)]
    pub undercover_by_players: BTreeMap<String, u8>,
    #[serde(default)]
    pub blank_by_players: BTreeMap<String, u8>,
    #[serde(default)]
    pub max_rounds: u32,
    #[serde(default)]
    pub speak_order: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WordPair {
    pub a: String,
    pub b: String,
    #[serde(default)]
    pub tier: String,
    #[serde(default)]
    pub cat: String,
}

impl DeductionParams {
    /// 只保留当前 `tiers` 允许的题。
    pub fn available_words(&self) -> Vec<&WordPair> {
        if self.tiers.is_empty() {
            self.words.iter().collect()
        } else {
            self.words
                .iter()
                .filter(|w| self.tiers.iter().any(|t| t == &w.tier))
                .collect()
        }
    }

    pub fn undercover_count(&self, players: u8) -> u8 {
        self.undercover_by_players
            .get(&players.to_string())
            .copied()
            .unwrap_or(1)
    }
}

fn apply_override(root: &mut Value, path: &str, val: Value) -> Result<(), String> {
    let mut cur = root;
    let parts: Vec<&str> = path.split('.').collect();
    for (i, part) in parts.iter().enumerate() {
        let last = i + 1 == parts.len();
        match cur {
            Value::Object(map) => {
                if last {
                    if !map.contains_key(*part) {
                        return Err(format!("字段 {part} 不存在"));
                    }
                    map.insert((*part).to_string(), val);
                    return Ok(());
                }
                cur = map
                    .get_mut(*part)
                    .ok_or_else(|| format!("字段 {part} 不存在"))?;
            }
            Value::Array(arr) => {
                let idx: usize = part.parse().map_err(|_| format!("{part} 不是数组下标"))?;
                if idx >= arr.len() {
                    return Err(format!("下标 {idx} 越界（长度 {}）", arr.len()));
                }
                if last {
                    arr[idx] = val;
                    return Ok(());
                }
                cur = &mut arr[idx];
            }
            _ => return Err(format!("{part} 之上不是对象或数组")),
        }
    }
    Err("空路径".into())
}

/// 键排序后的紧凑 JSON，用于跨端一致的哈希。
pub fn canonical_json(v: &Value) -> String {
    fn write(v: &Value, out: &mut String) {
        match v {
            Value::Object(map) => {
                let mut keys: Vec<&String> = map.keys().collect();
                keys.sort();
                out.push('{');
                for (i, k) in keys.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    out.push_str(&serde_json::to_string(k).unwrap_or_default());
                    out.push(':');
                    write(&map[*k], out);
                }
                out.push('}');
            }
            Value::Array(arr) => {
                out.push('[');
                for (i, item) in arr.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    write(item, out);
                }
                out.push(']');
            }
            other => out.push_str(&serde_json::to_string(other).unwrap_or_default()),
        }
    }
    let mut s = String::new();
    write(v, &mut s);
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    fn builtin() -> GameConfig {
        // 卧底配置现在从 v2 派生，仓库里不再单独留一份 v1 正文。
        let v2 = crate::fixtures::v2("undercover");
        GameConfig::from_v2(&v2).expect("v2 应能派生 v1 配置")
    }

    #[test]
    fn builtin_undercover_config_is_valid() {
        let cfg = builtin();
        let issues = cfg.validate();
        assert!(issues.is_empty(), "配置有问题: {issues:?}");
        assert_eq!(cfg.family, Family::Deduction);
        assert!(cfg.deduction_params().unwrap().words.len() > 100);
    }

    #[test]
    fn preset_merge_changes_hash_and_timeout() {
        let cfg = builtin();
        let fast = cfg.with_preset("fast").expect("fast 预设");
        assert_eq!(fast.phases[1].params["sec"], 30);
        assert_ne!(cfg.hash8(), fast.hash8());
        assert_eq!(fast.hash8(), fast.content_hash()[..8]);
    }

    #[test]
    fn tier_filter_keeps_only_hard_words() {
        // 预设本身只管时长；难度过滤看 params.tiers，改了就只剩那一档。
        let mut cfg = builtin();
        cfg.params["tiers"] = serde_json::json!(["hard"]);
        let p = cfg.deduction_params().unwrap();
        assert_eq!(p.tiers, vec!["hard".to_string()]);
        assert!(!p.available_words().is_empty());
        assert!(p.available_words().iter().all(|w| w.tier == "hard"));
    }

    #[test]
    fn duplicate_and_identical_pairs_are_rejected() {
        let mut cfg = builtin();
        let mut params: serde_json::Value = cfg.params.clone();
        params["words"] = serde_json::json!([
            {"a": "苹果", "b": "苹果"},
            {"a": "牛奶", "b": "豆浆"},
            {"a": "豆浆", "b": "牛奶"}
        ]);
        cfg.params = params;
        let issues = cfg.validate();
        assert!(issues.iter().any(|i| i.message.contains("不能相同")));
        assert!(issues.iter().any(|i| i.message.contains("重复")));
    }

    #[test]
    fn bad_undercover_count_is_rejected() {
        let mut cfg = builtin();
        cfg.params["undercover_by_players"]["3"] = serde_json::json!(2);
        let issues = cfg.validate();
        assert!(issues.iter().any(|i| i.message.contains("不合法")));
    }

    #[test]
    fn canonical_json_is_key_order_independent() {
        let a: Value = serde_json::from_str(r#"{"b":1,"a":{"y":2,"x":[1,2]}}"#).unwrap();
        let b: Value = serde_json::from_str(r#"{"a":{"x":[1,2],"y":2},"b":1}"#).unwrap();
        assert_eq!(canonical_json(&a), canonical_json(&b));
    }
}
