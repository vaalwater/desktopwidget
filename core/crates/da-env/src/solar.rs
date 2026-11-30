//! 真实天象：太阳/月亮的地平坐标（高度角 + 方位角）。
//!
//! 只用本地可算的天文近似，不联网：
//! - 太阳走 NOAA 的低阶公式，误差约 1′（对"现在是不是黄昏"完全够）；
//! - 月亮走"平黄经 + 中心差 + 黄赤交角"的低阶月亮理论，位置误差约 1°，够放个盘面。
//!
//! 角度口径：高度角 -90…90（0 = 地平线，正 = 上方）；
//! 方位角 0…360，0 = 正北，90 = 正东，180 = 正南，270 = 正西。

use chrono::{Datelike, NaiveDateTime, Timelike};

const RAD: f64 = std::f64::consts::PI / 180.0;
const DEG: f64 = 180.0 / std::f64::consts::PI;

/// 儒略日 J2000.0（2000-01-01 12:00 UTC）对应的 unix 秒。
const J2000_UNIX: f64 = 946_728_000.0;

fn days_since_j2000(utc: NaiveDateTime) -> f64 {
    let secs = utc.and_utc().timestamp() as f64;
    (secs - J2000_UNIX) / 86_400.0
}

fn norm360(x: f64) -> f64 {
    let mut v = x % 360.0;
    if v < 0.0 {
        v += 360.0;
    }
    v
}

/// 由时角、赤纬、观测纬度算高度角与方位角（度）。
fn horizon(hour_angle_deg: f64, decl_deg: f64, lat_deg: f64) -> (f32, f32) {
    let h = hour_angle_deg * RAD;
    let decl = decl_deg * RAD;
    let lat = lat_deg * RAD;

    let sin_alt = (lat.sin() * decl.sin() + lat.cos() * decl.cos() * h.cos()).clamp(-1.0, 1.0);
    let alt = sin_alt.asin() * DEG;
    let az = norm360(
        (h.sin().atan2(h.cos() * lat.sin() - decl.tan() * lat.cos())) * DEG + 180.0,
    );
    (alt as f32, az as f32)
}

/// 太阳位置。`utc` 取 UTC（本地时间请先换算），`lat/lon` 正东为正。
pub fn sun_position(lat_deg: f32, lon_deg: f32, utc: NaiveDateTime) -> (f32, f32) {
    let day = utc.ordinal() as f64;
    let hour = utc.hour() as f64
        + utc.minute() as f64 / 60.0
        + utc.second() as f64 / 3600.0;

    // NOAA 的分数年角 γ。
    let gamma = (2.0 * std::f64::consts::PI / 365.0) * (day - 1.0 + (hour - 12.0) / 24.0);

    // 时差（分钟）。
    let eqtime = 229.18
        * (0.000_075
            + 0.001_868 * gamma.cos()
            - 0.032_077 * gamma.sin()
            - 0.014_615 * (2.0 * gamma).cos()
            - 0.040_849 * (2.0 * gamma).sin());

    // 赤纬（弧度 → 度）。
    let decl = (0.006_918
        - 0.399_912 * gamma.cos()
        + 0.070_257 * gamma.sin()
        - 0.006_758 * (2.0 * gamma).cos()
        + 0.000_907 * (2.0 * gamma).sin()
        - 0.002_697 * (3.0 * gamma).cos()
        + 0.001_480 * (3.0 * gamma).sin())
        * DEG;

    // 真太阳时（分钟）→ 时角（度）。
    let tst = hour * 60.0 + eqtime + 4.0 * lon_deg as f64;
    let ha = tst / 4.0 - 180.0;

    horizon(ha, decl, lat_deg as f64)
}

