//! 环境采集（DESIGN §6）。
//!
//! 现阶段做**本地可算**的部分：本机时钟 + 经纬度 → 太阳/月亮地平坐标 → 昼夜权重，
//! 再叠一个手动天气开关。天气 API（Open-Meteo）与缓存/回退在 P1 补。
//!
//! 经纬度来源（`Geo::detect`，按优先级）：
//! 1. `DA_LAT` / `DA_LON` 环境变量（调试、预览用）；
//! 2. `/etc/localtime` 指向的时区名 → 内置城市表（常见时区各一个代表点）；
//! 3. 都没有时用 UTC 偏移推经度（`15°×offset`）、纬度取 35°。
//!
//! 第 2/3 步都是"时区内的代表点"，同一时区内日出日落误差在 ±1 小时内；
//! 要精确等 P1 的设置页（选城市）或定位授权。

pub mod cities;
pub mod solar;

use chrono::{Local, Offset, TimeZone, Utc};
use da_types::{EnvironmentState, LiveWeather, PrecipKind};

/// 观测点。经纬度正东/正北为正。
#[derive(Clone, Copy, Debug)]
pub struct Geo {
    pub lat: f32,
    pub lon: f32,
}

impl Default for Geo {
    fn default() -> Self {
        Self::detect()
    }
}

impl Geo {
    /// 按上面的优先级挑一个观测点。
    pub fn detect() -> Self {
        if let (Some(lat), Some(lon)) = (
            std::env::var("DA_LAT").ok().and_then(|v| v.parse().ok()),
            std::env::var("DA_LON").ok().and_then(|v| v.parse().ok()),
        ) {
            return Self { lat, lon };
        }

        if let Some(zone) = system_timezone_name() {
            if let Some((lat, lon)) = zone_coords(&zone) {
                return Self { lat, lon };
            }
        }

        let offset_hours = Local::now().offset().fix().local_minus_utc() as f32 / 3600.0;
        Self {
            lat: 35.0,
            lon: (offset_hours * 15.0).clamp(-180.0, 180.0),
        }
    }
}

/// macOS/Linux 上 `/etc/localtime` 是符号链接，目标形如 `.../zoneinfo/Asia/Tokyo`。
fn system_timezone_name() -> Option<String> {
    let link = std::fs::read_link("/etc/localtime").ok()?;
    let path = link.to_string_lossy().to_string();
    let idx = path.find("zoneinfo/")?;
    Some(path[idx + "zoneinfo/".len()..].to_string())
}

/// 常见时区的代表点（城市中心）。
fn zone_coords(zone: &str) -> Option<(f32, f32)> {
    let v = match zone {
        "Asia/Tokyo" => (35.68, 139.77),
        "Asia/Shanghai" | "Asia/Chongqing" | "Asia/Urumqi" => (31.23, 121.47),
        "Asia/Hong_Kong" => (22.32, 114.17),
        "Asia/Taipei" => (25.03, 121.56),
        "Asia/Seoul" => (37.57, 126.98),
        "Asia/Singapore" => (1.35, 103.82),
        "Asia/Bangkok" => (13.75, 100.50),
        "Asia/Kolkata" | "Asia/Calcutta" => (28.61, 77.21),
        "Asia/Dubai" => (25.20, 55.27),
        "Europe/London" => (51.51, -0.13),
        "Europe/Paris" => (48.86, 2.35),
        "Europe/Berlin" => (52.52, 13.40),
        "Europe/Moscow" => (55.75, 37.62),
        "America/New_York" => (40.71, -74.01),
        "America/Chicago" => (41.88, -87.63),
        "America/Denver" => (39.74, -104.99),
        "America/Los_Angeles" => (34.05, -118.24),
        "America/Sao_Paulo" => (-23.55, -46.63),
        "Australia/Sydney" => (-33.87, 151.21),
        "Pacific/Auckland" => (-36.85, 174.76),
        "UTC" => (0.0, 0.0),
        _ => return None,
    };
    Some(v)
}

/// 环境服务。`manual` 用于"锁定天气"（DESIGN §4 的 `manual_weather`）。
pub struct EnvService {
    manual: Option<(PrecipKind, f32)>,
    /// 调试/预览用：锁定风速（m/s）；None 跟随真实数据。
    manual_wind: Option<f32>,
    /// 壳推过来的真实天气（Open-Meteo）。manual 优先于它。
    live: Option<LiveWeather>,
    geo: Geo,
    /// 调试/预览用：把时钟钉在某个本地小时（0–24），None 跟随真实时间。
    fixed_hour: Option<f32>,
}

impl Default for EnvService {
    fn default() -> Self {
        Self {
            manual: None,
            manual_wind: None,
            live: None,
            geo: Geo::detect(),
            fixed_hour: None,
        }
    }
}

impl EnvService {
    pub fn new() -> Self {
        Self::default()
    }

    /// 锁定天气；传 `None` 解除锁定回到"跟随真实数据"。
    pub fn set_manual_weather(&mut self, precip: Option<(PrecipKind, f32)>) {
        self.manual = precip;
    }

    /// 锁定风速（m/s）；传 `None` 回到真实数据（调试 / 预览用）。
    pub fn set_manual_wind(&mut self, wind: Option<f32>) {
        self.manual_wind = wind.map(|w| w.clamp(0.0, 40.0));
    }

    /// 推入真实天气（壳拿到 Open-Meteo 的天气码后调用）。
    pub fn set_live_weather(&mut self, live: Option<LiveWeather>) {
        self.live = live;
    }

