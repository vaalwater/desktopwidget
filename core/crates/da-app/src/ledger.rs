//! 共享台账的门面（`Core` 的一部分）。
//!
//! 壳子只跟这一层打交道：拿一份 JSON 渲染，发一个动作回去。台账的所有规则
//! ——行 id、墓碑、三路合并、冲突、回收站、增量同步——都在 `da-ledger` 里。
//!
//! 两个刻意的取舍：
//!
//! 1. **台账不进消息列表**。同步帧走 `PayloadKind::Ledger`，`da-net` 只把它
//!    扔进收件箱，由这里的 `ledger_tick` 取走，不弹「收到消息」。
//! 2. **同步是事件不是常态**。只有壳子说「台账页在前台」时才会 `tick`，
//!    没有后台轮询、没有常驻连接。

use da_ledger::{Choice, Device, Ledger, LedgerMeta, LedgerService, Msg};
use serde_json::{json, Value};

use crate::Core;

/// 台账 JSON 里的时间戳一律用它，避免两套壳各算各的。
fn now_unix() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

impl Core {
    /// 台账数据放哪儿。默认是 `Application Support/ledgers`；测试用它换到临时目录。
    pub fn set_ledger_root(&mut self, root: std::path::PathBuf) {
        let device = self.ledger_device();
        self.ledger = Some(LedgerService::new(root, device));
    }

    /// 设备名变了：台账服务里冻着的那份也要换掉，否则新写的行还挂旧名字。
    pub(crate) fn refresh_ledger_device(&mut self) {
        let Some(root) = self.ledger.as_ref().map(|s| s.root().to_path_buf()) else {
            return;
        };
        let device = self.ledger_device();
        self.ledger = Some(LedgerService::new(root, device));
    }

    fn ledger_device(&self) -> Device {
        Device::new(
            &self.transfer_device_id_hex(),
            self.transfer_name.as_deref().unwrap_or("本机"),
        )
    }

    /// 惰性建台账服务：没打开过台账页就不碰一次文件系统。
    fn ledger_svc(&mut self) -> &LedgerService {
        if self.ledger.is_none() {
            let device = self.ledger_device();
            let svc = LedgerService::new(crate::app_support_dir().join("ledgers"), device);
            // 开一次台账就压缩一次墓碑（30 天前的），别让删掉的行无限攒着。
            svc.sweep_tombstones(now_unix(), 30);
            self.ledger = Some(svc);
        }
        self.ledger.as_ref().expect("just created")
    }

    fn transfer_device_id_hex(&self) -> String {
        match self.transfer_device_id {
            Some(id) => da_net::hex(&id),
            None => "00000000000000000000000000000000".to_string(),
        }
    }

    // ---------------------------------------------------------------- 读

    /// 台账列表（含回收站计数）。`now` 用于算「已同步 · 多久前」。
    pub fn ledger_list_json(&mut self) -> String {
        let now = now_unix();
        let svc = self.ledger_svc();
        let mut items = Vec::new();
        match svc.list() {
            Ok(list) => {
                for m in list {
                    items.push(meta_json(&m, now));
                }
            }
            Err(e) => return err_json(&e.to_string()),
        }
        let trash = svc.store().trash_entries().unwrap_or_default();
        json!({
            "ok": true,
            "now": now,
            "items": items,
            "trash": trash.iter().map(|m| meta_json(m, now)).collect::<Vec<_>>(),
        })
        .to_string()
    }

    /// 一本台账的完整视图：行、冲突、共享人、状态文案。
    pub fn ledger_detail_json(&mut self, ledger_id: &str) -> String {
        let now = now_unix();
        let online = self.online_peer_ids();
        let me = self.ledger_device();
        let svc = self.ledger_svc();
        match svc.load(ledger_id) {
            Ok(mut l) => {
                let _ = svc.purge_trash(now);
                // 人已经站在这一页了：红点该消失，顺手把内存里的计数也清掉，
                // 免得这次渲染又带着未读把红点点亮。
                if l.unread != 0 {
                    l.unread = 0;
                    let _ = svc.save(&l);
                }
                ledger_json(&l, now, &online, &me)
            }
            Err(e) => err_json(&e.to_string()),
        }
    }

