//! 发现、接收监听、发送队列与快照（DESIGN §8.9）。

use std::collections::{HashMap, VecDeque};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::{IpAddr, SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use da_types::{
    Caps, Envelope, NotifyItem, PayloadKind, PeerStatus, PeerView, Platform, TransferDirection,
    TransferJob, TransferSnapshot, TransferState,
};
use sha2::{Digest, Sha256};

use crate::protocol::*;
use crate::transport::{Connector, Stream};

pub fn now_unix() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn platform_now() -> Platform {
    if cfg!(target_os = "macos") {
        Platform::Macos
    } else if cfg!(target_os = "windows") {
        Platform::Windows
    } else if cfg!(target_os = "ios") {
        Platform::Ios
    } else if cfg!(target_os = "android") {
        Platform::Android
    } else {
        Platform::Unknown
    }
}

fn default_device_name() -> String {
    std::process::Command::new("hostname")
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .map(|s| s.trim().trim_end_matches(".local").to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "My Mac".to_string())
}

#[derive(Clone, Debug)]
pub struct Config {
    pub name: String,
    pub receive_dir: PathBuf,
    pub state_dir: PathBuf,
    /// 壳传入的设备 id（由本机身份公钥派生）。None 时回落到 `device.json` 或随机生成。
    pub id: Option<[u8; 16]>,
    /// 0 = 关闭 UDP 发现（测试用），仍可收 TCP。
    pub discovery_port: u16,
}

impl Config {
    pub fn new(receive_dir: PathBuf, state_dir: PathBuf) -> Self {
        Self {
            name: default_device_name(),
            receive_dir,
            state_dir,
            id: None,
            discovery_port: DISCOVERY_PORT,
        }
    }
}

use serde::{Deserialize, Serialize};

const VERIFY_MAGIC: &str = "__DA_VERIFY__";
/// 默认消息保留天数（DESIGN：90 天，可在通用设置里改）。
pub const DEFAULT_RETENTION_DAYS: u32 = 90;
/// messages.json 最多留多少条，防止无限膨胀。
const MAX_PERSISTED_JOBS: usize = 5000;

/// 外部文件（微信 / 文件 App 打开）归属的本地虚拟设备。
/// 不参与发现和传输，只用来在会话列表里聚一栏。
pub const EXTERNAL_PEER_ID: &str = "external-local";
pub const EXTERNAL_PEER_NAME: &str = "助手";

#[derive(Clone, Debug, Serialize, Deserialize)]
struct TrustedPeer {
    id: String,
    name: String,
    platform: String,
    #[serde(default)]
    group: String,
    /// 用户写的备注。本机私有，只用来在列表里认人，不参与任何握手。
    #[serde(default)]
    note: String,
    /// 上次见到它时的地址。广播被路由器/防火墙拦掉时，靠这个地址单播还能找到人。
    #[serde(default)]
    addr: String,
    #[serde(default)]
    port: u16,
    /// 配对时互存的口令，双方各留一份，之后发消息不用再问。
    #[serde(default)]
    code: String,
}

struct PeerRec {
    id: String,
    name: String,
    platform: Platform,
    addr: IpAddr,
    /// 对端 TCP 端口（传输 / 口令验证用）。
    port: u16,
    /// 对端的 UDP 发现端口：广播被拦时单播探活得发到这里。
    discovery_port: u16,
    caps: Vec<String>,
    last_seen: i64,
    trusted: bool,
    busy: bool,
    /// 对端广播里带的聚会端口，0 = 没开。
    game_port: u16,
}

/// 收到的一帧台账同步。只排队，不落盘、不显示。
#[derive(Clone, Debug)]
pub struct LedgerInbox {
    pub peer_id: String,
    pub peer_name: String,
    /// 台账协议帧（`__DA_LEDGER__` 前缀的 JSON）。
    pub frame: String,
}

struct Inner {
    id: [u8; 16],
    name: String,
    platform: Platform,
    tcp_port: u16,
    code: String,
    receive_dir: PathBuf,
    state_dir: PathBuf,
    peers: HashMap<String, PeerRec>,
    trusted: HashMap<String, TrustedPeer>,
    peer_locks: HashMap<String, Arc<Mutex<()>>>,
    jobs: Vec<TransferJob>,
    /// 消息保留天数，0 = 永久。启动时从 settings.json 读，默认 90。
    retention_days: u32,
    /// 有改动待落盘；由后台线程每 1.5s 合并写一次，避免进度刷新把磁盘写爆。
    dirty: bool,
    notifications: VecDeque<NotifyItem>,
    seq: u64,
    bad_code: HashMap<IpAddr, (u32, Instant)>,
    running: bool,
    error: Option<String>,
    /// 实际绑定的 UDP 发现端口（47200 被占时会往后挪）。
    discovery_port: u16,
    discovery_socket: Option<UdpSocket>,
    /// 状态有任何变化时叫一声，壳子据此拉一次快照（替代 1 秒轮询）。
    on_change: Option<Arc<dyn Fn() + Send + Sync>>,
    /// 收到的台账同步帧。台账不进消息列表，改从这条队列交给门面层。
    ledger_inbox: Vec<LedgerInbox>,
    /// 收件箱溢出过（丢过帧）。门面层取走时据此退全量，别拿残缺的增量硬合。
    ledger_overflow: bool,
    /// 本机聚会端口，随广播发出去，省得客人猜 47901。
    game_port: u16,
    /// 无路由器直连：壳子注入的「按 peer 开一条连接」的工厂；None 时只走 TCP。
    connector: Option<Arc<dyn Connector>>,
}

impl Inner {
    /// 叫壳子一声：调用方通常还握着锁，所以回调里只能排个异步任务，不能立刻读快照。
    fn changed(&self) {
        if let Some(cb) = self.on_change.as_ref() {
            cb();
        }
    }

    fn notify(&mut self, kind: &str, title: &str, body: &str) {
        self.seq += 1;
        self.notifications.push_back(NotifyItem {
            seq: self.seq,
            kind: kind.to_string(),
            title: title.to_string(),
            body: body.to_string(),
            at: now_unix(),
        });
        while self.notifications.len() > 32 {
            self.notifications.pop_front();
        }
        self.changed();
    }

    fn job_mut(&mut self, id: &str) -> Option<&mut TransferJob> {
        self.jobs.iter_mut().find(|j| j.id == id)
    }

    fn set_job(&mut self, id: &str, state: TransferState, error: Option<String>) {
        if let Some(j) = self.job_mut(id) {
            j.state = state;
            j.error = error;
            j.updated_at = now_unix();
            self.dirty = true;
            self.changed();
        }
    }

    /// 把消息列表写到 state_dir/messages.json。调用方已持锁。
    fn save_jobs(&self) {
        let path = self.state_dir.join("messages.json");
        let mut list = self.jobs.clone();
        list.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
        list.truncate(MAX_PERSISTED_JOBS);
        if list.is_empty() {
            let _ = fs::write(&path, "{\"version\":1,\"jobs\":[]}");
            return;
        }
        let payload = serde_json::json!({ "version": 1, "jobs": list });
        if let Ok(raw) = serde_json::to_string(&payload) {
            let _ = fs::write(&path, raw);
        }
    }

    fn save_settings(&self) {
        let path = self.state_dir.join("settings.json");
        let payload = serde_json::json!({ "retention_days": self.retention_days });
        if let Ok(raw) = serde_json::to_string_pretty(&payload) {
            let _ = fs::write(path, raw);
        }
    }

    /// 按保留期清理：过期的消息记录删掉，接收来的文件同时物理删除。
    /// 收藏的消息与收藏的文件一律保留。只删接收目录里的文件，绝不碰用户自己的源文件。
    fn prune_inner(&mut self, days: u32) -> (usize, usize) {
        if days == 0 {
            return (0, 0);
        }
        let cutoff = now_unix() - days as i64 * 86_400;
        let receive = self.receive_dir.clone();
        let mut removed_msgs = 0usize;
        let mut removed_files = 0usize;
        let mut keep = Vec::with_capacity(self.jobs.len());
        for j in std::mem::take(&mut self.jobs) {
            if j.updated_at >= cutoff || j.favorite {
                keep.push(j);
                continue;
            }
            removed_msgs += 1;
            if j.direction == TransferDirection::Receive {
                if let Some(p) = j.save_path.as_deref() {
                    let path = Path::new(p);
                    if path.starts_with(&receive) && fs::remove_file(path).is_ok() {
                        removed_files += 1;
                    }
                }
            }
        }
        self.jobs = keep;
        self.dirty = true;
        (removed_msgs, removed_files)
    }

    fn is_canceled(&self, id: &str) -> bool {
        self.jobs
            .iter()
            .find(|j| j.id == id)
            .map(|j| j.state == TransferState::Canceled)
            .unwrap_or(true)
    }

    fn save_trusted(&self) {
        let path = self.state_dir.join("trusted_peers.json");
        let list: Vec<&TrustedPeer> = self.trusted.values().collect();
        if let Ok(raw) = serde_json::to_string_pretty(&list) {
            let _ = fs::write(path, raw);
        }
    }

    /// TCP 握手也代表对方活着，顺手刷新在线时间，避免只靠 UDP 广播判在线。
    fn touch_peer(&mut self, peer_id: &str, from_ip: Option<IpAddr>) {
        let now = now_unix();
        if let Some(p) = self.peers.get_mut(peer_id) {
            p.last_seen = now;
            if let Some(ip) = from_ip {
                p.addr = ip;
            }
            self.changed();
            return;
        }
        if let Some(ip) = from_ip {
            if let Some(p) = self.peers.values_mut().find(|p| p.addr == ip) {
                p.last_seen = now;
            }
        }
    }
}

pub struct Service {
    inner: Arc<Mutex<Inner>>,
    stopped: Arc<AtomicBool>,
}

impl Service {
    pub fn start(cfg: Config) -> anyhow::Result<Service> {
        fs::create_dir_all(&cfg.receive_dir)?;
        fs::create_dir_all(&cfg.state_dir)?;
        // 壳传了派生自身份公钥的 id 就用它，并写回 device.json 保持两处一致。
        let id = match cfg.id {
            Some(id) => {
                let _ = fs::write(
                    cfg.state_dir.join("device.json"),
                    serde_json::json!({ "id": hex(&id) }).to_string(),
                );
                id
            }
            None => load_or_create_id(&cfg.state_dir),
        };
        let code = load_or_create_code(&cfg.state_dir);
        let trusted = load_trusted(&cfg.state_dir);
        let retention_days = load_retention(&cfg.state_dir);
        let mut jobs = load_jobs(&cfg.state_dir);
        // 早期外部文件用的是「外部文件」这个旧名字，读盘时统一改成「助手」。
        for job in jobs.iter_mut() {
            if job.peer_id == EXTERNAL_PEER_ID && job.peer_name != EXTERNAL_PEER_NAME {
                job.peer_name = EXTERNAL_PEER_NAME.into();
            }
            // 重装后容器路径会变，旧 save_path 失效：按文件名在接收目录里找回来。
            if job.direction == TransferDirection::Receive {
                let stale = job
                    .save_path
                    .as_ref()
                    .map(|p| !Path::new(p).exists())
                    .unwrap_or(false);
                if stale {
                    let rebased = cfg.receive_dir.join(&job.file_name);
                    if rebased.exists() {
                        job.save_path = Some(rebased.to_string_lossy().to_string());
                    }
                }
            }
        }

        let listener = TcpListener::bind(("0.0.0.0", 0))?;
        listener.set_nonblocking(true)?;
        let tcp_port = listener.local_addr()?.port();

        let inner = Arc::new(Mutex::new(Inner {
            id,
            name: cfg.name,
            platform: platform_now(),
            tcp_port,
            code,
            receive_dir: cfg.receive_dir,
            state_dir: cfg.state_dir,
            peers: HashMap::new(),
            trusted,
            peer_locks: HashMap::new(),
            jobs,
            retention_days,
            dirty: false,
            notifications: VecDeque::new(),
            seq: 0,
            bad_code: HashMap::new(),
            running: true,
            error: None,
            discovery_port: 0,
            discovery_socket: None,
            on_change: None,
            ledger_inbox: Vec::new(),
            ledger_overflow: false,
            game_port: 0,
            connector: None,
        }));
        {
            // 记住过地址的信任设备先塞进 peers：即使广播被拦，下面的单播也能问到「你在不在」。
            let mut g = inner.lock().unwrap();
            let seeds: Vec<(String, String, String, IpAddr, u16)> = g
                .trusted
                .values()
                .filter(|t| t.port != 0)
                .filter_map(|t| {
                    t.addr
                        .parse::<IpAddr>()
                        .ok()
                        .map(|ip| (t.id.clone(), t.name.clone(), t.platform.clone(), ip, t.port))
                })
                .collect();
            for (id, name, platform, ip, port) in seeds {
                g.peers.entry(id.clone()).or_insert(PeerRec {
                    id,
                    name,
                    platform: Platform::from_wire(&platform),
                    addr: ip,
                    port,
                    discovery_port: port,
                    caps: Caps::all().to_wire(),
                    last_seen: 0,
                    trusted: true,
                    busy: false,
                    game_port: 0,
                });
            }
        }
        let stopped = Arc::new(AtomicBool::new(false));

        // 启动就按保留期清一遍：上次退出到这次启动之间也可能过期。
        {
            let mut g = inner.lock().unwrap();
            let days = g.retention_days;
            let (msgs, files) = g.prune_inner(days);
            if msgs > 0 || files > 0 {
                log::info!("retention: 启动清理 {msgs} 条消息、{files} 个文件");
            }
            g.save_jobs();
        }

        let save_inner = inner.clone();
        let save_stopped = stopped.clone();
        thread::spawn(move || {
            while !save_stopped.load(Ordering::Relaxed) {
                thread::sleep(Duration::from_millis(1500));
                if let Ok(mut g) = save_inner.lock() {
                    if g.dirty {
                        g.dirty = false;
                        g.save_jobs();
                    }
                }
            }
        });

        let accept_inner = inner.clone();
        let accept_stopped = stopped.clone();
        thread::spawn(move || accept_loop(listener, accept_inner, accept_stopped));

        if cfg.discovery_port > 0 {
            start_discovery(inner.clone(), stopped.clone(), cfg.discovery_port);
        }

        log::info!("da-net started: id={} tcp={} udp={}", hex(&inner.lock().unwrap().id), tcp_port, cfg.discovery_port);
        Ok(Service { inner, stopped })
    }

    pub fn id(&self) -> String {
        hex(&self.inner.lock().unwrap().id)
    }

    pub fn code(&self) -> String {
        self.inner.lock().unwrap().code.clone()
    }

    pub fn refresh_code(&self) -> String {
        let mut g = self.inner.lock().unwrap();
        g.code = random_code();
        let _ = fs::write(g.state_dir.join("code.txt"), &g.code);
        g.code.clone()
    }

    /// 改一台已配对设备的分组。空字符串 = 移回「未分组」。
    pub fn set_peer_group(&self, peer_id: &str, group: &str) -> anyhow::Result<()> {
        let mut g = self.inner.lock().unwrap();
        let rec = g
            .trusted
            .get_mut(peer_id)
            .ok_or_else(|| anyhow::anyhow!("这台设备还没配对，改不了分组"))?;
        rec.group = group.trim().to_string();
        g.save_trusted();
        Ok(())
    }

    /// 改一台已配对设备的备注。本机私有，不发给对方。
    pub fn set_peer_note(&self, peer_id: &str, note: &str) -> anyhow::Result<()> {
        let mut g = self.inner.lock().unwrap();
        let rec = g
            .trusted
            .get_mut(peer_id)
            .ok_or_else(|| anyhow::anyhow!("这台设备还没配对，改不了备注"))?;
        rec.note = note.trim().to_string();
        g.save_trusted();
        Ok(())
    }

    /// 用对方口令做一次轻量握手，成功才把设备加入「我的设备」。
    pub fn verify_peer(&self, peer_id: &str, code: &str, group: &str) -> anyhow::Result<bool> {
        let code = code.trim();
        anyhow::ensure!(code.chars().count() == 4, "请输入 4 位口令");
        let (addr, from_id, from_name, from_port, from_plat, from_code) = {
            let g = self.inner.lock().unwrap();
            let p = g
                .peers
                .get(peer_id)
                .ok_or_else(|| anyhow::anyhow!("设备不在附近"))?;
            (
                SocketAddr::new(p.addr, p.port),
                hex(&g.id),
                g.name.clone(),
                g.tcp_port,
                g.platform.as_str().to_string(),
                g.code.clone(),
            )
        };

        let env = Envelope {
            v: da_types::PROTO_VERSION,
            id: random_id(),
            kind: PayloadKind::Text,
            note: None,
            name: None,
            size: 0,
            sha256: None,
            mime: None,
            text: Some(VERIFY_MAGIC.into()),
            duration_ms: None,
            thumb: None,
        };
        let mut stream = dial(&self.inner, peer_id, addr, Duration::from_secs(4), Duration::from_secs(5))?;
        write_frame(
            &mut stream,
            &Frame::Hello(Hello {
                envelope: env,
                want_offset: 0,
                code: code.to_string(),
                from_id,
                from_name,
                from_port,
                from_plat,
                from_code,
            }),
        )?;
        match read_frame(&mut stream)? {
            Frame::Accept(a) if a.accept => {}
            Frame::Accept(a) => {
                let reason = a.reason.unwrap_or_default();
                anyhow::bail!(match reason.as_str() {
                    "bad_code" => "口令不正确".to_string(),
                    "rate_limited" => "尝试次数过多，请 1 分钟后再试".to_string(),
                    other => format!("对方拒绝：{other}"),
                });
            }
            _ => anyhow::bail!("对方响应异常"),
        }
        let _ = write_frame(
            &mut stream,
            &Frame::Bye(Bye {
                ok: true,
                sha256_ok: true,
            }),
        );

        let mut g = self.inner.lock().unwrap();
        // 先取备注：下面 p 是 peers 的可变借用，取完再拿 trusted 会借用冲突。
        let note = g.trusted.get(peer_id).map(|t| t.note.clone()).unwrap_or_default();
        let rec = if let Some(p) = g.peers.get_mut(peer_id) {
            p.trusted = true;
            p.last_seen = now_unix();
            // 重新配对时别把已经写好的备注丢掉（note 上面已经取出来了）。
            Some(TrustedPeer {
                id: p.id.clone(),
                name: p.name.clone(),
                platform: p.platform.as_str().to_string(),
                group: group.trim().to_string(),
                note,
                addr: p.addr.to_string(),
                port: p.discovery_port,
                code: code.to_string(),
            })
        } else {
            None
        };
        if let Some(rec) = rec {
            g.trusted.insert(rec.id.clone(), rec);
            g.save_trusted();
        }
        Ok(true)
    }

    /// 配对时存下的对方口令；没有就是还没配对（或对方老版本没带过来）。
    pub fn peer_code(&self, peer_id: &str) -> Option<String> {
        let g = self.inner.lock().ok()?;
        g.trusted
            .get(peer_id)
            .map(|p| p.code.clone())
            .filter(|c| !c.is_empty())
    }

    /// 从「我的设备」移除；附近仍能发现它，重新添加需要再次输入口令。
    pub fn forget_peer(&self, peer_id: &str) {
        let mut g = self.inner.lock().unwrap();
        g.trusted.remove(peer_id);
        if let Some(p) = g.peers.get_mut(peer_id) {
            p.trusted = false;
        }
        // 一并清掉这台设备留下的消息记录（收藏的留着）；接收目录里它收来的原件跟着删。
        // 设备列表里「删除设备」就是这个语义，桌面端和手机一致。
        let receive_dir = g.receive_dir.clone();
        // 还在传的先标取消，让工作线程尽快收手，再连记录一起删。
        for j in g.jobs.iter_mut().filter(|j| j.peer_id == peer_id && !j.state.is_finished()) {
            j.state = TransferState::Canceled;
            j.updated_at = now_unix();
        }
        let mut removed = 0usize;
        g.jobs.retain(|j| {
            if j.peer_id != peer_id || j.favorite {
                return true;
            }
            if let Some(path) = j.save_path.as_ref() {
                let p = Path::new(path);
                if p.parent() == Some(receive_dir.as_path()) {
                    let _ = fs::remove_file(p);
                }
            }
            removed += 1;
            false
        });
        if removed > 0 {
            g.dirty = true;
        }
        g.save_trusted();
        g.changed();
    }

    /// 壳子注入直连通道工厂：发给某台设备时先问它要一条连接，拿不到再回落 TCP。
    pub fn set_connector(&self, connector: Arc<dyn Connector>) {
        self.inner.lock().unwrap().connector = Some(connector);
    }

    /// 直连（AWDL / MultipeerConnectivity）扫到的设备：先建一条记录，
    /// 它才能出现在列表里、被选中发送。端口留 0，数据走 connector，不占 TCP。
    pub fn register_direct_peer(&self, id: &str, name: &str, platform: Platform) {
        let id = id.trim();
        if id.is_empty() {
            return;
        }
        let name = if name.trim().is_empty() { id.to_string() } else { name.trim().to_string() };
        let mut g = self.inner.lock().unwrap();
        let now = now_unix();
        let was_away = g
            .peers
            .get(id)
            .map(|p| p.last_seen == 0 || now - p.last_seen > OFFLINE_AFTER_SECS)
            .unwrap_or(true);
        if let Some(p) = g.peers.get_mut(id) {
            p.last_seen = now;
            p.name = name;
            p.platform = platform;
            let caps = Caps::all().to_wire();
            if !p.caps.contains(&"direct".to_string()) {
                p.caps = caps;
            }
        } else {
            let mut caps = Caps::all().to_wire();
            caps.push("direct".into());
            g.peers.insert(
                id.to_string(),
                PeerRec {
                    id: id.to_string(),
                    name,
                    platform,
                    addr: std::net::Ipv4Addr::UNSPECIFIED.into(),
                    port: 0,
                    discovery_port: 0,
                    caps,
                    last_seen: now,
                    trusted: false,
                    busy: false,
                    game_port: 0,
                },
            );
        }
        g.dirty = true;
        g.changed();
        drop(g);
        // 直连设备重新出现也要补发：断网期间排队的消息靠这里发出去。
        if was_away {
            flush_waiting(&self.inner, id);
        }
    }

    /// 壳子注入一条自己实现的连接（AWDL / MultipeerConnectivity）。
    ///
    /// 握手、口令校验、分块、ACK 都与 TCP 那条路径完全一致，只是底层不是 socket；
    /// 谁进来的谁负责阻塞读，所以这里单开一条线程。
    pub fn serve_stream(&self, stream: Box<dyn Stream>) {
        let inner = self.inner.clone();
        thread::spawn(move || handle_conn(stream, inner));
    }

    /// 立即广播一次，用于 App 回到前台时刷新在线状态。
    pub fn announce(&self) {
        let (sock, pkt, targets) = {
            let g = self.inner.lock().unwrap();
            let Some(sock) = g.discovery_socket.as_ref().and_then(|s| s.try_clone().ok()) else {
                return;
            };
            let pkt = discovery_packet(&g);
            let mut targets: Vec<SocketAddr> = g
                .peers
                .values()
                .map(|p| SocketAddr::new(p.addr, p.discovery_port))
                .collect();
            // 信任记录里记过地址的设备也直接敲一遍：广播被拦时这就是唯一的探活手段。
            for t in g.trusted.values() {
                if let (Ok(ip), true) = (t.addr.parse::<IpAddr>(), t.port != 0) {
                    let addr = SocketAddr::new(ip, t.port);
                    if !targets.contains(&addr) {
                        targets.push(addr);
                    }
                }
            }
            // 手工刷新时把端口区间整段扫一遍，对方挪过端口也能被找到。
            for d in 0..=DISCOVERY_PORT_SPAN {
                targets.push(([255, 255, 255, 255], DISCOVERY_PORT.saturating_add(d)).into());
            }
            targets.push((MULTICAST_GROUP, DISCOVERY_PORT).into());
            (sock, pkt, targets)
        };
        let bytes = serde_json::to_vec(&pkt).unwrap_or_default();
        for target in targets {
            let _ = sock.send_to(&bytes, target);
        }
    }

    pub fn set_receive_dir(&self, dir: PathBuf) -> bool {
        if fs::create_dir_all(&dir).is_ok() {
            self.inner.lock().unwrap().receive_dir = dir;
            true
        } else {
            false
        }
    }

    /// 本机聚会（房间）端口：开房后设成实际端口，散房设回 0，会随下一次广播发出去。
    pub fn set_game_port(&self, port: u16) {
        let mut g = match self.inner.lock() {
            Ok(g) => g,
            Err(_) => return,
        };
        if g.game_port == port {
            return;
        }
        g.game_port = port;
        g.changed();
    }

    /// 取走所有待处理的台账同步帧（先进先出）。门面层每次 tick 调一次。
    pub fn drain_ledger_inbox(&self) -> Vec<LedgerInbox> {
        let mut g = self.inner.lock().unwrap();
        std::mem::take(&mut g.ledger_inbox)
    }

    /// 上次 drain 之前有没有因为队列满丢过帧。取走即清零。
    pub fn take_ledger_overflow(&self) -> bool {
        let mut g = self.inner.lock().unwrap();
        std::mem::take(&mut g.ledger_overflow)
    }

    /// 注册状态变化回调（壳子用来代替轮询）。传 None 取消。
    pub fn set_on_change(&self, cb: Option<Arc<dyn Fn() + Send + Sync>>) {
        self.inner.lock().unwrap().on_change = cb;
    }

    pub fn snapshot(&self) -> TransferSnapshot {
        let g = self.inner.lock().unwrap();
        let now = now_unix();
        let mut peers: Vec<PeerView> = g
            .peers
            .values()
            .map(|p| {
                let online = now - p.last_seen <= OFFLINE_AFTER_SECS;
                PeerView {
                    id: p.id.clone(),
                    name: p.name.clone(),
                    platform: p.platform.as_str().to_string(),
                    status: if !online {
                        PeerStatus::Offline
                    } else if p.busy {
                        PeerStatus::Busy
                    } else {
                        PeerStatus::Online
                    },
                    trusted: g.trusted.contains_key(&p.id),
                    last_seen: p.last_seen,
                    // 直连设备没有 IP:端口，别在界面上编一个出来。
                    address: if p.port == 0 && p.discovery_port == 0 {
                        None
                    } else {
                        Some(format!("{}:{}", p.addr, p.port))
                    },
                    caps: p.caps.clone(),
                    game_port: p.game_port,
                    group: g
                        .trusted
                        .get(&p.id)
                        .map(|t| t.group.clone())
                        .unwrap_or_default(),
                    note: g
                        .trusted
                        .get(&p.id)
                        .map(|t| t.note.clone())
                        .unwrap_or_default(),
                    code: g.trusted.get(&p.id).map(|t| t.code.clone()),
                }
            })
            .collect();
        for t in g.trusted.values() {
            if peers.iter().any(|p| p.id == t.id) {
                continue;
            }
            peers.push(PeerView {
                id: t.id.clone(),
                name: t.name.clone(),
                platform: t.platform.clone(),
                status: PeerStatus::Offline,
                trusted: true,
                last_seen: 0,
                address: None,
                caps: Caps::all().to_wire(),
                group: t.group.clone(),
                note: t.note.clone(),
                game_port: 0,
                code: Some(t.code.clone()),
            });
        }
        // 外部文件（微信 / 文件 App 打开）归到「助手」这一档会话里。
        if g.jobs.iter().any(|j| j.peer_id == EXTERNAL_PEER_ID) {
            peers.push(PeerView {
                id: EXTERNAL_PEER_ID.into(),
                name: EXTERNAL_PEER_NAME.into(),
                platform: "local".into(),
                status: PeerStatus::Online,
                trusted: true,
                last_seen: now,
                address: None,
                caps: Vec::new(),
                group: "本机".into(),
                note: String::new(),
                game_port: 0,
                code: None,
            });
        }
        peers.sort_by(|a, b| {
            let ao = a.status == PeerStatus::Offline;
            let bo = b.status == PeerStatus::Offline;
            ao.cmp(&bo).then_with(|| a.name.cmp(&b.name))
        });
        // 台账同步帧是内部载荷，壳子既不该显示也不该计数（未读角标靠它）。
        let mut jobs: Vec<TransferJob> = g
            .jobs
            .iter()
            .filter(|j| !j.kind.is_internal())
            .cloned()
            .collect();
        jobs.sort_by(|a, b| b.created_at.cmp(&a.created_at));
        TransferSnapshot {
            self_id: hex(&g.id),
            self_name: g.name.clone(),
            code: g.code.clone(),
            running: g.running,
            receive_dir: g.receive_dir.to_string_lossy().to_string(),
            peers,
            jobs,
            notifications: g.notifications.iter().cloned().collect(),
            event_seq: g.seq,
            error: g.error.clone(),
            retention_days: g.retention_days,
        }
    }

    /// 重新发一条失败的消息。文件和文本都按原内容重发，沿用这条记录（不新增消息）。
    pub fn retry_job(&self, job_id: &str) -> anyhow::Result<String> {
        let (payload, lock, peer_id) = {
            let mut g = self.inner.lock().unwrap();
            let pos = g
                .jobs
                .iter()
                .position(|j| j.id == job_id)
                .ok_or_else(|| anyhow::anyhow!("消息不存在"))?;
            // 先把要用到的字段抄出来，后面还要借用 g.trusted。
            let (
                direction,
                state,
                peer_id,
                stored_code,
                kind,
                saved_text,
                source_path,
            ) = {
                let job = &mut g.jobs[pos];
                (
                    job.direction,
                    job.state,
                    job.peer_id.clone(),
                    job.queued_code.clone().filter(|c| !c.trim().is_empty()),
                    job.kind,
                    job.text.clone(),
                    job.source_path.clone(),
                )
            };
            anyhow::ensure!(
                direction == TransferDirection::Send,
                "只能重发自己发出去的消息"
            );
            // 「等待对方上线」也允许手动重发：重启后自动补发没走通时，用户得能自己推一次。
            anyhow::ensure!(
                matches!(
                    state,
                    TransferState::Failed | TransferState::Canceled | TransferState::WaitingConnection
                ),
                "这条消息不在可重发状态"
            );
            let code = stored_code
                .or_else(|| g.trusted.get(&peer_id).map(|t| t.code.clone()))
                .unwrap_or_default();
            anyhow::ensure!(!code.trim().is_empty(), "缺少对方口令，重新添加这台设备后再试");
            let payload = if kind == PayloadKind::Text || kind == PayloadKind::Ledger {
                let text = saved_text.ok_or_else(|| anyhow::anyhow!("这条消息没有内容"))?;
                SendPayload::Text {
                    text,
                    code: code.trim().to_string(),
                    kind,
                }
            } else {
                let path = source_path.ok_or_else(|| anyhow::anyhow!("找不到原文件，无法重发"))?;
                SendPayload::File {
                    path: PathBuf::from(path),
                    code: code.trim().to_string(),
                }
            };
            if let Some(j) = g.jobs.iter_mut().find(|j| j.id == job_id) {
                j.state = TransferState::Queued;
                j.error = None;
                j.transferred = 0;
                j.sha256_ok = None;
                j.queued_code = Some(code.trim().to_string());
                j.auto_sent = false;
                j.updated_at = now_unix();
            }
            let lock = g
                .peer_locks
                .entry(peer_id.clone())
                .or_insert_with(|| Arc::new(Mutex::new(())))
                .clone();
            g.dirty = true;
            g.changed();
            (payload, lock, peer_id)
        };

        let inner = self.inner.clone();
        let worker_job = job_id.to_string();
        let note = {
            let g = self.inner.lock().unwrap();
            g.jobs
                .iter()
                .find(|j| j.id == job_id)
                .and_then(|j| j.note.clone())
        };
        thread::spawn(move || {
            let _serial = lock.lock().unwrap();
            run_send_worker(&inner, &worker_job, &peer_id, payload, note, false);
        });
        Ok(job_id.to_string())
    }

    /// 入队一个发送任务，立即返回 job id；实际传输在后台线程。
    pub fn send_file(
        &self,
        peer_id: &str,
        path: &Path,
        code: &str,
        note: Option<String>,
    ) -> anyhow::Result<String> {
        anyhow::ensure!(!code.trim().is_empty(), "缺少对方连接口令");
        let meta = fs::metadata(path)?;
        anyhow::ensure!(meta.is_file(), "不是文件");
        // 微信/其它 App 容器里的文件，metadata 拿得到但真正 open 会被系统拒绝（TCC）。
        // 这里先试读一次：宁可当场报「读不了」，也别入队后把读失败错报成「对方离线」。
        ensure_readable(path)?;
        let file_name = path
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "file".into());

        let (job_id, lock, offline) = {
            let mut g = self.inner.lock().unwrap();
            let (peer_key, peer_name, last_seen) = {
                let peer = g
                    .peers
                    .get(peer_id)
                    .ok_or_else(|| anyhow::anyhow!("设备不在列表中"))?;
                (peer.id.clone(), peer.name.clone(), peer.last_seen)
            };
            // 对方离线也照样入列：状态记「等待」，等它上线由 flush_waiting 补发。
            let offline = now_unix() - last_seen > OFFLINE_AFTER_SECS;
            let job_id = hex(&random_id());
            g.jobs.push(TransferJob {
                id: job_id.clone(),
                peer_id: peer_key.clone(),
                peer_name,
                direction: TransferDirection::Send,
                state: if offline {
                    TransferState::WaitingConnection
                } else {
                    TransferState::Queued
                },
                file_name: file_name.clone(),
                size: meta.len(),
                transferred: 0,
                sha256_ok: None,
                error: if offline {
                    Some("等待对方上线".into())
                } else {
                    None
                },
                note: note.clone(),
                save_path: None,
                // 来源路径一直留着：离线补发要用，自己发出去的文件在会话里也要能打开、另存。
                source_path: Some(path.to_string_lossy().to_string()),
                queued_code: if offline { Some(code.trim().to_string()) } else { None },
                kind: PayloadKind::File,
                text: None,
                created_at: now_unix(),
                updated_at: now_unix(),
                envelope_id: None,
                favorite: false,
                auto_sent: false,
        files_cleared: false,
            });
            g.dirty = true;
            g.changed();
            let lock = g
                .peer_locks
                .entry(peer_key)
                .or_insert_with(|| Arc::new(Mutex::new(())))
                .clone();
            (job_id, lock, offline)
        };

        // 离线：先挂在消息列表里等对方上线，不发线程。
        if offline {
            return Ok(job_id);
        }

        let inner = self.inner.clone();
        let peer_id = peer_id.to_string();
        let path = path.to_path_buf();
        let code = code.trim().to_string();
        let worker_job = job_id.clone();
        thread::spawn(move || {
            let _serial = lock.lock().unwrap();
            run_send_worker(&inner, &worker_job, &peer_id, SendPayload::File { path, code }, note, false);
        });
        Ok(job_id)
    }

    /// 把外部来源（微信「用其它方式打开」、文件 App 分享）的文件登记成一条已收到的消息。
    /// 文件会被复制进接收目录，会话归属一个本地虚拟设备，不参与网络传输。
    pub fn ingest_file(&self, path: &Path, note: Option<String>) -> anyhow::Result<String> {
        let meta = fs::metadata(path)?;
        anyhow::ensure!(meta.is_file(), "不是文件");
        let file_name = path
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "file".into());

        let receive_dir = {
            let g = self.inner.lock().unwrap();
            g.receive_dir.clone()
        };
        fs::create_dir_all(&receive_dir)?;
        let target = unique_path(&receive_dir, &file_name);
        // 同一个卷上直接搬，跨卷（系统 Inbox 在别的容器）退回复制。
        if fs::rename(path, &target).is_err() {
            fs::copy(path, &target)?;
        }
        let size = fs::metadata(&target).map(|m| m.len()).unwrap_or(meta.len());

        let mut g = self.inner.lock().unwrap();
        let job_id = hex(&random_id());
        g.jobs.push(TransferJob {
            id: job_id.clone(),
            peer_id: EXTERNAL_PEER_ID.into(),
            peer_name: EXTERNAL_PEER_NAME.into(),
            direction: TransferDirection::Receive,
            state: TransferState::Received,
            file_name: file_name.clone(),
            size,
            transferred: size,
            sha256_ok: None,
            error: None,
            note,
            save_path: Some(target.to_string_lossy().to_string()),
            source_path: None,
            queued_code: None,
            kind: PayloadKind::File,
            text: None,
            created_at: now_unix(),
            updated_at: now_unix(),
            envelope_id: None,
            favorite: false,
        auto_sent: false,
        files_cleared: false,
        });
        g.dirty = true;
        g.notify("received", "已加入文件", &file_name);
        g.changed();
        Ok(job_id)
    }

    /// 入队一条纯文本消息；文本不落盘，只出现在会话里。
    pub fn send_text(
        &self,
        peer_id: &str,
        text: &str,
        code: &str,
        note: Option<String>,
    ) -> anyhow::Result<String> {
        anyhow::ensure!(!code.trim().is_empty(), "缺少对方连接口令");
        let text = text.trim().to_string();
        anyhow::ensure!(!text.is_empty(), "消息不能为空");
        anyhow::ensure!(
            text.chars().count() <= da_types::MAX_TEXT_CHARS,
            "消息太长（最多 {} 字）",
            da_types::MAX_TEXT_CHARS
        );

        let (job_id, lock, offline) = {
            let mut g = self.inner.lock().unwrap();
            let (peer_key, peer_name, last_seen) = {
                let peer = g
                    .peers
                    .get(peer_id)
                    .ok_or_else(|| anyhow::anyhow!("设备不在列表中"))?;
                (peer.id.clone(), peer.name.clone(), peer.last_seen)
            };
            // 与发文件一致：对方离线也入列，状态「等待」，上线后由 flush_waiting 补发。
            let offline = now_unix() - last_seen > OFFLINE_AFTER_SECS;
            let job_id = hex(&random_id());
            g.jobs.push(TransferJob {
                id: job_id.clone(),
                peer_id: peer_key.clone(),
                peer_name,
                direction: TransferDirection::Send,
                state: if offline {
                    TransferState::WaitingConnection
                } else {
                    TransferState::Queued
                },
                file_name: "文本消息".into(),
                size: 0,
                transferred: 0,
                sha256_ok: None,
                error: if offline {
                    Some("等待对方上线".into())
                } else {
                    None
                },
                note,
                save_path: None,
                source_path: None,
                queued_code: if offline { Some(code.trim().to_string()) } else { None },
                kind: PayloadKind::Text,
                text: Some(text.clone()),
                created_at: now_unix(),
                updated_at: now_unix(),
                envelope_id: None,
                favorite: false,
                auto_sent: false,
        files_cleared: false,
            });
            g.dirty = true;
            g.changed();
            let lock = g
                .peer_locks
                .entry(peer_key)
                .or_insert_with(|| Arc::new(Mutex::new(())))
                .clone();
            (job_id, lock, offline)
        };

        if offline {
            return Ok(job_id);
        }

        let inner = self.inner.clone();
        let peer_id = peer_id.to_string();
        let code = code.trim().to_string();
        let worker_job = job_id.clone();
        thread::spawn(move || {
            let _serial = lock.lock().unwrap();
            run_send_worker(
                &inner,
                &worker_job,
                &peer_id,
                SendPayload::Text {
                    text,
                    code,
                    kind: PayloadKind::Text,
                },
                None,
                false,
            );
        });
        Ok(job_id)
    }

    /// 发一条台账同步帧。
    ///
    /// 与 `send_text` 共用离线队列与重试：对端不在线就排队，上线后自动补发。
    /// 区别只有两点——信封类型是 `PayloadKind::Ledger`（壳子不显示），
    /// 长度上限按 `MAX_LEDGER_BYTES` 而不是 `MAX_TEXT_CHARS`。
    pub fn send_ledger(&self, peer_id: &str, frame: &str, code: &str) -> anyhow::Result<String> {
        anyhow::ensure!(!code.trim().is_empty(), "缺少对方连接口令");
        anyhow::ensure!(!frame.is_empty(), "台账帧不能为空");
        anyhow::ensure!(
            frame.len() <= da_types::MAX_LEDGER_BYTES,
            "台账帧太大（上限 {} 字节），该拆成分片",
            da_types::MAX_LEDGER_BYTES
        );

        let frame = frame.to_string();
        let (job_id, lock, offline) = {
            let mut g = self.inner.lock().unwrap();
            let (peer_key, peer_name, last_seen) = {
                let peer = g
                    .peers
                    .get(peer_id)
                    .ok_or_else(|| anyhow::anyhow!("设备不在列表中"))?;
                (peer.id.clone(), peer.name.clone(), peer.last_seen)
            };
            let offline = now_unix() - last_seen > OFFLINE_AFTER_SECS;
            let job_id = hex(&random_id());
            g.jobs.push(TransferJob {
                id: job_id.clone(),
                peer_id: peer_key.clone(),
                peer_name,
                direction: TransferDirection::Send,
                state: if offline {
                    TransferState::WaitingConnection
                } else {
                    TransferState::Queued
                },
                file_name: "台账同步".into(),
                size: 0,
                transferred: 0,
                sha256_ok: None,
                error: if offline {
                    Some("等待对方上线".into())
                } else {
                    None
                },
                note: None,
                save_path: None,
                source_path: None,
                queued_code: if offline { Some(code.trim().to_string()) } else { None },
                kind: PayloadKind::Ledger,
                text: Some(frame.clone()),
                created_at: now_unix(),
                updated_at: now_unix(),
                envelope_id: None,
                favorite: false,
                auto_sent: false,
                files_cleared: false,
            });
            g.dirty = true;
            g.changed();
            let lock = g
                .peer_locks
                .entry(peer_key)
                .or_insert_with(|| Arc::new(Mutex::new(())))
                .clone();
            (job_id, lock, offline)
        };

        if offline {
            return Ok(job_id);
        }

        let inner = self.inner.clone();
        let peer_id = peer_id.to_string();
        let code = code.trim().to_string();
        let worker_job = job_id.clone();
        thread::spawn(move || {
            let _serial = lock.lock().unwrap();
            run_send_worker(
                &inner,
                &worker_job,
                &peer_id,
                SendPayload::Text {
                    text: frame,
                    code,
                    kind: PayloadKind::Ledger,
                },
                None,
                false,
            );
        });
        Ok(job_id)
    }

    pub fn cancel(&self, job_id: &str) {
        let mut g = self.inner.lock().unwrap();
        if let Some(j) = g.job_mut(job_id) {
            if !j.state.is_finished() {
                j.state = TransferState::Canceled;
                j.updated_at = now_unix();
                g.dirty = true;
                g.changed();
            }
        }
    }

    /// 删除一条消息记录；接收目录里的实体文件一起删掉。
    /// 用户是明确点了删除，收藏状态不阻止删除。
    pub fn delete_job(&self, job_id: &str) -> bool {
        let mut g = self.inner.lock().unwrap();
        let Some(pos) = g.jobs.iter().position(|j| j.id == job_id) else {
            return false;
        };
        let job = g.jobs.remove(pos);
        if let Some(path) = job.save_path.as_ref() {
            let p = Path::new(path);
            let dir = g.receive_dir.clone();
            if p.parent() == Some(dir.as_path()) {
                let _ = fs::remove_file(p);
            }
        }
        g.dirty = true;
        g.changed();
        true
    }

    /// 「删除文件」：只删这一条的文件，消息记录留着。
    /// 文件从文件列表隐藏，聊天里那条消息照常在，壳子按 files_cleared 显示「文件已删除」。
    pub fn clear_job_file(&self, job_id: &str) -> bool {
        let mut g = self.inner.lock().unwrap();
        let receive = g.receive_dir.clone();
        let Some(pos) = g.jobs.iter().position(|j| j.id == job_id) else {
            return false;
        };
        let job = &mut g.jobs[pos];
        // 文字消息没有文件；还在传的不让删，免得删到一半文件又写回来。
        if job.kind == PayloadKind::Text || !job.state.is_finished() {
            return false;
        }
        if job.files_cleared {
            return true;
        }
        if let Some(p) = job.save_path.clone() {
            let path = Path::new(&p);
            if path.parent() == Some(receive.as_path()) {
                let _ = fs::remove_file(path);
            }
        }
        job.files_cleared = true;
        job.updated_at = now_unix();
        g.dirty = true;
        g.changed();
        true
    }

    /// 文件页的「清空已完成」：只把已完成文件从文件列表隐藏，不删聊天记录，也不删磁盘文件；
    /// 消息记录（含文件消息）交给保留期清理。
    pub fn clear_finished(&self) {
        let mut g = self.inner.lock().unwrap();
        let receive = g.receive_dir.clone();
        let mut touched = false;
        for j in g.jobs.iter_mut() {
            if j.state.is_finished()
                && !j.favorite
                && j.kind != PayloadKind::Text
                && !j.files_cleared
            {
                // 真正删掉接收目录里的文件，释放空间；只删接收目录内的，不碰用户的其它文件。
                if let Some(p) = j.save_path.as_deref() {
                    let path = Path::new(p);
                    if path.parent() == Some(receive.as_path()) {
                        let _ = fs::remove_file(path);
                    }
                }
                j.files_cleared = true;
                touched = true;
            }
        }
        if touched {
            g.dirty = true;
            g.changed();
        }
    }

    // MARK: - 消息历史 / 收藏 / 保留期

    pub fn retention_days(&self) -> u32 {
        self.inner.lock().unwrap().retention_days
    }

    /// 改保留天数并立即落盘（0 = 永久保留）。
    pub fn set_retention_days(&self, days: u32) {
        let mut g = self.inner.lock().unwrap();
        g.retention_days = days;
        g.save_settings();
    }

    /// 手动清理 N 天前的消息；返回 (删掉的消息数, 物理删除的文件数)。
    pub fn prune_older_than(&self, days: u32) -> (usize, usize) {
        let mut g = self.inner.lock().unwrap();
        let r = g.prune_inner(days);
        g.save_jobs();
        r
    }

    /// 收藏 / 取消收藏单条消息。返回是否命中。
    pub fn set_favorite(&self, job_id: &str, favorite: bool) -> bool {
        let mut g = self.inner.lock().unwrap();
        let hit = if let Some(j) = g.job_mut(job_id) {
            j.favorite = favorite;
            true
        } else {
            false
        };
        if hit {
            g.dirty = true;
            g.changed();
        }
        hit
    }

    /// 运行时改名：下一次发现包/心跳就广播新名字，不必重启传输服务。
    pub fn set_name(&self, name: &str) {
        let name = name.trim();
        if name.is_empty() {
            return;
        }
        let mut g = self.inner.lock().unwrap();
        if g.name != name {
            g.name = name.to_string();
            g.dirty = true;
            g.changed();
        }
    }

    pub fn stop(&self) {
        self.stopped.store(true, Ordering::Relaxed);
        self.inner.lock().unwrap().running = false;
    }

    #[cfg(test)]
    pub(crate) fn add_peer_for_test(&self, id: &str, name: &str, addr: SocketAddr) {
        let mut g = self.inner.lock().unwrap();
        g.peers.insert(
            id.to_string(),
            PeerRec {
                id: id.to_string(),
                name: name.to_string(),
                platform: Platform::Macos,
                addr: addr.ip(),
                port: addr.port(),
                discovery_port: addr.port(),
                caps: Caps::all().to_wire(),
                last_seen: now_unix(),
                trusted: false,
                busy: false,
                game_port: 0,
            },
        );
    }

    /// 测试用：登记一个「已经离线」的设备，模拟对方关掉之后再发消息。
    #[cfg(test)]
    pub(crate) fn add_offline_peer_for_test(&self, id: &str, name: &str, addr: SocketAddr) {
        let mut g = self.inner.lock().unwrap();
        g.peers.insert(
            id.to_string(),
            PeerRec {
                id: id.to_string(),
                name: name.to_string(),
                platform: Platform::Macos,
                addr: addr.ip(),
                port: addr.port(),
                discovery_port: addr.port(),
                caps: Caps::all().to_wire(),
                last_seen: now_unix() - OFFLINE_AFTER_SECS - 5,
                trusted: false,
                busy: false,
                game_port: 0,
            },
        );
    }

    /// 测试用：把设备置为在线并触发一次补发（等价于收到它的广播包）。
    #[cfg(test)]
    pub(crate) fn bring_online_for_test(&self, id: &str, addr: SocketAddr) {
        {
            let mut g = self.inner.lock().unwrap();
            if let Some(p) = g.peers.get_mut(id) {
                p.addr = addr.ip();
                p.port = addr.port();
                p.discovery_port = addr.port();
                p.last_seen = now_unix();
            }
        }
        flush_waiting(&self.inner, id);
    }

    #[cfg(test)]
    pub(crate) fn tcp_addr(&self) -> SocketAddr {
        let g = self.inner.lock().unwrap();
        SocketAddr::new(IpAddr::V4(std::net::Ipv4Addr::LOCALHOST), g.tcp_port)
    }

    #[cfg(test)]
    pub(crate) fn receive_dir(&self) -> PathBuf {
        self.inner.lock().unwrap().receive_dir.clone()
    }
}

