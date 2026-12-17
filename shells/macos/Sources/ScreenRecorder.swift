// 屏幕录制：矩形选区 → 框内录制 + 右下角计时 → Esc 结束 → 视频预览。
//
// 和截屏一样属于 macOS 壳的系统集成能力（选区覆盖窗 / TCC 权限 / ScreenCaptureKit /
// AVAssetWriter / AVPlayer 预览），core 不参与。全部逻辑集中在本文件，避免和截屏模块耦合。

import AppKit
import AVFoundation
import AVKit
import Carbon.HIToolbox
import CoreMedia
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - 时间 / 存储

enum RecordingTime {
    /// 00:12 / 1:02:03
    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}

enum RecordingStorage {
    /// 录屏是「看完即弃」的临时文件：放缓存目录，预览窗口关闭就删除。
    static var directory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("仔坞Docklet录屏", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 启动时清理上次异常退出遗留的临时录屏。
    static func purgeStaleFiles() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension.lowercased() == "mp4" {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            if let date = values?.contentModificationDate, Date().timeIntervalSince(date) < 3600 { continue }
            try? fm.removeItem(at: file)
        }
    }

    static func filename() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "录屏 \(formatter.string(from: Date())).mp4"
    }
}

extension NSScreen {
    /// 当前屏幕对应的 CGDirectDisplayID（ScreenCaptureKit 用）。
    var daDisplayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (deviceDescription[key] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }
}

// MARK: - 选区覆盖层

final class RecordingSelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class RecordingSelectionView: NSView {
    weak var overlay: RecordingSelectionOverlay?
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func draw(_ dirtyRect: NSRect) {
        overlay?.draw(in: self)
    }

    override func mouseDown(with event: NSEvent) {
        overlay?.mouseDown(at: NSEvent.mouseLocation)
    }

    override func mouseDragged(with event: NSEvent) {
        overlay?.mouseDragged(to: NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        overlay?.mouseUp(at: NSEvent.mouseLocation)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            overlay?.cancel()
        } else {
            super.keyDown(with: event)
        }
    }
}

/// 全屏覆盖层：拖动画出录制区域（全局 AppKit 坐标），Esc 取消。
final class RecordingSelectionOverlay {
    var onRect: ((NSRect) -> Void)?
    var onCancel: (() -> Void)?

    private var windows: [RecordingSelectionWindow] = []
    private var views: [RecordingSelectionView] = []
    private let hintScreen: NSScreen
    private var dragOrigin: NSPoint?
    private var selection: NSRect = .zero
    private var finished = false
    private var keyMonitor: Any?

    init() {
        hintScreen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        for screen in NSScreen.screens {
            let window = RecordingSelectionWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.acceptsMouseMovedEvents = true

            let view = RecordingSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.overlay = self
            window.contentView = view
            window.setFrame(screen.frame, display: true)
            windows.append(window)
            views.append(view)
        }

        let keyWindow = windows.first { $0.frame == hintScreen.frame } ?? windows.first
        keyWindow?.makeKeyAndOrderFront(nil)
        if let view = keyWindow?.contentView {
            keyWindow?.makeFirstResponder(view)
        }
        for window in windows where window != keyWindow {
            window.orderFrontRegardless()
        }
        refresh()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape) {
                self?.cancel()
                return nil
            }
            return event
        }
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        closeOverlays()
        onCancel?()
    }

    // MARK: 输入

    private func normalizedSelection(_ a: NSPoint, _ b: NSPoint) -> NSRect {
        NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    func mouseDown(at point: NSPoint) {
        guard !finished else { return }
        dragOrigin = point
        selection = .zero
        refresh()
    }

    func mouseDragged(to point: NSPoint) {
        guard !finished, let origin = dragOrigin else { return }
        selection = normalizedSelection(origin, point)
        refresh()
    }

    func mouseUp(at point: NSPoint) {
        guard !finished, let origin = dragOrigin else { return }
        dragOrigin = nil
        selection = normalizedSelection(origin, point)
        guard selection.width >= 30, selection.height >= 20 else {
            selection = .zero
            refresh()
            return
        }
        // 选区必须落在某块屏幕内，超出部分按选区中心所在屏幕裁掉。
        let target = NSScreen.screens.first { $0.frame.intersects(selection) }
            ?? hintScreen
        let clipped = selection.intersection(target.frame)
        guard clipped.width >= 30, clipped.height >= 20 else {
            selection = .zero
            refresh()
            return
        }
        finished = true
        closeOverlays()
        onRect?(clipped)
    }

    private func closeOverlays() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        views.removeAll()
    }

    private func refresh() {
        for view in views { view.needsDisplay = true }
    }

    // MARK: 绘制

    private func localSelection(for view: RecordingSelectionView) -> NSRect {
        guard let window = view.window, selection.width > 0, selection.height > 0 else { return .zero }
        return NSRect(
            x: selection.minX - window.frame.minX,
            y: selection.minY - window.frame.minY,
            width: selection.width,
            height: selection.height
        )
    }

    func draw(in view: RecordingSelectionView) {
        let dim = NSColor.black.withAlphaComponent(0.28)
        let local = localSelection(for: view)

        if local.width <= 0 || local.height <= 0 {
            dim.setFill()
            NSBezierPath(rect: view.bounds).fill()
        } else {
            let b = view.bounds
            let pieces = [
                NSRect(x: 0, y: 0, width: b.width, height: max(0, local.minY)),
                NSRect(x: 0, y: local.maxY, width: b.width, height: max(0, b.maxY - local.maxY)),
                NSRect(x: 0, y: local.minY, width: max(0, local.minX), height: local.height),
                NSRect(x: local.maxX, y: local.minY, width: max(0, b.maxX - local.maxX), height: local.height),
            ]
            dim.setFill()
            for piece in pieces where piece.width > 0 && piece.height > 0 {
                NSBezierPath(rect: piece).fill()
            }
        }

        if local.width > 0, local.height > 0 {
            // 选中区域加亮，区分「框内」与「框外」。
            NSColor.white.withAlphaComponent(0.06).setFill()
            NSBezierPath(rect: local).fill()

            NSColor.systemBlue.withAlphaComponent(0.95).setStroke()
            let border = NSBezierPath(rect: local.insetBy(dx: 1, dy: 1))
            border.lineWidth = 2
            border.stroke()

            // 选区右下角显示尺寸。
            let sizeText = "\(Int(selection.width)) × \(Int(selection.height))"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white,
            ]
            let textSize = (sizeText as NSString).size(withAttributes: attrs)
            let pad: CGFloat = 6
            let tagRect = NSRect(
                x: local.maxX - textSize.width - pad * 2 - 4,
                y: local.minY + 4,
                width: textSize.width + pad * 2,
                height: textSize.height + pad
            )
            if view.bounds.contains(tagRect.origin) {
                NSColor.black.withAlphaComponent(0.72).setFill()
                NSBezierPath(roundedRect: tagRect, xRadius: 5, yRadius: 5).fill()
                (sizeText as NSString).draw(
                    at: NSPoint(x: tagRect.minX + pad, y: tagRect.minY + pad / 2 + 1),
                    withAttributes: attrs
                )
            }
        }

        // 提示文字（只在鼠标所在屏幕顶部显示一次）。
        if view.window?.frame == hintScreen.frame {
            let hint = dragOrigin == nil ? "拖动框选录屏区域 · Esc 取消" : "松开开始录制 · Esc 取消"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 15, weight: .medium),
                .foregroundColor: NSColor.white,
            ]
            let size = (hint as NSString).size(withAttributes: attrs)
            let rect = NSRect(
                x: (view.bounds.width - size.width) / 2 - 16,
                y: view.bounds.midY - size.height / 2 - 9,
                width: size.width + 32,
                height: size.height + 18
            )
            NSColor.black.withAlphaComponent(0.62).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
            (hint as NSString).draw(
                at: NSPoint(x: rect.minX + 16, y: rect.minY + 9),
                withAttributes: attrs
            )
        }
    }
}

