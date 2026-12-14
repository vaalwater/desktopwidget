import SwiftUI
import MapKit
import Combine
import UIKit
import ImageIO

enum CloudLayerMode: String, CaseIterable, Identifiable {
    case radar
    case satellite
    var id: String { rawValue }
    var title: String { self == .radar ? "雷达" : "风云卫星" }
}

enum CloudFrameKind: String {
    case observed
    case forecast
    case extrapolated
}

/// 一帧云图：雷达用 RainViewer 的 path，卫星用 NSMC 的整幅图 URL。
struct CloudFrame: Identifiable {
    let id: String
    let time: Date
    let path: String?
    let imageURL: URL?
    let kind: CloudFrameKind
    /// 外推帧相对最新观测的位移（米，东/北为正）。
    var shiftEast: Double = 0
    var shiftNorth: Double = 0
}

/// RainViewer 时间轴：最近 5 帧实况 + 未来 6 帧雷达预报（和桌面版一致）。
@MainActor
final class RadarProvider: ObservableObject {
    static let shared = RadarProvider()

    @Published private(set) var frames: [CloudFrame] = []
    @Published private(set) var latest: CloudFrame?
    @Published private(set) var failed = false
    private var loading = false

    func load(center: CLLocationCoordinate2D) {
        guard !loading else { return }
        loading = true
        failed = false
        let url = URL(string: "https://api.rainviewer.com/public/weather-maps.json")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("DesktopAssistant-iOS", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let result: [CloudFrame] = {
                guard let data,
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let radar = root["radar"] as? [String: Any],
                      let host = root["host"] as? String else { return [] }
                func imageURL(_ path: String) -> URL? {
                    URL(string: "\(host)\(path)/512/7/\(center.latitude)/\(center.longitude)/2/1_1.png")
                }
                func make(_ list: [[String: Any]], kind: CloudFrameKind) -> [CloudFrame] {
                    list.compactMap { item in
                        guard let path = item["path"] as? String,
                              let stamp = item["time"] as? TimeInterval else { return nil }
                        let date = Date(timeIntervalSince1970: stamp)
                        return CloudFrame(id: "radar-\(stamp)", time: date, path: path,
                                          imageURL: imageURL(path), kind: kind)
                    }
                }
                let past = Array((radar["past"] as? [[String: Any]] ?? []).suffix(5))
                let nowcast = Array((radar["nowcast"] as? [[String: Any]] ?? []).prefix(6))
                var all = (make(past, kind: .observed) + make(nowcast, kind: .forecast))
                    .sorted { $0.time < $1.time }
                // RainViewer 没有 nowcast 时，用 10m 风把最后一帧平移，补出风向外推帧。
                if nowcast.isEmpty, let latest = all.last, let url = latest.imageURL,
                   let now = WeatherService.shared.now {
                    let dir = now.windDir * .pi / 180
                    for minutes in [10, 20, 30, 45, 60] {
                        let distance = min(15_000, max(500, now.wind / 3.6 * Double(minutes) * 60))
                        all.append(CloudFrame(
                            id: "radar-ex-\(minutes)",
                            time: latest.time.addingTimeInterval(Double(minutes) * 60),
                            path: latest.path,
                            imageURL: url,
                            kind: .extrapolated,
                            shiftEast: -sin(dir) * distance,
                            shiftNorth: -cos(dir) * distance
                        ))
                    }
                }
                return all
            }()
            Task { @MainActor in
                self?.loading = false
                if result.isEmpty {
                    self?.failed = true
                } else {
                    self?.frames = result
                    self?.latest = result.last(where: { $0.kind == .observed }) ?? result.last
                    self?.failed = false
                    for frame in result {
                        if let url = frame.imageURL {
                            RadarImageStore.shared.image(for: url) { _ in }
                        }
                    }
                }
            }
        }.resume()
    }
}

/// FY-4B：GCLR 与红外 C13 两张 XML 按 UTC 时次对齐，取最近 6 帧；
/// 再用当前 10m 风做 10/20/30/45/60 分钟的云系外推。图片按需下载、降采样后缓存。
@MainActor
final class FY4BProvider: ObservableObject {
    static let shared = FY4BProvider()

