// 实时天气：Open-Meteo（免 key）+ 系统授权位置。
//
// 只负责取数与文案，界面（球心文字、右键菜单）在 main.swift 里更新。
// 不再使用 IP 粗定位 / 时区城市 / 手选城市：未拿到授权位置就不显示天气。
// 数据 15 分钟刷新一次；取不到时保留失败状态，界面显示“天气—”。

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

enum WeatherLocationState {
    /// 未请求过授权：不显示天气。
    case unauthorized
    /// 授权弹窗中或正在取系统位置：显示“查询中”。
    case locating
    /// 已拿到授权位置，天气按该位置展示。
    case ready
    /// 授权被拒 / 受限 / 无法取得位置：不显示天气。
    case denied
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

struct WeatherPlace {
    var name: String
    var lat: Double
    var lon: Double
}

final class WeatherService: NSObject, CLLocationManagerDelegate {
    static let shared = WeatherService()

    /// 固定城市（引导页设置）：开启且城市非空时，天气按固定城市取数，不依赖定位授权。
    static let useFixedCityKey = "daUseFixedCity"
    static let fixedCityKey = "daFixedCity"

    /// 上次用过的位置。TCC 授权按二进制签名记账，每次重新签名（本地构建）都会
    /// 被当成一个新 App，授权就回到「未决定」；把位置存下来，重装/重签之后也能
    /// 先把天气显示出来，而不是每次都逼用户再点一次「允许定位」。
    private static let lastLatKey = "daLastPlaceLat"
    private static let lastLonKey = "daLastPlaceLon"
    private static let lastNameKey = "daLastPlaceName"
    private static let lastAtKey = "daLastPlaceAt"

    static func useFixedCity() -> Bool {
        UserDefaults.standard.bool(forKey: useFixedCityKey)
    }

    static func fixedCity() -> String? {
        UserDefaults.standard.string(forKey: fixedCityKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private(set) var locationState: WeatherLocationState = .unauthorized
    private(set) var place: WeatherPlace?
    /// 天气预报实际取数使用的位置；云图跟着它走。
    private(set) var forecastPlace: WeatherPlace?
    static let forecastPlaceDidChange = Notification.Name("daWeatherForecastPlaceDidChange")
    static let locationStateDidChange = Notification.Name("daWeatherLocationStateDidChange")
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

    /// 仅供本地调试：DA_WEATHER_LAT/LON 注入坐标，不受授权流程影响。
    private static func debugPlace() -> WeatherPlace? {
        let env = ProcessInfo.processInfo.environment
        guard let lat = env["DA_WEATHER_LAT"].flatMap(Double.init),
              let lon = env["DA_WEATHER_LON"].flatMap(Double.init) else { return nil }
        return WeatherPlace(name: env["DA_WEATHER_CITY"] ?? "本地", lat: lat, lon: lon)
    }

    func canRequestLocationAuthorization() -> Bool {
        CLLocationManager.authorizationStatus() == .notDetermined
    }

    override init() {
        super.init()
        if let debug = Self.debugPlace() {
            applyPlace(debug)
            setState(.ready)
        }
    }

    func start() {
        locationManager.delegate = self
        // 城市天气不需要百米级，但 5km 云图要：同一份授权链路，精度提到百米级。
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters

        // 调试注入坐标时不碰系统定位，避免授权弹窗干扰本地验证。
        if Self.debugPlace() != nil {
            refresh(force: true)
        } else if Self.useFixedCity(), let city = Self.fixedCity(), !city.isEmpty {
            // 引导页里设了固定城市：按城市名取数，不弹定位授权框。
            resolveFixedCity(city)
        } else {
            switch CLLocationManager.authorizationStatus() {
            case .authorized, .authorizedAlways:
                // 先用缓存立刻出天气，再静默取一次新位置修正。
                if let cached = Self.cachedPlace() {
                    applyPlace(cached)
                    setState(.ready)
                    refresh(force: false)
                }
                setState(.locating)
                locationManager.requestLocation()
            case .denied, .restricted:
                // 授权被拒或已被系统重置：有缓存就按缓存显示，别让天气直接空着。
                if let cached = Self.cachedPlace() {
                    applyPlace(cached)
                    setState(.ready)
                    refresh(force: false)
                } else {
                    setState(.denied)
                }
            case .notDetermined:
                // 启动不弹授权框；有缓存就先用缓存，等用户真正点「重新定位」再请求。
                if let cached = Self.cachedPlace() {
                    applyPlace(cached)
                    setState(.ready)
                    refresh(force: false)
                } else {
                    setState(.unauthorized)
                }
            @unknown default:
                setState(.unauthorized)
            }
        }

        // 每 15 分钟自动刷新一次天气。
        timer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh(force: false)
        }
        if let timer {
            timer.tolerance = 60
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    /// 用户主动点天气弹窗里的「重新定位」时调用：这时才弹系统授权框。
    func requestPreciseLocation() {
        guard Self.debugPlace() == nil else { return }
        switch CLLocationManager.authorizationStatus() {
        case .notDetermined:
            setState(.locating)
            locationManager.requestWhenInUseAuthorization()
        case .authorized, .authorizedAlways:
            setState(.locating)
            locationManager.requestLocation()
        case .denied, .restricted:
            setState(.denied)
        @unknown default:
            break
        }
    }

    // MARK: - 固定城市

    /// 引导页改设置后调用：开启且有城市则按城市取数；关闭则回到系统定位模式。
    func applyFixedCity() {
        guard Self.debugPlace() == nil else { return }
        if Self.useFixedCity(), let city = Self.fixedCity(), !city.isEmpty {
            resolveFixedCity(city)
        } else {
            switch CLLocationManager.authorizationStatus() {
            case .authorized, .authorizedAlways:
                setState(.locating)
                locationManager.requestLocation()
            case .denied, .restricted:
                setState(.denied)
            case .notDetermined:
                setState(.unauthorized)
            @unknown default:
                break
            }
        }
    }

    /// Open-Meteo geocoding：城市名 → 经纬度，然后按该位置取数。
    func resolveFixedCity(_ name: String) {
        var comps = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        comps.queryItems = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "language", value: "zh"),
            URLQueryItem(name: "format", value: "json"),
        ]
        guard let url = comps.url else { return }
        setState(.locating)
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self else { return }
            guard let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = root["results"] as? [[String: Any]],
                  let first = results.first
            else {
                DispatchQueue.main.async {
                    // 解析失败：退回「未授权」态，界面显示天气—。
                    self.setState(.denied)
                }
                return
            }
            let lat = first["latitude"] as? Double ?? 0
            let lon = first["longitude"] as? Double ?? 0
            let resolved = first["name"] as? String ?? name
            DispatchQueue.main.async {
                self.applyPlace(WeatherPlace(name: resolved, lat: lat, lon: lon))
                self.refresh(force: true)
            }
        }.resume()
    }