// MARK: - 录制中的边框 HUD（右下角计时）

// 录制边框面板：不激活 App 的浮动面板，框外白边可拖动，右下角计时 + 「Esc 停止」。
final class RecordingFramePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class RecordingFrameView: NSView {
    var elapsed: TimeInterval = 0 {
        didSet { needsDisplay = true }
    }
    var blinkOn = true {
        didSet { needsDisplay = true }
    }
    /// 录制区域（视图坐标，原点左下）。
    var captureRect: NSRect = .zero {
        didSet {
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }
    /// 框外半透明白边宽度，也是唯一的拖动热区。
    var ringWidth: CGFloat = 12
    var handleMargin: CGFloat = 16
    /// 当前录制区域（全局 AppKit 坐标）。
    var globalRect: NSRect = .zero

    var onStop: (() -> Void)?
    /// 拖动过程中实时回调，用于把面板跟着走动（不触发采集变更）。
    var onLiveRectChange: ((NSRect) -> Void)?
    /// 拖动结束、位置真正变化时回调。
    var onRegionChanged: ((NSRect) -> Void)?

    private var dragStart: NSPoint = .zero
    private var dragStartRect: NSRect = .zero
    private var dragging = false

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    /// 首次点击（App 未激活时）也要落到边框上，否则点「Esc 停止」无效。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: 布局

    private var timeFont: NSFont { .monospacedDigitSystemFont(ofSize: 14, weight: .semibold) }
    private var escFont: NSFont { .systemFont(ofSize: 11, weight: .medium) }

    private var pillRect: NSRect {
        let timeText = RecordingTime.format(elapsed)
        let timeSize = (timeText as NSString).size(withAttributes: [.font: timeFont])
        let escText = "Esc 停止"
        let escSize = (escText as NSString).size(withAttributes: [.font: escFont])
        let padX: CGFloat = 10
        let gap: CGFloat = 8
        let dot: CGFloat = 7
        let width = padX + escSize.width + gap + dot + 5 + timeSize.width + padX
        let height = max(timeSize.height, escSize.height) + 9
        return NSRect(
            x: captureRect.maxX - 10 - width,
            y: captureRect.minY + 10,
            width: width,
            height: height
        )
    }

    private var escLabelRect: NSRect {
        let pill = pillRect
        let escSize = ("Esc 停止" as NSString).size(withAttributes: [.font: escFont])
        return NSRect(x: pill.minX + 10, y: pill.minY, width: escSize.width + 6, height: pill.height)
    }

    /// 白边外沿。
    private var ringRect: NSRect {
        captureRect.insetBy(dx: -ringWidth, dy: -ringWidth)
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        // 框外半透明白边：唯一的拖动热区。
        let outer = NSBezierPath(
            roundedRect: ringRect,
            xRadius: 20,
            yRadius: 20
        )
        let inner = NSBezierPath(roundedRect: captureRect, xRadius: 12, yRadius: 12)
        outer.append(inner)
        outer.windingRule = .evenOdd
        // 白边在浅色背景上容易看不见，加一层柔和投影把它托出来。
        let ringShadow = NSShadow()
        ringShadow.shadowColor = NSColor.black.withAlphaComponent(0.30)
        ringShadow.shadowBlurRadius = 8
        ringShadow.shadowOffset = .zero
        ringShadow.set()
        NSColor.white.withAlphaComponent(0.42).setFill()
        outer.fill()
        NSShadow().set()

        // 浅色背景上给白边加一圈极淡的描边，让边界成立。
        NSColor.black.withAlphaComponent(0.16).setStroke()
        let ringOutline = NSBezierPath(roundedRect: ringRect, xRadius: 20, yRadius: 20)
        ringOutline.lineWidth = 1
        ringOutline.stroke()

        // 粗圆角边框。
        let borderRect = captureRect.insetBy(dx: 2.5, dy: 2.5)
        let border = NSBezierPath(roundedRect: borderRect, xRadius: 12, yRadius: 12)
        NSColor.systemRed.withAlphaComponent(0.92).setStroke()
        border.lineWidth = 5
        border.stroke()

        let pill = pillRect
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()

        // 「Esc 停止」小字（可点击）。
        let escAttrs: [NSAttributedString.Key: Any] = [
            .font: escFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        let escSize = ("Esc 停止" as NSString).size(withAttributes: escAttrs)
        ("Esc 停止" as NSString).draw(
            at: NSPoint(x: pill.minX + 10, y: pill.midY - escSize.height / 2),
            withAttributes: escAttrs
        )

        let dotSize: CGFloat = 7
        let dotRect = NSRect(
            x: pill.minX + 10 + escSize.width + 8,
            y: pill.midY - dotSize / 2,
            width: dotSize,
            height: dotSize
        )
        NSColor.systemRed.withAlphaComponent(blinkOn ? 1.0 : 0.35).setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let timeText = RecordingTime.format(elapsed)
        let timeAttrs: [NSAttributedString.Key: Any] = [
            .font: timeFont,
            .foregroundColor: NSColor.white,
        ]
        let timeSize = (timeText as NSString).size(withAttributes: timeAttrs)
        (timeText as NSString).draw(
            at: NSPoint(x: dotRect.maxX + 5, y: pill.midY - timeSize.height / 2),
            withAttributes: timeAttrs
        )
    }

    // MARK: 命中 / 光标

    /// 只有白边与右下角胶囊接管鼠标，框内点击继续传给下层应用。
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        // 个别窗口宿主里 superview 坐标系是翻转的，两种解释都试一遍。
        let candidates = [local, NSPoint(x: local.x, y: bounds.height - local.y)]
        for p in candidates {
            if pillRect.contains(p) || escLabelRect.contains(p) { return self }
            if ringRect.contains(p), !captureRect.contains(p) { return self }
        }
        return nil
    }

    override func resetCursorRects() {
        addCursorRect(ringRect, cursor: .openHand)
        addCursorRect(pillRect, cursor: .pointingHand)
    }

    // MARK: 鼠标

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if escLabelRect.contains(p) {
            onStop?()
            return
        }
        guard ringRect.contains(p), !captureRect.contains(p) else { return }
        dragging = true
        dragStart = window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
        dragStartRect = globalRect
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        let g = window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
        let dx = g.x - dragStart.x
        let dy = g.y - dragStart.y

        var rect = dragStartRect
        rect.origin.x += dx
        rect.origin.y += dy
        rect = clampToScreen(rect)
        globalRect = rect
        onLiveRectChange?(rect)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        if globalRect != dragStartRect {
            onRegionChanged?(globalRect)
        }
    }

