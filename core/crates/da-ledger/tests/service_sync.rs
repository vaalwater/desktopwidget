//! 两台设备跑完整交互：邀请 → 对表 → 冲突 → 处置 → 删除 / 解绑。
//!
//! 这里用内存队列替代 TCP / AWDL：`on_payload` 只吃字节，所以只要把
//! `encode` 出来的字节在对端 `on_payload` 里喂一遍，就等于跑了一次真实同步。

use da_ledger::*;
use std::path::PathBuf;

fn tmp() -> PathBuf {
    std::env::temp_dir().join(format!("da-ledger-svc-{}", new_id()))
}

struct Rig {
    a: LedgerService,
    b: LedgerService,
    ra: PathBuf,
    rb: PathBuf,
}

impl Rig {
    fn new() -> Self {
        let ra = tmp();
        let rb = tmp();
        Self {
            a: LedgerService::new(&ra, Device::new("dev-a", "我的 iPhone")),
            b: LedgerService::new(&rb, Device::new("dev-b", "老婆的 iPhone")),
            ra,
            rb,
        }
    }

    /// 把消息在两个服务之间来回喂，直到双方都不再产出。
    fn pump(&self, initial: Vec<Msg>, now: i64) -> usize {
        let mut to_b = initial;
        let mut to_a: Vec<Msg> = Vec::new();
        for round in 0..16 {
            let mut produced_a = Vec::new();
            for m in to_b.drain(..) {
                produced_a.extend(
                    self.b
                        .on_payload(self.a.device(), &encode(&m), now)
                        .expect("b 处理失败"),
                );
            }
            let mut produced_b = Vec::new();
            for m in to_a.drain(..) {
                produced_b.extend(
                    self.a
                        .on_payload(self.b.device(), &encode(&m), now)
                        .expect("a 处理失败"),
                );
            }
            if produced_a.is_empty() && produced_b.is_empty() {
                return round;
            }
            to_a = produced_a;
            to_b = produced_b;
        }
        16
    }

    /// 同 `pump`，但把这一轮交换里出现过的所有消息记下来，供断言用。
    fn pump_log(&self, initial: Vec<Msg>, now: i64) -> Vec<Msg> {
        let mut log = Vec::new();
        let mut to_b = initial;
        let mut to_a: Vec<Msg> = Vec::new();
        for _ in 0..16 {
            let mut produced_a = Vec::new();
            for m in to_b.drain(..) {
                log.push(m.clone());
                produced_a.extend(self.b.on_payload(self.a.device(), &encode(&m), now).unwrap());
            }
            let mut produced_b = Vec::new();
            for m in to_a.drain(..) {
                log.push(m.clone());
                produced_b.extend(self.a.on_payload(self.b.device(), &encode(&m), now).unwrap());
            }
            if produced_a.is_empty() && produced_b.is_empty() {
                return log;
            }
            to_a = produced_a;
            to_b = produced_b;
        }
        log
    }

    fn drop_dirs(&self) {
        let _ = std::fs::remove_dir_all(&self.ra);
        let _ = std::fs::remove_dir_all(&self.rb);
    }
}

#[test]
fn invite_then_snapshot_converges() {
    let rig = Rig::new();
    let now = 1_000;
    let mut ledger = rig.a.create("记账", now).unwrap();
    let row = ledger.add_row("早饭 12", now, rig.a.device()).unwrap();
    ledger.add_row("打车 30", now, rig.a.device()).unwrap();
    rig.a.save(&ledger).unwrap();

    let msgs = rig
        .a
        .share(&ledger.id, &Device::new("dev-b", "老婆的 iPhone"), now)
        .unwrap();
    rig.pump(msgs, now + 1);

    let b_ledger = rig.b.load(&ledger.id).expect("B 应该拿到台账");
    assert_eq!(b_ledger.title, "记账");
    let texts: Vec<String> = b_ledger
        .visible_rows()
        .map(|r| r.content.text.clone())
        .collect();
    assert_eq!(texts, vec!["早饭 12".to_string(), "打车 30".to_string()]);
    assert!(b_ledger.is_shared_with("dev-a"));
    assert!(b_ledger.row(&row).is_some());
    rig.drop_dirs();
}

