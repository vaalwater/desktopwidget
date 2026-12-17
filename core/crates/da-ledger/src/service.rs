//! 服务层：把「收到一段字节」翻译成「台账上发生了什么」，并回出该发的消息。
//!
//! 这一层不碰网络、不碰 UI。`da-app` / `da-ffi` 只需要：
//!
//! ```text
//! 对端上线  → service.on_peer_online(peer_id)   → 逐条发出去
//! 收到载荷  → service.on_payload(from, bytes)   → 逐条发回去
//! ```
//!
//! 传输怎么走（TCP / AWDL / 离线队列补发）不在这里决定，这样两台设备
//! 的完整交互可以在单元测试里用内存队列跑通。

use crate::model::{digest_rows, states_equal, Choice, Device, Ledger, LedgerState};
use crate::proto::{self, Msg};
use crate::store::{LedgerMeta, LedgerStore};
use std::cell::RefCell;
use std::collections::HashMap;
use std::io;
use std::path::PathBuf;

/// 同一本台账隔多久允许再主动打一次招呼。
///
/// 平时不该有周期性流量：没新东西说就闭嘴。这个心跳只为兜住「对端改了、
/// 而它没有主动告诉我」这种漏网情况——5 分钟一次，代价可以忽略。
const HELLO_REFRESH_SECS: i64 = 300;

/// 台账的「内容指纹」：行内容 + 冲突条数。用来判断这本台账还有没有新话要说。
fn signature(ledger: &Ledger) -> String {
    format!("{}|{}", ledger.state_digest(), ledger.conflicts.len())
}

pub struct LedgerService {
    store: LedgerStore,
    device: Device,
    /// 「台账 × 对端」上次主动打招呼时的内容指纹与时间。这是关掉同步风暴的闸门。
    hello_book: RefCell<HashMap<(String, String), (String, i64)>>,
}

impl LedgerService {
    pub fn new(root: impl Into<PathBuf>, device: Device) -> Self {
        Self {
            store: LedgerStore::new(root),
            device,
            hello_book: RefCell::new(HashMap::new()),
        }
    }

    pub fn store(&self) -> &LedgerStore {
        &self.store
    }

    /// 忘掉「已经跟谁打过招呼」。丢过帧之后要靠这一下重新开口要全量。
    pub fn reset_hellos(&self) {
        self.hello_book.borrow_mut().clear();
    }

    /// 启动时压缩一次墓碑：删了很久的行没必要一直留着占体积。
    ///
    /// 保留期给得很宽（默认 30 天）——墓碑是「这行被删了」的唯一凭据，
    /// 太早清掉，长期离线的设备上线后会把删掉的行当成新行加回来。
    pub fn sweep_tombstones(&self, now: i64, days: i64) {
        let older_than = now - days * 24 * 3600;
        let Ok(metas) = self.store.list() else { return };
        for meta in metas {
            let Ok(mut ledger) = self.store.load(&meta.id) else {
                continue;
            };
            if ledger.sweep_tombstones(older_than) == 0 {
                continue;
            }
            // 内容变了：基线作废，下次同步退全量，别让对端拿旧基线算增量。
            ledger.base = None;
            if let Err(e) = self.store.save(&ledger) {
                log::warn!("压缩墓碑后保存失败（{}）：{e}", meta.id);
            }
        }
    }

    /// 数据根目录。改名后重建服务时要用它。
    pub fn root(&self) -> &std::path::Path {
        self.store.root()
    }

    pub fn device(&self) -> &Device {
        &self.device
    }

    /// 发起方判定：双方同时发现彼此时，设备 id 字典序小的一方发起，避免两会话互撞。
    pub fn should_initiate(&self, peer_id: &str) -> bool {
        self.device.id.as_str() < peer_id
    }

    // ------------------------------------------------------------ 本地操作

    pub fn create(&self, title: &str, now: i64) -> io::Result<Ledger> {
        let ledger = Ledger::new(crate::new_id(), title, now);
        self.store.save(&ledger)?;
        Ok(ledger)
    }

    pub fn list(&self) -> io::Result<Vec<LedgerMeta>> {
        self.store.list()
    }

    pub fn load(&self, id: &str) -> io::Result<Ledger> {
        self.store.load(id)
    }

    pub fn save(&self, ledger: &Ledger) -> io::Result<()> {
        self.store.save(ledger)
    }

