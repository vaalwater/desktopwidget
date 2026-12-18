//! 局域网卡牌游戏的 FFI（iOS 壳用）。
//!
//! 和 `transfer_session` 一样的口味：Swift 只拿不透明指针，状态一律序列化成 JSON 字符串，
//! 由壳子自己解析成 Swift 模型。房主与客户端分离，谁开局谁 `Host`，谁加入谁 `Client`。

use std::ffi::{c_char, c_void, CStr};
use std::path::PathBuf;
use std::sync::Mutex;

use da_game::config_store::{ConfigStore, InstallError, ManifestItem};
use da_game::room::now_ms;
use da_game::{room::Room, Client, GameConfig, Host, HostEvent, Msg};
use serde_json::Value;

/// 房主会话（内部一个线程跑 `Host`）。
pub struct DaGameHost {
    host: Host,
}

/// 参与者会话。`poll` 需要 &mut，包一层锁方便 Swift 在主线程反复调用。
pub struct DaGameClient {
    client: Mutex<Client>,
}

unsafe fn str_arg<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p) }.to_str().ok()
}

fn write_c_string(text: &str, out: *mut c_char, cap: usize) -> i32 {
    if out.is_null() || cap < 2 {
        return -1;
    }
    let bytes = text.as_bytes();
    let n = bytes.len().min(cap - 1);
    unsafe {
        for (i, byte) in bytes[..n].iter().enumerate() {
            *out.add(i) = *byte as c_char;
        }
        *out.add(n) = 0;
    }
    0
}

/// 房主用的规则配置：能用已下载的卧底配置派生出 v1 等价配置就用它，
/// 一份玩法都没装上时给个空壳——房间照样能开，只是开局会被大厅挡住。
fn host_config() -> GameConfig {
    config_store()
        .and_then(|s| {
            s.list()
                .into_iter()
                .find(|(id, c)| id == "undercover" && c.patterns.is_empty())
        })
        .and_then(|(_, v2)| GameConfig::from_v2(&v2).ok())
        .unwrap_or_else(|| {
            log::info!("还没有可用的卧底配置，先用空壳开房");
            GameConfig::stub()
        })
}

fn write_json(value: &Value, out: *mut c_char, cap: usize) -> i32 {
    match serde_json::to_string(value) {
        Ok(text) => write_c_string(&text, out, cap),
        Err(e) => {
            log::warn!("game json 序列化失败: {e}");
            -1
        }
    }
}

/// 内置玩法列表：`[{"id":"undercover","name":"谁是卧底","players":[3,8]}]`。
/// `out` 不够大时返回所需字节数（负值），壳子据此扩容再来一次。
#[no_mangle]
pub extern "C" fn da_game_games(out: *mut c_char, cap: usize) -> i32 {
    // 只列本机配置目录里已安装的玩法（服务端下发的）。包里不再带玩法内容，
    // 所以没下过就返回空数组，界面上也就没有可选项。
    let list = config_store()
        .map(|s| s.list())
        .unwrap_or_default()
        .iter()
        .map(|(id, cfg)| {
            serde_json::json!({
                "id": id,
                "name": cfg.name,
                "subtitle": cfg.subtitle,
                "min": cfg.players.min,
                "max": cfg.players.max,
                "playable": da_game::room::config_playable(&cfg),
                "intro": {
                    "one_line": cfg.intro.one_line,
                    "steps": cfg.intro.steps,
                    "tips": cfg.intro.tips,
                    "ranks": cfg.intro.ranks,
                },
            })
        })
        .collect::<Vec<_>>();
    let text = match serde_json::to_string(&Value::Array(list)) {
        Ok(t) => t,
        Err(_) => return -1,
    };
    if out.is_null() || text.len() + 1 > cap {
        return -(text.len() as i32 + 1);
    }
    write_c_string(&text, out, cap)
}

/// 按配置目录刷新房主的玩法表（设置里装完/回滚后调一次）。返回本机玩法数量。
#[no_mangle]
pub extern "C" fn da_game_host_load_games(host: *mut DaGameHost) -> i32 {
    let Some(host) = (unsafe { host.as_ref() }) else {
        return -1;
    };
    let games = config_store().map(|s| s.list()).unwrap_or_default();
    let n = games.len() as i32;
    host.host.set_games(games);
    n
}

/// 大厅里换玩法（id 来自 `da_game_games`）。0 成功；-1 参数错；-2 房间局中/未知玩法（看 snapshot.errors）。
#[no_mangle]
pub extern "C" fn da_game_host_select_game(host: *mut DaGameHost, id: *const c_char) -> i32 {
    let Some(host) = (unsafe { host.as_ref() }) else {
        return -1;
    };
    let Some(id) = (unsafe { str_arg(id) }) else {
        return -1;
    };
    // 命令是异步投递的，结果走下一帧 snapshot 的 `notice`。
    host.host.select_game(id);
    0
}

// ---------------- 玩法配置下发 ----------------

/// 配置缓存根目录；壳子启动时给一次（iOS 放 Application Support 下）。
static CONFIG_ROOT: Mutex<Option<PathBuf>> = Mutex::new(None);

fn config_store() -> Option<ConfigStore> {
    let root = CONFIG_ROOT.lock().ok()?.clone()?;
    Some(ConfigStore::new(root, da_game::ABI_VERSION as u16))
}

fn config_err_code(e: &InstallError) -> i32 {
    match e {
        InstallError::AbiTooOld => -2,
        InstallError::Revoked => -3,
        InstallError::HashMismatch { .. } => -4,
        InstallError::Invalid(_) => -5,
        InstallError::Io(_) => -6,
    }
}