impl Drop for Service {
    fn drop(&mut self) {
        // 线程各自持有 Arc<Inner>，不能靠 strong_count 判断生命周期；
        // Service 只有一个所有者，析构即停。
        self.stopped.store(true, Ordering::Relaxed);
        if let Ok(mut g) = self.inner.lock() {
            g.running = false;
            // 退出前把还没落盘的改动补上，别丢掉最后几条消息。
            g.save_jobs();
        }
    }
}

fn load_or_create_id(dir: &Path) -> [u8; 16] {
    let path = dir.join("device.json");
    if let Ok(raw) = fs::read_to_string(&path) {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
            if let Some(id) = v.get("id").and_then(|s| s.as_str()).and_then(unhex16) {
                return id;
            }
        }
    }
    let id = random_id();
    let _ = fs::write(
        &path,
        serde_json::json!({ "id": hex(&id) }).to_string(),
    );
    id
}

fn load_or_create_code(dir: &Path) -> String {
    let path = dir.join("code.txt");
    if let Ok(raw) = fs::read_to_string(&path) {
        let code = raw.trim();
        if code.chars().count() == 4 && code.chars().all(|c| c.is_ascii_digit()) {
            return code.to_string();
        }
    }
    let code = random_code();
    let _ = fs::write(&path, &code);
    code
}

