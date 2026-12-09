// 5km 气象云图：MapKit `.hybrid` 底图 + RainViewer 多帧雷达回波；云层图为可选 FY-4B POC。
//
// v0 地图固定居中、不可平移缩放，因此雷达图用一层 NSView 按中心对齐绘制，
// 不走 MKTileOverlay 的 x/y 网格换算，也不依赖 MKMapRect → 屏幕点的缩放口径。
// 动态版按时间轴播放多帧；没有 nowcast 时，用 Open-Meteo 的风向/风速补几帧外推，
// 界面会明确标注「实况 / 雷达预报 / 风向外推」，不做确定性降雨结论。

import AppKit
import Foundation
import MapKit

private func daMapDebug(_ text: String) {
    guard ProcessInfo.processInfo.environment["DA_MAP_DEBUG"] != nil else { return }
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

// MARK: - 雷达时次

private struct RainViewerTimeline: Decodable {
    let host: String
    let radar: RainViewerRadar
}

private struct RainViewerRadar: Decodable {
    let past: [RainViewerFrame]
    let nowcast: [RainViewerFrame]?
}

private struct RainViewerFrame: Decodable {
    let time: TimeInterval
    let path: String
}

enum RadarFrameKind: String {
    case past
    case nowcast
    case extrapolated

    var label: String {
        switch self {
        case .past: return "实况回波"
        case .nowcast: return "雷达预报"
        case .extrapolated: return "风向外推"
        }
    }
}

struct RadarFrame {
    let host: String
    let path: String
    let time: Date
    let kind: RadarFrameKind

    /// 按中心坐标取图；z7 / 512px，覆盖约 240km，约 468m/px（lat≈40）。
    func imageURL(lat: Double, lon: Double) -> URL {
        URL(string: "\(host)\(path)/512/7/\(lat)/\(lon)/2/1_1.png")!
    }

    var cacheKey: String { path.replacingOccurrences(of: "/", with: "_") }
}

enum RadarMapError: LocalizedError {
    case badResponse
    case noFrames

    var errorDescription: String? {
        switch self {
        case .badResponse: return "雷达时次获取失败"
        case .noFrames: return "雷达暂无可用时次"
        }
    }
}

final class RadarMapService {
    static let shared = RadarMapService()

    private var lastFrames: [RadarFrame] = []
    private var inFlight = false
    private var completions: [(Result<[RadarFrame], Error>) -> Void] = []

    func loadTimeline(completion: @escaping (Result<[RadarFrame], Error>) -> Void) {
        completions.append(completion)
        guard !inFlight else { return }
        inFlight = true
        daMapDebug("da-radar: timeline load start")
        let request = URLRequest(
            url: URL(string: "https://api.rainviewer.com/public/weather-maps.json")!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 10
        )
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let result: Result<[RadarFrame], Error> = {
                guard let data,
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let timeline = try? JSONDecoder().decode(RainViewerTimeline.self, from: data) else {
                    return .failure(error ?? RadarMapError.badResponse)
                }
                let frames = Self.frames(from: timeline)
                return frames.isEmpty ? .failure(RadarMapError.noFrames) : .success(frames)
            }()
            DispatchQueue.main.async {
                self.inFlight = false
                if case .success(let frames) = result { self.lastFrames = frames }
                let pending = self.completions
                self.completions.removeAll()
                if case .failure = result, !self.lastFrames.isEmpty {
                    pending.forEach { $0(.success(self.lastFrames)) }
                } else {
                    pending.forEach { $0(result) }
                }
            }
        }.resume()
    }

    /// 最近 5 帧实况（约 40 分钟）+ 可用的雷达外推帧。
    private static func frames(from timeline: RainViewerTimeline) -> [RadarFrame] {
        let makeFrames: ([RainViewerFrame], RadarFrameKind) -> [RadarFrame] = { source, kind in
            source.map {
                RadarFrame(
                    host: timeline.host,
                    path: $0.path,
                    time: Date(timeIntervalSince1970: $0.time),
                    kind: kind
                )
            }
        }
        let past = Array(timeline.radar.past.suffix(5))
        let nowcast = Array((timeline.radar.nowcast ?? []).prefix(6))
        return (makeFrames(past, .past) + makeFrames(nowcast, .nowcast))
            .sorted { $0.time < $1.time }
    }
}

// MARK: - FY-4B 云层图（POC）

/// 同一时次的 10.8μm 红外增强图 + GCLR 真彩色细节图。
private struct FY4BFrame {
    let time: Date
    let irURL: URL
    let detailURL: URL
}

enum CloudFrameKind: String {
    case observed
    case extrapolated

    var label: String {
        switch self {
        case .observed: return "实况云图"
        case .extrapolated: return "云系外推"
        }
    }
}

struct CloudSourceFrame {
    let time: Date
    let kind: CloudFrameKind
    let irImage: NSImage
    let detailImage: NSImage?
    /// 未来帧相对地图中心的平移；x 向东、y 向北，单位米。
    var shiftMeters: CGVector = CGVector(dx: 0, dy: 0)
}

private enum FY4BError: LocalizedError {
    case badResponse
    case noFrames

    var errorDescription: String? {
        switch self {
        case .badResponse: return "FY-4B 云图清单获取失败"
        case .noFrames: return "FY-4B 暂无可用云图"
        }
    }
}

/// 用户主动开启后才拉数据；不随 App 打包任何云图。
private final class FY4BCloudService {
    static let shared = FY4BCloudService()

    private let detailListURL = URL(string: "https://img.nsmc.org.cn/CLOUDIMAGE/FY4B/AGRI/GCLR/SEC/xml/FY4B-china-72h.xml")!
    private let irListURL = URL(string: "https://img.nsmc.org.cn/PORTAL/NSMC/XML/FY4B/FY4B_AGRI_IMG_REGI_COL_LBT_C13.xml")!

    func loadLatest(completion: @escaping (Result<FY4BFrame, Error>) -> Void) {
        fetchXML(detailListURL) { detailResult in
            let result: Result<FY4BFrame, Error>
            switch detailResult {
            case .failure(let error):
                result = .failure(error)
            case .success(let detailXML):
                guard let detail = Self.latestFrame(in: detailXML) else {
                    result = .failure(FY4BError.noFrames)
                    self.finish(result, completion: completion)
                    return
                }
                self.fetchXML(self.irListURL) { irResult in
                    let result: Result<FY4BFrame, Error>
                    switch irResult {
                    case .failure(let error):
                        result = .failure(error)
                    case .success(let irXML):
                        let frames = Self.frames(in: irXML)
                        let ir = frames.first { abs($0.time.timeIntervalSince(detail.time)) <= 60 }
                            ?? frames.first
                        if let ir {
                            result = .success(FY4BFrame(
                                time: detail.time,
                                irURL: ir.irURL,
                                detailURL: detail.irURL
                            ))
                        } else {
                            result = .failure(FY4BError.noFrames)
                        }
                    }
                    self.finish(result, completion: completion)
                }
                return
            }
            self.finish(result, completion: completion)
        }
    }

    /// 取最近若干帧真实观测，红外与 GCLR 按 UTC 时次严格对齐。
    func loadTimeline(completion: @escaping (Result<[FY4BFrame], Error>) -> Void) {
        fetchXML(detailListURL) { detailResult in
            switch detailResult {
            case .failure(let error):
                self.finishTimeline(.failure(error), completion: completion)
            case .success(let detailXML):
                self.fetchXML(self.irListURL) { irResult in
                    let result: Result<[FY4BFrame], Error> = {
                        switch irResult {
                        case .failure(let error):
                            return .failure(error)
                        case .success(let irXML):
                            let frames = Self.alignedFrames(detailXML: detailXML, irXML: irXML)
                            return frames.isEmpty ? .failure(FY4BError.noFrames) : .success(frames)
                        }
                    }()
                    self.finishTimeline(result, completion: completion)
                }
            }
        }
    }

    func loadImage(url: URL, completion: @escaping (NSImage?) -> Void) {
        let file = cacheFile(for: url)
        if let data = try? Data(contentsOf: file), let image = NSImage(data: data) {
            DispatchQueue.main.async { completion(image) }
            return
        }
        URLSession.shared.dataTask(with: request(for: url)) { data, response, _ in
            var image: NSImage?
            if let data,
               (response as? HTTPURLResponse)?.statusCode == 200,
               let decoded = NSImage(data: data) {
                image = decoded
                try? FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? data.write(to: file, options: .atomic)
            }
            DispatchQueue.main.async { completion(image) }
        }.resume()
    }

    private func finish(_ result: Result<FY4BFrame, Error>,
                        completion: @escaping (Result<FY4BFrame, Error>) -> Void) {
        DispatchQueue.main.async { completion(result) }
    }