#[test]
fn both_sides_edit_then_resolve_propagates() {
    let rig = Rig::new();
    let now = 2_000;
    let mut ledger = rig.a.create("记账", now).unwrap();
    let row = ledger.add_row("早饭 12", now, rig.a.device()).unwrap();
    rig.a.save(&ledger).unwrap();
    let msgs = rig
        .a
        .share(&ledger.id, &Device::new("dev-b", "老婆的 iPhone"), now)
        .unwrap();
    rig.pump(msgs, now + 1);

    // 两边离线各改同一行。
    let mut a_led = rig.a.load(&ledger.id).unwrap();
    a_led.set_row_text(&row, "早饭 15", now + 10, rig.a.device());
    rig.a.save(&a_led).unwrap();

    let mut b_led = rig.b.load(&ledger.id).unwrap();
    b_led.set_row_text(&row, "早饭 18", now + 11, rig.b.device());
    rig.b.save(&b_led).unwrap();

    // A 先发起对表。
    let online = rig.a.on_peer_online("dev-b", now + 20).unwrap();
    assert!(!online.is_empty());
    let rounds = rig.pump(online, now + 20);
    // 回归：双方互推 Snapshot 会一直跑到超时，一轮对表不允许超过 3 个来回。
    assert!(rounds <= 3, "对表没有收口，跑了 {} 轮", rounds);

    let a_after = rig.a.load(&ledger.id).unwrap();
    assert_eq!(a_after.pending_conflicts().len(), 1);
    let cid = a_after.pending_conflicts()[0].id.clone();

    // A 选「用对端这条」，结果推给 B，B 直接接受。
    let (_l, msgs) = rig.a.resolve(&ledger.id, &cid, Choice::Theirs, now + 30).unwrap();
    assert!(!msgs.is_empty());
    rig.pump(msgs, now + 30);

    let a_final = rig.a.load(&ledger.id).unwrap();
    let b_final = rig.b.load(&ledger.id).unwrap();
    assert!(a_final.pending_conflicts().is_empty());
    assert!(b_final.pending_conflicts().is_empty());
    assert_eq!(a_final.row(&row).unwrap().content.text, "早饭 18");
    assert_eq!(b_final.row(&row).unwrap().content.text, "早饭 18");
    rig.drop_dirs();
}

#[test]
fn disjoint_edits_merge_without_conflict() {
    let rig = Rig::new();
    let now = 3_000;
    let mut ledger = rig.a.create("记账", now).unwrap();
    ledger.add_row("早饭 12", now, rig.a.device());
    rig.a.save(&ledger).unwrap();
    let msgs = rig
        .a
        .share(&ledger.id, &Device::new("dev-b", "老婆的 iPhone"), now)
        .unwrap();
    rig.pump(msgs, now + 1);

    let mut a_led = rig.a.load(&ledger.id).unwrap();
    a_led.add_row("咖啡 20", now + 10, rig.a.device());
    rig.a.save(&a_led).unwrap();

    let mut b_led = rig.b.load(&ledger.id).unwrap();
    b_led.add_row("午饭 35", now + 11, rig.b.device());
    rig.b.save(&b_led).unwrap();

    let online = rig.a.on_peer_online("dev-b", now + 20).unwrap();
    rig.pump(online, now + 20);

    let a_final = rig.a.load(&ledger.id).unwrap();
    let texts: Vec<String> = a_final
        .visible_rows()
        .map(|r| r.content.text.clone())
        .collect();
    assert_eq!(texts.len(), 3, "两边的追加都要在: {:?}", texts);
    assert!(texts.contains(&"咖啡 20".to_string()));
    assert!(texts.contains(&"午饭 35".to_string()));
    assert!(a_final.pending_conflicts().is_empty());
    rig.drop_dirs();
}

#[test]
fn delete_removes_peer_copy() {
    let rig = Rig::new();
    let now = 4_000;
    let mut ledger = rig.a.create("排期", now).unwrap();
    ledger.add_row("周三交", now, rig.a.device());
    rig.a.save(&ledger).unwrap();
    let msgs = rig
        .a
        .share(&ledger.id, &Device::new("dev-b", "老婆的 iPhone"), now)
        .unwrap();
    rig.pump(msgs, now + 1);
    assert!(rig.b.store().exists(&ledger.id));

    let bye = rig.a.delete(&ledger.id, now + 10).unwrap();
    assert_eq!(bye.len(), 1);
    rig.pump(bye, now + 10);

    // 对端物理删除，不留副本；删除方本机进回收站。
    assert!(!rig.b.store().exists(&ledger.id));
    assert!(!rig.a.store().exists(&ledger.id));
    assert_eq!(rig.a.store().trash_entries().unwrap().len(), 1);
    rig.drop_dirs();
}

