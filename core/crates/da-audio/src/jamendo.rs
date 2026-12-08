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
use std::collections::HashMap;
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
/// 可选关键词池（都走歌单 `namesearch`）。实际用哪几个由「天气 + 时段」决定。
/// 每个词都已用真实 client id 核实过能展开出曲目（个别歌单为空，靠 offset 轮换换到有歌的）。
const STATION_KEYWORDS: [&str; 17] = [
    "ambient",
    "chillout",
    "relaxation",
    "lounge",
    "soundtrack",
    "piano",
    "nature",
    "meditation",
    "lofi",
    "classical",
    "acoustic",
    "jazz",
    "downtempo",
    "bossa",
    "sleep",
    "newage",
    "guitar",
];
/// 天气未知（壳还没拿到天气）时用这个值。
pub const WEATHER_UNKNOWN: u32 = u32::MAX;
/// 播放氛围：自动（跟随天气/时段）、专注、放松、入睡。
pub const MOOD_AUTO: u32 = 0;
pub const MOOD_FOCUS: u32 = 1;
pub const MOOD_RELAX: u32 = 2;
pub const MOOD_SLEEP: u32 = 3;
const PLAYLISTS_PER_QUERY: u32 = 2;
const MAX_PLAYLISTS: usize = 10;
const TRACKS_PER_PLAYLIST: u32 = 25;
const MAX_STATION_TRACKS: usize = 50;
const MIN_TRACK_SECS: u32 = 45;
/// 曲目单磁盘缓存有效期（6 小时）。同一「氛围 + 天气 + 时段」组合直接读盘，不再打 API。
const STATION_CACHE_TTL_SECS: i64 = 6 * 3600;

// ---- 自然衰老播放：按天记次，热度指数衰减，热曲降权 ----
/// 热度半衰期（天）：N 天前的 1 次播放只折算成 0.5^(N/7) 次。
const AGE_HALF_LIFE_DAYS: i64 = 7;
/// 热度降权系数：热度 1 的曲目权重是全新曲目的 1/(1+k)。
const AGE_WEIGHT_K: f64 = 0.55;

/// 按 WMO 天气码与本地时段挑一组关键词。
///
/// 天气优先（雨/雪/雾/阴各自定调），晴天再按时段；未知天气等同晴天。
/// 关键词只从 [`STATION_KEYWORDS`] 里取，顺序就是展开歌单的优先级。
fn station_queries(weather: u32, hour: u32, mood: u32) -> Vec<&'static str> {
    // 用户手选的氛围优先级最高；自动档才看天气与时段。
    match mood {
        MOOD_FOCUS => return vec!["piano", "classical", "lofi", "ambient", "downtempo"],
        MOOD_RELAX => return vec!["lounge", "chillout", "acoustic", "bossa", "guitar"],
        MOOD_SLEEP => return vec!["sleep", "meditation", "ambient", "newage", "piano"],
        _ => {}
    }
    if matches!(weather, 51..=57 | 61..=67 | 80..=82 | 95..=99) {
        // 雨 / 雷雨：安静、内省，不要节奏感强的 lounge。
        return vec!["ambient", "meditation", "piano", "lofi", "relaxation"];
    }
    if matches!(weather, 71..=77 | 85..=86) {
        // 雪：清亮、留白。
        return vec!["piano", "classical", "ambient", "meditation", "newage"];
    }
    if matches!(weather, 45 | 48) {
        // 雾：偏空间感与环境音。
        return vec!["ambient", "meditation", "nature", "newage", "downtempo"];
    }
    if matches!(weather, 1..=3) {
        // 阴 / 多云：放松但不至于太静。
        return vec!["lounge", "chillout", "lofi", "acoustic", "guitar"];
    }

    // 晴（含未知）：按时段。
    match hour {
        5..=8 => vec!["nature", "acoustic", "guitar", "piano", "classical"],
        9..=16 => vec!["piano", "lofi", "lounge", "bossa", "acoustic"],
        17..=21 => vec!["lounge", "jazz", "bossa", "downtempo", "guitar"],
        _ => vec!["meditation", "ambient", "lofi", "newage", "sleep"],
    }
}

const RING_SECONDS: usize = 8;
const READY_SECONDS: usize = 5;
const RING_FRAMES: usize = RING_SECONDS * SAMPLE_RATE as usize;
const RING_SAMPLES: usize = RING_FRAMES * CHANNELS;
const READY_SAMPLES: usize = READY_SECONDS * SAMPLE_RATE as usize * CHANNELS;
const DECODE_SAMPLES: usize = 4096 * CHANNELS;
/// 单曲完整缓存上限；超过则放弃缓存但仍可流式播放。
const CACHE_LIMIT: usize = 16 * 1024 * 1024;
const INIT_BYTES: usize = 64 * 1024;

