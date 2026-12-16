//! 两台设备的一次完整对表，跑起来看输出即可理解同步语义。
//!
//! ```bash
//! cargo run -p da-ledger --example two_devices
//! ```

use da_ledger::*;

fn temp(name: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!("da-ledger-demo-{}-{}", name, new_id()))
}

/// 把消息在两个服务之间来回喂，直到安静。
fn pump(a: &LedgerService, b: &LedgerService, initial: Vec<Msg>, now: i64) -> usize {
    let mut to_b = initial;
    let mut to_a: Vec<Msg> = Vec::new();
    for round in 0..16 {
        let mut for_a = Vec::new();
        for m in to_b.drain(..) {
            let out = b.on_payload(a.device(), &encode(&m), now).unwrap();
            if !out.is_empty() {
                println!("  [B] 收到 {} → 回 {} 条", name_of(&m), out.len());
            }
            for o in &out {
                println!("      ↳ {}", name_of(o));
            }
            for_a.extend(out);
        }
        let mut for_b = Vec::new();
        for m in to_a.drain(..) {
            let out = a.on_payload(b.device(), &encode(&m), now).unwrap();
            if !out.is_empty() {
                println!("  [A] 收到 {} → 回 {} 条", name_of(&m), out.len());
            }
            for o in &out {
                println!("      ↳ {}", name_of(o));
            }
            for_b.extend(out);
        }
        if for_a.is_empty() && for_b.is_empty() {
            return round;
        }
        to_a = for_a;
        to_b = for_b;
    }
    16
}

fn name_of(m: &Msg) -> &'static str {
    match m {
        Msg::Hello { .. } => "Hello(版本)",
        Msg::Delta { rows, .. } => {
            println!("      （增量 {} 行）", rows.len());
            "Delta(增量)"
        }
        Msg::Snapshot { authoritative, .. } => {
            if *authoritative {
                "Snapshot(权威)"
            } else {
                "Snapshot"
            }
        }
        Msg::Ack { .. } => "Ack",
        Msg::Invite { .. } => "Invite",
        Msg::Accept { .. } => "Accept",
        Msg::Revoke { .. } => "Revoke",
        Msg::Deleted { .. } => "Deleted",
    }
}

fn dump(tag: &str, l: &Ledger) {
    let rows: Vec<String> = l
        .visible_rows()
        .map(|r| {
            let color = r
                .content
                .color
                .as_ref()
                .map(|c| format!("[{}]", c))
                .unwrap_or_default();
            format!("{}{}", r.content.text, color)
        })
        .collect();
    println!(
        "{tag}  clock={}  行={:?}  冲突={}  新鲜度={}",
        l.clock,
        rows,
        l.pending_conflicts().len(),
        freshness_label(l.last_sync_at, 10_000)
    );
}

fn main() {
    let ra = temp("a");
    let rb = temp("b");
    let a = LedgerService::new(&ra, Device::new("dev-a", "我的 iPhone"));
    let b = LedgerService::new(&rb, Device::new("dev-b", "老婆的 iPhone"));

    println!("\n=== 1. A 建台账并写两行 ===");
    let mut ledger = a.create("记账", 100).unwrap();
    let row = ledger.add_row("早饭 12", 100, a.device()).unwrap();
    ledger.add_row("打车 30", 101, a.device()).unwrap();
    ledger.set_row_color(&row, Some("yellow"), 102, a.device());
    a.save(&ledger).unwrap();
    dump("[A]", &ledger);

    println!("\n=== 2. 邀请 B，双方相遇对表 ===");
    let msgs = a.share(&ledger.id, b.device(), 110).unwrap();
    pump(&a, &b, msgs, 110);
    dump("[A]", &a.load(&ledger.id).unwrap());
    dump("[B]", &b.load(&ledger.id).unwrap());

    println!("\n=== 3. 各自离线改同一行 ===");
    let mut al = a.load(&ledger.id).unwrap();
    al.set_row_text(&row, "早饭 15", 200, a.device());
    a.save(&al).unwrap();
    let mut bl = b.load(&ledger.id).unwrap();
    bl.set_row_text(&row, "早饭 18", 201, b.device());
    b.save(&bl).unwrap();
    println!("  [A] 改成「早饭 15」，[B] 改成「早饭 18」");

    println!("\n=== 4. 再次相遇：A 先报版本 ===");
    let msgs = a.on_peer_online(b.device().id.as_str(), 300).unwrap();
    pump(&a, &b, msgs, 300);
    let al = a.load(&ledger.id).unwrap();
    dump("[A]", &al);
    dump("[B]", &b.load(&ledger.id).unwrap());
    for c in al.pending_conflicts() {
        println!(
            "  冲突 {}：上=「{}」({} · {})  下=「{}」({} · {})",
            c.id,
            c.theirs.clone().unwrap_or_default(),
            c.theirs_by_name,
            freshness_label(Some(c.theirs_at), 10_000),
            c.mine.clone().unwrap_or_default(),
            c.mine_by_name,
            freshness_label(Some(c.mine_at), 10_000)
        );
    }

    println!("\n=== 5. A 选「用对端这条」，推权威版本给 B ===");
    let cid = al.pending_conflicts()[0].id.clone();
    let (_, msgs) = a.resolve(&ledger.id, &cid, Choice::Theirs, 400).unwrap();
    pump(&a, &b, msgs, 400);
    dump("[A]", &a.load(&ledger.id).unwrap());
    dump("[B]", &b.load(&ledger.id).unwrap());

    println!("\n=== 6. A 删除台账：本机进回收站，B 物理删除 ===");
    let bye = a.delete(&ledger.id, 500).unwrap();
    pump(&a, &b, bye, 500);
    println!(
        "  A 本机存在={} 回收站={}  B 本机存在={}",
        a.store().exists(&ledger.id),
        a.store().trash_entries().unwrap().len(),
        b.store().exists(&ledger.id)
    );

    let _ = std::fs::remove_dir_all(&ra);
    let _ = std::fs::remove_dir_all(&rb);
    println!("\n完成。");
}