#[test]
fn revoke_stops_further_sync() {
    let rig = Rig::new();
    let now = 5_000;
    let mut ledger = rig.a.create("记账", now).unwrap();
    ledger.add_row("早饭 12", now, rig.a.device());
    rig.a.save(&ledger).unwrap();
    let msgs = rig
        .a
        .share(&ledger.id, &Device::new("dev-b", "老婆的 iPhone"), now)
        .unwrap();
    rig.pump(msgs, now + 1);

    let msgs = rig.a.unshare(&ledger.id, "dev-b", now + 10).unwrap();
    rig.pump(msgs, now + 10);

    // 双方向都不再有共享关系，也就不会再报版本。
    let a_led = rig.a.load(&ledger.id).unwrap();
    let b_led = rig.b.load(&ledger.id).unwrap();
    assert!(!a_led.is_shared_with("dev-b"));
    assert!(!b_led.is_shared_with("dev-a"));
    // 对端保留副本。
    assert!(rig.b.store().exists(&ledger.id));
    assert!(rig.a.on_peer_online("dev-b", now + 20).unwrap().is_empty());
    rig.drop_dirs();
}

#[test]
fn initiator_is_deterministic() {
    let a = LedgerService::new(tmp(), Device::new("aaa", "A"));
    let b = LedgerService::new(tmp(), Device::new("bbb", "B"));
    assert!(a.should_initiate("bbb"));
    assert!(!b.should_initiate("aaa"));
}

// ---------------------------------------------------------------- 增量同步

/// 已同步的双设备基线 → (rig, 台账 id, 行 id)。
fn synced() -> (Rig, String, String) {
    let rig = Rig::new();
    let now = 6_000;
    let mut ledger = rig.a.create("记账", now).unwrap();
    let row = ledger.add_row("早饭 12", now, rig.a.device()).unwrap();
    ledger.add_row("打车 30", now, rig.a.device()).unwrap();
    rig.a.save(&ledger).unwrap();
    let msgs = rig
        .a
        .share(&ledger.id, &Device::new("dev-b", "老婆的 iPhone"), now)
        .unwrap();
    rig.pump(msgs, now + 1);
    (rig, ledger.id, row)
}

fn texts(svc: &LedgerService, lid: &str) -> Vec<String> {
    svc.load(lid)
        .unwrap()
        .visible_rows()
        .map(|r| r.content.text.clone())
        .collect()
}

#[test]
fn single_side_change_syncs_as_delta_not_snapshot() {
    let (rig, lid, row) = synced();
    let mut a = rig.a.load(&lid).unwrap();
    a.set_row_text(&row, "早饭 15", 7_000, rig.a.device());
    rig.a.save(&a).unwrap();

    let hello = rig.a.on_peer_online("dev-b", 7_010).unwrap();
    let log = rig.pump_log(hello, 7_010);

    assert!(
        !log.iter().any(|m| matches!(m, Msg::Snapshot { .. })),
        "只改了一行，不该走整份快照：{:?}",
        log
    );
    // 有且只有一条 Delta 带着那一行；空 Delta 只是用来索要对端的改动。
    let carrying: Vec<_> = log
        .iter()
        .filter_map(|m| match m {
            Msg::Delta { rows, .. } if !rows.is_empty() => Some(rows),
            _ => None,
        })
        .collect();
    assert_eq!(carrying.len(), 1, "改过的行应该正好出现在一条 Delta 里");
    assert_eq!(carrying[0].len(), 1, "只该带改过的那一行");
    assert_eq!(carrying[0][0].id, row);

    assert_eq!(texts(&rig.a, &lid), vec!["早饭 15", "打车 30"]);
    assert_eq!(texts(&rig.b, &lid), vec!["早饭 15", "打车 30"]);
    assert_eq!(
        rig.a.load(&lid).unwrap().base_digest(),
        rig.b.load(&lid).unwrap().base_digest(),
        "同步完两边的基线必须落在同一份内容上"
    );
    rig.drop_dirs();
}

