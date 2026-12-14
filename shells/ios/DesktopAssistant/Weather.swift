// 实时天气：Open-Meteo（免 key）+ 系统授权位置。
//
// 只负责取数与文案，界面（球心文字、右键菜单）在 main.swift 里更新。
// 不再使用 IP 粗定位 / 时区城市 / 手选城市：未拿到授权位置就不显示天气。
// 数据 15 分钟刷新一次；取不到时保留失败状态，界面显示“天气—”。

import CoreLocation
import Foundation

/// 真机无控制台时的轻量调试日志：仅 DA_WEATHER_DEBUG=1 时写入 Documents。
func daWeatherLog(_ message: String) {
    guard ProcessInfo.processInfo.environment["DA_WEATHER_DEBUG"] != nil else { return }
    guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
    let url = dir.appendingPathComponent("weather-debug.log")
    let line = "\(Date()) \(message)\n"
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

struct WeatherNow {
    var code: Int
    var temp: Double
    var wind: Double
    /// 风向（度，气象约定：风的来向，0=北）。
    var windDir: Double = 0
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

/// 当前定位入口该做什么：弹授权 / 去系统设置 / 直接可用。
enum LocationGate {
    case prompt
    case settings
    case ready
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

/// WMO 天气码 → SF Symbol 名称（iOS 没有彩色贴图资源，直接用系统符号）。
func weatherIconName(code: Int, windKmh: Double = 0) -> String {
    if windKmh >= 38, code <= 3 { return "wind" }
    switch code {
    case 0, 1: return "sun.max.fill"
    case 2: return "cloud.sun.fill"
    case 3, 45, 48: return "cloud.fill"
    case 51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99:
        return "cloud.rain.fill"
    case 71, 73, 75, 77, 85, 86: return "cloud.snow.fill"
    default: return "cloud.sun.fill"
    }
}

/// 蒲福风级（km/h → 0…12 级），用于云图上的风力标注。
func beaufortLevel(kmh: Double) -> Int {
    let thresholds: [Double] = [1, 6, 12, 20, 29, 39, 50, 62, 75, 89, 103, 118]
    for (index, upper) in thresholds.enumerated() where kmh < upper {
        return index
    }
    return 12
}

/// 风向（度的来向）→ 中文八方位，例如 0° = 北风。
func windDirectionText(_ degrees: Double) -> String {
    let names = ["北风", "东北风", "东风", "东南风", "南风", "西南风", "西风", "西北风"]
    let normalized = (degrees.truncatingRemainder(dividingBy: 360) + 360)
        .truncatingRemainder(dividingBy: 360)
    let index = Int(((normalized + 22.5) / 45).rounded(.down)) % names.count
    return names[index]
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

    static func useFixedCity() -> Bool {
        UserDefaults.standard.bool(forKey: useFixedCityKey)
    }

    static func fixedCity() -> String? {
        UserDefaults.standard.string(forKey: fixedCityKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private(set) var locationState: WeatherLocationState = .unauthorized
    /// 直接读系统实时授权状态，避免 EnvEngine 的缓存状态过期。
    var gate: LocationGate {
        guard CLLocationManager.locationServicesEnabled() else { return .settings }
        switch locationManager.authorizationStatus {
        case .notDetermined: return .prompt
        case .denied, .restricted: return .settings
        default: return .ready
        }
    }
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
    private var locateTimeout: DispatchWorkItem?
    private var locateFallback: DispatchWorkItem?
    private var locateRetries = 0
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
        // 授权请求/定位回调必须尽早挂上 delegate：不能依赖场景壳先完成初始化。
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        if let debug = Self.debugPlace() {
            applyPlace(debug)
            setState(.ready)
        }
    }

    func start() {
        locationManager.delegate = self
        daWeatherLog("start status=\(locationManager.authorizationStatus.rawValue) services=\(CLLocationManager.locationServicesEnabled() ? 1 : 0)")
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
            case .authorizedWhenInUse, .authorizedAlways:
                setState(.locating)
                scheduleLocateTimeout()
                locationManager.requestLocation()
            case .denied, .restricted:
                setState(.denied)
            case .notDetermined:
                // 不在启动时抢弹授权：等用户点天气卡片或设置里的「请求定位权限」再请求。
                setState(.unauthorized)
            @unknown default:
                setState(.unauthorized)
            }
        }

        // 每 15 分钟自动刷新一次天气。
        timer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh(force: false)
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    /// 用户主动点天气弹窗里的「重新定位」时调用：这时才弹系统授权框。
    func requestPreciseLocation() {
        guard Self.debugPlace() == nil else { return }
        locateRetries = 0
        daWeatherLog("request status=\(locationManager.authorizationStatus.rawValue) services=\(CLLocationManager.locationServicesEnabled() ? 1 : 0) delegate=\(locationManager.delegate == nil ? "nil" : "ok")")
        switch locationManager.authorizationStatus {
        case .notDetermined:
            setState(.locating)
            scheduleLocateTimeout()
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            setState(.locating)
            scheduleLocateTimeout()
            locationManager.requestLocation()
        case .denied, .restricted:
            setState(.denied)
            NotificationCenter.default.post(name: Self.locationStateDidChange, object: self)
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
            case .authorizedWhenInUse, .authorizedAlways:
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
        daWeatherLog(String(format: "didUpdate %.4f,%.4f acc=%.0f", coord.latitude, coord.longitude, loc.horizontalAccuracy))
        manager.stopUpdatingLocation()
        locateFallback?.cancel()
        locateTimeout?.cancel()
        locateRetries = 0

        // 先用地标坐标立即取天气，反向地理编码只负责补地名：
        // 之前把 applyPlace 放在 geocode 回调里，编码慢/失败时天气会一直“定位中”。
        let immediate = WeatherPlace(
            name: place?.name ?? "当前位置",
            lat: coord.latitude,
            lon: coord.longitude
        )
        applyPlace(immediate)
        refresh(force: true)

        CLGeocoder().reverseGeocodeLocation(loc) { [weak self] marks, error in
            guard let self else { return }
            daWeatherLog("geocode marks=\(marks?.count ?? 0) error=\(error?.localizedDescription ?? "nil")")
            guard let name = marks?.first?.locality
                ?? marks?.first?.administrativeArea
                ?? marks?.first?.name, !name.isEmpty else { return }
            DispatchQueue.main.async {
                guard let current = self.place,
                      abs(current.lat - coord.latitude) < 1e-6,
                      abs(current.lon - coord.longitude) < 1e-6 else { return }
                if current.name != name {
                    self.place = WeatherPlace(name: name, lat: current.lat, lon: current.lon)
                    self.forecastPlace = self.place
                    NotificationCenter.default.post(name: Self.forecastPlaceDidChange, object: self)
                    self.setState(self.locationState)
                }
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard Self.debugPlace() == nil else { return }
        daWeatherLog("didFail \(error.localizedDescription)")
        let code = (error as NSError).code
        // kCLErrorLocationUnknown(-1)/网络抖动：短时重试，不要立刻判死。
        if code == CLError.locationUnknown.rawValue, locateRetries < 4 {
            locateRetries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.locationState == .locating else { return }
                daWeatherLog("retry \(self.locateRetries)")
                self.locationManager.requestLocation()
            }
            return
        }
        setState(.denied)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard Self.debugPlace() == nil else { return }
        daWeatherLog("authChanged status=\(manager.authorizationStatus.rawValue)")
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            setState(.locating)
            scheduleLocateTimeout()
            manager.requestLocation()
        case .denied, .restricted:
            setState(.denied)
        case .notDetermined:
            setState(.unauthorized)
        @unknown default:
            break
        }
    }

    // MARK: 天气取数

    func refresh(force: Bool) {
        guard let requestedPlace = place else { daWeatherLog("refresh skip no-place"); return }
        if inFlight {
            pendingRefresh = true
            daWeatherLog("refresh pending inFlight")
            return
        }
        inFlight = true
        daWeatherLog("refresh start \(requestedPlace.name) \(requestedPlace.lat),\(requestedPlace.lon)")
        // 这次请求用的位置固定下来；中途地点变了就丢掉旧响应。
        let requested = requestedPlace

        var comps = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        comps.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", requested.lat)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", requested.lon)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code,wind_speed_10m,wind_direction_10m"),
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
            daWeatherLog("refresh response bytes=\(data?.count ?? 0) error=\(error?.localizedDescription ?? "nil")")
            var failure: String?
            if let error {
                failure = error.localizedDescription
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                failure = "HTTP \(http.statusCode)"
            }
            if failure == nil, let data,
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let current = root["current"] as? [String: Any] {
                daWeatherLog("parse current ok keys=\(root.keys.count)")
                let now = WeatherNow(
                    code: current["weather_code"] as? Int ?? 0,
                    temp: current["temperature_2m"] as? Double ?? 0,
                    wind: current["wind_speed_10m"] as? Double ?? 0,
                    windDir: current["wind_direction_10m"] as? Double ?? 0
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
                daWeatherLog("parse done hours=\(hours.count) change=\(change == nil ? "nil" : "yes")")
                if ProcessInfo.processInfo.environment["DA_WEATHER_DEBUG"] != nil {
                    NSLog("weather: requested=%@ %.3f,%.3f current=%@ forecast=%@ now=%d %.1f first=%@",
                          requested.name, requested.lat, requested.lon,
                          self.place?.name ?? "nil", self.forecastPlace?.name ?? "nil",
                          now.code, now.temp,
                          hours.first.map { "\($0.date)" } ?? "nil")
                }
                daWeatherLog("dispatch main")
                DispatchQueue.main.async {
                    daWeatherLog("main refresh apply")
                    // 请求期间地点变了：旧响应作废。
                    guard let current = self.place, Self.sameCoord(current, requested) else {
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
                    daWeatherLog("refresh ok \(requested.name) \(now.temp)° code=\(now.code)")
                    self.setState(.ready)
                    self.flushPendingRefresh()
                }
            } else {
                DispatchQueue.main.async {
                    self.inFlight = false
                    guard let current = self.place, Self.sameCoord(current, requested) else {
                        self.flushPendingRefresh()
                        return
                    }
                    self.lastError = failure ?? "数据解析失败"
                    daWeatherLog("refresh fail \(self.lastError ?? "")")
                    // 位置已授权，只是天气接口失败：退出“查询中”，由 failed 状态显示天气—。
                    self.setState(.ready)
                    self.flushPendingRefresh()
                }
            }
        }.resume()
    }

    // MARK: 状态

    private static func samePlace(_ a: WeatherPlace, _ b: WeatherPlace) -> Bool {
        a.name == b.name && sameCoord(a, b)
    }

    /// 请求有效性只认坐标：反向地理编码补地名时不能让已返回的天气作废。
    private static func sameCoord(_ a: WeatherPlace, _ b: WeatherPlace) -> Bool {
        abs(a.lat - b.lat) < 1e-6 && abs(a.lon - b.lon) < 1e-6
    }

    /// 地点变化时，天气预报请求位置与云图中心同步切换。
    private func applyPlace(_ newPlace: WeatherPlace) {
        if let current = place, Self.samePlace(current, newPlace) { return }
        place = newPlace
        forecastPlace = newPlace
        NotificationCenter.default.post(name: Self.forecastPlaceDidChange, object: self)
    }

    private func scheduleLocateTimeout() {
        locateTimeout?.cancel()
        locateFallback?.cancel()

        // 8 秒还没有单次定位结果：切到持续定位再催一次（室内/冷启动常见）。
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, self.locationState == .locating else { return }
            daWeatherLog("fallback startUpdating")
            self.locationManager.startUpdatingLocation()
        }
        locateFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: fallback)

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.locationState == .locating else { return }
            self.locationManager.stopUpdatingLocation()
            daWeatherLog("timeout place=\(self.place?.name ?? "nil") now=\(self.now == nil ? "nil" : "ok")")
            // 已经拿到坐标/天气就保持可用，不能因一次超时把内容清掉。
            if self.place != nil {
                // 坐标已拿到，天气接口可能只是慢；保持可用并等请求自己结束。
                self.setState(.ready)
            } else {
                self.lastError = "定位超时，请确认系统定位服务已开启"
                self.setState(.denied)
            }
        }
        locateTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    private func setState(_ state: WeatherLocationState) {
        let changed = locationState != state
        daWeatherLog("state=\(state) place=\(place?.name ?? "nil") changed=\(changed)")
        locationState = state
        if state == .ready || state == .denied || state == .unauthorized {
            locateTimeout?.cancel()
        }
        if changed, state == .denied || state == .unauthorized {
            clearWeatherData()
        }
        if changed || state == .denied || state == .unauthorized {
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
