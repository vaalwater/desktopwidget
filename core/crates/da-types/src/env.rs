//! 环境状态：视觉与声音的唯一真相源（DESIGN §6）。

/// 降水类型。`Sleet` 是雨夹雪，视觉上按雨处理、音景上按雪处理。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PrecipKind {
    #[default]
    None,
    Rain,
    Snow,
    Sleet,
    Thunder,
}

impl PrecipKind {
    /// 是否需要在音景里叠底噪雨层。
    pub fn is_wet(self) -> bool {
        matches!(self, PrecipKind::Rain | PrecipKind::Sleet | PrecipKind::Thunder)
    }
}

/// 一次采样得到的"此刻世界"。
#[derive(Clone, Copy, Debug, serde::Serialize, serde::Deserialize)]
pub struct EnvironmentState {
    /// 0 夜 … 1 正午。由太阳高度角直接计算，不走插值。
    pub daylight: f32,
    /// 太阳高度角（度，-90…90）：<0 在地平线下。
    pub sun_altitude: f32,
    /// 太阳方位角（度，0=北 90=东 180=南 270=西）。
    pub sun_azimuth: f32,
    /// 月亮高度角（度）。
    pub moon_altitude: f32,
    /// 月亮方位角（度）。
    pub moon_azimuth: f32,
    /// 0–1 云量。
    pub cloud_cover: f32,
    /// 0–1 降水强度。
    pub precipitation: f32,
    pub precip_kind: PrecipKind,
    /// m/s
    pub wind_speed: f32,
    /// 0–1 相对湿度，>0.85 起雾。
    pub humidity: f32,
    pub temperature: f32,
    /// 0 正常 … 1 过热（ProcessInfo.thermalState 映射）。
    pub thermal: f32,
    pub is_idle: bool,
    /// unix 秒
    pub updated_at: i64,
    /// true = 离线推算（不向用户报错，见 DESIGN §6.4）
    pub stale: bool,
}

impl Default for EnvironmentState {
    fn default() -> Self {
        Self {
            daylight: 0.5,
            sun_altitude: 20.0,
            sun_azimuth: 180.0,
            moon_altitude: -20.0,
            moon_azimuth: 90.0,
            cloud_cover: 0.55,
            precipitation: 0.0,
            precip_kind: PrecipKind::None,
            wind_speed: 2.0,
            humidity: 0.6,
            temperature: 18.0,
            thermal: 0.0,
            is_idle: false,
            updated_at: 0,
            stale: true,
        }
    }
}

/// 实时天气（由壳从 Open-Meteo 的 WMO 天气码翻译过来）。
///
/// 球内的雨/雪/雷电特效只看它的产物：`precip_kind` + `precipitation`，
/// 云量决定天色，湿度决定雾。所以"外面下什么，球里就下什么"。
#[derive(Clone, Copy, Debug, Default)]
pub struct LiveWeather {
    pub kind: PrecipKind,
    /// 0–1 降水强度（决定球的雨档/雪档，以及粒子密度）
    pub intensity: f32,
    /// 0–1 云量
    pub cloud: f32,
    /// 0–1 相对湿度（>0.85 起雾）
    pub humidity: f32,
    /// m/s
    pub wind_ms: f32,
}

