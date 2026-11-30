// 菜单里的 12 小时预报：一行横向排开——
// 上：彩色天气贴图图标；中：温度曲线（面积渐变 + 点上方温度）；下：整点时间。
// 左侧留出与菜单文字同宽的缩进，和上下条目对齐。

import AppKit

final class WeatherForecastRow: NSView {
    struct Hour {
        var icon: String
        var temp: Int
        var time: String
    }

    // 与菜单里「现在 晴 …」那一行的标题文字左缘对齐（标题文字从约 21pt 起）。
    private static let leftInset: CGFloat = 16
    private static let rightInset: CGFloat = 10
    private static let rowHeight: CGFloat = 96
    private static let iconSide: CGFloat = 20

    private var hours: [Hour] = []
    private var iconCache: [String: NSImage] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        frame.size = NSSize(width: 12 * 27 + Self.leftInset + Self.rightInset, height: Self.rowHeight)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 菜单项视图不该抢鼠标。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ hours: [Hour]) {
        self.hours = hours
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard !hours.isEmpty else { return }

        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let contentW = bounds.width - Self.leftInset - Self.rightInset
        let cellW = contentW / CGFloat(max(1, hours.count))

        let iconBottom: CGFloat = bounds.height - 22
        // 时间标签与曲线上下都留出空白，不再贴着曲线和菜单下沿。
        let timeBottom: CGFloat = 5
        let curveBottom: CGFloat = 24
        let curveTop: CGFloat = bounds.height - 42

        let temps = hours.map { CGFloat($0.temp) }
        var minT = temps.min() ?? 0
        var maxT = temps.max() ?? 0
        if maxT - minT < 2 {
            minT -= 1
            maxT += 1
        }

        var points: [NSPoint] = []
        for (i, hour) in hours.enumerated() {
            let x = Self.leftInset + cellW * (CGFloat(i) + 0.5)
            let t = (CGFloat(hour.temp) - minT) / (maxT - minT)
            let y = curveBottom + t * (curveTop - curveBottom)
            points.append(NSPoint(x: x, y: y))
        }

        // 1. 面积渐变
        let line = smoothedPath(points)
        let fill = line.copy() as! NSBezierPath
        fill.line(to: NSPoint(x: points.last!.x, y: curveBottom))
        fill.line(to: NSPoint(x: points.first!.x, y: curveBottom))
        fill.close()

        let alpha: CGFloat = dark ? 0.38 : 0.65
        let stops: [NSColor] = [
            NSColor(calibratedRed: 1.00, green: 0.90, blue: 0.62, alpha: alpha),
            NSColor(calibratedRed: 0.72, green: 0.92, blue: 0.70, alpha: alpha),
            NSColor(calibratedRed: 0.99, green: 0.76, blue: 0.82, alpha: alpha),
            NSColor(calibratedRed: 1.00, green: 0.64, blue: 0.42, alpha: alpha),
        ]
        if let gradient = NSGradient(colors: stops) {
            gradient.draw(in: fill, angle: 0)
        }

        // 2. 曲线
        let lineColor = dark
            ? NSColor(calibratedWhite: 1.0, alpha: 0.55)
            : NSColor(calibratedWhite: 0.30, alpha: 0.55)
        lineColor.setStroke()
        line.lineWidth = 1.3
        line.stroke()

        // 3. 图标
        for (i, hour) in hours.enumerated() {
            let x = Self.leftInset + cellW * CGFloat(i)
            let iconRect = NSRect(
                x: x + (cellW - Self.iconSide) / 2,
                y: iconBottom,
                width: Self.iconSide,
                height: Self.iconSide
            )
            if let image = icon(named: hour.icon) {
                image.draw(
                    in: iconRect,
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0
                )
            }
        }

        // 4. 温度（点的上方）
        let tempAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ]
        for (i, hour) in hours.enumerated() {
            let centerX = Self.leftInset + cellW * (CGFloat(i) + 0.5)
            let text = "\(hour.temp)°"
            let size = text.size(withAttributes: tempAttrs)
            text.draw(
                at: NSPoint(x: centerX - size.width / 2, y: points[i].y + 4),
                withAttributes: tempAttrs
            )
        }

        // 5. 时间（曲线下方）
        let timeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        for (i, hour) in hours.enumerated() {
            let centerX = Self.leftInset + cellW * (CGFloat(i) + 0.5)
            let size = hour.time.size(withAttributes: timeAttrs)
            hour.time.draw(
                at: NSPoint(x: centerX - size.width / 2, y: timeBottom),
                withAttributes: timeAttrs
            )
        }
    }

    /// Catmull-Rom → 三次贝塞尔，曲线经过每个温度点。
    private func smoothedPath(_ points: [NSPoint]) -> NSBezierPath {
        let path = NSBezierPath()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 1 else { return path }
        for i in 0..<(points.count - 1) {
            let p0 = i == 0 ? points[i] : points[i - 1]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = (i + 2 < points.count) ? points[i + 2] : p2
            let c1 = NSPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = NSPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.curve(to: p2, controlPoint1: c1, controlPoint2: c2)
        }
        return path
    }

    private func icon(named name: String) -> NSImage? {
        if let cached = iconCache[name] { return cached }
        guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "weather"),
              let image = NSImage(contentsOf: url) else {
            return nil
        }
        iconCache[name] = image
        return image
    }
}