#[test]
fn two_way_delta_converges_in_one_round() {
    let (rig, lid, row) = synced();
    let mut a = rig.a.load(&lid).unwrap();
    a.set_row_text(&row, "早饭 15", 7_000, rig.a.device());
    a.add_row("咖啡 20", 7_001, rig.a.device());
    rig.a.save(&a).unwrap();

    let mut b = rig.b.load(&lid).unwrap();
    b.add_row("午饭 35", 7_002, rig.b.device());
    rig.b.save(&b).unwrap();

    let hello = rig.a.on_peer_online("dev-b", 7_010).unwrap();
    let rounds = rig.pump(hello, 7_010);
    assert!(rounds <= 4, "增量换手没有收口：{} 轮", rounds);

    let ta = texts(&rig.a, &lid);
    assert_eq!(ta, texts(&rig.b, &lid), "两边必须收敛到同一份");
    assert!(ta.contains(&"早饭 15".to_string()), "{:?}", ta);
    assert!(ta.contains(&"咖啡 20".to_string()), "{:?}", ta);
    assert!(ta.contains(&"午饭 35".to_string()), "{:?}", ta);
    rig.drop_dirs();
}

#[test]
fn baseline_mismatch_falls_back_to_full_snapshot() {
    let (rig, lid, row) = synced();
    // 把 B 的基线清掉，模拟「本地基线丢了」。
    let mut b = rig.b.load(&lid).unwrap();
    b.base = None;
    rig.b.save(&b).unwrap();

    let mut a = rig.a.load(&lid).unwrap();
    a.set_row_text(&row, "早饭 15", 7_000, rig.a.device());
    rig.a.save(&a).unwrap();

    let hello = rig.a.on_peer_online("dev-b", 7_010).unwrap();
    let log = rig.pump_log(hello, 7_010);
    assert!(
        log.iter().any(|m| matches!(m, Msg::Snapshot { .. })),
        "基线对不上时必须退回整份快照"
    );
    // 基线丢了，那「对端改过没改过」就无从判断，于是退成一次三路合并：
    // 要么干净快进成 15，要么老老实实标成冲突等用户挑，绝不能悄悄覆盖。
    let ta = texts(&rig.a, &lid);
    let tb = texts(&rig.b, &lid);
    let conflicted = !rig.a.load(&lid).unwrap().pending_conflicts().is_empty()
        || !rig.b.load(&lid).unwrap().pending_conflicts().is_empty();
    assert!(conflicted || ta == tb, "既没对齐也没报冲突：{:?} / {:?}", ta, tb);
    if !conflicted {
        assert_eq!(ta, vec!["早饭 15", "打车 30"]);
    }
    rig.drop_dirs();
}

#[test]
fn delta_marks_tombstone() {
    let (rig, lid, row) = synced();
    let mut a = rig.a.load(&lid).unwrap();
    a.remove_row(&row, 7_000, rig.a.device());
    rig.a.save(&a).unwrap();

    let hello = rig.a.on_peer_online("dev-b", 7_010).unwrap();
    let log = rig.pump_log(hello, 7_010);
    let tombstone = log.iter().find_map(|m| match m {
        Msg::Delta { rows, .. } => rows.iter().find(|r| r.id == row),
        _ => None,
    });
    let tombstone = tombstone.expect("删行必须以墓碑进增量");
    assert!(tombstone.deleted, "墓碑的 deleted 标记丢了");

    assert_eq!(texts(&rig.b, &lid), vec!["打车 30"]);
    rig.drop_dirs();
}

