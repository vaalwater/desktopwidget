// Tour 风格的自绘开关：引导页、设置面板共用。
//
// 用 CALayer 合成（与卡片同一套渲染路径），位置在 layout() 里按 isOn 计算，
// 避免 NSSwitch 在窗口显示后再改 state 时的视觉不同步，也保证各处开关尺寸一致。

import AppKit

/// Tour 风格的圆角滑动单选框：44×26 胶囊 + 滑动圆钮。
/// 完全用 CALayer 合成（与卡片同一套渲染路径），位置在 layout() 里按进度算，避免图层/约束不同步。
final class TourSwitch: NSControl {
    /// 开启用系统强调色，关闭用浅灰实色（面板整体浅色，不用动态色）。
    static let onColor = NSColor.controlAccentColor
    static let offColor = NSColor(calibratedWhite: 0.88, alpha: 1)

    private let trackLayer = CALayer()
    private let knobLayer = CALayer()

    /// 与 NSSwitch 一致的读写方式，便于调用方沿用 .state == .on 的写法。
    var state: NSControl.StateValue {
        get { isOn ? .on : .off }
        set { isOn = newValue == .on }
    }

    private var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            applyState(animated: window != nil)
        }
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = false

        trackLayer.cornerRadius = 13
        trackLayer.cornerCurve = .continuous
        trackLayer.backgroundColor = Self.offColor.cgColor

        knobLayer.cornerRadius = 11
        knobLayer.cornerCurve = .continuous
        knobLayer.backgroundColor = NSColor.white.cgColor
        knobLayer.shadowColor = NSColor.black.cgColor
        knobLayer.shadowOpacity = 0.18
        knobLayer.shadowRadius = 2.5
        knobLayer.shadowOffset = CGSize(width: 0, height: -1)

        layer?.addSublayer(trackLayer)
        layer?.addSublayer(knobLayer)
        applyState(animated: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 44, height: 26) }

    override var isEnabled: Bool {
        didSet { alphaValue = isEnabled ? 1 : 0.45 }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = CGRect(x: 0, y: (bounds.height - 26) / 2, width: bounds.width, height: 26)
        layoutKnob(progress: isOn ? 1 : 0)
        CATransaction.commit()
    }

    private func layoutKnob(progress: CGFloat) {
        let knobSize: CGFloat = 22
        let inset: CGFloat = 2
        let travel = max(0, trackLayer.frame.width - knobSize - inset * 2)
        knobLayer.frame = CGRect(
            x: trackLayer.frame.minX + inset + travel * progress,
            y: trackLayer.frame.minY + (26 - knobSize) / 2,
            width: knobSize,
            height: knobSize
        )
    }

    private func applyState(animated: Bool) {
        if trackLayer.frame.width <= 0 { trackLayer.frame = CGRect(x: 0, y: 0, width: 44, height: 26) }
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.18 : 0)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        trackLayer.backgroundColor = (isOn ? Self.onColor : Self.offColor).cgColor
        layoutKnob(progress: isOn ? 1 : 0)
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        state = (state == .on) ? .off : .on
        sendAction(action, to: target)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: isEnabled ? .pointingHand : .arrow)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilityValue() -> Any? { state == .on ? 1 : 0 }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        state = (state == .on) ? .off : .on
        sendAction(action, to: target)
        return true
    }
}