    @Published private(set) var frames: [CloudFrame] = []
    @Published private(set) var failed = false
    private var loading = false
    private let detailListURL = URL(string: "https://img.nsmc.org.cn/CLOUDIMAGE/FY4B/AGRI/GCLR/SEC/xml/FY4B-china-72h.xml")!
    private let irListURL = URL(string: "https://img.nsmc.org.cn/PORTAL/NSMC/XML/FY4B/FY4B_AGRI_IMG_REGI_COL_LBT_C13.xml")!

    func load() {
        guard !loading else { return }
        loading = true
        failed = false
        fetchXML(detailListURL) { [weak self] detail in
            Task { @MainActor in
                guard let self else { return }
                guard let detail else {
                    self.loading = false; self.failed = true
                    return
                }
                self.fetchXML(self.irListURL) { ir in
                    Task { @MainActor in
                        self.loading = false
                        guard let ir else { self.failed = true; return }
                        let base = Self.alignedFrames(detailXML: detail, irXML: ir)
                        guard !base.isEmpty else { self.failed = true; return }
                        self.frames = Self.extrapolated(base)
                        self.failed = false
                        // 先缓存 6 帧观测图，播放到对应时次时不再等下载。
                        for frame in base {
                            if let url = frame.imageURL {
                                SatelliteImageStore.shared.image(for: url) { _ in }
                            }
                        }
                    }
                }
            }
        }
    }

    nonisolated private func fetchXML(_ url: URL, completion: @escaping (String?) -> Void) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.nsmc.org.cn/", forHTTPHeaderField: "Referer")
        URLSession.shared.dataTask(with: request) { data, response, _ in
            guard let data,
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let xml = String(data: data, encoding: .utf8) else {
                completion(nil); return
            }
            completion(xml)
        }.resume()
    }

    private static func parse(_ xml: String) -> [CloudFrame] {
        let pattern = #"<image time="([^"]+)"[^>]*url="([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = xml as NSString
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        var out: [CloudFrame] = []
        for match in regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) {
            let timeText = ns.substring(with: match.range(at: 1))
                .replacingOccurrences(of: " (UTC)", with: "")
            let raw = ns.substring(with: match.range(at: 2))
            if raw.lowercased().contains("-thumb.jpg") { continue }
            let normalized = raw.hasPrefix("//") ? "https:" + raw : raw
            guard let url = URL(string: normalized), let time = formatter.date(from: timeText) else { continue }
            out.append(CloudFrame(id: "fy-\(time.timeIntervalSince1970)", time: time, path: nil,
                                  imageURL: url, kind: .observed))
        }
        return out.sorted { $0.time > $1.time }
    }

    private static func alignedFrames(detailXML: String, irXML: String, limit: Int = 6) -> [CloudFrame] {
        var irByMinute: [Int: URL] = [:]
        for f in parse(irXML) {
            if let url = f.imageURL { irByMinute[Int(f.time.timeIntervalSince1970 / 60)] = url }
        }
        var out: [CloudFrame] = []
        for detail in parse(detailXML) {
            guard out.count < limit,
                  let url = irByMinute[Int(detail.time.timeIntervalSince1970 / 60)] else { continue }
            out.append(CloudFrame(id: "fy-\(detail.time.timeIntervalSince1970)", time: detail.time,
                                  path: nil, imageURL: url, kind: .observed))
        }
        return out.sorted { $0.time < $1.time }
    }

    /// 没有官方云图外推，用风场平移最新一帧，只表达移动方向，不做定量预报。
    private static func extrapolated(_ base: [CloudFrame]) -> [CloudFrame] {
        guard let latest = base.last, let url = latest.imageURL,
              let now = WeatherService.shared.now else { return base }
        let dir = now.windDir * .pi / 180
        let speed = now.wind
        var out = base
        for minutes in [10, 20, 30, 45, 60] {
            let distance = min(15_000, max(500, speed / 3.6 * Double(minutes) * 60))
            let east = sin(dir + .pi) * distance
            let north = cos(dir + .pi) * distance
            out.append(CloudFrame(
                id: "fy-ex-\(minutes)",
                time: latest.time.addingTimeInterval(Double(minutes) * 60),
                path: nil,
                imageURL: url,
                kind: .extrapolated,
                shiftEast: east,
                shiftNorth: north
            ))
        }
        return out
    }
}

/// NSMC 整幅云图下载 + 云区掩膜 + 降采样；同一 URL 只处理一次。
final class SatelliteImageStore {
    static let shared = SatelliteImageStore()

