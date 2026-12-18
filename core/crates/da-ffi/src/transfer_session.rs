//! 移动端（iOS）传输会话 FFI。
//!
//! macOS 的传输入口挂在 `DaShell` 上，而 iOS 不做 wgpu 渲染，
//! 所以单独开一个只持有 `da_app::Core` 的句柄，避免把 Metal 依赖带进手机包。

use std::ffi::{c_char, c_void, CStr};

use da_app::Core;

/// iOS 壳持有的传输会话。Swift 侧只拿不透明指针。
pub struct DaTransferSession {
    pub(crate) core: Core,
    event_cb: Option<DaEventCallback>,
    event_ctx: *mut c_void,
}

/// 状态变化回调：core 在任意线程上叫它，壳子自己切主线程。
pub type DaEventCallback = extern "C" fn(*mut c_void);

unsafe fn str_arg<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        None
    } else {
        unsafe { CStr::from_ptr(p) }.to_str().ok()
    }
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

/// 创建一个传输会话。失败返回 NULL。
#[no_mangle]
pub extern "C" fn da_transfer_session_new() -> *mut DaTransferSession {
    match Core::new() {
        Ok(core) => Box::into_raw(Box::new(DaTransferSession {
            core,
            event_cb: None,
            event_ctx: std::ptr::null_mut(),
        })),
        Err(err) => {
            log::warn!("da_transfer_session_new failed: {err}");
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn da_transfer_session_free(session: *mut DaTransferSession) {
    if !session.is_null() {
        // Safety: 指针来自 da_transfer_session_new 的 Box::into_raw，只释放一次。
        drop(unsafe { Box::from_raw(session) });
    }
}

/// 广播用的设备名（iOS 传 `UIDevice.current.name`）。0 成功，-1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_session_set_name(
    session: *mut DaTransferSession,
    name: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(name) = (unsafe { str_arg(name) }) else {
        return -1;
    };
    session.core.set_transfer_name(name);
    0
}

/// 注册状态变化回调，替代 1 秒一次的轮询。ctx 由壳子自己解释（Swift 侧是 Unmanaged 指针）。
/// 回调可能在任意线程触发，壳子负责切回主线程。0 成功，-1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_session_set_event_callback(
    session: *mut DaTransferSession,
    ctx: *mut c_void,
    cb: Option<DaEventCallback>,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    session.event_cb = cb;
    session.event_ctx = ctx;
    match cb {
        Some(cb) => {
            let addr = ctx as usize;
            session.core.set_transfer_on_change(Some(std::sync::Arc::new(move || unsafe {
                cb(addr as *mut c_void)
            })));
        }
        None => session.core.set_transfer_on_change(None),
    }
    0
}

/// 设置设备 id（由本机身份公钥派生，32 位十六进制）。须在 `da_transfer_session_start` 之前调用。
/// 0 成功，-1 参数或格式错。
#[no_mangle]
pub extern "C" fn da_transfer_session_set_device_id(
    session: *mut DaTransferSession,
    id: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(id) = (unsafe { str_arg(id) }) else {
        return -1;
    };
    session.core.set_transfer_device_id(id)
}

/// 幂等启动 UDP 发现 + TCP 接收。0 成功，-1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_session_start(session: *mut DaTransferSession) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    match session.core.start_transfer() {
        Ok(()) => 0,
        Err(e) => {
            log::warn!("da_transfer_session_start failed: {e}");
            -1
        }
    }
}

/// 完整界面状态 JSON。0 成功，-1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_session_snapshot(
    session: *mut DaTransferSession,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let snap = session.core.transfer_snapshot();
    match serde_json::to_string(&snap) {
        Ok(json) => write_c_string(&json, out, cap),
        Err(e) => {
            log::warn!("da_transfer_session_snapshot serialize failed: {e}");
            -1
        }
    }
}

/// 入队发送文件。返回 0 成功 / -1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_session_send(
    session: *mut DaTransferSession,
    peer_id_hex: *const c_char,
    path: *const c_char,
    code: *const c_char,
    note: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let (Some(peer), Some(path), Some(code)) = (
        unsafe { str_arg(peer_id_hex) },
        unsafe { str_arg(path) },
        unsafe { str_arg(code) },
    ) else {
        return -1;
    };
    let note = unsafe { str_arg(note) }
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    match session
        .core
        .transfer_send(peer, std::path::Path::new(path), code, note)
    {
        Ok(_) => 0,
        Err(e) => {
            log::warn!("da_transfer_session_send failed: {e}");
            -1
        }
    }
}