/// 音质档位：false = 96kbps(mp31)，true = 192kbps(mp32)。
/// App 内只有一个播放器实例，用全局开关比一层层往下传参数简单，
/// 下一次取曲目单时生效，正在放的这首不受影响。
static HIFI: AtomicBool = AtomicBool::new(false);

pub fn set_hifi(on: bool) {
    HIFI.store(on, Ordering::Relaxed);
}

pub fn hifi() -> bool {
    HIFI.load(Ordering::Relaxed)
}

/// Jamendo 的 audioformat 参数名有点反直觉：mp31 是 96kbps，mp32 是 192kbps。
fn audio_format() -> &'static str {
    if hifi() {
        "mp32"
    } else {
        "mp31"
    }
}

/// 缓存文件名带上档位，切换音质时不会误用另一档的旧文件。
fn cache_suffix() -> &'static str {
    if hifi() {
        "hq"
    } else {
        "std"
    }
}
const MAX_TRACK_FAILURES: u32 = 3;

#[derive(Clone)]
pub struct JamendoClient {
    client_id: String,
    agent: ureq::Agent,
    /// 每次刷新换一个检索页，让「重开」或「放完一轮」能换到另一批歌单。
    cursor: Arc<AtomicU32>,
    /// 壳推过来的 WMO 天气码，决定这一轮用哪组关键词。
    weather: Arc<AtomicU32>,
    /// 用户手选的播放氛围（0 自动 / 1 专注 / 2 放松 / 3 入睡），非 0 时盖过天气与时段。
    mood: Arc<AtomicU32>,
}

impl JamendoClient {
    pub fn from_env() -> Option<Self> {
        let id = client_id_from_env().or_else(client_id_from_file)?;
        Some(Self::from_id(&id))
    }

    /// 设置页里填写 key 后热更新用：不重启 App 也能建出客户端。
    pub fn from_id(id: &str) -> Self {
        let id = id.trim().to_string();
        let cursor = cached_cursor().unwrap_or(0);
        Self {
            client_id: id,
            agent: ureq::Agent::new_with_defaults(),
            cursor: Arc::new(AtomicU32::new(cursor)),
            weather: Arc::new(AtomicU32::new(WEATHER_UNKNOWN)),
            mood: Arc::new(AtomicU32::new(MOOD_AUTO)),
        }
    }

    /// 壳每次刷新天气时调用；下一次取曲目单时生效。
    pub fn set_weather(&self, code: u32) {
        self.weather.store(code, Ordering::Relaxed);
    }

    pub fn weather(&self) -> u32 {
        self.weather.load(Ordering::Relaxed)
    }

    /// 用户手选的播放氛围；下一次取曲目单时生效。
    pub fn set_mood(&self, mood: u32) {
        self.mood.store(mood.min(MOOD_SLEEP), Ordering::Relaxed);
    }

