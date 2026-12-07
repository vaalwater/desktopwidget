// 球面上的天气文字层：上行是当前天气 + 温度（横向并排），
// 下行是下一次天气变动（「x分钟后会小雨」这种整句）；无变动时不显示。
// 只做展示，不接收鼠标事件（整个窗口本来就点击穿透）。

import AppKit

final class WeatherOverlay: NSView {
    /// 点天气主行（天气 + 温度）打开 5km 云图；其它区域仍穿透给 BallView。
    var onWeatherTap: (() -> Void)?

    private let conditionLabel = NSTextField(labelWithString: "")
    private let tempLabel = NSTextField(labelWithString: "")
    private let nextConditionLabel = NSTextField(labelWithString: "")
    /// 有音乐行时整体下移，给上方「曲名 + 按钮」让位。
    private var musicMode = false
    private let musicShift: CGFloat = 18

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        // 主：天气 + 温度，同一行。
        configure(conditionLabel, size: 28, weight: .semibold, alpha: 0.96)
        configure(tempLabel, size: 20, weight: .medium, alpha: 0.92)
        // 次：下一次天气变动，整句一行、更淡更小。
        configure(nextConditionLabel, size: 11, weight: .regular, alpha: 0.55)

        addSubview(conditionLabel)
        addSubview(tempLabel)
        addSubview(nextConditionLabel)
        layoutLabels()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 只有天气主行（含温度）吃点击；次行与空白仍交回 BallView 处理拖拽 / 弹菜单。
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        let hitRect = conditionLabel.frame.union(tempLabel.frame).insetBy(dx: -8, dy: -10)
        return hitRect.contains(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        onWeatherTap?()
    }

    /// 天气主行自己收掉 mouseUp，避免事件落到 BallView 再触发右键菜单。
    override func mouseUp(with event: NSEvent) {}

    private func configure(_ label: NSTextField, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat) {
        label.font = NSFont.systemFont(ofSize: size, weight: weight)
        label.textColor = NSColor(calibratedWhite: 1.0, alpha: alpha)
        label.alignment = .center
        label.maximumNumberOfLines = 1
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(calibratedWhite: 0.0, alpha: 0.55)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        label.shadow = shadow
    }

    /// 两行各自横向居中：同一行的两个 label 共用一个中线。
    private func layoutLabels() {
        let w = bounds.width
        let h = bounds.height

        let primaryGap: CGFloat = 8
        let baseY = h * 0.50 - (musicMode ? musicShift : 0)

        layoutRow(
            [conditionLabel, tempLabel],
            gap: primaryGap,
            baselineY: baseY,
            in: w
        )
        // 第二排整句居中，紧贴上排下方。
        layoutRow(
            [nextConditionLabel],
            gap: 0,
            baselineY: baseY - 20,
            in: w
        )
    }

    func setMusicMode(_ on: Bool) {
        guard musicMode != on else { return }
        musicMode = on
        layoutLabels()
    }

    private func layoutRow(_ labels: [NSTextField], gap: CGFloat, baselineY: CGFloat, in width: CGFloat) {
        for label in labels { label.sizeToFit() }
        let heights = labels.map { $0.frame.height }
        let rowHeight = heights.max() ?? 0
        let widths = labels.map { $0.frame.width }
        let total = widths.reduce(0, +) + gap * CGFloat(max(0, labels.count - 1))
        var x = (width - total) / 2
        for (i, label) in labels.enumerated() {
            label.frame = NSRect(
                x: x,
                y: baselineY + (rowHeight - heights[i]) / 2,
                width: widths[i],
                height: heights[i]
            )
            x += widths[i] + gap
        }
    }

    override func layout() {
        super.layout()
        layoutLabels()
    }

    /// 90 分钟内直接显示分钟；90–120 分钟显示「x小时x分钟」；超过 2 小时只显示小时数。
    private static func durationText(_ minutes: Int) -> String {
        if minutes <= 90 { return "\(minutes)分钟" }
        let hours = minutes / 60
        if minutes > 120 { return "\(hours)小时" }
        let rest = minutes % 60
        return rest == 0 ? "\(hours)小时" : "\(hours)小时\(rest)分钟"
    }

    func update(state: WeatherLocationState, now: WeatherNow?, change: WeatherChange?, failed: Bool) {
        switch state {
        case .unauthorized, .denied:
            // 没给定位权限就不显示任何天气信息。
            conditionLabel.stringValue = ""
            tempLabel.stringValue = ""
            nextConditionLabel.stringValue = ""
            layoutLabels()
            return
        case .locating:
            conditionLabel.stringValue = "查询中"
            tempLabel.stringValue = ""
            nextConditionLabel.stringValue = ""
            layoutLabels()
            return
        case .ready:
            break
        }
        guard let now else {
            conditionLabel.stringValue = failed ? "天气—" : "…"
            tempLabel.stringValue = ""
            nextConditionLabel.stringValue = ""
            layoutLabels()
            return
        }
        conditionLabel.stringValue = weatherConditionText(code: now.code, windKmh: now.wind)
        tempLabel.stringValue = "\(Int(now.temp.rounded()))°"
        if let change {
            nextConditionLabel.stringValue = "\(Self.durationText(change.minutes))后会\(weatherConditionText(code: change.code))"
        } else {
            nextConditionLabel.stringValue = ""
        }
        layoutLabels()
    }
}
