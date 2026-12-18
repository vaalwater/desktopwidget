//! 配置下发：哈希、安装失败不污染现状、回滚、ABI 门槛、下架、清理。

use std::fs;
use std::path::PathBuf;

use da_game::config_store::{sha256_hex, ConfigStore, InstallError, Manifest};

fn tmp(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "da-cfgstore-{}-{tag}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos())
            .unwrap_or(0)
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

/// 拿仓库里的卧底配置当"服务端下发的一份"，另造一个改过底分的版本当"第二版"。
fn versions() -> (Vec<u8>, Vec<u8>) {
    let a = da_game::fixtures::read_v2("undercover").into_bytes();
    let mut text = String::from_utf8(a.clone()).unwrap();
    text = text.replacen("\"stake\": 10", "\"stake\": 20", 1);
    assert_ne!(text.as_bytes(), a.as_slice(), "第二版必须真的不一样");
    (a, text.into_bytes())
}

fn item(sha: &str) -> da_game::config_store::ManifestItem {
    da_game::config_store::ManifestItem {
        id: "undercover".into(),
        name: "谁是卧底".into(),
        sha256: sha.into(),
        url: "undercover.json".into(),
        min_abi: 0,
        revoked: false,
        show: None,
    }
}

#[test]
fn visibility_is_switched_from_manifest_without_touching_body() {
    let root = tmp("show");
    let store = ConfigStore::new(&root, 21);
    let (v1, _) = versions();
    let sha = sha256_hex(&v1);
    store.install(&item(&sha), &v1).unwrap();
    assert_eq!(store.list().len(), 1, "默认是上桌的");

    // 只改清单里的一行：正文不动、哈希不变，但桌上就不见了。
    let mut hidden = item(&sha);
    hidden.show = Some(false);
    store.install(&hidden, &v1).unwrap();
    assert!(store.list().is_empty());
    assert!(store.effective("undercover").is_some(), "藏起来不等于没装");

    let mut shown = item(&sha);
    shown.show = Some(true);
    store.install(&shown, &v1).unwrap();
    assert_eq!(store.list().len(), 1);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn install_then_serve_from_cache() {
    let root = tmp("basic");
    let store = ConfigStore::new(&root, 20);
    let (v1, _) = versions();
    let sha = sha256_hex(&v1);

    assert_eq!(store.effective_source("undercover"), "none", "还没下拉过，就没有玩法");
    store.install(&item(&sha), &v1).unwrap();
    assert_eq!(store.effective_source("undercover"), "cache");
    assert_eq!(store.effective("undercover").unwrap().id, "undercover");
    assert_eq!(store.installed("undercover").unwrap().0, &sha[..8]);

    // 重复安装同一份：不该把 current 挤到 prev，也不该报错。
    store.install(&item(&sha), &v1).unwrap();
    assert_eq!(store.effective_source("undercover"), "cache");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn hash_mismatch_never_touches_current() {
    let root = tmp("hash");
    let store = ConfigStore::new(&root, 20);
    let (v1, v2) = versions();
    store.install(&item(&sha256_hex(&v1)), &v1).unwrap();
    let before = store.effective("undercover").unwrap().content_hash();

    let err = store
        .install(&item(&sha256_hex(&v1)), &v2) // 声称是 v1，实际给了 v2
        .unwrap_err();
    assert!(matches!(err, InstallError::HashMismatch { .. }), "{err}");
    assert_eq!(
        store.effective("undercover").unwrap().content_hash(),
        before,
        "校验失败不能影响正在用的那份"
    );
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn invalid_config_is_rejected_and_previous_survives() {
    let root = tmp("invalid");
    let store = ConfigStore::new(&root, 20);
    let (v1, _) = versions();
    store.install(&item(&sha256_hex(&v1)), &v1).unwrap();
    let before = store.effective("undercover").unwrap().content_hash();

    // 合法 JSON、但 schema 号不是 2，靠静态校验挡住。
    let broken = String::from_utf8(v1.clone())
        .unwrap()
        .replacen("\"schema\": 2", "\"schema\": 3", 1);
    assert!(broken.contains("\"schema\": 3"), "改动没生效，测试本身失效");
    let broken = broken.into_bytes();
    let err = store
        .install(&item(&sha256_hex(&broken)), &broken)
        .unwrap_err();
    assert!(matches!(err, InstallError::Invalid(_)), "{err}");
    assert_eq!(store.effective("undercover").unwrap().content_hash(), before);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn rollback_restores_previous_version() {
    let root = tmp("rollback");
    let store = ConfigStore::new(&root, 20);
    let (v1, v2) = versions();
    store.install(&item(&sha256_hex(&v1)), &v1).unwrap();
    let h1 = store.effective("undercover").unwrap().content_hash();
    store.install(&item(&sha256_hex(&v2)), &v2).unwrap();
    let h2 = store.effective("undercover").unwrap().content_hash();
    assert_ne!(h1, h2);

    assert!(store.rollback("undercover").unwrap());
    assert_eq!(store.effective("undercover").unwrap().content_hash(), h1);
    // 再回滚一次：只剩一版，应老实返回 false 而不是把指针搞坏。
    assert!(!store.rollback("undercover").unwrap());
    assert_eq!(store.effective("undercover").unwrap().content_hash(), h1);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn abi_gate_and_revocation_skip_install() {
    let root = tmp("gate");
    let store = ConfigStore::new(&root, 19);
    let (v1, _) = versions();
    let sha = sha256_hex(&v1);

    let mut too_new = item(&sha);
    too_new.min_abi = 21;
    assert_eq!(store.install(&too_new, &v1).unwrap_err(), InstallError::AbiTooOld);

    let mut revoked = item(&sha);
    revoked.revoked = true;
    assert_eq!(store.install(&revoked, &v1).unwrap_err(), InstallError::Revoked);

    assert_eq!(
        store.effective_source("undercover"),
        "none",
        "被跳过的条目不该凭空装出一份"
    );
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn sweep_keeps_only_current_and_previous() {
    let root = tmp("sweep");
    let store = ConfigStore::new(&root, 20);
    // 造三份互不相同的正文（都合法），装三次。
    let (v1, v2) = versions();
    let v3 = String::from_utf8(v1.clone())
        .unwrap()
        .replacen("\"stake\": 10", "\"stake\": 30", 1)
        .into_bytes();
    for body in [&v1, &v2, &v3] {
        store.install(&item(&sha256_hex(body)), body).unwrap();
    }
    let removed = store.sweep("undercover");
    assert_eq!(removed, 1, "三份只留两份，应删掉一份");
    assert_eq!(store.effective_source("undercover"), "cache");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn manifest_parsing_rejects_short_hash_and_unknown_schema() {
    let ok = r#"{"schema":1,"rev":7,"items":[
        {"id":"undercover","name":"谁是卧底","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"u.json"}
    ]}"#;
    let m = Manifest::parse(ok).unwrap();
    assert_eq!(m.rev, 7);
    assert_eq!(m.usable(19).len(), 1);

    let short = r#"{"schema":1,"rev":1,"items":[{"id":"x","sha256":"abc"}]}"#;
    assert!(Manifest::parse(short).is_err(), "短哈希不能放过");

    let bad_schema = r#"{"schema":9,"rev":1,"items":[]}"#;
    assert!(Manifest::parse(bad_schema).is_err(), "未知 schema 要拒");

    // revoked / min_abi 过高的条目不该出现在可用列表里。
    let gated = r#"{"schema":1,"rev":2,"items":[
        {"id":"a","sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","revoked":true},
        {"id":"b","sha256":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","min_abi":30},
        {"id":"c","sha256":"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"}
    ]}"#;
    let m = Manifest::parse(gated).unwrap();
    let ids: Vec<&str> = m.usable(20).iter().map(|i| i.id.as_str()).collect();
    assert_eq!(ids, vec!["c"]);
}

#[test]
fn prune_drops_only_ids_that_left_the_manifest() {
    let root = tmp("prune");
    let store = ConfigStore::new(&root, 21);
    let (v1, _) = versions();
    let sha = sha256_hex(&v1);

    store.install(&item(&sha), &v1).unwrap();
    // id 与正文不符会被拒，这里只造目录：直接写同名目录模拟"装过一份"。
    fs::create_dir_all(root.join("doudizhu")).unwrap();
    fs::write(root.join("doudizhu").join(format!("{sha}.json")), &v1).unwrap();
    fs::write(root.join("stray-file.txt"), b"x").unwrap();

    // 清单里还有 undercover：只删 doudizhu。
    let removed = store.prune(&["undercover".to_string()]);
    assert_eq!(removed, 1);
    assert!(root.join("undercover").exists(), "清单里还有的不能动");
    assert!(!root.join("doudizhu").exists());
    assert!(root.join("stray-file.txt").exists(), "非目录不碰");

    // 空清单：剩下的也清掉。
    let removed = store.prune(&[]);
    assert_eq!(removed, 1);
    assert!(!root.join("undercover").exists());
}