    pub fn mood(&self) -> u32 {
        self.mood.load(Ordering::Relaxed)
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
            let msg = value["headers"]["error_message"].as_str().unwrap_or("");
            if msg.to_lowercase().contains("client") {
                return Err(MusicError::InvalidClient);
            }
            return Err(MusicError::Api);
        }
        Ok(value)
    }

    /// 取一个环境曲目单：检索若干氛围歌单，再展开成曲目。
    /// 取一批曲目：先看 6 小时磁盘缓存，命中就 0 次 API；失败时退回同组合的旧缓存。
    pub fn fetch_tracks(&self) -> Result<Vec<Track>, MusicError> {
        let hour = {
            use chrono::Timelike;
            chrono::Local::now().hour()
        };
        let queries = station_queries(self.weather(), hour, self.mood());
        let key = queries.join("+");
        if let Some(tracks) = self.cached_tracks(&key, true) {
            if std::env::var_os("DA_MUSIC_DEBUG").is_some() {
                eprintln!("jamendo: 命中曲目缓存（{} 首，key={key}）", tracks.len());
            }
            return Ok(tracks);
        }
        // 只有真正走网络时才推进游标：缓存命中不会把页号白白推高。
        let page = self.cursor.fetch_add(1, Ordering::Relaxed);
        if std::env::var_os("DA_MUSIC_DEBUG").is_some() {
            eprintln!(
                "jamendo: 第 {page} 页 weather={} hour={hour} mood={} 关键词={queries:?}",
                self.weather(),
                self.mood()
            );
        }
        match self.fetch_tracks_network(page, &queries) {
            Ok(tracks) => {
                self.store_tracks(&key, page, &tracks);
                Ok(tracks)
            }
            Err(err) => {
                // 网络/限流时宁可用旧缓存先放，也不把播放器卡死。
                if let Some(tracks) = self.cached_tracks(&key, false) {
                    if std::env::var_os("DA_MUSIC_DEBUG").is_some() {
                        eprintln!("jamendo: 拉取失败，退回旧缓存（{} 首）", tracks.len());
                    }
                    return Ok(tracks);
                }
                Err(err)
            }
        }
    }

    fn fetch_tracks_network(
        &self,
        page: u32,
        queries: &[&'static str],
    ) -> Result<Vec<Track>, MusicError> {
        let mut first_err = None;
        let mut playlist_ids = Vec::new();
        // 从 page 对应的关键词开始轮转，保证不同批次、不同时段都会换到不同关键词。
        let n = queries.len().max(1);
        for k in 0..n {
            if playlist_ids.len() >= MAX_PLAYLISTS {
                break;
            }
            let query = queries[(page as usize + k) % n];
            // 每个查询用不同页偏移，换批次时能拿到别的歌单。
            let offset = ((page as usize + k) * PLAYLISTS_PER_QUERY as usize) % 30;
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

    /// `fresh_only=false` 允许超期缓存（网络失败兜底）。
    fn cached_tracks(&self, key: &str, fresh_only: bool) -> Option<Vec<Track>> {
        let raw = std::fs::read_to_string(station_cache_path()?).ok()?;
        let value: serde_json::Value = serde_json::from_str(&raw).ok()?;
        if value["key"].as_str()? != key {
            return None;
        }
        if fresh_only {
            let fetched_at = value["fetched_at"].as_i64()?;
            if now_secs() - fetched_at > STATION_CACHE_TTL_SECS {
                return None;
            }
        }
        let tracks: Vec<Track> = serde_json::from_value(value["tracks"].clone()).ok()?;
        (!tracks.is_empty()).then_some(tracks)
    }

    fn store_tracks(&self, key: &str, page: u32, tracks: &[Track]) {
        let Some(path) = station_cache_path() else { return };
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let value = serde_json::json!({
            "fetched_at": now_secs(),
            "key": key,
            "page": page,
            "cursor": self.cursor.load(Ordering::Relaxed),
            "tracks": tracks,
        });
        if let Err(err) = std::fs::write(&path, value.to_string()) {
            eprintln!("da_audio: 写曲目缓存失败 {err}");
        }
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
            "{API_BASE}playlists/tracks/?client_id={}&format=json&limit={TRACKS_PER_PLAYLIST}&id={playlist_id}&audioformat={}",
            self.client_id,
            audio_format()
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
            "{API_BASE}tracks/?client_id={}&format=json&limit={MAX_STATION_TRACKS}&offset={offset}&audioformat={}&include=licenses",
            self.client_id,
            audio_format()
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

    /// 流式下载：每块立刻喂给解码器，同时完整落盘到缓存（超限则丢弃）。
    /// 只有下载完成才会把 `.part` 重命名为正式缓存，避免半截文件被当成完整曲目播放。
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

        let part_path = cache_file.map(|path| path.with_extension("mp3.part"));
        let mut file = match part_path.as_deref() {
            Some(path) => std::fs::File::create(path).ok(),
            None => None,
        };

        let mut buf = [0u8; 16 * 1024];
        let mut cached = 0usize;
        let mut overflowed = false;
        let mut write_failed = false;
        loop {
            if cancel.load(Ordering::Relaxed) {
                source.abort();
                break;
            }
            let n = reader.read(&mut buf).map_err(|_| MusicError::Network)?;
            if n == 0 {
                break;
            }
            source.append(&buf[..n]);
            if let Some(writer) = file.as_mut() {
                let room = CACHE_LIMIT.saturating_sub(cached);
                let take = room.min(n);
                if take > 0 && writer.write_all(&buf[..take]).is_err() {
                    write_failed = true;
                    file = None;
                } else {
                    cached += take;
                    if take < n {
                        overflowed = true;
                    }
                }
            }
        }
        source.finish();

        if let Some(writer) = file.as_mut() {
            let _ = writer.flush();
        }
        drop(file);

        if let (Some(part), Some(final_path)) = (part_path.as_deref(), cache_file) {
            let complete = !cancel.load(Ordering::Relaxed) && !overflowed && !write_failed && cached > 0;
            if complete {
                if std::fs::rename(part, final_path).is_err() {
                    let _ = std::fs::remove_file(part);
                }
            } else {
                let _ = std::fs::remove_file(part);
            }
        }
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
fn app_support_dir() -> Option<PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(
        PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("DesktopAssistant"),
    )
}

/// 曲目单缓存：`~.../DesktopAssistant/jamendo_station.json`。
fn station_cache_path() -> Option<PathBuf> {
    Some(app_support_dir()?.join("jamendo_station.json"))
}

/// 跨启动恢复检索游标，缓存过期时不会每次都从第 0 页重来。
fn cached_cursor() -> Option<u32> {
    let raw = std::fs::read_to_string(station_cache_path()?).ok()?;
    let value: serde_json::Value = serde_json::from_str(&raw).ok()?;
    value["cursor"].as_u64().map(|v| v as u32)
}

fn now_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// 播放历史：`track id -> (本地日期序号 -> 当日播放次数)`。
#[derive(Default, Clone)]
struct PlayHistory {
    days: HashMap<String, HashMap<i64, u32>>,
}

/// 本地日期序号（用日期而不是秒，跨天自然翻页，不受时长影响）。
fn local_day() -> i64 {
    // 本地零点起算的天序号：加上本地 UTC 偏移后再按 86400 整除，
    // 这样每次都是本地 0 点翻页（不是 UTC 8 点）。
    let now = chrono::Local::now();
    (now.timestamp() + now.offset().local_minus_utc() as i64) / 86_400
}

fn play_history_path() -> Option<PathBuf> {
    Some(app_support_dir()?.join("jamendo_play_history.json"))
}

impl PlayHistory {
    fn load() -> Self {
        let Some(path) = play_history_path() else {
            return Self::default();
        };
        let Ok(raw) = std::fs::read_to_string(path) else {
            return Self::default();
        };
        let Ok(value) = serde_json::from_str::<serde_json::Value>(&raw) else {
            return Self::default();
        };
        let Some(object) = value.as_object() else {
            return Self::default();
        };
        let days = object
            .iter()
            .filter_map(|(id, per_day)| {
                let map = per_day.as_object()?.iter().filter_map(|(day, count)| {
                    Some((day.parse::<i64>().ok()?, count.as_u64()? as u32))
                }).collect::<HashMap<_, _>>();
                Some((id.clone(), map))
            })
            .collect();
        Self { days }
    }

    fn save(&self) {
        let Some(path) = play_history_path() else { return };
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let mut object = serde_json::Map::new();
        for (id, per_day) in &self.days {
            let inner: serde_json::Map<String, serde_json::Value> = per_day
                .iter()
                .map(|(day, count)| (day.to_string(), serde_json::json!(count)))
                .collect();
            object.insert(id.clone(), serde_json::Value::Object(inner));
        }
        if let Err(err) = std::fs::write(&path, serde_json::Value::Object(object).to_string()) {
            eprintln!("da_audio: 写播放历史失败 {err}");
        }
    }

    fn note(&mut self, id: &str, day: i64) {
        *self.days.entry(id.to_string()).or_default().entry(day).or_insert(0) += 1;
    }

    /// 当前热度：每天的次数按 0.5^(距今天数 / 半衰期) 折算求和。
    fn heat(&self, id: &str, today: i64) -> f64 {
        let Some(per_day) = self.days.get(id) else { return 0.0 };
        per_day.iter().map(|(&day, &count)| {
            let age = (today - day).max(0) as f64;
            count as f64 * 0.5_f64.powf(age / AGE_HALF_LIFE_DAYS as f64)
        }).sum()
    }

    /// 选定曲目的权重：热度越高权重越低，但永不为 0（老歌仍有机会被随机到）。
    fn weight(&self, id: &str, today: i64) -> f64 {
        1.0 / (1.0 + self.heat(id, today) * AGE_WEIGHT_K)
    }
}

/// 用 xorshift 生成一个 [0,1) 的随机数；不引入 rand 依赖。
fn unit_random(seed: &mut u64) -> f64 {
    let mut x = *seed | 1;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *seed = x;
    (x >> 11) as f64 / (1u64 << 53) as f64
}

/// 按权重轮盘赌选一个下标。weights 必须非空且全为正。
fn weighted_pick(weights: &[f64], seed: u64) -> usize {
    let total: f64 = weights.iter().sum();
    if total <= 0.0 || weights.len() == 1 {
        return 0;
    }
    let mut state = seed | 1;
    let target = unit_random(&mut state) * total;
    let mut acc = 0.0;
    for (i, weight) in weights.iter().enumerate() {
        acc += *weight;
        if target < acc {
            return i;
        }
    }
    weights.len() - 1
}

fn client_id_from_file() -> Option<String> {
    let path = app_support_dir()?.join("jamendo_client_id");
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
        ureq::Error::StatusCode(401 | 403) => MusicError::InvalidClient,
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
    /// 用户是否想要播放。暂停 = false；后台加载线程不许越过它把 playing 置真。
    intent: AtomicBool,
    ring: Arc<PcmRing>,
    epoch: AtomicU64,
    cancel: Mutex<Arc<AtomicBool>>,
    failures: AtomicU32,
    /// 自然衰老播放历史（持久化到磁盘）。
    history: Mutex<PlayHistory>,
    /// 单曲循环：开启时自然播完只重播当前曲目，且不计播放次数。
    repeat_one: AtomicBool,
    /// 当前曲目已消费的采样数（含声道），用于锁屏进度。
    position: AtomicU64,
}

impl MusicShared {
    fn new() -> Self {
        Self {
            tracks: RwLock::new(Vec::new()),
            index: AtomicU64::new(0),
            state: AtomicU8::new(MusicState::Idle as u8),
            error: AtomicU8::new(MusicError::None as u8),
            playing: AtomicBool::new(false),
            intent: AtomicBool::new(false),
            ring: Arc::new(PcmRing::new()),
            epoch: AtomicU64::new(0),
            cancel: Mutex::new(Arc::new(AtomicBool::new(false))),
            failures: AtomicU32::new(0),
            history: Mutex::new(PlayHistory::load()),
            repeat_one: AtomicBool::new(false),
            position: AtomicU64::new(0),
        }
    }

    pub fn set_repeat_one(&self, value: bool) {
        self.repeat_one.store(value, Ordering::Relaxed);
    }

    pub fn repeat_one(&self) -> bool {
        self.repeat_one.load(Ordering::Relaxed)
    }

    /// 自然播完一首：单曲循环或列表仅一首时不记次，否则给当前曲目计一次并落盘。
    fn note_natural_finish(&self) {
        if self.repeat_one() || self.track_count() <= 1 {
            return;
        }
        let Some(track) = self.current_track() else { return };
        if let Ok(mut history) = self.history.lock() {
            history.note(&track.id, local_day());
            history.save();
        }
    }

    /// 自然播完后的下一首：按热度权重轮盘赌选；手动 next/prev 不走这里。
    fn next_weighted_index(&self) -> usize {
        let count = self.track_count();
        if count <= 1 {
            return 0;
        }
        let today = local_day();
        let Ok(history) = self.history.lock() else {
            return (self.index() + 1) % count;
        };
        let Ok(tracks) = self.tracks.read() else {
            return (self.index() + 1) % count;
        };
        let weights: Vec<f64> = tracks.iter().map(|t| history.weight(&t.id, today)).collect();
        let seed = (now_secs() as u64)
            ^ (self.index() as u64).rotate_left(17)
            ^ (std::process::id() as u64).rotate_left(31);
        weighted_pick(&weights, seed)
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
            6 => MusicError::InvalidClient,
            _ => MusicError::None,
        }
    }

    pub fn is_playing(&self) -> bool {
        self.playing.load(Ordering::Relaxed)
    }

    fn intent(&self) -> bool {
        self.intent.load(Ordering::Relaxed)
    }

    fn set_intent(&self, value: bool) {
        self.intent.store(value, Ordering::Relaxed);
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

    fn clear_tracks(&self) {
        if let Ok(mut guard) = self.tracks.write() {
            guard.clear();
        }
        self.index.store(0, Ordering::Relaxed);
        self.reset_failures();
        self.ring.reset();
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
        let n = self.ring.read_into(out);
        if n > 0 {
            self.position.fetch_add(n as u64, Ordering::Relaxed);
        }
        n
    }

    /// 当前曲目播放位置（秒）。
    pub fn position_seconds(&self) -> f32 {
        let samples = self.position.load(Ordering::Relaxed) as f32;
        samples / (SAMPLE_RATE as f32 * CHANNELS as f32)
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
        self.position.store(0, Ordering::Relaxed);
        self.set_state(MusicState::Loading);
        (self.epoch.load(Ordering::Acquire), cancel)
    }
}

enum Command {
    PlayPause,
    /// 用户手动点下一首：线性 +1，不记次。
    Next,
    /// 曲目自然播完后的自动推进：按热度加权选曲，且给刚播完的曲目记次。
    NextAuto,
    Prev,
    Stop,
    /// 丢掉内存曲目单、重新按当前氛围/天气取一批（切氛围立即生效用）。
    Reload,
    /// 设置页填写 Jamendo Client ID 后热更新客户端。
    SetClientId(String),
}

/// Jamendo 播放器。控制调用是异步的，下载与解码在独立线程完成。
pub struct MusicPlayer {
    shared: Arc<MusicShared>,
    client: Option<JamendoClient>,
    mood: Arc<AtomicU32>,
    cache_dir: Arc<RwLock<PathBuf>>,
    tx: Option<Sender<Command>>,
    _worker: Option<JoinHandle<()>>,
}

impl MusicPlayer {
    pub fn new() -> Self {
        let shared = Arc::new(MusicShared::new());
        let mood = Arc::new(AtomicU32::new(MOOD_AUTO));
        let mut client = JamendoClient::from_env();
        if let Some(c) = client.as_mut() {
            c.mood = Arc::clone(&mood);
        }
        if client.is_none() {
            shared.set_error(MusicError::NoClientId);
        }
        let cache_dir = Arc::new(RwLock::new(default_cache_dir()));
        let (tx, rx) = mpsc::channel::<Command>();

        let worker_shared = Arc::clone(&shared);
        let worker_client = client.clone();
        let worker_dir = Arc::clone(&cache_dir);
        let worker_mood = Arc::clone(&mood);
        let worker = thread::spawn(move || {
            worker_loop(rx, worker_shared, worker_client, worker_dir, worker_mood);
        });

        Self {
            shared,
            client,
            mood,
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

    /// 设置页保存 key 后调用：替换本地客户端并通知下载线程，无需重启。
    pub fn set_client_id(&mut self, id: &str) {
        let id = id.trim();
        if id.is_empty() {
            return;
        }
        let mut client = JamendoClient::from_id(id);
        client.mood = Arc::clone(&self.mood);
        self.client = Some(client);
        self.shared.set_error(MusicError::None);
        let _ = self.tx.as_ref().map(|tx| tx.send(Command::SetClientId(id.to_string())));
    }

    /// 天气码随 client 的 `Arc` 共享给下载线程，下一次取曲目单时生效。
    pub fn set_weather(&self, code: u32) {
        if let Some(client) = &self.client {
            client.set_weather(code);
        }
    }

    /// 用户手选氛围，同样在下一次取曲目单时生效。
    pub fn set_mood(&self, mood: u32) {
        self.mood.store(mood.min(MOOD_SLEEP), Ordering::Relaxed);
    }

    /// 缓存目录里已下载曲目的总字节数（含临时 .part），用于设置页展示。
    pub fn cache_bytes(&self) -> u64 {
        let dir = match self.cache_dir.read() {
            Ok(dir) => dir.clone(),
            Err(_) => default_cache_dir(),
        };
        let Ok(entries) = std::fs::read_dir(&dir) else {
            return 0;
        };
        entries
            .flatten()
            .filter_map(|entry| entry.metadata().ok())
            .filter(|meta| meta.is_file())
            .map(|meta| meta.len())
            .sum()
    }

    /// 清空已下载的曲目缓存，返回释放的字节数。
    /// 正在播放的那首已在内存里、不会被打断；正在下载的会自动作废（.part 一并删掉）。
    pub fn clear_cache(&self) -> u64 {
        let dir = match self.cache_dir.read() {
            Ok(dir) => dir.clone(),
            Err(_) => default_cache_dir(),
        };
        let Ok(entries) = std::fs::read_dir(&dir) else {
            return 0;
        };
        let mut freed = 0u64;
        for entry in entries.flatten() {
            let Ok(meta) = entry.metadata() else { continue };
            if !meta.is_file() {
                continue;
            }
            let len = meta.len();
            if std::fs::remove_file(entry.path()).is_ok() {
                freed += len;
            }
        }
        freed
    }

    /// 切换音质档位；下一次加载曲目时生效，正在播的这首不打断。
    pub fn set_hifi(&self, on: bool) {
        set_hifi(on);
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

    /// 曲目自然播完后由核心调用：记次 + 加权选下一首。
    pub fn next_auto(&self) {
        let _ = self.tx.as_ref().map(|tx| tx.send(Command::NextAuto));
    }

    pub fn prev(&self) {
        let _ = self.tx.as_ref().map(|tx| tx.send(Command::Prev));
    }

    pub fn stop(&self) {
        let _ = self.tx.as_ref().map(|tx| tx.send(Command::Stop));
    }

    /// 曲目单作废并立刻重拉（切播放氛围时用）。
    pub fn reload(&self) {
        let _ = self.tx.as_ref().map(|tx| tx.send(Command::Reload));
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
    mut client: Option<JamendoClient>,
    cache_dir: Arc<RwLock<PathBuf>>,
    mood: Arc<AtomicU32>,
) {
    while let Ok(command) = rx.recv() {
        match command {
            Command::Stop => {
                shared.set_intent(false);
                shared.cancel_active();
                shared.playing.store(false, Ordering::Relaxed);
                shared.set_state(MusicState::Idle);
            }
            Command::PlayPause => {
                // 意图按「当前是否在播或在为我加载」反推，避免加载中按暂停被当成再开一次。
                let want_play = !(shared.is_playing()
                    || (shared.intent() && shared.state() == MusicState::Loading));
                shared.set_intent(want_play);
                if !want_play {
                    shared.playing.store(false, Ordering::Relaxed);
                    if shared.state() != MusicState::Loading {
                        shared.set_state(MusicState::Paused);
                    }
                } else if shared.state() == MusicState::Loading {
                    // 已有加载在跑，等缓冲就绪后按 intent 自动开播。
                } else if shared.state() == MusicState::Error || !shared.has_tracks() {
                    spawn_load(&shared, &client, &cache_dir);
                } else {
                    shared.playing.store(true, Ordering::Relaxed);
                    shared.set_state(MusicState::Playing);
                }
            }
            Command::Reload => {
                // 切氛围不改变播放意图：暂停时重拉完仍保持暂停。
                shared.cancel_active();
                shared.clear_tracks();
                spawn_load(&shared, &client, &cache_dir);
            }
            Command::Next => {
                shared.set_intent(true);
                step(&shared, &client, &cache_dir, 1);
            }
            Command::NextAuto => {
                shared.note_natural_finish();
                shared.set_intent(true);
                if shared.repeat_one() {
                    // 单曲循环：不换曲目，直接重播当前；note_natural_finish 已跳过记次。
                    spawn_load(&shared, &client, &cache_dir);
                } else {
                    let next = shared.next_weighted_index();
                    shared.index.store(next as u64, Ordering::Relaxed);
                    spawn_load(&shared, &client, &cache_dir);
                }
            }
            Command::Prev => {
                shared.set_intent(true);
                step(&shared, &client, &cache_dir, -1);
            }
            Command::SetClientId(id) => {
                let mut next = JamendoClient::from_id(&id);
                next.mood = Arc::clone(&mood);
                shared.set_error(MusicError::None);
                client = Some(next);
                shared.clear_tracks();
                shared.set_intent(false);
            }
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
    spawn_load(shared, client, cache_dir);
}

fn spawn_load(
    shared: &Arc<MusicShared>,
    client: &Option<JamendoClient>,
    cache_dir: &Arc<RwLock<PathBuf>>,
) {
    let (epoch, cancel) = shared.begin_load();
    let worker_shared = Arc::clone(shared);
    let worker_client = client.clone();
    let worker_dir = Arc::clone(cache_dir);
    thread::spawn(move || {
        load_current(worker_shared, worker_client, worker_dir, epoch, cancel);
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
    spawn_load(shared, client, cache_dir);
}

/// 正在预加载的曲目 id，避免来回切歌时重复下载同一首。
static PREFETCHING: std::sync::OnceLock<std::sync::Mutex<std::collections::HashSet<String>>> =
    std::sync::OnceLock::new();

fn prefetching_set() -> &'static std::sync::Mutex<std::collections::HashSet<String>> {
    PREFETCHING.get_or_init(|| std::sync::Mutex::new(std::collections::HashSet::new()))
}

/// 后台预加载下一首：只落缓存文件，不参与当前播放的环形缓冲。
fn spawn_prefetch(
    shared: &Arc<MusicShared>,
    client: &JamendoClient,
    cache_dir: &Arc<RwLock<PathBuf>>,
    current_id: &str,
) {
    let client = client.clone();
    let count = shared.track_count();
    if count < 2 {
        return;
    }
    let next_index = (shared.index() + 1) % count;
    let track = shared
        .tracks
        .read()
        .ok()
        .and_then(|tracks| tracks.get(next_index).cloned());
    let Some(track) = track else { return };
    if track.id == current_id || track.audio_url.is_empty() {
        return;
    }

    let dir = cache_dir
        .read()
        .map(|d| d.clone())
        .unwrap_or_else(|_| default_cache_dir());
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }
    let file = dir.join(format!("{}-{}.mp3", track.id, cache_suffix()));
    if file.exists() {
        return;
    }

    {
        let mut guard = match prefetching_set().lock() {
            Ok(guard) => guard,
            Err(_) => return,
        };
        if !guard.insert(track.id.clone()) {
            return;
        }
    }

    let id = track.id.clone();
    thread::spawn(move || {
        let sink = Arc::new(StreamSource::new());
        let cancel = AtomicBool::new(false);
        let result = client.stream_to(&track.audio_url, &sink, Some(&file), &cancel);
        if let Err(err) = result {
            if !matches!(err, MusicError::RateLimited | MusicError::NoClientId) {
                eprintln!("da_audio: 预加载下一首失败（忽略）{:?}", err);
            }
        }
        if let Ok(mut guard) = prefetching_set().lock() {
            guard.remove(&id);
        }
    });
}

fn load_current(
    shared: Arc<MusicShared>,
    client: Option<JamendoClient>,
    cache_dir: Arc<RwLock<PathBuf>>,
    epoch: u64,
    cancel: Arc<AtomicBool>,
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
    let file = dir.join(format!("{}-{}.mp3", track.id, cache_suffix()));

    let source = Arc::new(StreamSource::new());
    let file_cached = file.exists();
    if file_cached {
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
        let prefetch_after = Arc::clone(&downloader_shared);
        let prefetch_client = downloader_client.clone();
        let prefetch_dir = Arc::clone(&downloader_dir);
        let prefetch_track = track.id.clone();
        let prefetch_epoch = epoch;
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
            } else if prefetch_after.is_current(prefetch_epoch)
                && !downloader_cancel.load(Ordering::Relaxed)
            {
                // 本曲下载完成后再去预取下一首，两者不再抢同一根管子。
                spawn_prefetch(&prefetch_after, &prefetch_client, &prefetch_dir, &prefetch_track);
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
    let mut prefetched = false;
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
            if !prefetched && file_cached {
                prefetched = true;
                // 只有当前曲目已在本地时才预取下一首：还在下载时并发预取会把带宽分掉，
                // 直接导致正在播的这一首缓冲见底（真机上出现过播到 8 秒卡停）。
                spawn_prefetch(&shared, &client, &cache_dir, &track.id);
            }
            if shared.intent() {
                shared.playing.store(true, Ordering::Relaxed);
                shared.set_state(MusicState::Playing);
            } else {
                // 用户在缓冲期间按了暂停：不越过意图自动开播。
                shared.playing.store(false, Ordering::Relaxed);
                shared.set_state(MusicState::Paused);
            }
        }
    }

    shared.ring.mark_done();
    if !prefetched && shared.is_current(epoch) && !cancel.load(Ordering::Relaxed) {
        spawn_prefetch(&shared, &client, &cache_dir, &track.id);
    }
    if !started && shared.intent() && shared.is_current(epoch) && !cancel.load(Ordering::Relaxed) {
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
    fn station_cache_sits_next_to_client_id() {
        let path = station_cache_path().expect("有 HOME");
        assert!(path.ends_with("DesktopAssistant/jamendo_station.json"));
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
    fn play_history_decays_by_day() {
        let mut history = PlayHistory::default();
        let today = 20_000;
        history.note("hot", today);
        history.note("hot", today);
        history.note("hot", today - 7);
        history.note("fresh", today);

        // 今天 2 次 + 7 天前 1 次（半衰期 7 天折算成 0.5）= 2.5
        assert!((history.heat("hot", today) - 2.5).abs() < 1e-6);
        assert!((history.heat("fresh", today) - 1.0).abs() < 1e-6);
        assert_eq!(history.heat("unknown", today), 0.0);
        // 热曲权重低于新曲，但永不为 0。
        assert!(history.weight("hot", today) < history.weight("fresh", today));
        assert!(history.weight("hot", today) > 0.0);
    }

    #[test]
    fn weighted_pick_stays_in_range_and_favors_light() {
        let weights = [0.1, 0.9, 0.5];
        for seed in 0..64u64 {
            let picked = weighted_pick(&weights, seed);
            assert!(picked < 3);
        }
        // 极小权重仍可能被选中（永不为 0 的原则）。
        let mut saw_first = false;
        for seed in 0..512u64 {
            if weighted_pick(&[0.001, 1.0], seed) == 0 {
                saw_first = true;
                break;
            }
        }
        assert!(saw_first, "权重再低也要保留被选中的机会");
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

    #[test]
    fn mood_overrides_weather_and_hour() {
        assert_eq!(station_queries(63, 12, MOOD_FOCUS), vec!["piano", "classical", "lofi", "ambient", "downtempo"]);
        assert_eq!(station_queries(0, 2, MOOD_RELAX)[0], "lounge");
        assert_eq!(station_queries(0, 12, MOOD_SLEEP)[0], "sleep");
        // 自动档才落回天气/时段。
        assert_eq!(station_queries(0, 12, MOOD_AUTO)[0], "piano");
    }

    #[test]
    fn weather_and_hour_pick_keywords() {
        // 未知天气先落到时段分支。
        let night = station_queries(WEATHER_UNKNOWN, 2, MOOD_AUTO);
        assert!(night.contains(&"meditation") && night.contains(&"sleep"), "{night:?}");
        let dawn = station_queries(0, 7, MOOD_AUTO);
        assert_eq!(dawn[0], "nature");
        let day = station_queries(0, 12, MOOD_AUTO);
        assert_eq!(day[0], "piano");
        let evening = station_queries(0, 19, MOOD_AUTO);
        assert_eq!(evening[0], "lounge");

        // 天气优先于时段。
        assert_eq!(station_queries(63, 12, MOOD_AUTO)[0], "ambient", "雨天不排 lounge");
        assert_eq!(station_queries(73, 19, MOOD_AUTO)[0], "piano", "雪天");
        assert_eq!(station_queries(45, 12, MOOD_AUTO)[0], "ambient", "雾");
        assert_eq!(station_queries(3, 2, MOOD_AUTO)[0], "lounge", "阴天");
    }

    #[test]
    fn station_queries_stay_inside_the_keyword_pool() {
        for code in [WEATHER_UNKNOWN, 0, 1, 2, 3, 45, 51, 61, 71, 80, 85, 95] {
            for hour in 0..24 {
                let queries = station_queries(code, hour, MOOD_AUTO);
                assert!(!queries.is_empty());
                for q in &queries {
                    assert!(STATION_KEYWORDS.contains(q), "{q} 不在关键词池里");
                }
            }
        }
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
