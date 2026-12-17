//! 共享台账的数据模型。
//!
//! 设计口径见 `docs/共享台账-产品与技术方案.md`，这里只实现三条铁律：
//! 1. 行 id 稳定，禁止用下标当身份；
//! 2. 删行是墓碑，参与合并；
//! 3. 行序按 `seq` 升序，新行追加到末尾，不提供插到中间。
//!
//! 本模块不读系统时钟：所有 `now` 由调用方传入，保证可测。

use serde::{Deserialize, Serialize};
use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};

/// 单行正文上限，与 `da_types::MAX_TEXT_CHARS` 对齐，方便复用同一条通道的校验。
pub const MAX_ROW_TEXT_CHARS: usize = 2000;
/// 行数上限。超过之后只做虚拟化，不做分页。
pub const MAX_ROWS: usize = 5000;

static ID_COUNTER: AtomicU64 = AtomicU64::new(0);

/// 生成 32 位 hex 的 id。
///
/// 不引入 `uuid` 依赖：`RandomState` 每次构造都用新的随机种子，
/// 叠加进程内计数器与纳秒时间，足够避免碰撞，且跨平台不依赖 `/dev/urandom`。
pub fn new_id() -> String {
    fn once(salt: u64) -> u64 {
        let mut h = RandomState::new().build_hasher();
        h.write_u64(salt);
        h.write_u64(ID_COUNTER.fetch_add(1, Ordering::Relaxed));
        h.write_u128(
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0),
        );
        h.finish()
    }
    format!("{:016x}{:016x}", once(0x9e37_79b9_7f4a_7c15), once(1))
}

/// 一台设备的身份。核心不关心它是手机还是桌面。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Device {
    pub id: String,
    pub name: String,
}

impl Device {
    pub fn new(id: impl Into<String>, name: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            name: name.into(),
        }
    }

    /// 未知设备也不能让 UI 出现空名字。
    fn label(&self) -> String {
        if self.name.trim().is_empty() {
            if self.id.trim().is_empty() {
                "未知设备".to_string()
            } else {
                self.id.clone()
            }
        } else {
            self.name.clone()
        }
    }
}

/// 一行的内容。正文是原子文本块，颜色是独立属性。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RowContent {
    #[serde(default)]
    pub text: String,
    /// 高亮色 id（yellow / green / blue / red / purple），`None` = 无高亮。
    #[serde(default)]
    pub color: Option<String>,
}

/// 行头那条「最近一条修改」。只存最新一条，覆盖式，不做历史。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct EditRecord {
    pub by: String,
    pub by_name: String,
    pub at: i64,
    /// `text` / `color` / `delete` / `restore` / `create`
    pub field: String,
    #[serde(default)]
    pub old: Option<String>,
    #[serde(default)]
    pub new: Option<String>,
}

/// 一行台账。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Row {
    pub id: String,
    /// 行序：创建时分配，只增不减，两台设备天然一致。
    #[serde(default)]
    pub seq: u64,
    #[serde(default)]
    pub content: RowContent,
    /// 行级修订号，每改一次 +1。
    #[serde(default)]
    pub rev: u64,
    /// 这行最后一次被改时，台账的 `clock` 是多少。行级增量同步靠它筛。
    #[serde(default)]
    pub changed_clock: u64,
    /// 墓碑：删行不真删，否则「A 删了、B 改过」的行会复活。
    #[serde(default)]
    pub deleted: bool,
    #[serde(default)]
    pub updated_at: i64,
    #[serde(default)]
    pub updated_by: String,
    #[serde(default)]
    pub updated_by_name: String,
    #[serde(default)]
    pub last_edit: Option<EditRecord>,
}

impl Row {
    fn is_blank(&self) -> bool {
        self.content.text.trim().is_empty() && self.content.color.is_none()
    }
}

/// 参与合并的行投影。不带 `last_edit` 等展示字段，避免无意义的差异。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RowState {
    pub id: String,
    #[serde(default)]
    pub seq: u64,
    /// 行级修改时钟，增量同步按它筛「自 base 以来变过的行」。
    #[serde(default)]
    pub changed_clock: u64,
    #[serde(default)]
    pub content: RowContent,
    #[serde(default)]
    pub deleted: bool,
    #[serde(default)]
    pub updated_at: i64,
    #[serde(default)]
    pub updated_by: String,
    #[serde(default)]
    pub updated_by_name: String,
}

/// 一份台账在某一时刻的可合并状态。`base` 存的就是它。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LedgerState {
    #[serde(default)]
    pub clock: u64,
    #[serde(default)]
    pub rows: Vec<RowState>,
}