    /// 此刻在线的设备 id。台账要显示「共同所有人在不在旁边」。
    fn online_peer_ids(&self) -> std::collections::HashSet<String> {
        match self.transfer.as_ref() {
            Some(svc) => svc
                .snapshot()
                .peers
                .iter()
                .filter(|p| p.status != da_types::PeerStatus::Offline)
                .map(|p| p.id.clone())
                .collect(),
            None => std::collections::HashSet::new(),
        }
    }

    /// 手动同步这一本：只找此刻在线的共同所有人，报一次版本。
    ///
    /// 自动同步是「双方都在前台且有空时」自己发生；这个入口是「我现在就想对一下」，
    /// 所以不再看 `should_initiate`，也不管上次打招呼是几秒前。
    pub fn ledger_sync_now(&mut self, ledger_id: &str) -> String {
        let now = now_unix();
        let online = self.online_peer_ids();
        let mut queued: Vec<(String, Vec<Msg>)> = Vec::new();
        {
            let svc = self.ledger_svc();
            let peers: Vec<String> = match svc.load(ledger_id) {
                Ok(l) => l
                    .shares
                    .iter()
                    .filter(|s| !s.revoked)
                    .map(|s| s.device_id.clone())
                    .filter(|id| online.contains(id))
                    .collect(),
                Err(e) => return err_json(&e.to_string()),
            };
            for pid in peers {
                if let Ok(msgs) = svc.sync_now(ledger_id, &pid, now) {
                    if !msgs.is_empty() {
                        queued.push((pid, msgs));
                    }
                }
            }
        }
        let n = queued.len();
        for (pid, msgs) in queued {
            self.dispatch_to(&pid, &msgs);
        }
        serde_json::json!({ "ok": n > 0, "peers": n }).to_string()
    }

    /// 分享弹层要的设备列表：**全部连接过的设备**，不管在不在线。
    ///
    /// 在线与否只做灰绿点，不参与筛选——「上次跟谁共享过」才是用户要的信息。
    pub fn ledger_peers_json(&mut self, ledger_id: &str) -> String {
        let shared: Vec<String> = self
            .ledger_svc()
            .load(ledger_id)
            .map(|l| {
                l.shares
                    .iter()
                    .filter(|s| !s.revoked)
                    .map(|s| s.device_id.clone())
                    .collect()
            })
            .unwrap_or_default();
        // 只读现有状态，不为了一张弹层去拉起传输服务。
        let peers = match self.transfer.as_ref() {
            Some(svc) => svc.snapshot().peers,
            None => Vec::new(),
        };
        let items: Vec<Value> = peers
            .iter()
            .map(|p| {
                json!({
                    "id": p.id,
                    "name": p.name,
                    "online": p.status != da_types::PeerStatus::Offline,
                    "platform": p.platform,
                    "shared": shared.iter().any(|s| s == &p.id),
                })
            })
            .collect();
        json!({ "ok": true, "items": items }).to_string()
    }

    // ---------------------------------------------------------------- 写

    pub fn ledger_create(&mut self, title: &str) -> String {
        let now = now_unix();
        let svc = self.ledger_svc();
        match svc.create(title, now).and_then(|l| svc.save(&l)) {
            Ok(()) => self.ledger_list_json(),
            Err(e) => err_json(&e.to_string()),
        }
    }

    pub fn ledger_add_row(&mut self, ledger_id: &str, text: &str) -> String {
        let now = now_unix();
        let online = self.online_peer_ids();
        let me = self.ledger_device();
        let svc = self.ledger_svc();
        let device = svc.device().clone();
        let out = match svc.load(ledger_id) {
            Ok(mut l) => {
                match l.add_row(text, now, &device) {
                    Some(_) => {
                        let _ = svc.save(&l);
                        ledger_json(&l, now, &online, &me)
                    }
                    None => err_json("已经有 500 行了，开一本新台账吧"),
                }
            }
            Err(e) => err_json(&e.to_string()),
        };
        self.push_ledger_delta(ledger_id);
        out
    }