    private func clampToScreen(_ rect: NSRect) -> NSRect {
        let screens = NSScreen.screens
        let center = NSPoint(x: rect.midX, y: rect.midY)
        guard let screen = screens.first(where: { $0.frame.contains(center) })
            ?? screens.first(where: { $0.frame.intersects(rect) })
            ?? screens.first else { return rect }
        var result = rect
        let visible = screen.frame
        result.origin.x = max(visible.minX + 4, min(result.origin.x, visible.maxX - result.width - 4))
        result.origin.y = max(visible.minY + 4, min(result.origin.y, visible.maxY - result.height - 4))
        return result
    }
}

final class RecordingFrameHUD {
    private var panel: RecordingFramePanel?
    private var view: RecordingFrameView?
    private var timer: Timer?
    private let startDate = Date()
    private let margin: CGFloat = 16

    var onStop: (() -> Void)?
    var onRegionChanged: ((NSRect) -> Void)?

    var elapsed: TimeInterval { Date().timeIntervalSince(startDate) }

    func show(rect: NSRect) {
        let frame = panelFrame(for: rect)
        let panel = RecordingFramePanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isReleasedWhenClosed = false

        let v = RecordingFrameView(frame: NSRect(origin: .zero, size: frame.size))
        v.handleMargin = margin
        v.ringWidth = 12
        v.globalRect = rect
        v.captureRect = NSRect(x: margin, y: margin, width: rect.width, height: rect.height)
        v.onStop = { [weak self] in self?.onStop?() }
        v.onLiveRectChange = { [weak self] rect in self?.movePanel(to: rect) }
        v.onRegionChanged = { [weak self] rect in self?.onRegionChanged?(rect) }

        panel.contentView = v
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()

        self.panel = panel
        self.view = v

        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.view?.elapsed = self.elapsed
            self.view?.blinkOn.toggle()
        }
        // 计时显示与光标闪烁，晚几十毫秒完全看不出来。
        timer.tolerance = 0.08
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        v.elapsed = 0
    }

    /// 调试用：在面板上合成一次拖拽，验证移动 / 缩放逻辑。
    func simulateDrag(from start: NSPoint, to end: NSPoint) {
        guard let view, let panel else { return }
        let localStart = panel.convertPoint(fromScreen: start)
        let localEnd = panel.convertPoint(fromScreen: end)
        func make(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )
        }
        guard let down = make(.leftMouseDown, localStart) else { return }
        view.mouseDown(with: down)
        if let drag = make(.leftMouseDragged, localEnd) { view.mouseDragged(with: drag) }
        if let up = make(.leftMouseUp, localEnd) { view.mouseUp(with: up) }
    }

    /// 拖动过程中同步挪面板，保持鼠标抓在框上。
    private func movePanel(to rect: NSRect) {
        guard let panel, let view else { return }
        let frame = panelFrame(for: rect)
        panel.setFrame(frame, display: true)
        view.captureRect = NSRect(x: margin, y: margin, width: rect.width, height: rect.height)
        view.needsDisplay = true
        view.window?.invalidateCursorRects(for: view)
    }

    private func panelFrame(for rect: NSRect) -> NSRect {
        rect.insetBy(dx: -margin, dy: -margin)
    }

    /// 无辅助功能权限时把边框窗变成 key window，保证 Esc 能走本地按键监听。
    func makeKeyForEscapeFallback() {
        panel?.makeKeyAndOrderFront(nil)
        if let view { panel?.makeFirstResponder(view) }
    }

    func close() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel = nil
        view = nil
    }
}