impl LedgerState {
    pub fn get(&self, id: &str) -> Option<&RowState> {
        self.rows.iter().find(|r| r.id == id)
    }

    pub fn sort(&mut self) {
        self.rows.sort_by(|a, b| a.seq.cmp(&b.seq).then_with(|| a.id.cmp(&b.id)));
    }
}

/// 共享关系。以关系消息里时间戳最新的一条为准。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Share {
    pub device_id: String,
    pub device_name: String,
    pub since: i64,
    #[serde(default)]
    pub last_sync_at: Option<i64>,
    /// 收到过 `ShareRevoke` 之后置 true，本地保留副本但不再同步。
    #[serde(default)]
    pub revoked: bool,
}

/// 冲突的维度。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConflictField {
    Text,
    Color,
    /// 一边删除、另一边改了内容。
    Deleted,
}

impl ConflictField {
    pub fn as_str(self) -> &'static str {
        match self {
            ConflictField::Text => "text",
            ConflictField::Color => "color",
            ConflictField::Deleted => "deleted",
        }
    }
}

/// 一条待处理冲突。UI 把它渲染成「上下两行 + 二选一」。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Conflict {
    /// `row_id:field`
    pub id: String,
    pub row_id: String,
    pub row_seq: u64,
    pub field: ConflictField,
    #[serde(default)]
    pub base: Option<String>,
    #[serde(default)]
    pub mine: Option<String>,
    #[serde(default)]
    pub theirs: Option<String>,
    #[serde(default)]
    pub mine_deleted: bool,
    #[serde(default)]
    pub theirs_deleted: bool,
    pub mine_by: String,
    pub mine_by_name: String,
    pub mine_at: i64,
    pub theirs_by: String,
    pub theirs_by_name: String,
    pub theirs_at: i64,
}

/// 冲突的处置方式。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Choice {
    Mine,
    Theirs,
    /// 拆成相邻两行。`Deleted` 类冲突退化为保留被改的那一条。
    KeepBoth,
}

/// 一次合并的结果。UI 据此决定是静默、轻提示还是标红。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct MergeReport {
    /// 只有一边改过，整体快进。
    pub fast_forward: bool,
    /// 两边都改过但无冲突，被自动合并的行数。
    pub auto_merged: usize,
    /// 新产生的冲突数。
    pub conflict_count: usize,
    pub remote_clock: u64,
}

/// 一本台账。
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Ledger {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub created_at: i64,
    /// 单调修订号，每次提交 +1。判定「谁更新」只看它，不看设备本地时钟。
    #[serde(default)]
    pub clock: u64,
    #[serde(default)]
    pub rows: Vec<Row>,
    #[serde(default)]
    pub shares: Vec<Share>,
    #[serde(default)]
    pub conflicts: Vec<Conflict>,
    /// 上次同步的基线，三路合并的基准。
    #[serde(default)]
    pub base: Option<LedgerState>,
    #[serde(default)]
    pub last_sync_at: Option<i64>,
    /// 仅本机回收站持有。
    #[serde(default)]
    pub deleted_at: Option<i64>,
    /// 对端送来的改动里有几批是主人还没看过的（打开详情即清零）。
    /// 只影响界面上的红点/角标，不参与合并。
    #[serde(default)]
    pub unread: u32,
}

impl Ledger {
    pub fn new(id: impl Into<String>, title: impl Into<String>, now: i64) -> Self {
        Self {
            id: id.into(),
            title: title.into(),
            created_at: now,
            clock: 1,
            rows: Vec::new(),
            shares: Vec::new(),
            conflicts: Vec::new(),
            base: None,
            last_sync_at: None,
            deleted_at: None,
            unread: 0,
        }
    }

    /// 收养一份对端快照：本机第一次拿到这本台账时用，基线直接取对端状态。
    pub fn adopt(id: &str, title: &str, state: LedgerState, now: i64) -> Self {
        let mut ledger = Ledger::new(id, title, now);
        ledger.clock = state.clock.max(1);
        ledger.apply_state(&state);
        ledger.base = Some(state);
        ledger.last_sync_at = Some(now);
        ledger.unread = 0;
        ledger
    }

    // ---------------------------------------------------------------- 行

