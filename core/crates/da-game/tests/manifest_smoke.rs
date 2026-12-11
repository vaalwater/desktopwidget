//! 线上清单和仓库里的配置正文必须对得上：哈希一变装不上，而这一步没人会在本地手动验。
//! 改了 `configs/v2/*.json` 之后重新生成清单，否则这条测试会直接红。

use std::path::PathBuf;

use da_game::config_store::{sha256_hex, ConfigStore, Manifest};

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../..")
        .canonicalize()
        .unwrap()
}

#[test]
fn published_manifest_matches_sample_configs() {
    let docs = repo_root().join("playcards");
    let text = std::fs::read_to_string(docs.join("index.json")).expect("缺 index.json");
    let manifest = Manifest::parse(&text).expect("清单解析失败");
    assert!(!manifest.items.is_empty());

    let tmp = std::env::temp_dir().join(format!("dg-manifest-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    let store = ConfigStore::new(&tmp, da_game::ABI_VERSION as u16);

    for item in manifest.usable(da_game::ABI_VERSION as u16) {
        let body = std::fs::read(docs.join(&item.url)).expect("清单指向的正文不存在");
        assert_eq!(sha256_hex(&body), item.sha256, "{} 的哈希与清单不一致", item.id);
        store.install(item, &body).unwrap_or_else(|e| panic!("{} 装不上: {e:?}", item.id));
    }
    // 装完这一遍，大厅里只该出现清单标了"上桌"的玩法。
    let visible = manifest
        .items
        .iter()
        .filter(|i| i.show.unwrap_or(true))
        .count();
    let ids: Vec<String> = store.list().into_iter().map(|(id, _)| id).collect();
    assert_eq!(ids.len(), visible, "上桌数量不对: {ids:?}");
    let _ = std::fs::remove_dir_all(&tmp);
}