    /// 共享给某台已配对设备：落盘 + 发 `Invite`。
    pub fn share(&self, ledger_id: &str, peer: &Device, now: i64) -> io::Result<Vec<Msg>> {
        let mut ledger = self.store.load(ledger_id)?;
        ledger.add_share(&peer.id, &peer.name, now);
        self.store.save(&ledger)?;
        Ok(vec![Msg::Invite {
            v: proto::PROTO_VERSION,
            ledger_id: ledger.id.clone(),
            title: ledger.title.clone(),
            device: self.device.clone(),
            at: now,
        }])
    }

    /// 停止共享：对端解绑但保留副本。
    pub fn unshare(&self, ledger_id: &str, peer_id: &str, now: i64) -> io::Result<Vec<Msg>> {
        let mut ledger = self.store.load(ledger_id)?;
        ledger.revoke_share(peer_id);
        self.store.save(&ledger)?;
        Ok(vec![Msg::Revoke {
            v: proto::PROTO_VERSION,
            ledger_id: ledger.id.clone(),
            device_id: self.device.id.clone(),
            at: now,
        }])
    }

    /// 删除台账：本机进回收站（7 天），对端物理删除。
    pub fn delete(&self, ledger_id: &str, now: i64) -> io::Result<Vec<Msg>> {
        let ledger = self.store.load(ledger_id)?;
        // 一条广播即可：收到 Deleted 的设备按 id 物理删除，没有这本台账就当无事发生。
        let msgs: Vec<Msg> = if ledger.shares().iter().any(|s| !s.revoked) {
            vec![Msg::deleted(&ledger.id, &self.device.id, now)]
        } else {
            Vec::new()
        };
        self.store.move_to_trash(ledger_id, now)?;
        Ok(msgs)
    }

    /// 表头「更多」里的删除，仅当已共享时才需要通知对端；未共享就是纯本地删除。
    pub fn purge_trash(&self, now: i64) -> io::Result<usize> {
        self.store.purge_trash(now)
    }

    /// 处置一条冲突。冲突清零后把结果作为权威版本推给对端。
    pub fn resolve(
        &self,
        ledger_id: &str,
        conflict_id: &str,
        choice: Choice,
        now: i64,
    ) -> io::Result<(Ledger, Vec<Msg>)> {
        let mut ledger = self.store.load(ledger_id)?;
        let ok = ledger.resolve_conflict(conflict_id, choice, now, &self.device);
        self.store.save(&ledger)?;
        let msgs = if ok && ledger.pending_conflicts().is_empty() {
            vec![Msg::authoritative_snapshot(&ledger, now)]
        } else {
            Vec::new()
        };
        Ok((ledger, msgs))
    }

    // ------------------------------------------------------------ 同步

    /// 对端上线：只有「这本台账自上次打招呼后确实变了」才开口。
    ///
    /// 早先每 8 秒对每本共享台账无条件 hello，正常同步完成后仍然每轮吐三条
    /// 消息（Hello → Delta(空) → Ack），用户看到的就是「一直在发、界面一直闪」。
    /// 现在没变化就一条都不发。
    pub fn on_peer_online(&self, peer_id: &str, now: i64) -> io::Result<Vec<Msg>> {
        let mut out = Vec::new();
        let mut book = self.hello_book.borrow_mut();
        for meta in self.store.list()? {
            let ledger = match self.store.load(&meta.id) {
                Ok(l) => l,
                Err(_) => continue,
            };
            if !ledger.is_shared_with(peer_id) {
                continue;
            }
            let sig = signature(&ledger);
            let key = (ledger.id.clone(), peer_id.to_string());
            let due = match book.get(&key) {
                None => true,
                Some((last_sig, at)) => last_sig != &sig || now - *at >= HELLO_REFRESH_SECS,
            };
            if !due {
                continue;
            }
            book.insert(key, (sig, now));
            out.push(Msg::hello(&ledger, &self.device));
        }
        Ok(out)
    }

    /// 手动同步：用户点了「同步」按钮，就不再等「内容变了没」那道闸门。
    ///
    /// 只对**这一本**台账、**这一台**对端报一次版本，并把这次写进 `hello_book`，
    /// 免得自动 tick 紧接着又喊一遍。
    pub fn sync_now(&self, ledger_id: &str, peer_id: &str, now: i64) -> io::Result<Vec<Msg>> {
        let ledger = self.store.load(ledger_id)?;
        if !ledger.is_shared_with(peer_id) {
            return Ok(Vec::new());
        }
        self.hello_book.borrow_mut().insert(
            (ledger.id.clone(), peer_id.to_string()),
            (signature(&ledger), now),
        );
        Ok(vec![Msg::hello(&ledger, &self.device)])
    }

