//! 设置页用的城市表（三端共用，避免壳体各写一份坐标）。
//!
//! 只说"城市 → 经纬度"这件事，气候/时区不在这里。

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct City {
    pub name: &'static str,
    pub lat: f32,
    pub lon: f32,
}

pub const CITIES: &[City] = &[
    City { name: "北京", lat: 39.90, lon: 116.41 },
    City { name: "上海", lat: 31.23, lon: 121.47 },
    City { name: "广州", lat: 23.13, lon: 113.26 },
    City { name: "深圳", lat: 22.54, lon: 114.06 },
    City { name: "成都", lat: 30.66, lon: 104.07 },
    City { name: "杭州", lat: 30.27, lon: 120.16 },
    City { name: "南京", lat: 32.06, lon: 118.80 },
    City { name: "武汉", lat: 30.59, lon: 114.30 },
    City { name: "西安", lat: 34.34, lon: 108.94 },
    City { name: "重庆", lat: 29.56, lon: 106.55 },
    City { name: "香港", lat: 22.32, lon: 114.17 },
    City { name: "台北", lat: 25.03, lon: 121.56 },
    City { name: "东京", lat: 35.68, lon: 139.77 },
    City { name: "大阪", lat: 34.69, lon: 135.50 },
    City { name: "首尔", lat: 37.57, lon: 126.98 },
    City { name: "新加坡", lat: 1.35, lon: 103.82 },
    City { name: "曼谷", lat: 13.75, lon: 100.50 },
    City { name: "孟买", lat: 19.08, lon: 72.88 },
    City { name: "迪拜", lat: 25.20, lon: 55.27 },
    City { name: "伦敦", lat: 51.51, lon: -0.13 },
    City { name: "巴黎", lat: 48.86, lon: 2.35 },
    City { name: "柏林", lat: 52.52, lon: 13.40 },
    City { name: "莫斯科", lat: 55.75, lon: 37.62 },
    City { name: "纽约", lat: 40.71, lon: -74.01 },
    City { name: "芝加哥", lat: 41.88, lon: -87.63 },
    City { name: "洛杉矶", lat: 34.05, lon: -118.24 },
    City { name: "旧金山", lat: 37.77, lon: -122.42 },
    City { name: "西雅图", lat: 47.61, lon: -122.33 },
    City { name: "温哥华", lat: 49.28, lon: -123.12 },
    City { name: "圣保罗", lat: -23.55, lon: -46.63 },
    City { name: "悉尼", lat: -33.87, lon: 151.21 },
    City { name: "墨尔本", lat: -37.81, lon: 144.96 },
    City { name: "奥克兰", lat: -36.85, lon: 174.76 },
    City { name: "檀香山", lat: 21.31, lon: -157.86 },
];

/// 离给定坐标最近的城市（设置页用来把"时区推断出来的点"映射成城市名）。
pub fn nearest(lat: f32, lon: f32) -> Option<usize> {
    let mut best: Option<(usize, f32)> = None;
    for (i, c) in CITIES.iter().enumerate() {
        // 经度差按纬度收缩，避免高纬地区把东西向的距离算大。
        let dx = (c.lon - lon) * lat.to_radians().cos();
        let dy = c.lat - lat;
        let d = dx * dx + dy * dy;
        if best.map(|(_, bd)| d < bd).unwrap_or(true) {
            best = Some((i, d));
        }
    }
    best.map(|(i, _)| i)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn table_is_sane() {
        assert!(CITIES.len() >= 20);
        for c in CITIES {
            assert!((-90.0..=90.0).contains(&c.lat), "{}", c.name);
            assert!((-180.0..=180.0).contains(&c.lon), "{}", c.name);
            assert!(!c.name.is_empty());
        }
    }

    #[test]
    fn nearest_picks_the_right_city() {
        assert_eq!(nearest(35.68, 139.77).map(|i| CITIES[i].name), Some("东京"));
        assert_eq!(nearest(31.20, 121.50).map(|i| CITIES[i].name), Some("上海"));
        assert_eq!(nearest(40.7, -74.0).map(|i| CITIES[i].name), Some("纽约"));
    }
}