/// 回归：同步完之后必须闭嘴。
///
/// 真实设备上每 8 秒 tick 一次，早先每次都无条件 hello，于是「Hello → Delta(空)
/// → Ack」三条消息无限循环，界面上看到的就是一直在发消息、行一直在闪。
#[test]
fn quiet_after_convergence() {
    let rig = Rig::new();
    let now = 3_000;
    let mut ledger = rig.a.create("记账", now).unwrap();
    ledger.add_row("早饭 12", now, rig.a.device());
    rig.a.save(&ledger).unwrap();
    let msgs = rig
        .a
        .share(&ledger.id, &Device::new("dev-b", "老婆的 iPhone"), now)
        .unwrap();
    rig.pump(msgs, now + 1);

    // 立刻再喊一次：内容没变，一条都不该有。
    let idle = rig.a.on_peer_online("dev-b", now + 2).unwrap();
    assert!(idle.is_empty(), "内容没变也开口了：{idle:?}");

    // B 改一行，A 这边不知道——要等 A 自己觉得有话要说，得等心跳或 A 本地变化。
    let mut b_led = rig.b.load(&ledger.id).unwrap();
    let row = b_led.visible_rows().next().unwrap().id.clone();
    b_led.set_row_text(&row, "早饭 15", now + 3, rig.b.device());
    rig.b.save(&b_led).unwrap();

    // A 本地没变化、也没到心跳时间：仍然闭嘴（对端会主动找上门）。
    assert!(rig.a.on_peer_online("dev-b", now + 4).unwrap().is_empty());

    // 五分钟心跳到了，A 才主动问一次。
    let beat = rig
        .a
        .on_peer_online("dev-b", now + 4 + 300)
        .unwrap();
    assert_eq!(beat.len(), 1, "心跳应当只问一句");
    let rounds = rig.pump(beat, now + 4 + 300);
    assert!(rounds <= 3, "心跳对表没快收口，跑了 {rounds} 轮");
    let a_after = rig.a.load(&ledger.id).unwrap();
    assert_eq!(
        a_after.visible_rows().next().unwrap().content.text,
        "早饭 15",
        "心跳这一轮应当把对端的改动带回来"
    );

    // 对表完成后，紧接着的 tick 依旧一条都不发。
    assert!(
        rig.a.on_peer_online("dev-b", now + 4 + 301).unwrap().is_empty(),
        "刚同步完又开口了"
    );

    // 掉线再上线：必须重新打一次招呼（这才是「重新碰面」）。
    rig.a.on_peer_offline("dev-b");
    assert_eq!(rig.a.on_peer_online("dev-b", now + 400).unwrap().len(), 1);

    rig.drop_dirs();
}

/// 用户点了「同步」：即使刚对完、内容没变，也要立刻报一次版本。
#[test]
fn manual_sync_bypasses_quiet_gate() {
    let rig = Rig::new();
    let now = 1_794_000_000;
    let created = rig.a.create("天天", now).unwrap();
    let msgs = rig.a.share(&created.id, rig.b.device(), now).unwrap();
    rig.pump(msgs, now);

    // 自动通道这时候是闭着嘴的。
    assert!(rig.a.on_peer_online("dev-b", now + 5).unwrap().is_empty());

    // 手动同步不看这道闸门。
    let forced = rig.a.sync_now(&created.id, "dev-b", now + 5).unwrap();
    assert_eq!(forced.len(), 1, "手动同步应当发一句 Hello");
    rig.pump(forced, now + 5);

    // 手动报完之后，自动 tick 立刻再问也不能重复开口。
    assert!(rig.a.on_peer_online("dev-b", now + 6).unwrap().is_empty());

    // 没共享的台账不许发。
    let other = rig.a.create("私账", now).unwrap();
    assert!(rig.a.sync_now(&other.id, "dev-b", now).unwrap().is_empty());

    rig.drop_dirs();
}

