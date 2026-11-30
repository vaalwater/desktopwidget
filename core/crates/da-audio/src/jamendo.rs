//! Jamendo 曲目拉取、流式解码与缓存（DESIGN §7.4）。
//!
//! 下载线程把响应体持续喂给解码器，并只把前 2MB 写入 `cache/jamendo/`。
//! 解码出的 PCM 进入 8 秒环形缓冲；攒够 5 秒后音频线程从 bus C 播放。
//! `client_id` 依次从 `DA_JAMENDO_CLIENT_ID`、`JAMENDO_CLIENT_ID`、
//! `~/Library/Application Support/DesktopAssistant/jamendo_client_id` 读取，不硬编码。
//!
//! 曲库走 `playlists?namesearch=` → `playlists/tracks?id=`：
//! 未认证应用的 `tracks` 检索索引（order / tags / fuzzytags / search / featured）
//! 会静默返回空集，而歌单链路的检索和曲目字段（含 CC 协议、mp32 直链）都可用。

use da_types::{MusicError, MusicState, Track};
use miniaudio::{Decoder, DecoderConfig, Format, FramesMut};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicU8, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::thread::{self, JoinHandle};
use std::time::Duration;

const SAMPLE_RATE: u32 = 48_000;
const CHANNELS: usize = 2;
const CHANNELS_U32: u32 = 2;
const API_BASE: &str = "https://api.jamendo.com/v3.0/";
/// 环境曲目单：按这些关键词检索歌单，再展开成曲目。
const STATION_QUERIES: [&str; 5] = ["ambient", "chillout", "relaxation", "lounge", "soundtrack"];
const PLAYLISTS_PER_QUERY: u32 = 3;
const MAX_PLAYLISTS: usize = 8;
const TRACKS_PER_PLAYLIST: u32 = 25;
const MAX_STATION_TRACKS: usize = 50;
const MIN_TRACK_SECS: u32 = 45;

const RING_SECONDS: usize = 8;
const READY_SECONDS: usize = 5;
const RING_FRAMES: usize = RING_SECONDS * SAMPLE_RATE as usize;
const RING_SAMPLES: usize = RING_FRAMES * CHANNELS;
const READY_SAMPLES: usize = READY_SECONDS * SAMPLE_RATE as usize * CHANNELS;
const DECODE_SAMPLES: usize = 4096 * CHANNELS;
const CACHE_LIMIT: usize = 2 * 1024 * 1024;
const INIT_BYTES: usize = 64 * 1024;
const MAX_TRACK_FAILURES: u32 = 3;

#[derive(Clone)]
pub struct JamendoClient {
    client_id: String,
    agent: ureq::Agent,
    /// 每次刷新换一个检索页，让「重开」或「放完一轮」能换到另一批歌单。
    cursor: Arc<AtomicU32>,
}

impl JamendoClient {
    pub fn from_env() -> Option<Self> {
        let id = client_id_from_env().or_else(client_id_from_file)?;
        Some(Self {
            client_id: id,
            agent: ureq::Agent::new_with_defaults(),
            cursor: Arc::new(AtomicU32::new(0)),
        })
    }

    fn get_json(&self, url: &str) -> Result<serde_json::Value, MusicError> {
        let mut response = self.agent.get(url).call().map_err(map_ureq_error)?;
        let bytes = response
            .body_mut()
            .read_to_vec()
            .map_err(|_| MusicError::Network)?;
        let value: serde_json::Value =
            serde_json::from_slice(&bytes).map_err(|_| MusicError::Api)?;
        if value["headers"]["code"].as_i64() == Some(6) {
            return Err(MusicError::RateLimited);
        }
        if value["headers"]["status"].as_str() != Some("success") {
            return Err(MusicError::Api);
        }
        Ok(value)
    }