/// 入队发送纯文本。返回 0 成功 / -1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_session_send_text(
    session: *mut DaTransferSession,
    peer_id_hex: *const c_char,
    text: *const c_char,
    code: *const c_char,
    note: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let (Some(peer), Some(text), Some(code)) = (
        unsafe { str_arg(peer_id_hex) },
        unsafe { str_arg(text) },
        unsafe { str_arg(code) },
    ) else {
        return -1;
    };
    let note = unsafe { str_arg(note) }
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    match session.core.transfer_send_text(peer, text, code, note) {
        Ok(_) => 0,
        Err(e) => {
            log::warn!("da_transfer_session_send_text failed: {e}");
            -1
        }
    }
}

/// 删除一条消息（连同接收目录里的文件）。返回 0 成功 / -1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_session_delete_job(
    session: *mut DaTransferSession,
    job_id_hex: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(job_id) = (unsafe { str_arg(job_id_hex) }) else {
        return -1;
    };
    if session.core.transfer_delete_job(job_id) { 0 } else { -1 }
}

/// 「删除文件」：只删这一条的文件（文件列表里隐藏，聊天里显示「文件已删除」），
/// 消息记录保留。返回 0 成功 / -1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_session_clear_job_file(
    session: *mut DaTransferSession,
    job_id_hex: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(job_id) = (unsafe { str_arg(job_id_hex) }) else {
        return -1;
    };
    if session.core.transfer_clear_job_file(job_id) { 0 } else { -1 }
}

/// 外部文件入库（微信「用其它方式打开」/ 文件 App）。返回 0 成功 / -1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_session_ingest_file(
    session: *mut DaTransferSession,
    path: *const c_char,
    note: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(path) = (unsafe { str_arg(path) }) else {
        return -1;
    };
    let note = unsafe { str_arg(note) }
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    match session
        .core
        .transfer_ingest_file(std::path::Path::new(path), note)
    {
        Ok(_) => 0,
        Err(e) => {
            log::warn!("da_transfer_session_ingest_file failed: {e}");
            -1
        }
    }
}

/// 用口令验证并添加设备。返回 0 成功 / 1 口令错误 / 2 连接失败 / -1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_session_verify_peer(
    session: *mut DaTransferSession,
    peer_id_hex: *const c_char,
    code: *const c_char,
    group: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let (Some(peer), Some(code)) = (
        unsafe { str_arg(peer_id_hex) },
        unsafe { str_arg(code) },
    ) else {
        return -1;
    };
    let group = unsafe { str_arg(group) }
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "未分组".to_string());
    match session.core.transfer_verify_peer(peer, code, &group) {
        Ok(true) => 0,
        Ok(false) => 1,
        Err(e) => {
            let msg = e.to_string();
            log::warn!("da_transfer_session_verify_peer failed: {msg}");
            if msg.contains("口令") || msg.contains("拒绝") {
                1
            } else {
                2
            }
        }
    }
}

/// 从「我的设备」移除（附近仍可重新发现）。0 成功 / -1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_session_forget_peer(
    session: *mut DaTransferSession,
    peer_id_hex: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { str_arg(peer_id_hex) }) else {
        return -1;
    };
    session.core.transfer_forget_peer(peer);
    0
}

/// 改设备分组：0 成功 / -1 参数错或设备没配对。空字符串 = 移回「未分组」。
#[no_mangle]
pub extern "C" fn da_transfer_session_set_peer_group(
    session: *mut DaTransferSession,
    peer_id_hex: *const c_char,
    group: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { str_arg(peer_id_hex) }) else {
        return -1;
    };
    let group = unsafe { str_arg(group) }.unwrap_or("");
    match session.core.transfer_set_peer_group(peer, group) {
        Ok(()) => 0,
        Err(e) => {
            log::warn!("改分组失败: {e}");
            -1
        }
    }
}

