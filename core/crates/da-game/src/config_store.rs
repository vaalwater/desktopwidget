//! 玩法配置的下发、校验、缓存与回滚。
//!
//! 设计取舍：**这一层不自己做 HTTP**。下载交给壳子（iOS 用 `URLSession`，桌面用现有传输层），
//! Rust 只负责"这份字节能不能信、能不能用、用哪一份"，这样手机包里不用塞 TLS 和 HTTP 栈。
//!
//! 目录结构（`root` 由壳子给，iOS 放在 Application Support 下）：
//!
//! ```text
//! root/<id>/<sha256>.json   已安装的配置正文，文件名就是内容哈希
//! root/<id>/current         {"sha256":"…","rev":12,"name":"谁是卧底"}
//! root/<id>/prev            上一份（回滚用）
//! ```
//!
//! 任何一步失败都不动 `current`：宁可继续用旧的，也不要因为拉到半份配置让整间房开不了局。

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::schema_v2::V2Config;

/// 清单格式版本。加字段不升，改语义才升。
pub const MANIFEST_SCHEMA: u16 = 1;

/// 服务端下发的清单（`/configs/index.json`）。
#[derive(Debug, Clone, Deserialize)]
pub struct Manifest {
    pub schema: u16,
    /// 清单修订号，单调递增，壳子拿它判断"要不要重新拉"。
    pub rev: u64,
    #[serde(default)]
    pub items: Vec<ManifestItem>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ManifestItem {
    pub id: String,
    #[serde(default)]
    pub name: String,
    /// 正文的 sha256（小写十六进制）。必须是完整 64 位，不做前缀匹配。
    pub sha256: String,
    /// 相对清单地址的路径，也允许绝对 URL。
    #[serde(default)]
    pub url: String,
    /// 低于这个 ABI 的 App 直接跳过这份，避免老版本拉到读不懂的新格式。
    #[serde(default)]
    pub min_abi: u16,
    /// 远程下掉：拉到也不装，本地已有的也回落到内置版。
    #[serde(default)]
    pub revoked: bool,
    /// 上不上桌。清单说了算——改可见性只要动这一行，不用改正文、不用重算哈希。
    /// 不写就退回正文自己的 `show`。
    #[serde(default)]
    pub show: Option<bool>,
}

impl Manifest {
    pub fn parse(text: &str) -> Result<Self, String> {
        let m: Manifest =
            serde_json::from_str(text).map_err(|e| format!("清单解析失败: {e}"))?;
        if m.schema != MANIFEST_SCHEMA {
            return Err(format!("清单 schema={} 不认识", m.schema));
        }
        for item in &m.items {
            if item.id.is_empty() {
                return Err("清单里有空 id".into());
            }
            if item.sha256.len() != 64 || !item.sha256.chars().all(|c| c.is_ascii_hexdigit()) {
                return Err(format!("{} 的 sha256 不是 64 位十六进制", item.id));
            }
        }
        Ok(m)
    }