    private func finishTimeline(_ result: Result<[FY4BFrame], Error>,
                                completion: @escaping (Result<[FY4BFrame], Error>) -> Void) {
        DispatchQueue.main.async { completion(result) }
    }

    private static func alignedFrames(detailXML: String, irXML: String, limit: Int = 6) -> [FY4BFrame] {
        var irByTime: [Date: URL] = [:]
        for frame in frames(in: irXML) { irByTime[frame.time] = frame.irURL }
        let aligned = frames(in: detailXML).compactMap { detail -> FY4BFrame? in
            guard let irURL = irByTime[detail.time] else { return nil }
            return FY4BFrame(time: detail.time, irURL: irURL, detailURL: detail.irURL)
        }
        return Array(aligned.prefix(limit)).sorted { $0.time < $1.time }
    }

    private func fetchXML(_ url: URL, completion: @escaping (Result<String, Error>) -> Void) {
        URLSession.shared.dataTask(with: request(for: url)) { data, response, error in
            let result: Result<String, Error> = {
                guard let data,
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let xml = String(data: data, encoding: .utf8) else {
                    return .failure(error ?? FY4BError.badResponse)
                }
                return .success(xml)
            }()
            completion(result)
        }.resume()
    }

    private func request(for url: URL) -> URLRequest {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 30
        )
        // NSMC 图片服务器需要普通浏览器头和参考页，否则会返回 418。
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.nsmc.org.cn/", forHTTPHeaderField: "Referer")
        return request
    }

    private func cacheFile(for url: URL) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopAssistant/weather-fy4b", isDirectory: true)
        return dir.appendingPathComponent(url.lastPathComponent)
    }

    private static func frames(in xml: String) -> [FY4BFrame] {
        let pattern = #"<image time="([^"]+)"[^>]*url="([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = xml as NSString
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        var frames: [FY4BFrame] = []
        for match in regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) {
            let timeText = ns.substring(with: match.range(at: 1))
                .replacingOccurrences(of: " (UTC)", with: "")
            let rawURL = ns.substring(with: match.range(at: 2))
            guard !rawURL.contains("-thumb.JPG") else { continue }
            let normalized = rawURL.hasPrefix("//") ? "https:" + rawURL : rawURL
            guard let url = URL(string: normalized), let time = formatter.date(from: timeText) else { continue }
            frames.append(FY4BFrame(time: time, irURL: url, detailURL: url))
        }
        return frames
    }

    private static func latestFrame(in xml: String) -> FY4BFrame? {
        frames(in: xml).first
    }
}

/// 云层视图：红外亮温决定云区形状，GCLR 只在云区内补一点真彩色细节。
/// 两张产品都没有公开 georef，经纬度范围和两图间仿射都是 POC 近似值，不能用于定量判断。
final class CloudImageView: NSView {
    var center: CLLocationCoordinate2D?
    var visibleMeters: Double = 13_000
    var alpha: CGFloat = 0.82

    private(set) var frames: [CloudSourceFrame] = []
    private var displayImages: [NSImage?] = []
    private var selectedIndex: Int?
    private var didLogDraw = false

    var currentFrame: CloudSourceFrame? {
        guard let selectedIndex, frames.indices.contains(selectedIndex) else { return nil }
        return frames[selectedIndex]
    }

    private static let west: Double = 70
    private static let east: Double = 140
    private static let south: Double = 15
    private static let north: Double = 55

    // 由同帧图像的云区掩膜粗配准得到；非官方 georef。
    private static let detailXScale: CGFloat = 0.78
    private static let detailXOffset: CGFloat = 0.18
    private static let detailYScale: CGFloat = 0.90
    private static let detailYOffset: CGFloat = 0.08

    func setFrames(_ newFrames: [CloudSourceFrame],
                   center: CLLocationCoordinate2D,
                   visibleMeters: Double) {
        frames = newFrames
        self.center = center
        self.visibleMeters = visibleMeters
        selectedIndex = newFrames.isEmpty ? nil : newFrames.count - 1
        rebuildAll()
        daMapDebug(String(
            format: "da-cloud: frames=%d bounds=%.0fx%.0f center=%.4f,%.4f",
            newFrames.count, bounds.width, bounds.height, center.latitude, center.longitude
        ))
        setNeedsDisplay(bounds)
    }

    func appendFrames(_ newFrames: [CloudSourceFrame]) {
        guard !newFrames.isEmpty else { return }
        frames.append(contentsOf: newFrames)
        rebuildAll()
        setNeedsDisplay(bounds)
    }

    /// 位置或视野变化后按同一批源图重裁，不重新取数。
    func refresh() {
        rebuildAll()
        setNeedsDisplay(bounds)
    }

    func clear() {
        frames = []
        displayImages = []
        selectedIndex = nil
        center = nil
        setNeedsDisplay(bounds)
    }

    /// 与雷达时间轴对齐：按雷达帧时间选择最近的云图帧。
    func selectFrame(near date: Date) {
        guard !frames.isEmpty else {
            selectedIndex = nil
            return
        }
        let nearest = frames.indices.min { lhs, rhs in
            abs(frames[lhs].time.timeIntervalSince(date))
                < abs(frames[rhs].time.timeIntervalSince(date))
        }
        selectedIndex = nearest
        setNeedsDisplay(bounds)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 0, bounds.height > 0 else { return }
        if displayImages.count != frames.count { rebuildAll() }
        guard let selectedIndex,
              frames.indices.contains(selectedIndex),
              displayImages.indices.contains(selectedIndex),
              let image = displayImages[selectedIndex] else { return }
        if !didLogDraw {
            didLogDraw = true
            daMapDebug(String(
                format: "da-cloud: draw kind=%@ time=%@ alpha=%.2f",
                frames[selectedIndex].kind.rawValue,
                Self.clockFormatter.string(from: frames[selectedIndex].time),
                alpha
            ))
        }
        let frame = frames[selectedIndex]
        let pointsPerMeter = CGFloat(bounds.width / max(1.0, visibleMeters))
        var target = bounds
        target.origin.x += CGFloat(frame.shiftMeters.dx) * pointsPerMeter
        target.origin.y += CGFloat(frame.shiftMeters.dy) * pointsPerMeter
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(
            in: target,
            from: NSRect(origin: .zero, size: image.size),
            operation: .sourceOver,
            fraction: alpha
        )
        NSGraphicsContext.restoreGraphicsState()
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private func rebuildAll() {
        displayImages = frames.map { compose($0) }
    }

    private func compose(_ frame: CloudSourceFrame) -> NSImage? {
        let irImage = frame.irImage
        guard let center,
              bounds.width > 1, bounds.height > 1,
              let irCG = irImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }

        let width = Int(bounds.width.rounded())
        let height = Int(bounds.height.rounded())
        let cosLat = max(0.1, cos(center.latitude * .pi / 180))
        let lonHalf = visibleMeters / (2 * 111_320 * cosLat)
        let latHalf = visibleMeters / (2 * 110_540)
        let uCenter = (center.longitude - Self.west) / (Self.east - Self.west)
        let vCenter = (Self.north - center.latitude) / (Self.north - Self.south)
        let uHalf = lonHalf / (Self.east - Self.west)
        let vHalf = latHalf / (Self.north - Self.south)
        guard uCenter - uHalf >= 0, uCenter + uHalf <= 1,
              vCenter - vHalf >= 0, vCenter + vHalf <= 1 else { return nil }

        let irRect = CGRect(
            x: (uCenter - uHalf) * CGFloat(irCG.width),
            y: (vCenter - vHalf) * CGFloat(irCG.height),
            width: uHalf * 2 * CGFloat(irCG.width),
            height: vHalf * 2 * CGFloat(irCG.height)
        )
        guard let irCrop = irCG.cropping(to: irRect),
              let irPixels = rgbaPixels(irCrop, width: width, height: height) else { return nil }

        var detailPixels: [UInt8]?
        if let detailImage = frame.detailImage,
           let detailCG = detailImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let du = Self.detailXScale * uCenter + Self.detailXOffset
            let dv = Self.detailYScale * vCenter + Self.detailYOffset
            let duHalf = Self.detailXScale * uHalf
            let dvHalf = Self.detailYScale * vHalf
            if du - duHalf >= 0, du + duHalf <= 1,
               dv - dvHalf >= 0, dv + dvHalf <= 1 {
                let detailRect = CGRect(
                    x: (du - duHalf) * CGFloat(detailCG.width),
                    y: (dv - dvHalf) * CGFloat(detailCG.height),
                    width: duHalf * 2 * CGFloat(detailCG.width),
                    height: dvHalf * 2 * CGFloat(detailCG.height)
                )
                if let crop = detailCG.cropping(to: detailRect) {
                    detailPixels = rgbaPixels(crop, width: width, height: height)
                }
            }
        }