/// 月亮位置（低阶理论，位置误差约 1°，足够画盘面/明暗）。
pub fn moon_position(lat_deg: f32, lon_deg: f32, utc: NaiveDateTime) -> (f32, f32) {
    let d = days_since_j2000(utc);

    // 平黄经 / 平近点角 / 升交点角距。
    let l = 218.316 + 13.176_396 * d;
    let m = (134.963 + 13.064_993 * d) * RAD;
    let f = (93.272 + 13.229_350 * d) * RAD;

    // 黄经/黄纬（度）。
    let lambda = (l + 6.289 * m.sin()) * RAD;
    let beta = 5.128 * f.sin() * RAD;

    // 黄赤交角。
    let eps = (23.439_3 - 3.563e-7 * d) * RAD;

    // 转赤道坐标。
    let sin_dec = beta.sin() * eps.cos() + beta.cos() * eps.sin() * lambda.sin();
    let dec = sin_dec.clamp(-1.0, 1.0).asin() * DEG;
    let ra = (lambda.sin() * eps.cos() - beta.tan() * eps.sin())
        .atan2(lambda.cos())
        * DEG;

    // 格林尼治恒星时（度），加本地经度得地方恒星时。
    let gmst = norm360(280.460_618_37 + 360.985_647_366_29 * d + lon_deg as f64);
    let ha = norm360(gmst - ra);

    horizon(ha, dec, lat_deg as f64)
}

/// 地平线阈值：-0.833° 是"日面上缘 + 大气折射"的常用口径。
const HORIZON: f32 = -0.833;

/// 今天的日出/日落，返回**本地小数小时**（无日出/日落时返回 None，如极昼极夜）。
///
/// 用 2 分钟步长扫一遍本地一天，找到高度角穿过 `-0.833°` 的两次；再在区间内细化到分钟。
pub fn sun_times(
    lat: f32,
    lon: f32,
    date: chrono::NaiveDate,
    utc_offset_secs: i32,
) -> (Option<f32>, Option<f32>) {
    use chrono::{NaiveTime, TimeZone, Utc};

    let offset = utc_offset_secs as f64 / 3600.0;

    let alt_at = |local_hour: f64| -> f32 {
        // 本地小时 → UTC：减去时区偏移
        let secs = ((local_hour - offset) * 3600.0).round();
        let secs = secs.rem_euclid(86_400.0) as u32;
        let naive = date.and_time(
            NaiveTime::from_num_seconds_from_midnight_opt(secs % 86_400, 0)
                .unwrap_or_else(|| NaiveTime::from_hms_opt(0, 0, 0).unwrap()),
        );
        let utc = Utc.from_utc_datetime(&naive);
        sun_position(lat, lon, utc.naive_utc()).0
    };

    let mut prev: Option<(f64, f32)> = None;
    let mut rise = None;
    let mut set = None;
    let mut m = 0u32;
    while m <= 1440 {
        let h = m as f64 / 60.0;
        let alt = alt_at(h);
        if let Some((ph, palt)) = prev {
            if palt < HORIZON && alt >= HORIZON && rise.is_none() {
                rise = Some((ph + h) / 2.0);
            }
            if palt >= HORIZON && alt < HORIZON && set.is_none() {
                set = Some((ph + h) / 2.0);
            }
        }
        prev = Some((h, alt));
        m += 2;
    }
    let round_hour = |h: f64| -> f32 { ((h * 60.0).round() / 60.0) as f32 };
    (rise.map(round_hour), set.map(round_hour))
}

/// 今天太阳能达到的最高高度角（度）。正午太阳画在球顶，靠的就是它。
///
/// 和 `sun_times` 一样按 2 分钟步长扫本地一整天取最大值；极夜时返回一个很小的正数，
/// 避免下游除以 0。
pub fn sun_max_altitude(
    lat: f32,
    lon: f32,
    date: chrono::NaiveDate,
    utc_offset_secs: i32,
) -> f32 {
    use chrono::{NaiveTime, TimeZone, Utc};

    let offset = utc_offset_secs as f64 / 3600.0;
    let mut best: f32 = -90.0;
    let mut m = 0u32;
    while m <= 1440 {
        let local_hour = m as f64 / 60.0;
        let secs = ((local_hour - offset) * 3600.0).round();
        let secs = secs.rem_euclid(86_400.0) as u32;
        let naive = date.and_time(
            NaiveTime::from_num_seconds_from_midnight_opt(secs % 86_400, 0)
                .unwrap_or_else(|| NaiveTime::from_hms_opt(0, 0, 0).unwrap()),
        );
        let utc = Utc.from_utc_datetime(&naive);
        let alt = sun_position(lat, lon, utc.naive_utc()).0;
        if alt > best {
            best = alt;
        }
        m += 2;
    }
    best.max(1.0)
}