    private let cache = NSCache<NSString, UIImage>()
    private var inFlight: [String: [(UIImage?) -> Void]] = [:]
    private let lock = NSLock()

    private init() {
        cache.countLimit = 24
        cache.totalCostLimit = 48 * 1024 * 1024
    }

    func image(for url: URL, completion: @escaping (UIImage?) -> Void) {
        let key = url.absoluteString
        if let hit = cache.object(forKey: key as NSString) {
            DispatchQueue.main.async { completion(hit) }
            return
        }
        lock.lock()
        inFlight[key, default: []].append(completion)
        let start = inFlight[key]?.count == 1
        lock.unlock()
        guard start else { return }

        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 25)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.nsmc.org.cn/", forHTTPHeaderField: "Referer")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self else { return }
            var decoded: UIImage?
            if let data, (response as? HTTPURLResponse)?.statusCode == 200 {
                decoded = Self.compose(data)
            }
            self.finish(key: key, image: decoded)
        }.resume()
    }

    private func finish(key: String, image: UIImage?) {
        if let image {
            let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
            cache.setObject(image, forKey: key as NSString, cost: cost)
        }
        lock.lock()
        let callbacks = inFlight.removeValue(forKey: key) ?? []
        lock.unlock()
        DispatchQueue.main.async {
            for callback in callbacks { callback(image) }
        }
    }

    private static func compose(_ data: Data) -> UIImage? {
        // 直接从压缩数据解码到 900px，避免 NSMC 原图整幅解码造成内存峰值。
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 900,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        for index in 0..<(width * height) {
            let p = index * 4
            let red = Double(pixels[p]), green = Double(pixels[p + 1]), blue = Double(pixels[p + 2])
            let weight = cloudWeight(r: pixels[p], g: pixels[p + 1], b: pixels[p + 2])
            if weight > 0.01 {
                // IR 原图的暗色地表色会让整片地图发黑，这里按云顶温度重新上色：
                // 冷云青白，强对流偏黄，alpha 只由云量决定。
                let warm = min(1.0, max(0.0, (red - green) / 80.0 + (blue < 140 ? 0.25 : 0.0)))
                pixels[p] = UInt8(clamping: Int((232 + 18 * warm).rounded()))
                pixels[p + 1] = UInt8(clamping: Int((240 - 18 * warm).rounded()))
                pixels[p + 2] = UInt8(clamping: Int((250 - 80 * warm).rounded()))
                pixels[p + 3] = UInt8(clamping: Int((255 * weight * 0.30).rounded()))
            } else {
                pixels[p + 3] = 0
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        return UIImage(cgImage: image)
    }

    /// 与桌面版一致：冷云青白、强对流黄红；IR 增强图里的地表色被过滤掉。
    private static func cloudWeight(r: UInt8, g: UInt8, b: UInt8) -> Double {
        let red = Double(r), green = Double(g), blue = Double(b)
        let maximum = max(red, green, blue)
        let minimum = min(red, green, blue)
        let luminance = (red + green + blue) / 3
        // 蓝紫偏多的像素是红外增强图里的晴空地/海面，不是云，直接剔掉。
        if blue > green + 22 { return 0 }
        if green > 165 && blue > 165 && red < 200 { return 0.95 }
        if red > 180 && green > 120 && blue < 170 { return 1.0 }
        if red > 190 && green < 140 && blue < 120 { return 1.0 }
        if luminance > 140 && maximum - minimum > 55 { return 0.70 }
        return 0
    }
}

final class RadarImageStore {
    static let shared = RadarImageStore()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 24
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    func image(for url: URL, completion: @escaping (UIImage?) -> Void) {
        let key = url.absoluteString
        if let hit = cache.object(forKey: key as NSString) {
            DispatchQueue.main.async { completion(hit) }
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, response, _ in
            var image: UIImage?
            if let data, (response as? HTTPURLResponse)?.statusCode == 200 {
                image = UIImage(data: data)
            }
            if let image {
                let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
                self?.cache.setObject(image, forKey: key as NSString, cost: cost)
            }
            DispatchQueue.main.async { completion(image) }
        }.resume()
    }
}

/// 240km 见方的雷达回波图，整帧平移比瓦片层更适合做外推，也少很多请求。
final class RadarImageOverlay: NSObject, MKOverlay {
    var canReplaceMapContent: Bool { false }
    let frame: CloudFrame
    let boundingMapRect: MKMapRect
    var coordinate: CLLocationCoordinate2D

    init(frame: CloudFrame, center: CLLocationCoordinate2D) {
        self.frame = frame
        self.coordinate = center
        let half = 120_000.0 * MKMapPointsPerMeterAtLatitude(center.latitude)
        let point = MKMapPoint(center)
        self.boundingMapRect = MKMapRect(x: point.x - half, y: point.y - half,
                                         width: half * 2, height: half * 2)
        super.init()
    }
}

final class RadarImageRenderer: MKOverlayRenderer {
    private let radar: RadarImageOverlay
    private var image: UIImage?

    init(overlay: RadarImageOverlay) {
        self.radar = overlay
        super.init(overlay: overlay)
        guard let url = overlay.frame.imageURL else { return }
        RadarImageStore.shared.image(for: url) { [weak self] image in
            guard let self, let image else { return }
            self.image = image
            self.setNeedsDisplay()
        }
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let image else { return }
        let ppm = MKMapPointsPerMeterAtLatitude(radar.coordinate.latitude)
        var shifted = radar.boundingMapRect
        shifted.origin.x += radar.frame.shiftEast * ppm
        shifted.origin.y -= radar.frame.shiftNorth * ppm
        UIGraphicsPushContext(context)
        image.draw(in: rect(for: shifted), blendMode: .normal, alpha: 0.72)
        UIGraphicsPopContext()
    }
}

final class SatelliteOverlay: NSObject, MKOverlay {
    var canReplaceMapContent: Bool { false }
    let frame: CloudFrame
    let boundingMapRect: MKMapRect
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 35, longitude: 105)
    }

    init(frame: CloudFrame) {
        self.frame = frame
        let nw = MKMapPoint(CLLocationCoordinate2D(latitude: 55, longitude: 70))
        let se = MKMapPoint(CLLocationCoordinate2D(latitude: 15, longitude: 140))
        self.boundingMapRect = MKMapRect(x: nw.x, y: nw.y,
                                        width: max(1, se.x - nw.x),
                                        height: max(1, se.y - nw.y))
        super.init()
    }
}