fn load_trusted(dir: &Path) -> HashMap<String, TrustedPeer> {
    let path = dir.join("trusted_peers.json");
    let Ok(raw) = fs::read_to_string(path) else {
        return HashMap::new();
    };
    let Ok(list) = serde_json::from_str::<Vec<TrustedPeer>>(&raw) else {
        return HashMap::new();
    };
    list.into_iter().map(|p| (p.id.clone(), p)).collect()
}

fn load_retention(dir: &Path) -> u32 {
    let path = dir.join("settings.json");
    let Ok(raw) = fs::read_to_string(path) else {
        return DEFAULT_RETENTION_DAYS;
    };
    serde_json::from_str::<serde_json::Value>(&raw)
        .ok()
        .and_then(|v| v.get("retention_days").and_then(|d| d.as_u64()))
        .map(|d| d as u32)
        .unwrap_or(DEFAULT_RETENTION_DAYS)
}

/// 读回历史消息。上次没跑完的任务标成失败，免得重启后一直显示"传输中"。
fn load_jobs(dir: &Path) -> Vec<TransferJob> {
    let path = dir.join("messages.json");
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return Vec::new();
    };
    let Ok(mut jobs) = serde_json::from_value::<Vec<TransferJob>>(
        v.get("jobs").cloned().unwrap_or(serde_json::Value::Null),
    ) else {
        return Vec::new();
    };
    // 上次还在发（不是离线排队）的任务，queued_code 可能是空的；
    // 重启后要发就得有口令，这里按信任列表补上，否则重发和自动补发都过不去。
    let trusted = load_trusted(dir);
    for j in jobs.iter_mut() {
        if j.state.is_finished() {
            continue;
        }
        // 自己发出去、还在排队/等待的消息：进程是被关掉的，不是发不出去。
        // 留着「等待」，对方下次广播时由 flush_waiting 自动补发。
        let sendable = j.direction == TransferDirection::Send
            && match j.kind {
                PayloadKind::Text | PayloadKind::Ledger => j.text.is_some(),
                _ => j.source_path.is_some(),
            };
        if sendable {
            j.state = TransferState::WaitingConnection;
            j.error = Some("等待对方上线".into());
            let has_code = j
                .queued_code
                .as_ref()
                .map(|c| !c.trim().is_empty())
                .unwrap_or(false);
            if !has_code {
                if let Some(t) = trusted.get(&j.peer_id) {
                    if !t.code.trim().is_empty() {
                        j.queued_code = Some(t.code.clone());
                    }
                }
            }
        } else {
            j.state = TransferState::Failed;
            j.error = Some("上次未完成".into());
        }
    }
    jobs
}