/// 设置配置缓存目录。0 成功，-1 参数错。
#[no_mangle]
pub extern "C" fn da_game_config_set_root(path: *const c_char) -> i32 {
    // 传 NULL 表示清空（测试与"退出登录/清缓存"用）。
    if path.is_null() {
        let Ok(mut guard) = CONFIG_ROOT.lock() else {
            return -1;
        };
        *guard = None;
        return 0;
    }
    let Some(p) = (unsafe { str_arg(path) }) else {
        return -1;
    };
    let Ok(mut guard) = CONFIG_ROOT.lock() else {
        return -1;
    };
    *guard = Some(PathBuf::from(p));
    0
}

/// 安装一份配置：`sha256` 必须与 `bytes` 一致，校验不过不会覆盖现有版本。
///
/// 0 成功；-1 参数错；-2 App 太老；-3 已下架；-4 哈希不符；-5 校验不过；-6 落盘失败；
/// -7 没设缓存目录。
#[no_mangle]
pub extern "C" fn da_game_config_install(
    id: *const c_char,
    sha256: *const c_char,
    name: *const c_char,
    min_abi: u16,
    show: i32,
    bytes: *const u8,
    len: usize,
) -> i32 {
    let (Some(id), Some(sha256)) = (unsafe { str_arg(id) }, unsafe { str_arg(sha256) }) else {
        return -1;
    };
    if bytes.is_null() {
        return -1;
    }
    let Some(store) = config_store() else {
        return -7;
    };
    let body = unsafe { std::slice::from_raw_parts(bytes, len) };
    let item = ManifestItem {
        id: id.to_string(),
        name: (unsafe { str_arg(name) }).unwrap_or("").to_string(),
        sha256: sha256.to_string(),
        url: String::new(),
        min_abi,
        revoked: false,
        // -1 = 清单没表态，退回正文自己的 show
        show: match show {
            0 => Some(false),
            1 => Some(true),
            _ => None,
        },
    };
    match store.install(&item, body) {
        Ok(_) => 0,
        Err(e) => config_err_code(&e),
    }
}

/// 回滚到上一份：1 成功，0 没有上一份，-1 失败。
#[no_mangle]
pub extern "C" fn da_game_config_rollback(id: *const c_char) -> i32 {
    let Some(id) = (unsafe { str_arg(id) }) else {
        return -1;
    };
    let Some(store) = config_store() else {
        return -1;
    };
    match store.rollback(id) {
        Ok(true) => 1,
        Ok(false) => 0,
        Err(_) => -1,
    }
}

/// 清单里已经没有的 id：把缓存目录整个删掉，返回删掉的个数。
///
/// `ids_json` 是当前清单里所有 id 的 JSON 数组（含 revoked 的）。
/// 0 及以上 = 删掉的个数；-1 参数错；-7 没设缓存目录。
#[no_mangle]
pub extern "C" fn da_game_config_prune(ids_json: *const c_char) -> i32 {
    let Some(text) = (unsafe { str_arg(ids_json) }) else {
        return -1;
    };
    let Ok(ids) = serde_json::from_str::<Vec<String>>(text) else {
        return -1;
    };
    let Some(store) = config_store() else {
        return -7;
    };
    store.prune(&ids) as i32
}

/// 当前来源写 "cache" / "builtin"。
#[no_mangle]
pub extern "C" fn da_game_config_source(id: *const c_char, out: *mut c_char, cap: usize) -> i32 {
    let Some(id) = (unsafe { str_arg(id) }) else {
        return -1;
    };
    let source = config_store()
        .map(|s| s.effective_source(id))
        .unwrap_or("unknown");
    write_c_string(source, out, cap)
}

/// 已安装版本前 8 位哈希；没有缓存写空串。
#[no_mangle]
pub extern "C" fn da_game_config_sha8(id: *const c_char, out: *mut c_char, cap: usize) -> i32 {
    let Some(id) = (unsafe { str_arg(id) }) else {
        return -1;
    };
    let sha = config_store()
        .and_then(|s| s.installed(id).map(|(sha, _)| sha))
        .unwrap_or_default();
    write_c_string(&sha, out, cap)
}

// ---------------- 房主 ----------------

/// 开房。`port` 传 0 用系统分配；`name` 是房主自己的昵称。失败返回 NULL。
#[no_mangle]
pub extern "C" fn da_game_host_new(name: *const c_char, port: u16) -> *mut DaGameHost {
    crate::init_log();
    let Some(name) = (unsafe { str_arg(name) }) else {
        return std::ptr::null_mut();
    };
    // 房主配置不再随包：能用已下载的卧底配置派生出来，就派生出 v1 等价配置；
    // 一份玩法都没装上时给个空壳，房间还能开，只是开局会被大厅挡住。
    let cfg = host_config();
    let addr = format!("0.0.0.0:{port}");
    match Host::spawn(cfg, name, &addr) {
        Ok(host) => {
            if let Some(store) = config_store() {
                host.set_games(store.list());
            }
            Box::into_raw(Box::new(DaGameHost { host }))
        }
        Err(e) => {
            log::warn!("开房失败: {e}");
            std::ptr::null_mut()
        }
    }
}