/// 改设备备注：0 成功 / -1 参数错或设备没配对。空字符串 = 清掉备注。
#[no_mangle]
pub extern "C" fn da_transfer_session_set_peer_note(
    session: *mut DaTransferSession,
    peer_id_hex: *const c_char,
    note: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { str_arg(peer_id_hex) }) else {
        return -1;
    };
    let note = unsafe { str_arg(note) }.unwrap_or("");
    match session.core.transfer_set_peer_note(peer, note) {
        Ok(()) => 0,
        Err(e) => {
            log::warn!("改备注失败: {e}");
            -1
        }
    }
}

/// 立即广播一次在线心跳。0 成功 / -1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_session_announce(session: *mut DaTransferSession) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    session.core.transfer_announce();
    0
}

/// 告诉发现服务本机聚会端口（开房后设实际端口，散房设 0）。0 成功，-1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_session_set_game_port(
    session: *mut DaTransferSession,
    port: u16,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    session.core.set_game_port(port);
    0
}

/// 刷新本机口令，返回 1..10000；0 失败。
#[no_mangle]
pub extern "C" fn da_transfer_session_refresh_code(session: *mut DaTransferSession) -> u32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return 0;
    };
    match session.core.transfer_refresh_code() {
        Ok(code) => code.parse::<u32>().map(|n| n.max(1)).unwrap_or(1),
        Err(_) => 0,
    }
}

/// 读配对时存下的对方口令。0 成功，-1 没有/参数错。
#[no_mangle]
pub extern "C" fn da_transfer_session_peer_code(
    session: *mut DaTransferSession,
    peer_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(peer_id) = (unsafe { str_arg(peer_id) }) else {
        return -1;
    };
    match session.core.transfer_peer_code(peer_id) {
        Some(code) => write_c_string(&code, out, cap),
        None => -1,
    }
}

#[no_mangle]
pub extern "C" fn da_transfer_session_cancel(
    session: *mut DaTransferSession,
    job_id_hex: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(job) = (unsafe { str_arg(job_id_hex) }) else {
        return -1;
    };
    session.core.transfer_cancel(job);
    0
}