fn accept_loop(listener: TcpListener, inner: Arc<Mutex<Inner>>, stopped: Arc<AtomicBool>) {
    while !stopped.load(Ordering::Relaxed) {
        match listener.accept() {
            Ok((stream, addr)) => {
                let _ = stream.set_nonblocking(false);
                log::debug!("da-net accept from {addr}");
                let inner = inner.clone();
                thread::spawn(move || handle_conn(Box::new(stream), inner));
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(80));
            }
            Err(e) => {
                log::warn!("da-net accept error: {e}");
                thread::sleep(Duration::from_millis(200));
            }
        }
    }
}

fn start_discovery(inner: Arc<Mutex<Inner>>, stopped: Arc<AtomicBool>, port: u16) {
    // 端口被占（同机跑第二个实例、旧进程没退干净、被别的程序占了）就顺延往后试，
    // 找到一个能绑的为止；实在都不行再退到系统分配的临时端口。
    // 真实端口会写进广播包（udp_port），其他设备按它更新，不会再出现「半聋」。
    let mut socket = None;
    let mut last_err = String::new();
    let try_range: Vec<u16> = if port == 0 {
        vec![0]
    } else {
        (0..=DISCOVERY_PORT_SPAN)
            .map(|d| port.saturating_add(d))
            .collect()
    };
    for p in try_range {
        match UdpSocket::bind(("0.0.0.0", p)) {
            Ok(s) => {
                let actual = s.local_addr().map(|a| a.port()).unwrap_or(0);
                if p != port {
                    log::warn!("UDP 发现端口 {port} 不可用（{last_err}），改用 {actual}");
                }
                socket = Some(s);
                break;
            }
            Err(e) => last_err = e.to_string(),
        }
    }
    let Some(socket) = socket else {
        let msg = format!("UDP 发现端口 {port} 不可用：{last_err}");
        log::warn!("{msg}");
        inner.lock().unwrap().error = Some(msg);
        return;
    };
    {
        let actual = socket.local_addr().map(|a| a.port()).unwrap_or(0);
        inner.lock().unwrap().discovery_port = actual;
    }
    let _ = socket.set_broadcast(true);
    let _ = socket.join_multicast_v4(&MULTICAST_GROUP.into(), &[0, 0, 0, 0].into());
    let _ = socket.set_read_timeout(Some(Duration::from_millis(600)));
    if let Ok(clone) = socket.try_clone() {
        inner.lock().unwrap().discovery_socket = Some(clone);
    }

    let rx_socket = socket.try_clone();
    let rx_inner = inner.clone();
    let rx_stopped = stopped.clone();
    thread::spawn(move || {
        let Ok(socket) = rx_socket else { return };
        let mut buf = [0u8; 4096];
        while !rx_stopped.load(Ordering::Relaxed) {
            match socket.recv_from(&mut buf) {
                Ok((n, src)) => {
                    if let Ok(pkt) = serde_json::from_slice::<DiscoveryPacket>(&buf[..n]) {
                        let is_reply = pkt.reply;
                        process_discovery(&rx_inner, pkt, src);
                        // 单向广播被路由器/系统拦掉时，用单播把「我也在」回给对方。
                        if !is_reply {
                            let mut reply = {
                                let g = rx_inner.lock().unwrap();
                                discovery_packet(&g)
                            };
                            reply.reply = true;
                            let bytes = serde_json::to_vec(&reply).unwrap_or_default();
                            let _ = socket.send_to(&bytes, src);
                        }
                    }
                }
                Err(_) => {}
            }
        }
    });

    let tx_inner = inner.clone();
    let tx_stopped = stopped.clone();
    thread::spawn(move || {
        let target_broadcast: SocketAddr = ([255, 255, 255, 255], port).into();
        let target_multi: SocketAddr = (MULTICAST_GROUP, port).into();
        while !tx_stopped.load(Ordering::Relaxed) {
            let (pkt, peers) = {
                let g = tx_inner.lock().unwrap();
                (
                    discovery_packet(&g),
                    g.peers
                        .values()
                        .map(|p| SocketAddr::new(p.addr, p.discovery_port))
                        .collect::<Vec<_>>(),
                )
            };
            let bytes = serde_json::to_vec(&pkt).unwrap_or_default();
            // 按端口区间全扫一遍：别人 47200 被占挪到 47201 也能收到。
            let base = target_broadcast.port();
            for d in 0..=DISCOVERY_PORT_SPAN {
                let to = SocketAddr::from(([255, 255, 255, 255], base.saturating_add(d)));
                let _ = socket.send_to(&bytes, to);
            }
            let _ = socket.send_to(&bytes, target_multi);
            for peer in peers {
                let _ = socket.send_to(&bytes, peer);
            }
            for _ in 0..(HEARTBEAT_SECS * 10) {
                if tx_stopped.load(Ordering::Relaxed) {
                    return;
                }
                thread::sleep(Duration::from_millis(100));
            }
        }
    });
}