    /// 取一个环境曲目单：检索若干氛围歌单，再展开成曲目。
    pub fn fetch_tracks(&self) -> Result<Vec<Track>, MusicError> {
        let page = self.cursor.fetch_add(1, Ordering::Relaxed);
        let mut first_err = None;
        let mut playlist_ids = Vec::new();
        for (i, query) in STATION_QUERIES.iter().enumerate() {
            if playlist_ids.len() >= MAX_PLAYLISTS {
                break;
            }
            // 每个查询用不同页偏移，换批次时能拿到别的歌单。
            let offset = ((page as usize + i) * PLAYLISTS_PER_QUERY as usize) % 30;
            match self.playlist_ids(query, offset as u32) {
                Ok(mut ids) => playlist_ids.append(&mut ids),
                Err(err) => {
                    if matches!(err, MusicError::RateLimited | MusicError::Network) {
                        return Err(err);
                    }
                    first_err.get_or_insert(err);
                }
            }
        }
        playlist_ids.truncate(MAX_PLAYLISTS);

        let mut tracks = Vec::new();
        for id in &playlist_ids {
            match self.playlist_tracks(id) {
                Ok(mut batch) => {
                    tracks.append(&mut batch);
                    if tracks.len() >= MAX_STATION_TRACKS {
                        break;
                    }
                }
                Err(err) => {
                    if matches!(err, MusicError::RateLimited | MusicError::Network) {
                        return Err(err);
                    }
                    first_err.get_or_insert(err);
                }
            }
        }

        // 歌单链路全空时退回最基础的曲目分页（不带任何检索参数）。
        if tracks.is_empty() {
            tracks = self.fallback_page(page)?;
        }
        if tracks.is_empty() {
            return Err(first_err.unwrap_or(MusicError::Api));
        }

        dedupe(&mut tracks);
        shuffle(&mut tracks, next_seed(page));
        tracks.truncate(MAX_STATION_TRACKS);
        Ok(tracks)
    }

    fn playlist_ids(&self, query: &str, offset: u32) -> Result<Vec<String>, MusicError> {
        let url = format!(
            "{API_BASE}playlists/?client_id={}&format=json&limit={PLAYLISTS_PER_QUERY}&offset={offset}&namesearch={query}",
            self.client_id
        );
        let value = self.get_json(&url)?;
        let Some(results) = value["results"].as_array() else {
            return Err(MusicError::Api);
        };
        Ok(results
            .iter()
            .filter_map(|item| {
                let id = id_field(item);
                (!id.is_empty()).then_some(id)
            })
            .collect())
    }

    fn playlist_tracks(&self, playlist_id: &str) -> Result<Vec<Track>, MusicError> {
        let url = format!(
            "{API_BASE}playlists/tracks/?client_id={}&format=json&limit={TRACKS_PER_PLAYLIST}&id={playlist_id}&audioformat=mp32",
            self.client_id
        );
        let value = self.get_json(&url)?;
        let Some(results) = value["results"].as_array() else {
            return Err(MusicError::Api);
        };
        Ok(results
            .iter()
            .filter_map(|playlist| playlist["tracks"].as_array())
            .flatten()
            .filter_map(track_from_playlist_item)
            .collect())
    }

    /// 不带检索参数的基础分页，作为最终兜底。
    fn fallback_page(&self, page: u32) -> Result<Vec<Track>, MusicError> {
        let offset = (page as usize * MAX_STATION_TRACKS) % 1000;
        let url = format!(
            "{API_BASE}tracks/?client_id={}&format=json&limit={MAX_STATION_TRACKS}&offset={offset}&audioformat=mp32&include=licenses",
            self.client_id
        );
        let value = self.get_json(&url)?;
        let Some(results) = value["results"].as_array() else {
            return Err(MusicError::Api);
        };
        Ok(results
            .iter()
            .map(|item| Track {
                id: id_field(item),
                name: str_field(item, "name"),
                artist_name: str_field(item, "artist_name"),
                album_name: str_field(item, "album_name"),
                duration_secs: item["duration"].as_u64().unwrap_or(0) as u32,
                audio_url: str_field(item, "audio"),
                image_url: str_field(item, "image"),
                license_url: str_field(item, "license_ccurl"),
                share_url: str_field(item, "shareurl"),
            })
            .filter(|track| !track.id.is_empty() && !track.audio_url.is_empty())
            .collect())
    }

    /// 流式下载：每块立刻喂给解码器，同时只把前 2MB 落到缓存文件。
    fn stream_to(
        &self,
        url: &str,
        source: &StreamSource,
        cache_file: Option<&Path>,
        cancel: &AtomicBool,
    ) -> Result<(), MusicError> {
        let mut response = self.agent.get(url).call().map_err(map_ureq_error)?;
        if response.status() == 429 {
            return Err(MusicError::RateLimited);
        }
        let mut reader = response.body_mut().as_reader();

        let mut file = match cache_file {
            Some(path) => match std::fs::File::create(path) {
                Ok(file) => Some(file),
                Err(_) => None, // 缓存失败不应阻断播放
            },
            None => None,
        };

        let mut buf = [0u8; 16 * 1024];
        let mut cached = 0usize;
        loop {
            if cancel.load(Ordering::Relaxed) {
                source.abort();
                return Ok(());
            }
            let n = reader.read(&mut buf).map_err(|_| MusicError::Network)?;
            if n == 0 {
                break;
            }
            source.append(&buf[..n]);
            let mut cache_failed = false;
            if let Some(file) = file.as_mut() {
                let room = CACHE_LIMIT.saturating_sub(cached);
                let take = room.min(n);
                if take > 0 && file.write_all(&buf[..take]).is_err() {
                    let _ = file.flush();
                    cache_failed = true;
                } else {
                    cached += take;
                }
            }
            if cache_failed {
                file = None;
            }
        }
        source.finish();
        Ok(())
    }
}

