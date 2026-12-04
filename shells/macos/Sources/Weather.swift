// 实时天气：Open-Meteo（免 key）+ 按系统时区挑城市坐标。
//
// 只负责取数与文案，界面（球心文字、右键菜单）在 main.swift 里更新。
// 数据 10 分钟刷新一次；取不到时保留上一次结果，界面显示"天气暂不可用"。

import CoreLocation
import Foundation

struct WeatherNow {
    var code: Int
    var temp: Double
    var wind: Double
}

struct WeatherHour {
    var date: Date
    var code: Int
    var temp: Double
    var wind: Double
}

/// 下一次天气变动：距离现在的分钟数 + 变动后的天气码。
struct WeatherChange {
    var minutes: Int
    var code: Int
}

/// WMO 天气码 → 中文（只取"晴 / 多云 / 阴 / 雨 / 雪 / 风"，雾归到阴）。
func weatherConditionText(code: Int, windKmh: Double = 0) -> String {
    if windKmh >= 38, code <= 3 { return "风" }
    switch code {
    case 0, 1: return "晴"
    case 2: return "多云"
    case 3: return "阴"
    case 45, 48: return "阴"
    case 51, 53, 55, 56, 57: return "雨"
    case 61, 63, 65, 66, 67: return "雨"
    case 71, 73, 75, 77: return "雪"
    case 80, 81, 82: return "雨"
    case 85, 86: return "雪"
    case 95, 96, 99: return "雨"
    default: return "多云"
    }
}

/// WMO 天气码 → 彩色贴图图标（Resources/weather/*.png，菜单预报用）。
func weatherIconName(code: Int, windKmh: Double = 0) -> String {
    if windKmh >= 38, code <= 3 { return "wind" }
    switch code {
    case 0, 1: return "sun"
    case 2: return "partly"
    case 3, 45, 48: return "cloud"
    case 51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99:
        return "rain"
    case 71, 73, 75, 77, 85, 86: return "snow"
    default: return "partly"
    }
}

/// 系统时区 → 常用城市坐标；都不匹配就用东京。
struct WeatherPlace {
    var name: String
    var lat: Double
    var lon: Double
}

private let knownPlaces: [String: (String, Double, Double)] = [
    "Asia/Tokyo": ("东京", 35.68, 139.77),
    "Asia/Shanghai": ("上海", 31.23, 121.47),
    "Asia/Chongqing": ("重庆", 29.56, 106.55),
    "Asia/Hong_Kong": ("香港", 22.32, 114.17),
    "Asia/Taipei": ("台北", 25.03, 121.56),
    "Asia/Seoul": ("首尔", 37.57, 126.98),
    "Asia/Singapore": ("新加坡", 1.35, 103.82),
    "Asia/Bangkok": ("曼谷", 13.75, 100.50),
    "Asia/Dubai": ("迪拜", 25.20, 55.27),
    "Asia/Kolkata": ("孟买", 19.08, 72.88),
    "Europe/London": ("伦敦", 51.51, -0.13),
    "Europe/Paris": ("巴黎", 48.86, 2.35),
    "Europe/Berlin": ("柏林", 52.52, 13.40),
    "Europe/Moscow": ("莫斯科", 55.75, 37.62),
    "America/New_York": ("纽约", 40.71, -74.01),
    "America/Chicago": ("芝加哥", 41.88, -87.63),
    "America/Los_Angeles": ("洛杉矶", 34.05, -118.24),
]

func currentWeatherPlace() -> WeatherPlace {
    let env = ProcessInfo.processInfo.environment
    if let lat = env["DA_WEATHER_LAT"].flatMap(Double.init),
       let lon = env["DA_WEATHER_LON"].flatMap(Double.init) {
        return WeatherPlace(name: env["DA_WEATHER_CITY"] ?? "本地", lat: lat, lon: lon)
    }
    if let manual = UserDefaults.standard.object(forKey: "daWeatherManual") as? [String: Any],
       let lat = manual["lat"] as? Double, let lon = manual["lon"] as? Double {
        return WeatherPlace(name: manual["name"] as? String ?? "本地", lat: lat, lon: lon)
    }

    // 默认就是“所在地”：启动瞬间先按系统时区兜底，随后系统定位 / IP 定位会覆盖成真实位置。
    // 不把上次保存的坐标排在这里，否则换了城市还会一直显示旧城市。
    if let hit = knownPlaces[TimeZone.current.identifier] {
        return WeatherPlace(name: hit.0, lat: hit.1, lon: hit.2)
    }
    if let saved = UserDefaults.standard.object(forKey: "daWeatherPlace") as? [String: Any],
       let lat = saved["lat"] as? Double, let lon = saved["lon"] as? Double {
        return WeatherPlace(name: saved["name"] as? String ?? "本地", lat: lat, lon: lon)
    }
    return WeatherPlace(name: "东京", lat: 35.68, lon: 139.77)
}