fn discovery_packet(g: &Inner) -> DiscoveryPacket {
    let busy = g
        .jobs
        .iter()
        .any(|j| matches!(j.state, TransferState::Sending | TransferState::Receiving));
    DiscoveryPacket {
        v: 2,
        id: hex(&g.id),
        name: g.name.clone(),
        plat: g.platform.as_str().to_string(),
        port: g.tcp_port,
        udp_port: g.discovery_port,
        fp: hex(&g.id[..8]),
        caps: Caps::all().to_wire(),
        code: true,
        busy,
        reply: false,
        game_port: g.game_port,
    }
}

fn process_discovery(inner: &Arc<Mutex<Inner>>, pkt: DiscoveryPacket, src: SocketAddr) {
    let Some(id) = unhex16(&pkt.id) else { return };
    let id = hex(&id);
    let mut g = match inner.lock() {
        Ok(g) => g,
        Err(_) => return,
    };
    if pkt.v != 2 || id == hex(&g.id) || pkt.port == 0 {
        return;
    }
    let now = now_unix();
    // 从 trusted_peers.json 种进来的占位记录 last_seen=0，这次真收到包也算首次出现。
    let is_new = g.peers.get(&id).map(|p| p.last_seen == 0).unwrap_or(true);
    // 之前判离线（或压根没见过）的设备这次发来广播 = 上线，需要补发排队消息。
    let came_online = g
        .peers
        .get(&id)
        .map(|p| now - p.last_seen > OFFLINE_AFTER_SECS)
        .unwrap_or(true);
    let is_trusted = g.trusted.contains_key(&id);
    g.peers.insert(
        id.clone(),
        PeerRec {
            id: id.clone(),
            name: pkt.name,
            platform: Platform::from_wire(&pkt.plat),
            addr: src.ip(),
            port: pkt.port,
            discovery_port: if pkt.udp_port > 0 { pkt.udp_port } else { src.port() },
            caps: pkt.caps,
            last_seen: now,
            trusted: is_trusted,
            busy: pkt.busy,
            game_port: pkt.game_port,
        },
    );
    if is_trusted {
        let ip = src.ip().to_string();
        let port = src.port();
        if let Some(t) = g.trusted.get_mut(&id) {
            if t.addr != ip || t.port != port {
                t.addr = ip;
                t.port = port;
                g.save_trusted();
            }
        }
    }
    if is_new {
        let name = g.peers.get(&id).map(|p| p.name.clone()).unwrap_or_default();
        g.notify("peer_online", "发现设备", &name);
    } else {
        // 老设备每次广播也要叫一声：在线状态是从 last_seen 算出来的，
        // 不发事件的话壳子会一直显示「离线」。
        g.changed();
    }
    drop(g);
    // 上线即补发：把离线期间排队的消息按顺序放出去。
    if came_online {
        flush_waiting(inner, &id);
    }
}

/// 发给某个设备时先问壳子：有没有直连通道。没有（或开失败）再走 TCP。
fn dial(
    inner: &Arc<Mutex<Inner>>,
    peer_id: &str,
    addr: SocketAddr,
    connect: Duration,
    io_timeout: Duration,
) -> anyhow::Result<Box<dyn Stream>> {
    let connector = { inner.lock().unwrap().connector.clone() };
    if let Some(c) = connector {
        match c.open(peer_id) {
            Ok(s) => return Ok(s),
            Err(e) => eprintln!("da-net: 直连通道不可用 ({peer_id}): {e}，回退 TCP {}", addr),
        }
    }
    match open_stream(addr, connect, io_timeout) {
        Ok(s) => Ok(s),
        Err(e) => {
            eprintln!("da-net: TCP 连接 {addr} 也失败: {e}");
            Err(e)
        }
    }
}

/// 建一条出站连接。默认走 TCP；接 MC 时按目标通道换实现，上层不用改。
fn open_stream(addr: SocketAddr, connect: Duration, io_timeout: Duration) -> anyhow::Result<Box<dyn Stream>> {
    let s = TcpStream::connect_timeout(&addr, connect)?;
    let mut s = s;
    s.set_timeouts(io_timeout, io_timeout)?;
    Ok(Box::new(s))
}