fn client_id_from_env() -> Option<String> {
    let id = std::env::var("DA_JAMENDO_CLIENT_ID")
        .or_else(|_| std::env::var("JAMENDO_CLIENT_ID"))
        .ok()?;
    let id = id.trim().to_string();
    (!id.is_empty()).then_some(id)
}

/// 没用终端启动 `.app` 时环境变量拿不到，所以也认一个本地配置文件。
fn client_id_from_file() -> Option<String> {
    let home = std::env::var_os("HOME")?;
    let path = PathBuf::from(home)
        .join("Library")
        .join("Application Support")
        .join("DesktopAssistant")
        .join("jamendo_client_id");
    let text = std::fs::read_to_string(path).ok()?;
    let id = text.trim().to_string();
    (!id.is_empty()).then_some(id)
}

/// `playlists/tracks` 的曲目字段里 `duration` 是字符串，且没有 `shareurl`。
fn track_from_playlist_item(item: &serde_json::Value) -> Option<Track> {
    let id = id_field(item);
    let audio_url = str_field(item, "audio");
    if id.is_empty() || audio_url.is_empty() {
        return None;
    }
    let duration_secs = item["duration"]
        .as_u64()
        .or_else(|| item["duration"].as_str().and_then(|s| s.parse().ok()))
        .unwrap_or(0) as u32;
    if duration_secs > 0 && duration_secs < MIN_TRACK_SECS {
        return None;
    }
    let share_url = {
        let share = str_field(item, "shareurl");
        if share.is_empty() {
            format!("https://www.jamendo.com/track/{id}")
        } else {
            share
        }
    };
    Some(Track {
        id,
        name: str_field(item, "name"),
        artist_name: str_field(item, "artist_name"),
        album_name: str_field(item, "album_name"),
        duration_secs,
        audio_url,
        image_url: str_field(item, "image"),
        license_url: str_field(item, "license_ccurl"),
        share_url,
    })
}

fn dedupe(tracks: &mut Vec<Track>) {
    let mut seen = std::collections::HashSet::new();
    tracks.retain(|track| seen.insert(track.id.clone()));
}

fn next_seed(page: u32) -> u64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    let clock = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    clock ^ (page as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15)
}

/// Fisher–Yates，自带 xorshift64 种子，避免引入 rand 依赖。
fn shuffle(tracks: &mut [Track], seed: u64) {
    let mut state = seed | 1;
    for i in (1..tracks.len()).rev() {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        let j = (state % (i as u64 + 1)) as usize;
        tracks.swap(i, j);
    }
}

fn map_ureq_error(err: ureq::Error) -> MusicError {
    match err {
        ureq::Error::StatusCode(429) => MusicError::RateLimited,
        _ => MusicError::Network,
    }
}

fn str_field(value: &serde_json::Value, key: &str) -> String {
    value[key].as_str().unwrap_or("").to_string()
}

/// Jamendo 的 `id` 有时是数字，有时是字符串；缓存文件名只接受字符串。
fn id_field(value: &serde_json::Value) -> String {
    value["id"]
        .as_str()
        .map(str::to_string)
        .or_else(|| value["id"].as_u64().map(|id| id.to_string()))
        .unwrap_or_default()
}

fn default_cache_dir() -> PathBuf {
    std::env::temp_dir().join("DesktopAssistant").join("cache").join("jamendo")
}

/// 下载线程写入、解码线程读取的字节源。读端在数据不足时阻塞，不轮询网络。
struct StreamState {
    bytes: Vec<u8>,
    pos: usize,
    done: bool,
    abort: bool,
}

struct StreamSource {
    state: Mutex<StreamState>,
    changed: Condvar,
}

