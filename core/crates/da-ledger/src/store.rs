//! 本地存储：一本台账一个 JSON，原子写，删除进回收站。
//!
//! 目录约定（放在核心的状态目录下，与 `messages.json` 同级）：
//!
//! ```text
//! ledgers/
//!   <ledger_id>.json        正常台账
//! trash/
//!   <ledger_id>.json        回收站，deleted_at 超过 7 天自动清理
//! ```
//!
//! 不做 index.json：清单由目录扫描得出，少一份需要维护的一致性。

use crate::model::Ledger;
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

/// 回收站保留天数。对端物理删除，只有删除方自己留着这几天的后悔药。
pub const TRASH_RETENTION_DAYS: i64 = 7;
const DAY_SECS: i64 = 86_400;

/// 列表页需要的最小信息。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LedgerMeta {
    pub id: String,
    pub title: String,
    pub rows: usize,
    pub conflict_count: usize,
    pub share_count: usize,
    pub last_sync_at: Option<i64>,
    pub updated_at: i64,
    /// 有没有对端带来、主人还没看的改动。
    pub unread: u32,
}

impl From<&Ledger> for LedgerMeta {
    fn from(l: &Ledger) -> Self {
        Self {
            id: l.id.clone(),
            title: l.title.clone(),
            rows: l.visible_rows().count(),
            conflict_count: l.conflicts.len(),
            share_count: l.shares.iter().filter(|s| !s.revoked).count(),
            last_sync_at: l.last_sync_at,
            updated_at: l.created_at,
            unread: l.unread,
        }
    }
}

pub struct LedgerStore {
    root: PathBuf,
}

impl LedgerStore {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    pub fn root(&self) -> &std::path::Path {
        &self.root
    }

    pub fn ledgers_dir(&self) -> PathBuf {
        self.root.join("ledgers")
    }

    pub fn trash_dir(&self) -> PathBuf {
        self.root.join("trash")
    }

    fn ensure_dirs(&self) -> std::io::Result<()> {
        fs::create_dir_all(self.ledgers_dir())?;
        fs::create_dir_all(self.trash_dir())?;
        Ok(())
    }

    fn path_of(&self, id: &str) -> PathBuf {
        self.ledgers_dir().join(format!("{}.json", sanitize(id)))
    }

    fn trash_path_of(&self, id: &str) -> PathBuf {
        self.trash_dir().join(format!("{}.json", sanitize(id)))
    }

    /// 列出全部台账，最近同步/创建的排在前面。
    pub fn list(&self) -> std::io::Result<Vec<LedgerMeta>> {
        self.ensure_dirs()?;
        let mut out = Vec::new();
        for entry in fs::read_dir(self.ledgers_dir())? {
            let entry = entry?;
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            if let Ok(text) = fs::read_to_string(&path) {
                if let Ok(ledger) = serde_json::from_str::<Ledger>(&text) {
                    out.push(LedgerMeta::from(&ledger));
                }
            }
        }
        out.sort_by(|a, b| {
            b.last_sync_at
                .unwrap_or(0)
                .cmp(&a.last_sync_at.unwrap_or(0))
                .then_with(|| b.updated_at.cmp(&a.updated_at))
        });
        Ok(out)
    }

    pub fn exists(&self, id: &str) -> bool {
        self.path_of(id).exists()
    }

    pub fn load(&self, id: &str) -> std::io::Result<Ledger> {
        let text = fs::read_to_string(self.path_of(id))?;
        serde_json::from_str(&text)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))
    }

    /// 原子写：先写 `.tmp` 再 rename，避免断电留下半份 JSON。
    pub fn save(&self, ledger: &Ledger) -> std::io::Result<()> {
        self.ensure_dirs()?;
        write_atomic(&self.path_of(&ledger.id), ledger)
    }

    /// 删除进回收站（删除方本机）。对端的物理删除走 [`Self::delete_hard`]。
    pub fn move_to_trash(&self, id: &str, now: i64) -> std::io::Result<()> {
        self.ensure_dirs()?;
        let mut ledger = self.load(id)?;
        ledger.deleted_at = Some(now);
        write_atomic(&self.trash_path_of(id), &ledger)?;
        match fs::remove_file(self.path_of(id)) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(e),
        }
    }

    pub fn restore(&self, id: &str) -> std::io::Result<Ledger> {
        self.ensure_dirs()?;
        let text = fs::read_to_string(self.trash_path_of(id))?;
        let mut ledger: Ledger = serde_json::from_str(&text)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        ledger.deleted_at = None;
        write_atomic(&self.path_of(id), &ledger)?;
        let _ = fs::remove_file(self.trash_path_of(id));
        Ok(ledger)
    }

    /// 物理删除，不留副本。用于「对端删除了台账」。
    pub fn delete_hard(&self, id: &str) -> std::io::Result<()> {
        for p in [self.path_of(id), self.trash_path_of(id)] {
            match fs::remove_file(p) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    /// 清理过期回收站，返回清理条数。
    pub fn purge_trash(&self, now: i64) -> std::io::Result<usize> {
        self.purge_trash_after(now, TRASH_RETENTION_DAYS)
    }

    pub fn purge_trash_after(&self, now: i64, days: i64) -> std::io::Result<usize> {
        self.ensure_dirs()?;
        let cutoff = now - days.max(0) * DAY_SECS;
        let mut removed = 0;
        for entry in fs::read_dir(self.trash_dir())? {
            let entry = entry?;
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            let deleted_at = fs::read_to_string(&path)
                .ok()
                .and_then(|t| serde_json::from_str::<Ledger>(&t).ok())
                .and_then(|l| l.deleted_at)
                .unwrap_or(0);
            if deleted_at < cutoff {
                if fs::remove_file(&path).is_ok() {
                    removed += 1;
                }
            }
        }
        Ok(removed)
    }

    pub fn trash_entries(&self) -> std::io::Result<Vec<LedgerMeta>> {
        self.ensure_dirs()?;
        let mut out = Vec::new();
        for entry in fs::read_dir(self.trash_dir())? {
            let path = entry?.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                continue;
            }
            if let Ok(text) = fs::read_to_string(&path) {
                if let Ok(l) = serde_json::from_str::<Ledger>(&text) {
                    out.push(LedgerMeta::from(&l));
                }
            }
        }
        Ok(out)
    }
}

/// id 只允许出现在文件名里：掐掉路径分隔符，防止 `../` 之类的写入。
fn sanitize(id: &str) -> String {
    id.chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect()
}

fn write_atomic(path: &Path, ledger: &Ledger) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension("json.tmp");
    let body = serde_json::to_vec_pretty(ledger)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    {
        let mut f = fs::File::create(&tmp)?;
        f.write_all(&body)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, path)
}