final class WeatherService: NSObject, CLLocationManagerDelegate {
    static let shared = WeatherService()

    private(set) var place = currentWeatherPlace()
    private(set) var now: WeatherNow?
    private(set) var hourly: [WeatherHour] = []
    /// 下一次天气变动（15 分钟粒度）；nil 表示未来无变动。
    private(set) var nextChange: WeatherChange?
    private(set) var lastSuccess: Date?
    private(set) var lastError: String?
    /// 天气数据所在时区（API 返回的 utc_offset），用于显示整点时间。
    private(set) var displayTimeZone = TimeZone.current

    /// 数据变化（成功或失败）时回调，主线程。
    var onChange: (() -> Void)?

    private var timer: Timer?
    private var inFlight = false
    private var pendingRefresh = false
    private let locationManager = CLLocationManager()
    private var ipDetectInFlight = false
    /// 已经拿到过系统定位（比 IP 粗定位准），之后不再让 IP 结果覆盖它。
    private var hasLocationFix = false
    /// 用户在菜单里手选的城市；设了就不再让系统定位改它。
    var manualPlace: WeatherPlace? {
        didSet {
            if let manualPlace {
                place = manualPlace
                UserDefaults.standard.set(
                    ["name": manualPlace.name, "lat": manualPlace.lat, "lon": manualPlace.lon],
                    forKey: "daWeatherManual"
                )
                refresh(force: true)
            } else {
                // 切回「自动」：立即回到所在地的兜底坐标，随后定位会校正。
                place = currentWeatherPlace()
                refresh(force: true)
                // 这是用户主动选「自动（系统定位）」，这时才要系统定位权限（一次而已）。
                requestPreciseLocation()
                detectPlace()
            }
        }
    }

    override init() {
        super.init()
        // 上次手选的城市继续生效，但默认（没手选）一律跟随所在地。
        if let manual = UserDefaults.standard.object(forKey: "daWeatherManual") as? [String: Any],
           let lat = manual["lat"] as? Double, let lon = manual["lon"] as? Double {
            let saved = WeatherPlace(name: manual["name"] as? String ?? "本地", lat: lat, lon: lon)
            manualPlace = saved
            place = saved
        }
    }

