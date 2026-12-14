//! 局域网传输：房主的 TCP 服务端与客户端会话。
//!
//! 帧格式与 `da-net` 一致：`u32(BE) 长度 | u8 类型 | JSON body`，类型段用 0x20–0x26。
//! 游戏用独立端口的监听器，发现包通过 `caps = ["game"]` + `game_port` 告知（见技术方案 §8.9 补充）。

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::sync::Arc;
use std::sync::Mutex;
use std::thread;
use std::time::Duration;

use serde_json::Value;

use crate::config::GameConfig;
use crate::room::{now_ms, Msg, Room, HEARTBEAT_MS};

pub const FRAME_GAME_HELLO: u8 = 0x20;
pub const FRAME_GAME_ACCEPT: u8 = 0x21;
pub const FRAME_GAME_STATE: u8 = 0x22;
pub const FRAME_GAME_CMD: u8 = 0x23;
pub const FRAME_GAME_BYE: u8 = 0x24;
pub const FRAME_GAME_PING: u8 = 0x25;
pub const FRAME_GAME_PONG: u8 = 0x26;
pub const MAX_BODY: usize = 256 * 1024;

fn kind_of(msg: &Msg) -> u8 {
    match msg {
        Msg::Hello { .. } => FRAME_GAME_HELLO,
        Msg::Accept { .. } => FRAME_GAME_ACCEPT,
        Msg::State { .. } | Msg::Lobby { .. } | Msg::Event { .. } | Msg::Reseat { .. } => {
            FRAME_GAME_STATE
        }
        Msg::Cmd { .. } => FRAME_GAME_CMD,
        Msg::Bye { .. } => FRAME_GAME_BYE,
        Msg::Ping { .. } => FRAME_GAME_PING,
        Msg::Pong { .. } => FRAME_GAME_PONG,
    }
}

pub fn write_msg(w: &mut impl Write, msg: &Msg) -> std::io::Result<()> {
    let body = serde_json::to_vec(msg).unwrap_or_else(|_| b"{}".to_vec());
    let mut head = [0u8; 5];
    head[..4].copy_from_slice(&(body.len() as u32).to_be_bytes());
    head[4] = kind_of(msg);
    w.write_all(&head)?;
    w.write_all(&body)?;
    w.flush()
}

/// 增量帧读取器：超时只返回 `None`，半截帧留在缓冲区里，绝不吃掉偏移。
pub struct FrameReader {
    stream: TcpStream,
    buf: Vec<u8>,
}

impl FrameReader {
    pub fn new(stream: TcpStream) -> FrameReader {
        FrameReader {
            stream,
            buf: Vec::with_capacity(8192),
        }
    }

    /// `Ok(None)` 表示读超时（缓冲区状态保留）。
    pub fn next(&mut self) -> std::io::Result<Option<Msg>> {
        loop {
            if self.buf.len() >= 5 {
                let len = u32::from_be_bytes([self.buf[0], self.buf[1], self.buf[2], self.buf[3]])
                    as usize;
                if len > MAX_BODY {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "frame too large",
                    ));
                }
                if self.buf.len() >= 5 + len {
                    let body: Vec<u8> = self.buf[5..5 + len].to_vec();
                    self.buf.drain(..5 + len);
                    let msg = serde_json::from_slice(&body)
                        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
                    return Ok(Some(msg));
                }
            }
            let mut tmp = [0u8; 8192];
            match self.stream.read(&mut tmp) {
                Ok(0) => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::UnexpectedEof,
                        "peer closed",
                    ))
                }
                Ok(n) => self.buf.extend_from_slice(&tmp[..n]),
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    return Ok(None)
                }
                Err(e) => return Err(e),
            }
        }
    }

    /// 握手用：阻塞到拿到一帧（超时继续等，直到 deadline）。
    pub fn blocking(&mut self, timeout: Duration) -> std::io::Result<Msg> {
        let deadline = std::time::Instant::now() + timeout;
        loop {
            if let Some(msg) = self.next()? {
                return Ok(msg);
            }
            if std::time::Instant::now() >= deadline {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "握手超时",
                ));
            }
        }
    }
}