    /// 这份清单里当前 App 应该用的条目（跳过 revoked / min_abi 过高）。
    pub fn usable(&self, abi: u16) -> Vec<&ManifestItem> {
        self.items
            .iter()
            .filter(|i| !i.revoked && i.min_abi <= abi)
            .collect()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InstallError {
    /// App 太老，这份配置读不懂。
    AbiTooOld,
    /// 服务端已下掉。
    Revoked,
    /// 内容哈希对不上：传输截断或被改过（不做签名，只防损坏）。
    HashMismatch { want: String, got: String },
    /// JSON 结构或语义校验不过（每条 "路径: 原因"）。
    Invalid(Vec<String>),
    /// 落盘失败。
    Io(String),
}

impl std::fmt::Display for InstallError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::AbiTooOld => write!(f, "App 版本太老，跳过这份配置"),
            Self::Revoked => write!(f, "这份配置已被下架"),
            Self::HashMismatch { want, got } => {
                write!(f, "内容哈希不匹配（期望 {}，实际 {}）", &want[..8.min(want.len())], &got[..8.min(got.len())])
            }
            Self::Invalid(issues) => {
                let head: Vec<&str> = issues.iter().take(3).map(|s| s.as_str()).collect();
                write!(f, "校验不过（{} 条）：{}", issues.len(), head.join("; "))
            }
            Self::Io(e) => write!(f, "写缓存失败: {e}"),
        }
    }
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Pointer {
    sha256: String,
    #[serde(default)]
    rev: u64,
    #[serde(default)]
    name: String,
    /// 装的时候清单怎么说的（没写就看正文）。桌子边看到什么由它决定。
    #[serde(default = "default_true")]
    show: bool,
}

/// 配置缓存。所有方法都是 "失败就保持原状"，没有半装状态。
pub struct ConfigStore {
    root: PathBuf,
    abi: u16,
    /// 正文解析结果。切换玩法时 `list()` 会被连着调几次，108 张牌的 JSON
    /// 每调一次重解析一遍，界面上就是几百毫秒的"点了没反应"。按 id+sha 缓存。
    cache: std::sync::Mutex<std::collections::HashMap<(String, String), V2Config>>,
}

impl ConfigStore {
    pub fn new(root: impl Into<PathBuf>, abi: u16) -> Self {
        Self {
            root: root.into(),
            abi,
            cache: std::sync::Mutex::new(std::collections::HashMap::new()),
        }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn dir(&self, id: &str) -> PathBuf {
        self.root.join(safe_id(id))
    }

    fn body_path(&self, id: &str, sha: &str) -> PathBuf {
        self.dir(id).join(format!("{sha}.json"))
    }

    /// 安装一份配置。成功返回生效的 sha256。
    ///
    /// 顺序很关键：先校验、再落正文、最后才切 `current`，所以任何一步失败都不会影响正在用的那份。
    pub fn install(&self, item: &ManifestItem, bytes: &[u8]) -> Result<String, InstallError> {
        if item.revoked {
            return Err(InstallError::Revoked);
        }
        if item.min_abi > self.abi {
            return Err(InstallError::AbiTooOld);
        }
        let got = sha256_hex(bytes);
        if !got.eq_ignore_ascii_case(&item.sha256) {
            return Err(InstallError::HashMismatch {
                want: item.sha256.clone(),
                got,
            });
        }
        let text = std::str::from_utf8(bytes)
            .map_err(|_| InstallError::Invalid(vec!["$: 不是 UTF-8 文本".to_string()]))?;
        let cfg = V2Config::parse(text).map_err(|issues| {
            InstallError::Invalid(
                issues
                    .into_iter()
                    .map(|i| format!("{}: {}", i.path, i.message))
                    .collect(),
            )
        })?;
        if cfg.id != item.id {
            return Err(InstallError::Invalid(vec![format!(
                "id: 配置里的 id 是 {}，与清单 {} 不一致",
                cfg.id, item.id
            )]));
        }

        let dir = self.dir(&item.id);
        fs::create_dir_all(&dir).map_err(|e| InstallError::Io(e.to_string()))?;

        let body = self.body_path(&item.id, &got);
        write_atomic(&body, bytes).map_err(|e| InstallError::Io(e.to_string()))?;

        let show = item.show.unwrap_or(cfg.show);

        // 同样的内容重复安装：正文不用动，更不要把 current 挤到 prev 去；
        // 但可见性可能被运营改了，那种情况只改指针。
        if self.current_sha(&item.id).as_deref() == Some(got.as_str()) {
            if let Some(cur) = self.read_pointer("current", &item.id) {
                if cur.show != show {
                    let ptr = Pointer {
                        sha256: cur.sha256,
                        rev: cur.rev,
                        name: cur.name,
                        show,
                    };
                    write_json(&dir.join("current"), &ptr)
                        .map_err(|e| InstallError::Io(e.to_string()))?;
                }
            }
            return Ok(got);
        }

        if let Some(cur) = self.read_pointer("current", &item.id) {
            let _ = write_json(&dir.join("prev"), &cur);
        }
        let ptr = Pointer {
            sha256: got.clone(),
            rev: 0,
            name: item.name.clone(),
            show,
        };
        write_json(&dir.join("current"), &ptr).map_err(|e| InstallError::Io(e.to_string()))?;
        Ok(got)
    }

    /// 回滚到上一份。没有上一份返回 false。
    ///
    /// 只退一步：回滚后 `prev` 清掉，连按两次不会在两版之间来回跳。
    pub fn rollback(&self, id: &str) -> Result<bool, InstallError> {
        let dir = self.dir(id);
        let Some(prev) = read_pointer_at(&dir.join("prev")) else {
            return Ok(false);
        };
        if !self.body_path(id, &prev.sha256).exists() {
            return Ok(false);
        }
        write_json(&dir.join("current"), &prev).map_err(|e| InstallError::Io(e.to_string()))?;
        let _ = fs::remove_file(dir.join("prev"));
        Ok(true)
    }

    /// 当前生效的配置：只认缓存，没有就是没有（不再回落到内置样例）。
    pub fn effective(&self, id: &str) -> Option<V2Config> {
        self.cached(id)
    }

    pub fn effective_source(&self, id: &str) -> &'static str {
        if self.cached(id).is_some() {
            "cache"
        } else {
            "none"
        }
    }

    /// 某个 id 现在是不是有可用的配置。
    pub fn has(&self, id: &str) -> bool {
        self.cached(id).is_some()
    }