    /// 追加一行。行序取当前最大 `seq + 1`，两台设备的追加顺序天然不冲突。
    pub fn add_row(&mut self, text: impl Into<String>, now: i64, dev: &Device) -> Option<String> {
        if self.rows.len() >= MAX_ROWS {
            return None;
        }
        let text = text.into();
        if text.chars().count() > MAX_ROW_TEXT_CHARS {
            return None;
        }
        let seq = self.rows.iter().map(|r| r.seq).max().unwrap_or(0) + 1;
        let id = new_id();
        let c = self.next_clock();
        self.rows.push(Row {
            id: id.clone(),
            seq,
            changed_clock: c,
            content: RowContent {
                text: text.clone(),
                color: None,
            },
            rev: 1,
            deleted: false,
            updated_at: now,
            updated_by: dev.id.clone(),
            updated_by_name: dev.label(),
            last_edit: Some(EditRecord {
                by: dev.id.clone(),
                by_name: dev.label(),
                at: now,
                field: "create".into(),
                old: None,
                new: Some(text),
            }),
        });
        Some(id)
    }

    pub fn row(&self, row_id: &str) -> Option<&Row> {
        self.rows.iter().find(|r| r.id == row_id)
    }

    fn row_mut(&mut self, row_id: &str) -> Option<&mut Row> {
        self.rows.iter_mut().find(|r| r.id == row_id)
    }

    pub fn set_row_text(&mut self, row_id: &str, text: &str, now: i64, dev: &Device) -> bool {
        if text.chars().count() > MAX_ROW_TEXT_CHARS {
            return false;
        }
        let (changed, old) = {
            let Some(row) = self.row(row_id) else {
                return false;
            };
            if row.deleted || row.content.text == text {
                return false;
            }
            (true, row.content.text.clone())
        };
        if !changed {
            return false;
        }
        let rec = EditRecord {
            by: dev.id.clone(),
            by_name: dev.label(),
            at: now,
            field: "text".into(),
            old: Some(old),
            new: Some(text.to_string()),
        };
        let name = dev.label();
        let c = self.next_clock();
        if let Some(row) = self.row_mut(row_id) {
            row.content.text = text.to_string();
            row.rev += 1;
            row.changed_clock = c;
            row.updated_at = now;
            row.updated_by = dev.id.clone();
            row.updated_by_name = name;
            row.last_edit = Some(rec);
        }
        // 编辑即视为「用本机这条」，同一行同一属性的待处理冲突当场消解。
        self.clear_conflicts(row_id, ConflictField::Text);
        true
    }

    pub fn set_row_color(
        &mut self,
        row_id: &str,
        color: Option<&str>,
        now: i64,
        dev: &Device,
    ) -> bool {
        let color = color.map(|c| c.to_string());
        let old = {
            let Some(row) = self.row(row_id) else {
                return false;
            };
            if row.deleted || row.content.color == color {
                return false;
            }
            row.content.color.clone()
        };
        let rec = EditRecord {
            by: dev.id.clone(),
            by_name: dev.label(),
            at: now,
            field: "color".into(),
            old: old.clone(),
            new: color.clone(),
        };
        let name = dev.label();
        let c = self.next_clock();
        if let Some(row) = self.row_mut(row_id) {
            row.content.color = color;
            row.rev += 1;
            row.changed_clock = c;
            row.updated_at = now;
            row.updated_by = dev.id.clone();
            row.updated_by_name = name;
            row.last_edit = Some(rec);
        }
        self.clear_conflicts(row_id, ConflictField::Color);
        true
    }

    /// 墓碑删除。不移动 `seq`，位置留着，避免对端行序错位。
    pub fn remove_row(&mut self, row_id: &str, now: i64, dev: &Device) -> bool {
        let old = {
            let Some(row) = self.row(row_id) else {
                return false;
            };
            if row.deleted {
                return false;
            }
            row.content.text.clone()
        };
        let rec = EditRecord {
            by: dev.id.clone(),
            by_name: dev.label(),
            at: now,
            field: "delete".into(),
            old: Some(old),
            new: None,
        };
        let name = dev.label();
        let c = self.next_clock();
        if let Some(row) = self.row_mut(row_id) {
            row.deleted = true;
            row.rev += 1;
            row.changed_clock = c;
            row.updated_at = now;
            row.updated_by = dev.id.clone();
            row.updated_by_name = name;
            row.last_edit = Some(rec);
        }
        // 行都没了，这条行上任何冲突卡（删除 / 文本 / 颜色）都失去意义；
        // 留着的话用户去处置一张旧文本冲突，会把刚删掉的行又「解」回来。
        self.conflicts.retain(|c| c.row_id != row_id);
        true
    }