    pub fn ledger_set_row(&mut self, ledger_id: &str, row_id: &str, text: &str) -> String {
        let now = now_unix();
        let online = self.online_peer_ids();
        let me = self.ledger_device();
        let svc = self.ledger_svc();
        let device = svc.device().clone();
        let out = match svc.load(ledger_id) {
            Ok(mut l) => {
                l.set_row_text(row_id, text, now, &device);
                let _ = svc.save(&l);
                ledger_json(&l, now, &online, &me)
            }
            Err(e) => err_json(&e.to_string()),
        };
        self.push_ledger_delta(ledger_id);
        out
    }

    /// `color` 传空串表示取消高亮。
    pub fn ledger_set_row_color(&mut self, ledger_id: &str, row_id: &str, color: &str) -> String {
        let now = now_unix();
        let online = self.online_peer_ids();
        let me = self.ledger_device();
        let svc = self.ledger_svc();
        let device = svc.device().clone();
        let color = if color.trim().is_empty() {
            None
        } else {
            Some(color.trim())
        };
        let out = match svc.load(ledger_id) {
            Ok(mut l) => {
                l.set_row_color(row_id, color, now, &device);
                let _ = svc.save(&l);
                ledger_json(&l, now, &online, &me)
            }
            Err(e) => err_json(&e.to_string()),
        };
        self.push_ledger_delta(ledger_id);
        out
    }

    pub fn ledger_remove_row(&mut self, ledger_id: &str, row_id: &str) -> String {
        let now = now_unix();
        let online = self.online_peer_ids();
        let me = self.ledger_device();
        let svc = self.ledger_svc();
        let device = svc.device().clone();
        let out = match svc.load(ledger_id) {
            Ok(mut l) => {
                l.remove_row(row_id, now, &device);
                let _ = svc.save(&l);
                ledger_json(&l, now, &online, &me)
            }
            Err(e) => err_json(&e.to_string()),
        };
        self.push_ledger_delta(ledger_id);
        out
    }

    pub fn ledger_restore_row(&mut self, ledger_id: &str, row_id: &str) -> String {
        let now = now_unix();
        let online = self.online_peer_ids();
        let me = self.ledger_device();
        let svc = self.ledger_svc();
        let device = svc.device().clone();
        let out = match svc.load(ledger_id) {
            Ok(mut l) => {
                l.restore_row(row_id, now, &device);
                let _ = svc.save(&l);
                ledger_json(&l, now, &online, &me)
            }
            Err(e) => err_json(&e.to_string()),
        };
        self.push_ledger_delta(ledger_id);
        out
    }

    /// 邀请共享。`peer_ids` 是分享弹层里勾中的设备。
    pub fn ledger_share(
        &mut self,
        ledger_id: &str,
        peer_ids: &[String],
        name_of: &dyn Fn(&str) -> String,
    ) -> String {
        let now = now_unix();
        for pid in peer_ids {
            let peer = Device::new(pid.as_str(), name_of(pid.as_str()).as_str());
            let msgs = {
                let svc = self.ledger_svc();
                match svc.share(ledger_id, &peer, now) {
                    Ok(m) => m,
                    Err(e) => return err_json(&e.to_string()),
                }
            };
            self.dispatch_to(pid, &msgs);
            self.send_ledger_invite(ledger_id, pid);
        }
        self.ledger_detail_json(ledger_id)
    }

    /// 共享之后补一条「邀请」消息，走网上邻居的聊天通道。
    ///
    /// 数据关系本身由台账帧建立，这条消息只是给人看的入口：对方在聊天里
    /// 认得 `docklet-ledger://open?id=…`，点一下就能落到那本备忘。
    /// 没配对过（没有口令）就只有数据共享，不发消息。
    fn send_ledger_invite(&mut self, ledger_id: &str, peer_id: &str) {
        let title = {
            let svc = self.ledger_svc();
            match svc.load(ledger_id) {
                Ok(l) => l.title,
                Err(_) => return,
            }
        };
        let me = self.transfer_name.clone().unwrap_or_else(|| "本机".into());
        let text = format!(
            "【备忘邀请】{me} 把备忘「{title}」共享给你，点开就能一起改\n\ndocklet-ledger://open?id={ledger_id}"
        );
        self.send_ledger_text(peer_id, &text);
    }