/// WMO 4677 天气码 → 球内天气。
///
/// 分成四组：晴/多云（无降水）、雾、毛毛雨~暴雨（含阵雨、冻雨）、
/// 小雪~暴雪（含阵雪）、雷暴。强度按 Open-Meteo 的 slight/moderate/heavy 三档。
pub fn weather_from_wmo(code: u32) -> LiveWeather {
    let mut w = LiveWeather {
        cloud: 0.5,
        humidity: 0.6,
        ..LiveWeather::default()
    };
    match code {
        0 => w.cloud = 0.05,
        1 => w.cloud = 0.25,
        2 => w.cloud = 0.55,
        3 => w.cloud = 0.95,
        // 雾：不降水，但湿度和云量拉满，球里会起雾
        45 | 48 => {
            w.cloud = 0.85;
            w.humidity = 0.97;
        }
        // 毛毛雨 / 冻毛毛雨
        51 => w.set(PrecipKind::Rain, 0.18, 0.70),
        53 => w.set(PrecipKind::Rain, 0.30, 0.80),
        55 => w.set(PrecipKind::Rain, 0.42, 0.90),
        56 | 57 => w.set(PrecipKind::Sleet, 0.35, 0.90),
        // 雨 / 冻雨
        61 => w.set(PrecipKind::Rain, 0.30, 0.85),
        63 => w.set(PrecipKind::Rain, 0.60, 0.95),
        65 => w.set(PrecipKind::Rain, 0.92, 1.0),
        66 | 67 => w.set(PrecipKind::Sleet, 0.60, 0.95),
        // 雪 / 米雪
        71 => w.set(PrecipKind::Snow, 0.30, 0.85),
        73 => w.set(PrecipKind::Snow, 0.58, 0.95),
        75 => w.set(PrecipKind::Snow, 0.95, 1.0),
        77 => w.set(PrecipKind::Snow, 0.25, 0.85),
        // 阵雨
        80 => w.set(PrecipKind::Rain, 0.35, 0.80),
        81 => w.set(PrecipKind::Rain, 0.65, 0.90),
        82 => w.set(PrecipKind::Rain, 0.95, 1.0),
        // 阵雪
        85 => w.set(PrecipKind::Snow, 0.50, 0.90),
        86 => w.set(PrecipKind::Snow, 0.90, 1.0),
        // 雷暴（含冰雹的更强）
        95 => w.set(PrecipKind::Thunder, 0.70, 1.0),
        96 | 99 => w.set(PrecipKind::Thunder, 0.95, 1.0),
        _ => {}
    }
    w
}

impl LiveWeather {
    fn set(&mut self, kind: PrecipKind, intensity: f32, cloud: f32) {
        self.kind = kind;
        self.intensity = intensity.clamp(0.0, 1.0);
        self.cloud = cloud;
        self.humidity = 0.92;
    }
}

impl EnvironmentState {
    /// 雾量：湿度越高越浓，与降水不叠加。
    pub fn fog(&self) -> f32 {
        if self.precipitation > 0.2 {
            (self.humidity * 0.4).min(0.4)
        } else {
            ((self.humidity - 0.7) / 0.3).clamp(0.0, 1.0) * 0.8
        }
    }
}

#[cfg(test)]
mod wmo_tests {
    use super::*;

    #[test]
    fn wmo_groups_map_to_the_expected_kind() {
        assert_eq!(weather_from_wmo(0).kind, PrecipKind::None);
        assert_eq!(weather_from_wmo(3).kind, PrecipKind::None);
        assert_eq!(weather_from_wmo(45).kind, PrecipKind::None, "雾不算降水");
        assert!(weather_from_wmo(45).humidity > 0.9, "雾要湿");
        assert_eq!(weather_from_wmo(51).kind, PrecipKind::Rain);
        assert_eq!(weather_from_wmo(65).kind, PrecipKind::Rain);
        assert_eq!(weather_from_wmo(71).kind, PrecipKind::Snow);
        assert_eq!(weather_from_wmo(85).kind, PrecipKind::Snow);
        assert_eq!(weather_from_wmo(95).kind, PrecipKind::Thunder);
        assert_eq!(weather_from_wmo(99).kind, PrecipKind::Thunder);
        assert_eq!(weather_from_wmo(9999).kind, PrecipKind::None, "未知码不降水");
    }

    #[test]
    fn wmo_slight_moderate_heavy_are_ordered() {
        assert!(weather_from_wmo(65).intensity > weather_from_wmo(63).intensity);
        assert!(weather_from_wmo(63).intensity > weather_from_wmo(61).intensity);
        assert!(weather_from_wmo(75).intensity > weather_from_wmo(73).intensity);
        assert!(weather_from_wmo(73).intensity > weather_from_wmo(71).intensity);
        // 云量也要区分：晴 < 多云 < 阴
        assert!(weather_from_wmo(0).cloud < weather_from_wmo(2).cloud);
        assert!(weather_from_wmo(2).cloud < weather_from_wmo(3).cloud);
    }
}
