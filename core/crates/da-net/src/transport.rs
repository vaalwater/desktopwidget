//! 连接抽象（DESIGN §8.6 / 支线 C0 第 1 步）。
//!
//! da-net 只依赖「一条能收发字节的双向连接」。默认实现是 TCP；
//! 没有路由器时，壳子把 AWDL / MultipeerConnectivity 的通道包成
//! `Box<dyn Stream>` 从 `Service::serve_stream` 塞进来，握手、口令、
//! 分块、ACK 全部复用同一套协议，不需要第二份实现。

use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::net::{IpAddr, TcpStream};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

/// 一条双向连接。实现方要保证 `read` 阻塞到有数据或超时。
pub trait Stream: Read + Write + Send {    /// 口令冷却是按 IP 记的；没有 IP 的通道（AWDL/MC）返回 `None`。
    fn peer_ip(&self) -> Option<IpAddr> {
        None
    }

    /// 建好之后设读写超时。不支持的通道直接忽略即可。
    fn set_timeouts(&mut self, _read: Duration, _write: Duration) -> io::Result<()> {
        Ok(())
    }

    /// 关 Nagle：游戏那边一帧一帧地发，攒包会让手感变差。
    fn set_nodelay(&mut self, _on: bool) -> io::Result<()> {
        Ok(())
    }

    /// 拆成读写两半用（一边阻塞读、一边写）。不能拆的通道返回 `Unsupported`。
    fn try_clone(&self) -> io::Result<Box<dyn Stream>> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "this channel cannot be cloned",
        ))
    }

    /// 让阻塞中的读尽快返回（对端已经不会再来数据时用）。
    fn close(&mut self) {}
}

impl Stream for TcpStream {
    fn peer_ip(&self) -> Option<IpAddr> {
        self.peer_addr().map(|a| a.ip()).ok()
    }

    fn set_timeouts(&mut self, read: Duration, write: Duration) -> io::Result<()> {
        self.set_read_timeout(Some(read))?;
        self.set_write_timeout(Some(write))
    }

    fn set_nodelay(&mut self, on: bool) -> io::Result<()> {
        // 必须写全路径：`self.set_nodelay` 会解析到 trait 自己，直接无限递归爆栈。
        TcpStream::set_nodelay(self, on)
    }

    fn try_clone(&self) -> io::Result<Box<dyn Stream>> {
        // 同上，这里不写全路径会调回自己。
        Ok(Box::new(TcpStream::try_clone(self)?))
    }

    fn close(&mut self) {
        let _ = self.shutdown(std::net::Shutdown::Both);
    }
}

/// 「按设备开一条连接」的工厂。TCP 时用不上（直接连地址），
/// 无路由器直连时由壳子提供：在同一条 MCSession 上开一条逻辑通道。
pub trait Connector: Send + Sync {
    fn open(&self, peer_id: &str) -> io::Result<Box<dyn Stream>>;
}

struct PipeState {
    buf: VecDeque<u8>,
    closed: bool,
}

type PipeShared = Arc<(Mutex<PipeState>, Condvar)>;

/// 进程内的一条双向管道，用来在没有真网卡时跑同一套帧协议。
///
/// 现在的用途是测试；接 MC 时，壳子那边也会是「收到字节塞进来、要发字节取出去」
/// 的同一形状，所以这里先把语义跑通。
pub struct PipeEnd {
    local: PipeShared,
    remote: PipeShared,
    timeout: Option<Duration>,
}

impl PipeEnd {
    fn new(local: PipeShared, remote: PipeShared) -> Self {
        Self {
            local,
            remote,
            timeout: None,
        }
    }

    fn take_deadline(&self) -> Option<Instant> {
        self.timeout.map(|d| Instant::now() + d)
    }
}