    pub fn restore_row(&mut self, row_id: &str, now: i64, dev: &Device) -> bool {
        {
            let Some(row) = self.row(row_id) else {
                return false;
            };
            if !row.deleted {
                return false;
            }
        }
        let rec = EditRecord {
            by: dev.id.clone(),
            by_name: dev.label(),
            at: now,
            field: "restore".into(),
            old: None,
            new: None,
        };
        let name = dev.label();
        let c = self.next_clock();
        if let Some(row) = self.row_mut(row_id) {
            row.deleted = false;
            row.rev += 1;
            row.changed_clock = c;
            row.updated_at = now;
            row.updated_by = dev.id.clone();
            row.updated_by_name = name;
            row.last_edit = Some(rec);
        }
        // 撤销删除要把「删 vs 改」那张冲突卡片一起收掉，否则行回来了、卡片还在。
        self.clear_conflicts(row_id, ConflictField::Deleted);
        true
    }

    /// 物理清掉墓碑（回收站/长期使用后的压缩，非同步语义）。
    pub fn sweep_tombstones(&mut self, older_than: i64) -> usize {
        let before = self.rows.len();
        self.rows
            .retain(|r| !(r.deleted && r.updated_at < older_than));
        before - self.rows.len()
    }

    /// UI 用的可见行：墓碑不展示，空行由 UI 自己判断。
    pub fn visible_rows(&self) -> impl Iterator<Item = &Row> {
        self.rows.iter().filter(|r| !r.deleted)
    }

    pub fn truncated(&self) -> bool {
        self.rows.iter().any(|r| r.is_blank())
    }

    fn touch(&mut self) {
        self.clock += 1;
    }

    /// 推进时钟并返回新值：行上记的就是这个数，增量同步按它筛。
    fn next_clock(&mut self) -> u64 {
        self.clock += 1;
        self.clock
    }

    /// 上次同步的共同基线时钟。没有基线（从未同步）返回 `None`。
    pub fn base_clock(&self) -> Option<u64> {
        self.base.as_ref().map(|b| b.clock)
    }

    /// 基线的内容指纹。
    ///
    /// 两台设备各自的 `clock` 编号不会严格对齐（合并会把时钟推到 max+1），
    /// 所以「我们俩上次同步到的是同一份东西」只能按内容判定，不能按编号判定。
    pub fn state_digest(&self) -> String {
        digest_rows(&self.state().rows)
    }

    pub fn base_digest(&self) -> Option<String> {
        self.base.as_ref().map(|b| digest_rows(&b.rows))
    }

    /// 自本机上次同步基线以来变动过的行。
    ///
    /// 返回 `None` 表示不能做增量（没有基线，或有行的时钟是 0 的老数据），
    /// 调用方应当退回整份快照——宁可多传，不可传错。
    pub fn delta_since(&self) -> Option<Vec<RowState>> {
        let base = self.base.as_ref()?;
        if self.rows.iter().any(|r| r.changed_clock == 0) {
            return None;
        }
        let floor = base.rows.iter().map(|r| r.changed_clock).max().unwrap_or(0);
        Some(
            self.state()
                .rows
                .into_iter()
                .filter(|r| r.changed_clock > floor)
                .collect(),
        )
    }

    // ---------------------------------------------------------------- 合并

    pub fn state(&self) -> LedgerState {
        let mut rows: Vec<RowState> = self
            .rows
            .iter()
            .map(|r| RowState {
                id: r.id.clone(),
                seq: r.seq,
                changed_clock: r.changed_clock,
                content: r.content.clone(),
                deleted: r.deleted,
                updated_at: r.updated_at,
                updated_by: r.updated_by.clone(),
                updated_by_name: r.updated_by_name.clone(),
            })
            .collect();
        rows.sort_by(|a, b| a.seq.cmp(&b.seq).then_with(|| a.id.cmp(&b.id)));
        LedgerState {
            clock: self.clock,
            rows,
        }
    }

    fn apply_state(&mut self, state: &LedgerState) {
        // 保留本机已有的展示字段（`last_edit`），只覆盖可合并部分。
        let mut rows = Vec::with_capacity(state.rows.len());
        for rs in &state.rows {
            let mut row = Row {
                id: rs.id.clone(),
                seq: rs.seq,
                changed_clock: if rs.changed_clock == 0 {
                    state.clock
                } else {
                    rs.changed_clock
                },
                content: rs.content.clone(),
                rev: self.row(&rs.id).map(|r| r.rev + 1).unwrap_or(1),
                deleted: rs.deleted,
                updated_at: rs.updated_at,
                updated_by: rs.updated_by.clone(),
                updated_by_name: rs.updated_by_name.clone(),
                last_edit: self.row(&rs.id).and_then(|r| r.last_edit.clone()),
            };
            if let Some(prev) = self.row(&rs.id) {
                if prev.content.text != row.content.text {
                    row.last_edit = Some(EditRecord {
                        by: rs.updated_by.clone(),
                        by_name: rs.updated_by_name.clone(),
                        at: rs.updated_at,
                        field: "text".into(),
                        old: Some(prev.content.text.clone()),
                        new: Some(row.content.text.clone()),
                    });
                }
            }
            rows.push(row);
        }
        rows.sort_by(|a, b| a.seq.cmp(&b.seq).then_with(|| a.id.cmp(&b.id)));
        self.rows = rows;
    }