/// 纯直连恢复：房间码与座位照搬，但不绑 TCP，客人由直连通道推入。
#[no_mangle]
pub extern "C" fn da_game_host_restore_direct(
    name: *const c_char,
    path: *const c_char,
) -> *mut DaGameHost {
    let Some(room) = (unsafe { restore_room(name, path) }) else {
        return std::ptr::null_mut();
    };
    match Host::resume_direct(room) {
        Ok(host) => {
            if let Some(store) = config_store() {
                host.set_games(store.list());
            }
            Box::into_raw(Box::new(DaGameHost { host }))
        }
        Err(e) => {
            log::warn!("直连恢复房间失败: {e}");
            std::ptr::null_mut()
        }
    }
}

/// 纯直连开房：不绑 TCP（无路由器直连时没有 IP 可绑），客人一律由
/// `da_game_host_serve_direct` 推进来。`da_game_host_port` 报 0。
#[no_mangle]
pub extern "C" fn da_game_host_new_direct(name: *const c_char) -> *mut DaGameHost {
    let Some(name) = (unsafe { str_arg(name) }) else {
        return std::ptr::null_mut();
    };
    let cfg = host_config();
    match Host::spawn_direct(cfg, name) {
        Ok(host) => {
            if let Some(store) = config_store() {
                host.set_games(store.list());
            }
            Box::into_raw(Box::new(DaGameHost { host }))
        }
        Err(e) => {
            log::warn!("直连开房失败: {e}");
            std::ptr::null_mut()
        }
    }
}

/// 把房间快照写到文件；房主 app 被杀前/关键变化时都调一次。
#[no_mangle]
pub extern "C" fn da_game_host_save(host: *mut DaGameHost, path: *const c_char) -> i32 {
    let Some(h) = (unsafe { host.as_ref() }) else {
        return -1;
    };
    let Some(path) = (unsafe { str_arg(path) }) else {
        return -1;
    };
    h.host.save(path);
    0
}

/// 读快照并还原成房间（房间码、座位、局内状态都照搬）。
unsafe fn restore_room(name: *const c_char, path: *const c_char) -> Option<Room> {
    let name = unsafe { str_arg(name) }?;
    let path = unsafe { str_arg(path) }?;
    let text = std::fs::read_to_string(&path).ok()?;
    let snap = serde_json::from_str::<Value>(&text).ok()?;
    match Room::restore(host_config(), snap, name, now_ms()) {
        Ok(r) => Some(r),
        Err(e) => {
            log::warn!("恢复房间失败: {e}");
            None
        }
    }
}

/// 从快照文件恢复房间，并在同一个端口上继续服务（房间码也照搬）。
#[no_mangle]
pub extern "C" fn da_game_host_restore(
    name: *const c_char,
    port: u16,
    path: *const c_char,
) -> *mut DaGameHost {
    let Some(room) = (unsafe { restore_room(name, path) }) else {
        return std::ptr::null_mut();
    };
    let addr = format!("0.0.0.0:{port}");
    match Host::resume(room, &addr) {
        Ok(host) => {
            if let Some(store) = config_store() {
                host.set_games(store.list());
            }
            Box::into_raw(Box::new(DaGameHost { host }))
        }
        Err(e) => {
            log::warn!("恢复房间时端口没开起来: {e}");
            std::ptr::null_mut()
        }
    }
}

/// 注入一条入站直连通道（对方经 AWDL 连到我）。和 TCP 连进来同等对待。
#[no_mangle]
pub extern "C" fn da_game_host_serve_direct(
    host: *mut DaGameHost,
    stream: *mut c_void,
    read_fn: crate::direct::DaDirectReadFn,
    write_fn: crate::direct::DaDirectWriteFn,
    close_fn: crate::direct::DaDirectCloseFn,
    free_fn: crate::direct::DaDirectFreeFn,
) -> i32 {
    crate::init_log();
    if host.is_null() || stream.is_null() {
        log::warn!(
            "游戏直连: 句柄为空 host_null={} stream_null={}",
            host.is_null(),
            stream.is_null()
        );
        return -1;
    }
    let Some(h) = (unsafe { host.as_ref() }) else {
        return -1;
    };
    h.host
        .push(crate::direct::wrap_stream(stream, read_fn, write_fn, close_fn, free_fn));
    log::info!("游戏直连: 通道已交给房主");
    0
}

#[no_mangle]
pub extern "C" fn da_game_host_free(host: *mut DaGameHost) {
    if host.is_null() {
        return;
    }
    // Safety: 指针来自 da_game_host_new 的 Box::into_raw，只释放一次。
    let mut boxed = unsafe { Box::from_raw(host) };
    boxed.host.shutdown();
}

/// 房间总分（credits）：0 表示按玩法默认（stake × 人数 × 3）自动算。
/// 只在开房/大厅阶段有效；开了局就锁定这一局的分池。
#[no_mangle]
pub extern "C" fn da_game_host_set_credits(host: *mut DaGameHost, total: i64) {
    if let Some(h) = unsafe { host.as_ref() } {
        h.host.set_credits(total);
    }
}

/// 每人初始积分：开局按这个发，之后按每局底分流动。大厅阶段设置。
#[no_mangle]
pub extern "C" fn da_game_host_set_start_credits(host: *mut DaGameHost, credits: i64) {
    if let Some(h) = unsafe { host.as_ref() } {
        h.host.set_start_credits(credits);
    }
}

/// 实际监听端口（发现包要广播这个）。
#[no_mangle]
pub extern "C" fn da_game_host_port(host: *mut DaGameHost) -> u16 {
    match unsafe { host.as_ref() } {
        Some(h) => h.host.port,
        None => 0,
    }
}