final class ScreenRecordEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var captureRect: NSRect  // 全局 AppKit 坐标
    private let screen: NSScreen
    private let screenScale: CGFloat
    private let outputURL: URL
    private let queue = DispatchQueue(label: "da.screen-recording.writer")

    private var stream: SCStream?
    private var display: SCDisplay?
    /// 当前写入器对应的像素尺寸（只在 queue 上读写）。
    private var captureSize: (width: Int, height: Int) = (0, 0)

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var firstPTS: CMTime?
    private var lastPTS: CMTime?
    private var sessionStarted = false
    private var currentSegmentURL: URL?

    /// 已完成的分段文件与时长，按录制顺序排列。
    private var segmentURLs: [URL] = []
    private var segmentDurations: [TimeInterval] = []
    private var segmentIndex = 0

    /// startCapture 成功（真正开始出帧前也算）。
    private var started = false
    /// 流被系统中断（异常路径，仍保留已录内容）。
    private var streamDead = false
    /// 启动未完成时用户已按 Esc。
    private var stopRequested = false
    private var finalizing = false
    private var finished = false

    private var startCompletion: ((Result<Void, Error>) -> Void)?
    private var stopCompletion: ((URL?, TimeInterval, Error?) -> Void)?
    private var finalizeWatchdog: DispatchWorkItem?

    var onUnexpectedStop: ((Error) -> Void)?

    init(rect: NSRect, screen: NSScreen, outputURL: URL) {
        self.captureRect = rect
        self.screen = screen
        self.screenScale = screen.backingScaleFactor
        self.outputURL = outputURL
        self.captureSize = Self.pixelSize(for: rect, scale: screen.backingScaleFactor)
    }

    private static func pixelSize(for rect: NSRect, scale: CGFloat) -> (width: Int, height: Int) {
        // H.264 要求偶数尺寸。
        var width = Int((rect.width * scale).rounded())
        var height = Int((rect.height * scale).rounded())
        if width % 2 != 0 { width -= 1 }
        if height % 2 != 0 { height -= 1 }
        return (max(2, width), max(2, height))
    }

    private var duration: TimeInterval {
        guard let firstPTS, let lastPTS else { return 0 }
        let value = CMTimeGetSeconds(CMTimeSubtract(lastPTS, firstPTS))
        return value.isFinite ? max(0, value) : 0
    }

    func start(completion: @escaping (Result<Void, Error>) -> Void) {
        startCompletion = completion
        Task { [weak self] in
            do {
                // macOS 27 SDK 只保留 async 版本的 SCShareableContent 获取接口。
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: true
                )
                guard let self else { return }
                self.configureAndStart(content)
            } catch {
                self?.fail(Failure(message: "无法获取可录制内容：\(error.localizedDescription)"))
            }
        }
    }

    private func configureAndStart(_ content: SCShareableContent) {
        guard let display = content.displays.first(where: { $0.displayID == screen.daDisplayID }) else {
            fail(Failure(message: "没有找到选区所在的显示器"))
            return
        }
        self.display = display

        let ownApp = content.applications.filter { $0.processID == getpid() }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: ownApp,
            exceptingWindows: []
        )

        let size = captureSize
        let config = makeStreamConfiguration(rect: captureRect, size: size)

        do {
            try beginNewSegment(width: size.width, height: size.height)
        } catch {
            fail(Failure(message: "创建视频文件失败：\(error.localizedDescription)"))
            return
        }

        do {
            let stream = try SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            self.stream = stream
            stream.startCapture { [weak self] (error: Error?) in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let error {
                        self.fail(Failure(message: "开始录制失败：\(error.localizedDescription)"))
                        return
                    }
                    self.started = true
                    NSLog("recording: 开始 capture rect=%@ size=%dx%d",
                          NSStringFromRect(self.captureRect), size.width, size.height)
                    let completion = self.startCompletion
                    self.startCompletion = nil
                    completion?(.success(()))
                    if self.stopRequested {
                        self.beginFinalize(graceful: !self.streamDead)
                    }
                }
            }
        } catch {
            fail(Failure(message: "创建录制流失败：\(error.localizedDescription)"))
        }
    }

    private func makeStreamConfiguration(rect: NSRect, size: (width: Int, height: Int)) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let globalCG = ScreenshotGeometry.cgRect(fromAppKit: rect)
        let displayFrame = display?.frame ?? CGRect(origin: .zero, size: screen.frame.size)
        config.sourceRect = CGRect(
            x: globalCG.minX - displayFrame.minX,
            y: globalCG.minY - displayFrame.minY,
            width: globalCG.width,
            height: globalCG.height
        )
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 6
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.scalesToFit = false
        if #available(macOS 13.0, *) {
            config.capturesAudio = false
        }
        return config
    }

    private static func bitrate(width: Int, height: Int) -> Int {
        let raw = Double(width * height) * 4.5
        return Int(min(40_000_000, max(4_000_000, raw)))
    }

    // MARK: 分段写入器

    private func beginNewSegment(width: Int, height: Int) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-rec-\(UUID().uuidString)-\(segmentIndex).mp4")
        segmentIndex += 1

        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Self.bitrate(width: width, height: height),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
            ],
        ]

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.canAdd(input) else {
            throw Failure(message: "视频写入器无法接受视频轨")
        }
        writer.add(input)
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.firstPTS = nil
        self.lastPTS = nil
        self.sessionStarted = false
        self.captureSize = (width, height)
        self.currentSegmentURL = url
    }

    /// 在 queue 上收尾当前分段；返回写入错误（无画面不算错误）。
    private func finalizeCurrentSegment() -> Error? {
        guard let writer, let input, let firstPTS else {
            writer?.cancelWriting()
            resetSegment()
            return nil
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: lastPTS ?? firstPTS)
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        _ = sem.wait(timeout: .now() + 5)

        let error = writer.error
        let segmentDuration = duration
        let url = currentSegmentURL
        if let error {
            NSLog("recording: 分段写入失败 %@", error.localizedDescription)
            if let url { try? FileManager.default.removeItem(at: url) }
        } else if segmentDuration > 0, let url {
            segmentURLs.append(url)
            segmentDurations.append(segmentDuration)
            NSLog("recording: 分段完成 %@ 时长 %.2fs", url.lastPathComponent, segmentDuration)
        } else if let url {
            try? FileManager.default.removeItem(at: url)
        }
        resetSegment()
        return error
    }

    private func resetSegment() {
        writer = nil
        input = nil
        adaptor = nil
        currentSegmentURL = nil
        firstPTS = nil
        lastPTS = nil
        sessionStarted = false
    }

    // MARK: 启动阶段失败

    /// 启动阶段失败（还没真正开始录）：立刻回调并清理，不进入预览。
    private func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        finalizeWatchdog?.cancel()
        finalizeWatchdog = nil
        NSLog("recording: 失败 %@", error.localizedDescription)
        let startC = startCompletion
        startCompletion = nil
        let stopC = stopCompletion
        stopCompletion = nil
        cleanupWriter(discard: true)
        DispatchQueue.main.async {
            startC?(.failure(error))
            stopC?(nil, 0, error)
        }
    }

    // MARK: 采集输出

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
            let rawStatus = attachments.first?[SCStreamFrameInfo.status] as? Int,
            rawStatus == SCFrameStatus.complete.rawValue
        else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let writer, let input, let adaptor, !finished else { return }

        // 切尺寸期间可能收到上一尺寸的帧，尺寸不符直接丢弃。
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width == captureSize.width, height == captureSize.height else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if firstPTS == nil {
            firstPTS = pts
            guard writer.startWriting() else {
                fail(Failure(message: "视频写入器启动失败"))
                return
            }
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
        }
        guard sessionStarted, input.isReadyForMoreMediaData else { return }
        if adaptor.append(pixelBuffer, withPresentationTime: pts) {
            lastPTS = pts
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("recording: 流意外停止 %@", error.localizedDescription)
        DispatchQueue.main.async {
            guard !self.finished else { return }
            self.streamDead = true
            if self.finalizing {
                // 已经在收尾，直接落盘，避免 stopCapture 回调丢失导致卡住。
                self.queue.async { self.writeFinal() }
                return
            }
            if self.started {
                self.onUnexpectedStop?(error)
            } else {
                self.fail(Failure(message: "录制流被中断：\(error.localizedDescription)"))
            }
        }
    }

    // MARK: 更改录制区域

    /// 平移只更新采集原点；改变尺寸则切段录制，结束时合并。
    func updateRegion(_ rect: NSRect, completion: @escaping (Result<Void, Error>) -> Void) {
        DispatchQueue.main.async {
            guard !self.finished, !self.finalizing, self.started else {
                completion(.failure(Failure(message: "录制尚未开始，无法更改区域")))
                return
            }
            let size = Self.pixelSize(for: rect, scale: self.screenScale)
            self.captureRect = rect

            if size.width == self.captureSize.width, size.height == self.captureSize.height {
                self.applyStreamConfiguration(rect: rect, size: size, completion: completion)
                return
            }

            self.queue.async {
                if let error = self.finalizeCurrentSegment() {
                    DispatchQueue.main.async { completion(.failure(error)) }
                    return
                }
                do {
                    try self.beginNewSegment(width: size.width, height: size.height)
                } catch {
                    DispatchQueue.main.async { completion(.failure(error)) }
                    return
                }
                DispatchQueue.main.async {
                    self.applyStreamConfiguration(rect: rect, size: size, completion: completion)
                }
            }
        }
    }

    private func applyStreamConfiguration(
        rect: NSRect,
        size: (width: Int, height: Int),
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard let stream else {
            completion(.failure(Failure(message: "录制流已结束")))
            return
        }
        let config = makeStreamConfiguration(rect: rect, size: size)
        stream.updateConfiguration(config) { error in
            DispatchQueue.main.async {
                if let error {
                    NSLog("recording: 更新采集区域失败 %@", error.localizedDescription)
                    completion(.failure(Failure(message: "更新采集区域失败：\(error.localizedDescription)")))
                } else {
                    NSLog("recording: 采集区域更新为 %@ size=%dx%d",
                          NSStringFromRect(rect), size.width, size.height)
                    completion(.success(()))
                }
            }
        }
    }

    // MARK: 停止

    func stop(completion: @escaping (URL?, TimeInterval, Error?) -> Void) {
        if finished {
            completion(nil, 0, Failure(message: "录制未能开始"))
            return
        }
        stopCompletion = completion
        if started {
            beginFinalize(graceful: !streamDead)
            return
        }
        // 还在启动：等启动完成；1.5s 内没起来就按失败处理。
        stopRequested = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.started, !self.finished else { return }
            self.fail(Failure(message: "录制未能开始"))
        }
    }

    private func beginFinalize(graceful: Bool) {
        guard !finalizing, !finished else { return }
        finalizing = true
        if graceful, let stream {
            stream.stopCapture { [weak self] _ in
                self?.queue.async { self?.writeFinal() }
            }
            scheduleFinalizeWatchdog()
        } else {
            stream = nil
            queue.async { self.writeFinal() }
        }
    }

    private func scheduleFinalizeWatchdog() {
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            NSLog("recording: 收尾看门狗触发")
            self.queue.async { self.writeFinal() }
        }
        finalizeWatchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func writeFinal() {
        guard !finished else { return }
        finished = true
        finalizeWatchdog?.cancel()
        finalizeWatchdog = nil
        let completion = stopCompletion
        stopCompletion = nil

        if let error = finalizeCurrentSegment() {
            cleanupWriter(discard: true)
            DispatchQueue.main.async { completion?(nil, 0, error) }
            return
        }
        let total = segmentDurations.reduce(0, +)
        guard !segmentURLs.isEmpty else {
            cleanupWriter(discard: true)
            DispatchQueue.main.async { completion?(nil, 0, Failure(message: "没有录到任何画面")) }
            return
        }

        if segmentURLs.count == 1 {
            let segment = segmentURLs[0]
            do {
                try? FileManager.default.removeItem(at: outputURL)
                try FileManager.default.moveItem(at: segment, to: outputURL)
                NSLog("recording: 已保存 %@ 时长 %.2fs", outputURL.path, total)
                segmentURLs = []
                DispatchQueue.main.async { completion?(self.outputURL, total, nil) }
            } catch {
                DispatchQueue.main.async { completion?(nil, total, error) }
            }
            return
        }

        let segments = Array(zip(segmentURLs, segmentDurations))
        Self.merge(segments: segments, to: outputURL) { [weak self] error in
            guard let self else { return }
            for url in self.segmentURLs { try? FileManager.default.removeItem(at: url) }
            self.segmentURLs = []
            DispatchQueue.main.async {
                if let error {
                    NSLog("recording: 合并失败 %@", error.localizedDescription)
                    completion?(nil, total, error)
                } else {
                    NSLog("recording: 合并完成 %@ 时长 %.2fs", self.outputURL.path, total)
                    completion?(self.outputURL, total, nil)
                }
            }
        }
    }

    /// 多分段合并：画布锁定为首段尺寸，其余分段等比缩放居中（黑边填充）。
    private static func merge(
        segments: [(URL, TimeInterval)],
        to outputURL: URL,
        completion: @escaping (Error?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let composition = AVMutableComposition()
            var instructions: [AVVideoCompositionInstructionProtocol] = []
            var cursor = CMTime.zero
            var renderSize = CGSize.zero
            var failure: Error?

            for (url, _) in segments {
                let asset = AVURLAsset(url: url)
                guard let source = asset.tracks(withMediaType: .video).first else {
                    failure = Failure(message: "读取分段视频失败")
                    break
                }
                let range = CMTimeRange(start: .zero, duration: asset.duration)
                guard let track = composition.addMutableTrack(
                    withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else {
                    failure = Failure(message: "无法创建合并轨道")
                    break
                }
                do {
                    try track.insertTimeRange(range, of: source, at: cursor)
                } catch {
                    failure = error
                    break
                }

                let natural = source.naturalSize
                if renderSize == .zero { renderSize = natural }
                let scale = min(
                    renderSize.width / max(1, natural.width),
                    renderSize.height / max(1, natural.height)
                )
                let tx = (renderSize.width - natural.width * scale) / 2
                let ty = (renderSize.height - natural.height * scale) / 2
                let transform = CGAffineTransform(scaleX: scale, y: scale)
                    .concatenating(CGAffineTransform(translationX: tx, y: ty))

                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
                layer.setTransform(transform, at: cursor)
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = CMTimeRange(start: cursor, duration: asset.duration)
                instruction.layerInstructions = [layer]
                instructions.append(instruction)
                cursor = cursor + asset.duration
            }

            if let failure {
                completion(failure)
                return
            }
            guard renderSize.width > 0, renderSize.height > 0, !instructions.isEmpty else {
                completion(Failure(message: "没有可合并的画面"))
                return
            }

            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = renderSize
            videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
            videoComposition.instructions = instructions

            try? FileManager.default.removeItem(at: outputURL)
            guard let session = AVAssetExportSession(
                asset: composition,
                presetName: AVAssetExportPresetHighestQuality
            ) else {
                completion(Failure(message: "无法创建视频导出会话"))
                return
            }
            session.outputURL = outputURL
            session.outputFileType = .mp4
            session.videoComposition = videoComposition
            session.exportAsynchronously {
                if session.status == .completed {
                    completion(nil)
                } else {
                    completion(session.error ?? Failure(message: "合并视频失败"))
                }
            }
        }
    }

    private func cleanupWriter(discard: Bool) {
        stream = nil
        writer?.cancelWriting()
        resetSegment()
        segmentURLs.forEach { try? FileManager.default.removeItem(at: $0) }
        segmentURLs = []
        segmentDurations = []
        if discard {
            try? FileManager.default.removeItem(at: outputURL)
        }
    }

    var currentLogDescription: String {
        "rect=\(NSStringFromRect(captureRect)) segments=\(segmentURLs.count)"
    }
}



