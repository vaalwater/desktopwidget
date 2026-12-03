import AppKit
import CoreGraphics

// MARK: - 运动驱动层

/// 让目标窗口里的内容移动。滚动事件、键盘、拖拽只是不同实现。
protocol LongCaptureMotionDriver {
    /// dx/dy 是期望的画面内容位移（负数 = 内容向左/向上）。
    func move(dx: Int, dy: Int)
}

/// 滚轮驱动：适合普通网页和原生滚动视图。
final class WheelMotionDriver: LongCaptureMotionDriver {
    private let window: PickerWindow
    /// 滚轮事件落点；窗口中心可能被其他窗口盖住，默认用无遮挡点。
    private let pointer: CGPoint
    private let passThrough: (Bool) -> Void

    init(window: PickerWindow, pointer: CGPoint? = nil, passThrough: @escaping (Bool) -> Void) {
        self.window = window
        self.pointer = pointer ?? CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        self.passThrough = passThrough
    }

    func move(dx: Int, dy: Int) {
        passThrough(true)
        defer { passThrough(false) }
        if let app = NSRunningApplication(processIdentifier: window.pid) {
            app.activate(options: [.activateAllWindows])
        }
        usleep(300_000)
        let original = NSEvent.mouseLocation
        CGWarpMouseCursorPosition(pointer)
        usleep(80_000)
        Self.post(dx: dx, dy: dy, at: pointer)
        usleep(1_200_000)
        CGWarpMouseCursorPosition(ScreenshotGeometry.cgPoint(fromAppKit: original))
    }

    private static func post(dx: Int, dy: Int, at point: CGPoint) {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        if dx != 0 {
            guard let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel,
                wheelCount: 2, wheel1: 0, wheel2: Int32(dx), wheel3: 0
            ) else { return }
            event.location = point
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(dx))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dx))
            event.post(tap: .cghidEventTap)
            usleep(120_000)
            return
        }
        let steps = 12
        let step = dy / steps
        func post(_ phase: Int64, _ value: Int32) {
            guard let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel,
                wheelCount: 1, wheel1: value, wheel2: 0, wheel3: 0
            ) else { return }
            event.location = point
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(value))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(value))
            event.post(tap: .cghidEventTap)
            usleep(phase == 1 ? 40_000 : 30_000)
        }
        post(1, 0)
        for _ in 0..<steps { post(2, Int32(step)) }
        post(4, 0)
        usleep(120_000)
    }
}

/// 拖拽驱动：专门处理 Canvas 画布、地图、设计软件等没有滚动事件的页面。
final class DragMotionDriver: LongCaptureMotionDriver {
    private let window: PickerWindow
    /// 拖拽起点；避开被遮挡区域，避免把别的窗口拖走。
    private let pointer: CGPoint
    private let passThrough: (Bool) -> Void

    init(window: PickerWindow, pointer: CGPoint? = nil, passThrough: @escaping (Bool) -> Void) {
        self.window = window
        self.pointer = pointer ?? CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        self.passThrough = passThrough
    }

    func move(dx: Int, dy: Int) {
        guard abs(dx) >= 8 || abs(dy) >= 8 else { return }
        passThrough(true)
        defer { passThrough(false) }
        if let app = NSRunningApplication(processIdentifier: window.pid) {
            app.activate(options: [.activateAllWindows])
        }
        usleep(250_000)
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        let start = pointer
        let steps = 14
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(60_000)
        CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(80_000)
        for i in 1...steps {
            let p = CGPoint(
                x: start.x + CGFloat(dx) * CGFloat(i) / CGFloat(steps),
                y: start.y + CGFloat(dy) * CGFloat(i) / CGFloat(steps)
            )
            CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            usleep(28_000)
        }
        let end = CGPoint(x: start.x + CGFloat(dx), y: start.y + CGFloat(dy))
        CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(900_000)
    }
}

// MARK: - 稳定检测

/// 连续采样，画面在阈值内不再变化才允许拼接。
enum SettleDetector {
    static func wait(
        timeout: TimeInterval = 1.6,
        interval: TimeInterval = 0.09,
        capture: () -> CGImage?,
        equal: (CGImage, CGImage) -> Bool
    ) -> CGImage? {
        guard var previous = capture() else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            usleep(useconds_t(interval * 1_000_000))
            guard let next = capture() else { return previous }
            if equal(previous, next) { return next }
            previous = next
        }
        return previous
    }
}
