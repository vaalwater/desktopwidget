// 球面上的天气文字层：上行是当前天气 + 温度（横向并排），下行是下一小时的天气 + 温度（左右并排，不显示时刻）。
// 只做展示，不接收鼠标事件（整个窗口本来就点击穿透）。

import AppKit

final class WeatherOverlay: NSView {
    private let conditionLabel = NSTextField(labelWithString: "")
    private let tempLabel = NSTextField(labelWithString: "")
    private let nextConditionLabel = NSTextField(labelWithString: "")
    private let nextTempLabel = NSTextField(labelWithString: "")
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
        // 次：下一小时，同一行、更淡更小。
        configure(nextConditionLabel, size: 10, weight: .regular, alpha: 0.55)
        configure(nextTempLabel, size: 10, weight: .regular, alpha: 0.55)

        addSubview(conditionLabel)
        addSubview(tempLabel)
        addSubview(nextConditionLabel)
        addSubview(nextTempLabel)
        layoutLabels()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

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
        let secondaryGap: CGFloat = 5
        let baseY = h * 0.50 - (musicMode ? musicShift : 0)

        layoutRow(
            [conditionLabel, tempLabel],
            gap: primaryGap,
            baselineY: baseY,
            in: w
        )
        layoutRow(
            [nextConditionLabel, nextTempLabel],
            gap: secondaryGap,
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

    func update(now: WeatherNow?, next: WeatherHour?, failed: Bool) {
        guard let now else {
            conditionLabel.stringValue = failed ? "天气—" : "…"
            tempLabel.stringValue = ""
            nextConditionLabel.stringValue = ""
            nextTempLabel.stringValue = ""
            layoutLabels()
            return
        }
        conditionLabel.stringValue = weatherConditionText(code: now.code, windKmh: now.wind)
        tempLabel.stringValue = "\(Int(now.temp.rounded()))°"
        if let next {
            nextConditionLabel.stringValue = weatherConditionText(code: next.code, windKmh: next.wind)
            nextTempLabel.stringValue = "\(Int(next.temp.rounded()))°"
        } else {
            nextConditionLabel.stringValue = ""
            nextTempLabel.stringValue = ""
        }
        layoutLabels()
    }
}