impl StreamSource {
    fn new() -> Self {
        Self {
            state: Mutex::new(StreamState {
                bytes: Vec::new(),
                pos: 0,
                done: false,
                abort: false,
            }),
            changed: Condvar::new(),
        }
    }

    fn append(&self, chunk: &[u8]) {
        let mut state = self.state.lock().unwrap();
        state.bytes.extend_from_slice(chunk);
        self.changed.notify_all();
    }

    fn finish(&self) {
        let mut state = self.state.lock().unwrap();
        state.done = true;
        self.changed.notify_all();
    }

    fn abort(&self) {
        let mut state = self.state.lock().unwrap();
        state.abort = true;
        state.done = true;
        self.changed.notify_all();
    }

    fn wait_for_bytes(&self, min: usize) {
        let mut state = self.state.lock().unwrap();
        while state.bytes.len() < min && !state.done && !state.abort {
            state = self.changed.wait(state).unwrap();
        }
    }

    fn read_bytes(&self, buf: &mut [u8]) -> io::Result<usize> {
        let mut state = self.state.lock().unwrap();
        loop {
            if state.abort {
                return Ok(0);
            }
            if state.pos < state.bytes.len() {
                let n = buf.len().min(state.bytes.len() - state.pos);
                buf[..n].copy_from_slice(&state.bytes[state.pos..state.pos + n]);
                state.pos += n;
                return Ok(n);
            }
            if state.done {
                return Ok(0);
            }
            state = self.changed.wait(state).unwrap();
        }
    }

    fn seek_bytes(&self, from: SeekFrom) -> io::Result<u64> {
        let mut state = self.state.lock().unwrap();
        let target = match from {
            SeekFrom::Start(n) => n as i64,
            SeekFrom::Current(n) => state.pos as i64 + n,
            SeekFrom::End(n) => state.bytes.len() as i64 + n,
        };
        if target < 0 || target as usize > state.bytes.len() {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "seek beyond stream"));
        }
        state.pos = target as usize;
        Ok(target as u64)
    }
}

impl Read for StreamSource {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.read_bytes(buf)
    }
}

impl Seek for StreamSource {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        self.seek_bytes(from)
    }
}

/// miniaudio 需要拥有 reader；`Arc` 包装让下载线程也能唤醒它。
struct StreamReader {
    inner: Arc<StreamSource>,
}

impl Read for StreamReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.inner.read_bytes(buf)
    }
}

impl Seek for StreamReader {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        self.inner.seek_bytes(from)
    }
}

/// 单生产者（解码线程）/单消费者（音频线程）的 PCM 环形缓冲。
struct PcmRing {
    data: RwLock<Vec<f32>>,
    read: AtomicUsize,
    write: AtomicUsize,
    done: AtomicBool,
    finished: AtomicBool,
}

impl PcmRing {
    fn new() -> Self {
        Self {
            data: RwLock::new(vec![0.0; RING_SAMPLES]),
            read: AtomicUsize::new(0),
            write: AtomicUsize::new(0),
            done: AtomicBool::new(false),
            finished: AtomicBool::new(false),
        }
    }

    fn reset(&self) {
        self.read.store(0, Ordering::Relaxed);
        self.write.store(0, Ordering::Relaxed);
        self.done.store(false, Ordering::Relaxed);
        self.finished.store(false, Ordering::Relaxed);
    }

    fn available(&self) -> usize {
        self.write
            .load(Ordering::Acquire)
            .saturating_sub(self.read.load(Ordering::Acquire))
    }

    fn free(&self) -> usize {
        RING_SAMPLES.saturating_sub(self.available())
    }

    fn push(&self, src: &[f32]) -> usize {
        let start = self.write.load(Ordering::Relaxed);
        let used = start.saturating_sub(self.read.load(Ordering::Acquire));
        let n = RING_SAMPLES.saturating_sub(used).min(src.len());
        if n == 0 {
            return 0;
        }
        if let Ok(mut data) = self.data.write() {
            let at = start % RING_SAMPLES;
            let first = n.min(RING_SAMPLES - at);
            data[at..at + first].copy_from_slice(&src[..first]);
            if n > first {
                data[..n - first].copy_from_slice(&src[first..n]);
            }
        }
        self.write.store(start + n, Ordering::Release);
        n
    }