/// 共享记录丢了不许自动认回：那是「谁被允许拿这本台账」的凭据，
/// 自动补回来等于任何配对过的设备都能把整本要走。
#[test]
fn lost_share_record_does_not_auto_adopt() {
    let rig = Rig::new();
    let now = 1_795_000_000;
    let mut ledger = rig.a.create("天天", now).unwrap();
    let _row = ledger.add_row("买菜", now, rig.a.device()).unwrap();
    let other = ledger.add_row("取快递", now, rig.a.device()).unwrap();
    rig.a.save(&ledger).unwrap();
    let msgs = rig.a.share(&ledger.id, rig.b.device(), now).unwrap();
    rig.pump(msgs, now);
    assert!(rig.b.load(&ledger.id).unwrap().is_shared_with("dev-a"));

    // A 这边的关系记录凭空消失了（B 还记着）。
    let mut a = rig.a.load(&ledger.id).unwrap();
    a.shares.clear();
    rig.a.save(&a).unwrap();

    // B 改一行再打招呼：A 不认识 B，这一帧直接丢弃。
    let mut b = rig.b.load(&ledger.id).unwrap();
    b.set_row_text(&other, "取快递 18:00", now + 10, rig.b.device());
    rig.b.save(&b).unwrap();
    let hello = rig.b.on_peer_online("dev-a", now + 20).unwrap();
    assert!(!hello.is_empty(), "B 应当主动打招呼");
    rig.pump(hello, now + 20);

    let a_after = rig.a.load(&ledger.id).unwrap();
    assert!(!a_after.is_shared_with("dev-b"), "缺记录不该自动认回");
    assert_eq!(
        a_after.row(&other).unwrap().content.text,
        "取快递",
        "没有共享关系的人发来的改动不能落盘"
    );

    // 也从 A 这边拿不走整本：A 收到 B 的 Hello(clock 0) 不给快照。
    let hello = rig.b.on_peer_online("dev-a", now + 30).unwrap();
    rig.pump(hello, now + 30);
    assert!(rig.b.load(&ledger.id).unwrap().row(&other).unwrap().content.text
        == "取快递 18:00", "B 本地不变");

    rig.drop_dirs();
}

/// 没有共享关系的设备发物理删除，必须当没收到。
#[test]
fn deleted_from_stranger_is_ignored() {
    let rig = Rig::new();
    let now = 1_799_000_000;
    let ledger = rig.a.create("天天", now).unwrap();
    let msgs = rig.a.share(&ledger.id, rig.b.device(), now).unwrap();
    rig.pump(msgs, now);
    assert!(rig.b.load(&ledger.id).is_ok(), "B 收到了这本");

    // 第三台从没共享过的设备（配对过、有口令）发一条物理删除。
    let stranger = Device::new("dev-c", "路人机");
    let frame = encode(&Msg::deleted(&ledger.id, "dev-c", now + 10));
    let out = rig.b.on_payload(&stranger, &frame, now + 10).unwrap();
    assert!(out.is_empty());
    assert!(rig.b.load(&ledger.id).is_ok(), "不认识的人删不掉 B 的台账");

    // 解除共享之后，原来那台也不算数了。
    let msgs = rig.a.unshare(&ledger.id, "dev-b", now + 20).unwrap();
    rig.pump(msgs, now + 20);
    let frame = encode(&Msg::deleted(&ledger.id, "dev-a", now + 30));
    let out = rig.b.on_payload(rig.a.device(), &frame, now + 30).unwrap();
    assert!(out.is_empty());
    assert!(rig.b.load(&ledger.id).is_ok(), "已解除共享的删除请求也不认");

    rig.drop_dirs();
}

/// 陌生设备喊一句 Hello(clock=0) 拿不到整本台账。
#[test]
fn hello_from_stranger_gets_no_snapshot() {
    let rig = Rig::new();
    let now = 1_799_100_000;
    let mut ledger = rig.a.create("天天", now).unwrap();
    ledger.add_row("银行卡密码提示", now, rig.a.device()).unwrap();
    rig.a.save(&ledger).unwrap();
    let msgs = rig.a.share(&ledger.id, rig.b.device(), now).unwrap();
    rig.pump(msgs, now);

    let stranger = Device::new("dev-c", "路人机");
    let frame = encode(&Msg::Hello {
        v: da_ledger::proto::PROTO_VERSION,
        ledger_id: ledger.id.clone(),
        device_id: "dev-c".into(),
        device_name: "路人机".into(),
        clock: 0,
        base_digest: String::new(),
    });
    let out = rig.a.on_payload(&stranger, &frame, now + 10).unwrap();
    assert!(out.is_empty(), "不该给陌生人任何东西");

    rig.drop_dirs();
}