    /// 只用缓存，不回落。缓存坏了顺手清掉指针，下次直接走内置。
    pub fn cached(&self, id: &str) -> Option<V2Config> {
        let sha = self.current_sha(id)?;
        let key = (id.to_string(), sha.clone());
        if let Ok(c) = self.cache.lock() {
            if let Some(hit) = c.get(&key) {
                return Some(hit.clone());
            }
        }
        let path = self.body_path(id, &sha);
        let text = fs::read_to_string(&path).ok()?;
        match V2Config::parse(&text) {
            Ok(c) if c.id == id => {
                if let Ok(mut cache) = self.cache.lock() {
                    cache.insert(key, c.clone());
                }
                Some(c)
            }
            _ => {
                let _ = fs::remove_file(self.dir(id).join("current"));
                None
            }
        }
    }

    /// 本机已安装的全部玩法（按目录名扫）。运行时只有这些会出现、能选，
    /// 仓库里的样例配置不参与——包里不带玩法内容。
    pub fn list(&self) -> Vec<(String, V2Config)> {
        let Ok(rd) = fs::read_dir(self.root()) else {
            return Vec::new();
        };
        let mut out: Vec<(String, V2Config)> = rd
            .flatten()
            .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
            .filter_map(|e| e.file_name().to_str().map(|s| s.to_string()))
            .filter(|id| {
                // 只列"上桌"的：清单说了算，没说的看正文。
                self.read_pointer("current", id).map(|p| p.show).unwrap_or(false)
            })
            .filter_map(|id| self.cached(&id).map(|c| (id, c)))
            .collect();
        out.sort_by(|a, b| a.0.cmp(&b.0));
        out
    }

    /// 什么时候拉的、拉的是哪一版（界面"关于"里给个交代）。
    pub fn installed(&self, id: &str) -> Option<(String, String)> {
        let p = read_pointer_at(&self.dir(id).join("current"))?;
        Some((p.sha256[..8.min(p.sha256.len())].to_string(), p.name))
    }

    fn current_sha(&self, id: &str) -> Option<String> {
        read_pointer_at(&self.dir(id).join("current")).map(|p| p.sha256)
    }

    fn read_pointer(&self, which: &str, id: &str) -> Option<Pointer> {
        read_pointer_at(&self.dir(id).join(which))
    }

    /// 清理旧正文，只留当前 + 上一份。启动时或安装后调一次。
    pub fn sweep(&self, id: &str) -> usize {
        let dir = self.dir(id);
        let keep: Vec<String> = ["current", "prev"]
            .iter()
            .filter_map(|w| read_pointer_at(&dir.join(w)).map(|p| p.sha256))
            .collect();
        let Ok(entries) = fs::read_dir(&dir) else {
            return 0;
        };
        let mut removed = 0;
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if !name.ends_with(".json") {
                continue;
            }
            let sha = name.trim_end_matches(".json");
            if !keep.iter().any(|k| k == sha) {
                if fs::remove_file(entry.path()).is_ok() {
                    removed += 1;
                }
            }
        }
        removed
    }

    /// 清单里已经没有的 id：把整个缓存目录删掉。返回删掉的 id 个数。
    ///
    /// 清单里还留着的 id（哪怕 revoked）一律不动 —— 下架不等于要清用户本地那份，
    /// 只是不再下载/不再显示。这里只处理"清单里彻底没有了"的情况。
    pub fn prune(&self, keep: &[String]) -> usize {
        let Ok(entries) = fs::read_dir(&self.root) else {
            return 0;
        };
        let wanted: Vec<String> = keep.iter().map(|k| safe_id(k)).collect();
        let mut removed = 0;
        for entry in entries.flatten() {
            if !entry.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            if wanted.iter().any(|w| w == &name) {
                continue;
            }
            if fs::remove_dir_all(entry.path()).is_ok() {
                removed += 1;
            }
        }
        removed
    }
}

fn read_pointer_at(path: &Path) -> Option<Pointer> {
    let text = fs::read_to_string(path).ok()?;
    serde_json::from_str(&text).ok()
}

fn write_json(path: &Path, ptr: &Pointer) -> std::io::Result<()> {
    let text = serde_json::to_vec(ptr).unwrap_or_default();
    write_atomic(path, &text)
}

/// 先写临时文件再 rename：断电/被杀也只会留下半个临时文件，不会写坏 current。
fn write_atomic(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = path.with_extension("tmp");
    {
        let mut f = fs::File::create(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, path)
}

/// id 进目录名之前先洗一遍，防止 `../` 之类跑出缓存目录。
fn safe_id(id: &str) -> String {
    let cleaned: String = id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect();
    if cleaned.is_empty() {
        "_".into()
    } else {
        cleaned
    }
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}