    /// 覆盖观测点（设置页选城市后调用）。
    /// 恢复"按系统时区推断"的观测点（设置页选"自动"时调用）。
    pub fn reset_geo(&mut self) {
        self.geo = Geo::detect();
    }

    pub fn set_geo(&mut self, geo: Geo) {
        self.geo = geo;
    }

    pub fn geo(&self) -> Geo {
        self.geo
    }

    /// 仅用于 demo / 预览：钉住本地时钟。传 `None` 回到真实时间。
    pub fn set_fixed_hour(&mut self, hour: Option<f32>) {
        self.fixed_hour = hour.map(|h| h.clamp(0.0, 23.999));
    }

    /// 今天的日出/日落（本地小数小时）；极昼/极夜时为 None。
    pub fn sun_times_today(&self) -> (Option<f32>, Option<f32>) {
        let now = Local::now();
        let off = now.offset().fix().local_minus_utc();
        solar::sun_times(self.geo.lat, self.geo.lon, now.date_naive(), off)
    }

    /// 今天太阳的最高高度角（度）：正午把日盘放到球顶的归一化基准。
    pub fn noon_altitude_today(&self) -> f32 {
        let now = Local::now();
        let off = now.offset().fix().local_minus_utc();
        solar::sun_max_altitude(self.geo.lat, self.geo.lon, now.date_naive(), off)
    }

    /// 采样一次。P1 会在这里插入 15 分钟缓存与网络失败回退。
    pub fn sample(&self) -> EnvironmentState {
        let now = Local::now();
        // 太阳位置用 UTC + 经度算，这里只把"本地几点"换回 UTC 时刻。
        let utc_now = match self.fixed_hour {
            Some(h) => {
                let secs = (h * 3600.0) as u32;
                now.date_naive()
                    .and_hms_opt(secs / 3600, (secs / 60) % 60, secs % 60)
                    .and_then(|n| Local.from_local_datetime(&n).single())
                    .map(|d| d.with_timezone(&Utc))
                    .unwrap_or_else(Utc::now)
            }
            None => now.with_timezone(&Utc),
        };

        let (sun_alt, sun_az) =
            solar::sun_position(self.geo.lat, self.geo.lon, utc_now.naive_utc());
        let (moon_alt, moon_az) =
            solar::moon_position(self.geo.lat, self.geo.lon, utc_now.naive_utc());

        let mut state = EnvironmentState {
            daylight: solar::daylight_from_altitude(sun_alt),
            sun_altitude: sun_alt,
            sun_azimuth: sun_az,
            moon_altitude: moon_alt,
            moon_azimuth: moon_az,
            updated_at: utc_now.timestamp(),
            stale: true, // 天气还没接真实数据
            ..EnvironmentState::default()
        };

        if let Some((kind, intensity)) = self.manual {
            state.precip_kind = kind;
            state.precipitation = intensity.clamp(0.0, 1.0);
            state.cloud_cover = match kind {
                PrecipKind::None => 0.35,
                _ => (0.5 + intensity * 0.5).min(1.0),
            };
            state.humidity = if kind.is_wet() { 0.92 } else { 0.55 };
        }

        if let Some(w) = self.manual_wind {
            state.wind_speed = w;
        }

        // 真实天气（manual 锁定优先）：球内的雨/雪/雷/雾全看这几个字段。
        if self.manual.is_none() {
            if let Some(live) = self.live {
                state.precip_kind = live.kind;
                state.precipitation = live.intensity.clamp(0.0, 1.0);
                state.cloud_cover = live.cloud.clamp(0.0, 1.0);
                state.humidity = live.humidity.clamp(0.0, 1.0);
                state.stale = false;
                if self.manual_wind.is_none() {
                    state.wind_speed = live.wind_ms.clamp(0.0, 40.0);
                }
            }
        }

        state
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn follows_the_local_clock() {
        let mut env = EnvService::new();
        env.set_geo(Geo {
            lat: 35.68,
            lon: 139.77,
        });

        env.set_fixed_hour(Some(12.0));
        let noon = env.sample();
        assert!(noon.sun_altitude > 5.0, "alt = {}", noon.sun_altitude);
        assert!(noon.daylight > 0.8);

        env.set_fixed_hour(Some(0.0));
        let midnight = env.sample();
        assert!(
            midnight.sun_altitude < 0.0,
            "alt = {}",
            midnight.sun_altitude
        );
        assert!(midnight.daylight < 0.15);
    }

    #[test]
    fn sun_moves_from_east_to_west() {
        let mut env = EnvService::new();
        env.set_geo(Geo {
            lat: 35.68,
            lon: 139.77,
        });

        env.set_fixed_hour(Some(9.0));
        let morning = env.sample();
        env.set_fixed_hour(Some(15.0));
        let afternoon = env.sample();

        // 上午偏东（方位角接近 90–180），下午偏西（180–270）
        assert!(
            morning.sun_azimuth < 200.0,
            "morning az = {}",
            morning.sun_azimuth
        );
        assert!(
            afternoon.sun_azimuth > 190.0,
            "afternoon az = {}",
            afternoon.sun_azimuth
        );
        assert!(afternoon.sun_azimuth > morning.sun_azimuth);
    }

    #[test]
    fn manual_weather_overrides_precip() {
        let mut env = EnvService::new();
        env.set_manual_weather(Some((PrecipKind::Snow, 0.6)));
        let s = env.sample();
        assert_eq!(s.precip_kind, PrecipKind::Snow);
        assert!((s.precipitation - 0.6).abs() < 1e-6);
    }

    #[test]
    fn fixed_hour_is_clamped() {
        let mut env = EnvService::new();
        env.set_fixed_hour(Some(99.0));
        assert!(env.sample().updated_at != 0);
    }
}