/// 6 位房间码。
#[no_mangle]
pub extern "C" fn da_game_host_code(host: *mut DaGameHost, out: *mut c_char, cap: usize) -> i32 {
    match unsafe { host.as_ref() } {
        Some(h) => write_c_string(&h.host.code, out, cap),
        None => -1,
    }
}

#[no_mangle]
pub extern "C" fn da_game_host_ready(host: *mut DaGameHost, ready: bool) -> i32 {
    match unsafe { host.as_ref() } {
        Some(h) => {
            h.host.set_ready(ready);
            0
        }
        None => -1,
    }
}

#[no_mangle]
pub extern "C" fn da_game_host_start(host: *mut DaGameHost) -> i32 {
    match unsafe { host.as_ref() } {
        Some(h) => {
            h.host.start_game();
            0
        }
        None => -1,
    }
}

/// 结算后回大厅，准备下一局。
#[no_mangle]
pub extern "C" fn da_game_host_reset(host: *mut DaGameHost) -> i32 {
    match unsafe { host.as_ref() } {
        Some(h) => {
            h.host.reset_room();
            0
        }
        None => -1,
    }
}

/// 房主自己的动作，例如 `{"act":"seen"}` / `{"act":"vote","target":2}`。
#[no_mangle]
pub extern "C" fn da_game_host_action(host: *mut DaGameHost, act_json: *const c_char) -> i32 {
    let Some(h) = (unsafe { host.as_ref() }) else {
        return -1;
    };
    let Some(text) = (unsafe { str_arg(act_json) }) else {
        return -1;
    };
    match serde_json::from_str::<Value>(text) {
        Ok(act) => {
            h.host.action(act);
            0
        }
        Err(e) => {
            log::warn!("动作 JSON 非法: {e}");
            -1
        }
    }
}

/// 房主视角的整房快照：`{code, port, phase, seats:[...], view:{...}, outcome:{...}}`。
#[no_mangle]
pub extern "C" fn da_game_host_snapshot(
    host: *mut DaGameHost,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(h) = (unsafe { host.as_ref() }) else {
        return -1;
    };
    let mut snap = h.host.snapshot();
    if let Some(obj) = snap.as_object_mut() {
        obj.insert("port".into(), Value::from(h.host.port));
        obj.insert("role".into(), Value::from("host"));
    }
    // 事件队列里的错误要能回到界面上，取完即丢。
    let mut errors: Vec<String> = Vec::new();
    while let Some(ev) = h.host.try_event() {
        match ev {
            HostEvent::Error(msg) => errors.push(msg),
            HostEvent::Rejected { reason } => errors.push(reason),
            _ => {}
        }
    }
    if let Some(obj) = snap.as_object_mut() {
        obj.insert("errors".into(), Value::from(errors));
    }
    write_json(&snap, out, cap)
}

// ---------------- 参与者 ----------------

/// `addr` 形如 `192.168.1.7:47121`，`code` 是房间码。失败返回 NULL（错误细节看日志）。
#[no_mangle]
pub extern "C" fn da_game_client_join(
    addr: *const c_char,
    code: *const c_char,
    name: *const c_char,
) -> *mut DaGameClient {
    crate::init_log();
    let (Some(addr), Some(code), Some(name)) =
        (unsafe { str_arg(addr) }, unsafe { str_arg(code) }, unsafe {
            str_arg(name)
        })
    else {
        return std::ptr::null_mut();
    };
    match Client::join(addr, code, name) {
        Ok(client) => Box::into_raw(Box::new(DaGameClient {
            client: Mutex::new(client),
        })),
        Err(e) => {
            log::warn!("加入房间失败: {e}");
            std::ptr::null_mut()
        }
    }
}

/// 同 `da_game_client_join`，但握手超时可调：扫网段时给 600–900ms，一间间试。
#[no_mangle]
pub extern "C" fn da_game_client_join_timeout(
    addr: *const c_char,
    code: *const c_char,
    name: *const c_char,
    timeout_ms: u32,
) -> *mut DaGameClient {
    crate::init_log();
    let (Some(addr), Some(code), Some(name)) = (
        unsafe { str_arg(addr) },
        unsafe { str_arg(code) },
        unsafe { str_arg(name) },
    ) else {
        return std::ptr::null_mut();
    };
    let timeout = std::time::Duration::from_millis(timeout_ms.clamp(100, 10_000) as u64);
    match Client::join_timeout(addr, code, name, timeout) {
        Ok(client) => Box::into_raw(Box::new(DaGameClient {
            client: Mutex::new(client),
        })),
        Err(e) => {
            log::warn!("加入房间失败（{addr}）: {e}");
            std::ptr::null_mut()
        }
    }
}