fn handle_conn(mut stream: Box<dyn Stream>, inner: Arc<Mutex<Inner>>) {
    let _ = stream.set_timeouts(Duration::from_secs(30), Duration::from_secs(30));
    let from_ip = stream.peer_ip();

    let hello = match read_frame(&mut stream) {
        Ok(Frame::Hello(h)) => h,
        Ok(_) => return,
        Err(e) => {
            log::debug!("da-net hello read failed: {e}");
            return;
        }
    };

    // 收到任何 TCP 握手都说明对方在线，立刻续命，避免 UI 只看 UDP 广播。
    inner
        .lock()
        .unwrap()
        .touch_peer(&hello.from_id, from_ip);

    // 口令冷却
    if let Some(ip) = from_ip {
        let g = inner.lock().unwrap();
        if let Some((fails, until)) = g.bad_code.get(&ip) {
            if *fails >= 5 && until.elapsed() < Duration::from_secs(60) {
                drop(g);
                let _ = write_frame(
                    &mut stream,
                    &Frame::Accept(Accept {
                        accept: false,
                        offset: 0,
                        reason: Some("rate_limited".into()),
                    }),
                );
                return;
            }
        }
    }

    let expected_code = inner.lock().unwrap().code.clone();
    if hello.code.trim() != expected_code {
        if let Some(ip) = from_ip {
            let mut g = inner.lock().unwrap();
            let e = g.bad_code.entry(ip).or_insert((0, Instant::now()));
            if e.1.elapsed() > Duration::from_secs(60) {
                *e = (0, Instant::now());
            }
            e.0 += 1;
            g.notify("bad_code", "口令错误", &format!("来自 {} 的连接", ip));
        }
        let _ = write_frame(
            &mut stream,
            &Frame::Accept(Accept {
                accept: false,
                offset: 0,
                reason: Some("bad_code".into()),
            }),
        );
        return;
    }

    let env = hello.envelope;
    if env.validate().is_err() {
        let _ = write_frame(
            &mut stream,
            &Frame::Accept(Accept {
                accept: false,
                offset: 0,
                reason: Some("bad_envelope".into()),
            }),
        );
        return;
    }

    // 添加设备的口令探针：握手成功即可，不产生任何消息或文件记录。
    if env.kind == PayloadKind::Text && env.text.as_deref() == Some(VERIFY_MAGIC) {
        let _ = write_frame(
            &mut stream,
            &Frame::Accept(Accept {
                accept: true,
                offset: 0,
                reason: None,
            }),
        );
        let _ = read_frame(&mut stream);
        let _ = write_frame(
            &mut stream,
            &Frame::Bye(Bye {
                ok: true,
                sha256_ok: true,
            }),
        );
        // 对方加我，我也把对方加进来，并存下它的口令：配对是双向的。
        let from_id = hello.from_id.trim().to_string();
        let self_id = hex(&inner.lock().unwrap().id);
        if !from_id.is_empty() && from_id != self_id {
            let mut g = inner.lock().unwrap();
            let plat = if hello.from_plat.is_empty() {
                g.peers
                    .get(&from_id)
                    .map(|p| p.platform)
                    .unwrap_or(Platform::Macos)
            } else {
                Platform::from_wire(&hello.from_plat)
            };
            let addr_ip = from_ip.unwrap_or_else(|| {
                g.peers
                    .get(&from_id)
                    .map(|p| p.addr)
                    .unwrap_or(std::net::Ipv4Addr::UNSPECIFIED.into())
            });
            let tcp = if hello.from_port > 0 {
                hello.from_port
            } else {
                g.peers.get(&from_id).map(|p| p.port).unwrap_or(0)
            };
            let name = if hello.from_name.trim().is_empty() {
                from_id.clone()
            } else {
                hello.from_name.trim().to_string()
            };
            let rec = g.trusted.get(&from_id).cloned();
            let group = rec
                .as_ref()
                .map(|r| r.group.clone())
                .unwrap_or_else(|| "未分组".to_string());
            // 单播口用对方广播里的端口；没有就走默认发现端口，等它下次广播再纠正。
            let disc_port = g
                .peers
                .get(&from_id)
                .map(|p| p.discovery_port)
                .unwrap_or(DISCOVERY_PORT);
            let game_port = g.peers.get(&from_id).map(|p| p.game_port).unwrap_or(0);
            g.peers.insert(
                from_id.clone(),
                PeerRec {
                    id: from_id.clone(),
                    name: name.clone(),
                    platform: plat,
                    addr: addr_ip,
                    port: tcp,
                    discovery_port: disc_port,
                    caps: Caps::all().to_wire(),
                    last_seen: now_unix(),
                    trusted: true,
                    busy: false,
                    game_port,
                },
            );
            g.trusted.insert(
                from_id.clone(),
                TrustedPeer {
                    id: from_id.clone(),
                    name: name.clone(),
                    platform: plat.as_str().to_string(),
                    group,
                    // 对端认领时先没有备注；本机之前若加过，下面 get_mut 那段不会走到这里。
                    note: String::new(),
                    addr: addr_ip.to_string(),
                    port: disc_port,
                    code: hello.from_code.trim().to_string(),
                },
            );
            g.save_trusted();
            g.notify("added", "已添加设备", &name);
            g.changed();
        }
        return;
    }

    // 纯文本 / 台账帧：不走文件落盘与分块，握手后等 Bye 即可。
    if matches!(env.kind, PayloadKind::Text | PayloadKind::Ledger) {
        let job_id = hex(&env.id);
        let peer_id = hello.from_id.clone();
        let peer_name = hello.from_name.clone();
        let text = env.text.clone().unwrap_or_default();
        // 同 id 且已经收完的就是对面重发：直接确认，别再插一条。
        // 以前是「删掉旧的、重新来一遍」，重发会让消息重复出现并跳回列表最下面。
        let duplicate = {
            let g = inner.lock().unwrap();
            g.jobs.iter().any(|j| {
                j.id == job_id
                    && j.direction == TransferDirection::Receive
                    && j.state == TransferState::Received
            })
        };
        if env.kind == PayloadKind::Ledger {
            // 台账帧：排队等门面层来取，绝不进消息列表。
            let mut g = inner.lock().unwrap();
            g.ledger_inbox.push(LedgerInbox {
                peer_id: hello.from_id.clone(),
                peer_name: hello.from_name.clone(),
                frame: text.clone(),
            });
            // 一帧换一帧，不会无限涨。丢掉的帧意味着增量链断了：
            // 留个记号，门面层下一次 tick 会把对应台账的基线作废、退全量。
            if g.ledger_inbox.len() > 64 {
                let drop = g.ledger_inbox.len() - 64;
                g.ledger_inbox.drain(..drop);
                g.ledger_overflow = true;
            }
            // 叫一声：台账帧的「收下」也要让门面层马上跑一次 tick，
            // 否则对方删了一行，得等到下一次 8 秒轮询才看得见。
            g.changed();
        } else if !duplicate {
            let mut g = inner.lock().unwrap();
            g.jobs.retain(|j| j.id != job_id);
            g.jobs.push(TransferJob {
                id: job_id.clone(),
                peer_id,
                peer_name: peer_name.clone(),
                direction: TransferDirection::Receive,
                state: TransferState::Receiving,
                file_name: if env.kind == PayloadKind::Ledger {
                    "台账同步".into()
                } else {
                    "文本消息".into()
                },
                size: 0,
                transferred: 0,
                sha256_ok: None,
                error: None,
                note: env.note.clone(),
                save_path: None,
                source_path: None,
                queued_code: None,
                kind: env.kind,
                text: Some(text.clone()),
                created_at: now_unix(),
                updated_at: now_unix(),
                envelope_id: None,
                favorite: false,
                auto_sent: false,
                files_cleared: false,
            });
            g.dirty = true;
        }
        if write_frame(
            &mut stream,
            &Frame::Accept(Accept {
                accept: true,
                offset: 0,
                reason: None,
            }),
        )
        .is_err()
        {
            return;
        }
        let mut saw_bye = false;
        loop {
            match read_frame(&mut stream) {
                Ok(Frame::Bye(_)) => {
                    saw_bye = true;
                    break;
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        let mut g = inner.lock().unwrap();
        if duplicate {
            // 重发：消息早就在列表里了，只回 Bye 让对面收尾。
        } else {
            if let Some(j) = g.job_mut(&job_id) {
                // 正文在 Hello 里就已经整包收到了，Bye 只是发送端的收尾确认。
                j.state = TransferState::Received;
                j.error = None;
                j.updated_at = now_unix();
            }
            if env.kind != PayloadKind::Ledger {
                let preview: String = text.chars().take(40).collect();
                // 状态已经是 Received，提醒就跟状态保持一致：没等到 Bye 也只是收尾丢了，别再报失败。
                g.notify(
                    "received",
                    "收到消息",
                    &format!("{preview} · 来自 {peer_name}"),
                );
            }
        }
        drop(g);
        let _ = write_frame(
            &mut stream,
            &Frame::Bye(Bye {
                ok: saw_bye,
                sha256_ok: true,
            }),
        );
        return;
    }

    let job_id = hex(&env.id);
    let name = sanitize_file_name(env.name.as_deref());
    let (receive_dir, part_path) = {
        let g = inner.lock().unwrap();
        let part = g
            .receive_dir
            .join(format!(".{}.{}.part", &job_id[..8], name));
        (g.receive_dir.clone(), part)
    };
    let offset = if hello.want_offset > 0 {
        fs::metadata(&part_path).map(|m| m.len()).unwrap_or(0).min(env.size)
    } else {
        0
    };

    let mut file = match OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(offset == 0)
        .open(&part_path)
    {
        Ok(f) => f,
        Err(e) => {
            let _ = write_frame(
                &mut stream,
                &Frame::Accept(Accept {
                    accept: false,
                    offset: 0,
                    reason: Some(format!("disk: {e}")),
                }),
            );
            return;
        }
    };
    if offset > 0 && file.seek(SeekFrom::Start(offset)).is_err() {
        return;
    }
    if write_frame(
        &mut stream,
        &Frame::Accept(Accept {
            accept: true,
            offset,
            reason: None,
        }),
    )
    .is_err()
    {
        return;
    }

    let peer_id = hello.from_id.clone();
    let peer_name = hello.from_name.clone();
    // 同一个信封重收：先把旧任务里已经落盘的文件记下来，等新一次接收完成后再清理，
    // 否则旧文件会一直留在接收目录里（新的走 unique_path，不会覆盖它）。
    let mut stale_paths: Vec<PathBuf> = Vec::new();
    {
        let mut g = inner.lock().unwrap();
        for old in g.jobs.iter().filter(|j| j.id == job_id) {
            if let Some(path) = old.save_path.as_ref() {
                stale_paths.push(PathBuf::from(path));
            }
        }
        g.jobs.retain(|j| j.id != job_id);
        g.jobs.push(TransferJob {
            id: job_id.clone(),
            peer_id,
            peer_name: peer_name.clone(),
            direction: TransferDirection::Receive,
            state: TransferState::Receiving,
            file_name: name.clone(),
            size: env.size,
            transferred: offset,
            sha256_ok: None,
            error: None,
            note: env.note.clone(),
            save_path: None,
            source_path: None,
            queued_code: None,
            kind: env.kind,
            text: None,
            created_at: now_unix(),
            updated_at: now_unix(),
            envelope_id: None,
            favorite: false,
        auto_sent: false,
        files_cleared: false,
        });
        g.dirty = true;
    }

    let mut hasher = Sha256::new();
    if offset > 0 {
        if let Ok(mut old) = File::open(&part_path) {
            let mut buf = vec![0u8; CHUNK_BYTES];
            let mut left = offset;
            while left > 0 {
                let want = (left as usize).min(buf.len());
                match old.read(&mut buf[..want]) {
                    Ok(0) => break,
                    Ok(n) => {
                        hasher.update(&buf[..n]);
                        left -= n as u64;
                    }
                    Err(_) => break,
                }
            }
        }
    }

    let mut received = offset;
    let mut saw_bye = false;
    let mut canceled = false;
    loop {
        match read_frame(&mut stream) {
            Ok(Frame::Chunk { data, .. }) => {
                if file.write_all(&data).is_err() {
                    break;
                }
                hasher.update(&data);
                received += data.len() as u64;
                {
                    let mut g = inner.lock().unwrap();
                    if let Some(j) = g.job_mut(&job_id) {
                        j.transferred = received;
                        j.updated_at = now_unix();
                    }
                    g.changed();
                }
                if write_frame(&mut stream, &Frame::Ack(Ack { bytes: received })).is_err() {
                    break;
                }
                if inner.lock().unwrap().is_canceled(&job_id) {
                    canceled = true;
                    break;
                }
            }
            Ok(Frame::Bye(_)) => {
                saw_bye = true;
                break;
            }
            Ok(_) => {}
            Err(e) => {
                log::debug!("receive frame ended: {e}");
                break;
            }
        }
    }
    let _ = file.flush();
    drop(file);

    let digest: [u8; 32] = hasher.finalize().into();
    let sha_ok = env.sha256.map(|want| want == digest).unwrap_or(false);
    let complete = saw_bye && received == env.size && sha_ok;

    let final_path = if complete {
        let target = unique_path(&receive_dir, &name);
        if fs::rename(&part_path, &target).is_ok() {
            Some(target)
        } else {
            None
        }
    } else {
        None
    };
    let complete = complete && final_path.is_some();

    if canceled {
        let _ = write_frame(
            &mut stream,
            &Frame::Error(ErrorFrame {
                code: "canceled".into(),
                message: "接收方已取消".into(),
            }),
        );
        let mut g = inner.lock().unwrap();
        if let Some(j) = g.job_mut(&job_id) {
            j.state = TransferState::Canceled;
            j.error = Some("已取消".into());
            j.transferred = received;
            j.updated_at = now_unix();
        }
        g.notify("canceled", "已取消", &format!("{name} · 来自 {peer_name}"));
        drop(g);
        let _ = fs::remove_file(&part_path);
        return;
    }

    let mut g = inner.lock().unwrap();
    if let Some(j) = g.job_mut(&job_id) {
        j.transferred = received;
        j.sha256_ok = Some(sha_ok);
        j.save_path = final_path.as_ref().map(|p| p.to_string_lossy().to_string());
        // 重新收到文件后让它重新出现在文件列表里。
        if final_path.is_some() {
            j.files_cleared = false;
        }
        // 重新收到文件（例如对方重发同一信封）时，让它重新出现在文件列表里。
        if j.save_path.is_some() {
            j.files_cleared = false;
        }
        j.state = if complete {
            TransferState::Received
        } else {
            TransferState::Failed
        };
        j.error = if complete {
            None
        } else if !sha_ok {
            Some("校验失败（SHA-256 不一致）".into())
        } else {
            Some("传输中断".into())
        };
        j.updated_at = now_unix();
    }
    let title = if complete { "收到文件" } else { "接收失败" };
    g.notify(
        if complete { "received" } else { "receive_failed" },
        title,
        &format!("{name} · 来自 {peer_name}"),
    );
    drop(g);
    // 同一信封重收成功：旧的物理文件已经没人指向了，顺手删掉，别在接收目录里越堆越多。
    // 只有新文件真的落盘才删，接收失败时旧文件留着还能用。
    if complete {
        for old in &stale_paths {
            if old.starts_with(&receive_dir) && old.exists() && Some(old.as_path()) != final_path.as_ref().map(|p| p.as_path()) {
                let _ = fs::remove_file(old);
            }
        }
    }
    let _ = write_frame(
        &mut stream,
        &Frame::Bye(Bye {
            ok: complete,
            sha256_ok: sha_ok,
        }),
    );
}

/// 一次待发出的载荷：排队补发时靠它重建 worker 参数。
enum SendPayload {
    File { path: PathBuf, code: String },
    /// `kind` 决定信封类型：用户消息是 `Text`，台账同步帧是 `Ledger`（内部载荷，不进列表）。
    Text {
        text: String,
        code: String,
        kind: PayloadKind,
    },
}

/// 跑一个发送 worker，并把失败统一收口：
/// 排队补发时如果对端又掉了（还没真正连上），退回「等待」，等下次上线再试。
/// 这条任务的信封 id：第一次发时生成并存进任务，之后重发沿用同一个。
/// 对面收到重复 id 会覆盖旧记录而不是再存一条，断线重试就不会出现两条一样的话。
fn stable_env_id(inner: &Arc<Mutex<Inner>>, job_id: &str) -> [u8; 16] {
    let mut g = inner.lock().unwrap();
    if let Some(j) = g.job_mut(job_id) {
        if let Some(id) = j.envelope_id.as_deref().and_then(unhex16) {
            return id;
        }
        let id = random_id();
        j.envelope_id = Some(hex(&id));
        g.dirty = true;
        return id;
    }
    random_id()
}

fn run_send_worker(
    inner: &Arc<Mutex<Inner>>,
    job_id: &str,
    peer_id: &str,
    payload: SendPayload,
    note: Option<String>,
    queued: bool,
) {
    let is_text = matches!(payload, SendPayload::Text { .. });
    // 失败时要把它重新排进待发，所以先留一份口令。
    let payload_code = match &payload {
        SendPayload::File { code, .. } => code.clone(),
        SendPayload::Text { code, .. } => code.clone(),
    };
    let result = match &payload {
        SendPayload::File { path, code } => {
            send_worker(inner, job_id, peer_id, path, code, note, queued)
        }
        SendPayload::Text { text, code, kind } => {
            send_text_worker(inner, job_id, peer_id, text, code, *kind, queued)
        }
    };
    let Err(e) = result else { return };

    let mut g = inner.lock().unwrap();
    if g.is_canceled(job_id) {
        return;
    }
    let msg = friendly_error(&e);
    // 连着断网时对方还显示在线，消息会直接失败丢掉。这种情况把设备判成离线、
    // 消息退回「等待对方上线」，等它重新出现由 flush_waiting 补发。
    // 除了「口令不对」这种确定性错误，其余发送失败都当传输问题处理：
    // 断网、链路在但对方其实收不到、通道被关掉，全都不该让消息直接判死。
    let chain = format!("{e:#}");
    // 本地文件读不了（没磁盘权限/文件被移走）跟网络无关：直接判失败并说清原因，
    // 否则会被下面的「连接失败」分支吞掉，永远显示「等待对方上线」。
    if is_local_file_error(&chain) {
        let msg = friendly_error(&e);
        let name = g
            .job_mut(job_id)
            .map(|j| j.file_name.clone())
            .unwrap_or_default();
        if let Some(j) = g.job_mut(job_id) {
            if !j.state.is_finished() {
                j.state = TransferState::Failed;
                j.error = Some(msg.clone());
                j.queued_code = None;
                j.updated_at = now_unix();
            }
        }
        g.dirty = true;
        g.changed();
        g.notify("send_failed", "发送失败", &format!("{name}：{msg}"));
        return;
    }
    let is_auth_error = chain.contains("口令") || chain.contains("验证");
    let looks_like_connect_failure = !is_auth_error;
    if looks_like_connect_failure {
        if let Some(p) = g.peers.get_mut(peer_id) {
            p.last_seen = 0;
        }
        if let Some(j) = g.job_mut(job_id) {
            if !j.state.is_finished() {
                j.state = TransferState::WaitingConnection;
                j.error = Some("等待对方上线".into());
                j.queued_code = Some(payload_code);
                j.updated_at = now_unix();
            }
        }
        g.dirty = true;
        g.changed();
        return;
    }
    if queued {
        // 补发也失败：继续等，不做失败终态。等对方下次出现（广播/链路就绪）会再排一次。
        if let Some(j) = g.job_mut(job_id) {
            if !j.state.is_finished() {
                j.state = TransferState::WaitingConnection;
                j.error = Some("等待对方上线".into());
                j.updated_at = now_unix();
            }
        }
        g.dirty = true;
        g.changed();
        return;
    }
    let name = g
        .job_mut(job_id)
        .map(|j| j.file_name.clone())
        .unwrap_or_default();
    g.set_job(job_id, TransferState::Failed, Some(msg.clone()));
    let body = if is_text {
        msg.clone()
    } else {
        format!("{name}：{msg}")
    };
    g.notify("send_failed", "发送失败", &body);
}

/// 设备上线后，把它名下「等待发送」的消息按顺序补发出去。
fn flush_waiting(inner: &Arc<Mutex<Inner>>, peer_id: &str) {
    let mut tasks: Vec<(String, SendPayload, Option<String>)> = Vec::new();
    let lock: Arc<Mutex<()>>;
    {
        let mut g = inner.lock().unwrap();
        for j in g.jobs.iter_mut() {
            if j.peer_id != peer_id
                || j.direction != TransferDirection::Send
                || j.state != TransferState::WaitingConnection
            {
                continue;
            }
            let code = match j.queued_code.clone() {
                Some(c) if !c.trim().is_empty() => c,
                // 没有口令就没法自动发，留在「等待」里等用户手动重发。
                _ => continue,
            };
            let payload = if j.kind == PayloadKind::Text || j.kind == PayloadKind::Ledger {
                match j.text.clone() {
                    Some(t) => SendPayload::Text { text: t, code, kind: j.kind },
                    None => continue,
                }
            } else {
                match j.source_path.clone() {
                    Some(p) => SendPayload::File {
                        path: PathBuf::from(p),
                        code,
                    },
                    None => continue,
                }
            };
            j.state = TransferState::Queued;
            j.error = None;
            j.updated_at = now_unix();
            tasks.push((j.id.clone(), payload, j.note.clone()));
        }
        if tasks.is_empty() {
            return;
        }
        g.dirty = true;
        g.changed();
        lock = g
            .peer_locks
            .entry(peer_id.to_string())
            .or_insert_with(|| Arc::new(Mutex::new(())))
            .clone();
    }

    for (job_id, payload, note) in tasks {
        let inner = inner.clone();
        let peer = peer_id.to_string();
        let serial = lock.clone();
        thread::spawn(move || {
            let _serial = serial.lock().unwrap();
            run_send_worker(&inner, &job_id, &peer, payload, note, true);
        });
    }
}

fn send_text_worker(
    inner: &Arc<Mutex<Inner>>,
    job_id: &str,
    peer_id: &str,
    text: &str,
    code: &str,
    kind: PayloadKind,
    queued: bool,
) -> anyhow::Result<()> {
    let (addr, peer_name) = {
        let mut g = inner.lock().unwrap();
        // 排队补发时状态已经是「等待中」，别再退回 waiting 让 flush 重复拾取。
        if !queued {
            g.set_job(job_id, TransferState::WaitingConnection, None);
        }
        let peer = g
            .peers
            .get(peer_id)
            .ok_or_else(|| anyhow::anyhow!("设备不在列表中"))?;
        (SocketAddr::new(peer.addr, peer.port), peer.name.clone())
    };

    let env = Envelope {
        v: da_types::PROTO_VERSION,
        id: stable_env_id(inner, job_id),
        kind,
        note: None,
        name: None,
        size: 0,
        sha256: None,
        mime: None,
        text: Some(text.to_string()),
        duration_ms: None,
        thumb: None,
    };

    let mut stream = dial(inner, peer_id, addr, Duration::from_secs(6), Duration::from_secs(30))?;

    let (from_id, from_name, from_port, from_plat, from_code) = hello_self(inner);
    write_frame(
        &mut stream,
        &Frame::Hello(Hello {
            envelope: env,
            want_offset: 0,
            code: code.to_string(),
            from_id,
            from_name,
            from_port,
            from_plat,
            from_code,
        }),
    )?;

    match read_frame(&mut stream)? {
        Frame::Accept(a) if a.accept => {}
        Frame::Accept(a) => {
            let reason = a.reason.unwrap_or_default();
            anyhow::bail!(match reason.as_str() {
                "bad_code" => "对方口令不正确".to_string(),
                "rate_limited" => "尝试次数过多，请 1 分钟后再试".to_string(),
                "bad_envelope" => "消息内容不合法".to_string(),
                other => format!("对方拒绝接收：{other}"),
            });
        }
        _ => anyhow::bail!("对方响应异常"),
    }

    {
        let mut g = inner.lock().unwrap();
        g.set_job(job_id, TransferState::Sending, None);
    }

    write_frame(
        &mut stream,
        &Frame::Bye(Bye {
            ok: true,
            sha256_ok: true,
        }),
    )?;
    let ok = match read_frame(&mut stream)? {
        Frame::Bye(b) => b.ok,
        _ => false,
    };

    let mut g = inner.lock().unwrap();
    if let Some(j) = g.job_mut(job_id) {
        j.state = if ok {
            TransferState::Received
        } else {
            TransferState::Failed
        };
        j.error = if ok {
            None
        } else {
            Some("对方未确认".into())
        };
        if ok {
            j.queued_code = None;
        }
        j.auto_sent = ok && queued;
        j.updated_at = now_unix();
    }
    let preview: String = text.chars().take(40).collect();
    if queued {
        g.notify(
            if ok { "sent" } else { "send_failed" },
            if ok { "已发送" } else { "发送失败" },
            &format!("给 {peer_name}：{preview}"),
        );
    } else {
        g.notify(
            if ok { "sent" } else { "send_failed" },
            if ok { "消息已发送" } else { "发送失败" },
            &format!("{preview} → {peer_name}"),
        );
    }
    Ok(())
}

/// 一次取齐 Hello 里的本机字段。
///
/// 千万别在同一个表达式里连写多个 `inner.lock()`：临时 guard 会活到语句结束，
/// 第二次 lock 在同一个线程上会自锁，整个服务从此卡死
/// （外表现象：设备在对方列表里变离线、发送一直转圈、整个界面点不动）。
fn hello_self(inner: &Arc<Mutex<Inner>>) -> (String, String, u16, String, String) {
    let g = inner.lock().unwrap();
    (
        hex(&g.id),
        g.name.clone(),
        g.tcp_port,
        g.platform.as_str().to_string(),
        g.code.clone(),
    )
}

fn send_worker(
    inner: &Arc<Mutex<Inner>>,
    job_id: &str,
    peer_id: &str,
    path: &Path,
    code: &str,
    note: Option<String>,
    queued: bool,
) -> anyhow::Result<()> {
    let (addr, peer_name) = {
        let mut g = inner.lock().unwrap();
        if !queued {
            g.set_job(job_id, TransferState::WaitingConnection, None);
        }
        let peer = g
            .peers
            .get(peer_id)
            .ok_or_else(|| anyhow::anyhow!("设备不在列表中"))?;
        (
            SocketAddr::new(peer.addr, peer.port),
            peer.name.clone(),
        )
    };

    let mut f = File::open(path)?;
    let size = f.metadata()?.len();
    let name = path
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "file".into());

    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; CHUNK_BYTES];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest: [u8; 32] = hasher.finalize().into();
    f.seek(SeekFrom::Start(0))?;

    let env = Envelope {
        v: da_types::PROTO_VERSION,
        id: stable_env_id(inner, job_id),
        kind: PayloadKind::File,
        note,
        name: Some(name.clone()),
        size,
        sha256: Some(digest),
        mime: None,
        text: None,
        duration_ms: None,
        thumb: None,
    };

    let mut stream = dial(inner, peer_id, addr, Duration::from_secs(6), Duration::from_secs(30))?;

    let (from_id, from_name, from_port, from_plat, from_code) = hello_self(inner);
    write_frame(
        &mut stream,
        &Frame::Hello(Hello {
            envelope: env.clone(),
            want_offset: 0,
            code: code.to_string(),
            from_id,
            from_name,
            from_port,
            from_plat,
            from_code,
        }),
    )?;

    match read_frame(&mut stream)? {
        Frame::Accept(a) if a.accept => {
            anyhow::ensure!(a.offset == 0, "断点续传暂未实现");
        }
        Frame::Accept(a) => {
            let reason = a.reason.unwrap_or_default();
            anyhow::bail!(match reason.as_str() {
                "bad_code" => "对方口令不正确".to_string(),
                "rate_limited" => "尝试次数过多，请 1 分钟后再试".to_string(),
                "bad_envelope" => "文件信息不合法".to_string(),
                other => format!("对方拒绝接收：{other}"),
            });
        }
        _ => anyhow::bail!("对方响应异常"),
    }

    {
        let mut g = inner.lock().unwrap();
        g.set_job(job_id, TransferState::Sending, None);
        if let Some(j) = g.job_mut(job_id) {
            j.size = size;
            j.transferred = 0;
        }
    }

    let mut sent = 0u64;
    let mut seq = 0u32;
    let mut unacked = 0usize;
    loop {
        if inner.lock().unwrap().is_canceled(job_id) {
            anyhow::bail!("已取消");
        }
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        write_frame(
            &mut stream,
            &Frame::Chunk {
                seq,
                data: buf[..n].to_vec(),
            },
        )?;
        seq = seq.wrapping_add(1);
        sent += n as u64;
        unacked += 1;
        {
            let mut g = inner.lock().unwrap();
            if let Some(j) = g.job_mut(job_id) {
                j.transferred = sent;
                j.updated_at = now_unix();
            }
            g.changed();
        }
        if unacked >= 8 {
            for _ in 0..unacked {
                match read_frame(&mut stream)? {
                    Frame::Ack(a) => {
                        anyhow::ensure!(a.bytes <= sent, "ACK 越界");
                    }
                    _ => anyhow::bail!("等待 ACK 时收到异常帧"),
                }
            }
            unacked = 0;
        }
    }
    while unacked > 0 {
        match read_frame(&mut stream)? {
            Frame::Ack(_) => unacked -= 1,
            other => anyhow::bail!("收尾时收到异常帧: {other:?}"),
        }
    }

    write_frame(
        &mut stream,
        &Frame::Bye(Bye {
            ok: true,
            sha256_ok: false,
        }),
    )?;
    let ok = match read_frame(&mut stream)? {
        Frame::Bye(b) => b.ok && b.sha256_ok,
        _ => false,
    };

    let mut g = inner.lock().unwrap();
    if let Some(j) = g.job_mut(job_id) {
        j.transferred = sent;
        j.sha256_ok = Some(ok);
        j.state = if ok {
            TransferState::Received
        } else {
            TransferState::Failed
        };
        j.error = if ok {
            None
        } else {
            Some("对方校验失败".into())
        };
        if ok {
            j.queued_code = None;
        }
        j.auto_sent = ok && queued;
        j.updated_at = now_unix();
    }
    let title = if queued {
        if ok { "已发送" } else { "发送失败" }
    } else if ok {
        "发送完成"
    } else {
        "发送失败"
    };
    let body = if queued {
        format!("给 {peer_name}：{name}")
    } else {
        format!("{name} → {peer_name}")
    };
    g.notify(if ok { "sent" } else { "send_failed" }, title, &body);
    Ok(())
}

fn unique_path(dir: &Path, name: &str) -> PathBuf {
    let candidate = dir.join(name);
    if !candidate.exists() {
        return candidate;
    }
    let path = Path::new(name);
    let stem = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "file".into());
    let ext = path.extension().map(|s| s.to_string_lossy().to_string());
    for i in 1..10_000 {
        let n = match &ext {
            Some(e) => format!("{stem} ({i}).{e}"),
            None => format!("{stem} ({i})"),
        };
        let p = dir.join(n);
        if !p.exists() {
            return p;
        }
    }
    dir.join(format!("{stem}-{}", now_unix()))
}