    /// 与对端状态做三路合并。
    ///
    /// - `base` 为本机保存的上次同步基线；从未同步过就是空状态。
    /// - 合并结果直接写回 `self`，并把 `base` 更新为这次的结果。
    pub fn merge_remote(&mut self, remote: &LedgerState, now: i64) -> MergeReport {
        let base = self.base.clone().unwrap_or_default();
        let mine = self.state();
        let mut report = MergeReport {
            remote_clock: remote.clock,
            ..Default::default()
        };

        if normalized(&mine) == normalized(remote) {
            // 已经一致，只推进时钟与时间戳。
            self.base = Some(mine);
            self.last_sync_at = Some(now);
            self.mark_shared_synced(now);
            return report;
        }
        if normalized(&mine) == normalized(&base) && self.conflicts.is_empty() {
            // 本机没动过：快进。有待处理冲突时不快进，交给用户先决定。
            report.fast_forward = true;
            let mut next = remote.clone();
            next.sort();
            self.apply_state(&next);
            self.clock = next.clock.max(self.clock) + 1;
            self.base = Some(next);
            self.conflicts.clear();
            self.last_sync_at = Some(now);
            self.mark_shared_synced(now);
            return report;
        }
        if self.base.is_some() && normalized(remote) == normalized(&base) {
            // 对端没动过：本机改动保留，基线不能前进——一前进就会在下次同步时
            // 把本机误判成「没改过」而被对端覆盖。
            report.fast_forward = false;
            self.last_sync_at = Some(now);
            self.mark_shared_synced(now);
            return report;
        }

        // 两边都动过：逐行逐属性判。
        let mut ids: Vec<String> = Vec::new();
        for st in base.rows.iter().chain(mine.rows.iter()).chain(remote.rows.iter()) {
            if !ids.contains(&st.id) {
                ids.push(st.id.clone());
            }
        }

        let mut merged: Vec<RowState> = Vec::new();
        let mut conflicts: Vec<Conflict> = Vec::new();

        for id in ids {
            let b = base.get(&id);
            let m = mine.get(&id);
            let t = remote.get(&id);
            let Some(out) = merge_row(&id, b, m, t, &mut conflicts) else {
                continue;
            };
            if m != t && b.is_some() {
                report.auto_merged += 1;
            }
            merged.push(out);
        }

        merged.sort_by(|a, b| a.seq.cmp(&b.seq).then_with(|| a.id.cmp(&b.id)));
        let next = LedgerState {
            clock: mine.clock.max(remote.clock) + 1,
            rows: merged,
        };

        // 合并结果里已经消解的冲突不再保留，新产生的覆盖旧的。
        let kept: Vec<Conflict> = self
            .conflicts
            .iter()
            .filter(|c| !conflicts.iter().any(|n| n.id == c.id))
            .filter(|c| next.get(&c.row_id).is_some())
            .cloned()
            .collect();
        conflicts.extend(kept);
        conflicts.sort_by(|a, b| a.row_seq.cmp(&b.row_seq).then_with(|| a.id.cmp(&b.id)));
        conflicts.dedup_by(|a, b| a.id == b.id);
        report.conflict_count = conflicts.len();

        self.apply_state(&next);
        self.clock = next.clock;
        // 还有待处理冲突时基线不许前进：基线一旦追上，下次同步就会把
        // 未决定的那一侧当成「对端新版本」直接覆盖掉。
        self.base = Some(if conflicts.is_empty() { next } else { base });
        self.conflicts = conflicts;
        self.last_sync_at = Some(now);
        self.mark_shared_synced(now);
        report
    }

    fn mark_shared_synced(&mut self, now: i64) {
        for s in self.shares.iter_mut() {
            if !s.revoked {
                s.last_sync_at = Some(now);
            }
        }
    }

    // ---------------------------------------------------------------- 冲突

    pub fn pending_conflicts(&self) -> &[Conflict] {
        &self.conflicts
    }

    pub fn conflict(&self, id: &str) -> Option<&Conflict> {
        self.conflicts.iter().find(|c| c.id == id)
    }