/// 按设备 id 加入：无路由器直连时没有 IP，通道由 `da_game_set_direct_connector` 给的工厂开。
#[no_mangle]
pub extern "C" fn da_game_client_join_peer(
    peer_id: *const c_char,
    code: *const c_char,
    name: *const c_char,
    timeout_ms: u32,
) -> *mut DaGameClient {
    crate::init_log();
    let (Some(peer_id), Some(code), Some(name)) = (
        unsafe { str_arg(peer_id) },
        unsafe { str_arg(code) },
        unsafe { str_arg(name) },
    ) else {
        return std::ptr::null_mut();
    };
    let timeout = std::time::Duration::from_millis(timeout_ms.clamp(100, 10_000) as u64);
    match Client::join_peer(peer_id, code, name, timeout) {
        Ok(client) => Box::into_raw(Box::new(DaGameClient {
            client: Mutex::new(client),
        })),
        Err(e) => {
            log::warn!("加入房间失败（直连 {peer_id}）: {e}");
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn da_game_client_free(client: *mut DaGameClient) {
    if client.is_null() {
        return;
    }
    // Safety: 指针来自 da_game_client_join 的 Box::into_raw，只释放一次。
    let boxed = unsafe { Box::from_raw(client) };
    {
        if let Ok(mut c) = boxed.client.lock() {
            c.bye();
        }
    }
    drop(boxed);
}

/// 自己的座位号。
#[no_mangle]
pub extern "C" fn da_game_client_seat(client: *mut DaGameClient) -> i32 {
    match unsafe { client.as_ref() } {
        Some(c) => c.client.lock().map(|c| c.seat as i32).unwrap_or(-1),
        None => -1,
    }
}

/// 规则配置原文（房主下发的那份，客户端本地判定也用同一份）。
#[no_mangle]
pub extern "C" fn da_game_client_config(
    client: *mut DaGameClient,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(c) = (unsafe { client.as_ref() }) else {
        return -1;
    };
    let cfg = c
        .client
        .lock()
        .map(|c| c.config.clone())
        .unwrap_or(Value::Null);
    write_json(&cfg, out, cap)
}

/// 拉一次网络。返回 0 = 有新视图（写进 `out`）；1 = 没有新消息；2 = 房间关了；-1 = 参数错。
///
/// 超时（200ms 内的空闲）在 Rust 侧消化掉，Swift 可以按帧率调，不会阻塞太久。
#[no_mangle]
pub extern "C" fn da_game_client_poll(
    client: *mut DaGameClient,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(c) = (unsafe { client.as_ref() }) else {
        return -1;
    };
    let Ok(mut c) = c.client.lock() else {
        return -1;
    };
    let msg = match c.poll() {
        Ok(m) => m,
        Err(e) => {
            log::warn!("轮询断开: {e}");
            return 2;
        }
    };
    match msg {
        Some(Msg::State { view, .. }) => {
            let mut value = view;
            if let Some(obj) = value.as_object_mut() {
                obj.insert("role".into(), Value::from("player"));
                obj.insert("seat".into(), Value::from(c.seat));
            }
            write_json(&value, out, cap)
        }
        Some(Msg::Lobby { seats, phase, game, .. }) => {
            let value = serde_json::json!({
                "role": "player",
                "seat": c.seat,
                "phase": phase,
                "seats": seats,
                "game": game,
            });
            write_json(&value, out, cap)
        }
        Some(Msg::Reseat { seat }) => {
            let value = serde_json::json!({"role":"player","seat":seat,"reseat":true});
            write_json(&value, out, cap)
        }
        Some(Msg::Event { ev, .. }) => {
            let value = serde_json::json!({"role":"player","seat":c.seat,"notice":ev});
            write_json(&value, out, cap)
        }
        Some(Msg::Bye { reason }) => {
            let value = serde_json::json!({"role":"player","bye":reason});
            write_json(&value, out, cap)
        }
        Some(_) => 1,
        None => 1,
    }
}

/// 发一个动作：`{"act":"ready","ready":true}` / `{"act":"seen"}` / `{"act":"vote","target":1}`。
#[no_mangle]
pub extern "C" fn da_game_client_send(client: *mut DaGameClient, act_json: *const c_char) -> i32 {
    let Some(c) = (unsafe { client.as_ref() }) else {
        return -1;
    };
    let Some(text) = (unsafe { str_arg(act_json) }) else {
        return -1;
    };
    let Ok(act) = serde_json::from_str::<Value>(text) else {
        return -1;
    };
    let Ok(mut c) = c.client.lock() else {
        return -1;
    };
    match c.send(act) {
        Ok(()) => 0,
        Err(e) => {
            log::warn!("动作发送失败: {e}");
            -1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;
    use std::time::Duration;

    fn read(f: impl Fn(*mut c_char, usize) -> i32) -> String {
        let mut buf = vec![0 as c_char; 1 << 17];
        let rc = f(buf.as_mut_ptr(), buf.len());
        assert_eq!(rc, 0, "读 JSON 失败");
        unsafe { CStr::from_ptr(buf.as_ptr()) }
            .to_str()
            .unwrap()
            .to_string()
    }

    fn act(seat_json: &Value) -> Option<Value> {
        let kind = seat_json.pointer("/phase/kind")?.as_str()?.to_string();
        let seat = seat_json.pointer("/seat")?.as_u64()?;
        match kind.as_str() {
            "reveal" => {
                if seat_json.pointer("/self/seen")?.as_bool()? {
                    None
                } else {
                    Some(serde_json::json!({"act":"seen"}))
                }
            }
            "speak" => {
                if seat_json.pointer("/phase/speaker")?.as_u64()? == seat {
                    Some(serde_json::json!({"act":"speak_done"}))
                } else {
                    None
                }
            }
            "vote" => {
                if seat_json.pointer("/self/voted")?.as_bool()? {
                    return None;
                }
                let target = seat_json
                    .pointer("/table/alive")?
                    .as_array()?
                    .iter()
                    .filter_map(|v| v.as_u64())
                    .find(|s| *s != seat)?;
                Some(serde_json::json!({"act":"vote","target":target}))
            }
            _ => None,
        }
    }

    /// 配置根是进程内全局的，两个用例并行会互相把根指到对方刚删掉的目录。
    static TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn host_close_tells_everyone_bye() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = std::env::temp_dir().join(format!("da-ffi-bye-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let root = std::ffi::CString::new(dir.to_str().unwrap()).unwrap();
        assert_eq!(da_game_config_set_root(root.as_ptr()), 0);

        let host = da_game_host_new(c"房主".as_ptr(), 0);
        assert!(!host.is_null());
        let port = da_game_host_port(host);
        let code = read(|p, c| da_game_host_code(host, p, c));
        let addr = std::ffi::CString::new(format!("127.0.0.1:{port}")).unwrap();
        let code_c = std::ffi::CString::new(code).unwrap();
        let client = da_game_client_join(addr.as_ptr(), code_c.as_ptr(), c"客".as_ptr());
        assert!(!client.is_null());

        // 等握完手，再关房。
        let mut buf = [0 as std::os::raw::c_char; 64 * 1024];
        let mut hello = Value::Null;
        for _ in 0..60 {
            std::thread::sleep(Duration::from_millis(50));
            let rc = da_game_client_poll(client, buf.as_mut_ptr(), buf.len());
            if rc != 0 {
                continue;
            }
            hello = serde_json::from_str(unsafe { CStr::from_ptr(buf.as_ptr()) }.to_str().unwrap())
                .unwrap();
            if hello["seat"].as_i64().is_some() && hello["seat"].as_i64() != Some(0) {
                break;
            }
        }
        assert_ne!(hello, Value::Null, "客户端得先握上手");

        da_game_host_free(host);

        let mut bye = Value::Null;
        for _ in 0..60 {
            let rc = da_game_client_poll(client, buf.as_mut_ptr(), buf.len());
            if rc != 0 {
                std::thread::sleep(Duration::from_millis(50));
                continue;
            }
            let v: Value = serde_json::from_str(unsafe { CStr::from_ptr(buf.as_ptr()) }.to_str().unwrap())
                .unwrap();
            if v.get("bye").is_some() {
                bye = v;
                break;
            }
        }
        assert!(bye.get("bye").is_some(), "关房必须给客人一条 bye，实际收到 {bye}");
        da_game_client_free(client);
        let _ = da_game_config_set_root(std::ptr::null());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ffi_round_trip_plays_a_match() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // 玩法不再内置：先造一个配置根，把仓库里的卧底装进去，房主才能开局。
        let dir = std::env::temp_dir().join(format!("da-ffi-round-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let root = std::ffi::CString::new(dir.to_str().unwrap()).unwrap();
        assert_eq!(da_game_config_set_root(root.as_ptr()), 0);
        let text = da_game::fixtures::read_v2("undercover").into_bytes();
        let sha = da_game::config_store::sha256_hex(&text);
        let id = c"undercover";
        let sha_c = std::ffi::CString::new(sha.clone()).unwrap();
        let name = c"谁是卧底";
        assert_eq!(
            da_game_config_install(
                id.as_ptr(),
                sha_c.as_ptr(),
                name.as_ptr(),
                21,
                1,
                text.as_ptr(),
                text.len()
            ),
            0
        );

        let host = da_game_host_new(c"房主".as_ptr(), 0);
        assert!(!host.is_null());
        let port = da_game_host_port(host);
        assert!(port > 0);
        let code = read(|p, c| da_game_host_code(host, p, c));
        assert_eq!(code.len(), 6);

        let addr = format!("127.0.0.1:{port}");
        let mut clients = Vec::new();
        for name in [c"A".as_ptr(), c"B".as_ptr()] {
            let c = da_game_client_join(c"127.0.0.1".as_ptr(), c"000000".as_ptr(), name);
            // 上面故意用错码：应该连不上。
            assert!(c.is_null());
            let c = da_game_client_join(
                std::ffi::CString::new(addr.clone()).unwrap().as_ptr(),
                std::ffi::CString::new(code.clone()).unwrap().as_ptr(),
                name,
            );
            assert!(!c.is_null());
            clients.push(c);
        }

        // 等大厅里凑齐 3 人
        let mut lobby = Value::Null;
        for _ in 0..60 {
            std::thread::sleep(Duration::from_millis(50));
            let snap = read(|p, c| da_game_host_snapshot(host, p, c));
            lobby = serde_json::from_str(&snap).unwrap();
            if lobby["seats"].as_array().map(|a| a.len()).unwrap_or(0) == 3 {
                break;
            }
        }
        assert_eq!(
            lobby["seats"].as_array().map(|a| a.len()).unwrap_or(0),
            3,
            "两个客户端没进房: {lobby}"
        );

        for c in &clients {
            let ready = c"{\"act\":\"ready\",\"ready\":true}".as_ptr();
            assert_eq!(da_game_client_send(*c, ready), 0);
        }
        std::thread::sleep(Duration::from_millis(200));
        assert_eq!(da_game_host_start(host), 0);

        let mut outcome = Value::Null;
        let mut buf = vec![0 as c_char; 1 << 17];
        for _ in 0..400 {
            // 房主自己
            let snap = read(|p, c| da_game_host_snapshot(host, p, c));
            let snap: Value = serde_json::from_str(&snap).unwrap();
            if !snap["view"].is_null() {
                if let Some(a) = act(&snap["view"]) {
                    let text = serde_json::to_string(&a).unwrap();
                    let cs = std::ffi::CString::new(text).unwrap();
                    assert_eq!(da_game_host_action(host, cs.as_ptr()), 0);
                }
            }
            if !snap["outcome"].is_null() {
                outcome = snap["outcome"].clone();
                break;
            }

            // 两个客人
            for c in &clients {
                loop {
                    let rc = da_game_client_poll(*c, buf.as_mut_ptr(), buf.len());
                    if rc != 0 {
                        break;
                    }
                    let view: Value = serde_json::from_str(
                        unsafe { CStr::from_ptr(buf.as_ptr()) }.to_str().unwrap(),
                    )
                    .unwrap();
                    if let Some(a) = act(&view) {
                        let text = serde_json::to_string(&a).unwrap();
                        let cs = std::ffi::CString::new(text).unwrap();
                        assert_eq!(da_game_client_send(*c, cs.as_ptr()), 0);
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(30));
        }

        assert!(!outcome.is_null(), "FFI 这条链没走完一局");
        assert!(outcome["pair"]["a"].as_str().is_some());

        for c in clients {
            da_game_client_free(c);
        }
        da_game_host_free(host);
        da_game_config_set_root(std::ptr::null());
        let _ = std::fs::remove_dir_all(&dir);
    }
    #[test]
    fn config_install_and_rollback_over_c_abi() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        use da_game::config_store::sha256_hex;
        let dir = std::env::temp_dir().join(format!("da-ffi-cfg-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let root = std::ffi::CString::new(dir.to_str().unwrap()).unwrap();
        assert_eq!(da_game_config_set_root(root.as_ptr()), 0);

        // 先装一份合法配置
        let text = da_game::fixtures::read_v2("undercover").into_bytes();
        let sha = sha256_hex(&text);
        let id = std::ffi::CString::new("undercover").unwrap();
        let sha_c = std::ffi::CString::new(sha.clone()).unwrap();
        let name = std::ffi::CString::new("谁是卧底").unwrap();
        assert_eq!(
            da_game_config_install(id.as_ptr(), sha_c.as_ptr(), name.as_ptr(), 20, -1, text.as_ptr(), text.len()),
            0
        );

        let mut buf = [0 as c_char; 32];
        assert_eq!(da_game_config_source(id.as_ptr(), buf.as_mut_ptr(), buf.len()), 0);
        assert_eq!(unsafe { CStr::from_ptr(buf.as_ptr()) }.to_str().unwrap(), "cache");

        let mut sha8 = [0 as c_char; 16];
        assert_eq!(da_game_config_sha8(id.as_ptr(), sha8.as_mut_ptr(), sha8.len()), 0);
        assert_eq!(unsafe { CStr::from_ptr(sha8.as_ptr()) }.to_str().unwrap(), &sha[..8]);

        // 哈希对不上：装不进去，也不把现有版本顶掉
        assert_eq!(
            da_game_config_install(id.as_ptr(), sha_c.as_ptr(), name.as_ptr(), 20, -1, text.as_ptr(), text.len() - 1),
            -4
        );

        // 没有上一份时回滚返回 0
        assert_eq!(da_game_config_rollback(id.as_ptr()), 0);
        let _ = std::fs::remove_dir_all(&dir);
        // 这个全局根是同一进程里共享的：用完清掉，别让别的用例拿着一个已删目录开房。
        assert_eq!(da_game_config_set_root(std::ptr::null()), 0);
    }

    /// 房主开憋七，客人拿到的每一帧都该是 chain 的牌桌，不能被兜底成卧底。
    #[test]
    fn bieqi_guest_sees_chain_table() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = std::env::temp_dir().join(format!("da-ffi-chain-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let root = std::ffi::CString::new(dir.to_str().unwrap()).unwrap();
        assert_eq!(da_game_config_set_root(root.as_ptr()), 0);

        let raw = std::fs::read(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../playcards/bieqi.json"
        ))
        .expect("读 playcards/bieqi.json");
        let cfg: Value = serde_json::from_slice(&raw).unwrap();
        let id = std::ffi::CString::new(cfg["id"].as_str().unwrap()).unwrap();
        // 清单里的哈希：用同一条命令生成，省得在这引一个新依赖。
        let out = std::process::Command::new("shasum")
            .arg("-a")
            .arg("256")
            .arg(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../playcards/bieqi.json"))
            .output()
            .expect("跑 shasum");
        let sha = String::from_utf8_lossy(&out.stdout)
            .split_whitespace()
            .next()
            .expect("shasum 输出")
            .to_string();
        let sha_c = std::ffi::CString::new(sha).unwrap();
        let name_c = std::ffi::CString::new(cfg["name"].as_str().unwrap()).unwrap();
        let rc = da_game_config_install(
            id.as_ptr(),
            sha_c.as_ptr(),
            name_c.as_ptr(),
            22,
            1,
            raw.as_ptr(),
            raw.len(),
        );
        assert_eq!(rc, 0, "装配置失败：{rc}");

        let host = da_game_host_new(c"房主".as_ptr(), 0);
        assert!(!host.is_null());
        assert_eq!(da_game_host_select_game(host, id.as_ptr()), 0);
        let port = da_game_host_port(host);
        let code = read(|p, c| da_game_host_code(host, p, c));
        let addr = std::ffi::CString::new(format!("127.0.0.1:{port}")).unwrap();
        let code_c = std::ffi::CString::new(code).unwrap();
        let client = da_game_client_join(addr.as_ptr(), code_c.as_ptr(), c"客".as_ptr());
        assert!(!client.is_null());
        let ready = c"{\"act\":\"ready\",\"ready\":true}";
        let _ = da_game_client_send(client, ready.as_ptr());
        std::thread::sleep(Duration::from_millis(150));
        assert_eq!(da_game_host_start(host), 0);

        let mut kinds = Vec::new();
        let mut buf = [0 as std::os::raw::c_char; 1 << 16];
        for _ in 0..80 {
            std::thread::sleep(Duration::from_millis(40));
            let rc = da_game_client_poll(client, buf.as_mut_ptr(), buf.len());
            if rc != 0 {
                continue;
            }
            let v: Value = serde_json::from_str(unsafe { CStr::from_ptr(buf.as_ptr()) }.to_str().unwrap())
                .unwrap_or(Value::Null);
            if let Some(k) = v.get("kind").and_then(Value::as_str) {
                if kinds.last().map(|s: &String| s != k).unwrap_or(true) {
                    kinds.push(k.to_string());
                }
            }
            if kinds.contains(&"ladder".to_string()) {
                break;
            }
        }
        assert!(kinds.iter().any(|k| k == "ladder"), "客人收到的 kind：{kinds:?}");
        assert!(!kinds.iter().any(|k| k == "deduction"), "不该退回卧底：{kinds:?}");

        da_game_client_free(client);
        da_game_host_free(host);
        let _ = std::fs::remove_dir_all(&dir);
    }
    /// 房主开扑克，客人拿到的每一帧都该是扑克的牌桌，不能被兜底成卧底。
    #[test]
    fn poker_guest_sees_poker_table() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = std::env::temp_dir().join(format!("da-ffi-poker-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let root = std::ffi::CString::new(dir.to_str().unwrap()).unwrap();
        assert_eq!(da_game_config_set_root(root.as_ptr()), 0);

        let raw = std::fs::read(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../playcards/poker.json"
        ))
        .expect("读 playcards/poker.json");
        let cfg: Value = serde_json::from_slice(&raw).unwrap();
        let id = std::ffi::CString::new(cfg["id"].as_str().unwrap()).unwrap();
        // 清单里的哈希：用同一条命令生成，省得在这引一个新依赖。
        let out = std::process::Command::new("shasum")
            .arg("-a")
            .arg("256")
            .arg(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../playcards/poker.json"))
            .output()
            .expect("跑 shasum");
        let sha = String::from_utf8_lossy(&out.stdout)
            .split_whitespace()
            .next()
            .expect("shasum 输出")
            .to_string();
        let sha_c = std::ffi::CString::new(sha).unwrap();
        let name_c = std::ffi::CString::new(cfg["name"].as_str().unwrap()).unwrap();
        let rc = da_game_config_install(
            id.as_ptr(),
            sha_c.as_ptr(),
            name_c.as_ptr(),
            22,
            1,
            raw.as_ptr(),
            raw.len(),
        );
        assert_eq!(rc, 0, "装配置失败：{rc}");

        let host = da_game_host_new(c"房主".as_ptr(), 0);
        assert!(!host.is_null());
        assert_eq!(da_game_host_select_game(host, id.as_ptr()), 0);
        let port = da_game_host_port(host);
        let code = read(|p, c| da_game_host_code(host, p, c));
        let addr = std::ffi::CString::new(format!("127.0.0.1:{port}")).unwrap();
        let code_c = std::ffi::CString::new(code).unwrap();
        let client = da_game_client_join(addr.as_ptr(), code_c.as_ptr(), c"客".as_ptr());
        assert!(!client.is_null());
        let ready = c"{\"act\":\"ready\",\"ready\":true}";
        let _ = da_game_client_send(client, ready.as_ptr());
        std::thread::sleep(Duration::from_millis(150));
        assert_eq!(da_game_host_start(host), 0);

        let mut kinds = Vec::new();
        let mut buf = [0 as std::os::raw::c_char; 1 << 16];
        for _ in 0..80 {
            std::thread::sleep(Duration::from_millis(40));
            let rc = da_game_client_poll(client, buf.as_mut_ptr(), buf.len());
            if rc != 0 {
                continue;
            }
            let v: Value = serde_json::from_str(unsafe { CStr::from_ptr(buf.as_ptr()) }.to_str().unwrap())
                .unwrap_or(Value::Null);
            if let Some(k) = v.get("kind").and_then(Value::as_str) {
                if kinds.last().map(|s: &String| s != k).unwrap_or(true) {
                    kinds.push(k.to_string());
                }
            }
            if kinds.contains(&"poker".to_string()) {
                break;
            }
        }
        assert!(kinds.iter().any(|k| k == "poker"), "客人收到的 kind：{kinds:?}");
        assert!(!kinds.iter().any(|k| k == "deduction"), "不该退回卧底：{kinds:?}");

        da_game_client_free(client);
        da_game_host_free(host);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// 本机设备 id（身份公钥派生）。进房时随 HELLO 发给房主，
/// 房主据此认出「同一个人又连了一次」，不会让他占两个座位。
#[no_mangle]
pub extern "C" fn da_game_set_self_id(id: *const c_char) -> i32 {
    let Some(id) = (unsafe { str_arg(id) }) else {
        return -1;
    };
    da_game::net::set_self_id(id);
    0
}

/// 装上「按设备 id 开通道」的工厂。Swift 侧在直连服务起来后调一次。
#[no_mangle]
pub extern "C" fn da_game_set_direct_connector(
    ctx: *mut c_void,
    open_fn: crate::direct::DaDirectOpenFn,
    read_fn: crate::direct::DaDirectReadFn,
    write_fn: crate::direct::DaDirectWriteFn,
    close_fn: crate::direct::DaDirectCloseFn,
    free_fn: crate::direct::DaDirectFreeFn,
) -> i32 {
    da_game::net::set_connector(crate::direct::connector(
        ctx, open_fn, read_fn, write_fn, close_fn, free_fn,
    ));
    0
}