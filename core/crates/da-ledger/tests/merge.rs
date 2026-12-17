//! 合并语义的验收用例。对应方案文档 §3.3 / §4 / §8.2。

use da_ledger::*;

fn dev_a() -> Device {
    Device::new("dev-a", "我的 iPhone")
}
fn dev_b() -> Device {
    Device::new("dev-b", "老婆的 iPhone")
}

/// 两台设备各持一份同一本台账，已经对过一次表（基线已建立）。
struct Pair {
    a: Ledger,
    b: Ledger,
    da: Device,
    db: Device,
}

impl Pair {
    fn new() -> Self {
        let da = dev_a();
        let db = dev_b();
        let mut a = Ledger::new("L1", "记账", 100);
        a.add_share(&db.id, &db.name, 100);
        a.add_row("早饭 12", 100, &da);
        a.add_row("打车 30", 101, &da);
        let mut b = a.clone();
        b.add_share(&da.id, &da.name, 100);
        // 第一次对表：建立基线。
        a.merge_remote(&b.state(), 110);
        b.merge_remote(&a.state(), 110);
        Self { a, b, da, db }
    }

    fn ids(&self) -> Vec<String> {
        self.a.visible_rows().map(|r| r.id.clone()).collect()
    }

    fn texts(l: &Ledger) -> Vec<String> {
        l.visible_rows().map(|r| r.content.text.clone()).collect()
    }
}

#[test]
fn first_sync_fast_forwards() {
    let da = dev_a();
    let _db = dev_b();
    let mut a = Ledger::new("L", "t", 0);
    a.add_row("一", 1, &da);
    let mut b = Ledger::new("L", "t", 0);
    // 对端什么都没动过：基线为空，本机有内容 → 对端快进。
    let report = b.merge_remote(&a.state(), 2);
    assert!(report.fast_forward);
    assert_eq!(Pair::texts(&b), vec!["一".to_string()]);
}

#[test]
fn local_edit_survives_peer_that_did_not_change() {
    // 回归用例：基线不能因为本机一改就前进，否则下次同步会被对端覆盖。
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    assert!(p.a.set_row_text(&rid, "早饭 15", 120, &p.da));
    p.a.merge_remote(&p.b.state(), 130);
    assert!(Pair::texts(&p.a).contains(&"早饭 15".to_string()));
    // 第二次仍然不能被抹掉。
    p.a.merge_remote(&p.b.state(), 140);
    assert!(Pair::texts(&p.a).contains(&"早饭 15".to_string()));
}

#[test]
fn disjoint_edits_auto_merge() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    p.a.set_row_text(&rid, "早饭 15", 120, &p.da);
    let added = p.b.add_row("咖啡 20", 121, &p.db).unwrap();

    let report = p.a.merge_remote(&p.b.state(), 130);
    assert_eq!(report.conflict_count, 0);
    let texts = Pair::texts(&p.a);
    assert!(texts.contains(&"早饭 15".to_string()));
    assert!(texts.contains(&"咖啡 20".to_string()));
    // 行序按 seq 追加，新行在末尾。
    let last = p.a.visible_rows().last().unwrap();
    assert_eq!(last.id, added);
}

#[test]
fn same_row_text_conflict() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    p.a.set_row_text(&rid, "早饭 15", 120, &p.da);
    p.b.set_row_text(&rid, "早饭 18", 121, &p.db);

    let report = p.a.merge_remote(&p.b.state(), 130);
    assert_eq!(report.conflict_count, 1);
    let c = &p.a.pending_conflicts()[0];
    assert_eq!(c.field, ConflictField::Text);
    assert_eq!(c.mine.as_deref(), Some("早饭 15"));
    assert_eq!(c.theirs.as_deref(), Some("早饭 18"));
    assert_eq!(c.mine_by_name, "我的 iPhone");
    assert_eq!(c.theirs_by_name, "老婆的 iPhone");
    // 未处理时本机内容不变，也不锁表。
    assert!(Pair::texts(&p.a).contains(&"早饭 15".to_string()));
}