    fn read_into(&self, out: &mut [f32]) -> usize {
        let end = self.write.load(Ordering::Acquire);
        let start = self.read.load(Ordering::Relaxed);
        let available = end.saturating_sub(start);
        let n = available.min(out.len());
        if n > 0 {
            if let Ok(data) = self.data.read() {
                let at = start % RING_SAMPLES;
                let first = n.min(RING_SAMPLES - at);
                out[..first].copy_from_slice(&data[at..at + first]);
                if n > first {
                    out[first..n].copy_from_slice(&data[..n - first]);
                }
            }
            self.read.store(start + n, Ordering::Release);
        } else if available == 0 && self.done.load(Ordering::Acquire) {
            self.finished.store(true, Ordering::Release);
        }
        n
    }

    fn mark_done(&self) {
        self.done.store(true, Ordering::Release);
    }

    fn take_finished(&self) -> bool {
        self.finished.swap(false, Ordering::AcqRel)
    }
}

/// 音频线程与控制线程共享的只读状态。音频线程只用原子值和 `try_read`。
pub struct MusicShared {
    tracks: RwLock<Vec<Track>>,
    index: AtomicU64,
    state: AtomicU8,
    error: AtomicU8,
    playing: AtomicBool,
    ring: Arc<PcmRing>,
    epoch: AtomicU64,
    cancel: Mutex<Arc<AtomicBool>>,
    failures: AtomicU32,
}

impl MusicShared {
    fn new() -> Self {
        Self {
            tracks: RwLock::new(Vec::new()),
            index: AtomicU64::new(0),
            state: AtomicU8::new(MusicState::Idle as u8),
            error: AtomicU8::new(MusicError::None as u8),
            playing: AtomicBool::new(false),
            ring: Arc::new(PcmRing::new()),
            epoch: AtomicU64::new(0),
            cancel: Mutex::new(Arc::new(AtomicBool::new(false))),
            failures: AtomicU32::new(0),
        }
    }

    pub fn state(&self) -> MusicState {
        match self.state.load(Ordering::Relaxed) {
            1 => MusicState::Loading,
            2 => MusicState::Playing,
            3 => MusicState::Paused,
            4 => MusicState::Error,
            _ => MusicState::Idle,
        }
    }

    pub fn error(&self) -> MusicError {
        match self.error.load(Ordering::Relaxed) {
            1 => MusicError::NoClientId,
            2 => MusicError::Api,
            3 => MusicError::Network,
            4 => MusicError::RateLimited,
            5 => MusicError::Decode,
            _ => MusicError::None,
        }
    }

    pub fn is_playing(&self) -> bool {
        self.playing.load(Ordering::Relaxed)
    }

    pub fn index(&self) -> usize {
        self.index.load(Ordering::Relaxed) as usize
    }

    pub fn current_track(&self) -> Option<Track> {
        let tracks = self.tracks.read().ok()?;
        tracks.get(self.index()).cloned()
    }

    pub fn track_count(&self) -> usize {
        self.tracks.read().map(|t| t.len()).unwrap_or(0)
    }

    fn has_tracks(&self) -> bool {
        self.track_count() > 0
    }

    fn set_state(&self, state: MusicState) {
        self.state.store(state as u8, Ordering::Relaxed);
    }

    fn set_error(&self, error: MusicError) {
        self.error.store(error as u8, Ordering::Relaxed);
        if error != MusicError::None {
            self.playing.store(false, Ordering::Relaxed);
            self.ring.mark_done();
            self.set_state(MusicState::Error);
        }
    }

    fn note_failure(&self) -> u32 {
        self.failures.fetch_add(1, Ordering::AcqRel) + 1
    }

    fn reset_failures(&self) {
        self.failures.store(0, Ordering::Relaxed);
    }

    /// 音频线程调用：从环形缓冲取 PCM，失败时本帧静音而不是阻塞。
    pub fn read_frames(&self, out: &mut [f32]) -> usize {
        self.ring.read_into(out)
    }

    pub fn take_finished(&self) -> bool {
        self.ring.take_finished()
    }

    fn is_current(&self, epoch: u64) -> bool {
        self.epoch.load(Ordering::Acquire) == epoch
    }

    fn cancel_active(&self) {
        if let Ok(cancel) = self.cancel.lock() {
            cancel.store(true, Ordering::Release);
        }
        self.epoch.fetch_add(1, Ordering::AcqRel);
    }

    fn begin_load(&self) -> (u64, Arc<AtomicBool>) {
        self.cancel_active();
        let cancel = Arc::new(AtomicBool::new(false));
        if let Ok(mut current) = self.cancel.lock() {
            *current = Arc::clone(&cancel);
        }
        self.ring.reset();
        self.set_state(MusicState::Loading);
        (self.epoch.load(Ordering::Acquire), cancel)
    }
}

