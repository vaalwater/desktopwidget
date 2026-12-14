//! 棋盘引擎：网格 + 图层 + 谓词 + 效果 + 判定器。
//!
//! 和 `table.rs` / `shedding.rs` 并列的第三个执行器，由「配置里有没有 `board` 段」
//! 决定谁来跑。这里**不认识任何一款棋**：落子合法性是配置里的 `require` 列表，
//! 落下去发生什么是 `effect` 列表，胜负是 `win` 里的判定器。
//!
//! 信息裁剪在这一层做：`per_seat` + `visibility=self` 的图层（舰队）只输出自己那份，
//! 对手的布局连字节都不会下到对端，客户端拿不到也就不可能看。

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::schema_v2::{BoardPhase, BoardRule, BoardSection, FleetShip, V2Config};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Stage {
    Lobby,
    Playing,
    Over,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BoardOutcome {
    pub winner: u8,
    pub reason: String,
}

#[derive(Clone, Serialize, Deserialize)]
struct Layer {
    id: String,
    label: String,
    role: String,
    per_seat: bool,
    /// `all` 全员可见 / `self` 只有自己可见（配置里的 visibility）。
    vis: String,
    glyphs: BTreeMap<String, String>,
    /// `per_seat=false` 时的那张图
    cells: Vec<Option<String>>,
    /// `per_seat=true` 时每个座位各一张
    per: Vec<Vec<Option<String>>>,
}

impl Layer {
    fn get(&self, owner: u8, idx: usize) -> Option<&String> {
        if self.per_seat {
            self.per
                .get(owner as usize)
                .and_then(|c| c.get(idx))
                .and_then(|v| v.as_ref())
        } else {
            self.cells.get(idx).and_then(|v| v.as_ref())
        }
    }

    fn set(&mut self, owner: u8, idx: usize, v: Option<String>) {
        if self.per_seat {
            if let Some(c) = self.per.get_mut(owner as usize) {
                if idx < c.len() {
                    c[idx] = v;
                }
            }
        } else if idx < self.cells.len() {
            self.cells[idx] = v;
        }
    }

    fn snapshot(&self, owner: u8) -> Vec<Option<String>> {
        if self.per_seat {
            self.per
                .get(owner as usize)
                .cloned()
                .unwrap_or_else(|| vec![None; self.cells.len()])
        } else {
            self.cells.clone()
        }
    }
}

/// 一个座位摆好的一件兵器：占的格子 + 每个格子相对锚点的偏移（判要害用）。
#[derive(Clone, Serialize, Deserialize)]
struct Placed {
    cells: Vec<usize>,
    rel: Vec<(i32, i32)>,
    /// 要害格（机头之类）跟着一起转完的相对坐标。
    head_rel: Vec<(i32, i32)>,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct BoardGame {
    cfg: V2Config,
    rows: usize,
    cols: usize,
    seats: usize,
    layers: Vec<Layer>,
    phase: usize,
    turn: u8,
    /// 布阵之后真正动过几手（开炮之类）。为 0 说明「刚开战还没开枪」，允许反悔重摆。
    acted: u32,
    /// 并行阶段里谁已经交了（布阵）。
    submitted: Vec<bool>,
    /// 座位 → 兵器 id → 占的格子。结算与「还剩几件」都读它。
    placed: Vec<BTreeMap<String, Placed>>,
    stage: Stage,
    outcome: Option<BoardOutcome>,
    last: Option<Value>,
}

fn idx_of(r: usize, c: usize, cols: usize) -> usize {
    r * cols + c
}

/// 旋转：新客户端发 rot（0..3），老接口的 dir=h/v 映射成 0/1。
fn rot_of(act: &Value) -> u32 {
    act.get("rot")
        .and_then(Value::as_u64)
        .map(|r| r as u32)
        .unwrap_or(match act.get("dir").and_then(Value::as_str).unwrap_or("h") {
            "v" => 1,
            _ => 0,
        })
}

/// 形状和它的要害格一起转：规范化只按形状的包围盒来，
/// 否则单独转一个点会被重新规范化到 (0,0)，机头就丢了。
fn rotate_with(shape: &[[i32; 2]], extra: &[[i32; 2]], rot: u32) -> Vec<(i32, i32)> {
    let mut cur: Vec<(i32, i32)> = shape.iter().map(|c| (c[0], c[1])).collect();
    let mut pts: Vec<(i32, i32)> = extra.iter().map(|c| (c[0], c[1])).collect();
    for _ in 0..(rot % 4) {
        let max_r = cur.iter().map(|c| c.0).max().unwrap_or(0);
        cur = cur.iter().map(|&(r, c)| (c, max_r - r)).collect();
        pts = pts.iter().map(|&(r, c)| (c, max_r - r)).collect();
        let min_r = cur.iter().map(|c| c.0).min().unwrap_or(0);
        let min_c = cur.iter().map(|c| c.1).min().unwrap_or(0);
        for p in cur.iter_mut() {
            p.0 -= min_r;
            p.1 -= min_c;
        }
        for p in pts.iter_mut() {
            p.0 -= min_r;
            p.1 -= min_c;
        }
    }
    pts
}

/// 把规范化过的形状（最小行/列都是 0）顺时针转 `rot` 个 90°，再规范化一次。
fn rotate(shape: &[[i32; 2]], rot: u32) -> Vec<(i32, i32)> {
    let mut cur: Vec<(i32, i32)> = shape.iter().map(|c| (c[0], c[1])).collect();
    for _ in 0..(rot % 4) {
        let max_r = cur.iter().map(|c| c.0).max().unwrap_or(0);
        let mut next: Vec<(i32, i32)> = cur.iter().map(|&(r, c)| (c, max_r - r)).collect();
        let min_r = next.iter().map(|c| c.0).min().unwrap_or(0);
        let min_c = next.iter().map(|c| c.1).min().unwrap_or(0);
        for p in &mut next {
            p.0 -= min_r;
            p.1 -= min_c;
        }
        cur = next;
    }
    cur
}

impl BoardGame {
    pub fn new(cfg: V2Config, seats: usize, _seed: u64) -> Self {
        let seats = seats.clamp(cfg.players.min as usize, cfg.players.max as usize);
        let sec = cfg.board.clone().expect("没有 board 段不该走棋盘引擎");
        let rows = sec.rows.max(1) as usize;
        let cols = sec.cols.max(1) as usize;
        let layers = sec
            .layers
            .iter()
            .map(|l| Layer {
                id: l.id.clone(),
                label: if l.label.is_empty() {
                    l.id.clone()
                } else {
                    l.label.clone()
                },
                role: l.role.clone(),
                per_seat: l.per_seat,
                vis: l.visibility.clone(),
                glyphs: l.glyphs.clone(),
                cells: vec![None; rows * cols],
                per: if l.per_seat {
                    vec![vec![None; rows * cols]; seats]
                } else {
                    Vec::new()
                },
            })
            .collect();
        Self {
            cfg,
            rows,
            cols,
            seats,
            layers,
            phase: 0,
            turn: 0,
            acted: 0,
            submitted: vec![false; seats],
            placed: vec![BTreeMap::new(); seats],
            stage: Stage::Lobby,
            outcome: None,
            last: None,
        }
    }

    fn sec(&self) -> &BoardSection {
        self.cfg.board.as_ref().expect("棋盘引擎缺 board 段")
    }

    fn cur(&self) -> &BoardPhase {
        let phases = &self.sec().phases;
        &phases[self.phase.min(phases.len().saturating_sub(1))]
    }

    pub fn start(&mut self) -> Result<(), String> {
        if self.sec().phases.is_empty() {
            return Err("配置里没有阶段".into());
        }
        self.phase = 0;
        self.turn = 0;
        self.acted = 0;
        self.submitted = vec![false; self.seats];
        self.placed = vec![BTreeMap::new(); self.seats];
        self.outcome = None;
        self.last = None;
        self.stage = Stage::Playing;
        Ok(())
    }

    pub fn stage(&self) -> Stage {
        self.stage
    }

    pub fn outcome(&self) -> Option<&BoardOutcome> {
        self.outcome.as_ref()
    }

    pub fn phase_id(&self) -> &str {
        &self.cur().id
    }

    pub fn phase_label(&self) -> &str {
        let p = self.cur();
        if p.label.is_empty() {
            &p.id
        } else {
            &p.label
        }
    }

    pub fn parallel(&self) -> bool {
        self.cur().turn == "parallel"
    }

    pub fn phase_sec(&self) -> u32 {
        self.cur().sec.max(1)
    }

    /// 该谁动：并行阶段给第一个还没交的人，轮流阶段给当前座位。
    pub fn turn(&self) -> u8 {
        if self.parallel() {
            for (i, done) in self.submitted.iter().enumerate() {
                if !done {
                    return i as u8;
                }
            }
            0
        } else {
            self.turn
        }
    }

    pub fn submitted(&self, seat: u8) -> bool {
        self.submitted.get(seat as usize).copied().unwrap_or(false)
    }

    fn layer_index(&self, id: &str) -> Option<usize> {
        self.layers.iter().position(|l| l.id == id)
    }

    fn owner_of(&self, seat: u8, who: &str) -> u8 {
        match who {
            "opponent" => (seat + 1) % self.seats as u8,
            _ => seat,
        }
    }

    // 动作 ----------------------------------------------------------------

    /// 把客户端给的位置展开成一串格子下标（外加每格相对锚点的偏移）。
    /// 布阵是「锚点 + 旋转 + 形状（直线兵种就是一条 len 长的直线）」。
    fn cells_of(&self, id: &str, act: &Value) -> Result<(Vec<usize>, Vec<(i32, i32)>), String> {
        let at = act.get("at").and_then(Value::as_array);
        if id == "deploy" {
            let Some(at) = at else {
                return Err("缺少落点".into());
            };
            let (r, c) = pair(at)?;
            let ship = act.get("ship").and_then(Value::as_str).unwrap_or("");
            let Some(def) = self.sec().fleet.iter().find(|s| s.id == ship) else {
                return Err(format!("没有这艘船：{ship}"));
            };
            let rot = rot_of(act);
            let offs: Vec<(i32, i32)> = if def.shape.is_empty() {
                let len = def.len.max(1) as i32;
                (0..len)
                    .map(|i| if rot % 2 == 1 { (i, 0) } else { (0, i) })
                    .collect()
            } else {
                rotate(&def.shape, rot)
            };
            let mut out = Vec::with_capacity(offs.len());
            for (dr, dc) in &offs {
                let rr = r as i32 + dr;
                let cc = c as i32 + dc;
                if rr < 0 || cc < 0 || rr >= self.rows as i32 || cc >= self.cols as i32 {
                    return Err("超出棋盘".into());
                }
                out.push(idx_of(rr as usize, cc as usize, self.cols));
            }
            return Ok((out, offs));
        }
        let Some(at) = at else {
            return Ok((Vec::new(), Vec::new()));
        };
        let (r, c) = pair(at)?;
        if r >= self.rows || c >= self.cols {
            return Err("超出棋盘".into());
        }
        Ok((vec![idx_of(r, c, self.cols)], vec![(0, 0)]))
    }

    fn token_of(&self, rule: &BoardRule, act: &Value) -> Option<String> {
        if rule.token.is_empty() {
            return None;
        }
        let ship = act.get("ship").and_then(Value::as_str).unwrap_or("");
        Some(rule.token.replace("<id>", ship))
    }

    pub fn act(&mut self, seat: u8, act: &Value) -> Result<(), String> {
        if self.stage != Stage::Playing {
            return Err("这一局已经结束了".into());
        }
        if seat as usize >= self.seats {
            return Err("没有这个座位".into());
        }
        let id = act.get("act").and_then(Value::as_str).unwrap_or("");
        // 刚开战、一发还没打时想挪飞机：自动退回布阵再摆，用户不用先按「重摆」。
        if id == "deploy" {
            let deploy_at = self
                .sec()
                .phases
                .iter()
                .position(|p| p.actions.iter().any(|a| a == "deploy"));
            if let Some(deploy_at) = deploy_at {
                if self.phase == deploy_at + 1 && self.acted == 0 {
                    self.reset_deploy(seat)?;
                }
            }
        }
        let phase = self.cur().clone();
        if !phase.actions.iter().any(|a| a == id) {
            return Err(format!("现在只能{}", phase.label));
        }
        if phase.turn == "parallel" {
            if self.submitted[seat as usize] {
                return Err("这一手已经交了".into());
            }
        } else if self.turn != seat {
            return Err("还没轮到你".into());
        }

        if id == "resign" {
            let winner = if self.seats > 1 {
                (seat + 1) % self.seats as u8
            } else {
                0
            };
            self.finish(winner, format!("{} 认输", seat + 1));
            return Ok(());
        }
        if id == "pass" {
            self.after_action(seat);
            return Ok(());
        }

        let Some(rule) = self.sec().rules.get(id).cloned() else {
            return Err(format!("动作 {id} 没有规则"));
        };
        // 形状兵种允许直接点机头：`head_at` 是机头那一格，锚点自己反推。
        let mut act = act.clone();
        if let Some(head_at) = act.get("head_at").and_then(|v| v.as_array()) {
            let ship_id = act.get("ship").and_then(Value::as_str).unwrap_or("");
            let rot = rot_of(&act);
            let head = self
                .sec()
                .fleet
                .iter()
                .find(|s| s.id == ship_id)
                .map(|d| rotate_with(&d.shape, &d.head, rot))
                .and_then(|h| h.first().copied());
            if let (Some(head), Some(r), Some(c)) = (
                head,
                head_at.first().and_then(Value::as_i64),
                head_at.get(1).and_then(Value::as_i64),
            ) {
                // 点机头落位时，如果整架飞机超出棋盘就整体往里推一格不越界为止，
                // 不因为点了边缘就一直报「超出棋盘」。
                let shape = self
                    .sec()
                    .fleet
                    .iter()
                    .find(|s| s.id == ship_id)
                    .map(|d| rotate(&d.shape, rot))
                    .unwrap_or_default();
                let h = shape.iter().map(|p| p.0).max().unwrap_or(0) as i64;
                let w = shape.iter().map(|p| p.1).max().unwrap_or(0) as i64;
                let rows = self.rows as i64;
                let cols = self.cols as i64;
                let top = (rows - 1 - h).max(0);
                let left = (cols - 1 - w).max(0);
                let r0 = (r - head.0 as i64).clamp(0, top);
                let c0 = (c - head.1 as i64).clamp(0, left);
                act["at"] = json!([r0, c0]);
            }
        }
        let (cells, rel) = self.cells_of(id, &act)?;

        // 一次性：每艘船只能放一次
        // 同一件兵器再摆一次就是挪位置：先把旧位置清掉，别逼人先点重摆。
        if rule.once_per == "fleet" {
            let ship = act.get("ship").and_then(Value::as_str).unwrap_or("");
            if self.placed[seat as usize].contains_key(ship) {
                self.lift(seat, ship);
            }
        }
        for c in &rule.require {
            self.check(seat, c, &cells)?;
        }

        // 命中与否在动手之前就知道：看对手的 own 图层这一格有没有东西。
        if let Some(&cell) = cells.first() {
            if let Some(li) = self.layers.iter().position(|l| l.role == "own" && l.per_seat) {
                let foe = (seat + 1) % self.seats as u8;
                let hit = self.layers[li].get(foe, cell).is_some();
                self.last = Some(json!({
                    "seat": seat,
                    "at": [cell / self.cols, cell % self.cols],
                    "hit": hit,
                    "act": id,
                }));
            }
        }

        if let Some(tok) = self.token_of(&rule, &act) {
            if let Some(li) = self.layer_index(&rule.layer) {
                for &cell in &cells {
                    self.layers[li].set(seat, cell, Some(tok.clone()));
                }
            }
        }
        for e in &rule.effect {
            self.effect(seat, e, &cells)?;
        }
        if id != "deploy" {
            self.acted += 1;
        }
        if rule.once_per == "fleet" {
            let ship = act.get("ship").and_then(Value::as_str).unwrap_or("").to_string();
            let head_rel = self
                .sec()
                .fleet
                .iter()
                .find(|s| s.id == ship)
                .map(|d| rotate_with(&d.shape, &d.head, rot_of(&act)))
                .unwrap_or_default();
            self.placed[seat as usize].insert(
                ship,
                Placed {
                    cells: cells.clone(),
                    rel,
                    head_rel,
                },
            );
        }
        self.after_action(seat);
        Ok(())
    }

    fn after_action(&mut self, seat: u8) {
        let phase = self.cur().clone();
        if phase.turn == "parallel" {
            // 并行阶段不是"动一下就算交"：布阵要整支舰队摆完才算交，
            // 否则摆第一艘船就把自己锁死，剩下的船再也放不下去。
            let needs_fleet = phase.actions.iter().any(|a| a == "deploy")
                && self
                    .sec()
                    .rules
                    .get("deploy")
                    .map(|r| r.once_per == "fleet")
                    .unwrap_or(false);
            let done = if needs_fleet {
                let placed = &self.placed[seat as usize];
                self.sec().fleet.iter().all(|s| placed.contains_key(&s.id))
            } else {
                true
            };
            if done {
                self.submitted[seat as usize] = true;
                if self.submitted.iter().all(|b| *b) {
                    self.next_phase();
                }
            }
        } else {
            self.turn = (seat + 1) % self.seats as u8;
        }
        if self.stage == Stage::Playing {
            if let Some(o) = self.judge() {
                self.stage = Stage::Over;
                self.outcome = Some(o);
            }
        }
    }

    fn next_phase(&mut self) {
        let phases = &self.sec().phases;
        if self.phase + 1 < phases.len() {
            self.phase += 1;
            self.submitted = vec![false; self.seats];
            self.turn = 0;
        } else {
            // 收尾阶段都走完了，还没人赢：按未沉没的船数判个高低。
            self.stage = Stage::Over;
            self.outcome = Some(self.judge_tie());
        }
    }

    // 谓词 ----------------------------------------------------------------

    fn check(&self, seat: u8, c: &Value, cells: &[usize]) -> Result<(), String> {
        let Some(obj) = c.as_object() else {
            return Err("谓词格式错".into());
        };
        for (k, v) in obj {
            match k.as_str() {
                "in_bounds" => {
                    if cells.iter().any(|i| *i >= self.rows * self.cols) {
                        return Err("超出棋盘".into());
                    }
                }
                "cell_empty" => {
                    let layer = v.as_str().unwrap_or("");
                    let Some(li) = self.layer_index(layer) else {
                        return Err(format!("没有图层 {layer}"));
                    };
                    for &cell in cells {
                        if self.layers[li].get(seat, cell).is_some() {
                            return Err("这里已经占了".into());
                        }
                    }
                }
                "cell_empty_in" => {
                    let layer = v.as_str().unwrap_or("");
                    let Some(li) = self.layer_index(layer) else {
                        return Err(format!("没有图层 {layer}"));
                    };
                    for &cell in cells {
                        if self.layers[li].get(seat, cell).is_some() {
                            return Err("这里已经打过了".into());
                        }
                    }
                }
                "cell_empty_all" => {
                    let layer = v.as_str().unwrap_or("");
                    let Some(li) = self.layer_index(layer) else {
                        return Err(format!("没有图层 {layer}"));
                    };
                    for &cell in cells {
                        for s in 0..self.seats {
                            if self.layers[li].get(s as u8, cell).is_some() {
                                return Err("这里已经有子了".into());
                            }
                        }
                    }
                }
                "forbidden_line" => {
                    // 长连禁手：只对配置里点名的座位生效（五子棋是黑方 = 先手）。
                    let layer = v.get("layer").and_then(Value::as_str).unwrap_or("");
                    let Some(li) = self.layer_index(layer) else {
                        return Err(format!("没有图层 {layer}"));
                    };
                    let scope = v.get("for_seat").and_then(Value::as_str).unwrap_or("all");
                    let applies = match scope {
                        "first" => seat == 0,
                        "second" => seat == 1,
                        _ => true,
                    };
                    if !applies {
                        continue;
                    }
                    let count = v.get("count").and_then(Value::as_u64).unwrap_or(5) as usize;
                    let dirs: Vec<(isize, isize)> = v
                        .get("dirs")
                        .and_then(Value::as_array)
                        .map(|a| {
                            a.iter()
                                .filter_map(|d| {
                                    let r = d.get(0)?.as_i64()? as isize;
                                    let c = d.get(1)?.as_i64()? as isize;
                                    Some((r, c))
                                })
                                .collect()
                        })
                        .unwrap_or_else(|| vec![(0, 1), (1, 0), (1, 1), (1, -1)]);
                    let rows = self.rows as isize;
                    let cols = self.cols as isize;
                    let occupied = |i: isize| -> bool {
                        if i < 0 || i >= rows * cols {
                            return false;
                        }
                        let i = i as usize;
                        self.layers[li].get(seat, i).is_some() || cells.contains(&i)
                    };
                    for &cell in cells {
                        let (r0, c0) = ((cell / self.cols) as isize, (cell % self.cols) as isize);
                        for &(dr, dc) in &dirs {
                            let mut n = 1usize;
                            let (mut r, mut c) = (r0 + dr, c0 + dc);
                            while occupied(r * cols + c) {
                                n += 1;
                                r += dr;
                                c += dc;
                            }
                            let (mut r, mut c) = (r0 - dr, c0 - dc);
                            while occupied(r * cols + c) {
                                n += 1;
                                r -= dr;
                                c -= dc;
                            }
                            if n > count {
                                return Err(format!(
                                    "长连禁手：这一手会连成 {n} 子"
                                ));
                            }
                        }
                    }
                }
                "line_shape" => {
                    if cells.len() < 2 {
                        return Err("摆不下".into());
                    }
                    let (r0, c0) = (cells[0] / self.cols, cells[0] % self.cols);
                    let (r1, c1) = (cells[1] / self.cols, cells[1] % self.cols);
                    let step = (r1 as isize - r0 as isize, c1 as isize - c0 as isize);
                    if step != (0, 1) && step != (1, 0) {
                        return Err("只能横竖摆".into());
                    }
                    for (i, &cell) in cells.iter().enumerate() {
                        let r = cell / self.cols;
                        let c = cell % self.cols;
                        if (r as isize, c as isize)
                            != (r0 as isize + step.0 * i as isize, c0 as isize + step.1 * i as isize)
                        {
                            return Err("只能横竖摆".into());
                        }
                    }
                }
                "count_max" => {
                    let layer = v.get("layer").and_then(Value::as_str).unwrap_or("");
                    let n = v.get("n").and_then(Value::as_u64).unwrap_or(0) as usize;
                    if let Some(li) = self.layer_index(layer) {
                        let mut count = 0;
                        for i in 0..self.rows * self.cols {
                            if self.layers[li].get(seat, i).is_some() {
                                count += 1;
                            }
                        }
                        if count > n {
                            return Err(format!("最多 {n} 个"));
                        }
                    }
                }
                other => return Err(format!("不认识的谓词 {other}")),
            }
        }
        Ok(())
    }

    // 效果 ----------------------------------------------------------------

    fn effect(&mut self, seat: u8, e: &Value, cells: &[usize]) -> Result<(), String> {
        let Some(obj) = e.as_object() else {
            return Err("效果格式错".into());
        };
        for (k, v) in obj {
            match k.as_str() {
                "mark" => {
                    let layer = v.get("layer").and_then(Value::as_str).unwrap_or("");
                    let token = v.get("token").and_then(Value::as_str).unwrap_or("");
                    let who = v.get("of").and_then(Value::as_str).unwrap_or("self");
                    let owner = self.owner_of(seat, who);
                    if let Some(li) = self.layer_index(layer) {
                        for &cell in cells {
                            self.layers[li].set(owner, cell, Some(token.to_string()));
                        }
                    }
                }
                "reveal" => {
                    let layer = v.get("layer").and_then(Value::as_str).unwrap_or("");
                    let who = v.get("of").and_then(Value::as_str).unwrap_or("opponent");
                    let owner = self.owner_of(seat, who);
                    if let Some(li) = self.layer_index(layer) {
                        for &cell in cells {
                            let existing = self.layers[li].get(owner, cell).cloned();
                            let shown = match existing {
                                Some(t) => format!("{t}.shown"),
                                None => continue,
                            };
                            self.layers[li].set(owner, cell, Some(shown));
                        }
                    }
                }
                "if_occupied" => {
                    let layer = v.get("layer").and_then(Value::as_str).unwrap_or("");
                    let who = v.get("of").and_then(Value::as_str).unwrap_or("opponent");
                    let owner = self.owner_of(seat, who);
                    let hit = match (self.layer_index(layer), cells.first()) {
                        (Some(li), Some(&cell)) => self.layers[li].get(owner, cell).is_some(),
                        _ => false,
                    };
                    let branch = if hit { "then" } else { "else" };
                    let list = v
                        .get(branch)
                        .and_then(Value::as_array)
                        .cloned()
                        .unwrap_or_default();
                    for sub in &list {
                        self.effect(seat, sub, cells)?;
                    }
                }
                other => return Err(format!("不认识的效果 {other}")),
            }
        }
        Ok(())
    }

    // 判定 ----------------------------------------------------------------

    fn judge(&self) -> Option<BoardOutcome> {
        for w in &self.sec().win {
            let Some(obj) = w.as_object() else { continue };
            for (k, v) in obj {
                match k.as_str() {
                    "eliminate" => {
                        // 布阵还没结束（有人一艘没摆）时谈不上"全军覆没"，
                        // 否则第一个人摆完第一艘船就把他判赢了。
                        if !self.placed.iter().all(|m| !m.is_empty()) {
                            continue;
                        }
                        let layer = v.get("layer").and_then(Value::as_str).unwrap_or("");
                        let prefix = v.get("token_prefix").and_then(Value::as_str).unwrap_or("");
                        let Some(li) = self.layer_index(layer) else { continue };
                        let mut alive = Vec::new();
                        for s in 0..self.seats {
                            let had_ships = !self.placed[s].is_empty();
                            if !had_ships {
                                continue;
                            }
                            let left = self.sec().fleet.iter().any(|ship| {
                                !self.sunk(s as u8, ship, li, prefix)
                            });
                            if left {
                                alive.push(s);
                            }
                        }
                        if alive.is_empty() {
                            // 都清空了（理论上不会）：先手赢。
                            return Some(BoardOutcome {
                                winner: 0,
                                reason: "全部沉没".into(),
                            });
                        }
                        if alive.len() == 1 {
                            let winner = alive[0] as u8;
                            return Some(BoardOutcome {
                                winner,
                                reason: "对手全军覆没".into(),
                            });
                        }
                    }
                    "line" => {
                        let layer = v.get("layer").and_then(Value::as_str).unwrap_or("");
                        let count = v.get("count").and_then(Value::as_u64).unwrap_or(5) as usize;
                        let exact = v.get("exact").and_then(Value::as_bool).unwrap_or(false);
                        let dirs: Vec<(isize, isize)> = v
                            .get("dirs")
                            .and_then(Value::as_array)
                            .map(|a| {
                                a.iter()
                                    .filter_map(|d| {
                                        let r = d.get(0)?.as_i64()? as isize;
                                        let c = d.get(1)?.as_i64()? as isize;
                                        Some((r, c))
                                    })
                                    .collect()
                            })
                            .unwrap_or_else(|| vec![(0, 1), (1, 0), (1, 1), (1, -1)]);
                        let Some(li) = self.layer_index(layer) else { continue };
                        let rows = self.rows as isize;
                        let cols = self.cols as isize;
                        for s in 0..self.seats {
                            for i in 0..self.rows * self.cols {
                                if self.layers[li].get(s as u8, i).is_none() {
                                    continue;
                                }
                                let (r0, c0) = ((i / self.cols) as isize, (i % self.cols) as isize);
                                for &(dr, dc) in &dirs {
                                    // 只从一段的起点开始数，避免重复计。
                                    let (pr, pc) = (r0 - dr, c0 - dc);
                                    if pr >= 0
                                        && pc >= 0
                                        && pr < rows
                                        && pc < cols
                                        && self.layers[li]
                                            .get(s as u8, (pr * cols + pc) as usize)
                                            .is_some()
                                    {
                                        continue;
                                    }
                                    let mut n = 0usize;
                                    let (mut r, mut c) = (r0, c0);
                                    while r >= 0
                                        && c >= 0
                                        && r < rows
                                        && c < cols
                                        && self.layers[li]
                                            .get(s as u8, (r * cols + c) as usize)
                                            .is_some()
                                    {
                                        n += 1;
                                        r += dr;
                                        c += dc;
                                    }
                                    let ok = if exact { n == count } else { n >= count };
                                    if ok {
                                        return Some(BoardOutcome {
                                            winner: s as u8,
                                            reason: format!("连成 {n} 子"),
                                        });
                                    }
                                }
                            }
                        }
                    }
                    "resign" => {}
                    _ => {}
                }
            }
        }
        None
    }

    /// 某个座位的一件兵器是不是已经报废。
    /// `sink=all`：形状里每一格都挨过打；`sink=head`：要害格挨过打就算。
    /// 还没摆下去的一律算没报废（布阵中途不判输）。
    fn sunk(&self, owner: u8, ship: &FleetShip, li: usize, prefix: &str) -> bool {
        let Some(p) = self.placed.get(owner as usize).and_then(|m| m.get(&ship.id)) else {
            return false;
        };
        let head = &p.head_rel;
        let mut hits = 0usize;
        for (i, &cell) in p.cells.iter().enumerate() {
            let hit = self.layers[li]
                .get(owner, cell)
                .map(|t| !t.starts_with(prefix))
                .unwrap_or(false);
            if !hit {
                continue;
            }
            hits += 1;
            if ship.sink == "head" && p.rel.get(i).map(|r| head.contains(r)).unwrap_or(false) {
                return true;
            }
        }
        if ship.sink == "head" {
            false
        } else {
            hits >= p.cells.len() && !p.cells.is_empty()
        }
    }

    /// 收尾还没判出输赢：按没报废的兵器数比。
    fn judge_tie(&self) -> BoardOutcome {
        let mut best = (0u8, 0usize);
        for s in 0..self.seats {
            let n = self.placed[s].len();
            if n > best.1 {
                best = (s as u8, n);
            }
        }
        BoardOutcome {
            winner: best.0,
            reason: "打完所有阶段，按剩余舰船判定".into(),
        }
    }

    fn finish(&mut self, winner: u8, reason: String) {
        self.stage = Stage::Over;
        self.outcome = Some(BoardOutcome { winner, reason });
    }

    /// 把已摆好的一件兵器从盘上拿下来（挪位置用）。
    fn lift(&mut self, seat: u8, ship: &str) {
        let Some(p) = self.placed[seat as usize].remove(ship) else {
            return;
        };
        let layer = self
            .sec()
            .rules
            .get("deploy")
            .map(|r| r.layer.clone())
            .unwrap_or_default();
        if let Some(li) = self.layer_index(&layer) {
            for c in p.cells {
                self.layers[li].set(seat, c, None);
            }
        }
    }

    /// 布阵摆歪了重来：清掉自己已摆的东西。
    /// 布阵期随时可改；如果有人已经摆完、阶段自动推进到开战，只要**还没人开过枪**也允许退回布阵。
    pub fn reset_deploy(&mut self, seat: u8) -> Result<(), String> {
        if self.stage != Stage::Playing {
            return Err("这一局已经结束了".into());
        }
        let deploy_at = self
            .sec()
            .phases
            .iter()
            .position(|p| p.actions.iter().any(|a| a == "deploy"))
            .ok_or("这个玩法没有布阵阶段")?;
        if self.phase == deploy_at {
            if self.submitted(seat) {
                // 交过也能改回：把自己退回未提交，重新摆一遍再交。
                self.submitted[seat as usize] = false;
            }
        } else if self.phase == deploy_at + 1 && self.acted == 0 {
            // 刚开战、一发都还没打：退回布阵期，其他人保持已交。
            self.phase = deploy_at;
            self.turn = 0;
            self.submitted[seat as usize] = false;
            for s in 0..self.seats {
                if s as u8 != seat {
                    self.submitted[s] = self.placed[s].len() > 0;
                }
            }
        } else {
            return Err("已经开打了，不能重摆".into());
        }
        let layer = self
            .sec()
            .rules
            .get("deploy")
            .map(|r| r.layer.clone())
            .unwrap_or_default();
        if let Some(li) = self.layer_index(&layer) {
            for i in 0..self.rows * self.cols {
                if self.layers[li]
                    .get(seat, i)
                    .map(|t| t.starts_with("ship"))
                    .unwrap_or(false)
                {
                    self.layers[li].set(seat, i, None);
                }
            }
        }
        self.placed[seat as usize].clear();
        Ok(())
    }

    /// 一键布阵（熟人局懒得一艘艘拖）：按行优先把剩下的船铺满。
    pub fn auto_deploy(&mut self, seat: u8) -> Result<(), String> {
        if self.stage != Stage::Playing {
            return Err("这一局已经结束了".into());
        }
        if !self.cur().actions.iter().any(|a| a == "deploy") {
            return Err("现在不是布阵阶段".into());
        }
        if self.submitted(seat) {
            return Err("已经交过了".into());
        }
        for _ in 0..=self.sec().fleet.len() {
            if self.placed[seat as usize].len() >= self.sec().fleet.len() {
                break;
            }
            let Some(act) = self.deploy_move(seat) else { break };
            self.act(seat, &act)?;
        }
        Ok(())
    }

    // 超时代打 ------------------------------------------------------------

    /// 布阵怎么走：按行优先找第一处放得下的位置（形状兵种逐个旋转试）。
    fn deploy_move(&self, seat: u8) -> Option<Value> {
        let li = self
            .sec()
            .rules
            .get("deploy")
            .and_then(|r| self.layer_index(&r.layer))?;
        for ship in &self.sec().fleet {
            if self.placed[seat as usize].contains_key(&ship.id) {
                continue;
            }
            let variants: Vec<(Vec<(i32, i32)>, u32)> = if ship.shape.is_empty() {
                let len = ship.len.max(1) as i32;
                vec![
                    ((0..len).map(|i| (0, i)).collect(), 0),
                    ((0..len).map(|i| (i, 0)).collect(), 1),
                ]
            } else {
                (0..4).map(|r| (rotate(&ship.shape, r), r)).collect()
            };
            for (offs, rot) in variants {
                let h = offs.iter().map(|p| p.0).max().unwrap_or(0) as usize;
                let w = offs.iter().map(|p| p.1).max().unwrap_or(0) as usize;
                if h >= self.rows || w >= self.cols {
                    continue;
                }
                for r in 0..=self.rows - 1 - h {
                    for c in 0..=self.cols - 1 - w {
                        let free = offs.iter().all(|&(dr, dc)| {
                            self.layers[li]
                                .get(seat, idx_of(r + dr as usize, c + dc as usize, self.cols))
                                .is_none()
                        });
                        if free {
                            return Some(json!({
                                "act":"deploy","ship":ship.id,"at":[r,c],"rot":rot
                            }));
                        }
                    }
                }
            }
        }
        None
    }

    /// 到点没动作时代他走一手。布阵按行优先铺，射击按行优先挑第一个没打过的格。
    pub fn auto_move(&self) -> Option<Value> {
        if self.stage != Stage::Playing {
            return None;
        }
        let seat = self.turn();
        let id = self.cur().actions.iter().find(|a| *a != "resign")?.clone();
        if id == "deploy" {
            return self.deploy_move(seat).or_else(|| Some(json!({"act":"pass"})));
        }
        if self.cfg.board.as_ref().and_then(|b| b.rules.get(&id)).is_some() {
            let layer = &self.sec().rules[&id].layer;
            if let Some(li) = self.layer_index(layer) {
                // 公共盘（visibility=all）上任何人的子都算占了。
                let shared = self.layers[li].per_seat && self.layers[li].vis == "all";
                for i in 0..self.rows * self.cols {
                    let free = if shared {
                        (0..self.seats).all(|s| self.layers[li].get(s as u8, i).is_none())
                    } else {
                        self.layers[li].get(seat, i).is_none()
                    };
                    if free {
                        return Some(json!({
                            "act": id,
                            "at": [i / self.cols, i % self.cols],
                        }));
                    }
                }
            }
        }
        Some(json!({"act":"pass"}))
    }

    // 视图 ----------------------------------------------------------------

    pub fn view(&self, seat: u8) -> Value {
        let mut grids = Vec::new();
        for l in &self.layers {
            if l.per_seat && l.vis == "all" {
                // 公共盘（五子棋的棋子这类）：所有座位的子合到一张图上，
                // 另外给一份 owners 让界面按座位上色。
                let mut merged: Vec<Option<String>> = vec![None; self.rows * self.cols];
                let mut owners: Vec<i64> = vec![-1; self.rows * self.cols];
                for s in 0..self.seats {
                    for i in 0..self.rows * self.cols {
                        if let Some(t) = l.get(s as u8, i) {
                            merged[i] = Some(t.clone());
                            owners[i] = s as i64;
                        }
                    }
                }
                grids.push(json!({
                    "id": l.id,
                    "label": l.label,
                    "role": l.role,
                    "glyphs": l.glyphs,
                    "cells": merged,
                    "owners": owners,
                }));
            } else if l.per_seat {
                // 只给自己的那一份：对手的舰队连字节都不下发。
                grids.push(json!({
                    "id": l.id,
                    "label": l.label,
                    "role": l.role,
                    "glyphs": l.glyphs,
                    "cells": l.snapshot(seat),
                }));
            } else {
                grids.push(json!({
                    "id": l.id,
                    "label": l.label,
                    "role": l.role,
                    "glyphs": l.glyphs,
                    "cells": l.cells,
                }));
            }
        }
        let fleet: Vec<Value> = self.sec().fleet.iter().map(|s| {
            json!({
                "id": s.id,
                "label": if s.label.is_empty() { s.id.clone() } else { s.label.clone() },
                "len": if s.shape.is_empty() { s.len } else { s.shape.len() as u32 },
                // 形状兵种给客户端一份规范化模板，自己按 rot 转着预览。
                "cells": s.shape,
                "head": s.head,
                "sink": if s.sink.is_empty() { "all" } else { s.sink.as_str() },
                "placed": self.placed.get(seat as usize).map(|m| m.contains_key(&s.id)).unwrap_or(false),
            })
        }).collect();
        // 一局结束就把对手的盘子也摊开：结算要能看清两架飞机各自的摆法。
        if self.stage == Stage::Over {
            for l in &self.layers {
                // 只有"本来就看不见"的图层才需要在结算时摊开；
                // 公共盘（visibility=all）本来双方就看得到，再摊一张就是重复。
                if l.per_seat && l.role == "own" && l.vis != "all" {
                    let foe = (seat + 1) % self.seats as u8;
                    grids.push(json!({
                        "id": format!("foe_{}", l.id),
                        "label": "对手的摆法",
                        "role": "foe",
                        "glyphs": l.glyphs,
                        "cells": l.snapshot(foe),
                    }));
                }
            }
        }
        let others_submitted: Vec<bool> = (0..self.seats)
            .filter(|i| *i as u8 != seat)
            .map(|i| self.submitted[i])
            .collect();
        json!({
            "kind": "board",
            "seat": seat,
            "others_submitted": others_submitted,
            "actions": self.cur().actions,
            "phase": self.phase_id(),
            "phase_label": self.phase_label(),
            "parallel": self.parallel(),
            "turn": self.turn(),
            "my_turn": if self.parallel() {
                !self.submitted(seat) && self.stage == Stage::Playing
            } else {
                self.turn == seat && self.stage == Stage::Playing
            },
            "submitted": self.submitted(seat),
            // 开战之后动过几手：为 0 说明还能退回重摆。
            "acted": self.acted,
            "rows": self.rows,
            "cols": self.cols,
            "style": self.sec().style,
            "grids": grids,
            "fleet": fleet,
            "last": self.last,
            "over": self.outcome.as_ref().map(|o| json!({
                "winner": o.winner,
                "reason": o.reason,
            })),
        })
    }
}

fn pair(v: &[Value]) -> Result<(usize, usize), String> {
    if v.len() < 2 {
        return Err("落点要写 [行,列]".into());
    }
    let r = v[0].as_u64().ok_or("落点格式错")? as usize;
    let c = v[1].as_u64().ok_or("落点格式错")? as usize;
    Ok((r, c))
}

/// 棋盘动作都在引擎认识的范围里吗（大厅里 `playable` 用）。
pub fn board_playable(cfg: &V2Config) -> bool {
    let Some(b) = &cfg.board else { return false };
    b.phases
        .iter()
        .flat_map(|p| p.actions.iter())
        .all(|a| crate::schema_v2::BOARD_ACTIONS.contains(&a.as_str()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn game() -> BoardGame {
        let cfg = crate::fixtures::v2("battleship");
        let mut g = BoardGame::new(cfg, 2, 7);
        g.start().unwrap();
        g
    }

    /// 把一整支舰队摆在左上角：航母 0 行、战列 1 行、巡洋 2 行、潜艇 3 行、驱逐 4 行。
    fn deploy_all(g: &mut BoardGame, seat: u8) {
        for (ship, r, len) in [
            ("carrier", 0u64, 5),
            ("battleship", 1, 4),
            ("cruiser", 2, 3),
            ("submarine", 3, 3),
            ("destroyer", 4, 2),
        ] {
            g.act(
                seat,
                &json!({"act":"deploy","ship":ship,"at":[r,0],"dir":"h"}),
            )
            .unwrap_or_else(|e| panic!("{ship} 放不下: {e}（len={len}）"));
        }
    }

    #[test]
    fn deploy_is_parallel_and_advances_when_both_submit() {
        let mut g = game();
        assert_eq!(g.phase_id(), "deploy");
        assert!(g.parallel());
        deploy_all(&mut g, 0);
        assert_eq!(g.phase_id(), "deploy", "只有一个人交完还不能开战");
        assert!(g.submitted(0));
        // 另一个人不摆：开战阶段还没到
        assert!(g.act(0, &json!({"act":"fire","at":[0,0]})).is_err(), "布阵阶段不能开炮");
        deploy_all(&mut g, 1);
        assert_eq!(g.phase_id(), "fire");
        assert!(!g.parallel());
        assert_eq!(g.turn(), 0, "轮流阶段从座位 0 开始");
    }

    #[test]
    fn ships_cannot_overlap_or_leave_the_board() {
        let mut g = game();
        g.act(0, &json!({"act":"deploy","ship":"carrier","at":[0,0],"dir":"h"}))
            .unwrap();
        // 重叠
        assert!(g
            .act(0, &json!({"act":"deploy","ship":"destroyer","at":[0,3],"dir":"h"}))
            .is_err());
        // 出界
        assert!(g
            .act(0, &json!({"act":"deploy","ship":"carrier","at":[0,7],"dir":"h"}))
            .is_err());
        // 同一艘船再摆一次 = 挪位置：旧格要清空、新格要占上，不能留两份。
        g.act(0, &json!({"act":"deploy","ship":"carrier","at":[5,0],"dir":"h"}))
            .unwrap();
        let view = g.view(0);
        let mine = view["grids"]
            .as_array()
            .unwrap()
            .iter()
            .find(|g| g["id"] == "mine")
            .unwrap();
        let filled = mine["cells"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|c| c.is_string())
            .count();
        assert_eq!(filled, 5, "挪过去以后盘上只该剩新位置的 5 格");
    }

    #[test]
    fn fire_marks_hit_and_miss_without_leaking_positions() {
        let mut g = game();
        deploy_all(&mut g, 0);
        deploy_all(&mut g, 1);

        // 敌方航母在 (0,0)..(0,4)，打 (0,2) 应该命中
        g.act(0, &json!({"act":"fire","at":[0,2]})).unwrap();
        assert_eq!(g.turn(), 1);
        // 打 (9,9) 未中
        g.act(1, &json!({"act":"fire","at":[9,9]})).unwrap();

        let v0 = g.view(0);
        let shots = v0["grids"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["role"] == "target")
            .unwrap();
        assert_eq!(shots["cells"][2], "hit");
        // 座位 0 只看到自己打出去的那一发，看不到对面打哪儿了
        let v1 = g.view(1);
        let shots1 = v1["grids"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["role"] == "target")
            .unwrap();
        assert_eq!(shots1["cells"][2], Value::Null, "对方的海域不能下发给对手");
        assert_eq!(shots1["cells"][99], "miss");

        // 自己打出去的那一发命中，对手的棋盘上这一格变成 hit（他自己看得见被打中）
        let mine1 = v1["grids"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["role"] == "own")
            .unwrap();
        assert_eq!(mine1["cells"][2], "hit");
        // 而自己没挨打的那格还是原来的船
        let mine0 = v0["grids"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["role"] == "own")
            .unwrap();
        assert_eq!(mine0["cells"][2], "ship.carrier");
    }

    #[test]
    fn sinking_everything_ends_the_game() {
        let mut g = game();
        deploy_all(&mut g, 0);
        deploy_all(&mut g, 1);
        // 座位 0 把左上 5×5 全打一遍（盖住 1 号的全部 17 格），座位 1 从右下角往外打空。
        let mut targets = Vec::new();
        for r in 0..5u64 {
            for c in 0..5u64 {
                targets.push((r, c));
            }
        }
        let mut t = 0usize;
        let mut spare = 0usize;
        while g.stage() != Stage::Over && t < targets.len() {
            if g.turn() == 0 {
                let (r, c) = targets[t];
                t += 1;
                g.act(0, &json!({"act":"fire","at":[r,c]}))
                    .unwrap_or_else(|e| panic!("打 ({r},{c}) 被拒: {e}"));
            } else {
                let (r, c) = (9 - spare / 10, 9 - spare % 10);
                spare += 1;
                g.act(1, &json!({"act":"fire","at":[r,c]})).unwrap();
            }
        }
        assert_eq!(g.stage(), Stage::Over, "全歼之后应该结束");
        assert_eq!(g.outcome().map(|o| o.winner), Some(0));
    }

    #[test]
    fn timeout_auto_move_can_play_the_whole_game() {
        let mut g = game();
        for _ in 0..4000 {
            if g.stage() == Stage::Over {
                break;
            }
            let seat = g.turn();
            let Some(act) = g.auto_move() else { break };
            if g.act(seat, &act).is_err() {
                panic!("托管动作被拒：{act}（阶段 {}）", g.phase_id());
            }
        }
        assert_eq!(g.stage(), Stage::Over, "只靠托管也要能打完");
        let o = g.outcome().expect("要有赢家");
        assert!(o.winner < 2);
    }

    // 飞机棋：形状兵种 -----------------------------------------------------

    fn plane_game() -> BoardGame {
        let cfg = crate::fixtures::v2("airplane");
        let mut g = BoardGame::new(cfg, 2, 3);
        g.start().unwrap();
        g
    }

    #[test]
    fn plane_shape_rotates_and_occupies_every_cell() {
        let mut g = plane_game();
        g.act(0, &json!({"act":"deploy","ship":"plane","at":[0,0],"rot":0}))
            .unwrap();
        let view = g.view(0);
        let mine = view["grids"]
            .as_array()
            .unwrap()
            .iter()
            .find(|g| g["id"] == "mine")
            .unwrap();
        let filled = mine["cells"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|c| c.is_string())
            .count();
        assert_eq!(filled, 10, "飞机是 10 格");

        // 同一格再摆一次要被拒（重叠）。
        g.act(0, &json!({"act":"deploy","ship":"plane","at":[0,0],"rot":1}))
            .unwrap_err();
    }

    #[test]
    fn plane_rotated_shape_stays_inside_the_board() {
        let mut g = plane_game();
        // 旋转 1 次后宽 3 高 5，贴右下角会越界。
        assert!(g
            .act(0, &json!({"act":"deploy","ship":"plane","at":[9,9],"rot":1}))
            .is_err());
        // 转 0 次（高 4 宽 5：机翼和机尾中间隔一格）放在 [6,5] 刚好贴底边。
        g.act(1, &json!({"act":"deploy","ship":"plane","at":[6,5],"rot":0}))
            .unwrap();
    }

    #[test]
    fn hitting_the_head_wins_at_once() {
        let mut g = plane_game();
        g.act(0, &json!({"act":"deploy","ship":"plane","at":[0,0],"rot":0}))
            .unwrap();
        g.act(1, &json!({"act":"deploy","ship":"plane","at":[0,0],"rot":0}))
            .unwrap();
        assert_eq!(g.phase_id(), "fire");
        // 先打机翼（非机头）：不算击落，游戏继续。
        g.act(0, &json!({"act":"fire","at":[1,1]})).unwrap();
        assert_ne!(g.stage(), Stage::Over, "打机翼不该直接结束");
        g.act(1, &json!({"act":"fire","at":[9,9]})).unwrap();
        // 座位 0 的机头在 [0,2]；座位 1 也是同样的摆法，先轮到座位 0 打。
        g.act(0, &json!({"act":"fire","at":[0,2]})).unwrap();
        assert_eq!(g.stage(), Stage::Over, "打中机头就该结束");
        assert_eq!(g.outcome().map(|o| o.winner), Some(0));
    }

    #[test]
    fn reset_is_allowed_until_the_first_shot() {
        let mut g = plane_game();
        g.act(0, &json!({"act":"deploy","ship":"plane","at":[0,0],"rot":0}))
            .unwrap();
        // 只有自己摆完：还在布阵期，可以重摆。
        g.reset_deploy(0).unwrap();
        assert_eq!(g.phase_id(), "deploy");
        g.act(0, &json!({"act":"deploy","ship":"plane","at":[0,0],"rot":0}))
            .unwrap();
        g.act(1, &json!({"act":"deploy","ship":"plane","at":[5,0],"rot":0}))
            .unwrap();
        assert_eq!(g.phase_id(), "fire", "两边都摆完就开战");
        // 刚开战、一发没打：还能退回重摆。
        g.reset_deploy(0).unwrap();
        assert_eq!(g.phase_id(), "deploy");
        assert_eq!(g.view(0)["submitted"], json!(false));
        // 重新摆好后再次开战，打出一枪之后就不许重摆了。
        g.act(0, &json!({"act":"deploy","ship":"plane","at":[0,0],"rot":0}))
            .unwrap();
        assert_eq!(g.phase_id(), "fire");
        g.act(0, &json!({"act":"fire","at":[9,9]})).unwrap();
        assert!(g.reset_deploy(0).is_err(), "开打之后不能再重摆");
    }

    #[test]
    fn gomoku_five_in_a_row_wins_and_shared_board_shows_both() {
        let cfg = crate::fixtures::v2("gomoku");
        let mut g = BoardGame::new(cfg, 2, 3);
        g.start().unwrap();
        // 座位 0 摆横五，座位 1 在旁边陪着走，别让它先赢。
        for i in 0..5 {
            g.act(0, &json!({"act":"place","at":[7, i]})).unwrap();
            if i < 4 {
                g.act(1, &json!({"act":"place","at":[0, i]})).unwrap();
            }
        }
        assert_eq!(g.stage(), Stage::Over, "连成五子就结束");
        assert_eq!(g.outcome().map(|o| o.winner), Some(0));
        // 公共盘：两边看到的格子一样，owner 也能对上是哪个座位。
        let v0 = g.view(0);
        let v1 = g.view(1);
        let grid0 = v0["grids"].as_array().unwrap()[0].clone();
        let grid1 = v1["grids"].as_array().unwrap()[0].clone();
        assert_eq!(grid0["cells"], grid1["cells"], "棋子对双方都可见");
        let owners = grid0["owners"].as_array().unwrap();
        assert_eq!(owners[7 * 15 + 2], json!(0), "第 7 行是座位 0 的五连");
        assert_eq!(owners[0 * 15 + 1], json!(1), "第 0 行是座位 1 的子");
    }

    #[test]
    fn black_cannot_make_an_overline_but_white_can() {
        let cfg = crate::fixtures::v2("gomoku");
        let mut g = BoardGame::new(cfg, 2, 3);
        g.start().unwrap();
        // 黑先在 8 行摆两串：0..2 和 4..6，中间空着 (8,3)。
        for c in [0, 1, 2, 4, 5, 6] {
            g.act(0, &json!({"act":"place","at":[8, c]})).unwrap();
            g.act(1, &json!({"act":"place","at":[12, c]})).unwrap();
        }
        // 黑补 (8,3) 会连成 7 子：长连禁手，直接拒。
        let err = g
            .act(0, &json!({"act":"place","at":[8, 3]}))
            .expect_err("黑的长连应当被禁");
        assert!(err.contains("长连"), "错误要说清是禁手：{err}");
        assert_eq!(g.stage(), Stage::Playing, "被拒的一手不能让对局结束");
        // 白方不受限：同样的形状白可以补中间（白不成五连就不算赢）。
        let cfg = crate::fixtures::v2("gomoku");
        let mut g = BoardGame::new(cfg, 2, 3);
        g.start().unwrap();
        // 白在 8 行摆同样的两串，黑随便走别处。
        for c in [0, 1, 2, 4, 5, 6] {
            g.act(0, &json!({"act":"place","at":[0, c]})).unwrap();
            g.act(1, &json!({"act":"place","at":[8, c]})).unwrap();
        }
        g.act(0, &json!({"act":"pass"})).ok();
        assert!(
            g.act(1, &json!({"act":"place","at":[8, 3]})).is_ok(),
            "白方没有长连禁手"
        );
    }

    #[test]
    fn gomoku_cannot_play_on_an_occupied_point() {
        let cfg = crate::fixtures::v2("gomoku");
        let mut g = BoardGame::new(cfg, 2, 3);
        g.start().unwrap();
        g.act(0, &json!({"act":"place","at":[3,3]})).unwrap();
        assert!(g.act(1, &json!({"act":"place","at":[3,3]})).is_err(), "同一格不能再落子");
        // 斜线五连也要算赢。
        let cfg = crate::fixtures::v2("gomoku");
        let mut g = BoardGame::new(cfg, 2, 3);
        g.start().unwrap();
        for i in 0..5 {
            g.act(0, &json!({"act":"place","at":[i, i]})).unwrap();
            if i < 4 {
                g.act(1, &json!({"act":"place","at":[10, i]})).unwrap();
            }
        }
        assert_eq!(g.outcome().map(|o| o.winner), Some(0), "斜五连算赢");
    }

    #[test]
    fn the_cell_you_tap_is_really_the_head() {
        for rot in 0..4 {
            let mut g = plane_game();
            // 座位 1 点 (5,5) 摆飞机，那就是它的机头。
            g.act(1, &json!({"act":"deploy","ship":"plane","head_at":[5,5],"rot":rot}))
                .unwrap();
            let mine = g.view(1)["grids"]
                .as_array()
                .unwrap()
                .iter()
                .find(|x| x["id"] == "mine")
                .unwrap()
                .clone();
            let cell = mine["cells"].as_array().unwrap()[5 * 10 + 5].clone();
            assert!(
                cell.as_str().map(|t| t.starts_with("ship")).unwrap_or(false),
                "rot={rot} 点 (5,5) 应当就是机头，实际是 {cell}"
            );
            g.act(0, &json!({"act":"deploy","ship":"plane","at":[0,0],"rot":0}))
                .unwrap();
            assert_eq!(g.phase_id(), "fire");
            // 座位 0 打 (5,5)：命中机头，当场结束。
            g.act(0, &json!({"act":"fire","at":[5,5]})).unwrap();
            assert_eq!(g.stage(), Stage::Over, "rot={rot} 打机头应当直接结束");
            assert_eq!(g.outcome().map(|o| o.winner), Some(0));
        }
    }

    #[test]
    fn tapping_the_edge_still_places_the_plane_inside() {
        for rot in 0..4 {
            let mut g = plane_game();
            // 贴着四角点机头：整机会被推进棋盘里，不该报「超出棋盘」。
            for (r, c) in [(0, 0), (0, 9), (9, 0), (9, 9)] {
                let mut gg = plane_game();
                gg.act(
                    0,
                    &json!({"act":"deploy","ship":"plane","head_at":[r,c],"rot":rot}),
                )
                .unwrap_or_else(|e| panic!("rot={rot} 点 ({r},{c}) 被拒：{e}"));
            }
            // 中间也照常能放。
            g.act(
                0,
                &json!({"act":"deploy","ship":"plane","head_at":[5,5],"rot":rot}),
            )
            .unwrap();
        }
    }

    #[test]
    fn moving_the_plane_after_deploy_steps_back_without_a_reset() {
        let mut g = plane_game();
        g.act(0, &json!({"act":"deploy","ship":"plane","at":[0,0],"rot":0}))
            .unwrap();
        g.act(1, &json!({"act":"deploy","ship":"plane","at":[5,0],"rot":0}))
            .unwrap();
        assert_eq!(g.phase_id(), "fire");
        // 一发没打时直接挪飞机：服务端自己退回布阵，挪完再开战。
        g.act(0, &json!({"act":"deploy","ship":"plane","at":[2,2],"rot":0}))
            .unwrap();
        assert_eq!(g.phase_id(), "fire", "挪完还要回到开战");
        let mine = g.view(0)["grids"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["id"] == "mine")
            .unwrap()
            .clone();
        assert_eq!(
            mine["cells"].as_array().unwrap().iter().filter(|c| c.is_string()).count(),
            10,
            "只该剩新位置的 10 格"
        );
        // 打过一枪就不许再挪。
        g.act(0, &json!({"act":"fire","at":[0,0]})).unwrap();
        assert!(g
            .act(0, &json!({"act":"deploy","ship":"plane","at":[4,4],"rot":0}))
            .is_err());
    }

    #[test]
    fn airplane_timeout_host_can_play_the_whole_game() {
        let mut g = plane_game();
        for _ in 0..4000 {
            if g.stage() == Stage::Over {
                break;
            }
            let seat = g.turn();
            let Some(act) = g.auto_move() else { break };
            g.act(seat, &act)
                .unwrap_or_else(|e| panic!("托管被拒 {act}: {e}"));
        }
        assert_eq!(g.stage(), Stage::Over, "飞机棋只靠托管也要能打完");
        assert!(g.outcome().expect("要有赢家").winner < 2);
    }
}