    /// 借聊天通道给某个设备发一条文本（没有配对口令就静默跳过）。
    fn send_ledger_text(&mut self, peer_id: &str, text: &str) {
        let Some(code) = self.transfer_peer_code(peer_id) else {
            return;
        };
        if code.trim().is_empty() {
            return;
        }
        if let Err(e) = self.transfer_send_text(peer_id, text, &code, None) {
            log::warn!("备忘消息没发出去（{peer_id}）：{e}");
        }
    }

    pub fn ledger_unshare(&mut self, ledger_id: &str, peer_id: &str) -> String {
        let now = now_unix();
        let msgs = {
            let svc = self.ledger_svc();
            match svc.unshare(ledger_id, peer_id, now) {
                Ok(m) => m,
                Err(e) => return err_json(&e.to_string()),
            }
        };
        self.dispatch_to(peer_id, &msgs);
        self.ledger_detail_json(ledger_id)
    }

    /// 删除台账：本机进回收站（7 天），对端**物理删除**。
    ///
    /// 除了数据层的解绑帧，还给每个共同所有人发一条文本：删掉的那本已经从
    /// 对方那里没了，得让人知道是「删了」而不是「同步坏了」，以及去哪找回。
    pub fn ledger_delete(&mut self, ledger_id: &str) -> String {
        let now = now_unix();
        let (msgs, peers, title) = {
            let svc = self.ledger_svc();
            let (peers, title) = match svc.load(ledger_id) {
                Ok(l) => (
                    l.shares.iter().filter(|s| !s.revoked).map(|s| s.device_id.clone()).collect::<Vec<_>>(),
                    l.title.clone(),
                ),
                Err(_) => (Vec::new(), String::new()),
            };
            match svc.delete(ledger_id, now) {
                Ok(m) => (m, peers, title),
                Err(e) => return err_json(&e.to_string()),
            }
        };
        let me = self.transfer_name.clone().unwrap_or_else(|| "本机".into());
        let notice = format!(
            "【备忘已删除】{me} 删掉了备忘「{title}」，7 天内在备忘回收站里还能找回"
        );
        for pid in peers {
            self.dispatch_to(&pid, &msgs);
            self.send_ledger_text(&pid, &notice);
        }
        self.ledger_list_json()
    }

    /// 从回收站捞回来。只在本机有意义：对端早在删除那一刻就物理删了，
    /// 捞回来之后会作为一本「新的、只属于本机」的台账存在（共享关系随文件一起回来）。
    pub fn ledger_restore_ledger(&mut self, ledger_id: &str) -> String {
        let svc = self.ledger_svc();
        if let Err(e) = svc.store().restore(ledger_id) {
            return err_json(&e.to_string());
        }
        // 删除时对端可能已经把关系断了、甚至把这本台账删了；捞回来若还带着
        // 旧的共同所有人，下一次同步就会拿一份「复活」的行去覆盖对端。
        // 所以捞回来一律按本机独有处理，要共享就重新邀请。
        if let Ok(mut l) = svc.load(ledger_id) {
            l.shares.clear();
            l.base = None;
            l.last_sync_at = None;
            l.unread = 0;
            let _ = svc.save(&l);
        }
        self.ledger_list_json()
    }