    /// 对端掉线：把它那几行记录清掉，下次上线重新打一次招呼。
    /// 主人看过这本台账了：清掉未读标记。返回是否真的发生了变化。
    pub fn mark_read(&self, ledger_id: &str) -> io::Result<bool> {
        let mut ledger = self.store.load(ledger_id)?;
        if ledger.unread == 0 {
            return Ok(false);
        }
        ledger.unread = 0;
        self.store.save(&ledger)?;
        Ok(true)
    }

    pub fn on_peer_offline(&self, peer_id: &str) {
        self.hello_book
            .borrow_mut()
            .retain(|(_, p), _| p != peer_id);
    }

    /// 台账帧没发出去时，把招呼记录往后挪一点：`hello_book` 本来会压住 300 秒，
    /// 这一压就把「对端在线但连接还没好」的那次版本公告整段吞掉了。
    /// 这里改成 `retry_in` 秒后重新到期，下一轮 tick 会再报一次。
    pub fn defer_hellos(&self, peer_id: &str, retry_in: i64, now: i64) {
        let due_at = now - HELLO_REFRESH_SECS + retry_in.max(1);
        let mut book = self.hello_book.borrow_mut();
        for ((_, p), (_, at)) in book.iter_mut() {
            if p == peer_id {
                *at = due_at;
            }
        }
    }

    /// 记下「这本台账此刻已经和对端对齐」，避免刚同步完又因为内容变化再喊一次。
    fn note_synced(&self, ledger: &Ledger, peer_id: &str, now: i64) {
        self.hello_book.borrow_mut().insert(
            (ledger.id.clone(), peer_id.to_string()),
            (signature(ledger), now),
        );
    }

    /// 本机刚改过：告诉 `hello_book`「这件事我已经说过了」，
    /// 免得 8 秒 tick 紧接着再补一句 Hello，把同一份改动推两遍。
    pub fn mark_pushed(&self, ledger: &Ledger, peer_id: &str, now: i64) {
        self.note_synced(ledger, peer_id, now);
    }

    /// 关系自愈：对端明明认得这本台账，而我们这儿根本没有它的记录。
    ///
    /// 两边的共同所有人是同一份事实的两份拷贝，任何一边丢了（换机、容器被清、
    /// 手滑改过文件）就会变成「我改的它收不到、它改的我收不到」，而且两边都不会
    /// 报错——用户看到的就是「同步坏了」。所以对端一开口，就把关系补回来。
    ///
    /// **被解绑过的（`revoked`）是记名的，绝不自动恢复**：那是用户的决定，
    /// 不是数据丢失。
    /// 只认「确实在共享名单里、且没被解除」的对端。
    ///
    /// 以前这里会自动 `add_share` 把陌生人认回来（怕 share 记录丢了），
    /// 后果是任何配对过的设备发一句 `Hello{clock:0}` 就能把整本台账要走。
    /// 现在缺记录就丢弃并留一行日志：共享关系只由用户的动作建立。
    fn ensure_share(&self, ledger_id: &str, ledger: &mut Ledger, from: &Device, _now: i64) -> bool {
        if ledger.is_shared_with(&from.id) {
            return true;
        }
        if ledger.shares().iter().any(|s| s.device_id == from.id) {
            log::info!(
                "台账 {ledger_id} 与 {} 已解除共享，忽略它的同步消息",
                from.name
            );
        } else {
            log::warn!(
                "台账 {ledger_id} 与 {} 没有共享关系，丢弃它发来的内容",
                from.name
            );
        }
        false
    }

