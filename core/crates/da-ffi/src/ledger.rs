//! 共享台账 FFI。
//!
//! 一门心思只做一件事：把 `da_app::Core` 的台账方法包成「传字符串、回 JSON」。
//! Swift 侧不解析协议、不算状态文案、不碰时钟——所有规则都在 Rust 里。
//!
//! 每个写操作都直接返回刷新后的整页 JSON，壳子拿到就整页替换，
//! 不做增量 diff：台账是几百行的量级，一次全量反而最省心。

use std::ffi::{c_char, CStr};

use crate::transfer_session::DaTransferSession;

unsafe fn arg<'a>(p: *const c_char) -> &'a str {
    if p.is_null() {
        ""
    } else {
        unsafe { CStr::from_ptr(p) }.to_str().unwrap_or("")
    }
}

/// 把 JSON 写进调用方的缓冲。
///
/// 返回值约定（两个壳都按这个来）：
/// `0` 成功；`> 0` 缓冲不够，返回的是**需要的字节数（含结尾 0）**；
/// `< 0` 参数或内部错误。
///
/// 早先不够时截断到 `cap-1` 也返回 0：Swift 拿到半截 JSON 解不出来，
/// 界面上只是「列表空了」，查都没法查。现在宁可一个字不写，把长度带回去。
fn write_out(text: &str, out: *mut c_char, cap: usize) -> i32 {
    if out.is_null() {
        return -1;
    }
    let bytes = text.as_bytes();
    let need = bytes.len() + 1;
    if cap < need {
        return need.min(i32::MAX as usize) as i32;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, bytes.len());
        *out.add(bytes.len()) = 0;
    }
    0
}

/// 台账列表 + 回收站。返回 JSON。
#[no_mangle]
pub extern "C" fn da_ledger_list(
    session: *mut DaTransferSession,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    write_out(&session.core.ledger_list_json(), out, cap)
}

/// 一本台账的完整视图。返回 JSON。
#[no_mangle]
pub extern "C" fn da_ledger_detail(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    write_out(
        &session.core.ledger_detail_json(unsafe { arg(ledger_id) }),
        out,
        cap,
    )
}

/// 分享弹层的设备列表（全部连接过的设备，带在线标记）。返回 JSON。
#[no_mangle]
pub extern "C" fn da_ledger_peers(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    write_out(
        &session.core.ledger_peers_json(unsafe { arg(ledger_id) }),
        out,
        cap,
    )
}

#[no_mangle]
pub extern "C" fn da_ledger_create(
    session: *mut DaTransferSession,
    title: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    write_out(&session.core.ledger_create(unsafe { arg(title) }), out, cap)
}

#[no_mangle]
pub extern "C" fn da_ledger_add_row(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    text: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session
        .core
        .ledger_add_row(unsafe { arg(ledger_id) }, unsafe { arg(text) });
    write_out(&json, out, cap)
}

#[no_mangle]
pub extern "C" fn da_ledger_set_row(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    row_id: *const c_char,
    text: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session.core.ledger_set_row(
        unsafe { arg(ledger_id) },
        unsafe { arg(row_id) },
        unsafe { arg(text) },
    );
    write_out(&json, out, cap)
}

/// `color` 传空串取消高亮。
#[no_mangle]
pub extern "C" fn da_ledger_set_row_color(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    row_id: *const c_char,
    color: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session.core.ledger_set_row_color(
        unsafe { arg(ledger_id) },
        unsafe { arg(row_id) },
        unsafe { arg(color) },
    );
    write_out(&json, out, cap)
}

#[no_mangle]
pub extern "C" fn da_ledger_remove_row(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    row_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session
        .core
        .ledger_remove_row(unsafe { arg(ledger_id) }, unsafe { arg(row_id) });
    write_out(&json, out, cap)
}

#[no_mangle]
pub extern "C" fn da_ledger_restore_row(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    row_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session
        .core
        .ledger_restore_row(unsafe { arg(ledger_id) }, unsafe { arg(row_id) });
    write_out(&json, out, cap)
}

/// 邀请共享。`peer_ids` 是逗号分隔的设备 id。
#[no_mangle]
pub extern "C" fn da_ledger_share(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    peer_ids: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let ledger_id = unsafe { arg(ledger_id) }.to_string();
    let ids: Vec<String> = unsafe { arg(peer_ids) }
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    // 名字从当前网上邻居里取；取不到就用 id 顶上，不影响功能。
    let names: std::collections::HashMap<String, String> = session
        .core
        .transfer_snapshot()
        .peers
        .iter()
        .map(|p| (p.id.clone(), p.name.clone()))
        .collect();
    let name_of = |id: &str| names.get(id).cloned().unwrap_or_else(|| id.to_string());
    let json = session.core.ledger_share(&ledger_id, &ids, &name_of);
    write_out(&json, out, cap)
}

#[no_mangle]
pub extern "C" fn da_ledger_unshare(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    peer_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session
        .core
        .ledger_unshare(unsafe { arg(ledger_id) }, unsafe { arg(peer_id) });
    write_out(&json, out, cap)
}

/// 删除台账：本机进回收站 7 天，对端物理删除。
#[no_mangle]
pub extern "C" fn da_ledger_delete(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    write_out(
        &session.core.ledger_delete(unsafe { arg(ledger_id) }),
        out,
        cap,
    )
}

/// 从回收站捞回一本台账。
#[no_mangle]
pub extern "C" fn da_ledger_restore_ledger(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    write_out(
        &session
            .core
            .ledger_restore_ledger(unsafe { arg(ledger_id) }),
        out,
        cap,
    )
}

/// 手动同步这一本（只对此刻在线的共同所有人）。返回 `{"ok":bool,"peers":n}`。
#[no_mangle]
pub extern "C" fn da_ledger_sync_now(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    write_out(
        &session.core.ledger_sync_now(unsafe { arg(ledger_id) }),
        out,
        cap,
    )
}

/// 处置冲突。`choice` = `mine` / `theirs` / `both`。
#[no_mangle]
pub extern "C" fn da_ledger_resolve(
    session: *mut DaTransferSession,
    ledger_id: *const c_char,
    conflict_id: *const c_char,
    choice: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session.core.ledger_resolve(
        unsafe { arg(ledger_id) },
        unsafe { arg(conflict_id) },
        unsafe { arg(choice) },
    );
    write_out(&json, out, cap)
}

/// 对一次表（台账页进前台时调）。返回有变化的台账 id 的 JSON 数组。
#[no_mangle]
pub extern "C" fn da_ledger_tick(
    session: *mut DaTransferSession,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let touched = session.core.ledger_tick();
    match serde_json::to_string(&touched) {
        Ok(json) => write_out(&json, out, cap),
        Err(_) => -1,
    }
}
