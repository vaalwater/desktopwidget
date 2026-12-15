//! 直连通道（AWDL / MultipeerConnectivity）的 C 回调桥。
//!
//! 两个壳（`DaTransferSession` / `DaShell`）都共用这里的实现：
//! 通道由 Swift 持有，Rust 只按字节读写，握手、口令、分块全走原协议。

use std::ffi::{c_char, c_void, CString};
use std::sync::Arc;
use std::io::{Error, ErrorKind, Read, Result, Write};

/// 读：>0 字节数，0 = 对端关闭，-1 = 暂无数据（超时），-2 = 出错。
pub type DaDirectReadFn = extern "C" fn(*mut c_void, *mut u8, i32) -> i32;
/// 写：>=0 实际写入字节数，<0 出错。
pub type DaDirectWriteFn = extern "C" fn(*mut c_void, *const u8, i32) -> i32;
pub type DaDirectCloseFn = extern "C" fn(*mut c_void);
/// 释放通道对象（Swift 侧 Unmanaged 的 release）。
pub type DaDirectFreeFn = extern "C" fn(*mut c_void);
/// 按 peer 开一条新通道：返回通道句柄，打不开返回 NULL。
pub type DaDirectOpenFn = extern "C" fn(*mut c_void, *const c_char) -> *mut c_void;

#[derive(Clone, Copy)]
pub(crate) struct DirectIO {
    pub read: DaDirectReadFn,
    pub write: DaDirectWriteFn,
    pub close: DaDirectCloseFn,
    pub free: DaDirectFreeFn,
}

// 回调本身无状态；句柄的线程安全由壳子保证。
unsafe impl Send for DirectIO {}
unsafe impl Sync for DirectIO {}

/// 通道句柄的所有权。壳子那边一条通道可以同时被「读线程」和「写路径」用，
/// 所以句柄要能被克隆：谁最后一个放手，谁负责调 free。
struct DirectHandle {
    stream: *mut c_void,
    io: DirectIO,
}

unsafe impl Send for DirectHandle {}
unsafe impl Sync for DirectHandle {}

impl Drop for DirectHandle {
    fn drop(&mut self) {
        (self.io.free)(self.stream);
    }
}

pub(crate) struct DirectStream {
    handle: Arc<DirectHandle>,
}

unsafe impl Send for DirectStream {}

impl DirectStream {
    pub(crate) fn wrap(
        stream: *mut c_void,
        read: DaDirectReadFn,
        write: DaDirectWriteFn,
        close: DaDirectCloseFn,
        free: DaDirectFreeFn,
    ) -> DirectStream {
        DirectStream {
            handle: Arc::new(DirectHandle {
                stream,
                io: DirectIO {
                    read,
                    write,
                    close,
                    free,
                },
            }),
        }
    }
}

impl Read for DirectStream {
    fn read(&mut self, out: &mut [u8]) -> Result<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        let cap = out.len().min(i32::MAX as usize) as i32;
        match (self.handle.io.read)(self.handle.stream, out.as_mut_ptr(), cap) {
            n if n > 0 => Ok(n as usize),
            0 => Ok(0),
            -1 => Err(Error::new(ErrorKind::WouldBlock, "direct read timeout")),
            _ => Err(Error::new(ErrorKind::Other, "direct read failed")),
        }
    }
}

impl Write for DirectStream {
    fn write(&mut self, data: &[u8]) -> Result<usize> {
        if data.is_empty() {
            return Ok(0);
        }
        let cap = data.len().min(i32::MAX as usize) as i32;
        let n = (self.handle.io.write)(self.handle.stream, data.as_ptr(), cap);
        if n < 0 {
            return Err(Error::new(ErrorKind::BrokenPipe, "direct write failed"));
        }
        Ok(n as usize)
    }

    fn flush(&mut self) -> Result<()> {
        Ok(())
    }
}

impl da_net::Stream for DirectStream {
    fn close(&mut self) {
        (self.handle.io.close)(self.handle.stream);
    }

    /// 同一条通道拆成读写两半：两半共享句柄，最后放手的那半负责 free。
    fn try_clone(&self) -> Result<Box<dyn da_net::Stream>> {
        Ok(Box::new(DirectStream {
            handle: self.handle.clone(),
        }))
    }
}

struct DirectConnector {
    ctx: *mut c_void,
    open: DaDirectOpenFn,
    io: DirectIO,
}

unsafe impl Send for DirectConnector {}
unsafe impl Sync for DirectConnector {}

impl da_net::Connector for DirectConnector {
    fn open(&self, peer_id: &str) -> Result<Box<dyn da_net::Stream>> {
        let c_id =
            CString::new(peer_id).map_err(|_| Error::new(ErrorKind::InvalidInput, "bad peer id"))?;
        let handle = (self.open)(self.ctx, c_id.as_ptr());
        if handle.is_null() {
            return Err(Error::new(
                ErrorKind::NotConnected,
                "direct channel unavailable",
            ));
        }
        Ok(Box::new(DirectStream::wrap(
            handle,
            self.io.read,
            self.io.write,
            self.io.close,
            self.io.free,
        )))
    }
}

/// 把一条入站通道交给服务：它会在这个线程池里按协议读完一条消息。
pub(crate) fn serve(
    service: &da_net::Service,
    stream: *mut c_void,
    read: DaDirectReadFn,
    write: DaDirectWriteFn,
    close: DaDirectCloseFn,
    free: DaDirectFreeFn,
) {
    service.serve_stream(Box::new(DirectStream::wrap(stream, read, write, close, free)));
}

/// 把一条入站通道包成通用连接，交给别的模块（聚会游戏）自己用。
pub(crate) fn wrap_stream(
    stream: *mut c_void,
    read: DaDirectReadFn,
    write: DaDirectWriteFn,
    close: DaDirectCloseFn,
    free: DaDirectFreeFn,
) -> Box<dyn da_net::Stream> {
    Box::new(DirectStream::wrap(stream, read, write, close, free))
}

/// 造一个「按 peer id 开通道」的工厂，不绑在具体服务上。
pub(crate) fn connector(
    ctx: *mut c_void,
    open: DaDirectOpenFn,
    read: DaDirectReadFn,
    write: DaDirectWriteFn,
    close: DaDirectCloseFn,
    free: DaDirectFreeFn,
) -> std::sync::Arc<dyn da_net::Connector> {
    std::sync::Arc::new(DirectConnector {
        ctx,
        open,
        io: DirectIO {
            read,
            write,
            close,
            free,
        },
    })
}

/// 装上出站工厂：发给某台设备时先经直连开通道，失败自动回落 TCP。
pub(crate) fn connect_via(
    service: &da_net::Service,
    ctx: *mut c_void,
    open: DaDirectOpenFn,
    read: DaDirectReadFn,
    write: DaDirectWriteFn,
    close: DaDirectCloseFn,
    free: DaDirectFreeFn,
) {
    service.set_connector(std::sync::Arc::new(DirectConnector {
        ctx,
        open,
        io: DirectIO {
            read,
            write,
            close,
            free,
        },
    }));
}