        var output = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            let p = index * 4
            let weight = Self.cloudWeight(r: irPixels[p], g: irPixels[p + 1], b: irPixels[p + 2])
            guard weight > 0.01 else { continue }
            var r = CGFloat(irPixels[p])
            var g = CGFloat(irPixels[p + 1])
            var b = CGFloat(irPixels[p + 2])
            if let detail = detailPixels {
                let mix = 0.20 * weight
                r = r * (1 - mix) + CGFloat(detail[p]) * mix
                g = g * (1 - mix) + CGFloat(detail[p + 1]) * mix
                b = b * (1 - mix) + CGFloat(detail[p + 2]) * mix
            }
            output[p] = UInt8(clamping: Int(r.rounded()))
            output[p + 1] = UInt8(clamping: Int(g.rounded()))
            output[p + 2] = UInt8(clamping: Int(b.rounded()))
            output[p + 3] = UInt8(clamping: Int((255 * weight * 0.88).rounded()))
        }

        guard let provider = CGDataProvider(data: Data(output) as CFData),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else { return nil }
        return NSImage(cgImage: image, size: bounds.size)
    }

    private func rgbaPixels(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    /// 10.8μm 增强图里冷云偏青/白，强对流云顶偏黄/红；地表多为深蓝/绿/灰。
    private static func cloudWeight(r: UInt8, g: UInt8, b: UInt8) -> CGFloat {
        let red = CGFloat(r)
        let green = CGFloat(g)
        let blue = CGFloat(b)
        let maximum = max(red, green, blue)
        let minimum = min(red, green, blue)
        let luminance = (red + green + blue) / 3

        if green > 165 && blue > 165 && red < 200 { return 0.95 }
        if red > 180 && green > 120 && blue < 170 { return 1.0 }
        if red > 190 && green < 140 && blue < 120 { return 1.0 }
        if luminance > 140 && maximum - minimum > 55 { return 0.70 }
        return 0
    }
}

// MARK: - 分钟级趋势与风

struct WeatherTrend {
    let windDirection: Double?
    let windSpeedKmh: Double?
    let precipitationText: String
    let windText: String
}

private struct TrendResponse: Decodable {
    let utcOffsetSeconds: Int
    let current: TrendCurrent
    let minutely15: TrendMinutely

    enum CodingKeys: String, CodingKey {
        case utcOffsetSeconds = "utc_offset_seconds"
        case current
        case minutely15 = "minutely_15"
    }
}

private struct TrendCurrent: Decodable {
    let windDirection: Double?
    let windSpeed: Double?

    enum CodingKeys: String, CodingKey {
        case windDirection = "wind_direction_10m"
        case windSpeed = "wind_speed_10m"
    }
}

private struct TrendMinutely: Decodable {
    let time: [String]
    let precipitation: [Double?]
}

private struct CompassInfo {
    let fromName: String
    let toName: String
    let arrow: String
}

private func compassInfo(from degrees: Double) -> CompassInfo {
    let d = ((degrees.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
    switch d {
    case 0..<22.5, 337.5..<360: return CompassInfo(fromName: "北风", toName: "南", arrow: "↓")
    case 22.5..<67.5: return CompassInfo(fromName: "东北风", toName: "西南", arrow: "↙")
    case 67.5..<112.5: return CompassInfo(fromName: "东风", toName: "西", arrow: "←")
    case 112.5..<157.5: return CompassInfo(fromName: "东南风", toName: "西北", arrow: "↖")
    case 157.5..<202.5: return CompassInfo(fromName: "南风", toName: "北", arrow: "↑")
    case 202.5..<247.5: return CompassInfo(fromName: "西南风", toName: "东北", arrow: "↗")
    case 247.5..<292.5: return CompassInfo(fromName: "西风", toName: "东", arrow: "→")
    default: return CompassInfo(fromName: "西北风", toName: "东南", arrow: "↘")
    }
}

final class WeatherTrendService {
    static let shared = WeatherTrendService()

    private var lastTrend: WeatherTrend?
    private var inFlight = false
    private var completions: [(Result<WeatherTrend, Error>) -> Void] = []

    private static let localTimeParsers: [DateFormatter] = {
        ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss"].map { format in
            let formatter = DateFormatter()
            formatter.dateFormat = format
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            return formatter
        }
    }()

    func load(lat: Double, lon: Double, completion: @escaping (Result<WeatherTrend, Error>) -> Void) {
        completions.append(completion)
        guard !inFlight else { return }
        inFlight = true
        daMapDebug("da-trend: load start")
        let urlString = "https://api.open-meteo.com/v1/forecast"
            + "?latitude=\(lat)&longitude=\(lon)"
            + "&minutely_15=precipitation"
            + "&current=wind_direction_10m,wind_speed_10m"
            + "&timezone=auto&forecast_days=2"
        let request = URLRequest(
            url: URL(string: urlString)!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 10
        )
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let result: Result<WeatherTrend, Error> = {
                guard let data,
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let decoded = try? JSONDecoder().decode(TrendResponse.self, from: data) else {
                    return .failure(error ?? RadarMapError.badResponse)
                }
                return .success(Self.makeTrend(from: decoded))
            }()
            DispatchQueue.main.async {
                self.inFlight = false
                if case .success(let trend) = result { self.lastTrend = trend }
                let pending = self.completions
                self.completions.removeAll()
                if case .failure = result, let last = self.lastTrend {
                    pending.forEach { $0(.success(last)) }
                } else {
                    pending.forEach { $0(result) }
                }
            }
        }.resume()
    }

    private static func makeTrend(from response: TrendResponse) -> WeatherTrend {
        let samples = zip(response.minutely15.time, response.minutely15.precipitation)
            .compactMap { time, value -> (Date, Double)? in
                guard let value, let date = parseLocalTime(time, utcOffset: response.utcOffsetSeconds) else {
                    return nil
                }
                return (date, value)
            }
        let now = Date()
        let recent = average(in: samples, from: now.addingTimeInterval(-1800), to: now)
        let next15 = average(in: samples, from: now, to: now.addingTimeInterval(15 * 60))
        let next30 = average(in: samples, from: now, to: now.addingTimeInterval(30 * 60))
        let next60 = average(in: samples, from: now, to: now.addingTimeInterval(60 * 60))

        let words = [next15, next30, next60].map { trendWord($0, baseline: recent) }
        let precipitationText: String
        if words.allSatisfy({ $0 == "变化不大" }) {
            precipitationText = "未来60分钟变化不大"
        } else if words.allSatisfy({ $0 == "无明显降水" }) {
            precipitationText = "未来60分钟无明显降水"
        } else {
            precipitationText = "未来 15/30/60 分钟：\(words.joined(separator: " / "))"
        }

        let direction = response.current.windDirection
        let speed = response.current.windSpeed
        let windText: String
        if let direction, let speed, speed >= 0.5 {
            let info = compassInfo(from: direction)
            windText = String(
                format: "%@ %.0fkm/h · 回波可能向%@%@移动",
                info.fromName, speed, info.toName, info.arrow
            )
        } else {
            windText = "风速较弱 · 暂不做风向外推"
        }
        return WeatherTrend(
            windDirection: direction,
            windSpeedKmh: speed,
            precipitationText: precipitationText,
            windText: windText
        )
    }

    private static func parseLocalTime(_ text: String, utcOffset: Int) -> Date? {
        for formatter in localTimeParsers {
            if let wallClock = formatter.date(from: text) {
                return wallClock.addingTimeInterval(-Double(utcOffset))
            }
        }
        return nil
    }

    private static func average(in samples: [(Date, Double)], from: Date, to: Date) -> Double {
        let values = samples.filter { $0.0 > from && $0.0 <= to }.map { $0.1 }
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    private static func trendWord(_ value: Double, baseline: Double) -> String {
        if value < 0.03 && baseline < 0.03 { return "无明显降水" }
        let tolerance = max(0.03, baseline * 0.25)
        if value > baseline + tolerance { return "可能变多" }
        if value + tolerance < baseline { return "可能变少" }
        return "变化不大"
    }

    /// 没有 nowcast 时，用 10m 风把最新一帧向东/北平移，补出未来帧。
    /// 只是移动示意，不是定量预报；UI 里统一标为「风向外推」。
    static func extrapolatedFrames(from latest: DisplayRadarFrame, trend: WeatherTrend) -> [DisplayRadarFrame] {
        guard let direction = trend.windDirection,
              let speed = trend.windSpeedKmh,
              speed >= 1 else { return [] }
        let radians = direction * .pi / 180
        // Open-Meteo 给的是「风从哪来」；回波移动方向是反向。
        let east = -sin(radians)
        let north = -cos(radians)
        let now = Date()
        return [10, 20, 30, 45, 60].map { minutes in
            let meters = min(speed * 1000 * Double(minutes) / 60, 15_000)
            return DisplayRadarFrame(
                image: latest.image,
                time: now.addingTimeInterval(Double(minutes) * 60),
                kind: .extrapolated,
                shiftMeters: CGVector(dx: east * meters, dy: north * meters)
            )
        }
    }

    /// 云系外推：复用同一风场，把最新一帧云图按未来时间平移。
    /// 只有移动示意，不代表云的生消；UI 里统一标为「云系外推」。
    static func extrapolatedCloudFrames(
        from latest: CloudSourceFrame,
        trend: WeatherTrend,
        times: [Date]
    ) -> [CloudSourceFrame] {
        guard let direction = trend.windDirection,
              let speed = trend.windSpeedKmh,
              speed >= 1 else { return [] }
        let radians = direction * .pi / 180
        let east = -sin(radians)
        let north = -cos(radians)
        let now = Date()
        let futureTimes = times.isEmpty
            ? [10, 20, 30, 45, 60].map { now.addingTimeInterval(Double($0) * 60) }
            : times
        return futureTimes.map { time in
            let minutes = max(0, time.timeIntervalSince(now) / 60)
            let meters = min(speed * 1000 * minutes / 60, 15_000)
            return CloudSourceFrame(
                time: time,
                kind: .extrapolated,
                irImage: latest.irImage,
                detailImage: latest.detailImage,
                shiftMeters: CGVector(dx: east * meters, dy: north * meters)
            )
        }
    }
}

// MARK: - 雷达绘制层

struct DisplayRadarFrame {
    let image: NSImage
    let time: Date
    let kind: RadarFrameKind
    /// 相对地图中心点的平移；x 向东，y 向北，单位米。
    var shiftMeters: CGVector = CGVector(dx: 0, dy: 0)
}

/// 动画时间轴：轨道 + 每个回波时次的刻度与时间文字 + 当前播放位置。
final class TimelineView: NSView {
    var frameCount: Int = 0
    var position: CGFloat = 0
    var times: [Date] = []

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let x0: CGFloat = 10
        let x1 = bounds.width - 10
        guard x1 > x0 else { return }
        // 轨道靠上，给下方时间文字留出空间。
        let y = bounds.height - 12

        let track = NSBezierPath()
        track.move(to: NSPoint(x: x0, y: y))
        track.line(to: NSPoint(x: x1, y: y))
        track.lineWidth = 2
        track.lineCapStyle = .round
        NSColor.secondaryLabelColor.withAlphaComponent(0.22).setStroke()
        track.stroke()

        guard frameCount > 1 else { return }
        let maxPos = CGFloat(frameCount - 1)
        let current = min(max(0, position), maxPos)
        let knobX = x0 + (x1 - x0) * current / maxPos

        let filled = NSBezierPath()
        filled.move(to: NSPoint(x: x0, y: y))
        filled.line(to: NSPoint(x: knobX, y: y))
        filled.lineWidth = 2
        filled.lineCapStyle = .round
        NSColor.systemBlue.withAlphaComponent(0.75).setStroke()
        filled.stroke()

        let nearest = Int(current.rounded())
        for i in 0..<frameCount {
            let x = x0 + (x1 - x0) * CGFloat(i) / maxPos
            let isCurrent = i == nearest
            let tickHeight: CGFloat = isCurrent ? 9 : 5
            let tick = NSBezierPath()
            tick.move(to: NSPoint(x: x, y: y - tickHeight / 2))
            tick.line(to: NSPoint(x: x, y: y + tickHeight / 2))
            tick.lineWidth = 1
            let color = isCurrent ? NSColor.systemBlue : NSColor.secondaryLabelColor
            color.withAlphaComponent(isCurrent ? 0.9 : 0.55).setStroke()
            tick.stroke()

            // 每个刻度下方都标时间，包括中间帧；首尾贴边时做一次夹紧，避免被裁掉。
            guard i < times.count else { continue }
            let text = NSString(string: Self.timeFormatter.string(from: times[i]))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9, weight: isCurrent ? .semibold : .regular),
                .foregroundColor: color.withAlphaComponent(isCurrent ? 1 : 0.8)
            ]
            let textSize = text.size(withAttributes: attributes)
            var labelRect = NSRect(
                x: x - textSize.width / 2,
                y: 2,
                width: textSize.width,
                height: textSize.height
            )
            labelRect.origin.x = min(max(0, labelRect.origin.x), bounds.width - textSize.width)
            text.draw(in: labelRect, withAttributes: attributes)
        }

        let knob = NSBezierPath(ovalIn: NSRect(x: knobX - 4, y: y - 4, width: 8, height: 8))
        NSColor.systemBlue.setFill()
        knob.fill()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        knob.lineWidth = 1
        knob.stroke()
    }
}

