//! 测试与示例用的配置夹具：从仓库文件读，不往二进制里塞配置。
//!
//! 应用运行时不走这里——玩法只从配置目录（服务端下发、本地缓存）来。

use crate::schema_v2::V2Config;

/// 读一份仓库里的 v2 配置正文。
pub fn read_v2(id: &str) -> String {
    // 唯一发布源就在仓库根的 `playcards/`，不再有第二份副本。
    let path = format!("{}/../../../playcards/{id}.json", env!("CARGO_MANIFEST_DIR"));
    std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("读不到 {path}: {e}"))
}

/// 解析一份仓库里的 v2 配置。
pub fn v2(id: &str) -> V2Config {
    V2Config::parse(&read_v2(id)).unwrap_or_else(|e| panic!("{id}.json 解析失败: {e:?}"))
}

/// 组装玩法表，给 `Room::set_games` 用。
pub fn v2_games(ids: &[&str]) -> Vec<(String, V2Config)> {
    ids.iter().map(|id| (id.to_string(), v2(id))).collect()
}