/// 重发一条失败的消息（沿用这条记录，不新增）。
/// 0 成功 / -1 失败（原因见 da_transfer_last_error）。
#[no_mangle]
pub extern "C" fn da_transfer_session_retry(
    session: *mut DaTransferSession,
    job_id_hex: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(job) = (unsafe { str_arg(job_id_hex) }) else {
        return -1;
    };
    match session.core.transfer_retry(job) {
        Ok(_) => {
            crate::shell::set_last_transfer_err(None);
            0
        }
        Err(e) => {
            crate::shell::set_last_transfer_err(Some(format!("{e:#}")));
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn da_transfer_session_clear_finished(session: *mut DaTransferSession) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    session.core.transfer_clear_finished();
    0
}

/// 收藏 / 取消收藏单条消息：0 成功，-1 参数错，-2 没找到。
#[no_mangle]
pub extern "C" fn da_transfer_session_set_favorite(
    session: *mut DaTransferSession,
    job_id_hex: *const c_char,
    favorite: i32,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(job) = (unsafe { str_arg(job_id_hex) }) else {
        return -1;
    };
    if session.core.transfer_set_favorite(job, favorite != 0) {
        0
    } else {
        -2
    }
}

/// 消息保留天数（0 = 永久）。
#[no_mangle]
pub extern "C" fn da_transfer_session_set_retention(
    session: *mut DaTransferSession,
    days: u32,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    session.core.transfer_set_retention(days);
    0
}

/// 清理 N 天前的消息；返回消息条数，removed_files 回传物理删除的文件数（可为 NULL）。
#[no_mangle]
pub extern "C" fn da_transfer_session_prune(
    session: *mut DaTransferSession,
    days: u32,
    removed_files: *mut u32,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let (msgs, files) = session.core.transfer_prune(days);
    if let Some(out) = unsafe { removed_files.as_mut() } {
        *out = files as u32;
    }
    msgs as i32
}

/// 自定义接收目录：0 成功，-1 参数错，-2 不可写。
#[no_mangle]
pub extern "C" fn da_transfer_session_set_receive_dir(
    session: *mut DaTransferSession,
    path: *const c_char,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let Some(path) = (unsafe { str_arg(path) }) else {
        return -1;
    };
    match session
        .core
        .set_transfer_receive_dir(std::path::PathBuf::from(path))
    {
        Ok(()) => 0,
        Err(e) => {
            log::warn!("da_transfer_session_set_receive_dir failed: {e}");
            -2
        }
    }
}

// ---------------------------------------------------------------------------
// 无路由器直连（AWDL / MultipeerConnectivity）的通道注入
// ---------------------------------------------------------------------------

pub use crate::direct::{
    DaDirectCloseFn, DaDirectFreeFn, DaDirectOpenFn, DaDirectReadFn, DaDirectWriteFn,
};

/// 本机设备 id（hex）。广播里带出去，对端据此上报「这台设备是谁」。
#[no_mangle]
pub extern "C" fn da_transfer_session_self_id(
    session: *mut DaTransferSession,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    let session = unsafe { &*session };
    let Some(service) = session.core.transfer() else {
        return -1;
    };
    write_c_string(&service.id(), out, cap)
}

/// 注入一条入站直连通道（对方经 AWDL 连到我）。0 成功，-1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_serve_direct(
    session: *mut DaTransferSession,
    stream: *mut c_void,
    read_fn: DaDirectReadFn,
    write_fn: DaDirectWriteFn,
    close_fn: DaDirectCloseFn,
    free_fn: DaDirectFreeFn,
) -> i32 {
    if session.is_null() || stream.is_null() {
        return -1;
    }
    let session = unsafe { &*session };
    let Some(service) = session.core.transfer() else {
        return -1;
    };
    crate::direct::serve(service, stream, read_fn, write_fn, close_fn, free_fn);
    0
}

/// 注入出站工厂：要发给某台设备时先经 AWDL 开通道，失败自动回落 TCP。
#[no_mangle]
pub extern "C" fn da_transfer_set_direct_connector(
    session: *mut DaTransferSession,
    ctx: *mut c_void,
    open_fn: DaDirectOpenFn,
    read_fn: DaDirectReadFn,
    write_fn: DaDirectWriteFn,
    close_fn: DaDirectCloseFn,
    free_fn: DaDirectFreeFn,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    let session = unsafe { &*session };
    let Some(service) = session.core.transfer() else {
        return -1;
    };
    crate::direct::connect_via(service, ctx, open_fn, read_fn, write_fn, close_fn, free_fn);
    0
}

/// 直连扫到的设备先登记一下，它才会出现在列表里。
#[no_mangle]
pub extern "C" fn da_transfer_register_direct_peer(
    session: *mut DaTransferSession,
    id: *const c_char,
    name: *const c_char,
    platform: *const c_char,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    let (Some(id), Some(name)) = (unsafe { str_arg(id) }, unsafe { str_arg(name) }) else {
        return -1;
    };
    let plat = unsafe { str_arg(platform) }
        .map(da_types::Platform::from_wire)
        .unwrap_or(da_types::Platform::Ios);
    let session = unsafe { &*session };
    let Some(service) = session.core.transfer() else {
        return -1;
    };
    service.register_direct_peer(id, name, plat);
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn null_session_calls_are_safe() {
        let null: *mut DaTransferSession = std::ptr::null_mut();
        assert_eq!(da_transfer_session_start(null), -1);
        let mut buf = [0 as c_char; 8];
        assert_eq!(
            da_transfer_session_snapshot(null, buf.as_mut_ptr(), buf.len()),
            -1
        );
        assert_eq!(
            da_transfer_session_send(
                null,
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null()
            ),
            -1
        );
        assert_eq!(
            da_transfer_session_send_text(
                null,
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null()
            ),
            -1
        );
        assert_eq!(da_transfer_session_refresh_code(null), 0);
        assert_eq!(da_transfer_session_cancel(null, std::ptr::null()), -1);
        assert_eq!(da_transfer_session_clear_finished(null), -1);
        assert_eq!(da_transfer_session_set_favorite(null, std::ptr::null(), 1), -1);
        assert_eq!(da_transfer_session_set_retention(null, 90), -1);
        assert_eq!(da_transfer_session_prune(null, 30, std::ptr::null_mut()), -1);
        assert_eq!(
            da_transfer_session_set_receive_dir(null, std::ptr::null()),
            -1
        );
        assert_eq!(da_transfer_session_set_name(null, std::ptr::null()), -1);
        da_transfer_session_free(null);
    }
}