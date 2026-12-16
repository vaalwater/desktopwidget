//! 门面层的契约测试：壳子只看 JSON，所以这里盯的是 JSON 形状与状态流转。
//!
//! 真正的同步逻辑在 `da-ledger` 的 `tests/` 里；这里只保证「点一下按钮，
//! 拿回来的 JSON 里该有的字段都在、该变的东西变了」。

use da_app::Core;
use serde_json::Value;

fn temp_root(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "da-app-ledger-{tag}-{}",
        std::process::id() as u64 * 1000 + rand()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    dir
}

fn rand() -> u64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos() as u64)
        .unwrap_or(0)
}

fn core(tag: &str) -> (Core, std::path::PathBuf) {
    let root = temp_root(tag);
    let mut c = Core::new().expect("core");
    c.set_ledger_root(root.clone());
    (c, root)
}

#[test]
fn create_add_edit_color_delete_roundtrip() {
    let (mut c, root) = core("basic");

    // 建一本，列表里应该有一条，行数 0。
    let list: Value = serde_json::from_str(&c.ledger_create("这个月花销")).unwrap();
    assert_eq!(list["ok"], true);
    let items = list["items"].as_array().unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["title"], "这个月花销");
    assert_eq!(items[0]["rows"], 0);
    assert_eq!(items[0]["sync"], "未同步");
    let id = items[0]["id"].as_str().unwrap().to_string();

    // 加两行。
    c.ledger_add_row(&id, "早饭 15");
    let detail: Value = serde_json::from_str(&c.ledger_add_row(&id, "打车 30")).unwrap();
    assert_eq!(detail["ok"], true);
    let rows = detail["rows"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["text"], "早饭 15");
    let row_id = rows[0]["id"].as_str().unwrap().to_string();

    // 行头那条「最近一次修改」必须带上谁改的。
    let first = &rows[0];
    assert!(first["last_edit"].is_object(), "新建行也该有一条修改记录");
    assert!(first["last_edit"]["by"].is_string());

    // 改文字 + 上高亮。
    let detail: Value = serde_json::from_str(&c.ledger_set_row(&id, &row_id, "早饭 18")).unwrap();
    assert_eq!(detail["rows"][0]["text"], "早饭 18");
    let detail: Value = serde_json::from_str(&c.ledger_set_row_color(&id, &row_id, "yellow")).unwrap();
    assert_eq!(detail["rows"][0]["color"], "yellow");
    let detail: Value =
        serde_json::from_str(&c.ledger_set_row_color(&id, &row_id, "")).unwrap();
    assert!(detail["rows"][0]["color"].is_null());

    // 删行：界面上消失。
    let detail: Value = serde_json::from_str(&c.ledger_remove_row(&id, &row_id)).unwrap();
    assert_eq!(detail["rows"].as_array().unwrap().len(), 1);

    // 删台账：列表空、回收站多一条。
    let list: Value = serde_json::from_str(&c.ledger_delete(&id)).unwrap();
    assert!(list["items"].as_array().unwrap().is_empty());
    assert_eq!(list["trash"].as_array().unwrap().len(), 1);

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn peer_list_marks_shared_state() {
    let (mut c, root) = core("peers");
    let list: Value = serde_json::from_str(&c.ledger_create("记账")).unwrap();
    let id = list["items"][0]["id"].as_str().unwrap().to_string();

    // 传输服务没起来时是一张空表，壳子据此提示「先去网邻加一台」。
    let peers: Value = serde_json::from_str(&c.ledger_peers_json(&id)).unwrap();
    assert_eq!(peers["ok"], true);
    assert!(peers["items"].is_array());

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn detail_of_unknown_ledger_is_an_error_not_a_panic() {
    let (mut c, root) = core("missing");
    let detail: Value = serde_json::from_str(&c.ledger_detail_json("nope")).unwrap();
    assert_eq!(detail["ok"], false);
    assert!(detail["error"].is_string());
    let _ = std::fs::remove_dir_all(&root);
}

/// 两台设备：把 A 发出的帧一路喂给 B，B 应该长出一模一样的一本。
#[test]
fn frames_land_on_the_other_device() {
    let (mut a, root_a) = core("dev-a");
    let (mut b, root_b) = core("dev-b");

    let list: Value = serde_json::from_str(&a.ledger_create("记账")).unwrap();
    let id = list["items"][0]["id"].as_str().unwrap().to_string();
    a.ledger_add_row(&id, "早饭 15");
    a.ledger_add_row(&id, "打车 30");

    // 先在 A 侧登记共享关系（真实流程里这一步会顺手把 Invite 发出去，
    // 这里没有传输层，帧扔了就扔了）。
    let _ = a.ledger_share(&id, &["dev-b".to_string()], &|_| "B 的手机".to_string());

    // A 说「我有这本，你手上是什么版本」，帧交给 B。
    let hello = a.ledger_hello_frame(&id, "dev-b").expect("共享过就该能打招呼");
    let mut to_b = b.ledger_feed("dev-a", "A 的 Mac", &hello);

    // 来回接力几轮，直到两边都没话说。
    for _ in 0..6 {
        if to_b.is_empty() {
            break;
        }
        let mut next = Vec::new();
        for frame in to_b {
            next.extend(a.ledger_feed("dev-b", "B 的手机", &frame));
        }
        to_b = Vec::new();
        for frame in next {
            to_b.extend(b.ledger_feed("dev-a", "A 的 Mac", &frame));
        }
    }

    let b_detail: Value = serde_json::from_str(&b.ledger_detail_json(&id)).unwrap();
    assert_eq!(b_detail["ok"], true, "B 应该已经有这本台账了：{b_detail}");
    let texts: Vec<&str> = b_detail["rows"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["text"].as_str().unwrap())
        .collect();
    assert_eq!(texts, vec!["早饭 15", "打车 30"]);

    let _ = std::fs::remove_dir_all(&root_a);
    let _ = std::fs::remove_dir_all(&root_b);
}

#[test]
fn row_remembers_the_real_device_name_not_local_placeholder() {
    let (mut c, root) = core("name");
    // 壳子开机就把设备名报进来（macOS 以前只在用户手动改名时才报，于是行里
    // 落成「本机」——对端读到这两个字会以为是它自己改的）。
    c.set_transfer_name("Mac-Mini-测试");
    c.ledger_create("出差");
    let list: Value = serde_json::from_str(&c.ledger_list_json()).unwrap();
    let id = list["items"][0]["id"].as_str().unwrap().to_string();
    let detail: Value = serde_json::from_str(&c.ledger_add_row(&id, "打车 30")).unwrap();
    assert_eq!(detail["rows"][0]["updated_by"], "Mac-Mini-测试");

    // 改名之后：自己写的行（包括很久以前写的）都按当前名字渲染，
    // 不会留下「本机」这种让对端误读成自己的词。
    c.set_transfer_name("新名字");
    let detail: Value = serde_json::from_str(&c.ledger_add_row(&id, "午饭 20")).unwrap();
    assert_eq!(detail["rows"].as_array().unwrap().len(), 2);
    for row in detail["rows"].as_array().unwrap() {
        assert_eq!(row["updated_by"], "新名字");
    }
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn remote_change_marks_unread_and_opening_clears_it() {
    let (mut c, root) = core("unread");
    c.set_transfer_name("本机甲");
    c.ledger_create("账本");
    let list: Value = serde_json::from_str(&c.ledger_list_json()).unwrap();
    let id = list["items"][0]["id"].as_str().unwrap().to_string();
    let _ = c.ledger_add_row(&id, "a");
    assert_eq!(list["items"][0]["unread"], 0);

    // 手动在磁盘上模拟「对端送来的改动还没看」。
    let path = root.join("ledgers").join(format!("{id}.json"));
    let mut raw: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    raw["unread"] = Value::from(2);
    std::fs::write(&path, raw.to_string()).unwrap();

    let list: Value = serde_json::from_str(&c.ledger_list_json()).unwrap();
    assert_eq!(list["items"][0]["unread"], 2);
    // 打开详情即视为看过：红点消失。
    let _ = c.ledger_detail_json(&id);
    let list: Value = serde_json::from_str(&c.ledger_list_json()).unwrap();
    assert_eq!(list["items"][0]["unread"], 0);
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn restoring_from_trash_drops_old_shares() {
    let (mut c, root) = core("restore");
    c.ledger_create("账本");
    let list: Value = serde_json::from_str(&c.ledger_list_json()).unwrap();
    let id = list["items"][0]["id"].as_str().unwrap().to_string();

    // 手工塞一条共享关系，模拟「删之前是共享的」。
    let path = root.join("ledgers").join(format!("{id}.json"));
    let mut raw: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    raw["shares"] = serde_json::json!([
        {"device_id": "peer-1", "device_name": "iPhone", "since": 1, "last_sync_at": null, "revoked": false}
    ]);
    std::fs::write(&path, raw.to_string()).unwrap();

    let _ = c.ledger_delete(&id);
    let list: Value = serde_json::from_str(&c.ledger_restore_ledger(&id)).unwrap();
    assert_eq!(list["ok"], true);
    assert_eq!(list["items"][0]["shares"], 0);
    let _ = std::fs::remove_dir_all(root);
}