    /// 收到一段载荷，处理后返回要回发的消息。
    pub fn on_payload(&self, from: &Device, bytes: &[u8], now: i64) -> io::Result<Vec<Msg>> {
        let Some(msg) = proto::decode(bytes) else {
            return Ok(Vec::new());
        };
        match msg {
            Msg::Hello {
                ledger_id,
                clock,
                base_digest,
                ..
            } => self.on_hello(from, &ledger_id, clock, base_digest, now),

            Msg::Delta {
                ledger_id,
                base_digest,
                clock,
                rows,
                want_peer,
                ..
            } => self.on_delta(from, &ledger_id, base_digest, clock, rows, want_peer, now),

            Msg::Snapshot {
                ledger_id,
                title,
                state,
                shares: _,
                deleted,
                authoritative,
                ..
            } => self.on_snapshot(from, &ledger_id, &title, state, deleted, authoritative, now),

            Msg::Ack {
                ledger_id,
                state_digest,
                ..
            } => {
                if let Ok(mut ledger) = self.store.load(&ledger_id) {
                    // 只有共享名单里的人的回执才算数：否则陌生人发个 Ack 就能
                    // 骗着我们把「已同步」「基线」往前推。
                    if !ledger.is_shared_with(&from.id) {
                        return Ok(Vec::new());
                    }
                    if let Some(s) = ledger
                        .shares
                        .iter_mut()
                        .find(|s| s.device_id == from.id)
                    {
                        s.last_sync_at = Some(now);
                    }
                    ledger.last_sync_at = Some(now);
                    // 对端合并后和我们一模一样，这一版才成为下次的共同基线。
                    // 对不齐就不动基线——宁可下次多发一点，也不能凭空宣布同步成功。
                    let aligned = !state_digest.is_empty() && state_digest == ledger.state_digest();
                    if aligned {
                        ledger.base = Some(ledger.state());
                        self.store.save(&ledger)?;
                        drop(ledger);
                        let fresh = self.store.load(&ledger_id)?;
                        self.note_synced(&fresh, &from.id, now);
                        return Ok(Vec::new());
                    }
                    self.store.save(&ledger)?;
                    // 对端合并完和我们不一样，说明我们手上的是残缺的旧版本
                    // （典型场景：本机基线丢了）。别猜，直接要一份完整的回来合并。
                    // 但本机还有待处置的冲突时不许拉：两边各留各的版本，本来就不会
                    // 一致，硬拉只会变成两台机器互相要快照的死循环。
                    if ledger.pending_conflicts().is_empty() {
                        return Ok(vec![Msg::hello_from_zero(&self.device, &ledger_id)]);
                    }
                }
                Ok(Vec::new())
            }

            Msg::Invite {
                ledger_id, title, ..
            } => {
                // 对端邀请共享：本机先挂上关系，再报一次版本去要内容。
                let mut ledger = match self.store.load(&ledger_id) {
                    Ok(l) => l,
                    Err(_) => Ledger::new(ledger_id.clone(), title, now),
                };
                // 解绑过的关系不因为收到邀请就复活：想重新共享得由本机用户自己点。
                if !ledger.add_share_incoming(&from.id, &from.name, now) {
                    log::warn!(
                        "忽略一条邀请：ledger={} from={}（本机已解除共享）",
                        ledger.id,
                        from.id
                    );
                    return Ok(Vec::new());
                }
                self.store.save(&ledger)?;
                Ok(vec![
                    Msg::Accept {
                        v: proto::PROTO_VERSION,
                        ledger_id: ledger.id.clone(),
                        device: self.device.clone(),
                        at: now,
                    },
                    Msg::hello(&ledger, &self.device),
                ])
            }

            Msg::Accept { ledger_id, .. } => {
                let mut ledger = match self.store.load(&ledger_id) {
                    Ok(l) => l,
                    Err(_) => return Ok(Vec::new()),
                };
                if !ledger.add_share_incoming(&from.id, &from.name, now) {
                    log::warn!(
                        "忽略一条确认：ledger={} from={}（本机已解除共享）",
                        ledger.id,
                        from.id
                    );
                    return Ok(Vec::new());
                }
                self.store.save(&ledger)?;
                Ok(vec![Msg::snapshot(&ledger, now)])
            }

            Msg::Revoke { ledger_id, .. } => {
                if let Ok(mut ledger) = self.store.load(&ledger_id) {
                    ledger.apply_remote_revoke(&from.id);
                    self.store.save(&ledger)?;
                }
                Ok(Vec::new())
            }

            Msg::Deleted { ledger_id, .. } => {
                // 物理删除、不留副本，是唯一一条「没得救」的消息：
                // 必须先确认发信人确实还在这本台账的共享名单里，否则不认。
                let shared = self
                    .store
                    .load(&ledger_id)
                    .map(|l| l.is_shared_with(&from.id))
                    .unwrap_or(false);
                if !shared {
                    log::warn!(
                        "丢弃一条物理删除请求：ledger={ledger_id} by={}（没有共享关系）",
                        from.id
                    );
                    return Ok(Vec::new());
                }
                log::warn!("台账被对端物理删除: ledger={ledger_id} by={} at={now}", from.id);
                self.store.delete_hard(&ledger_id)?;
                Ok(Vec::new())
            }
        }
    }