/// 本机读文件失败（权限、文件没了），跟网络无关。
fn is_local_file_error(chain: &str) -> bool {
    [
        "无法读取",
        "Permission denied",
        "Operation not permitted",
        "No such file or directory",
        "os error 1",
        "os error 2",
        "os error 13",
    ]
    .iter()
    .any(|k| chain.contains(k))
}

/// 「读不了」的文案：权限问题给出可直接照做的授权路径。
const PERMISSION_HINT: &str =
    "无法读取该文件：系统没给它磁盘访问权限（系统设置 › 隐私与安全性 › 完全磁盘访问权限，勾选「仔坞。」后重开）";

/// 发送前确认文件真的可读；读不了立刻返回带原因的错误。
fn ensure_readable(path: &Path) -> anyhow::Result<()> {
    let mut f = match File::open(path) {
        Ok(f) => f,
        Err(e) => return Err(unreadable_err(&e)),
    };
    let mut probe = [0u8; 1];
    match f.read(&mut probe) {
        Ok(_) => Ok(()),
        Err(e) => Err(unreadable_err(&e)),
    }
}

fn unreadable_err(e: &std::io::Error) -> anyhow::Error {
    match e.kind() {
        std::io::ErrorKind::PermissionDenied => anyhow::anyhow!(PERMISSION_HINT),
        _ => anyhow::anyhow!("无法读取文件：{e}"),
    }
}