    /// 处置一条冲突。返回是否成功。
    pub fn resolve_conflict(
        &mut self,
        conflict_id: &str,
        choice: Choice,
        _now: i64,
        _dev: &Device,
    ) -> bool {
        let Some(c) = self.conflict(conflict_id).cloned() else {
            return false;
        };
        let idx = self.rows.iter().position(|r| r.id == c.row_id);
        let Some(idx) = idx else {
            self.conflicts.retain(|x| x.id != conflict_id);
            return false;
        };

        let mut extra_row: Option<Row> = None;
        // 处置过的行必须把自己的时钟往前推：增量同步按 `changed_clock > 基线` 筛行，
        // 不推的话这条处置既传不出去，本地重算增量时也会被当成「没动过」。
        let handled_clock = self.next_clock();

        match c.field {
            ConflictField::Deleted => {
                // 一边删除、一边改过。KeepBoth 退化为「保留被改的那一条」。
                let keep_deleted = match choice {
                    Choice::Mine => c.mine_deleted,
                    Choice::Theirs => c.theirs_deleted,
                    Choice::KeepBoth => c.mine_deleted && c.theirs_deleted,
                };
                let (text, by, by_name, at) = if keep_deleted {
                    (None, c.mine_by.clone(), c.mine_by_name.clone(), c.mine_at)
                } else if c.mine_deleted {
                    (c.theirs.clone(), c.theirs_by.clone(), c.theirs_by_name.clone(), c.theirs_at)
                } else {
                    (c.mine.clone(), c.mine_by.clone(), c.mine_by_name.clone(), c.mine_at)
                };
                let row = &mut self.rows[idx];
                row.deleted = keep_deleted;
                if let Some(t) = text {
                    row.content.text = t;
                }
                row.rev += 1;
                row.changed_clock = handled_clock;
                row.updated_at = at;
                row.updated_by = by;
                row.updated_by_name = by_name;
            }
            ConflictField::Text | ConflictField::Color => {
                let (mine_val, theirs_val) = if c.field == ConflictField::Text {
                    (c.mine.clone(), c.theirs.clone())
                } else {
                    (c.mine.clone(), c.theirs.clone())
                };
                let pick_theirs = matches!(choice, Choice::Theirs);
                let val = if pick_theirs { theirs_val } else { mine_val };
                let (by, by_name, at) = if pick_theirs {
                    (c.theirs_by.clone(), c.theirs_by_name.clone(), c.theirs_at)
                } else {
                    (c.mine_by.clone(), c.mine_by_name.clone(), c.mine_at)
                };
                if matches!(choice, Choice::KeepBoth) {
                    if let Some(other) = c.theirs.clone() {
                        let seq = self.rows.iter().map(|r| r.seq).max().unwrap_or(0) + 1;
                        extra_row = Some(Row {
                            id: new_id(),
                            seq,
                            changed_clock: handled_clock,
                            content: RowContent {
                                text: if c.field == ConflictField::Text {
                                    other
                                } else {
                                    self.rows[idx].content.text.clone()
                                },
                                color: if c.field == ConflictField::Color {
                                    c.theirs.clone()
                                } else {
                                    self.rows[idx].content.color.clone()
                                },
                            },
                            rev: 1,
                            deleted: false,
                            updated_at: c.theirs_at,
                            updated_by: c.theirs_by.clone(),
                            updated_by_name: c.theirs_by_name.clone(),
                            last_edit: Some(EditRecord {
                                by: c.theirs_by.clone(),
                                by_name: c.theirs_by_name.clone(),
                                at: c.theirs_at,
                                field: if c.field == ConflictField::Text {
                                    "text".into()
                                } else {
                                    "color".into()
                                },
                                old: None,
                                new: c.theirs.clone(),
                            }),
                        });
                    }
                }

                let row = &mut self.rows[idx];
                if c.field == ConflictField::Text {
                    if let Some(v) = val {
                        row.content.text = v;
                    }
                } else {
                    row.content.color = val.filter(|v| !v.is_empty());
                }
                // 不碰 `row.deleted`：这条行可能已经被删了（删除和改文本是两件事），
                // 处置旧的文本/颜色冲突不该把它复活。要恢复行请走 restore_row。
                row.rev += 1;
                row.changed_clock = handled_clock;
                row.updated_at = at;
                row.updated_by = by;
                row.updated_by_name = by_name;
            }
        }

        if let Some(r) = extra_row {
            self.rows.push(r);
        }

        self.conflicts.retain(|x| x.id != conflict_id);
        self.rows
            .sort_by(|a, b| a.seq.cmp(&b.seq).then_with(|| a.id.cmp(&b.id)));
        self.touch();
        true
    }

    fn clear_conflicts(&mut self, row_id: &str, field: ConflictField) {
        // 只摘掉冲突标记，基线保持不动：基线只在真正同步之后才推进。
        self.conflicts
            .retain(|c| !(c.row_id == row_id && c.field == field));
    }