enum Command {
    PlayPause,
    Next,
    Prev,
    Stop,
}

/// Jamendo 播放器。控制调用是异步的，下载与解码在独立线程完成。
pub struct MusicPlayer {
    shared: Arc<MusicShared>,
    client: Option<JamendoClient>,
    cache_dir: Arc<RwLock<PathBuf>>,
    tx: Option<Sender<Command>>,
    _worker: Option<JoinHandle<()>>,
}

impl MusicPlayer {
    pub fn new() -> Self {
        let shared = Arc::new(MusicShared::new());
        let client = JamendoClient::from_env();
        if client.is_none() {
            shared.set_error(MusicError::NoClientId);
        }
        let cache_dir = Arc::new(RwLock::new(default_cache_dir()));
        let (tx, rx) = mpsc::channel::<Command>();

        let worker_shared = Arc::clone(&shared);
        let worker_client = client.clone();
        let worker_dir = Arc::clone(&cache_dir);
        let worker = thread::spawn(move || {
            worker_loop(rx, worker_shared, worker_client, worker_dir);
        });

        Self {
            shared,
            client,
            cache_dir,
            tx: Some(tx),
            _worker: Some(worker),
        }
    }

    pub fn shared(&self) -> &Arc<MusicShared> {
        &self.shared
    }

    pub fn has_client_id(&self) -> bool {
        self.client.is_some()
    }

    pub fn set_cache_dir(&self, path: impl Into<PathBuf>) {
        if let Ok(mut dir) = self.cache_dir.write() {
            *dir = path.into();
        }
    }

    pub fn play_pause(&self) {
        let _ = self.tx.as_ref().map(|tx| tx.send(Command::PlayPause));
    }

    pub fn next(&self) {
        let _ = self.tx.as_ref().map(|tx| tx.send(Command::Next));
    }

    pub fn prev(&self) {
        let _ = self.tx.as_ref().map(|tx| tx.send(Command::Prev));
    }

    pub fn stop(&self) {
        let _ = self.tx.as_ref().map(|tx| tx.send(Command::Stop));
    }
}

impl Drop for MusicPlayer {
    fn drop(&mut self) {
        self.shared.cancel_active();
        self.stop();
        self.tx.take();
    }
}

fn worker_loop(
    rx: Receiver<Command>,
    shared: Arc<MusicShared>,
    client: Option<JamendoClient>,
    cache_dir: Arc<RwLock<PathBuf>>,
) {
    while let Ok(command) = rx.recv() {
        match command {
            Command::Stop => {
                shared.cancel_active();
                shared.playing.store(false, Ordering::Relaxed);
                shared.set_state(MusicState::Idle);
            }
            Command::PlayPause => {
                if shared.is_playing() {
                    shared.playing.store(false, Ordering::Relaxed);
                    shared.set_state(MusicState::Paused);
                } else if shared.state() == MusicState::Error || !shared.has_tracks() {
                    spawn_load(&shared, &client, &cache_dir, true);
                } else {
                    shared.playing.store(true, Ordering::Relaxed);
                    shared.set_state(MusicState::Playing);
                }
            }
            Command::Next => step(&shared, &client, &cache_dir, 1),
            Command::Prev => step(&shared, &client, &cache_dir, -1),
        }
    }
}

fn step(shared: &Arc<MusicShared>, client: &Option<JamendoClient>, cache_dir: &Arc<RwLock<PathBuf>>, dir: i64) {
    let count = shared.track_count() as i64;
    let next = if count > 0 {
        (shared.index() as i64 + dir).rem_euclid(count) as usize
    } else {
        0
    };
    shared.index.store(next as u64, Ordering::Relaxed);
    spawn_load(shared, client, cache_dir, true);
}

fn spawn_load(
    shared: &Arc<MusicShared>,
    client: &Option<JamendoClient>,
    cache_dir: &Arc<RwLock<PathBuf>>,
    autoplay: bool,
) {
    let (epoch, cancel) = shared.begin_load();
    let worker_shared = Arc::clone(shared);
    let worker_client = client.clone();
    let worker_dir = Arc::clone(cache_dir);
    thread::spawn(move || {
        load_current(worker_shared, worker_client, worker_dir, epoch, cancel, autoplay);
    });
}