final class RecordingPreviewController: NSObject, NSWindowDelegate {
    private let url: URL
    private let duration: TimeInterval
    private var window: NSWindow!
    private var player: AVPlayer!
    private var playerView: AVPlayerView!
    var onClose: (() -> Void)?

    init(url: URL, duration: TimeInterval) {
        self.url = url
        self.duration = duration
        super.init()
        buildWindow()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
        player.play()
    }

    func windowWillClose(_ notification: Notification) {
        player.pause()
        player.replaceCurrentItem(with: nil)
        // 关闭即删除临时录屏，节约磁盘空间。
        let target = url
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            try? FileManager.default.removeItem(at: target)
        }
        onClose?()
    }

    private func buildWindow() {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(980, visible.width - 80)
        let height = min(680, visible.height - 100)

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "录屏预览 · \(RecordingTime.format(duration))"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 320)
        window.collectionBehavior = [.fullScreenAuxiliary]

        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        window.contentView = content

        let barHeight: CGFloat = 52
        player = AVPlayer(url: url)
        playerView = AVPlayerView(frame: NSRect(x: 0, y: barHeight, width: width, height: height - barHeight))
        playerView.player = player
        playerView.controlsStyle = .floating
        playerView.videoGravity = .resizeAspect
        playerView.autoresizingMask = [.width, .height]
        content.addSubview(playerView)

        let bar = NSView(frame: NSRect(x: 0, y: 0, width: width, height: barHeight))
        bar.autoresizingMask = [.width, .maxYMargin]
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        content.addSubview(bar)

        let info = NSTextField(labelWithString: "关闭窗口将删除该录屏（需要保留请点「另存为」）")
        info.font = .systemFont(ofSize: 11)
        info.textColor = .secondaryLabelColor
        info.lineBreakMode = .byTruncatingMiddle
        info.frame = NSRect(x: 18, y: 18, width: width - 380, height: 16)
        info.autoresizingMask = [.width]
        bar.addSubview(info)

        let reveal = NSButton(title: "在 Finder 中显示", target: self, action: #selector(revealInFinder))
        reveal.bezelStyle = .rounded
        reveal.frame = NSRect(x: width - 348, y: 11, width: 132, height: 30)
        reveal.autoresizingMask = [.minXMargin]
        bar.addSubview(reveal)

        let saveAs = NSButton(title: "另存为…", target: self, action: #selector(saveAs))
        saveAs.bezelStyle = .rounded
        saveAs.frame = NSRect(x: width - 208, y: 11, width: 88, height: 30)
        saveAs.autoresizingMask = [.minXMargin]
        bar.addSubview(saveAs)

        let done = NSButton(title: "完成", target: self, action: #selector(closePreview))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.frame = NSRect(x: width - 112, y: 11, width: 94, height: 30)
        done.autoresizingMask = [.minXMargin]
        bar.addSubview(done)
    }

    @objc private func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func saveAs() {
        let panel = NSSavePanel()
        panel.title = "保存录屏"
        panel.allowedContentTypes = [UTType.mpeg4Movie]
        panel.nameFieldStringValue = url.lastPathComponent
        panel.canCreateDirectories = true
        // 默认落到「截屏 / 录屏存储目录」，在设置里改过就跟着走。
        panel.directoryURL = CaptureOutput.directory
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let target = panel.url else { return }
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.copyItem(at: self.url, to: target)
                CaptureOutput.setDirectory(target.deletingLastPathComponent())
                NSWorkspace.shared.activateFileViewerSelecting([target])
            } catch {
                let alert = NSAlert()
                alert.messageText = "保存失败"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    @objc private func closePreview() {
        window.close()
    }
}

// MARK: - 控制器：选区 → 录制 → 预览

final class ScreenRecorderController {
    private let hideBall: () -> Void
    private let showBall: () -> Void

    private var selection: RecordingSelectionOverlay?
    private var hud: RecordingFrameHUD?
    private var engine: ScreenRecordEngine?
    private var preview: RecordingPreviewController?
    private var escLocalMonitor: Any?
    private var escGlobalMonitor: Any?
    private var busy = false
    private var autoStopWorkItem: DispatchWorkItem?

    init(hideBall: @escaping () -> Void, showBall: @escaping () -> Void) {
        self.hideBall = hideBall
        self.showBall = showBall
    }

    // MARK: 开始

    func beginRecording(autoRect: NSRect? = nil) {
        // 菜单快捷键与全局热键可能同时命中，重复调用静默忽略，不弹提示音。
        guard !busy else { return }
        guard ScreenshotPermission.ensureScreenCapture() else {
            presentPermissionHint()
            return
        }
        busy = true
        hideBall()

        // 调试 / 回归：给定选区就直接开录，不弹覆盖层。
        if let autoRect {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.startCapture(autoRect)
            }
            return
        }

        let selection = RecordingSelectionOverlay()
        selection.onRect = { [weak self] rect in
            guard let self else { return }
            self.selection = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                self.startCapture(rect)
            }
        }
        selection.onCancel = { [weak self] in
            guard let self else { return }
            self.selection = nil
            self.busy = false
            self.showBall()
        }
        self.selection = selection
        selection.show()
        NSLog("recording: 选区覆盖层已显示")

        // 调试 / 回归：合成一次拖拽，走完整的选区 → 开录链路。
        if let drag = debugDragPoints() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, let overlay = self.selection else { return }
                overlay.mouseDown(at: drag.0)
                overlay.mouseDragged(to: drag.1)
                overlay.mouseUp(at: drag.1)
            }
        }
    }

    private func startCapture(_ rect: NSRect) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) else {
            busy = false
            showBall()
            return
        }
        let url = RecordingStorage.directory.appendingPathComponent(RecordingStorage.filename())
        let engine = ScreenRecordEngine(rect: rect, screen: screen, outputURL: url)
        engine.onUnexpectedStop = { [weak self] error in
            guard let self, self.engine === engine else { return }
            self.stopRecording(reason: error.localizedDescription)
        }
        self.engine = engine

        let hud = RecordingFrameHUD()
        hud.onStop = { [weak self] in
            self?.stopRecording(reason: "点击 Esc 停止")
        }
        hud.onRegionChanged = { [weak self] newRect in
            self?.applyRegionChange(newRect)
        }
        hud.show(rect: rect)
        self.hud = hud
        installEscapeMonitors()
        // 没有辅助功能权限时全局 Esc 监听收不到事件，退化为让边框窗接键盘。
        if !AXIsProcessTrusted() {
            NSApp.activate(ignoringOtherApps: true)
            hud.makeKeyForEscapeFallback()
        }

        engine.start { [weak self] result in
            guard let self else { return }
            if case let .failure(error) = result {
                NSLog("recording: 启动失败 %@", error.localizedDescription)
                self.teardown(showPreview: false)
                self.busy = false
                self.showBall()
                self.presentFailure(error.localizedDescription)
            } else {
                NSLog("recording: 正在录制 %@", NSStringFromRect(rect))
                if let drag = self.debugDragPlan() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + drag.delay) { [weak self] in
                        self?.hud?.simulateDrag(from: drag.from, to: drag.to)
                    }
                }
                if let auto = self.debugAutoStopSeconds() {
                    let item = DispatchWorkItem { [weak self] in self?.stopRecording() }
                    self.autoStopWorkItem = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + auto, execute: item)
                }
            }
        }
    }

    // MARK: 结束

    func stopRecording(reason: String? = nil) {
        guard busy, engine != nil else { return }
        autoStopWorkItem?.cancel()
        autoStopWorkItem = nil
        removeEscapeMonitors()
        let elapsed = hud?.elapsed ?? 0
        hud?.close()
        hud = nil
        NSLog("recording: 结束录制 %@ 已录 %.1fs", reason ?? "", elapsed)
        guard let engine else {
            teardown(showPreview: false)
            busy = false
            showBall()
            return
        }
        self.engine = nil
        engine.stop { [weak self] url, duration, error in
            guard let self else { return }
            self.teardown(showPreview: false)
            self.busy = false
            self.showBall()
            if let error {
                NSLog("recording: 结束失败 %@", error.localizedDescription)
                self.presentFailure(error.localizedDescription)
                return
            }
            guard let url else {
                self.presentFailure("没有录制到画面，请重试")
                return
            }
            let preview = RecordingPreviewController(url: url, duration: duration)
            preview.onClose = { [weak self] in self?.preview = nil }
            self.preview = preview
            preview.show()
        }
    }

    private func teardown(showPreview: Bool) {
        removeEscapeMonitors()
        autoStopWorkItem?.cancel()
        autoStopWorkItem = nil
        hud?.close()
        hud = nil
        selection = nil
        engine = nil
    }

    // MARK: Esc

    private func installEscapeMonitors() {
        removeEscapeMonitors()
        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape) {
                self?.stopRecording()
                return nil
            }
            return event
        }
        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else { return }
            DispatchQueue.main.async { self?.stopRecording() }
        }
    }

    private func removeEscapeMonitors() {
        if let escLocalMonitor {
            NSEvent.removeMonitor(escLocalMonitor)
            self.escLocalMonitor = nil
        }
        if let escGlobalMonitor {
            NSEvent.removeMonitor(escGlobalMonitor)
            self.escGlobalMonitor = nil
        }
    }

    // MARK: 提示

    private func presentPermissionHint() {
        NSLog("recording: 屏幕录制权限未授予")
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "需要「屏幕录制」权限"
        alert.informativeText = "录屏需要屏幕录制权限。请在「系统设置 → 隐私与安全性 → 屏幕录制」里勾选「仔坞Docklet」，然后重新启动 App。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            ScreenshotPermission.openPrivacy("Privacy_ScreenCapture")
        }
    }

    private func presentFailure(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "录屏失败"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    // MARK: 更改录制区域

    private func applyRegionChange(_ rect: NSRect) {
        guard let engine else { return }
        NSLog("recording: 更换录制区域 %@", NSStringFromRect(rect))
        engine.updateRegion(rect) { result in
            if case let .failure(error) = result {
                NSLog("recording: 更换区域失败 %@", error.localizedDescription)
                NSSound.beep()
            }
        }
    }


    // MARK: 调试钩子（回归用）

    private func debugAutoStopSeconds() -> TimeInterval? {
        guard let raw = ProcessInfo.processInfo.environment["DA_REC_AUTOSTOP"],
              let value = Double(raw), value > 0 else { return nil }
        return value
    }

    private func debugDragPoints() -> (NSPoint, NSPoint)? {
        guard let raw = ProcessInfo.processInfo.environment["DA_REC_DRAG"] else { return nil }
        let parts = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else { return nil }
        return (NSPoint(x: parts[0], y: parts[1]), NSPoint(x: parts[2], y: parts[3]))
    }

    /// DA_REC_DRAGMOVE="延迟秒,起点x,起点y,终点x,终点y"（全局 AppKit 坐标）。
    private func debugDragPlan() -> (delay: TimeInterval, from: NSPoint, to: NSPoint)? {
        guard let raw = ProcessInfo.processInfo.environment["DA_REC_DRAGMOVE"] else { return nil }
        let parts = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 5 else { return nil }
        return (parts[0], NSPoint(x: parts[1], y: parts[2]), NSPoint(x: parts[3], y: parts[4]))
    }

    private func debugAutoRect() -> NSRect? {
        guard let raw = ProcessInfo.processInfo.environment["DA_REC_AUTO"] else { return nil }
        let parts = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else { return nil }
        return NSRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    func runDebugHooks() {
        let env = ProcessInfo.processInfo.environment
        if env["DA_REC_DEMO"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.beginRecording()
            }
        }
        if let rect = debugAutoRect() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.beginRecording(autoRect: rect)
            }
        }
        if let path = env["DA_REC_PREVIEW_PATH"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                let info = AVURLAsset(url: URL(fileURLWithPath: path)).duration
                let seconds = CMTimeGetSeconds(info)
                let preview = RecordingPreviewController(
                    url: URL(fileURLWithPath: path),
                    duration: seconds.isFinite ? seconds : 0
                )
                preview.onClose = { [weak self] in self?.preview = nil }
                self?.preview = preview
                preview.show()
            }
        }
    }
}