    /// 本地刚动过这本台账：立刻把增量推给**此刻在线**的共同所有人。
    ///
    /// 以前全靠 8 秒 tick 里那句「我有话了」去打招呼，对端还要再跑一轮
    /// Hello→Delta→Ack，用户删了一行要盯着看几十秒才出现在另一台设备上。
    /// 现在改完就发，收到的一方由传输层的变更事件叫醒，延迟压到亚秒级。
    ///
    /// 没人在线就什么都不做——增量本来就会在下次碰面时补上（`delta_since`）。
    fn push_ledger_delta(&mut self, ledger_id: &str) {
        let now = now_unix();
        let online = self.online_peer_ids();
        if online.is_empty() {
            return;
        }
        let mut queued: Vec<(String, Vec<Msg>)> = Vec::new();
        {
            let svc = self.ledger_svc();
            let Ok(ledger) = svc.load(ledger_id) else {
                return;
            };
            let peers: Vec<String> = ledger
                .shares
                .iter()
                .filter(|s| !s.revoked)
                .map(|s| s.device_id.clone())
                .filter(|p| online.contains(p))
                .collect();
            if peers.is_empty() {
                return;
            }
            let base = ledger.base_digest().unwrap_or_default();
            let rows = ledger.delta_since().filter(|r| !r.is_empty());
            for pid in peers {
                // 没有共同基线就只能给整份：拿增量去撞对端的基线只会被退回。
                let msgs = if base.is_empty() {
                    vec![Msg::snapshot(&ledger, now)]
                } else {
                    match &rows {
                        Some(rows) => vec![Msg::delta(&ledger, base.clone(), rows.clone(), false, now)],
                        None => Vec::new(),
                    }
                };
                if msgs.is_empty() {
                    continue;
                }
                queued.push((pid, msgs));
            }
        }
        let sent: Vec<(String, Vec<Msg>)> = queued;
        for (pid, msgs) in sent {
            let ok = self.dispatch_to(&pid, &msgs);
            log::info!("台账即时推送 ledger={ledger_id} peer={pid} msgs={} ok={ok}", msgs.len());
            if !ok {
                // 发不出去就别记账：下一轮 tick 看到指纹变了还会再喊一次。
                continue;
            }
            // 发成功了才写「已经推过」，免得 tick 立刻补一句 Hello 把对端吵醒。
            let svc = self.ledger_svc();
            if let Ok(ledger) = svc.load(ledger_id) {
                svc.mark_pushed(&ledger, &pid, now);
            }
        }
    }

    /// 处置一条冲突。`choice` = `mine` / `theirs` / `both`。
    pub fn ledger_resolve(&mut self, ledger_id: &str, conflict_id: &str, choice: &str) -> String {
        let now = now_unix();
        let choice = match choice {
            "theirs" => Choice::Theirs,
            "both" => Choice::KeepBoth,
            _ => Choice::Mine,
        };
        let result = {
            let svc = self.ledger_svc();
            match svc.resolve(ledger_id, conflict_id, choice, now) {
                Ok((l, msgs)) => (l, msgs),
                Err(e) => return err_json(&e.to_string()),
            }
        };
        let (ledger, msgs) = result;
        let peers: Vec<String> = ledger
            .shares
            .iter()
            .filter(|s| !s.revoked)
            .map(|s| s.device_id.clone())
            .collect();
        for pid in peers {
            self.dispatch_to(&pid, &msgs);
        }
        let online = self.online_peer_ids();
        let me = self.ledger_device();
        ledger_json(&ledger, now, &online, &me)
    }

    // ---------------------------------------------------------------- 同步