#[derive(Debug, Clone)]
pub enum HostEvent {
    Joined { seat: u8, name: String },
    Rejected { reason: String },
    Left { seat: u8 },
    Started,
    Settled { view: Value },
    Error(String),
}

enum HostCmd {
    Ready(bool),
    Start,
    Reset,
    /// 每人初始积分。
    StartCredits(i64),
    /// 设定房间总分（开房/大厅阶段生效）。
    Credits(i64),
    /// 大厅里换玩法。
    Game(String),
    /// 换掉本机玩法表（配置装完/启动时灌）。
    Games(Vec<(String, crate::schema_v2::V2Config)>),
    Action(Value),
    /// 把房间快照写到文件（app 被杀前/变化时都打一份）。
    Save(std::path::PathBuf),
    Stop,
}

struct Inbound {
    conn: u64,
    msg: Option<Msg>,
}

/// 房主端：一个线程拥有 `Room`，一个线程接受连接，每连接一个读线程。
pub struct Host {
    pub code: String,
    pub port: u16,
    cmd: Sender<HostCmd>,
    events: Receiver<HostEvent>,
    stop: Arc<AtomicBool>,
    snap: Arc<Mutex<Value>>,
    join: Option<thread::JoinHandle<()>>,
}

impl Host {
    /// `addr` 传 `0.0.0.0:0` 由系统分配端口。
    pub fn spawn(cfg: GameConfig, host_name: &str, addr: &str) -> std::io::Result<Host> {
        let code = random_room_code();
        let room = Room::new(cfg, code, host_name, now_ms());
        Self::serve(room, addr)
    }

    /// 用一份恢复出来的房间重开服务（房主重启后接着上一局）。
    pub fn resume(room: Room, addr: &str) -> std::io::Result<Host> {
        Self::serve(room, addr)
    }

    fn serve(room: Room, addr: &str) -> std::io::Result<Host> {
        let listener = TcpListener::bind(addr)?;
        let port = listener.local_addr()?.port();
        listener.set_nonblocking(true)?;
        let code = room.code().to_string();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let (ev_tx, ev_rx) = mpsc::channel();
        let (in_tx, in_rx) = mpsc::channel::<Inbound>();
        let stop = Arc::new(AtomicBool::new(false));
        let snap = Arc::new(Mutex::new(Value::Null));

        let join = {
            let stop = stop.clone();
            let snap = snap.clone();
            thread::spawn(move || {
                host_loop(listener, room, cmd_rx, ev_tx, in_rx, in_tx, stop, snap);
            })
        };

        Ok(Host {
            code,
            port,
            cmd: cmd_tx,
            events: ev_rx,
            stop,
            snap,
            join: Some(join),
        })
    }

    pub fn start_game(&self) {
        let _ = self.cmd.send(HostCmd::Start);
    }

    /// 结算后回大厅，重新开一局。
    /// 按配置目录刷新"本机有哪些玩法"。
    pub fn set_games(&self, games: Vec<(String, crate::schema_v2::V2Config)>) {
        let _ = self.cmd.send(HostCmd::Games(games));
    }

    /// 大厅里换玩法；局中会被拒绝。
    pub fn select_game(&self, id: &str) {
        let _ = self.cmd.send(HostCmd::Game(id.to_string()));
    }

    pub fn set_credits(&self, total: i64) {
        let _ = self.cmd.send(HostCmd::Credits(total));
    }

    /// 每人初始积分：开局按这个发，之后每局按底分流动。
    pub fn set_start_credits(&self, credits: i64) {
        let _ = self.cmd.send(HostCmd::StartCredits(credits));
    }

    pub fn reset_room(&self) {
        let _ = self.cmd.send(HostCmd::Reset);
    }

    pub fn set_ready(&self, ready: bool) {
        let _ = self.cmd.send(HostCmd::Ready(ready));
    }

    pub fn action(&self, act: Value) {
        let _ = self.cmd.send(HostCmd::Action(act));
    }