    fn on_hello(
        &self,
        from: &Device,
        ledger_id: &str,
        clock: u64,
        peer_base_digest: String,
        now: i64,
    ) -> io::Result<Vec<Msg>> {
        let mut ledger = match self.store.load(ledger_id) {
            Ok(l) => l,
            Err(_) => {
                // 本机没有这本台账：报 clock 0 去要一份完整快照。
                return Ok(vec![Msg::Hello {
                    v: proto::PROTO_VERSION,
                    ledger_id: ledger_id.to_string(),
                    device_id: self.device.id.clone(),
                    device_name: self.device.name.clone(),
                    clock: 0,
                    base_digest: String::new(),
                }]);
            }
        };
        if !self.ensure_share(ledger_id, &mut ledger, from, now) {
            // 关系已解除，不再交换任何内容。
            return Ok(Vec::new());
        }
        if clock == 0 {
            // 对端没有这本台账（或要求全量）：整份推过去。
            return Ok(vec![Msg::snapshot(&ledger, now)]);
        }
        // 能对得上共同基线就只发变过的行，否则退回整份。
        let same_base = !peer_base_digest.is_empty()
            && ledger.base_digest().as_deref() == Some(peer_base_digest.as_str());
        if !same_base {
            // 基线对不上（对端没基线，或两边同步到的不是同一份）：给整份。
            return Ok(vec![Msg::snapshot(&ledger, now)]);
        }
        if let Some(rows) = ledger.delta_since() {
            // 本机没改动时也照发一条空增量并要对方回一条：hello 只是打个招呼，
            // 单方面的改动必须由这条 Delta 捎过去，否则「我没动、你动过」这一轮白跑。
            return Ok(vec![Msg::delta(&ledger, peer_base_digest, rows, true, now)]);
        }
        Ok(vec![Msg::snapshot(&ledger, now)])
    }

    /// 收到行级增量：基线对得上就三路合并，对不上就回 `Hello(clock=0)` 要全量。
    fn on_delta(
        &self,
        from: &Device,
        ledger_id: &str,
        base_digest: String,
        clock: u64,
        rows: Vec<crate::model::RowState>,
        want_peer: bool,
        now: i64,
    ) -> io::Result<Vec<Msg>> {
        let mut ledger = match self.store.load(ledger_id) {
            Ok(l) => l,
            Err(_) => return Ok(vec![Msg::hello_from_zero(&self.device, ledger_id)]),
        };
        if !self.ensure_share(ledger_id, &mut ledger, from, now) {
            return Ok(Vec::new());
        }
        if ledger.base_digest().as_deref() != Some(base_digest.as_str()) {
            // 基线错位（本地基线丢了或从没同步过）：别拿增量猜，要整份。
            return Ok(vec![Msg::hello_from_zero(&self.device, ledger_id)]);
        }
        // 先切出自己的增量再合并：merge_remote 会推进基线，之后再切就空了。
        let mine = ledger.delta_since().filter(|r| !r.is_empty());
        let base = ledger.base.clone().unwrap_or_default();
        let mut theirs = base;
        for r in rows {
            match theirs.rows.iter_mut().find(|x| x.id == r.id) {
                Some(slot) => *slot = r,
                None => theirs.rows.push(r),
            }
        }
        theirs.clock = clock;
        theirs.sort();

        let i_had_nothing = mine.is_none();
        let before = ledger.state_digest();
        ledger.merge_remote(&theirs, now);
        // 对端真的改动了内容：记一笔「主还没看」，界面上出红点/角标。
        if ledger.state_digest() != before {
            ledger.unread = ledger.unread.saturating_add(1);
        }
        self.store.save(&ledger)?;

        // 我没改过而对方把改动全给我了：这一版双方一致，记下来别再多喊一句。
        if i_had_nothing {
            self.note_synced(&ledger, &from.id, now);
        }

        // 对端要我的增量：把合并前切好的改动回过去，这一轮就收口了。
        if want_peer {
            if let Some(mine) = mine {
                let base = base_digest.clone();
                return Ok(vec![Msg::delta(&ledger, base, mine, false, now)]);
            }
        }
        // 增量合并完只回 Ack：对端本来就是从它自己的状态出发切出来的增量，
        // 它手上已经是合并后的样子，再回一份快照纯属自己给自己发大水。
        // 冲突留在本机等用户处置，不影响对端。
        Ok(vec![Msg::Ack {
            v: proto::PROTO_VERSION,
            ledger_id: ledger.id.clone(),
            device_id: self.device.id.clone(),
            clock: ledger.clock,
            at: now,
            state_digest: ledger.state_digest(),
        }])
    }