/// 单曲失败先跳过；连续 3 次或限流才把错误抛给 UI（DESIGN §7.4）。
fn fail_track(
    shared: &Arc<MusicShared>,
    epoch: u64,
    err: MusicError,
    client: &Option<JamendoClient>,
    cache_dir: &Arc<RwLock<PathBuf>>,
) {
    if !shared.is_current(epoch) {
        return;
    }
    if matches!(err, MusicError::RateLimited | MusicError::NoClientId) {
        shared.set_error(err);
        return;
    }

    let failures = shared.note_failure();
    let count = shared.track_count();
    if failures >= MAX_TRACK_FAILURES || count <= 1 {
        shared.set_error(err);
        return;
    }

    let next = (shared.index() + 1) % count;
    shared.index.store(next as u64, Ordering::Relaxed);
    eprintln!(
        "da_audio: Jamendo 曲目失败 {:?}，跳到下一首 ({}/{})",
        err, failures, MAX_TRACK_FAILURES
    );
    spawn_load(shared, client, cache_dir, true);
}

fn load_current(
    shared: Arc<MusicShared>,
    client: Option<JamendoClient>,
    cache_dir: Arc<RwLock<PathBuf>>,
    epoch: u64,
    cancel: Arc<AtomicBool>,
    autoplay: bool,
) {
    let Some(client) = client else {
        if shared.is_current(epoch) {
            shared.set_error(MusicError::NoClientId);
        }
        return;
    };

    if shared.track_count() == 0 {
        match client.fetch_tracks() {
            Ok(tracks) => {
                if let Ok(mut guard) = shared.tracks.write() {
                    *guard = tracks;
                }
            }
            Err(err) => {
                if shared.is_current(epoch) {
                    shared.set_error(err);
                }
                return;
            }
        }
    }
    if !shared.is_current(epoch) || cancel.load(Ordering::Relaxed) {
        return;
    }

    let Some(track) = shared.current_track() else {
        if shared.is_current(epoch) {
            shared.set_error(MusicError::Api);
        }
        return;
    };

    let dir = cache_dir
        .read()
        .map(|d| d.clone())
        .unwrap_or_else(|_| default_cache_dir());
    if std::fs::create_dir_all(&dir).is_err() {
        if shared.is_current(epoch) {
            shared.set_error(MusicError::Network);
        }
        return;
    }
    let file = dir.join(format!("{}.mp3", track.id));

    let source = Arc::new(StreamSource::new());
    if file.exists() {
        match std::fs::read(&file) {
            Ok(bytes) => {
                source.append(&bytes);
                source.finish();
            }
            Err(_) => {
                source.abort();
                fail_track(&shared, epoch, MusicError::Decode, &Some(client.clone()), &cache_dir);
                return;
            }
        }
    } else {
        let downloader_shared = Arc::clone(&shared);
        let downloader_client = client.clone();
        let downloader_source = Arc::clone(&source);
        let downloader_cancel = Arc::clone(&cancel);
        let downloader_dir = Arc::clone(&cache_dir);
        let downloader_url = track.audio_url.clone();
        thread::spawn(move || {
            if let Err(err) = downloader_client.stream_to(
                &downloader_url,
                &downloader_source,
                Some(&file),
                &downloader_cancel,
            ) {
                if !downloader_cancel.load(Ordering::Relaxed) {
                    downloader_source.abort();
                    let retry_client = Some(downloader_client.clone());
                    fail_track(
                        &downloader_shared,
                        epoch,
                        err,
                        &retry_client,
                        &downloader_dir,
                    );
                }
            }
        });
    }

    // 等足够识别 MP3 头与尾部 ID3 的字节，再初始化解码器；后续读取会阻塞等待下载。
    source.wait_for_bytes(INIT_BYTES);
    if !shared.is_current(epoch) || cancel.load(Ordering::Relaxed) {
        return;
    }

    let config = DecoderConfig::new(Format::F32, CHANNELS_U32, SAMPLE_RATE);
    let reader = StreamReader {
        inner: Arc::clone(&source),
    };
    let mut decoder = match Decoder::from_read(reader, Some(&config)) {
        Ok(decoder) => decoder,
        Err(_) => {
            source.abort();
            fail_track(&shared, epoch, MusicError::Decode, &Some(client.clone()), &cache_dir);
            return;
        }
    };
    shared.reset_failures();

    let mut block = vec![0.0f32; DECODE_SAMPLES];
    let mut started = false;
    loop {
        if !shared.is_current(epoch) || cancel.load(Ordering::Relaxed) {
            return;
        }
        if shared.ring.free() < DECODE_SAMPLES {
            thread::sleep(Duration::from_millis(20));
            continue;
        }
        let frames = {
            let mut view = FramesMut::wrap(&mut block, Format::F32, CHANNELS_U32);
            decoder.read_pcm_frames(&mut view) as usize
        };
        if frames == 0 {
            break;
        }
        if shared.ring.push(&block[..frames * CHANNELS]) == 0 {
            thread::sleep(Duration::from_millis(10));
        }
        if !started && shared.ring.available() >= READY_SAMPLES {
            started = true;
            shared.playing.store(true, Ordering::Relaxed);
            shared.set_state(MusicState::Playing);
        }
    }

    shared.ring.mark_done();
    if !started && autoplay && shared.is_current(epoch) && !cancel.load(Ordering::Relaxed) {
        shared.playing.store(true, Ordering::Relaxed);
        shared.set_state(MusicState::Playing);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn music_state_codes_are_stable() {
        assert_eq!(MusicState::Idle as u8, 0);
        assert_eq!(MusicState::Playing as u8, 2);
        assert_eq!(MusicError::NoClientId as u8, 1);
    }

    #[test]
    fn default_cache_path_is_under_temp() {
        assert!(default_cache_dir().ends_with("jamendo"));
    }

    #[test]
    fn ring_handles_wraparound() {
        let ring = PcmRing::new();
        let first = vec![1.0f32; RING_SAMPLES - 4];
        assert_eq!(ring.push(&first), first.len());
        let mut out = vec![0.0f32; 8];
        assert_eq!(ring.read_into(&mut out), 8);

        let second = vec![2.0f32; 12];
        assert_eq!(ring.push(&second), 12);
        let mut out2 = vec![0.0f32; RING_SAMPLES - 4];
        assert_eq!(ring.read_into(&mut out2), RING_SAMPLES - 4);
        assert_eq!(out2[0], 1.0);
        assert_eq!(out2[RING_SAMPLES - 5], 2.0);
    }

    #[test]
    fn shuffle_is_a_permutation() {
        let mut tracks: Vec<Track> = (0..20)
            .map(|i| Track {
                id: i.to_string(),
                ..Track::default()
            })
            .collect();
        shuffle(&mut tracks, 42);
        let mut ids: Vec<u32> = tracks.iter().map(|t| t.id.parse().unwrap()).collect();
        ids.sort_unstable();
        assert_eq!(ids, (0..20).collect::<Vec<_>>());
    }

    /// 真连 Jamendo。默认忽略，手动跑：
    /// `DA_JAMENDO_CLIENT_ID=... cargo test -p da-audio live_ -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn live_fetch_and_stream() {
        let client = JamendoClient::from_env().expect("需要 client id");
        let tracks = client.fetch_tracks().expect("拉取曲目单");
        assert!(!tracks.is_empty(), "曲目单不应为空");
        let first = &tracks[0];
        println!("{} 首，首曲：{}", tracks.len(), first.credit());
        assert!(first.audio_url.contains("jamendo.com"));

        let mut response = client.agent.get(&first.audio_url).call().expect("拉流");
        let mut reader = response.body_mut().as_reader();
        let mut buf = [0u8; 4096];
        let n = reader.read(&mut buf).expect("读流");
        assert!(n >= 3);
        assert_eq!(&buf[..3], b"ID3", "音频应以 MP3 ID3 头开始");

        // 走与 load_current 相同的路径：stream_to 写缓存文件，再交给 miniaudio 解码。
        let tmp = std::env::temp_dir().join("da_jamendo_live.mp3");
        let source = Arc::new(StreamSource::new());
        client
            .stream_to(
                &first.audio_url,
                &source,
                Some(&tmp),
                &AtomicBool::new(false),
            )
            .expect("下载写缓存");
        let file = std::fs::File::open(&tmp).expect("打开缓存文件");
        let config = DecoderConfig::new(Format::F32, CHANNELS_U32, SAMPLE_RATE);
        let mut decoder = Decoder::from_read(file, Some(&config)).expect("初始化解码器");
        let mut block = vec![0.0f32; DECODE_SAMPLES];
        let mut total = 0usize;
        for _ in 0..200 {
            let frames = {
                let mut view = FramesMut::wrap(&mut block, Format::F32, CHANNELS_U32);
                decoder.read_pcm_frames(&mut view) as usize
            };
            if frames == 0 {
                break;
            }
            total += frames;
        }
        assert!(total > 0, "应解码出 PCM 帧");
        println!("解码 {:.1}s PCM", total as f32 / SAMPLE_RATE as f32);
    }
}