/// 直接盖在 MKMapView 之上。地图固定居中且不可交互，所以可按中心精确对齐。
final class RadarImageView: NSView {
    private(set) var frames: [DisplayRadarFrame] = []
    var onFrameChange: ((DisplayRadarFrame, Int) -> Void)?
    var onTimelineUpdate: (() -> Void)?

    /// 当前地图可视宽度对应的地面米数（用于把 240km 雷达图缩放到正确比例）。
    var visibleMeters: Double = 13_000
    var radiusMeters: Double = 5_000
    /// 没有授权位置时不画雷达、5km 圈和中心点。
    var showsOverlay = true

    private var currentIndex = 0
    private var previousIndex: Int?
    private var fade: CGFloat = 1
    private var animationTimer: Timer?
    private var lastTick: Date?
    private var frameProgress: TimeInterval = 0
    /// 一帧的播放时长：交叉淡入淡出铺满整个间隔，不再有“跳一下再等”的停顿。
    private let frameDuration: TimeInterval = 1.2

    var isPlaying: Bool { animationTimer != nil }

    /// 时间轴位置：淡出上一帧、淡入当前帧的连续进度。
    var timelinePosition: CGFloat {
        guard frames.count > 1 else { return 0 }
        // 循环从最后一帧回到第一帧时，进度点直接回到起点，不继续停在最右端。
        if let previousIndex, previousIndex < currentIndex {
            return min(CGFloat(frames.count - 1), CGFloat(previousIndex) + fade)
        }
        return CGFloat(currentIndex)
    }

    deinit {
        animationTimer?.invalidate()
    }

    func setFrames(_ newFrames: [DisplayRadarFrame], autoPlay: Bool) {
        stopPlayback()
        frames = newFrames
        currentIndex = 0
        previousIndex = nil
        fade = 1
        frameProgress = 0
        setNeedsDisplay(bounds)
        onTimelineUpdate?()
        if let first = frames.first { onFrameChange?(first, 0) }
        if autoPlay, frames.count > 1 { play() }
    }

    func appendFrames(_ newFrames: [DisplayRadarFrame]) {
        guard !newFrames.isEmpty else { return }
        frames.append(contentsOf: newFrames)
        setNeedsDisplay(bounds)
        onTimelineUpdate?()
    }

    func play() {
        guard frames.count > 1, animationTimer == nil else { return }
        if currentIndex >= frames.count - 1 {
            currentIndex = 0
            previousIndex = nil
            fade = 1
            frameProgress = 0
        }
        lastTick = nil
        // 云图是分钟级帧的交叉淡入淡出，30fps 足够；60fps 只会多一倍全视图重绘。
        animationTimer = Timer.scheduledTimer(
            withTimeInterval: 1.0 / 30.0,
            repeats: true
        ) { [weak self] _ in self?.tick() }
        if let animationTimer {
            // 交叉淡入淡出对 1~2 帧的抖动完全不敏感，给个合并窗口省唤醒。
            animationTimer.tolerance = 0.01
            RunLoop.main.add(animationTimer, forMode: .common)
        }
    }

    func pause() {
        stopPlayback()
    }

    func togglePlayback() {
        if animationTimer == nil { play() } else { pause() }
    }

    private func stopPlayback() {
        animationTimer?.invalidate()
        animationTimer = nil
        lastTick = nil
    }