    /// 自动刷新周期（15 分钟）。
    static let refreshInterval: TimeInterval = 15 * 60

    /// 菜单打开时如果数据超过一个刷新周期就顺手刷一次。
    func refreshIfStale() {
        guard place != nil else { return }
        if let last = lastSuccess, Date().timeIntervalSince(last) < Self.refreshInterval { return }
        refresh(force: false)
    }

    // MARK: 定位

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard Self.debugPlace() == nil, let loc = locations.last else { return }
        let coord = loc.coordinate
        CLGeocoder().reverseGeocodeLocation(loc) { [weak self] marks, _ in
            guard let self else { return }
            let name = marks?.first?.locality
                ?? marks?.first?.administrativeArea
                ?? "本地"
            DispatchQueue.main.async {
                self.applyPlace(WeatherPlace(name: name, lat: coord.latitude, lon: coord.longitude))
                self.refresh(force: true)
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard Self.debugPlace() == nil else { return }
        // 已经有位置（缓存或上一次定位）就继续用，不要因为一次取位置失败把天气清空。
        if place != nil {
            NSLog("weather: 取位置失败，沿用上次位置（%@）", error.localizedDescription)
            return
        }
        // 授权已给但拿不到位置：按“不可用”处理，不退回任何非授权位置。
        setState(.denied)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard Self.debugPlace() == nil else { return }
        switch manager.authorizationStatus {
        case .authorized, .authorizedAlways:
            setState(.locating)
            manager.requestLocation()
        case .denied, .restricted:
            setState(.denied)
        case .notDetermined:
            // 设 delegate 时系统会立刻回调一次 .notDetermined；此时若已经用缓存
            // 把天气顶起来了，就不要退回「未授权」把数据清掉。
            if Self.cachedPlace() != nil, place != nil { break }
            setState(.unauthorized)
        @unknown default:
            break
        }
    }

    // MARK: 天气取数

    func refresh(force: Bool) {
        guard let requestedPlace = place else { return }
        if inFlight {
            pendingRefresh = true
            return
        }
        inFlight = true
        // 这次请求用的位置固定下来；中途地点变了就丢掉旧响应。
        let requested = requestedPlace

        var comps = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        comps.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", requested.lat)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", requested.lon)),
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
                    NSLog("weather: requested=%@ %.3f,%.3f current=%@ forecast=%@ now=%d %.1f first=%@",
                          requested.name, requested.lat, requested.lon,
                          self.place?.name ?? "nil", self.forecastPlace?.name ?? "nil",
                          now.code, now.temp,
                          hours.first.map { "\($0.date)" } ?? "nil")
                }
                DispatchQueue.main.async {
                    // 请求期间地点变了：旧响应作废。
                    guard let current = self.place, Self.samePlace(current, requested) else {
                        self.inFlight = false
                        self.flushPendingRefresh()
                        return
                    }
                    if self.forecastPlace == nil || !Self.samePlace(self.forecastPlace!, requested) {
                        self.forecastPlace = requested
                        NotificationCenter.default.post(name: Self.forecastPlaceDidChange, object: self)
                    }
                    self.now = now
                    self.hourly = Array(hours.prefix(18))
                    self.nextChange = change
                    self.lastSuccess = Date()
                    self.displayTimeZone = tz
                    self.lastError = nil
                    self.inFlight = false
                    self.setState(.ready)
                    self.flushPendingRefresh()
                }
            } else {
                DispatchQueue.main.async {
                    self.inFlight = false
                    guard let current = self.place, Self.samePlace(current, requested) else {
                        self.flushPendingRefresh()
                        return
                    }
                    self.lastError = failure ?? "数据解析失败"
                    // 位置已授权，只是天气接口失败：退出“查询中”，由 failed 状态显示天气—。
                    self.setState(.ready)
                    self.flushPendingRefresh()
                }
            }
        }.resume()
    }

    // MARK: 状态

    private static func samePlace(_ a: WeatherPlace, _ b: WeatherPlace) -> Bool {
        a.name == b.name
            && abs(a.lat - b.lat) < 1e-6
            && abs(a.lon - b.lon) < 1e-6
    }

    /// 地点变化时，天气预报请求位置与云图中心同步切换。
    /// 缓存里上次的位置；没有就返回 nil。
    static func cachedPlace() -> WeatherPlace? {
        let d = UserDefaults.standard
        guard d.object(forKey: lastLatKey) != nil, d.object(forKey: lastLonKey) != nil else { return nil }
        let lat = d.double(forKey: lastLatKey)
        let lon = d.double(forKey: lastLonKey)
        guard (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        let name = d.string(forKey: lastNameKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return WeatherPlace(name: (name?.isEmpty == false ? name! : "上次的位置"), lat: lat, lon: lon)
    }

    private static func savePlace(_ p: WeatherPlace) {
        let d = UserDefaults.standard
        d.set(p.lat, forKey: lastLatKey)
        d.set(p.lon, forKey: lastLonKey)
        d.set(p.name, forKey: lastNameKey)
        d.set(Date().timeIntervalSince1970, forKey: lastAtKey)
    }

    private func applyPlace(_ newPlace: WeatherPlace) {
        Self.savePlace(newPlace)
        if let current = place, Self.samePlace(current, newPlace) { return }
        place = newPlace
        forecastPlace = newPlace
        NotificationCenter.default.post(name: Self.forecastPlaceDidChange, object: self)
    }

    private func setState(_ state: WeatherLocationState) {
        let changed = locationState != state
        locationState = state
        if changed, state == .denied || state == .unauthorized {
            clearWeatherData()
        }
        if changed {
            NotificationCenter.default.post(name: Self.locationStateDidChange, object: self)
        }
        if ProcessInfo.processInfo.environment["DA_WEATHER_DEBUG"] != nil {
            NSLog("weather: state=%@ place=%@", "\(state)", place?.name ?? "nil")
        }
        onChange?()
    }

    private func clearWeatherData() {
        let hadPlace = place != nil || forecastPlace != nil
        now = nil
        hourly = []
        nextChange = nil
        lastSuccess = nil
        lastError = nil
        place = nil
        forecastPlace = nil
        inFlight = false
        pendingRefresh = false
        if hadPlace {
            NotificationCenter.default.post(name: Self.forecastPlaceDidChange, object: self)
        }
    }

    /// 取数期间地点又变了（定位回来了）：这次结束后立刻按新地点再取一次。
    private func flushPendingRefresh() {
        guard pendingRefresh else { return }
        pendingRefresh = false
        refresh(force: true)
    }
}