#[test]
fn resolve_with_theirs() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    p.a.set_row_text(&rid, "早饭 15", 120, &p.da);
    p.b.set_row_text(&rid, "早饭 18", 121, &p.db);
    p.a.merge_remote(&p.b.state(), 130);
    let cid = p.a.pending_conflicts()[0].id.clone();

    assert!(p.a.resolve_conflict(&cid, Choice::Theirs, 140, &p.da));
    assert!(p.a.pending_conflicts().is_empty());
    assert_eq!(p.a.row(&rid).unwrap().content.text, "早饭 18");
    assert_eq!(conflict_label(p.a.pending_conflicts().len()), None);
}

#[test]
fn resolve_keep_both_appends_row() {
    let mut p = Pair::new();
    let baseline = p.a.visible_rows().count();
    let rid = p.ids()[0].clone();
    p.a.set_row_text(&rid, "早饭 15", 120, &p.da);
    p.b.set_row_text(&rid, "早饭 18", 121, &p.db);
    p.a.merge_remote(&p.b.state(), 130);
    let cid = p.a.pending_conflicts()[0].id.clone();

    assert!(p.a.resolve_conflict(&cid, Choice::KeepBoth, 140, &p.da));
    let texts = Pair::texts(&p.a);
    assert_eq!(p.a.visible_rows().count(), baseline + 1);
    assert!(texts.contains(&"早饭 15".to_string()));
    assert!(texts.contains(&"早饭 18".to_string()));
}

#[test]
fn color_conflict_is_separate_from_text() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    p.a.set_row_color(&rid, Some("yellow"), 120, &p.da);
    p.b.set_row_color(&rid, Some("red"), 121, &p.db);
    p.a.merge_remote(&p.b.state(), 130);
    let c = &p.a.pending_conflicts()[0];
    assert_eq!(c.field, ConflictField::Color);
    assert_eq!(c.mine.as_deref(), Some("yellow"));
    assert_eq!(c.theirs.as_deref(), Some("red"));
}

#[test]
fn text_and_color_change_together_merge_cleanly() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    p.a.set_row_text(&rid, "早饭 15", 120, &p.da);
    p.b.set_row_color(&rid, Some("green"), 121, &p.db);
    let report = p.a.merge_remote(&p.b.state(), 130);
    assert_eq!(report.conflict_count, 0);
    let row = p.a.row(&rid).unwrap();
    assert_eq!(row.content.text, "早饭 15");
    assert_eq!(row.content.color.as_deref(), Some("green"));
}

#[test]
fn delete_vs_edit_conflicts() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    p.a.remove_row(&rid, 120, &p.da);
    p.b.set_row_text(&rid, "早饭 18", 121, &p.db);
    p.a.merge_remote(&p.b.state(), 130);
    let c = &p.a.pending_conflicts()[0];
    assert_eq!(c.field, ConflictField::Deleted);
    assert!(c.mine_deleted);
    assert!(!c.theirs_deleted);
    assert_eq!(c.theirs.as_deref(), Some("早饭 18"));
}

#[test]
fn delete_resolution_keeps_row() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    p.a.remove_row(&rid, 120, &p.da);
    p.b.set_row_text(&rid, "早饭 18", 121, &p.db);
    p.a.merge_remote(&p.b.state(), 130);
    let cid = p.a.pending_conflicts()[0].id.clone();
    assert!(p.a.resolve_conflict(&cid, Choice::Theirs, 140, &p.da));
    let row = p.a.row(&rid).unwrap();
    assert!(!row.deleted);
    assert_eq!(row.content.text, "早饭 18");
}

/// 回归用例：删行之后，那条行上「旧的文本冲突」不该还能把行解回来。
#[test]
fn deleting_row_drops_its_other_conflict_cards() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    // 两端同时改同一行 → 文本冲突。
    p.a.set_row_text(&rid, "早饭 13", 120, &p.da);
    p.b.set_row_text(&rid, "早饭 14", 121, &p.db);
    p.a.merge_remote(&p.b.state(), 130);
    assert_eq!(p.a.pending_conflicts()[0].field, ConflictField::Text);
    let cid = p.a.pending_conflicts()[0].id.clone();

    // 冲突还没处置，本机把这行删了。
    p.a.remove_row(&rid, 140, &p.da);
    assert!(p.a.row(&rid).unwrap().deleted);
    assert!(
        p.a.pending_conflicts().iter().all(|c| c.row_id != rid),
        "删行后该行的冲突卡都该消失"
    );
    // 再拿旧卡片 id 去处置：找不到卡片，也不能把行弄回来。
    assert!(!p.a.resolve_conflict(&cid, Choice::Theirs, 150, &p.da));
    assert!(p.a.row(&rid).unwrap().deleted);
}