    /// 对一次表：吃掉收件箱、给「有话要说」的对端报一次版本、把回信发出去。
    ///
    /// 返回**内容真的变了**的台账 id 列表，壳子据此才刷新页面——早先这里把
    /// 「打了一声招呼」也当成变动，于是每 8 秒刷一次界面，行看着一直在闪。
    pub fn ledger_tick(&mut self) -> Vec<String> {
        let now = now_unix();
        let mut touched: Vec<String> = Vec::new();

        // 1. 先把收到的帧吃掉。
        let incoming = match self.transfer.as_ref() {
            Some(svc) => svc.drain_ledger_inbox(),
            None => Vec::new(),
        };
        if !incoming.is_empty() {
            let mut replies_all: Vec<(String, Vec<Msg>)> = Vec::new();
            {
                let svc = self.ledger_svc();
                for item in incoming {
                    match svc.on_payload(
                        &Device::new(&item.peer_id, &item.peer_name),
                        item.frame.as_bytes(),
                        now,
                    ) {
                        Ok(replies) => {
                            for m in &replies {
                                touched.push(m.ledger_id().to_string());
                            }
                            replies_all.push((item.peer_id.clone(), replies));
                        }
                        Err(e) => log::warn!("台账帧处理失败：{e}"),
                    }
                }
            }
            self.pending.extend(replies_all);
        }

        // 1.5 收件箱溢出过（壳子拉得慢，队列丢过帧）：增量链已经断了，
        // 把基线全作废、招呼记录清空，这一轮直接找对端要整份。
        let overflowed = self
            .transfer
            .as_ref()
            .map(|svc| svc.take_ledger_overflow())
            .unwrap_or(false);
        if overflowed {
            log::warn!("台账收件箱溢出过：基线作废，本轮退全量");
            if let Ok(metas) = self.ledger_svc().store().list() {
                for meta in metas {
                    let Ok(mut l) = self.ledger_svc().store().load(&meta.id) else {
                        continue;
                    };
                    if l.shares().iter().all(|s| s.revoked) {
                        continue;
                    }
                    l.base = None;
                    let _ = self.ledger_svc().store().save(&l);
                }
            }
            self.ledger_svc().reset_hellos();
            self.ledger_online.clear();
        }

        // 2. 再问一遍：在线且共享的每一台，都该知道我的版本。
        let online: Vec<String> = match self.transfer.as_ref() {
            Some(svc) => svc
                .snapshot()
                .peers
                .iter()
                .filter(|p| p.status != da_types::PeerStatus::Offline)
                .map(|p| p.id.clone())
                .collect(),
            None => Vec::new(),
        };
        // 掉线的把招呼记录作废：下次碰面要重新报一次版本。
        let online_set: std::collections::HashSet<String> = online.iter().cloned().collect();
        let gone: Vec<String> = self.ledger_online.difference(&online_set).cloned().collect();
        if !gone.is_empty() {
            if let Some(svc) = self.ledger.as_ref() {
                for pid in gone {
                    svc.on_peer_offline(&pid);
                }
            }
        }
        for pid in &online {
            let msgs = {
                let svc = self.ledger_svc();
                // 早先约定「设备 id 小的先说」，为的是别两边同时打招呼。但那让
                // 大 id 的那台永远不开口：一旦它手上有一本对方没登记的小账本，
                // 两边谁都不会提这回事，等于永久静默。现在两边都可以打招呼，
                // 靠 `hello_book`（内容指纹 + 5 分钟）挡重复，不会回到刷屏。
                svc.on_peer_online(pid, now).unwrap_or_default()
            };
            if !msgs.is_empty() {
                self.pending.push((pid.clone(), msgs));
            }
        }
        self.ledger_online = online_set;

        let queued = std::mem::take(&mut self.pending);
        for (pid, msgs) in queued {
            if self.dispatch_to(&pid, &msgs) {
                continue;
            }
            // 发送失败：这一轮生成的 Hello 其实没出去，但 hello_book 已经记上了。
            // 不把记录往后挪，对端在线却拿不到版本公告，会静默卡到下一个 5 分钟窗口。
            if let Some(svc) = self.ledger.as_ref() {
                svc.defer_hellos(&pid, 5, now_unix());
            }
        }
        touched.sort();
        touched.dedup();
        touched
    }

    /// 手动喂一帧台账载荷（自测、以及将来做「导出台账」时用）。
    ///
    /// 正常路径是 `ledger_tick` 从传输层收件箱里取；这条口子只是省掉网络。
    /// 返回的是**还该发给对端的帧**（测试里接力用；正常运行时由 `da-net` 送）。
    pub fn ledger_feed(&mut self, peer_id: &str, peer_name: &str, frame: &str) -> Vec<String> {
        let now = now_unix();
        let replies = {
            let svc = self.ledger_svc();
            match svc.on_payload(&Device::new(peer_id, peer_name), frame.as_bytes(), now) {
                Ok(r) => r,
                Err(e) => {
                    log::warn!("台账帧处理失败：{e}");
                    Vec::new()
                }
            }
        };
        if !replies.is_empty() {
            self.dispatch_to(peer_id, &replies);
        }
        replies.iter().map(da_ledger::encode_str).collect()
    }

    /// 手动打一声招呼（`Hello`）：自测和联调时用来触发一次对表。
    pub fn ledger_hello_frame(&mut self, ledger_id: &str, peer_id: &str) -> Option<String> {
        let svc = self.ledger_svc();
        let ledger = svc.load(ledger_id).ok()?;
        if !ledger.is_shared_with(peer_id) {
            return None;
        }
        Some(da_ledger::encode_str(&da_ledger::Msg::hello(&ledger, svc.device())))
    }

