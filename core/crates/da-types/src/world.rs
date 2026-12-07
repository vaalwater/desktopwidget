//! 世界描述：渲染层的唯一输入（DESIGN §5）。

use crate::{EnvironmentState, PrecipKind};

/// 送进 GPU 的 uniform 大小（字节）。结构见 `shader.wgsl`。
pub const UNIFORM_BYTES: usize = 128;

#[derive(Clone, Copy, Debug)]
pub struct WorldDescriptor {
    pub daylight: f32,
    pub sky_top: [f32; 3],
    pub sky_bottom: [f32; 3],
    pub horizon_glow: [f32; 3],
    pub fog: f32,
    pub rain: f32,
    pub snow: f32,
    /// 雷电强度 0–1（>0 时天气区里闪白）。
    pub thunder: f32,
    /// 雨档 0/1/2/3/4 = 无 / 毛毛雨 / 雨 / 暴雨 / 倾盆（react-weather-effects 的 4 档）。
    pub rain_style: f32,
    /// 雪档 0/1/2 = 无 / 小雪 / 暴雪（GENTLE / STORM_SETTINGS）。
    pub snow_style: f32,
    pub cloud: f32,
    pub wind: f32,
    pub palette_warmth: f32,
    /// 驱动波浪/粒子的相位，单调递增。
    pub time_seconds: f32,
    /// 0 静止 … 1 律动。省电时置 0。
    pub motion: f32,
    /// 太阳高度角/方位角（度）：决定日盘高度、天空色相与地平光位置。
    pub sun_alt: f32,
    pub sun_az: f32,
    /// 月亮高度角/方位角（度）：月亮在地平线下时不出盘。
    pub moon_alt: f32,
    pub moon_az: f32,
    /// 景色（0 山地湖 … 5 城市）。只换地表与世界氛围，日月/天气照旧。
    pub scene: u8,
    /// 指针悬停强度：0 无、1 在球内、2 在箭头热区。只影响箭头透明度。
    pub hover: f32,
    /// 今天太阳的最高高度角（度）。归一化用：正午日盘落在球顶。
    pub noon_alt: f32,
}

