//! FFI 导出层（DESIGN §4）。
//!
//! P0-3 先提供手写 C ABI（`shell` 模块，macOS AppKit 壳使用）；
//! P0-5 再接 `uniffi`，生成 Swift 绑定 + xcframework。
//! 现在同时保留纯 Rust 的再导出，保证 workspace 与 iOS（只编 net）都能过。

#[cfg(feature = "render")]
mod shell;

/// iOS / 无渲染壳：只持有 Core 的传输会话。
mod transfer_session;

/// 无路由器直连（AWDL / MultipeerConnectivity）的通道桥，两个壳共用。
mod direct;

/// 局域网卡牌游戏（iOS 壳接入；纯 Rust，无渲染依赖）。
mod game_session;

// miniaudio 关闭运行时链接后，CoreAudio 后端直接引用这些系统 framework。
// swiftc 侧也必须在 build.sh 里链接同一组 framework。
#[cfg(all(feature = "audio", target_os = "macos"))]
#[link(name = "CoreFoundation", kind = "framework")]
#[link(name = "CoreAudio", kind = "framework")]
#[link(name = "AudioToolbox", kind = "framework")]
#[link(name = "AudioUnit", kind = "framework")]
extern "C" {}

// iOS 的环境床走 AVAudioSession + AudioUnit；miniaudio 的 CoreAudio 后端需要这些框架。
#[cfg(all(feature = "audio", target_os = "ios"))]
#[link(name = "AVFoundation", kind = "framework")]
#[link(name = "Foundation", kind = "framework")]
#[link(name = "CoreFoundation", kind = "framework")]
#[link(name = "CoreAudio", kind = "framework")]
#[link(name = "AudioToolbox", kind = "framework")]
extern "C" {}

pub use da_app::{Core, CoreEvent, PlatformHost, RenderTarget, SCENE_COUNT};

// ---- 城市表（设置页用；三端共用 da-env::cities）----

use std::ffi::{c_char, CStr};

#[no_mangle]
pub extern "C" fn da_city_count() -> u32 {
    da_env::cities::CITIES.len() as u32
}

fn city(i: u32) -> Option<&'static da_env::cities::City> {
    da_env::cities::CITIES.get(i as usize)
}

#[no_mangle]
pub extern "C" fn da_city_lat(index: u32) -> f32 {
    city(index).map(|c| c.lat).unwrap_or(f32::NAN)
}

#[no_mangle]
pub extern "C" fn da_city_lon(index: u32) -> f32 {
    city(index).map(|c| c.lon).unwrap_or(f32::NAN)
}

/// 把城市名（UTF-8）写进 `out`（最多 `cap` 字节，含结尾 0）。成功返回 0。
#[no_mangle]
pub extern "C" fn da_city_name(index: u32, out: *mut c_char, cap: usize) -> i32 {
    let Some(c) = city(index) else { return -1 };
    if out.is_null() || cap < 2 {
        return -1;
    }
    let bytes = c.name.as_bytes();
    let n = bytes.len().min(cap - 1);
    unsafe {
        for (i, b) in bytes[..n].iter().enumerate() {
            *out.add(i) = *b as c_char;
        }
        *out.add(n) = 0;
    }
    0
}

/// 最近的城市的索引（没有城市表时返回 -1）。
#[no_mangle]
pub extern "C" fn da_city_nearest(lat: f32, lon: f32) -> i32 {
    da_env::cities::nearest(lat, lon)
        .map(|i| i as i32)
        .unwrap_or(-1)
}
pub use da_types::{EnvironmentState, PrecipKind, WorldDescriptor};

/// 供 Swift 侧直接调用的最小入口。
///
/// 真接 uniffi 之后会包成 `AssistantCoreProtocol`，签名保持不变：
/// `init()` / `tick(dt_ms)` / `world()` / `lock_weather(kind, intensity)`。
pub struct AssistantCore {
    inner: da_app::Core,
}

impl AssistantCore {
    pub fn new() -> anyhow::Result<Self> {
        Ok(Self {
            inner: da_app::Core::new()?,
        })
    }

    pub fn tick(&mut self, dt_ms: u32) {
        self.inner.tick(dt_ms);
    }

    /// 返回打包好的 uniform（`[f32; 32]`），Swift 侧无需理解字段含义。
    pub fn uniform(&self) -> [f32; 32] {
        self.inner.world().to_uniform()
    }

    pub fn daylight(&self) -> f32 {
        self.inner.state().daylight
    }

    pub fn set_rain(&mut self, intensity: f32) {
        self.inner
            .lock_weather(Some((da_types::PrecipKind::Rain, intensity)));
    }

    pub fn clear_weather(&mut self) {
        self.inner.lock_weather(None);
    }
}

impl Default for AssistantCore {
    fn default() -> Self {
        Self::new().expect("AssistantCore::new 不会失败")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uniform_is_well_sized() {
        let c = AssistantCore::new().unwrap();
        assert_eq!(c.uniform().len() * 4, da_types::world::UNIFORM_BYTES);
    }
}

// ---------------- 日志 ----------------

/// 把 `log` 的记录打到 stderr：模拟器直接进系统日志，真机用
/// `xcrun devicectl device process launch --console` 能看到。
///
/// 之前完全没装 logger，Rust 侧所有 `log::warn!` 都是空转，
/// 排查直连/游戏问题时等于在盲区里猜。
struct StderrLogger {
    level: log::LevelFilter,
}

/// 可选的日志文件：真机上 stderr 进不了系统日志，只能落盘再从容器里拷。
static LOG_FILE: std::sync::Mutex<Option<std::fs::File>> = std::sync::Mutex::new(None);

impl log::Log for StderrLogger {
    fn enabled(&self, metadata: &log::Metadata) -> bool {
        metadata.level() <= self.level
    }

    fn log(&self, record: &log::Record) {
        if !self.enabled(record.metadata()) {
            return;
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default();
        let t = now.as_secs() % 86_400;
        let line = format!(
            "{:02}:{:02}:{:02}.{:03} [{}] {}: {}",
            t / 3600,
            t % 3600 / 60,
            t % 60,
            now.subsec_millis(),
            record.level(),
            record.target(),
            record.args()
        );
        eprintln!("{line}");
        if let Ok(mut guard) = LOG_FILE.lock() {
            if let Some(f) = guard.as_mut() {
                use std::io::Write as _;
                let _ = writeln!(f, "{line}");
                let _ = f.flush();
            }
        }
    }

    fn flush(&self) {}
}

static LOGGER: StderrLogger = StderrLogger {
    level: log::LevelFilter::Info,
};

/// 让 Rust 侧的 `log` 同时写进这个文件（追加）。壳子启动时调一次，
/// 真机排查时把容器里的文件拷出来看。
#[no_mangle]
pub extern "C" fn da_log_set_file(path: *const c_char) -> i32 {
    if path.is_null() {
        return -1;
    }
    let Ok(path) = (unsafe { CStr::from_ptr(path) }).to_str() else {
        return -1;
    };
    let path = path.to_string();
    match std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
    {
        Ok(f) => {
            if let Ok(mut guard) = LOG_FILE.lock() {
                *guard = Some(f);
            }
            init_log();
            log::info!("日志开始: {path}");
            0
        }
        Err(e) => {
            eprintln!("日志文件打不开: {e}");
            -1
        }
    }
}

/// 懒初始化：FFI 入口第一次被调用时装上，不用壳子额外调。
pub(crate) fn init_log() {
    use std::sync::Once;
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let _ = log::set_logger(&LOGGER);
        log::set_max_level(LOGGER.level);
    });
}