    fn on_snapshot(
        &self,
        from: &Device,
        ledger_id: &str,
        title: &str,
        state: LedgerState,
        deleted: bool,
        authoritative: bool,
        now: i64,
    ) -> io::Result<Vec<Msg>> {
        if deleted {
            // 同 `Msg::Deleted`：没有共享关系的人不能删本机的东西。
            let shared = self
                .store
                .load(ledger_id)
                .map(|l| l.is_shared_with(&from.id))
                .unwrap_or(false);
            if !shared {
                log::warn!(
                    "丢弃一条物理删除快照：ledger={ledger_id} by={}（没有共享关系）",
                    from.id
                );
                return Ok(Vec::new());
            }
            self.store.delete_hard(ledger_id)?;
            return Ok(Vec::new());
        }
        let mut ledger = match self.store.load(ledger_id) {
            Ok(l) => l,
            Err(_) => {
                // 第一次收到：整份收养，基线即对端状态。
                let mut l = Ledger::adopt(ledger_id, title, state.clone(), now);
                l.add_share(&from.id, &from.name, now);
                l.last_sync_at = Some(now);
                self.store.save(&l)?;
                return Ok(vec![Msg::Ack {
                    v: proto::PROTO_VERSION,
                    ledger_id: l.id.clone(),
                    device_id: self.device.id.clone(),
                    clock: l.clock,
                    at: now,
                    state_digest: l.state_digest(),
                }]);
            }
        };
        if !self.ensure_share(ledger_id, &mut ledger, from, now) {
            return Ok(Vec::new());
        }
        if authoritative {
            // 对端已经替双方决定过了：照单全收，本地未决冲突一并作废。
            let mut adopted = Ledger::adopt(&ledger.id, title, state.clone(), now);
            adopted.shares = ledger.shares.clone();
            for s in adopted.shares.iter_mut() {
                if s.device_id == from.id {
                    s.last_sync_at = Some(now);
                }
            }
            self.store.save(&adopted)?;
            return Ok(vec![Msg::Ack {
                v: proto::PROTO_VERSION,
                ledger_id: adopted.id.clone(),
                device_id: self.device.id.clone(),
                clock: adopted.clock,
                at: now,
                state_digest: adopted.state_digest(),
            }]);
        }
        let never_synced = ledger.base.is_none();
        let before = ledger.state();
        let digest_before = digest_rows(&before.rows);
        ledger.merge_remote(&state, now);
        if digest_rows(&ledger.state().rows) != digest_before {
            ledger.unread = ledger.unread.saturating_add(1);
        }
        self.store.save(&ledger)?;
        // 合并完跟对端一模一样：对端手上就是这份，别再重复打招呼。
        if states_equal(&ledger.state(), &state) {
            self.note_synced(&ledger, &from.id, now);
        }
        // 从没同步过：对端手上可能是空台账，必须把本机内容整份给它。
        if never_synced {
            return Ok(vec![Msg::snapshot(&ledger, now)]);
        }
        // 收口条件有两个，缺一个就会两台设备互推 Snapshot 直到超时：
        //   · 合并后已经和对端一致；
        //   · 合并没改动本机行（只是记下了冲突），没有新东西可推。
        if states_equal(&ledger.state(), &state) || states_equal(&ledger.state(), &before) {
            return Ok(vec![Msg::Ack {
                v: proto::PROTO_VERSION,
                ledger_id: ledger.id.clone(),
                device_id: self.device.id.clone(),
                clock: ledger.clock,
                at: now,
                state_digest: ledger.state_digest(),
            }]);
        }
        Ok(vec![Msg::snapshot(&ledger, now)])
    }
}