    // ---------------------------------------------------------------- 共享

    pub fn shares(&self) -> &[Share] {
        &self.shares
    }

    pub fn is_shared_with(&self, device_id: &str) -> bool {
        self.shares
            .iter()
            .any(|s| s.device_id == device_id && !s.revoked)
    }

    /// 收到对端的 Invite / Accept 时用这个：**已撤销的关系不会被复活**。
    ///
    /// 解绑是用户的决定，墓碑就是拿来挡住「旧帧重放 / 对端重发邀请」的；
    /// 想重新共享，只能由本机用户自己再点一次共享（走 `add_share`）。
    /// 返回 false 表示这条邀请/确认被丢弃。
    pub fn add_share_incoming(&mut self, device_id: &str, device_name: &str, now: i64) -> bool {
        if let Some(s) = self.shares.iter().find(|s| s.device_id == device_id) {
            if s.revoked {
                return false;
            }
        }
        self.add_share(device_id, device_name, now);
        true
    }

    /// 本机用户显式共享：记关系（已撤销的会被重新授权）。
    pub fn add_share(&mut self, device_id: &str, device_name: &str, now: i64) {
        if let Some(s) = self.shares.iter_mut().find(|s| s.device_id == device_id) {
            s.revoked = false;
            s.device_name = device_name.to_string();
            if s.since == 0 {
                s.since = now;
            }
            return;
        }
        self.shares.push(Share {
            device_id: device_id.to_string(),
            device_name: device_name.to_string(),
            since: now,
            last_sync_at: None,
            revoked: false,
        });
    }

    /// 停止共享：对端保留副本，只是解绑。
    pub fn revoke_share(&mut self, device_id: &str) {
        if let Some(s) = self.shares.iter_mut().find(|s| s.device_id == device_id) {
            s.revoked = true;
        }
    }

    /// 收到对端的解绑消息。
    ///
    /// 留一条 `revoked` 的墓碑而不是直接删掉：解绑是用户的决定，得记名，
    /// 否则「关系记录丢了」和「用户解除过」就分不出来，关系自愈会把解绑的人
    /// 又拉回来。
    pub fn apply_remote_revoke(&mut self, device_id: &str) {
        match self.shares.iter_mut().find(|s| s.device_id == device_id) {
            Some(s) => s.revoked = true,
            None => self.shares.push(Share {
                device_id: device_id.to_string(),
                device_name: String::new(),
                since: 0,
                last_sync_at: None,
                revoked: true,
            }),
        }
    }
}

/// 两份状态在「可合并的意义上」是否一致（忽略 clock 与展示字段）。
pub fn states_equal(a: &LedgerState, b: &LedgerState) -> bool {
    normalized(a) == normalized(b)
}