    func start() {
        // 所在地是第一优先：系统定位和 IP 粗定位同时开跑，谁先到先用谁；
        // 时区城市只在两者都拿不到时兜底。
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        // 启动时**不主动要定位权限**：以前这里在 notDetermined 下直接
        // requestWhenInUseAuthorization()，每次启动都会弹一次授权框（ad-hoc 重签后
        // 系统还经常不记住上一次的允许）。现在默认走免权限的 IP 粗定位，
        // 只有用户在「天气城市… → 自动（系统定位）」里明确选过一次才去要权限。
        switch CLLocationManager.authorizationStatus() {
        case .authorized, .authorizedAlways:
            locationManager.requestLocation()
        default:
            break
        }
        if manualPlace == nil { detectPlace() }
        refresh(force: true)
        // 每 15 分钟自动刷新一次天气。
        timer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh(force: false)
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    /// 用户主动选择「自动（系统定位）」时调用：这时才弹系统授权框。
    func requestPreciseLocation() {
        switch CLLocationManager.authorizationStatus() {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorized, .authorizedAlways:
            locationManager.requestLocation()
        default:
            break // 已拒绝：不再打扰，继续用 IP 粗定位
        }
    }

    /// 自动刷新周期（15 分钟）。
    static let refreshInterval: TimeInterval = 15 * 60

    /// 菜单打开时如果数据超过一个刷新周期就顺手刷一次。
    func refreshIfStale() {
        if let last = lastSuccess, Date().timeIntervalSince(last) < Self.refreshInterval { return }
        refresh(force: false)
    }

    // MARK: 定位

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manualPlace == nil, let loc = locations.last else { return }
        let coord = loc.coordinate
        CLGeocoder().reverseGeocodeLocation(loc) { [weak self] marks, _ in
            guard let self else { return }
            let name = marks?.first?.locality
                ?? marks?.first?.administrativeArea
                ?? "本地"
            DispatchQueue.main.async {
                self.hasLocationFix = true
                self.place = WeatherPlace(name: name, lat: coord.latitude, lon: coord.longitude)
                UserDefaults.standard.set(
                    ["name": self.place.name, "lat": self.place.lat, "lon": self.place.lon],
                    forKey: "daWeatherPlace"
                )
                self.refresh(force: true)
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 被拒或超时：退回 IP 定位。
        guard !hasLocationFix else { return }
        detectPlace()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorized, .authorizedAlways:
            manager.requestLocation()
        case .denied, .restricted:
            if !hasLocationFix { detectPlace() }
        default:
            break
        }
    }

    /// 用 IP 粗定位（免权限）：成功就覆盖时区猜测，失败继续用时区城市。
    private func detectPlace() {
        guard manualPlace == nil, !hasLocationFix, !ipDetectInFlight else { return }
        guard let url = URL(string: "https://ipapi.co/json/") else { return }
        ipDetectInFlight = true
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self else { return }
            let root = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let lat = root?["latitude"] as? Double
            let lon = root?["longitude"] as? Double
            let name = (root?["city"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (root?["region"] as? String)
                ?? "本地"
            DispatchQueue.main.async {
                self.ipDetectInFlight = false
                guard let lat, let lon,
                      self.manualPlace == nil, !self.hasLocationFix else { return }
                let place = WeatherPlace(name: name, lat: lat, lon: lon)
                self.place = place
                UserDefaults.standard.set(
                    ["name": place.name, "lat": place.lat, "lon": place.lon],
                    forKey: "daWeatherPlace"
                )
                self.refresh(force: true)
            }
        }.resume()
    }

    func refresh(force: Bool) {
        if inFlight {
            pendingRefresh = true
            return
        }
        inFlight = true

        var comps = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        comps.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", place.lat)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", place.lon)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code,wind_speed_10m"),
            URLQueryItem(name: "hourly", value: "temperature_2m,weather_code,wind_speed_10m"),
            URLQueryItem(name: "minutely_15", value: "weather_code"),
            URLQueryItem(name: "forecast_days", value: "2"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "wind_speed_unit", value: "kmh"),
        ]
        var request = URLRequest(url: comps.url!)
        request.timeoutInterval = 12
        request.setValue("DesktopAssistant/1.0", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            var failure: String?
            if let error {
                failure = error.localizedDescription
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                failure = "HTTP \(http.statusCode)"
            }
            if failure == nil, let data,
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let current = root["current"] as? [String: Any] {
                let now = WeatherNow(
                    code: current["weather_code"] as? Int ?? 0,
                    temp: current["temperature_2m"] as? Double ?? 0,
                    wind: current["wind_speed_10m"] as? Double ?? 0
                )
                let utcOffset = root["utc_offset_seconds"] as? Int ?? 0
                let tz = TimeZone(secondsFromGMT: utcOffset) ?? TimeZone.current
                var hours: [WeatherHour] = []
                if let hourly = root["hourly"] as? [String: Any],
                   let times = hourly["time"] as? [String],
                   let codes = hourly["weather_code"] as? [Int],
                   let temps = hourly["temperature_2m"] as? [Double] {
                    let winds = hourly["wind_speed_10m"] as? [Double] ?? []
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
                    formatter.timeZone = tz
                    let nowDate = Date()
                    for i in 0..<min(times.count, codes.count, temps.count) {
                        guard let date = formatter.date(from: times[i]) else { continue }
                        // 只取还没开始的整点，第一条就是"下一个小时"。
                        if date <= nowDate { continue }
                        hours.append(WeatherHour(
                            date: date,
                            code: codes[i],
                            temp: temps[i],
                            wind: i < winds.count ? winds[i] : 0
                        ))
                    }
                }
                // 下一次天气变动：从当前时刻起，找第一个「文案」与现在不同的 15 分钟点。
                var change: WeatherChange?
                if let minutely = root["minutely_15"] as? [String: Any],
                   let times = minutely["time"] as? [String],
                   let codes = minutely["weather_code"] as? [Int] {
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
                    formatter.timeZone = tz
                    let nowDate = Date()
                    let nowText = weatherConditionText(code: now.code, windKmh: now.wind)
                    for i in 0..<min(times.count, codes.count) {
                        guard let date = formatter.date(from: times[i]), date > nowDate else { continue }
                        let text = weatherConditionText(code: codes[i])
                        guard text != nowText else { continue }
                        change = WeatherChange(
                            minutes: max(1, Int((date.timeIntervalSince(nowDate) / 60.0).rounded())),
                            code: codes[i]
                        )
                        break
                    }
                }
                if ProcessInfo.processInfo.environment["DA_WEATHER_DEBUG"] != nil {
                    NSLog("weather: %@ %.3f,%.3f now=%d %.1f first=%@", self.place.name,
                          self.place.lat, self.place.lon, now.code, now.temp,
                          hours.first.map { "\($0.date)" } ?? "nil")
                }
                DispatchQueue.main.async {
                    self.now = now
                    self.hourly = Array(hours.prefix(12))
                    self.nextChange = change
                    self.lastSuccess = Date()
                    self.displayTimeZone = tz
                    self.lastError = nil
                    self.inFlight = false
                    self.onChange?()
                    self.flushPendingRefresh()
                }
            } else {
                DispatchQueue.main.async {
                    self.inFlight = false
                    self.lastError = failure ?? "数据解析失败"
                    self.onChange?()
                    self.flushPendingRefresh()
                }
            }
        }.resume()
    }

    /// 取数期间地点又变了（定位回来了）：这次结束后立刻按新地点再取一次。
    private func flushPendingRefresh() {
        guard pendingRefresh else { return }
        pendingRefresh = false
        refresh(force: true)
    }
}
