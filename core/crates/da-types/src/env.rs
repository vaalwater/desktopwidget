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