/// 用户主动解除共享的不许自动恢复：那是决定，不是丢数据。
#[test]
fn revoked_share_stays_revoked() {
    let rig = Rig::new();
    let now = 1_796_000_000;
    let ledger = rig.a.create("私账", now).unwrap();
    let msgs = rig.a.share(&ledger.id, rig.b.device(), now).unwrap();
    rig.pump(msgs, now);
    assert!(rig.b.load(&ledger.id).unwrap().is_shared_with("dev-a"));

    // A 解除共享 → B 收到并留墓碑。
    let msgs = rig.a.unshare(&ledger.id, "dev-b", now + 10).unwrap();
    rig.pump(msgs, now + 10);
    let b = rig.b.load(&ledger.id).unwrap();
    assert!(!b.is_shared_with("dev-a"));
    assert!(b.shares().iter().any(|s| s.device_id == "dev-a" && s.revoked));

    // A 再开口，B 不能自己把关系又接上。
    let hello = rig.a.on_peer_online("dev-b", now + 20).unwrap();
    rig.pump(hello, now + 20);
    assert!(!rig.b.load(&ledger.id).unwrap().is_shared_with("dev-a"));
    rig.drop_dirs();
}

/// 重放 / 重发 Invite 也不能解开已撤销的共享：重新授权只能由本机用户点出来。
#[test]
fn replayed_invite_does_not_revive_revoked_share() {
    let rig = Rig::new();
    let now = 1_796_500_000;
    let ledger = rig.a.create("私账", now).unwrap();
    let invite = rig.a.share(&ledger.id, rig.b.device(), now).unwrap();
    rig.pump(invite, now);
    assert!(rig.b.load(&ledger.id).unwrap().is_shared_with("dev-a"));

    // A 解绑，B 收到并留墓碑。
    let msgs = rig.a.unshare(&ledger.id, "dev-b", now + 10).unwrap();
    rig.pump(msgs, now + 10);
    assert!(!rig.b.load(&ledger.id).unwrap().is_shared_with("dev-a"));

    // 把当初那条邀请原样重放一遍：B 必须丢掉，不能把关系接回来。
    let replay = vec![Msg::Invite {
        v: proto::PROTO_VERSION,
        ledger_id: ledger.id.clone(),
        title: ledger.title.clone(),
        device: rig.a.device().clone(),
        at: now + 20,
    }];
    let replies = rig
        .b
        .on_payload(rig.a.device(), &encode(&replay[0]), now + 20)
        .unwrap();
    assert!(replies.is_empty(), "撤销后收到邀请不该回任何帧");
    assert!(!rig.b.load(&ledger.id).unwrap().is_shared_with("dev-a"));

    // 同理，重放 Accept 也不行。
    let accept = Msg::Accept {
        v: proto::PROTO_VERSION,
        ledger_id: ledger.id.clone(),
        device: rig.a.device().clone(),
        at: now + 30,
    };
    let replies = rig
        .b
        .on_payload(rig.a.device(), &encode(&accept), now + 30)
        .unwrap();
    assert!(replies.is_empty(), "撤销后收到确认不该回快照");
    assert!(!rig.b.load(&ledger.id).unwrap().is_shared_with("dev-a"));
    rig.drop_dirs();
}

/// 两边都能打招呼之后，必须仍然「对齐了就闭嘴」：不能回到每 8 秒刷三条的老毛病。
#[test]
fn both_sides_may_greet_but_stay_quiet_after_sync() {
    let rig = Rig::new();
    let now = 1_797_000_000;
    let mut ledger = rig.a.create("天天", now).unwrap();
    ledger.add_row("买菜", now, rig.a.device());
    rig.a.save(&ledger).unwrap();
    let msgs = rig.a.share(&ledger.id, rig.b.device(), now).unwrap();
    rig.pump(msgs, now);

    // 对齐之后，两边各自乱喊都不该再产出任何一条消息。
    for step in 0..6 {
        let t = now + 5 + step;
        let a_greet = rig.a.on_peer_online("dev-b", t).unwrap();
        let b_greet = rig.b.on_peer_online("dev-a", t).unwrap();
        if !a_greet.is_empty() || !b_greet.is_empty() {
            rig.pump(a_greet, t);
            rig.pump(b_greet, t);
        }
        let a_again = rig.a.on_peer_online("dev-b", t + 1).unwrap();
        let b_again = rig.b.on_peer_online("dev-a", t + 1).unwrap();
        assert!(
            a_again.is_empty() && b_again.is_empty(),
            "第 {step} 轮对齐后又开口了：a={a_again:?} b={b_again:?}"
        );
    }
    rig.drop_dirs();
}