#[test]
fn delete_propagates_as_tombstone() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    p.a.remove_row(&rid, 120, &p.da);
    p.b.merge_remote(&p.a.state(), 130);
    assert!(p.b.row(&rid).unwrap().deleted);
    assert_eq!(p.b.visible_rows().count(), 1);
    // 墓碑还在，位置不丢。
    assert!(p.b.rows.iter().any(|r| r.id == rid && r.deleted));
}

#[test]
fn merging_twice_is_idempotent() {
    let mut p = Pair::new();
    let rid = p.ids()[0].clone();
    p.a.set_row_text(&rid, "早饭 15", 120, &p.da);
    p.b.set_row_text(&rid, "早饭 18", 121, &p.db);
    let first = p.a.merge_remote(&p.b.state(), 130);
    let second = p.a.merge_remote(&p.b.state(), 140);
    assert_eq!(first.conflict_count, 1);
    assert_eq!(second.conflict_count, 1);
    assert_eq!(p.a.pending_conflicts().len(), 1);
}

#[test]
fn shares_roundtrip() {
    let mut p = Pair::new();
    assert!(p.a.is_shared_with(&p.db.id));
    p.a.revoke_share(&p.db.id);
    assert!(!p.a.is_shared_with(&p.db.id));
    p.a.add_share(&p.db.id, &p.db.name, 200);
    assert!(p.a.is_shared_with(&p.db.id));
    p.a.apply_remote_revoke(&p.db.id);
    // 解绑留墓碑：关系要断，但要记名，否则分不清「用户解绑」和「关系记录丢了」。
    assert!(!p.a.is_shared_with(&p.db.id));
    assert_eq!(p.a.shares().len(), 1);
    assert!(p.a.shares()[0].revoked);
}

#[test]
fn store_roundtrip_and_trash() {
    let root = std::env::temp_dir().join(format!("da-ledger-test-{}", new_id()));
    let store = LedgerStore::new(&root);
    let da = dev_a();
    let mut l = Ledger::new("L1", "记账", 100);
    l.add_row("早饭 12", 100, &da);
    store.save(&l).unwrap();

    let list = store.list().unwrap();
    assert_eq!(list.len(), 1);
    assert_eq!(list[0].title, "记账");

    let loaded = store.load("L1").unwrap();
    assert_eq!(loaded.rows.len(), 1);

    // 删除进回收站，正常列表里就没有了。
    store.move_to_trash("L1", 200).unwrap();
    assert!(store.list().unwrap().is_empty());
    assert_eq!(store.trash_entries().unwrap().len(), 1);

    // 7 天内不清，8 天后清掉。
    assert_eq!(store.purge_trash(200 + 6 * 86_400).unwrap(), 0);
    assert_eq!(store.purge_trash(200 + 8 * 86_400).unwrap(), 1);
    assert_eq!(store.trash_entries().unwrap().len(), 0);

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn store_restore_and_hard_delete() {
    let root = std::env::temp_dir().join(format!("da-ledger-test-{}", new_id()));
    let store = LedgerStore::new(&root);
    let l = Ledger::new("L2", "排期", 1);
    store.save(&l).unwrap();
    store.move_to_trash("L2", 2).unwrap();
    let back = store.restore("L2").unwrap();
    assert!(back.deleted_at.is_none());
    assert!(store.exists("L2"));

    // 对端删除 → 物理删除，不留副本。
    store.delete_hard("L2").unwrap();
    assert!(!store.exists("L2"));
    assert!(!store.trash_dir().join("L2.json").exists());
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn tombstone_sweep() {
    let da = dev_a();
    let mut l = Ledger::new("L", "t", 0);
    let id = l.add_row("x", 1, &da).unwrap();
    l.remove_row(&id, 2, &da);
    assert_eq!(l.sweep_tombstones(1), 0);
    assert_eq!(l.sweep_tombstones(3), 1);
}