// MARK: - 全局录屏快捷键（可自定义）

/// 录屏快捷键独立注册（signature/id 与截屏热键分开），可在「快捷键设置」里修改。
final class ScreenRecordingHotKey {
    static let defaultsKey = "da.recording.hotKey"
    static let defaultCombo = ScreenshotHotKeyCombo(
        keyCode: UInt32(kVK_ANSI_6),
        modifiers: UInt32(controlKey) | UInt32(optionKey)
    )

    /// 菜单构建时提前读取持久化的组合，保证标题显示正确。
    static var storedCombo: ScreenshotHotKeyCombo {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let combo = try? JSONDecoder().decode(ScreenshotHotKeyCombo.self, from: data) else {
            return defaultCombo
        }
        return combo
    }

    private(set) var combo: ScreenshotHotKeyCombo
    var display: String { combo.recordingDisplay }

    private var handler: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var installed = false
    var onTrigger: (() -> Void)?

    init() {
        combo = Self.storedCombo
    }

    func install() {
        guard !installed else { return }
        installHandler()
        if !register(combo) {
            NSLog("recording: 注册快捷键 %@ 失败", combo.display)
        }
        installed = true
    }

    /// 更新快捷键；系统拒绝（冲突/非法）时回滚并返回 false。
    @discardableResult
    func update(combo next: ScreenshotHotKeyCombo) -> Bool {
        guard next != combo else { return true }
        let previous = combo
        unregister()
        guard register(next) else {
            _ = register(previous)
            return false
        }
        combo = next
        if let data = try? JSONEncoder().encode(next) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        NSLog("recording: 快捷键更新为 %@", next.display)
        return true
    }

    private func installHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let callback: EventHandlerUPP = { _, event, userData -> OSStatus in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }
            // 只认自己的签名：同进程里还有截屏热键的处理器，
            // 这里若把别人的事件当成"已处理"，截屏热键就永远不会触发。
            guard hotKeyID.signature == OSType(0x44415352) else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<ScreenRecordingHotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { owner.onTrigger?() }
            return noErr
        }
        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &handler
        )
    }

    private func register(_ combo: ScreenshotHotKeyCombo) -> Bool {
        var newRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x44415352), id: 1)
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &newRef
        )
        guard status == noErr, let newRef else {
            NSLog("recording: 注册快捷键 %@ 失败 status=%d", combo.display, status)
            return false
        }
        hotKeyRef = newRef
        return true
    }

    private func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        hotKeyRef = nil
    }
}