/// 昼夜权重：太阳高度 -6° 全黑、+12° 白天，中间平滑过渡。
pub fn daylight_from_altitude(alt_deg: f32) -> f32 {
    let t = ((alt_deg + 6.0) / 18.0).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    fn utc(y: i32, m: u32, d: u32, h: u32, mi: u32) -> NaiveDateTime {
        chrono::Utc
            .with_ymd_and_hms(y, m, d, h, mi, 0)
            .unwrap()
            .naive_utc()
    }

    #[test]
    fn equinox_noon_at_equator_is_nearly_overhead() {
        // 春分日正午，赤道太阳接近头顶；扣掉时差（EoT ≈ -8 min）后约 87.9°，与 90° 差在 3° 内。
        let (alt, _az) = sun_position(0.0, 0.0, utc(2026, 3, 20, 12, 0));
        assert!((alt - 90.0).abs() < 3.0, "alt = {alt}");
    }

    #[test]
    fn tokyo_summer_solstice_noon_matches_geometry() {
        // 12:00 JST = 03:00 UTC；理论高度 = 90 - 35.68 + 23.44 ≈ 77.8°
        let (alt, az) = sun_position(35.68, 139.77, utc(2026, 6, 21, 3, 0));
        assert!((alt - 77.7).abs() < 1.5, "alt = {alt}");  // 实算 77.17°
        assert!((az - 185.0).abs() < 20.0, "az = {az}");
    }

    #[test]
    fn tokyo_midnight_sun_is_below_horizon() {
        let (alt, _az) = sun_position(35.68, 139.77, utc(2026, 11, 28, 15, 0));
        assert!(alt < -50.0, "alt = {alt}");
    }

    #[test]
    fn sunrise_is_in_the_east_and_sunset_in_the_west() {
        // 东京 2026-11-28 日出约 06:28 JST、日落约 16:28 JST（各换算成 UTC）。
        let (rise_alt, rise_az) = sun_position(35.68, 139.77, utc(2026, 11, 27, 21, 35));
        assert!(rise_alt > -6.0 && rise_alt < 2.0, "rise alt = {rise_alt}");
        assert!(rise_az > 90.0 && rise_az < 140.0, "rise az = {rise_az}");

        let (set_alt, set_az) = sun_position(35.68, 139.77, utc(2026, 11, 28, 7, 35));
        assert!(set_alt > -6.0 && set_alt < 2.0, "set alt = {set_alt}");
        assert!(set_az > 220.0 && set_az < 275.0, "set az = {set_az}");
    }

    #[test]
    fn moon_stays_inside_sphere() {
        let (alt, az) = moon_position(35.68, 139.77, utc(2026, 11, 28, 12, 0));
        assert!(alt >= -90.0 && alt <= 90.0);
        assert!((0.0..360.0).contains(&az));
    }

    #[test]
    fn tokyo_summer_solstice_sun_times_are_close_to_almanac() {
        use chrono::NaiveDate;
        // 东京 2026-06-21：日出约 04:25、日落约 19:00（JST=UTC+9）
        let date = NaiveDate::from_ymd_opt(2026, 6, 21).unwrap();
        let (rise, set) = sun_times(35.68, 139.77, date, 9 * 3600);
        let r = rise.expect("应有日出");
        let s = set.expect("应有日落");
        assert!((r - 4.42).abs() < 0.25, "rise = {r}");
        assert!((s - 19.0).abs() < 0.25, "set = {s}");
    }

    #[test]
    fn polar_day_has_no_sunrise() {
        use chrono::NaiveDate;
        // 北极圈内 2026-06-21：极昼，没有穿地平线的时刻
        let date = NaiveDate::from_ymd_opt(2026, 6, 21).unwrap();
        let (rise, set) = sun_times(78.0, 15.0, date, 3600);
        assert!(rise.is_none() || set.is_none(), "rise={rise:?} set={set:?}");
    }

    #[test]
    fn daylight_ramps_across_twilight() {
        assert_eq!(daylight_from_altitude(-10.0), 0.0);
        assert_eq!(daylight_from_altitude(20.0), 1.0);
        let mid = daylight_from_altitude(-1.0);
        assert!(mid > 0.1 && mid < 0.6, "mid = {mid}");
    }
}