/// 行集合的内容指纹（FNV-1a 64）。
///
/// 只对「谁是谁、内容是什么、删没删」敏感；时钟、修改人、时间戳都不参与，
/// 所以两台设备只要内容一致就必然算出同一个值。
pub fn digest_rows(rows: &[RowState]) -> String {
    let mut parts: Vec<String> = rows
        .iter()
        .map(|r| {
            format!(
                "{}|{}|{}|{}",
                r.id,
                r.deleted as u8,
                r.content.text,
                r.content.color.as_deref().unwrap_or("")
            )
        })
        .collect();
    parts.sort();
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in parts.join("\n").as_bytes() {
        h ^= *b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format!("{:016x}", h)
}

fn normalized(state: &LedgerState) -> Vec<(String, u64, RowContent, bool)> {
    let mut v: Vec<(String, u64, RowContent, bool)> = state
        .rows
        .iter()
        .map(|r| (r.id.clone(), r.seq, r.content.clone(), r.deleted))
        .collect();
    v.sort_by(|a, b| a.1.cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
    v
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Pick {
    Same,
    Mine,
    Theirs,
    Conflict,
}

fn pick_str(base: &str, mine: &str, theirs: &str) -> Pick {
    if mine == theirs {
        Pick::Same
    } else if mine == base {
        Pick::Theirs
    } else if theirs == base {
        Pick::Mine
    } else {
        Pick::Conflict
    }
}

fn pick_opt(base: &Option<String>, mine: &Option<String>, theirs: &Option<String>) -> Pick {
    let b = base.as_deref().unwrap_or("");
    let m = mine.as_deref().unwrap_or("");
    let t = theirs.as_deref().unwrap_or("");
    pick_str(b, m, t)
}

/// 单行合并。`None` 表示这行在结果里不存在（双方都不曾有）。
fn merge_row(
    id: &str,
    base: Option<&RowState>,
    mine: Option<&RowState>,
    theirs: Option<&RowState>,
    conflicts: &mut Vec<Conflict>,
) -> Option<RowState> {
    // base 里没有、只有一边有：那是新增，不是删除。这一条必须在下面的
    // 相等捷径之前，否则 `None == None` 会把本机新增的行当成被对端删掉。
    if base.is_none() && mine.is_some() && theirs.is_none() {
        return mine.cloned();
    }
    if base.is_none() && theirs.is_some() && mine.is_none() {
        return theirs.cloned();
    }
    if mine == theirs {
        return mine.cloned();
    }
    if mine == base {
        return theirs.cloned();
    }
    if theirs == base {
        return mine.cloned();
    }
    // 到了这里：两边都动过，且动得不一样。
    let (m, t) = match (mine, theirs) {
        (Some(m), Some(t)) => (m.clone(), t.clone()),
        // 一行只可能在一侧被真正删掉（墓碑），缺席的一方按「删除」处理。
        (Some(m), None) => return Some(m.clone()),
        (None, Some(t)) => return Some(t.clone()),
        (None, None) => return None,
    };

    let default_state = RowState {
        id: id.to_string(),
        ..Default::default()
    };
    let b = base.cloned().unwrap_or(default_state);

    // 删除 vs 修改
    if m.deleted != t.deleted {
        conflicts.push(Conflict {
            id: format!("{id}:deleted"),
            row_id: id.to_string(),
            row_seq: m.seq.max(t.seq),
            field: ConflictField::Deleted,
            base: Some(b.content.text.clone()),
            mine: Some(m.content.text.clone()),
            theirs: Some(t.content.text.clone()),
            mine_deleted: m.deleted,
            theirs_deleted: t.deleted,
            mine_by: m.updated_by.clone(),
            mine_by_name: m.updated_by_name.clone(),
            mine_at: m.updated_at,
            theirs_by: t.updated_by.clone(),
            theirs_by_name: t.updated_by_name.clone(),
            theirs_at: t.updated_at,
        });
        return Some(if m.deleted { t } else { m });
    }
    if m.deleted && t.deleted {
        return Some(m);
    }

    // 正文与颜色各自独立判断。
    let mut out = m.clone();
    match pick_str(&b.content.text, &m.content.text, &t.content.text) {
        Pick::Theirs => {
            out.content.text = t.content.text.clone();
            out.updated_at = t.updated_at;
            out.updated_by = t.updated_by.clone();
            out.updated_by_name = t.updated_by_name.clone();
        }
        Pick::Conflict => conflicts.push(Conflict {
            id: format!("{id}:text"),
            row_id: id.to_string(),
            row_seq: m.seq.max(t.seq),
            field: ConflictField::Text,
            base: Some(b.content.text.clone()),
            mine: Some(m.content.text.clone()),
            theirs: Some(t.content.text.clone()),
            mine_deleted: false,
            theirs_deleted: false,
            mine_by: m.updated_by.clone(),
            mine_by_name: m.updated_by_name.clone(),
            mine_at: m.updated_at,
            theirs_by: t.updated_by.clone(),
            theirs_by_name: t.updated_by_name.clone(),
            theirs_at: t.updated_at,
        }),
        Pick::Same | Pick::Mine => {}
    }

    match pick_opt(&b.content.color, &m.content.color, &t.content.color) {
        Pick::Theirs => {
            out.content.color = t.content.color.clone();
            // 跟正文分支一个口径：谁改的就记谁、什么时候改的就记什么时候，
            // 否则行头「最近修改」会把改成颜色的人写成上一个改正文的人。
            out.updated_at = t.updated_at;
            out.updated_by = t.updated_by.clone();
            out.updated_by_name = t.updated_by_name.clone();
        }
        Pick::Conflict => conflicts.push(Conflict {
            id: format!("{id}:color"),
            row_id: id.to_string(),
            row_seq: m.seq.max(t.seq),
            field: ConflictField::Color,
            base: b.content.color.clone(),
            mine: m.content.color.clone(),
            theirs: t.content.color.clone(),
            mine_deleted: false,
            theirs_deleted: false,
            mine_by: m.updated_by.clone(),
            mine_by_name: m.updated_by_name.clone(),
            mine_at: m.updated_at,
            theirs_by: t.updated_by.clone(),
            theirs_by_name: t.updated_by_name.clone(),
            theirs_at: t.updated_at,
        }),
        Pick::Same | Pick::Mine => {}
    }

    out.seq = m.seq.max(t.seq);
    Some(out)
}