    /// 把协议帧交给传输层。离线就排队，对端上来后由 `da-net` 自动补发。
    fn dispatch_to(&mut self, peer_id: &str, msgs: &[Msg]) -> bool {
        if msgs.is_empty() {
            return true;
        }
        if self.transfer.is_none() && self.start_transfer().is_err() {
            return false;
        }
        let Some(svc) = self.transfer.as_ref() else {
            return false;
        };
        // 没对过口令就发不出去——关系都还没建立，硬发只会失败。
        let Some(code) = svc.peer_code(peer_id) else {
            return false;
        };
        let mut all_ok = true;
        for m in msgs {
            let frame = da_ledger::encode_str(m);
            if let Err(e) = svc.send_ledger(peer_id, &frame, &code) {
                log::warn!("台账帧发送失败（{peer_id}）：{e}");
                all_ok = false;
            }
        }
        all_ok
    }
}

fn meta_json(m: &LedgerMeta, now: i64) -> Value {
    json!({
        "id": m.id,
        "title": m.title,
        "rows": m.rows,
        "conflicts": m.conflict_count,
        "shares": m.share_count,
        "sync": da_ledger::freshness_label(m.last_sync_at, now),
        "updated_at": m.updated_at,
        "unread": m.unread,
    })
}

fn ledger_json(
    l: &Ledger,
    now: i64,
    online: &std::collections::HashSet<String>,
    me: &Device,
) -> String {
    // 行里存的是**改这一行时**那台设备报上的名字，历史数据里可能是空或「本机」。
    // 渲染时现算一遍：自己改的就用自己现在的名字，别人改的用共享关系里的名字兜底，
    // 免得「本机」这两个字飘到对端被读成「我改的」。
    let name_of = |id: &str, stored: &str| -> String {
        if id == me.id {
            return me.name.clone();
        }
        if !stored.trim().is_empty() && stored != "本机" {
            return stored.to_string();
        }
        l.shares
            .iter()
            .find(|s| s.device_id == id)
            .map(|s| s.device_name.clone())
            .filter(|n| !n.trim().is_empty())
            .unwrap_or_else(|| stored.to_string())
    };
    let rows: Vec<Value> = l
        .visible_rows()
        .map(|r| {
            json!({
                "id": r.id,
                "seq": r.seq,
                "text": r.content.text,
                "color": r.content.color,
                "updated_at": r.updated_at,
                "updated_by": name_of(&r.updated_by, &r.updated_by_name),
                "last_edit": r.last_edit.as_ref().map(|e| json!({
                    "by": name_of(&e.by, &e.by_name),
                    "at": e.at,
                    "field": e.field,
                    "old": e.old,
                    "new": e.new,
                })),
            })
        })
        .collect();
    let conflicts: Vec<Value> = l
        .pending_conflicts()
        .iter()
        .map(|c| {
            json!({
                "id": c.id,
                "row_id": c.row_id,
                "field": c.field.as_str(),
                "mine": c.mine,
                "theirs": c.theirs,
                "mine_deleted": c.mine_deleted,
                "theirs_deleted": c.theirs_deleted,
                "mine_by": name_of(&c.mine_by, &c.mine_by_name),
                "mine_at": c.mine_at,
                "theirs_by": name_of(&c.theirs_by, &c.theirs_by_name),
                "theirs_at": c.theirs_at,
            })
        })
        .collect();
    let shares: Vec<Value> = l
        .shares
        .iter()
        .filter(|s| !s.revoked)
        .map(|s| {
            json!({
                "id": s.device_id,
                "name": s.device_name,
                "online": online.contains(&s.device_id),
                "sync": da_ledger::freshness_label(s.last_sync_at, now),
            })
        })
        .collect();
    json!({
        "ok": true,
        "now": now,
        "id": l.id,
        "title": l.title,
        "sync": da_ledger::freshness_label(l.last_sync_at, now),
        "conflict_label": da_ledger::conflict_label(l.conflicts.len()),
        "rows": rows,
        "conflicts": conflicts,
        "shares": shares,
    })
    .to_string()
}

fn err_json(msg: &str) -> String {
    json!({ "ok": false, "error": msg }).to_string()
}