final class SatelliteOverlayRenderer: MKOverlayRenderer {
    private let satellite: SatelliteOverlay
    private var image: UIImage?

    init(overlay: SatelliteOverlay) {
        self.satellite = overlay
        super.init(overlay: overlay)
        guard let url = overlay.frame.imageURL else { return }
        SatelliteImageStore.shared.image(for: url) { [weak self] image in
            guard let self, let image else { return }
            self.image = image
            self.setNeedsDisplay()
        }
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let image else { return }
        var rect = self.rect(for: satellite.boundingMapRect)
        let ppm = MKMapPointsPerMeterAtLatitude(35)
        var shifted = satellite.boundingMapRect
        shifted.origin.x += satellite.frame.shiftEast * ppm
        shifted.origin.y -= satellite.frame.shiftNorth * ppm
        rect = self.rect(for: shifted)
        UIGraphicsPushContext(context)
        image.draw(in: rect, blendMode: .normal, alpha: 0.72)
        UIGraphicsPopContext()
    }
}

/// 云图弹层：MapKit 底图 + 雷达/风云卫星时间轴，顶部保留 12 小时预报。
struct CloudMapSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var radar = RadarProvider.shared
    @StateObject private var satellite = FY4BProvider.shared
    @ObservedObject private var env = EnvEngine.shared
    @State private var hours: [WeatherHour] = []
    @State private var mode: CloudLayerMode
    @State private var frameIndex = 0
    @State private var playing: Bool

    init() {
        let env = ProcessInfo.processInfo.environment
        _mode = State(initialValue: env["DA_IOS_CLOUD_LAYER"] == "satellite" ? .satellite : .radar)
        _playing = State(initialValue: env["DA_IOS_CLOUD_PAUSE"] != "1")
    }
    private let weather = WeatherService.shared
    private let forecastTimer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
    private let playTimer = Timer.publish(every: 1.2, on: .main, in: .common).autoconnect()

    private var coordinate: CLLocationCoordinate2D {
        if let place = weather.place {
            return CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon)
        }
        return CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)
    }

    private var title: String {
        weather.place?.name.isEmpty == false ? "云图 · \(weather.place!.name)" : "云图"
    }

    private var frames: [CloudFrame] {
        mode == .radar ? radar.frames : satellite.frames
    }

    private var currentFrame: CloudFrame? {
        frames.indices.contains(frameIndex) ? frames[frameIndex] : frames.last
    }

    private var currentKindLabel: String {
        guard let frame = currentFrame else { return "加载中" }
        let clock = Self.clockFormatter.string(from: frame.time)
        switch frame.kind {
        case .observed:
            return mode == .radar ? "实况 \(clock)" : "卫星观测 \(clock)"
        case .forecast:
            return "雷达预报 \(clock)"
        case .extrapolated:
            return mode == .radar ? "风向外推 \(clock)" : "云系外推 \(clock)"
        }
    }

    private var leadLabel: String {
        guard let frame = currentFrame, frame.kind != .observed,
              let base = frames.last(where: { $0.kind == .observed })?.time else { return "" }
        let minutes = Int((frame.time.timeIntervalSince(base) / 60).rounded())
        return minutes > 0 ? "+\(minutes) 分钟" : ""
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                RadarMapView(coordinate: coordinate, mode: mode, frame: currentFrame)
                    .ignoresSafeArea(edges: .bottom)

                VStack(spacing: 8) {
                    HourlyForecastCard(hours: hours, timeZone: weather.displayTimeZone)
                    Picker("图层", selection: $mode) {
                        ForEach(CloudLayerMode.allCases) { layer in
                            Text(layer.title).tag(layer)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: mode) { _, _ in
                        frameIndex = 0
                        playing = true
                        if mode == .satellite { satellite.load() }
                    }
                    HStack {
                        Spacer(minLength: 0)
                        windBadge
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)

                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        Button {
                            playing.toggle()
                        } label: {
                            Image(systemName: playing ? "pause.fill" : "play.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 30, height: 30)
                                .background(.white.opacity(0.14), in: Circle())
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(currentKindLabel)
                                .font(.caption2.monospacedDigit().weight(.semibold))
                            if !leadLabel.isEmpty {
                                Text(leadLabel)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                        }
                        Slider(
                            value: Binding(
                                get: { Double(min(frameIndex, max(frames.count - 1, 0))) },
                                set: { value in
                                    playing = false
                                    frameIndex = Int(value.rounded())
                                }
                            ),
                            in: 0...Double(max(frames.count - 1, 1)),
                            step: 1
                        )
                        .tint(.white.opacity(0.8))
                        Text("\(min(frameIndex + 1, max(frames.count, 1)))/\(max(frames.count, 1))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.6))
                    }

                    if mode == .radar {
                        legend(colorFrom: .green, colorTo: .red, text: "降雨回波：绿 → 红 由弱到强")
                    } else {
                        legend(colorFrom: .cyan, colorTo: .orange, text: "云顶亮温：青白 → 黄红 由薄到厚")
                    }

                    if (mode == .radar && radar.failed) || (mode == .satellite && satellite.failed) {
                        Text(mode == .radar ? "雷达回波暂时取不到，先显示底图。" : "风云卫星云图暂时取不到，先显示底图。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("数据来源：雷达 RainViewer · 风云 FY-4B/NSMC · 预报 Open-Meteo · 底图 Apple 地图")
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("历史帧之后按风场/雷达外推，只表示移动方向，不是定量预报。")
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.42))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .onAppear {
            radar.load(center: coordinate)
            satellite.load()
            hours = Array(weather.hourly.prefix(12))
            if hours.isEmpty { weather.refresh(force: true) }
        }
        .onDisappear { playing = false }
        .onReceive(forecastTimer) { _ in
            hours = Array(weather.hourly.prefix(12))
        }
        .onReceive(playTimer) { _ in
            guard playing, frames.count > 1 else { return }
            frameIndex = (min(frameIndex, frames.count - 1) + 1) % frames.count
        }
        .onChange(of: radar.frames.count) { _, count in
            if mode == .radar { frameIndex = 0; playing = count > 1 }
        }
        .onChange(of: satellite.frames.count) { _, count in
            if mode == .satellite { frameIndex = 0; playing = count > 1 }
        }
        .preferredColorScheme(.dark)
    }

    /// 云图上的实时风场标注：箭头指向风的去向，文字给出来向、风级与风速。
    private var windBadge: some View {
        HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(.white.opacity(0.10))
                    .frame(width: 22, height: 22)
                if env.windSummary.isEmpty {
                    Image(systemName: "wind")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color(red: 0.55, green: 0.88, blue: 0.98))
                        .rotationEffect(.degrees(env.windDirectionDeg + 180))
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(env.windSummary.isEmpty ? "风力 —" : env.windSummary)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.92))
                    .monospacedDigit()
                Text("风向 · 风力")
                    .font(.system(size: 8))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.5))
    }

    private func legend(colorFrom: Color, colorTo: Color, text: String) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(LinearGradient(colors: [colorFrom.opacity(0.7), .yellow, colorTo],
                                     startPoint: .leading, endPoint: .trailing))
                .frame(width: 12, height: 12)
            Text(text)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.85))
            Spacer()
        }
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f
    }()
}