/// 造一对互通的管道；写进一端，从另一端读到。
pub fn pipe() -> (PipeEnd, PipeEnd) {
    let a: PipeShared = Arc::new((Mutex::new(PipeState { buf: VecDeque::new(), closed: false }), Condvar::new()));
    let b: PipeShared = Arc::new((Mutex::new(PipeState { buf: VecDeque::new(), closed: false }), Condvar::new()));
    (PipeEnd::new(a.clone(), b.clone()), PipeEnd::new(b, a))
}

impl Read for PipeEnd {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        let deadline = self.take_deadline();
        let (lock, cv) = &*self.local;
        let mut st = lock.lock().unwrap();
        loop {
            if !st.buf.is_empty() {
                let n = out.len().min(st.buf.len());
                for slot in out.iter_mut().take(n) {
                    *slot = st.buf.pop_front().unwrap();
                }
                return Ok(n);
            }
            if st.closed {
                return Ok(0);
            }
            st = match deadline {
                Some(d) => {
                    let now = Instant::now();
                    if now >= d {
                        return Err(io::Error::new(io::ErrorKind::WouldBlock, "read timeout"));
                    }
                    let (guard, res) = cv.wait_timeout(st, d - now).unwrap();
                    if res.timed_out() && guard.buf.is_empty() {
                        return Err(io::Error::new(io::ErrorKind::WouldBlock, "read timeout"));
                    }
                    guard
                }
                None => cv.wait(st).unwrap(),
            };
        }
    }
}

impl Write for PipeEnd {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        let (lock, cv) = &*self.remote;
        let mut st = lock.lock().unwrap();
        if st.closed {
            return Err(io::Error::new(io::ErrorKind::BrokenPipe, "pipe closed"));
        }
        st.buf.extend(data.iter().copied());
        cv.notify_all();
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl Stream for PipeEnd {
    fn set_timeouts(&mut self, read: Duration, _write: Duration) -> io::Result<()> {
        self.timeout = Some(read);
        Ok(())
    }

    /// 读写两半共享同一对缓冲：和真实通道（TCP / 直连）的语义一致。
    fn try_clone(&self) -> io::Result<Box<dyn Stream>> {
        Ok(Box::new(PipeEnd {
            local: self.local.clone(),
            remote: self.remote.clone(),
            timeout: self.timeout,
        }))
    }

    fn close(&mut self) {
        let (lock, cv) = &*self.local;
        lock.lock().unwrap().closed = true;
        cv.notify_all();
        let (lock, cv) = &*self.remote;
        lock.lock().unwrap().closed = true;
        cv.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{read_frame, write_frame, Frame};

    /// 管道里跑的是同一套帧协议：写 Frame 进去，读出来还是 Frame。
    #[test]
    fn pipe_carries_frames() {
        let (mut a, mut b) = pipe();
        a.set_timeouts(Duration::from_millis(500), Duration::from_millis(500))
            .unwrap();
        b.set_timeouts(Duration::from_millis(500), Duration::from_millis(500))
            .unwrap();

        let frame = Frame::Bye(crate::protocol::Bye {
            ok: true,
            sha256_ok: true,
        });
        write_frame(&mut a, &frame).unwrap();
        let got = read_frame(&mut b).unwrap();
        match got {
            Frame::Bye(b) => {
                assert!(b.ok);
                assert!(b.sha256_ok);
            }
            other => panic!("unexpected frame: {other:?}"),
        }
    }

    /// 没数据时要按超时返回，不能把调用线程挂死。
    #[test]
    fn pipe_read_times_out() {
        let (mut a, _b) = pipe();
        a.set_timeouts(Duration::from_millis(120), Duration::from_millis(120))
            .unwrap();
        let mut buf = [0u8; 4];
        let start = Instant::now();
        let err = a.read(&mut buf).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::WouldBlock);
        assert!(start.elapsed() >= Duration::from_millis(100));
    }

    /// 对端关闭后要读到 EOF，而不是一直等。
    #[test]
    fn pipe_reads_eof_after_close() {
        let (mut a, mut b) = pipe();
        b.close();
        let mut buf = [0u8; 4];
        assert_eq!(a.read(&mut buf).unwrap(), 0);
    }
}