    @objc private func tick() {
        guard frames.count > 1 else { pause(); return }
        let now = Date()
        let delta = min(0.1, lastTick.map { now.timeIntervalSince($0) } ?? 1.0 / 30.0)
        lastTick = now
        frameProgress += delta

        if frameProgress >= frameDuration {
            frameProgress -= frameDuration
            previousIndex = currentIndex
            currentIndex = (currentIndex + 1) % frames.count
            onFrameChange?(frames[currentIndex], currentIndex)
        }

        // 第一帧没有上一帧可淡出，保持满不透明；之后全程线性交叉淡入淡出。
        fade = previousIndex == nil ? 1 : CGFloat(min(1, frameProgress / frameDuration))
        setNeedsDisplay(bounds)
        onTimelineUpdate?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsOverlay else { return }
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        if let previousIndex, frames.indices.contains(previousIndex), fade < 1 {
            drawRadar(frames[previousIndex], alpha: 0.75 * (1 - fade), w: w, h: h)
        }
        if frames.indices.contains(currentIndex) {
            let frame = frames[currentIndex]
            let baseAlpha: CGFloat = frame.kind == .extrapolated ? 0.5 : 0.75
            drawRadar(frame, alpha: baseAlpha * fade, w: w, h: h)
        }

        // 5km 圈 + 中心十字，画在雷达之上。
        let center = NSPoint(x: w / 2, y: h / 2)
        let radius = CGFloat(radiusMeters / max(1.0, visibleMeters)) * w
        let ring = NSBezierPath(ovalIn: NSRect(
            x: center.x - radius, y: center.y - radius,
            width: radius * 2, height: radius * 2
        ))
        ring.lineWidth = 2
        NSColor.white.withAlphaComponent(0.9).setStroke()
        ring.stroke()

        let mark = NSBezierPath(ovalIn: NSRect(
            x: center.x - 4, y: center.y - 4, width: 8, height: 8
        ))
        NSColor.white.withAlphaComponent(0.95).setFill()
        mark.fill()
        NSColor.black.withAlphaComponent(0.6).setStroke()
        mark.lineWidth = 1
        mark.stroke()
    }

    private func drawRadar(_ frame: DisplayRadarFrame, alpha: CGFloat, w: CGFloat, h: CGFloat) {
        guard alpha > 0,
              let cg = frame.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let side = max(w, h) * CGFloat(240_000.0 / max(1.0, visibleMeters))
        let pointsPerMeter = CGFloat(w / max(1.0, visibleMeters))
        let target = NSRect(
            x: (w - side) / 2 + CGFloat(frame.shiftMeters.dx) * pointsPerMeter,
            y: (h - side) / 2 + CGFloat(frame.shiftMeters.dy) * pointsPerMeter,
            width: side,
            height: side
        )
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.cgContext.setAlpha(alpha)
        NSGraphicsContext.current?.cgContext.draw(cg, in: target)
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - 面板

final class WeatherMapPanel: NSObject, NSWindowDelegate {
    // MARK: 天气云图开关（引导页、右键菜单设置共用）

    /// 关闭后天气详情只保留预报与趋势，不显示地图、时间轴、视野选择等云图相关内容。
    static let cloudMapEnabledKey = "da.weatherMapEnabled"
    static let cloudMapDidChange = Notification.Name("daWeatherMapEnabledDidChange")

    static var isCloudMapEnabled: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: cloudMapEnabledKey) != nil else { return true }
        return defaults.bool(forKey: cloudMapEnabledKey)
    }