/// 与 shader 里的 smoothstep 同口径的标量版本。
fn smooth(x: f32, edge0: f32, edge1: f32) -> f32 {
    let t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

fn lerp3(a: [f32; 3], b: [f32; 3], t: f32) -> [f32; 3] {
    let t = t.clamp(0.0, 1.0);
    [
        a[0] + (b[0] - a[0]) * t,
        a[1] + (b[1] - a[1]) * t,
        a[2] + (b[2] - a[2]) * t,
    ]
}

impl Default for WorldDescriptor {
    fn default() -> Self {
        Self::from_env(&EnvironmentState::default(), 0.0)
    }
}

impl WorldDescriptor {
    /// 由环境状态推导外观。任何调色改动都只改这里，不在 shader 里硬编码常量。
    pub fn from_env(env: &EnvironmentState, time_seconds: f32) -> Self {
        let day = env.daylight.clamp(0.0, 1.0);
        let alt = env.sun_altitude;

        // 晨昏权重：太阳贴近地平线时最大（alt=0 时 1.0，±9° 基本落回 0）。
        // 这是"真实时间"最容易被看出来的地方：日出日落那半小时天是橙的。
        let twilight = (-(alt / 9.0).powf(2.0)).exp() * (1.0 - smooth(alt, 6.0, 26.0));

        // 夜色 / 日色两档插值；日间用更深的线性蓝，出屏后接近天蓝而不是灰白。
        let mut sky_top = lerp3([0.0020, 0.0040, 0.0140], [0.025, 0.100, 0.450], day);
        let mut sky_bottom = lerp3([0.0060, 0.0120, 0.0300], [0.160, 0.480, 0.880], day);

        // 晨昏把地平线染色：底部偏橙、顶部偏紫（比白天更"紫"，避免整片都变橙）。
        sky_bottom = lerp3(sky_bottom, [0.980, 0.470, 0.220], twilight * 0.62);
        sky_top = lerp3(sky_top, [0.130, 0.070, 0.200], twilight * 0.30);

        let day_glow = [1.00, 0.72, 0.42];
        let dusk_glow = [1.00, 0.40, 0.14];
        let night_glow = [0.05, 0.07, 0.15];
        let glow = {
            let g = lerp3(night_glow, day_glow, day);
            lerp3(g, dusk_glow, twilight * 0.92)
        };

        let (rain, snow) = match env.precip_kind {
            PrecipKind::Rain | PrecipKind::Thunder => (env.precipitation, 0.0),
            PrecipKind::Snow => (0.0, env.precipitation),
            PrecipKind::Sleet => (env.precipitation, env.precipitation * 0.6),
            PrecipKind::None => (0.0, 0.0),
        };

        // 气温影响色温：越热越暖（+），越冷越冷（-），幅度克制在 ±10%。
        let warmth = ((env.temperature - 10.0) / 25.0).clamp(0.0, 1.0);

        Self {
            daylight: day,
            sky_top: [
                sky_top[0] * (1.0 + warmth * 0.08),
                sky_top[1],
                sky_top[2] * (1.0 - warmth * 0.10),
            ],
            sky_bottom,
            horizon_glow: glow,
            fog: env.fog(),
            rain,
            snow,
            thunder: if matches!(env.precip_kind, PrecipKind::Thunder) {
                env.precipitation.clamp(0.0, 1.0).max(0.55)
            } else {
                0.0
            },
            rain_style: rain_style(env),
            snow_style: snow_style(env),
            cloud: env.cloud_cover.clamp(0.0, 1.0),
            wind: env.wind_speed,
            palette_warmth: warmth,
            time_seconds,
            motion: if env.is_idle { 1.0 } else { 0.6 },
            sun_alt: env.sun_altitude,
            sun_az: env.sun_azimuth,
            moon_alt: env.moon_altitude,
            moon_az: env.moon_azimuth,
            scene: 0,
            hover: 0.0,
            noon_alt: 45.0,
        }
    }

    /// 按 DESIGN §5.1 的布局打包成 uniform。
    ///
    /// ```text
    /// [ 0.. 3] daylight cloud rain snow
    /// [ 4.. 7] wind fog warmth motion
    /// [ 8]     time_seconds
    /// [ 9]     太阳高度角（度）
    /// [10]     太阳方位角（度）
    /// [11]     月亮高度角（度）
    /// [12..15] sky_top rgb（.w 未用）
    /// [25]     景色 id（0…5，放在 extra.y）
    /// [24]     月亮方位角（度，放在 extra.x）
    /// [16..18] sky_bottom rgb
    /// [20..22] horizon_glow rgb
    /// [29]    雷电强度（flags.y；flags.x 仍是 iOS 方形画布开关）
    /// [30]    雨档 0–4（flags.z）
    /// [31]    雪档 0–2（flags.w）
    /// ```
    pub fn to_uniform(&self) -> [f32; 32] {
        let mut u = [0.0f32; 32];
        u[0..4].copy_from_slice(&[self.daylight, self.cloud, self.rain, self.snow]);
        u[4..8].copy_from_slice(&[self.wind, self.fog, self.palette_warmth, self.motion]);
        u[8] = self.time_seconds;
        u[9] = self.sun_alt;
        u[10] = self.sun_az;
        u[11] = self.moon_alt;
        u[24] = self.moon_az;
        u[25] = self.scene as f32; // extra.y
        u[26] = self.hover; // extra.z（箭头悬停 0/1/2）
        u[27] = self.noon_alt; // extra.w（今日最大太阳高度角）
        u[29] = self.thunder; // flags.y（雷电强度）
        u[30] = self.rain_style; // flags.z（雨档）
        u[31] = self.snow_style; // flags.w（雪档）
        u[12..15].copy_from_slice(&self.sky_top);
        u[16..19].copy_from_slice(&self.sky_bottom);
        u[20..23].copy_from_slice(&self.horizon_glow);
        u
    }
}

/// 雨档：跟 react-weather-effects 的 rain / storm / drizzle / fallout 对齐。
/// 用降水类型 + 强度换档，接真实天气时不需要再改 shader。
fn rain_style(env: &EnvironmentState) -> f32 {
    let p = env.precipitation.clamp(0.0, 1.0);
    match env.precip_kind {
        PrecipKind::Rain => {
            if p < 0.30 {
                1.0 // drizzle
            } else if p < 0.80 {
                2.0 // rain
            } else {
                4.0 // fallout（大颗慢落）
            }
        }
        PrecipKind::Thunder => 3.0, // storm（配闪白）
        PrecipKind::Sleet => {
            if p < 0.5 {
                1.0
            } else {
                2.0
            }
        }
        PrecipKind::Snow | PrecipKind::None => 0.0,
    }
}

/// 雪档：GENTLE_SETTINGS（小雪）/ STORM_SETTINGS（暴雪）。
fn snow_style(env: &EnvironmentState) -> f32 {
    let p = env.precipitation.clamp(0.0, 1.0);
    match env.precip_kind {
        PrecipKind::Snow => {
            if p < 0.60 {
                1.0
            } else {
                2.0
            }
        }
        PrecipKind::Sleet => 1.0,
        _ => 0.0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::PrecipKind;

    #[test]
    fn uniform_layout_is_stable() {
        let d = WorldDescriptor::default();
        let u = d.to_uniform();
        assert!((u[0] - d.daylight).abs() < 1e-6);
        assert!((u[8] - d.time_seconds).abs() < 1e-6);
        assert!((u[12] - d.sky_top[0]).abs() < 1e-6);
        assert_eq!(u.len() * 4, UNIFORM_BYTES);
    }

    #[test]
    fn real_weather_codes_land_on_the_right_effect_style() {
        // 外面下什么，球里就下什么：WMO 码 → 环境状态 → 雨档/雪档。
        let mut env = EnvironmentState::default();
        let code = |c: u32| crate::weather_from_wmo(c);
        let mut style = |c: u32| {
            let w = code(c);
            env.precip_kind = w.kind;
            env.precipitation = w.intensity;
            let d = WorldDescriptor::from_env(&env, 0.0);
            (d.rain_style, d.snow_style, d.thunder)
        };

        assert_eq!(style(0), (0.0, 0.0, 0.0), "晴天不画降水");
        assert_eq!(style(3), (0.0, 0.0, 0.0), "阴天不画降水");
        // 雪：小雪档 / 暴雪档
        assert_eq!(style(71).1, 1.0, "小雪 → gentle");
        assert_eq!(style(75).1, 2.0, "大雪 → storm");
        // 雨：毛毛雨 / 雨 / 暴雨 / 倾盆
        assert_eq!(style(51).0, 1.0, "毛毛雨 → drizzle");
        assert_eq!(style(61).0, 2.0, "小雨 → rain");
        assert_eq!(style(63).0, 2.0, "中雨 → rain");
        assert_eq!(style(65).0, 4.0, "大雨 → fallout");
        // 雷暴：storm 档 + 雷电强度
        let (rain, _, thunder) = style(95);
        assert_eq!(rain, 3.0, "雷暴 → storm");
        assert!(thunder > 0.5, "雷暴要闪");
        // 雨雪互斥
        assert_eq!(style(73).0, 0.0);
        assert_eq!(style(61).1, 0.0);
    }

    #[test]
    fn snow_and_rain_are_mutually_exclusive() {
        let mut env = EnvironmentState::default();
        env.precipitation = 0.7;
        env.precip_kind = PrecipKind::Snow;
        let d = WorldDescriptor::from_env(&env, 0.0);
        assert_eq!(d.rain, 0.0);
        assert!(d.snow > 0.0);
    }
}