/// 云图顶部的 12 小时预报：图标、温度曲线、整点时间，排版对齐桌面版天气弹窗。
private struct HourlyForecastCard: View {
    let hours: [WeatherHour]
    let timeZone: TimeZone

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("未来 12 小时")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                Spacer(minLength: 0)
                Text("Open-Meteo")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.45))
            }
            if hours.isEmpty {
                Text("天气预报加载中…")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, minHeight: 78)
            } else {
                HourlyForecastStrip(hours: hours, timeZone: timeZone)
                    .frame(height: 96)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct HourlyForecastStrip: View {
    let hours: [WeatherHour]
    let timeZone: TimeZone

    private var temps: [Double] { hours.map(\.temp) }
    private var minTemp: Double {
        let low = temps.min() ?? 0
        let high = temps.max() ?? 0
        return high - low < 2 ? low - 1 : low
    }
    private var maxTemp: Double {
        let low = temps.min() ?? 0
        let high = temps.max() ?? 0
        return high - low < 2 ? high + 1 : high
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(hours.count, 1)
            let cellW = geo.size.width / CGFloat(count)
            let curveTop: CGFloat = 38
            let curveBottom: CGFloat = 70
            let points = (0..<hours.count).map { i in
                let t = (hours[i].temp - minTemp) / max(maxTemp - minTemp, 0.01)
                return CGPoint(
                    x: cellW * (CGFloat(i) + 0.5),
                    y: curveBottom - CGFloat(t) * (curveBottom - curveTop)
                )
            }
            let line = smoothPath(points)

            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    guard !points.isEmpty else { return }
                    var fill = line
                    fill.addLine(to: CGPoint(x: points.last!.x, y: curveBottom + 2))
                    fill.addLine(to: CGPoint(x: points.first!.x, y: curveBottom + 2))
                    fill.closeSubpath()
                    context.fill(
                        fill,
                        with: .linearGradient(
                            Gradient(colors: [
                                Color(red: 1.00, green: 0.90, blue: 0.62).opacity(0.34),
                                Color(red: 0.72, green: 0.92, blue: 0.70).opacity(0.22),
                                Color(red: 1.00, green: 0.64, blue: 0.42).opacity(0.26),
                            ]),
                            startPoint: CGPoint(x: 0, y: curveTop),
                            endPoint: CGPoint(x: 0, y: curveBottom)
                        )
                    )
                    context.stroke(line, with: .color(.white.opacity(0.52)), lineWidth: 1.2)
                }

                ForEach(Array(hours.enumerated()), id: \.offset) { i, hour in
                    Image(systemName: hourSymbol(hour.code, wind: hour.wind))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(hourColor(hour.code, wind: hour.wind))
                        .frame(width: cellW, height: 18)
                        .position(x: cellW * (CGFloat(i) + 0.5), y: 10)
                }

                ForEach(Array(hours.enumerated()), id: \.offset) { i, hour in
                    Text("\(Int(hour.temp.rounded()))°")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.86))
                        .position(x: cellW * (CGFloat(i) + 0.5), y: max(21, points[i].y - 8))
                }

                ForEach(Array(hours.enumerated()), id: \.offset) { i, hour in
                    Text(hourLabel(hour.date))
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5))
                        .position(x: cellW * (CGFloat(i) + 0.5), y: 88)
                }
            }
        }
    }

    private func hourLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = timeZone
        formatter.dateFormat = "H时"
        return formatter.string(from: date)
    }

    private func hourSymbol(_ code: Int, wind: Double) -> String {
        if wind >= 38, code <= 3 { return "wind" }
        switch code {
        case 0, 1: return "sun.max.fill"
        case 2: return "cloud.sun.fill"
        case 3, 45, 48: return "cloud.fill"
        case 51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99:
            return "cloud.rain.fill"
        case 71, 73, 75, 77, 85, 86:
            return "cloud.snow.fill"
        default: return "cloud.sun.fill"
        }
    }

    private func hourColor(_ code: Int, wind: Double) -> Color {
        if wind >= 38, code <= 3 { return Color(red: 0.55, green: 0.85, blue: 0.95) }
        switch code {
        case 0, 1: return Color(red: 1.0, green: 0.84, blue: 0.40)
        case 2: return Color(red: 1.0, green: 0.88, blue: 0.58)
        case 3, 45, 48: return Color.white.opacity(0.76)
        case 51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99:
            return Color(red: 0.46, green: 0.78, blue: 1.0)
        case 71, 73, 75, 77, 85, 86:
            return Color(red: 0.84, green: 0.94, blue: 1.0)
        default: return Color(red: 1.0, green: 0.88, blue: 0.58)
        }
    }

    /// Catmull-Rom → 三次贝塞尔，曲线经过每个温度点。
    private func smoothPath(_ pts: [CGPoint]) -> Path {
        var path = Path()
        guard let first = pts.first else { return path }
        path.move(to: first)
        guard pts.count > 1 else { return path }
        for i in 0..<(pts.count - 1) {
            let p0 = i == 0 ? pts[i] : pts[i - 1]
            let p1 = pts[i]
            let p2 = pts[i + 1]
            let p3 = i + 2 < pts.count ? pts[i + 2] : p2
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
        return path
    }
}