    /// 房主自己的最新快照（含本座视图与结算）。
    /// 把当前房间落盘（恢复时用同一份）。
    pub fn save(&self, path: impl Into<std::path::PathBuf>) {
        let _ = self.cmd.send(HostCmd::Save(path.into()));
    }

    pub fn snapshot(&self) -> Value {
        self.snap.lock().map(|v| v.clone()).unwrap_or(Value::Null)
    }

    pub fn try_event(&self) -> Option<HostEvent> {
        self.events.try_recv().ok()
    }

    pub fn shutdown(&mut self) {
        let _ = self.cmd.send(HostCmd::Stop);
        self.stop.store(true, Ordering::SeqCst);
        if let Some(h) = self.join.take() {
            let _ = h.join();
        }
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

fn host_loop(
    listener: TcpListener,
    mut room: Room,
    cmd_rx: Receiver<HostCmd>,
    ev_tx: Sender<HostEvent>,
    in_rx: Receiver<Inbound>,
    in_tx: Sender<Inbound>,
    stop: Arc<AtomicBool>,
    snap: Arc<Mutex<Value>>,
) {
    let mut conns: HashMap<u64, TcpStream> = HashMap::new();
    let mut seat_of: HashMap<u64, u8> = HashMap::new();
    let mut conn_of: HashMap<u8, u64> = HashMap::new();
    let mut next_conn = 1u64;
    let mut last_tick = 0i64;
    let mut said_bye = false;

    loop {
        if stop.load(Ordering::SeqCst) {
            // shutdown() 先投 Stop 再置标志，标志往往先到：在这里补一次告别，
            // 不然命令根本没机会被读到，客人什么都不知道就被断开了。
            if !said_bye {
                room.farewell("房主关掉了房间");
                flush(&mut room, &mut conns, &seat_of);
            }
            break;
        }

        // 1. 接受新连接
        while let Ok((stream, _peer)) = listener.accept() {
            let id = next_conn;
            next_conn += 1;
            if let Ok(w) = stream.try_clone() {
                conns.insert(id, w);
            }
            let _ = stream.set_nodelay(true);
            let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
            let tx = in_tx.clone();
            thread::spawn(move || {
                let mut s = FrameReader::new(stream);
                loop {
                    match s.next() {
                        Ok(Some(msg)) => {
                            if tx
                                .send(Inbound {
                                    conn: id,
                                    msg: Some(msg),
                                })
                                .is_err()
                            {
                                break;
                            }
                        }
                        Ok(None) => continue,
                        Err(_) => {
                            let _ = tx.send(Inbound {
                                conn: id,
                                msg: None,
                            });
                            break;
                        }
                    }
                }
            });
        }

        // 2. 收客户端消息
        loop {
            match in_rx.try_recv() {
                Ok(Inbound {
                    conn,
                    msg: Some(msg),
                }) => match msg {
                    Msg::Hello { code, name } => {
                        if code != room.code() {
                            if let Some(w) = conns.get_mut(&conn) {
                                let _ = write_msg(
                                    w,
                                    &Msg::Accept {
                                        ok: false,
                                        seat: None,
                                        error: Some("房间码不对".into()),
                                        config: None,
                                        hash: None,
                                    },
                                );
                            }
                            continue;
                        }
                        match room.join(&name, now_ms()) {
                            Ok(seat) => {
                                seat_of.insert(conn, seat);
                                conn_of.insert(seat, conn);
                                if let Some(w) = conns.get_mut(&conn) {
                                    let _ = write_msg(
                                        w,
                                        &Msg::Accept {
                                            ok: true,
                                            seat: Some(seat),
                                            error: None,
                                            config: Some(room.config_value()),
                                            hash: Some(room.hash().to_string()),
                                        },
                                    );
                                }
                                let _ = ev_tx.send(HostEvent::Joined { seat, name });
                                flush(&mut room, &mut conns, &seat_of);
                                if let Some(v) = room.view_for(seat) {
                                    if let Some(w) = conns.get_mut(&conn) {
                                        let _ = write_msg(
                                            w,
                                            &Msg::State {
                                                rev: 1,
                                                view: v,
                                                deadline_ms: 0,
                                            },
                                        );
                                    }
                                }
                            }
                            Err(e) => {
                                let _ = ev_tx.send(HostEvent::Rejected { reason: e.clone() });
                                if let Some(w) = conns.get_mut(&conn) {
                                    let _ = write_msg(
                                        w,
                                        &Msg::Accept {
                                            ok: false,
                                            seat: None,
                                            error: Some(e),
                                            config: None,
                                            hash: None,
                                        },
                                    );
                                }
                            }
                        }
                    }
                    Msg::Cmd { act } => {
                        let seat = seat_of.get(&conn).copied();
                        if let Some(seat) = seat {
                            if let Err(e) = room.command(seat, act, now_ms()) {
                                let _ = ev_tx.send(HostEvent::Error(format!("座位 {seat}: {e}")));
                            }
                        }
                    }
                    Msg::Ping { ts } => {
                        if let Some(seat) = seat_of.get(&conn).copied() {
                            room.heartbeat(seat, now_ms());
                            if let Some(w) = conns.get_mut(&conn) {
                                let _ = write_msg(w, &Msg::Pong { ts });
                            }
                        }
                    }
                    Msg::Bye { .. } => {
                        if let Some(seat) = seat_of.remove(&conn) {
                            room.leave(seat);
                            let _ = ev_tx.send(HostEvent::Left { seat });
                        }
                    }
                    _ => {}
                },
                Ok(Inbound { conn, msg: None }) => {
                    if let Some(seat) = seat_of.remove(&conn) {
                        room.leave(seat);
                        let _ = ev_tx.send(HostEvent::Left { seat });
                    }
                    conns.remove(&conn);
                }
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => break,
            }
        }

        // 3. 房主自己的命令
        loop {
            match cmd_rx.try_recv() {
                Ok(HostCmd::Start) => match room.start(now_ms()) {
                    Ok(()) => {
                        let _ = ev_tx.send(HostEvent::Started);
                    }
                    Err(e) => {
                        let _ = ev_tx.send(HostEvent::Error(e));
                    }
                },
                Ok(HostCmd::Games(games)) => room.set_games(games),
                Ok(HostCmd::Game(id)) => match room.select_game(&id) {
                    Ok(()) => {}
                    Err(e) => {
                        let _ = ev_tx.send(HostEvent::Error(e));
                    }
                },
                Ok(HostCmd::Credits(total)) => {
                    room.set_room_total(total);
                    room.broadcast_lobby();
                }
                Ok(HostCmd::StartCredits(amount)) => {
                    room.set_start_credits(amount);
                    room.broadcast_lobby();
                }
                Ok(HostCmd::Reset) => {
                    room.back_to_lobby();
                    let _ = ev_tx.send(HostEvent::Started);
                }
                Ok(HostCmd::Ready(ready)) => {
                    let _ = room.command(
                        0,
                        serde_json::json!({"act":"ready","ready":ready}),
                        now_ms(),
                    );
                }
                Ok(HostCmd::Action(act)) => {
                    if let Err(e) = room.command(0, act, now_ms()) {
                        let _ = ev_tx.send(HostEvent::Error(e));
                    }
                }
                Ok(HostCmd::Save(path)) => {
                    let snap = room.dump();
                    if let Some(dir) = path.parent() {
                        let _ = std::fs::create_dir_all(dir);
                    }
                    if let Err(e) = std::fs::write(&path, snap.to_string()) {
                        eprintln!("房间快照没写成：{e}");
                    }
                }
                Ok(HostCmd::Stop) => {
                    // 关房走人：通知在座各位，别让他们对着一个哑掉的 socket 发愣。
                    room.farewell("房主关掉了房间");
                    flush(&mut room, &mut conns, &seat_of);
                    said_bye = true;
                    return;
                }
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => return,
            }
        }

        // 4. 心跳、超时代打
        let now = now_ms();
        if now - last_tick >= 250 {
            last_tick = now;
            room.tick(now);
            if let Some(outcome) = room.settled_view() {
                let _ = ev_tx.send(HostEvent::Settled { view: outcome });
            }
        }

        // 5. 发出去
        flush(&mut room, &mut conns, &seat_of);

        if let Ok(mut s) = snap.lock() {
            *s = room.snapshot();
        }

        thread::sleep(Duration::from_millis(20));
    }
}

fn flush(room: &mut Room, conns: &mut HashMap<u64, TcpStream>, seat_of: &HashMap<u64, u8>) {
    let out = room.take_outbox();
    if out.is_empty() {
        return;
    }
    let by_seat: HashMap<u8, u64> = seat_of.iter().map(|(c, s)| (*s, *c)).collect();
    for (to, msg) in out {
        match to {
            None => {
                // 只发给握完手的连接：还没 Hello 的 socket 先收到 Lobby 会把握手搞乱。
                for (conn, w) in conns.iter_mut() {
                    if !seat_of.contains_key(conn) {
                        continue;
                    }
                    let _ = write_msg(w, &msg);
                }
            }
            Some(seat) => {
                if let Some(conn) = by_seat.get(&seat) {
                    if let Some(w) = conns.get_mut(conn) {
                        let _ = write_msg(w, &msg);
                    }
                }
            }
        }
    }
}

pub fn random_room_code() -> String {
    let mut b = [0u8; 3];
    crate::rng::fill_random(&mut b);
    let n = u32::from_le_bytes([b[0], b[1], b[2], 0]) % 1_000_000;
    format!("{n:06}")
}

/// 客户端会话。阻塞式：调用方自己控制轮询节奏。
pub struct Client {
    pub seat: u8,
    pub hash: String,
    pub config: Value,
    stream: TcpStream,
    reader: FrameReader,
    last_ping: i64,
    pub view: Option<Value>,
}

impl Client {
    pub fn join(addr: impl ToSocketAddrs, code: &str, name: &str) -> std::io::Result<Client> {
        Client::join_timeout(addr, code, name, Duration::from_secs(5))
    }

    /// 带握手超时的加入：扫网段时给短超时，一间间试，不会卡在死地址上。
    pub fn join_timeout(
        addr: impl ToSocketAddrs,
        code: &str,
        name: &str,
        timeout: Duration,
    ) -> std::io::Result<Client> {
        let mut stream = TcpStream::connect(addr)?;
        stream.set_nodelay(true)?;
        write_msg(
            &mut stream,
            &Msg::Hello {
                code: code.into(),
                name: name.into(),
            },
        )?;
        stream.set_read_timeout(Some(Duration::from_millis(500)))?;
        let mut reader = FrameReader::new(stream.try_clone()?);
        let resp = reader.blocking(timeout)?;
        stream.set_read_timeout(Some(Duration::from_millis(200)))?;
        match resp {
            Msg::Accept {
                ok: true,
                seat: Some(seat),
                config,
                hash,
                ..
            } => Ok(Client {
                seat,
                hash: hash.unwrap_or_default(),
                config: config.unwrap_or(Value::Null),
                stream,
                reader,
                last_ping: now_ms(),
                view: None,
            }),
            Msg::Accept { error, .. } => Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                error.unwrap_or_else(|| "进房失败".into()),
            )),
            _ => Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "握手响应异常",
            )),
        }
    }

    /// 读一条消息；超时返回 Ok(None)。顺带按 5s 发心跳。
    pub fn poll(&mut self) -> std::io::Result<Option<Msg>> {
        let now = now_ms();
        if now - self.last_ping >= HEARTBEAT_MS {
            self.last_ping = now;
            write_msg(&mut self.stream, &Msg::Ping { ts: now as u64 })?;
        }
        let msg = self.reader.next()?;
        if let Some(Msg::State { view, .. }) = &msg {
            self.view = Some(view.clone());
        }
        Ok(msg)
    }

    pub fn send(&mut self, act: Value) -> std::io::Result<()> {
        write_msg(&mut self.stream, &Msg::Cmd { act })
    }

    pub fn ready(&mut self, ready: bool) -> std::io::Result<()> {
        self.send(serde_json::json!({"act":"ready","ready":ready}))
    }

    pub fn bye(&mut self) {
        let _ = write_msg(
            &mut self.stream,
            &Msg::Bye {
                reason: "bye".into(),
            },
        );
    }
}