    static func setCloudMapEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: cloudMapEnabledKey)
        NotificationCenter.default.post(name: cloudMapDidChange, object: nil)
    }

    private var panel: NSPanel!
    private var mapView: MKMapView!
    private var radarView: RadarImageView!
    private var cloudView: CloudImageView!
    private var cloudButton: NSButton!
    private var cloudEnabled = true
    private var currentFrameText = "帧：— · 来源 RainViewer"
    private var statusLabel: NSTextField!
    private var trendLabel: NSTextField!
    private var windLabel: NSTextField!
    private var timeLabel: NSTextField!
    private var weatherHeaderLabel: NSTextField!
    private var weatherNowLabel: NSTextField!
    private var forecastRowView: WeatherForecastRow!
    private var timelineView: TimelineView!
    private var playButton: NSButton!
    private var rangeButton: NSButton!
    private var refreshButton: NSButton!
    private var locateButton: NSButton!
    // 云图关闭态：占位说明 + 快速开启按钮。
    private var mapHintTitle: NSTextField!
    private var mapHintBody: NSTextField!
    private var enableMapButton: NSButton!
    private var forecastSeparator: NSBox!
    private var bottomSeparator: NSBox!
    private var mapEnabled = WeatherMapPanel.isCloudMapEnabled
    private var mapEnabledObserver: NSObjectProtocol?
    /// 调试可用 DA_MAP_WIDTH=100000 临时覆盖；否则优先用上次保存的档位，默认 13km。
    private static let viewWidthDefaultsKey = "daWeatherMapViewWidthMeters"
    /// 单张 RainViewer 图覆盖约 240km，100km 视野仍可完整覆盖，无需拼接。
    private static let viewWidthOptions: [Double] = [13_000, 25_000, 50_000, 100_000]

    private static func normalizedViewWidth(_ raw: Double?) -> Double {
        guard let raw = raw else { return viewWidthOptions[0] }
        return viewWidthOptions.min { abs($0 - raw) < abs($1 - raw) } ?? viewWidthOptions[0]
    }

    private var viewWidthMeters: Double = {
        let saved = UserDefaults.standard.double(forKey: WeatherMapPanel.viewWidthDefaultsKey)
        let debug = ProcessInfo.processInfo.environment["DA_MAP_WIDTH"].flatMap(Double.init)
        return WeatherMapPanel.normalizedViewWidth(debug ?? (saved > 0 ? saved : nil))
    }()
    private var refreshTimer: Timer?
    private var lastTrend: WeatherTrend?
    private var placeObserver: NSObjectProtocol?
    private var stateObserver: NSObjectProtocol?
    private var scrollMonitor: Any?
    private var scrollAccumulator: Double = 0
    private var lastRangeChange: Date?

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    deinit {
        if let placeObserver { NotificationCenter.default.removeObserver(placeObserver) }
        if let stateObserver { NotificationCenter.default.removeObserver(stateObserver) }
        if let mapEnabledObserver { NotificationCenter.default.removeObserver(mapEnabledObserver) }
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
    }

    /// 云图面板此刻是否露着（帧率判断要用）。
    var isShowing: Bool { panel?.isVisible ?? false }

    func show() {
        if panel == nil { build() }
        mapEnabled = Self.isCloudMapEnabled
        applyLayout()
        updateWeather(WeatherService.shared)
        if mapEnabled {
            refreshCenter()
            reloadRadar()
            if cloudEnabled { reloadCloud() }
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if refreshTimer == nil {
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 5 * 60, repeats: true) { [weak self] _ in
                self?.reloadRadar()
            }
            if let refreshTimer {
                // 5 分钟一次的网络刷新，晚个半分钟无所谓。
                refreshTimer.tolerance = 30
                RunLoop.main.add(refreshTimer, forMode: .common)
            }
        }
    }

    private func build() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 710),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "天气"
        panel.delegate = self
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.center()

        let content = panel.contentView!

        // 操作按钮统一放到底部，地图区域保持完整。
        refreshButton = NSButton(title: "刷新", target: self, action: #selector(reloadButton))
        refreshButton.frame = NSRect(x: 20, y: 6, width: 56, height: 26)
        locateButton = NSButton(title: "重新定位", target: self, action: #selector(relocate))
        locateButton.frame = NSRect(x: 84, y: 6, width: 80, height: 26)
        rangeButton = NSButton(title: "视野 13km", target: self, action: #selector(cycleRange))
        rangeButton.frame = NSRect(x: 172, y: 6, width: 82, height: 26)
        rangeButton.toolTip = "点击切换，或在云图上滚轮缩放（13/25/50/100km）"
        playButton = NSButton(title: "播放", target: self, action: #selector(togglePlayback))
        playButton.frame = NSRect(x: 262, y: 6, width: 64, height: 26)
        cloudButton = NSButton(title: "关闭云层", target: self, action: #selector(toggleCloud))
        cloudButton.frame = NSRect(x: 342, y: 6, width: 80, height: 26)
        cloudButton.toolTip = "个人非商用 POC：默认从 NSMC FY-4B 拉取云层图，数据不随软件分发"
        for button in [refreshButton!, locateButton!, rangeButton!, playButton!, cloudButton!] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            content.addSubview(button)
        }
        updateRangeButton()

        // 原右键菜单里的天气预报块：标题 + 现在天气 + 18 小时曲线。
        weatherHeaderLabel = NSTextField(labelWithString: "天气")
        weatherHeaderLabel.frame = NSRect(x: 20, y: 674, width: 520, height: 22)
        weatherHeaderLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        weatherHeaderLabel.textColor = .labelColor
        weatherHeaderLabel.autoresizingMask = [.width, .minYMargin]
        content.addSubview(weatherHeaderLabel)

        weatherNowLabel = NSTextField(labelWithString: "查询中…")
        weatherNowLabel.frame = NSRect(x: 20, y: 648, width: 520, height: 18)
        weatherNowLabel.font = .systemFont(ofSize: 11)
        weatherNowLabel.textColor = .secondaryLabelColor
        weatherNowLabel.autoresizingMask = [.width, .minYMargin]
        content.addSubview(weatherNowLabel)

        forecastRowView = WeatherForecastRow(frame: NSRect(x: 20, y: 548, width: 520, height: 96))
        forecastRowView.autoresizingMask = [.width, .minYMargin]
        content.addSubview(forecastRowView)

        forecastSeparator = NSBox()
        forecastSeparator.boxType = .separator
        forecastSeparator.frame = NSRect(x: 20, y: 534, width: 520, height: 1)
        forecastSeparator.autoresizingMask = [.width, .minYMargin]
        content.addSubview(forecastSeparator)

        mapView = MKMapView(frame: NSRect(x: 20, y: 196, width: 520, height: 326))
        mapView.autoresizingMask = [.width, .height]
        mapView.mapType = .hybrid
        mapView.isZoomEnabled = false
        mapView.isScrollEnabled = false
        mapView.isRotateEnabled = false
        mapView.isPitchEnabled = false
        content.addSubview(mapView)

        cloudView = CloudImageView(frame: mapView.frame)
        cloudView.autoresizingMask = [.width, .height]
        cloudView.isHidden = false
        content.addSubview(cloudView)

        radarView = RadarImageView(frame: mapView.frame)
        radarView.autoresizingMask = [.width, .height]
        radarView.onFrameChange = { [weak self] frame, index in
            guard let self else { return }
            self.cloudView.selectFrame(near: frame.time)
            self.updateFrameLabel(frame, index: index)
        }
        radarView.onTimelineUpdate = { [weak self] in
            self?.updateTimeline()
        }
        content.addSubview(radarView)

        timelineView = TimelineView(frame: NSRect(x: 20, y: 150, width: 520, height: 36))
        timelineView.autoresizingMask = [.width, .minYMargin]
        content.addSubview(timelineView)

        statusLabel = NSTextField(labelWithString: "中心：—")
        statusLabel.frame = NSRect(x: 20, y: 111, width: 520, height: 18)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.autoresizingMask = [.width, .minYMargin]
        content.addSubview(statusLabel)

        trendLabel = NSTextField(labelWithString: "趋势：加载中… · 来源 Open-Meteo")
        trendLabel.frame = NSRect(x: 20, y: 87, width: 520, height: 20)
        trendLabel.font = .systemFont(ofSize: 12, weight: .medium)
        trendLabel.textColor = .labelColor
        trendLabel.autoresizingMask = [.width, .minYMargin]
        content.addSubview(trendLabel)

        windLabel = NSTextField(labelWithString: "风向：—")
        windLabel.frame = NSRect(x: 20, y: 63, width: 520, height: 18)
        windLabel.font = .systemFont(ofSize: 11)
        windLabel.textColor = .secondaryLabelColor
        windLabel.autoresizingMask = [.width, .minYMargin]
        content.addSubview(windLabel)

        timeLabel = NSTextField(labelWithString: "帧：— · 来源 RainViewer")
        timeLabel.frame = NSRect(x: 20, y: 39, width: 520, height: 18)
        timeLabel.font = .systemFont(ofSize: 11)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.autoresizingMask = [.width, .minYMargin]
        content.addSubview(timeLabel)

        let separator = NSBox()
        separator.boxType = .separator
        separator.frame = NSRect(x: 20, y: 34, width: 520, height: 1)
        separator.autoresizingMask = [.width, .minYMargin]
        content.addSubview(separator)
        bottomSeparator = separator

        // 云图关闭态：说明 + 一键开启，占住原来地图的位置。
        mapHintTitle = NSTextField(labelWithString: "天气云图已关闭")
        mapHintTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        mapHintTitle.textColor = .labelColor
        mapHintTitle.autoresizingMask = [.width, .minYMargin]
        content.addSubview(mapHintTitle)

        mapHintBody = NSTextField(wrappingLabelWithString:
            "开启后显示 5km 雷达回波（RainViewer）与风云卫星云图，可播放时间轴、切换视野。可在「设置 › 天气云图」里随时改回来。"
        )
        mapHintBody.font = .systemFont(ofSize: 11)
        mapHintBody.textColor = .secondaryLabelColor
        mapHintBody.autoresizingMask = [.width, .minYMargin]
        content.addSubview(mapHintBody)

        enableMapButton = NSButton(title: "开启天气云图", target: self, action: #selector(enableCloudMap))
        enableMapButton.bezelStyle = .rounded
        enableMapButton.controlSize = .small
        enableMapButton.frame = NSRect(x: 172, y: 6, width: 110, height: 26)
        enableMapButton.autoresizingMask = [.minYMargin]
        content.addSubview(enableMapButton)

        mapEnabledObserver = NotificationCenter.default.addObserver(
            forName: Self.cloudMapDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyMapEnabled()
        }

        // 天气预报换地点后，打开的云图自动跟着换中心，不等问题下次打开。
        placeObserver = NotificationCenter.default.addObserver(
            forName: WeatherService.forecastPlaceDidChange,
            object: WeatherService.shared,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.panel.isVisible else { return }
            self.refreshCenter()
            self.reloadRadar()
        }
        stateObserver = NotificationCenter.default.addObserver(
            forName: WeatherService.locationStateDidChange,
            object: WeatherService.shared,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.panel.isVisible else { return }
            self.refreshCenter()
            self.reloadRadar()
        }

        // 只在地图区域接管滚轮；MapKit 自身缩放仍关闭，中心点不随滚轮漂移。
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  let eventWindow = event.window, eventWindow == self.panel,
                  let content = eventWindow.contentView else { return event }
            let point = content.convert(event.locationInWindow, from: nil)
            guard self.mapView.frame.contains(point) else { return event }
            guard self.mapEnabled else { return event }
            self.handleMapScroll(event)
            return nil
        }

        applyLayout()
    }

    // MARK: 云图开关的布局

    /// 两种版式：云图开 = 710 高的完整地图版；云图关 = 360 高的天气摘要版。
    /// 视图全部用显式 frame，窗口不可缩放，切换时先量好尺寸再统一摆位，避免 autoresizing 打架。
    private func applyLayout() {
        guard let panel, panel.contentView != nil else { return }
        let top = panel.frame.maxY

        if mapEnabled {
            panel.setContentSize(NSSize(width: 560, height: 710))
            weatherHeaderLabel.frame = NSRect(x: 20, y: 674, width: 520, height: 22)
            weatherNowLabel.frame = NSRect(x: 20, y: 648, width: 520, height: 18)
            forecastRowView.frame = NSRect(x: 20, y: 548, width: 520, height: 96)
            forecastSeparator.frame = NSRect(x: 20, y: 534, width: 520, height: 1)
            mapView.frame = NSRect(x: 20, y: 196, width: 520, height: 326)
            cloudView.frame = mapView.frame
            radarView.frame = mapView.frame
            timelineView.frame = NSRect(x: 20, y: 150, width: 520, height: 36)
            statusLabel.frame = NSRect(x: 20, y: 111, width: 520, height: 18)
            trendLabel.frame = NSRect(x: 20, y: 87, width: 520, height: 20)
            windLabel.frame = NSRect(x: 20, y: 63, width: 520, height: 18)
            timeLabel.frame = NSRect(x: 20, y: 39, width: 520, height: 18)
            bottomSeparator.frame = NSRect(x: 20, y: 34, width: 520, height: 1)
            refreshButton.frame = NSRect(x: 20, y: 6, width: 56, height: 26)
            locateButton.frame = NSRect(x: 84, y: 6, width: 80, height: 26)
            rangeButton.frame = NSRect(x: 172, y: 6, width: 82, height: 26)
            playButton.frame = NSRect(x: 262, y: 6, width: 64, height: 26)
            cloudButton.frame = NSRect(x: 342, y: 6, width: 80, height: 26)
        } else {
            panel.setContentSize(NSSize(width: 560, height: 360))
            weatherHeaderLabel.frame = NSRect(x: 20, y: 318, width: 520, height: 22)
            weatherNowLabel.frame = NSRect(x: 20, y: 292, width: 520, height: 18)
            forecastRowView.frame = NSRect(x: 20, y: 192, width: 520, height: 96)
            forecastSeparator.frame = NSRect(x: 20, y: 178, width: 520, height: 1)
            mapHintTitle.frame = NSRect(x: 20, y: 146, width: 520, height: 20)
            mapHintBody.frame = NSRect(x: 20, y: 96, width: 520, height: 44)
            trendLabel.frame = NSRect(x: 20, y: 70, width: 520, height: 20)
            windLabel.frame = NSRect(x: 20, y: 50, width: 520, height: 18)
            bottomSeparator.frame = NSRect(x: 20, y: 34, width: 520, height: 1)
            refreshButton.frame = NSRect(x: 20, y: 6, width: 56, height: 26)
            locateButton.frame = NSRect(x: 84, y: 6, width: 80, height: 26)
            enableMapButton.frame = NSRect(x: 172, y: 6, width: 110, height: 26)
        }

        // 窗口贴顶收缩/展开，视觉上是从底部抽走地图，而不是整体跳一下。
        var frame = panel.frame
        frame.origin.y = top - frame.height
        panel.setFrame(frame, display: true)

        [mapView, radarView, timelineView, statusLabel, timeLabel].forEach { $0?.isHidden = !mapEnabled }
        cloudView.isHidden = !mapEnabled || !cloudEnabled
        rangeButton.isHidden = !mapEnabled
        playButton.isHidden = !mapEnabled
        cloudButton.isHidden = !mapEnabled
        mapHintTitle.isHidden = mapEnabled
        mapHintBody.isHidden = mapEnabled
        enableMapButton.isHidden = mapEnabled
    }

    /// 开关变化后同步布局与内容；面板开着时立刻重建/清空地图数据。
    private func applyMapEnabled() {
        let enabled = Self.isCloudMapEnabled
        guard enabled != mapEnabled else { return }
        mapEnabled = enabled
        applyLayout()
        guard panel.isVisible else { return }
        if enabled {
            refreshCenter()
            reloadRadar()
            if cloudEnabled { reloadCloud() }
        } else {
            radarView.pause()
            radarView.setFrames([], autoPlay: false)
            cloudView.clear()
            currentFrameText = "帧：—"
            statusLabel.stringValue = "中心：云图已关闭"
            updateTimeline()
            updatePlayButton()
        }
    }

    @objc private func enableCloudMap() {
        // 只写开关，布局与取数交给 applyMapEnabled（贴顶展开，不整窗跳动）。
        Self.setCloudMapEnabled(true)
    }

    @objc private func reloadButton() {
        reloadRadar()
        if cloudEnabled && mapEnabled { reloadCloud() }
    }

    @objc private func toggleCloud() {
        guard mapEnabled else { return }
        cloudEnabled.toggle()
        cloudButton.title = cloudEnabled ? "关闭云层" : "云层图"
        cloudView.isHidden = !cloudEnabled
        if cloudEnabled {
            reloadCloud()
        } else {
            cloudView.clear()
            refreshTimeLabel()
        }
    }

    /// 打开天气弹窗即拉取；图片缓存只落用户本机，不随 App 分发。
    private func reloadCloud() {
        guard cloudEnabled else { return }
        guard WeatherService.shared.forecastPlace != nil else {
            cloudView.clear()
            setFrameText("云图：\(locationHint())")
            return
        }
        setFrameText("云图：加载中…")
        FY4BCloudService.shared.loadTimeline { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let frames):
                let group = DispatchGroup()
                var loaded = [CloudSourceFrame?](repeating: nil, count: frames.count)
                for (index, frame) in frames.enumerated() {
                    group.enter()
                    FY4BCloudService.shared.loadImage(url: frame.irURL) { irImage in
                        guard let irImage else {
                            group.leave()
                            return
                        }
                        FY4BCloudService.shared.loadImage(url: frame.detailURL) { detailImage in
                            loaded[index] = CloudSourceFrame(
                                time: frame.time,
                                kind: .observed,
                                irImage: irImage,
                                detailImage: detailImage
                            )
                            group.leave()
                        }
                    }
                }
                group.notify(queue: .main) { [weak self] in
                    guard let self, self.cloudEnabled else { return }
                    guard let place = WeatherService.shared.forecastPlace else {
                        self.cloudView.clear()
                        self.setFrameText("云图：\(self.locationHint())")
                        return
                    }
                    let observed = loaded.compactMap { $0 }
                    guard !observed.isEmpty else {
                        self.setFrameText("云图不可用 · 来源 NSMC FY-4B")
                        return
                    }
                    self.cloudView.setFrames(
                        observed,
                        center: CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon),
                        visibleMeters: self.viewWidthMeters
                    )
                    daMapDebug("da-cloud: loaded observed frames=\(observed.count)")
                    self.appendCloudExtrapolationIfNeeded()
                    self.refreshTimeLabel()
                }
            case .failure(let error):
                self.setFrameText("云图不可用：\(error.localizedDescription)")
            }
        }
    }

    @objc private func cycleRange() {
        changeRange(by: 1)
    }

    /// step > 0 放大视野（zoom out），step < 0 缩小视野。
    private func changeRange(by step: Int) {
        guard let index = Self.viewWidthOptions.firstIndex(where: { abs($0 - viewWidthMeters) < 1 }) else {
            viewWidthMeters = Self.viewWidthOptions[0]
            saveViewWidth()
            updateRangeButton()
            refreshCenter()
            return
        }
        let next = max(0, min(Self.viewWidthOptions.count - 1, index + step))
        guard next != index else { return }
        viewWidthMeters = Self.viewWidthOptions[next]
        saveViewWidth()
        updateRangeButton()
        refreshCenter()
    }

    private func saveViewWidth() {
        // 调试注入只是临时覆盖，不写回用户偏好。
        guard ProcessInfo.processInfo.environment["DA_MAP_WIDTH"] == nil else { return }
        UserDefaults.standard.set(viewWidthMeters, forKey: Self.viewWidthDefaultsKey)
        UserDefaults.standard.synchronize()
    }

    private func handleMapScroll(_ event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }
        // 触控板会连续发很多小 delta，累积到阈值后才切一档，并加短暂冷却。
        if let last = lastRangeChange, Date().timeIntervalSince(last) < 0.25 { return }
        scrollAccumulator += delta
        guard abs(scrollAccumulator) >= 3 else { return }
        let step = scrollAccumulator > 0 ? -1 : 1
        scrollAccumulator = 0
        lastRangeChange = Date()
        changeRange(by: step)
    }

    private func updateRangeButton() {
        rangeButton?.title = "视野 \(Int((viewWidthMeters / 1000).rounded()))km"
    }

    @objc private func togglePlayback() {
        radarView.togglePlayback()
        updatePlayButton()
    }

    @objc private func relocate() {
        WeatherService.shared.requestPreciseLocation()
        statusLabel.stringValue = "查询中：正在获取系统定位…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.refreshCenter()
            self?.reloadRadar()
        }
    }

    private func locationHint() -> String {
        switch WeatherService.shared.locationState {
        case .unauthorized: return "未授权定位"
        case .locating: return "查询中"
        case .denied: return "定位未授权"
        case .ready: return "无可用位置"
        }
    }

    private func clearWeatherUI(frameMessage: String) {
        radarView.showsOverlay = false
        radarView.setFrames([], autoPlay: false)
        cloudView.clear()
        lastTrend = nil
        trendLabel.stringValue = "趋势：—"
        windLabel.stringValue = "风向：—"
        setFrameText(frameMessage)
        updatePlayButton()
    }

    private func refreshCenter() {
        guard mapEnabled else { return }
        // 云图中心 = 天气预报实际取数位置；没有授权位置就只显示状态，不画旧坐标。
        guard let place = WeatherService.shared.forecastPlace else {
            statusLabel.stringValue = "中心：\(locationHint()) · 底图：混合"
            radarView.setNeedsDisplay(radarView.bounds)
            cloudView.clear()
            return
        }
        let center = CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon)
        let lonScale = max(0.1, cos(place.lat * .pi / 180))
        let span = MKCoordinateSpan(
            latitudeDelta: viewWidthMeters / 110_540,
            longitudeDelta: viewWidthMeters / (111_320 * lonScale)
        )
        mapView.setRegion(MKCoordinateRegion(center: center, span: span), animated: false)

        // 视野宽度直接供 RadarImageView 按比例绘制雷达图与 5km 圈。
        radarView.visibleMeters = viewWidthMeters
        radarView.radiusMeters = 5000
        radarView.showsOverlay = true
        radarView.setNeedsDisplay(radarView.bounds)

        cloudView.center = center
        cloudView.visibleMeters = viewWidthMeters
        cloudView.refresh()

        let source = ProcessInfo.processInfo.environment["DA_WEATHER_LAT"] != nil ? "调试注入" : "系统定位"
        statusLabel.stringValue = String(
            format: "中心：%@ %.4f,%.4f（%@） · 底图：混合",
            place.name, place.lat, place.lon, source
        )
        daMapDebug(String(
            format: "da-map: center=%@ %.4f,%.4f width=%.0f",
            place.name, place.lat, place.lon, viewWidthMeters
        ))
    }

    private func reloadRadar() {
        // 云图关闭时只保留天气预报，不再请求雷达/云图。
        guard mapEnabled else { return }
        // 取数、外推和雷达瓦片都按同一个天气预报位置来，避免中心和图层错位。
        guard let place = WeatherService.shared.forecastPlace else {
            let hint = locationHint()
            clearWeatherUI(frameMessage: "帧：\(hint) · 来源 RainViewer")
            trendLabel.stringValue = "趋势：\(hint)"
            return
        }
        let center = CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon)
        setFrameText("帧：加载中… · 来源 RainViewer")
        RadarMapService.shared.loadTimeline { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let frames):
                daMapDebug("da-radar: timeline frames=\(frames.count)")
                self.loadImages(for: frames, center: center)
            case .failure(let error):
                self.setFrameText("雷达不可用：\(error.localizedDescription) · 来源 RainViewer")
            }
        }
        WeatherTrendService.shared.load(lat: place.lat, lon: place.lon) { [weak self] result in
            guard let self else { return }
            // 位置被撤掉后，晚到的响应不再写回界面。
            guard WeatherService.shared.forecastPlace != nil else { return }
            switch result {
            case .success(let trend):
                self.lastTrend = trend
                self.trendLabel.stringValue = "趋势：\(trend.precipitationText)"
                self.windLabel.stringValue = "风向：\(trend.windText)"
                self.appendExtrapolationIfNeeded()
            case .failure(let error):
                self.trendLabel.stringValue = "趋势暂不可用：\(error.localizedDescription)"
            }
        }
    }

    private func loadImages(for frames: [RadarFrame], center: CLLocationCoordinate2D) {
        let group = DispatchGroup()
        var loaded = [DisplayRadarFrame?](repeating: nil, count: frames.count)
        for (index, frame) in frames.enumerated() {
            group.enter()
            fetchRadarImage(frame: frame, center: center) { image in
                if let image {
                    loaded[index] = DisplayRadarFrame(
                        image: image,
                        time: frame.time,
                        kind: frame.kind
                    )
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self, WeatherService.shared.forecastPlace != nil else { return }
            let ordered = loaded.compactMap { $0 }.sorted { $0.time < $1.time }
            guard !ordered.isEmpty else {
                self.setFrameText("雷达图片不可用 · 来源 RainViewer")
                return
            }
            daMapDebug("da-radar: display frames=\(ordered.count)")
            self.radarView.setFrames(ordered, autoPlay: ordered.count > 1)
            self.updatePlayButton()
            self.appendExtrapolationIfNeeded()
        }
    }

    private func appendExtrapolationIfNeeded() {
        guard let trend = lastTrend else { return }
        if !radarView.frames.contains(where: { $0.kind == .extrapolated }),
           !radarView.frames.contains(where: { $0.kind == .nowcast }),
           let latest = radarView.frames.last(where: { $0.kind != .extrapolated }) {
            let extras = WeatherTrendService.extrapolatedFrames(from: latest, trend: trend)
            if !extras.isEmpty {
                daMapDebug("da-trend: appended radar extrapolation frames=\(extras.count)")
                radarView.appendFrames(extras)
            }
        }
        appendCloudExtrapolationIfNeeded()
        updatePlayButton()
    }

    private func appendCloudExtrapolationIfNeeded() {
        guard cloudEnabled, mapEnabled, let trend = lastTrend else { return }
        guard !cloudView.frames.contains(where: { $0.kind == .extrapolated }),
              let latest = cloudView.frames.last(where: { $0.kind == .observed }) else { return }
        let futureTimes = radarView.frames.filter { $0.kind != .past }.map { $0.time }
        let extras = WeatherTrendService.extrapolatedCloudFrames(
            from: latest,
            trend: trend,
            times: futureTimes
        )
        guard !extras.isEmpty else { return }
        daMapDebug("da-cloud: appended extrapolation frames=\(extras.count)")
        cloudView.appendFrames(extras)
        refreshTimeLabel()
    }

    private func fetchRadarImage(
        frame: RadarFrame,
        center: CLLocationCoordinate2D,
        completion: @escaping (NSImage?) -> Void
    ) {
        let url = frame.imageURL(lat: center.latitude, lon: center.longitude)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let file = base
            .appendingPathComponent("DesktopAssistant/weather-5km/rainviewer", isDirectory: true)
            .appendingPathComponent(
                String(
                    format: "%@_%.4f_%.4f.png",
                    frame.cacheKey, center.latitude, center.longitude
                )
            )
        if let cached = NSImage(contentsOf: file) {
            completion(cached)
            return
        }
        URLSession.shared.dataTask(with: url) { data, response, error in
            DispatchQueue.main.async {
                if let data,
                   (response as? HTTPURLResponse)?.statusCode == 200,
                   let image = NSImage(data: data) {
                    try? FileManager.default.createDirectory(
                        at: file.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try? data.write(to: file)
                    daMapDebug("da-radar: image bytes=\(data.count) path=\(frame.cacheKey)")
                    completion(image)
                } else {
                    daMapDebug("da-radar: image failed error=\(String(describing: error))")
                    completion(nil)
                }
            }
        }.resume()
    }

    /// 同步原右键菜单里的天气标题、当前天气和 18 小时预报。
    func updateWeather(_ service: WeatherService) {
        guard weatherHeaderLabel != nil else { return }
        switch service.locationState {
        case .unauthorized:
            weatherHeaderLabel.stringValue = "天气"
            weatherNowLabel.stringValue = "未授权定位 · 天气未显示"
            forecastRowView.update([])
            return
        case .locating:
            weatherHeaderLabel.stringValue = "天气"
            weatherNowLabel.stringValue = "查询中…"
            forecastRowView.update([])
            return
        case .denied:
            weatherHeaderLabel.stringValue = "天气"
            weatherNowLabel.stringValue = "位置未授权 · 天气未显示"
            forecastRowView.update([])
            return
        case .ready:
            break
        }

        weatherHeaderLabel.stringValue = service.place.map { "天气 · \($0.name)" } ?? "天气"
        guard let now = service.now else {
            weatherNowLabel.stringValue = service.lastError == nil ? "查询中…" : "天气暂不可用"
            forecastRowView.update([])
            return
        }
        let current = "\(weatherConditionText(code: now.code, windKmh: now.wind)) \(Int(now.temp.rounded()))°"
        let when = service.lastSuccess.map {
            DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short)
        } ?? ""
        weatherNowLabel.stringValue = "现在 \(current)　更新于 \(when)"

        let hourFormatter = DateFormatter()
        hourFormatter.dateFormat = "H时"
        hourFormatter.timeZone = service.displayTimeZone
        let hours = service.hourly.prefix(18).map {
            WeatherForecastRow.Hour(
                icon: weatherIconName(code: $0.code, windKmh: $0.wind),
                temp: Int($0.temp.rounded()),
                time: hourFormatter.string(from: $0.date)
            )
        }
        forecastRowView.update(Array(hours))
    }

    private func updateTimeline() {
        timelineView.frameCount = radarView.frames.count
        timelineView.position = radarView.timelinePosition
        timelineView.times = radarView.frames.map { $0.time }
        timelineView.setNeedsDisplay(timelineView.bounds)
    }

    private func updateFrameLabel(_ frame: DisplayRadarFrame, index: Int) {
        let total = radarView.frames.count
        setFrameText(String(
            format: "帧：%@ %@（%d/%d） · 来源 RainViewer",
            frame.kind.label,
            Self.clockFormatter.string(from: frame.time),
            index + 1,
            total
        ))
    }

    private func setFrameText(_ text: String) {
        currentFrameText = text
        refreshTimeLabel()
    }

    private func refreshTimeLabel() {
        var text = currentFrameText
        if cloudEnabled, let cloud = cloudView.currentFrame {
            let stamp = Self.clockFormatter.string(from: cloud.time)
            text += " · 云图 \(stamp) \(cloud.kind.label) NSMC FY-4B"
        }
        timeLabel.stringValue = text
    }

    private func updatePlayButton() {
        playButton.isEnabled = radarView.frames.count > 1
        playButton.title = radarView.isPlaying ? "暂停" : "播放"
    }

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
        radarView.pause()
        updatePlayButton()
    }
}