fn friendly_error(e: &anyhow::Error) -> String {
    let s = e.to_string();
    if s.contains("Operation not permitted") || s.contains("os error 1") {
        PERMISSION_HINT.into()
    } else if s.contains("Permission denied") || s.contains("os error 13") {
        PERMISSION_HINT.into()
    } else if s.contains("No such file or directory") || s.contains("os error 2") {
        "文件已不在原位置（可能被移动或删除）".into()
    } else if s.starts_with("无法读取") {
        s
    } else if s.contains("Broken pipe") || s.contains("os error 32") {
        "对方已取消或断开连接".into()
    } else if s.contains("Connection refused") || s.contains("os error 61") {
        "无法连接对方（可能已离线或防火墙拦截）".into()
    } else if s.contains("timed out") || s.contains("os error 60") {
        "连接超时".into()
    } else if s.is_empty() {
        "未知错误".into()
    } else {
        s
    }
}
#[cfg(test)]
mod tests {
    use super::*;

    /// 外部文件入库：复制进接收目录、变成一条已收到消息、同名不覆盖。
    #[test]
    fn injected_device_id_wins_and_persists() {
        let dir = std::env::temp_dir().join(format!(
            "da-net-injected-id-{}-{}",
            std::process::id(),
            now_unix()
        ));
        let _ = fs::create_dir_all(&dir);
        let want = [0x5au8; 16];
        let svc = Service::start(Config {
            name: "self".into(),
            receive_dir: dir.join("recv"),
            state_dir: dir.join("state"),
            id: Some(want),
            discovery_port: 0,
        })
        .unwrap();
        // 注入的 id 直接生效
        assert_eq!(svc.id(), hex(&want));
        // 并写回 device.json，别让两处不一致
        let raw = fs::read_to_string(dir.join("state").join("device.json")).unwrap();
        assert!(raw.contains(&hex(&want)), "device.json 没同步: {raw}");
        drop(svc);

        // 再起一次且不注入：应沿用上一次落盘的 id
        let svc2 = Service::start(Config {
            name: "self".into(),
            receive_dir: dir.join("recv"),
            state_dir: dir.join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        assert_eq!(svc2.id(), hex(&want));
    }

    #[test]
    fn ingest_external_file_creates_received_job() {
        let svc = tmp_service("ingest");
        let src_dir = std::env::temp_dir().join(format!("da-ingest-src-{}", now_unix()));
        fs::create_dir_all(&src_dir).unwrap();
        let src = src_dir.join("外部文件.txt");
        fs::write(&src, b"hello").unwrap();

        let id = svc.ingest_file(&src, Some("来自微信".into())).unwrap();
        let snap = svc.snapshot();
        let job = snap.jobs.iter().find(|j| j.id == id).expect("job 应存在");
        assert_eq!(job.direction, TransferDirection::Receive);
        assert_eq!(job.state, TransferState::Received);
        assert_eq!(job.peer_id, EXTERNAL_PEER_ID);
        assert_eq!(job.size, 5);
        assert_eq!(job.note.as_deref(), Some("来自微信"));
        let saved = job.save_path.clone().expect("应落盘");
        assert_eq!(fs::read(&saved).unwrap(), b"hello");
        assert!(saved.starts_with(svc.receive_dir().to_string_lossy().as_ref()));

        // 同名第二次入库：不覆盖，改名保存。
        fs::write(&src, b"again").unwrap();
        let id2 = svc.ingest_file(&src, None).unwrap();
        let snap = svc.snapshot();
        let job2 = snap.jobs.iter().find(|j| j.id == id2).unwrap();
        assert_ne!(job2.save_path.as_deref(), Some(saved.as_str()));
        assert_eq!(fs::read(saved).unwrap(), b"hello");
    }

    fn tmp_service(tag: &str) -> Service {
        let dir = std::env::temp_dir().join(format!("da-net-{tag}-{}-{}", std::process::id(), now_unix()));
        let _ = fs::create_dir_all(&dir);
        Service::start(Config {
            name: "self".into(),
            receive_dir: dir.join("recv"),
            state_dir: dir.join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap()
    }

    fn push_old_job(svc: &Service, id: &str, days_ago: i64, save_path: Option<PathBuf>) {
        let mut g = svc.inner.lock().unwrap();
        let ts = now_unix() - days_ago * 86_400;
        g.jobs.push(TransferJob {
            id: id.into(),
            peer_id: "peer".into(),
            peer_name: "peer".into(),
            direction: TransferDirection::Receive,
            state: TransferState::Received,
            file_name: "a.bin".into(),
            size: 1,
            transferred: 1,
            sha256_ok: None,
            error: None,
            note: None,
            save_path: save_path.map(|p| p.to_string_lossy().to_string()),
            source_path: None,
            queued_code: None,
            kind: PayloadKind::File,
            text: None,
            created_at: ts,
            updated_at: ts,
            envelope_id: None,
            favorite: false,
        auto_sent: false,
        files_cleared: false,
        });
        g.dirty = true;
    }

    #[test]
    fn prune_drops_expired_messages_and_files_but_keeps_favorites() {
        let svc = tmp_service("prune");
        let recv = svc.receive_dir();
        fs::create_dir_all(&recv).unwrap();
        let old_file = recv.join("old.bin");
        let fav_file = recv.join("fav.bin");
        fs::write(&old_file, b"x").unwrap();
        fs::write(&fav_file, b"y").unwrap();
        push_old_job(&svc, "old", 40, Some(old_file.clone()));
        push_old_job(&svc, "fav", 40, Some(fav_file.clone()));
        assert!(svc.set_favorite("fav", true));

        let (msgs, files) = svc.prune_older_than(30);
        assert_eq!(msgs, 1, "只该删掉没收藏的那条");
        assert_eq!(files, 1);
        assert!(!old_file.exists(), "过期文件应被物理删除");
        assert!(fav_file.exists(), "收藏的文件必须保留");
        let snap = svc.snapshot();
        assert!(snap.jobs.iter().any(|j| j.id == "fav"));
        assert!(!snap.jobs.iter().any(|j| j.id == "old"));
    }

    #[test]
    fn forget_peer_drops_its_messages_but_keeps_favorites() {
        let svc = tmp_service("forget");
        let recv = svc.receive_dir();
        fs::create_dir_all(&recv).unwrap();
        let plain = recv.join("plain.bin");
        let fav = recv.join("fav.bin");
        let other = recv.join("other.bin");
        fs::write(&plain, b"x").unwrap();
        fs::write(&fav, b"y").unwrap();
        fs::write(&other, b"z").unwrap();
        push_old_job(&svc, "plain", 1, Some(plain.clone()));
        push_old_job(&svc, "fav", 1, Some(fav.clone()));
        push_old_job(&svc, "other", 1, Some(other.clone()));
        {
            let mut g = svc.inner.lock().unwrap();
            // 三条分别属于两台设备：前两条是 peer，第三条是别人的。
            g.jobs.iter_mut().for_each(|j| j.peer_id = "peer".into());
            g.jobs.iter_mut().find(|j| j.id == "other").unwrap().peer_id = "another".into();
        }
        assert!(svc.set_favorite("fav", true));

        svc.forget_peer("peer");

        let snap = svc.snapshot();
        assert!(!snap.jobs.iter().any(|j| j.id == "plain"), "该设备的消息应删掉");
        assert!(snap.jobs.iter().any(|j| j.id == "fav"), "收藏的消息要留着");
        assert!(snap.jobs.iter().any(|j| j.id == "other"), "别的设备不受影响");
        assert!(!plain.exists(), "对应的原件一起删");
        assert!(fav.exists(), "收藏的原件保留");
        assert!(other.exists());
    }

    #[test]
    fn retention_and_messages_survive_restart() {
        let dir = std::env::temp_dir().join(format!("da-net-persist-{}-{}", std::process::id(), now_unix()));
        let _ = fs::create_dir_all(&dir);
        let cfg = || Config {
            name: "self".into(),
            receive_dir: dir.join("recv"),
            state_dir: dir.join("state"),
            id: None,
            discovery_port: 0,
        };
        {
            let svc = Service::start(cfg()).unwrap();
            svc.set_retention_days(30);
            push_old_job(&svc, "keep", 1, None);
            svc.inner.lock().unwrap().save_jobs();
        }
        let svc = Service::start(cfg()).unwrap();
        assert_eq!(svc.retention_days(), 30, "保留期设置应当持久化");
        assert!(svc.snapshot().jobs.iter().any(|j| j.id == "keep"), "消息应当读回");
    }

    #[test]
    fn discovery_updates_peer_list() {
        let dir = std::env::temp_dir().join(format!("da-net-disc-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let svc = Service::start(Config {
            name: "self".into(),
            receive_dir: dir.join("recv"),
            state_dir: dir.join("state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        let remote = DiscoveryPacket {
            v: 2,
            id: hex(&[9u8; 16]),
            name: "Rong 的 MacBook".into(),
            plat: "macos".into(),
            port: 50000,
            fp: "0011223344556677".into(),
            caps: Caps::all().to_wire(),
            code: true,
            busy: false,
            reply: false,
            game_port: 47901,
            udp_port: 47200,
        };
        process_discovery(
            &svc.inner,
            remote,
            SocketAddr::from(([192, 168, 1, 20], 47200)),
        );
        let snap = svc.snapshot();
        assert_eq!(snap.peers.len(), 1);
        assert_eq!(snap.peers[0].name, "Rong 的 MacBook");
        assert_eq!(snap.peers[0].status, PeerStatus::Online);
        assert_eq!(snap.peers[0].platform, "macos");
        // 广播里带的聚会端口要原样透出，客人靠它连房，不该再靠 47901 猜。
        assert_eq!(snap.peers[0].game_port, 47901);
        assert_eq!(snap.notifications.len(), 1);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn udp_socket_receives_discovery() {
        let dir = std::env::temp_dir().join(format!("da-net-udp-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let port = 41000 + (std::process::id() % 20000) as u16;
        let svc = Service::start(Config {
            name: "self".into(),
            receive_dir: dir.join("recv"),
            state_dir: dir.join("state"),
            id: None,
            discovery_port: port,
        })
        .unwrap();
        let sock = UdpSocket::bind(("127.0.0.1", 0)).unwrap();
        let pkt = DiscoveryPacket {
            v: 2,
            id: hex(&[7u8; 16]),
            name: "邻居".into(),
            plat: "windows".into(),
            port: 50123,
            fp: "aabb".into(),
            caps: vec!["file".into()],
            code: true,
            busy: true,
            reply: false,
            game_port: 0,
            udp_port: 0,
        };
        let bytes = serde_json::to_vec(&pkt).unwrap();
        sock.send_to(&bytes, ("127.0.0.1", port)).unwrap();
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            let snap = svc.snapshot();
            if let Some(p) = snap.peers.first() {
                assert_eq!(p.name, "邻居");
                assert_eq!(p.status, PeerStatus::Busy);
                assert_eq!(p.platform, "windows");
                break;
            }
            assert!(Instant::now() < deadline, "no discovery packet received");
            thread::sleep(Duration::from_millis(30));
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn verify_peer_trusts_and_persists_group() {
        let base = std::env::temp_dir().join(format!("da-net-verify-{}", std::process::id()));
        let _ = fs::create_dir_all(&base);
        let a = Service::start(Config {
            name: "A".into(),
            receive_dir: base.join("a/recv"),
            state_dir: base.join("a/state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        let b = Service::start(Config {
            name: "B".into(),
            receive_dir: base.join("b/recv"),
            state_dir: base.join("b/state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();

        let peer_id = a.id();
        b.add_peer_for_test(&peer_id, "A", a.tcp_addr());
        assert!(b.verify_peer(&peer_id, &a.code(), "同事").unwrap());

        let snap = b.snapshot();
        let peer = snap.peers.iter().find(|p| p.id == peer_id).unwrap();
        assert!(peer.trusted);
        assert_eq!(peer.group, "同事");
        let saved = fs::read_to_string(base.join("b/state/trusted_peers.json")).unwrap();
        assert!(saved.contains(&peer_id));
        assert_eq!(b.peer_code(&peer_id).as_deref(), Some(a.code().as_str()),
            "发起方要把对方口令存下来");

        // 反向：被加的一方也要自动把发起方加进来，并拿到它的口令。
        let back = a.snapshot();
        let added = back
            .peers
            .iter()
            .find(|p| p.id == b.id())
            .expect("A 应该自动看到 B");
        assert!(added.trusted, "A 侧要直接把 B 标记为已添加");
        assert_eq!(a.peer_code(&b.id()).as_deref(), Some(b.code().as_str()),
            "A 也要存下 B 的口令，之后能直接发消息");

        let c = Service::start(Config {
            name: "C".into(),
            receive_dir: base.join("c/recv"),
            state_dir: base.join("c/state"),
            id: None,
            discovery_port: 0,
        })
        .unwrap();
        c.add_peer_for_test(&peer_id, "A", a.tcp_addr());
        let wrong = if a.code() == "0000" { "0001" } else { "0000" };
        let err = c.verify_peer(&peer_id, wrong, "未分组").unwrap_err();
        assert!(err.to_string().contains("口令"), "unexpected error: {err}");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn local_code_persists_across_restarts() {
        let base = std::env::temp_dir().join(format!("da-net-code-{}", std::process::id()));
        let _ = fs::create_dir_all(&base);
        let first = load_or_create_code(&base);
        let second = load_or_create_code(&base);
        assert_eq!(first, second);
        assert_eq!(first.chars().count(), 4);
        let _ = fs::remove_dir_all(&base);
    }
}