private struct RadarMapView: UIViewRepresentable {
    var coordinate: CLLocationCoordinate2D
    var mode: CloudLayerMode
    var frame: CloudFrame?

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.overrideUserInterfaceStyle = .dark
        map.mapType = .mutedStandard
        map.isPitchEnabled = false
        map.showsCompass = false
        map.showsScale = true
        map.pointOfInterestFilter = .excludingAll
        map.delegate = context.coordinator
        map.setRegion(region(for: mode), animated: false)
        let pin = MKPointAnnotation()
        pin.coordinate = coordinate
        pin.title = WeatherService.shared.place?.name ?? "当前位置"
        map.addAnnotation(pin)
        context.coordinator.mode = mode
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.mode != mode {
            coordinator.mode = mode
            if let old = coordinator.overlay { map.removeOverlay(old) }
            coordinator.overlay = nil
            coordinator.path = nil
            coordinator.satelliteID = nil
            map.setRegion(region(for: mode), animated: true)
        }
        switch mode {
        case .radar:
            guard let frame, frame.imageURL != nil else { return }
            if coordinator.path == frame.id, coordinator.overlay != nil { return }
            if let old = coordinator.overlay { map.removeOverlay(old) }
            coordinator.overlay = nil
            let overlay = RadarImageOverlay(frame: frame, center: coordinate)
            map.addOverlay(overlay, level: .aboveRoads)
            coordinator.overlay = overlay
            coordinator.path = frame.id
        case .satellite:
            guard let frame else { return }
            if coordinator.satelliteID == frame.id, coordinator.overlay != nil { return }
            if let old = coordinator.overlay { map.removeOverlay(old) }
            coordinator.overlay = nil
            let overlay = SatelliteOverlay(frame: frame)
            map.addOverlay(overlay, level: .aboveLabels)
            coordinator.overlay = overlay
            coordinator.satelliteID = frame.id
        }
    }

    private func region(for mode: CloudLayerMode) -> MKCoordinateRegion {
        switch mode {
        case .radar:
            return MKCoordinateRegion(center: coordinate,
                                      span: MKCoordinateSpan(latitudeDelta: 3.4, longitudeDelta: 3.4))
        case .satellite:
            return MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 35, longitude: 105),
                                      span: MKCoordinateSpan(latitudeDelta: 40, longitudeDelta: 58))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var overlay: MKOverlay?
        var path: String?
        var satelliteID: String?
        var mode: CloudLayerMode?

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let satellite = overlay as? SatelliteOverlay {
                return SatelliteOverlayRenderer(overlay: satellite)
            }
            if let radar = overlay as? RadarImageOverlay {
                return RadarImageRenderer(overlay: radar)
            }
            guard let tile = overlay as? MKTileOverlay else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKTileOverlayRenderer(tileOverlay: tile)
            renderer.alpha = 0.72
            return renderer
        }
    }
}
