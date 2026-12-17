// 截屏：P0 矩形选取、P1 圈选 / 文字标注、P2 滚动长截屏。
//
// 全部放在 macOS 壳里：选区覆盖窗、屏幕录制 / 辅助功能权限、screencapture 调用、
// 模拟滚动与标注编辑器都属于系统集成能力，core 不参与（DESIGN §2 的壳边界）。

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import ScreenCaptureKit

// MARK: - 几何换算

enum ScreenshotGeometry {
    /// 主屏高度（AppKit 全局坐标以主屏左下角为原点，CoreGraphics 全局坐标以主屏左上角为原点）。
    static var mainDisplayHeight: CGFloat {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    static func appKitRect(fromCG rect: CGRect) -> NSRect {
        NSRect(x: rect.minX, y: mainDisplayHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func cgRect(fromAppKit rect: NSRect) -> CGRect {
        CGRect(x: rect.minX, y: mainDisplayHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func cgPoint(fromAppKit point: NSPoint) -> CGPoint {
        CGPoint(x: point.x, y: mainDisplayHeight - point.y)
    }

    static func allScreensBounds() -> NSRect {
        NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    }

    static func pixelSize(of image: NSImage) -> NSSize {
        if let rep = image.representations.max(by: {
            $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh
        }), rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
        return image.size
    }

    static func cgImage(of image: NSImage) -> CGImage? {
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}

// MARK: - 权限

enum ScreenshotPermission {
    private static var didOpenScreenCaptureSettings = false

    static func ensureScreenCapture() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        CGRequestScreenCaptureAccess()
        if CGPreflightScreenCaptureAccess() { return true }
        // macOS 只允许在系统设置里授权。这里不再自建弹窗：每次运行最多直接把设置页打开一次，
        // 避免用户连续按截屏快捷键时反复弹出同一个提示。
        guard !didOpenScreenCaptureSettings else { return false }
        didOpenScreenCaptureSettings = true
        openPrivacy("Privacy_ScreenCapture")
        return false
    }

    static func ensureAccessibility() -> Bool {
        if AXIsProcessTrusted() { return true }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        showAlert(
            title: "需要「辅助功能」权限",
            message: "滚动长截屏要模拟滚轮事件。请在「系统设置 → 隐私与安全性 → 辅助功能」里勾选「仔坞Docklet」，然后重新启动 App。",
            pane: "Privacy_Accessibility"
        )
        return false
    }

    static func openPrivacy(_ pane: String) {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?\(pane)",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane)",
        ]
        for text in candidates {
            if let url = URL(string: text), NSWorkspace.shared.open(url) { return }
        }
    }

    private static func showAlert(title: String, message: String, pane: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            openPrivacy(pane)
        }
    }
}

// MARK: - screencapture 调用

enum ScreenCaptureCLI {
    private static func tempPath() -> String {
        NSTemporaryDirectory() + "da-screenshot-\(UUID().uuidString).png"
    }

    @discardableResult
    private static func run(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            NSLog("screenshot: screencapture 启动失败 \(error)")
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private static func loadImage(_ path: String) -> NSImage? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return NSImage(data: data)
    }

    static func region(_ rect: NSRect) -> NSImage? {
        let cg = ScreenshotGeometry.cgRect(fromAppKit: rect).integral
        guard cg.width >= 1, cg.height >= 1 else { return nil }
        let path = tempPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let x = Int(cg.origin.x), y = Int(cg.origin.y)
        let w = Int(cg.width), h = Int(cg.height)
        guard run(["-x", "-t", "png", "-R", "\(x),\(y),\(w),\(h)", path]) else { return nil }
        return loadImage(path)
    }

    static func window(_ id: CGWindowID) -> NSImage? {
        let path = tempPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard run(["-x", "-t", "png", "-o", "-l\(id)", path]) else { return nil }
        return loadImage(path)
    }
}

// MARK: - 窗口枚举

struct PickerWindow {
    let id: CGWindowID
    let pid: pid_t
    /// CoreGraphics 全局坐标（左上角原点），与 screencapture 一致。
    let bounds: CGRect
    let owner: String
    let title: String

    var appKitBounds: NSRect { ScreenshotGeometry.appKitRect(fromCG: bounds) }

    var displayName: String {
        let ownerName = owner.isEmpty ? "窗口" : owner
        let detail = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? ownerName : "\(ownerName) · \(detail)"
    }
}

enum WindowPicker {
    static func windows(excludingPID pid: pid_t) -> [PickerWindow] {
        guard let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        var result: [PickerWindow] = []
        for entry in raw {
            guard let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID != pid else { continue }
            guard let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0 else { continue }
            guard let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha > 0.01 else { continue }
            guard let number = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            guard let dictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  bounds.width >= 100, bounds.height >= 80 else { continue }
            let owner = entry[kCGWindowOwnerName as String] as? String ?? ""
            let title = entry[kCGWindowName as String] as? String ?? ""
            result.append(PickerWindow(
                id: CGWindowID(number),
                pid: ownerPID,
                bounds: bounds,
                owner: owner,
                title: title
            ))
        }
        return result
    }

    static func window(at point: NSPoint, excludingPID pid: pid_t) -> PickerWindow? {
        let cg = ScreenshotGeometry.cgPoint(fromAppKit: point)
        return windows(excludingPID: pid).first { $0.bounds.contains(cg) }
    }

    /// 当前 z 序里紧挨在该窗之上（更靠前）的那一扇，用于 hover 临时提窗后还原。
    static func windowAbove(_ window: PickerWindow) -> PickerWindow? {
        let list = windows(excludingPID: getpid())
        guard let index = list.firstIndex(where: { $0.id == window.id }), index > 0 else { return nil }
        return list[index - 1]
    }

    /// 提到所在 app 的最前。AXRaise 只改 z 序、不激活 app，
    /// 覆盖层在 .screenSaver 层仍压在上面，所以不会打断选择。
    @discardableResult
    static func raise(_ window: PickerWindow) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let axWindows = value as? [AXUIElement] else { return false }
        for ax in axWindows {
            var posValue: CFTypeRef?
            var sizeValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(ax, kAXPositionAttribute as CFString, &posValue) == .success,
                  AXUIElementCopyAttributeValue(ax, kAXSizeAttribute as CFString, &sizeValue) == .success,
                  let pv = posValue, let sv = sizeValue else { continue }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(pv as! AXValue, .cgPoint, &point),
                  AXValueGetValue(sv as! AXValue, .cgSize, &size) else { continue }
            if abs(point.x - window.bounds.origin.x) <= 2,
               abs(point.y - window.bounds.origin.y) <= 2,
               abs(size.width - window.bounds.width) <= 2,
               abs(size.height - window.bounds.height) <= 2 {
                return AXUIElementPerformAction(ax, kAXRaiseAction as CFString) == .success
            }
        }
        return false
    }
}

// MARK: - 选区覆盖窗

final class ScreenshotOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class ScreenshotSelectionView: NSView {
    weak var overlay: ScreenshotSelectionOverlay?

    override var isFlipped: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func draw(_ dirtyRect: NSRect) {
        overlay?.draw(in: self)
    }

    override func mouseDown(with event: NSEvent) { overlay?.mouseDown(at: NSEvent.mouseLocation) }
    override func mouseDragged(with event: NSEvent) { overlay?.mouseDragged(to: NSEvent.mouseLocation) }
    override func mouseUp(with event: NSEvent) { overlay?.mouseUp(at: NSEvent.mouseLocation) }
    override func mouseMoved(with event: NSEvent) { overlay?.mouseMoved(to: NSEvent.mouseLocation) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            overlay?.cancel()
        } else {
            super.keyDown(with: event)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        overlay?.cancel()
    }
}

final class ScreenshotSelectionOverlay {
    /// window = 点一下即整窗；windowFrame = 先点选窗口，再在窗口里拖出取景范围（手动拼接用）
    enum Mode { case region, window, windowFrame }

    let mode: Mode
    var onRect: ((NSRect) -> Void)?
    /// 回调带拖拽终点（全局 AppKit 坐标），供操作按钮贴到框的最后一个角。
    var onWindow: ((PickerWindow, NSRect?, NSPoint) -> Void)?
    var onCancel: (() -> Void)?
    var autoSelectRect: NSRect?

    private var windows: [ScreenshotOverlayWindow] = []
    private var views: [ScreenshotSelectionView] = []
    private let hintScreen: NSScreen
    private var selection: NSRect = .zero
    private var dragOrigin: NSPoint?
    private var hovered: PickerWindow?
    private var pickedWindow: PickerWindow?
    /// hover 时被临时提到最前的窗口，以及它原本上面那一扇（离开时还原）。
    private var raisedWindow: PickerWindow?
    private var raisedRestore: PickerWindow?
    private var windowDragOrigin: NSPoint?
    /// 已选窗，且本轮按下落在该窗内（区分「刚点选窗体」与「对已选窗体操作」）。
    private var windowArmed = false
    private var windowRegion: NSRect = .zero
    private var finished = false
    private var previousApp: NSRunningApplication?
    private var mouseMonitors: [Any] = []

    init(mode: Mode) {
        self.mode = mode
        self.hintScreen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    func show() {
        previousApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)

        for screen in NSScreen.screens {
            let window = ScreenshotOverlayWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.collectionBehavior = [
                .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle,
            ]
            window.acceptsMouseMovedEvents = true
            window.ignoresMouseEvents = false

            let view = ScreenshotSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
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

        hovered = WindowPicker.window(at: NSEvent.mouseLocation, excludingPID: getpid())
        refresh()

        // 覆盖层视图的 tracking area 在部分屏幕上收不到 mouseMoved；
        // 再挂一层事件监听，保证 hover 到哪个窗体就高亮哪个窗体。
        let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            self?.mouseMoved(to: NSEvent.mouseLocation)
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            DispatchQueue.main.async { self?.mouseMoved(to: NSEvent.mouseLocation) }
        }
        mouseMonitors = [local, global].compactMap { $0 }

        if let autoSelectRect {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self, !self.finished else { return }
                NSLog("screenshot: 自动选区触发")
                self.selection = autoSelectRect
                self.refresh()
                self.finish(rect: autoSelectRect)
            }
        }
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        closeOverlays()
        onCancel?()
    }

    // MARK: 输入

    func mouseDown(at point: NSPoint) {
        guard !finished else { return }
        switch mode {
        case .region:
            dragOrigin = point
            selection = NSRect(x: point.x, y: point.y, width: 0, height: 0)
            refresh()
        case .window:
            // 长截屏只选窗口：点中即开始整窗采集，不再画框。
            guard let picked = WindowPicker.window(at: point, excludingPID: getpid()) else { return }
            pickedWindow = picked
            hovered = picked
            finished = true
            closeOverlays()
            let callback = onWindow
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { callback?(picked, nil, point) }
        case .windowFrame:
            // 手动拼接：第一次按下只锁定窗口，随后由用户拖出自己的取景范围。
            guard let picked = WindowPicker.window(at: point, excludingPID: getpid()) else { return }
            pickedWindow = picked
            hovered = picked
            windowDragOrigin = point
            windowRegion = NSRect(origin: point, size: .zero)
            windowArmed = true
            refresh()
        }
    }

    func mouseDragged(to point: NSPoint) {
        switch mode {
        case .region:
            guard let origin = dragOrigin else { return }
            selection = NSRect(
                x: min(origin.x, point.x),
                y: min(origin.y, point.y),
                width: abs(point.x - origin.x),
                height: abs(point.y - origin.y)
            )
        case .window, .windowFrame:
            guard let origin = windowDragOrigin, let window = pickedWindow else { return }
            let raw = NSRect(
                x: min(origin.x, point.x),
                y: min(origin.y, point.y),
                width: abs(point.x - origin.x),
                height: abs(point.y - origin.y)
            )
            windowRegion = raw.intersection(window.appKitBounds)
            if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
                NSLog("screenshot: window drag raw=%@ region=%@", NSStringFromRect(raw), NSStringFromRect(windowRegion))
            }
        }
        refresh()
    }

    func mouseUp(at point: NSPoint) {
        guard !finished else { return }
        switch mode {
        case .region:
            guard let origin = dragOrigin else { return }
            dragOrigin = nil
            guard selection.width >= 8, selection.height >= 8 else {
                _ = origin
                selection = .zero
                refresh()
                return
            }
            finish(rect: selection)
        case .window, .windowFrame:
            guard let picked = pickedWindow else { return }
            // 第一次点击只选窗体，保持覆盖层继续等第二次拖框/点击。
            guard windowArmed else {
                refresh()
                return
            }
            windowDragOrigin = nil
            windowArmed = false
            finished = true
            // 拖出足够大的框就截框内区域，否则截整个窗口
            let region: NSRect? = (windowRegion.width >= 16 && windowRegion.height >= 16) ? windowRegion : nil
            if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
                NSLog("screenshot: window up region=%@ -> %@", NSStringFromRect(windowRegion), region == nil ? "整窗" : "框选")
            }
            closeOverlays()
            let callback = onWindow
            let anchor = point
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { callback?(picked, region, anchor) }
        }
    }

    func mouseMoved(to point: NSPoint) {
        switch mode {
        case .region: return
        case .window, .windowFrame: break
        }
        guard !finished else { return }
        // 已选窗体后不再跟随鼠标换高亮，避免画框过程中跳到别的窗。
        if pickedWindow != nil { return }
        let picked = WindowPicker.window(at: point, excludingPID: getpid())
        if picked?.id != hovered?.id {
            hovered = picked
            syncRaisedWindow(picked)
            refresh()
        }
    }

    /// hover 到哪个窗就把它临时提到最前，鼠标移开（或换到别的窗）时还原原 z 序。
    private func syncRaisedWindow(_ target: PickerWindow?) {
        if raisedWindow?.id == target?.id { return }
        if let back = raisedRestore { WindowPicker.raise(back) }
        raisedWindow = nil
        raisedRestore = nil
        guard let target, target.id != pickedWindow?.id else { return }
        let above = WindowPicker.windowAbove(target)
        if WindowPicker.raise(target) {
            raisedWindow = target
            raisedRestore = above
        }
    }

    private func finish(rect: NSRect) {
        guard !finished else { return }
        finished = true
        let clamped = rect.intersection(ScreenshotGeometry.allScreensBounds())
        closeOverlays()
        guard clamped.width >= 8, clamped.height >= 8 else {
            onCancel?()
            return
        }
        let callback = onRect
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { callback?(clamped) }
    }

    private func closeOverlays() {
        if pickedWindow?.id != raisedWindow?.id { syncRaisedWindow(nil) }
        for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
        mouseMonitors.removeAll()
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        views.removeAll()
        if let previousApp {
            if #available(macOS 14.0, *) {
                previousApp.activate()
            } else {
                previousApp.activate(options: [])
            }
        }
    }

    private func refresh() {
        for view in views { view.needsDisplay = true }
    }

    // MARK: 绘制

    func draw(in view: ScreenshotSelectionView) {
        guard let window = view.window else { return }
        let frame = window.frame

        func local(_ rect: NSRect) -> NSRect {
            NSRect(
                x: rect.minX - frame.minX,
                y: rect.minY - frame.minY,
                width: rect.width,
                height: rect.height
            )
        }

        switch mode {
        case .region:
            if selection.width > 0, selection.height > 0 {
                let hole = local(selection)
                drawDim(around: hole, in: view, alpha: 0.30)
                drawSelectionBorder(hole, in: view)
                let sizeText = "\(Int(selection.width.rounded())) × \(Int(selection.height.rounded()))"
                let y = hole.minY > 30 ? hole.minY - 26 : hole.maxY + 6
                drawTextTag(sizeText, at: NSPoint(x: hole.minX + 2, y: y), fontSize: 12)
            } else {
                drawDimFull(in: view, alpha: 0.30)
            }
            if window.frame == hintScreen.frame {
                drawHint(in: view)
            }

        case .window, .windowFrame:
            if let hovered {
                let windowHole = local(hovered.appKitBounds)
                let regionHole = local(windowRegion)
                let hole = (windowRegion.width > 0 && windowRegion.height > 0) ? regionHole : windowHole
                drawDim(around: hole, in: view, alpha: 0.34)
                let path = NSBezierPath(rect: windowHole.intersection(view.bounds))
                NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
                path.lineWidth = 1
                path.stroke()
                if hole != windowHole {
                    drawSelectionBorder(hole, in: view)
                    let sizeText = "\(Int(windowRegion.width.rounded())) × \(Int(windowRegion.height.rounded()))"
                    let y = hole.minY > 30 ? hole.minY - 26 : hole.maxY + 6
                    drawTextTag(sizeText, at: NSPoint(x: hole.minX + 2, y: y), fontSize: 12)
                }

                let label = hovered.displayName
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.white,
                ]
                let size = (label as NSString).size(withAttributes: attrs)
                var labelPoint = NSPoint(x: hole.minX + 2, y: hole.maxY + 6)
                if labelPoint.y > view.bounds.height - 30 {
                    labelPoint.y = hole.minY - 26
                }
                let box = NSRect(
                    x: min(labelPoint.x, view.bounds.maxX - size.width - 18),
                    y: labelPoint.y,
                    width: size.width + 16,
                    height: size.height + 6
                )
                NSColor.black.withAlphaComponent(0.68).setFill()
                NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
                (label as NSString).draw(at: NSPoint(x: box.minX + 8, y: box.minY + 3), withAttributes: attrs)
            } else {
                drawDimFull(in: view, alpha: 0.24)
            }
            if window.frame == hintScreen.frame {
                drawHint(in: view)
            }
        }
    }

    private func drawSelectionBorder(_ hole: NSRect, in view: ScreenshotSelectionView) {
        let clipped = hole.intersection(view.bounds)
        guard clipped.width > 0, clipped.height > 0 else { return }
        let path = NSBezierPath(rect: clipped)
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = 1.5
        path.stroke()

        // 四角小方块，像系统的截图选区
        let handle: CGFloat = 6
        NSColor.controlAccentColor.setFill()
        let corners = [
            NSPoint(x: clipped.minX, y: clipped.minY),
            NSPoint(x: clipped.maxX, y: clipped.minY),
            NSPoint(x: clipped.minX, y: clipped.maxY),
            NSPoint(x: clipped.maxX, y: clipped.maxY),
        ]
        for point in corners {
            NSBezierPath(rect: NSRect(
                x: point.x - handle / 2,
                y: point.y - handle / 2,
                width: handle,
                height: handle
            )).fill()
        }
    }

    private func drawDimFull(in view: NSView, alpha: CGFloat) {
        NSColor.black.withAlphaComponent(alpha).setFill()
        NSBezierPath(rect: view.bounds).fill()
    }

    private func drawDim(around hole: NSRect, in view: NSView, alpha: CGFloat) {
        let bounds = view.bounds
        let clipped = hole.intersection(bounds)
        guard clipped.width > 0, clipped.height > 0 else {
            drawDimFull(in: view, alpha: alpha)
            return
        }
        NSColor.black.withAlphaComponent(alpha).setFill()
        let rects = [
            NSRect(x: bounds.minX, y: clipped.maxY, width: bounds.width, height: bounds.maxY - clipped.maxY),
            NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: clipped.minY - bounds.minY),
            NSRect(x: bounds.minX, y: clipped.minY, width: clipped.minX - bounds.minX, height: clipped.height),
            NSRect(x: clipped.maxX, y: clipped.minY, width: bounds.maxX - clipped.maxX, height: clipped.height),
        ]
        for rect in rects where rect.width > 0 && rect.height > 0 {
            NSBezierPath(rect: rect).fill()
        }
    }

    private var hintText: String {
        switch mode {
        case .region:
            return "拖拽选择截屏区域　·　Esc 取消"
        case .window:
            return pickedWindow == nil
                ? "① 单击选择要滚动的窗体　·　Esc 取消"
                : "② 在窗体中拖拽框选区域（直接单击截整窗）　·　Esc 取消"
        case .windowFrame:
            return pickedWindow == nil
                ? "① 单击选择要拼接的窗口　·　Esc 取消"
                : "② 拖出取景范围，之后它就是这个相机　·　Esc 取消"
        }
    }

    private func drawHint(in view: NSView) {
        let text = hintText
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let box = NSRect(
            x: (view.bounds.width - size.width - 32) / 2,
            y: view.bounds.height - 76,
            width: size.width + 32,
            height: 32
        )
        NSColor.black.withAlphaComponent(0.66).setFill()
        NSBezierPath(roundedRect: box, xRadius: 16, yRadius: 16).fill()
        (text as NSString).draw(at: NSPoint(x: box.minX + 16, y: box.minY + 8), withAttributes: attrs)
    }

    private func drawTextTag(_ text: String, at point: NSPoint, fontSize: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let box = NSRect(x: point.x, y: point.y, width: size.width + 16, height: size.height + 8)
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        (text as NSString).draw(at: NSPoint(x: box.minX + 8, y: box.minY + 4), withAttributes: attrs)
    }
}

// MARK: - 长截屏拼接

enum ScreenshotStitcher {
    /// 整窗截屏时底部保留边距（窗口圆角/底边装饰）；框选区域按整块内容处理，不裁边。
    static let bottomMargin = 36
    /// 小于这个像素数视为画面没有移动
    static let minOffset = 3
    /// 整幅平均差低于此值视为同一画面（同一窗口连续两帧通常是逐像素相同）
    static let identicalScore = 0.6

    struct Segment {
        let frameIndex: Int
        let sourceX: Int
        let sourceY: Int
        let sourceWidth: Int
        let sourceHeight: Int
        var destX: Int
        var destY: Int
    }

    struct Match {
        let dx: Int
        let dy: Int
        let score: Double
    }

    /// 二维灰度签名：最多 160×160，保持长宽比。
    struct Signature2D {
        let width: Int
        let height: Int
        let imageWidth: Int
        let imageHeight: Int
        let data: [UInt8]
    }

    /// 把图压成最多 160×160 灰度签名；data 第 0 行是图像最上面一行。
    static func signature2D(of image: CGImage, maxDim: Int = 160) -> Signature2D? {
        let scale = Double(maxDim) / Double(max(image.width, image.height))
        let sw = max(2, Int(round(Double(image.width) * scale)))
        let sh = max(2, Int(round(Double(image.height) * scale)))
        guard sw > 1, sh > 1 else { return nil }
        var data = [UInt8](repeating: 0, count: sw * sh)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok: Bool = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                    data: base, width: sw, height: sh,
                    bitsPerComponent: 8, bytesPerRow: sw,
                    space: colorSpace, bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            context.interpolationQuality = .low
            // CGContext 的 bitmap data 第 0 行是图像底部（左下原点）。
            // estimateScroll 的 dy 语义与之一致：dy<0 = 内容上移（向下滚）。
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(sw), height: CGFloat(sh)))
            return true
        }
        guard ok else { return nil }
        return Signature2D(width: sw, height: sh, imageWidth: image.width, imageHeight: image.height, data: data)
    }

    /// 二维签名整幅平均差；判断两帧是否同一画面。
    static func meanDifference2D(_ a: Signature2D, _ b: Signature2D) -> Double {
        let w = a.width, h = a.height
        guard w == b.width, h == b.height, w > 2, h > 2 else { return .greatestFiniteMagnitude }
        var total = 0
        var samples = 0
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                total += abs(Int(a.data[y * w + x]) - Int(b.data[y * w + x]))
                samples += 1
                x += 4
            }
            y += 4
        }
        return Double(total) / Double(max(1, samples))
    }

    /// 估计二维滚动位移。返回 (dx, dy)：
    /// - dy > 0：内容向下移（用户向上滚）→ 新内容在顶部
    /// - dy < 0：内容向上移（用户向下滚）→ 新内容在底部
    /// - dx > 0：内容向右移（用户向左滚）→ 新内容在左侧
    /// - dx < 0：内容向左移（用户向右滚）→ 新内容在右侧
    ///
    /// 粗到细搜索：先以步长 4 扫全范围，再在最优解附近以步长 1 精修。
    /// 结果坐标是原始像素（签名坐标 × 缩放比，四舍五入）。
    /// 已知滚动位移（方向键/按钮产生）时，只在期望位移附近验证，避免长文/重复行误匹配。
    static func estimateScrollExact(
        previous: Signature2D,
        next: Signature2D,
        expectedDx: Int,
        expectedDy: Int,
        tolerance: Int = 28,
        maxDx: Int,
        maxDy: Int
    ) -> Match? {
        let sw = previous.width, sh = previous.height
        guard sw == next.width, sh == next.height, sw > 4, sh > 4 else { return nil }
        let sxScale = Double(previous.imageWidth) / Double(sw)
        let syScale = Double(previous.imageHeight) / Double(sh)
        let maxSx = max(1, min(sw - 10, Int(round(Double(maxDx) / sxScale))))
        let maxSy = max(1, min(sh - 10, Int(round(Double(maxDy) / syScale))))
        let prefSx = Int(round(Double(expectedDx) / sxScale))
        let prefSy = Int(round(Double(expectedDy) / syScale))
        // 只允许在预期的那一个轴上大幅浮动（浏览器实际滚动量常与请求值不同），
        // 另一个轴严格锁死，避免再次匹配成对角位移。
        let tolX = abs(expectedDx) == 0
            ? 2
            : max(4, Int(round(Double(maxDx) / sxScale)))
        let tolY = abs(expectedDy) == 0
            ? 2
            : max(4, Int(round(Double(maxDy) / syScale)))

        func measure(_ ssx: Int, _ ssy: Int, step: Int) -> Double {
            let xStart = max(0, -ssx)
            let xEnd = min(sw, sw - ssx)
            let yStart = max(0, -ssy)
            let yEnd = min(sh, sh - ssy)
            guard xEnd > xStart, yEnd > yStart else { return .greatestFiniteMagnitude }
            var total = 0
            var samples = 0
            var textTotal = 0
            var textSamples = 0
            var y = yStart
            while y < yEnd {
                var x = xStart
                while x < xEnd {
                    let p = y * sw + x
                    let n = (y + ssy) * sw + (x + ssx)
                    let pv = Int(previous.data[p])
                    let nv = Int(next.data[n])
                    let diff = abs(pv - nv)
                    total += diff
                    samples += 1
                    // 深色背景里只重点比较文字/亮色边缘，避免大面积黑色背景把对齐分数压平。
                    if pv > 48 || nv > 48 {
                        textTotal += diff
                        textSamples += 1
                    }
                    x += step
                }
                y += step
            }
            if textSamples >= 4 {
                return Double(textTotal) / Double(textSamples)
            }
            return Double(total) / Double(max(1, samples))
        }

        var best = Match(dx: expectedDx, dy: expectedDy, score: Double.greatestFiniteMagnitude)
        var bestSx = prefSx, bestSy = prefSy
        let loSx = max(-maxSx, prefSx - tolX), hiSx = min(maxSx, prefSx + tolX)
        let loSy = max(-maxSy, prefSy - tolY), hiSy = min(maxSy, prefSy + tolY)
        var sy = loSy
        while sy <= hiSy {
            var sx = loSx
            while sx <= hiSx {
                let score = measure(sx, sy, step: 2)
                if score < best.score {
                    best = Match(
                        dx: Int(round(Double(sx) * sxScale)),
                        dy: Int(round(Double(sy) * syScale)),
                        score: score
                    )
                    bestSx = sx; bestSy = sy
                }
                sx += 1
            }
            sy += 1
        }
        if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            NSLog("screenshot: exact pref=(%d,%d) best=(%d,%d) score=%.2f", expectedDx, expectedDy, best.dx, best.dy, best.score)
        }
        // 单轴滚动时锁死另一个轴，避免逐帧累积成斜向漂移、画布变宽和两侧接缝。
        if expectedDx == 0 { best = Match(dx: 0, dy: best.dy, score: best.score) }
        if expectedDy == 0 { best = Match(dx: best.dx, dy: 0, score: best.score) }
        // 实际位移方向与请求方向相反，说明只是页面回弹/抖动，不能当作新增内容拼接。
        if expectedDx != 0, best.dx != 0, (best.dx < 0) != (expectedDx < 0) { return nil }
        if expectedDy != 0, best.dy != 0, (best.dy < 0) != (expectedDy < 0) { return nil }
        // 精确验证不过关：深色背景/稀疏文字会让对齐分数偏高；只要两帧整体明显不同，
        // 就按已知方向和请求步长续接，避免整段被当成未变化。
        guard best.score <= 8.0 else {
            if meanDifference2D(previous, next) > identicalScore {
                return Match(dx: expectedDx, dy: expectedDy, score: best.score)
            }
            return nil
        }
        // 稀疏文字/深色背景下，零位移的背景差可能最低；但两帧整体明显不同，
        // 说明确实发生了滚动。此时按已知方向和请求步长续接，避免整段被当成未变化。
        if abs(best.dx) < minOffset, abs(best.dy) < minOffset,
           meanDifference2D(previous, next) > identicalScore {
            return Match(dx: expectedDx, dy: expectedDy, score: best.score)
        }
        return best
    }

    static func estimateScroll(
        previous: Signature2D,
        next: Signature2D,
        preferred: (dx: Int, dy: Int)? = nil,
        maxDx: Int,
        maxDy: Int
    ) -> Match? {
        let sw = previous.width, sh = previous.height
        guard sw == next.width, sh == next.height, sw > 4, sh > 4 else { return nil }

        // 缩放比：签名坐标 → 原始像素
        let sxScale = Double(previous.imageWidth) / Double(sw)
        let syScale = Double(previous.imageHeight) / Double(sh)

        // 签名坐标搜索范围：受帧尺寸和最小重叠双重限制（至少 20 像素重叠）
        let maxSx = max(1, min(sw - 40, Int(round(Double(maxDx) / sxScale))))
        let maxSy = max(1, min(sh - 40, Int(round(Double(maxDy) / syScale))))

        func measure(_ ssx: Int, _ ssy: Int, step: Int) -> Double {
            let xStart = max(0, -ssx)
            let xEnd = min(sw, sw - ssx)
            let yStart = max(0, -ssy)
            let yEnd = min(sh, sh - ssy)
            guard xEnd > xStart, yEnd > yStart else { return .greatestFiniteMagnitude }
            var total = 0
            var samples = 0
            var y = yStart
            while y < yEnd {
                var x = xStart
                while x < xEnd {
                    let p = y * sw + x
                    let n = (y + ssy) * sw + (x + ssx)
                    total += abs(Int(previous.data[p]) - Int(next.data[n]))
                    samples += 1
                    x += step
                }
                y += step
            }
            return Double(total) / Double(max(1, samples))
        }

        let still = measure(0, 0, step: 2)
        if still <= identicalScore {
            return Match(dx: 0, dy: 0, score: still)
        }

        // 粗搜索：步长 4
        var bestSx = 0, bestSy = 0
        var bestScore = still
        var ssy = -maxSy
        while ssy <= maxSy {
            var ssx = -maxSx
            while ssx <= maxSx {
                if abs(ssx) < 4, abs(ssy) < 4 { ssx += 4; continue }  // 跳过原点附近
                let score = measure(ssx, ssy, step: 4)
                if score < bestScore - 0.5 {
                    bestScore = score
                    bestSx = ssx
                    bestSy = ssy
                } else if score <= bestScore + 0.5,
                          abs(ssx) + abs(ssy) < abs(bestSx) + abs(bestSy) {
                    // 等分时优先小位移（避免周期性图案导致大位移误匹配）
                    bestScore = score
                    bestSx = ssx
                    bestSy = ssy
                }
                ssx += 4
            }
            ssy += 4
        }

        // 优先窗口：上一次位移附近先搜
        if let pref = preferred {
            let prefSx = Int(round(Double(pref.dx) / sxScale))
            let prefSy = Int(round(Double(pref.dy) / syScale))
            let loSx = max(-maxSx, prefSx - 8)
            let hiSx = min(maxSx, prefSx + 8)
            let loSy = max(-maxSy, prefSy - 8)
            let hiSy = min(maxSy, prefSy + 8)
            var sBestScore = bestScore
            var sBestSx = bestSx, sBestSy = bestSy
            var sy = loSy
            while sy <= hiSy {
                var sx = loSx
                while sx <= hiSx {
                    if abs(sx) < 4, abs(sy) < 4 { sx += 1; continue }
                    let score = measure(sx, sy, step: 2)
                    if score < sBestScore - 0.3 {
                        sBestScore = score
                        sBestSx = sx
                        sBestSy = sy
                    }
                    sx += 1
                }
                sy += 1
            }
            if sBestScore < bestScore {
                bestScore = sBestScore
                bestSx = sBestSx
                bestSy = sBestSy
            }
        }

        // 精搜索：最优解附近步长 1
        let fineSx = max(-maxSx, bestSx - 4)
        let fineHiSx = min(maxSx, bestSx + 4)
        let fineSy = max(-maxSy, bestSy - 4)
        let fineHiSy = min(maxSy, bestSy + 4)
        var fBestScore = bestScore
        var fBestSx = bestSx, fBestSy = bestSy
        var sy = fineSy
        while sy <= fineHiSy {
            var sx = fineSx
            while sx <= fineHiSx {
                if abs(sx) < 4, abs(sy) < 4 { sx += 1; continue }
                let score = measure(sx, sy, step: 1)
                if score < fBestScore - 0.2 {
                    fBestScore = score
                    fBestSx = sx
                    fBestSy = sy
                }
                sx += 1
            }
            sy += 1
        }

        let dx = Int(round(Double(fBestSx) * sxScale))
        let dy = Int(round(Double(fBestSy) * syScale))

        // 必须比「画面没动」明显更对齐
        let limit = max(1.0, still * 0.6)
        guard (dx != 0 || dy != 0),
              abs(dx) >= minOffset || abs(dy) >= minOffset,
              fBestScore <= min(limit, 40) else { return nil }
        return Match(dx: dx, dy: dy, score: fBestScore)
    }

    /// 把不同抓帧通道（SCK 1x / screencapture 2x）得到的帧统一到同一尺寸，
    /// 否则签名行号对不上，后面会整段整段丢掉。
    /// 把图像缩到 240 宽，生成逐行/逐列的边缘强度投影，用于像素级对齐。
    private static func grayProjection(_ image: CGImage, vertical: Bool) -> [Double]? {
        let w = 240
        let h = max(8, image.height)
        var data = [UInt8](repeating: 0, count: w * h)
        var ok = false
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                    data: base, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            ok = true
        }
        guard ok else { return nil }
        if vertical {
            var rows = [Double](repeating: 0, count: h)
            for y in 0..<h {
                var sum = 0
                for x in 0..<(w - 1) {
                    sum += abs(Int(data[y * w + x]) - Int(data[y * w + x + 1]))
                }
                rows[y] = Double(sum) / Double(w - 1)
            }
            return rows
        }
        var cols = [Double](repeating: 0, count: w)
        for x in 0..<w {
            var sum = 0
            for y in 0..<(h - 1) {
                sum += abs(Int(data[y * w + x]) - Int(data[(y + 1) * w + x]))
            }
            cols[x] = Double(sum) / Double(h - 1)
        }
        return cols
    }

    private static func refineOffset(
        previous: CGImage, next: CGImage, approx: Int, radius: Int, vertical: Bool
    ) -> Int? {
        guard let a = grayProjection(previous, vertical: vertical),
              let b = grayProjection(next, vertical: vertical), a.count == b.count else { return nil }
        let n = a.count
        var best = approx
        var bestScore = Double.greatestFiniteMagnitude
        for shift in (approx - radius)...(approx + radius) {
            let start = max(0, -shift)
            let end = min(n, n - shift)
            guard end - start > n / 4 else { continue }
            var total = 0.0
            var count = 0
            var i = start
            while i < end {
                total += abs(a[i] - b[i + shift])
                count += 1
                i += 2
            }
            let score = total / Double(max(1, count))
            if score < bestScore {
                bestScore = score
                best = shift
            }
        }
        return bestScore.isFinite ? best : nil
    }

    /// 在整帧范围内用投影找真实位移，避免签名匹配失败时用“请求步长”硬拼造成大段重复。
    private static func projectionShift(previous: CGImage, next: CGImage, limit: Int, vertical: Bool) -> Int? {
        guard let a = grayProjection(previous, vertical: vertical),
              let b = grayProjection(next, vertical: vertical), a.count == b.count else { return nil }
        let n = a.count
        let bound = max(4, min(limit, n - 16))
        func score(_ shift: Int) -> Double? {
            let start = max(0, -shift)
            let end = min(n, n - shift)
            guard end - start > n / 5 else { return nil }
            var total = 0.0
            var count = 0
            var i = start
            while i < end {
                total += abs(a[i] - b[i + shift])
                count += 1
                i += 2
            }
            return total / Double(max(1, count))
        }
        guard let baseline = score(0) else { return nil }
        var best = 0
        var bestScore = baseline
        for shift in -bound...bound where abs(shift) >= 2 {
            guard let s = score(shift), s < bestScore else { continue }
            bestScore = s
            best = shift
        }
        guard best != 0, bestScore <= max(1.5, baseline * 0.65) else { return nil }
        return best
    }

    static func estimateVerticalShift(previous: CGImage, next: CGImage, limit: Int) -> Int? {
        projectionShift(previous: previous, next: next, limit: limit, vertical: true)
    }

    static func estimateHorizontalShift(previous: CGImage, next: CGImage, limit: Int) -> Int? {
        // 文本页有大面积留白，逐像素灰度差会被白底稀释，容易选到很小的假位移。
        // 改成只比对“有笔画”的像素（墨迹掩码），横向位移更可靠。
        guard let a = grayPixels(previous), let b = grayPixels(next), a.w == b.w, a.h == b.h else { return nil }
        let w = a.w, h = a.h
        let threshold: UInt8 = 200
        var inkA = [Bool](repeating: false, count: w * h)
        var inkB = [Bool](repeating: false, count: w * h)
        for i in 0..<(w * h) {
            inkA[i] = a.data[i] < threshold
            inkB[i] = b.data[i] < threshold
        }
        let bound = max(4, min(limit, w - 8))
        func score(_ shift: Int) -> Double? {
            let start = max(0, -shift)
            let end = min(w, w - shift)
            guard end - start > w / 4 else { return nil }
            var mismatched = 0.0
            var union = 0.0
            var x = start
            while x < end {
                var y = 0
                while y < h {
                    let idxA = y * w + x
                    let idxB = y * w + x + shift
                    let va = inkA[idxA]
                    let vb = inkB[idxB]
                    if va || vb {
                        union += 1
                        if va != vb { mismatched += 1 }
                    }
                    y += 2
                }
                x += 2
            }
            guard union > 200 else { return nil }
            return mismatched / union
        }
        guard let baseline = score(0) else { return nil }
        var best = 0
        var bestScore = baseline
        for shift in -bound...bound where abs(shift) >= 2 {
            guard let s = score(shift), s < bestScore else { continue }
            bestScore = s
            best = shift
        }
        guard best != 0, bestScore <= max(0.02, baseline * 0.6) else { return nil }
        return best
    }

    private static func grayPixels(_ image: CGImage) -> (w: Int, h: Int, data: [UInt8])? {
        let w = 240
        let h = max(16, min(360, image.height * w / max(1, image.width)))
        var data = [UInt8](repeating: 0, count: w * h)
        var ok = false
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                    data: base, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            ok = true
        }
        return ok ? (w, h, data) : nil
    }

    /// 签名分辨率对齐只有几像素误差，拼图边缘仍可能重复一两行；在原始帧上做行/列投影精修。
    static func refineDy(previous: CGImage, next: CGImage, approx: Int) -> Int {
        refineOffset(previous: previous, next: next, approx: approx, radius: 10, vertical: true) ?? approx
    }

    static func refineDx(previous: CGImage, next: CGImage, approx: Int) -> Int {
        refineOffset(previous: previous, next: next, approx: approx, radius: 10, vertical: false) ?? approx
    }

    static func resized(_ image: CGImage, width: Int, height: Int) -> CGImage? {        guard width > 1, height > 1 else { return nil }
        if image.width == width, image.height == height { return image }
        var data = [UInt8](repeating: 0, count: width * height * 4)
        var output: CGImage?
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }
            context.interpolationQuality = .high
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            output = context.makeImage()
        }
        return output
    }

    static func compose(frames: [CGImage], segments: [Segment], canvasWidth: Int, canvasHeight: Int) -> CGImage? {
        guard canvasWidth > 0, canvasHeight > 0, canvasWidth <= 100000, canvasHeight <= 100000, !frames.isEmpty else { return nil }
        // 归一化负坐标（向上/左滚动时 dest 可能为负）
        var minX = 0, minY = 0
        for seg in segments {
            minX = min(minX, seg.destX)
            minY = min(minY, seg.destY)
        }
        let shiftX = -minX, shiftY = -minY
        var data = [UInt8](repeating: 0, count: canvasWidth * canvasHeight * 4)
        var output: CGImage?
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: canvasWidth,
                    height: canvasHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: canvasWidth * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }
            context.interpolationQuality = .none
            context.setFillColor(NSColor.white.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))

            for segment in segments {
                guard segment.frameIndex >= 0, segment.frameIndex < frames.count,
                      segment.sourceWidth > 0, segment.sourceHeight > 0 else { continue }
                let frame = frames[segment.frameIndex]
                let sourceX = min(segment.sourceX, frame.width)
                let sourceY = min(segment.sourceY, frame.height)
                let cropWidth = min(segment.sourceWidth, frame.width - sourceX)
                let cropHeight = min(segment.sourceHeight, frame.height - sourceY)
                guard cropWidth > 0, cropHeight > 0 else { continue }
                // frame 的数据顺序：data[0] 对应逻辑 y=0（视觉顶部），
                // 所以 sourceY 直接作为 cropping 的 y（无需翻转）。
                let cropRect = CGRect(
                    x: sourceX,
                    y: sourceY,
                    width: cropWidth,
                    height: cropHeight
                )
                guard let cropped = frame.cropping(to: cropRect) else { continue }
                let dx = segment.destX + shiftX
                let dy = segment.destY + shiftY
                guard dx >= 0, dy >= 0, dx + cropWidth <= canvasWidth, dy + cropHeight <= canvasHeight else { continue }
                context.draw(
                    cropped,
                    in: CGRect(
                        x: dx,
                        y: canvasHeight - dy - cropHeight,
                        width: cropWidth,
                        height: cropHeight
                    )
                )
            }
            output = context.makeImage()
        }
        return output
    }
}

// MARK: - 长截屏拼接状态机

/// 只处理「已经裁成框内区域」的帧：根据滚动方向（上/下/左/右）把新帧里的新内容
/// 追加到画布对应边，支持四方向滚动。画布可向任意方向扩展。
final class LongCaptureAssembler {
    enum AppendOutcome {
        case appended(ScreenshotStitcher.Match)
        case unchanged
        case rejected
        /// 滚动过快/跳转太远，和上一段完全对不上，只能整帧续上（可能留下一条接缝）
        case resynced
    }

    private(set) var frames: [CGImage] = []
    private(set) var segments: [ScreenshotStitcher.Segment] = []
    private(set) var canvasWidth = 0
    private(set) var canvasHeight = 0
    private(set) var lastOffset: (dx: Int, dy: Int)?

    private let bottomMargin: Int
    private var anchor: ScreenshotStitcher.Signature2D?
    private var rejectedStreak = 0
    var frameWidth = 0
    var frameHeight = 0
    /// 上一帧在画布中的左上角坐标
    private var prevFrameX = 0
    private var prevFrameY = 0

    var frameCount: Int { frames.count }
    var canvasArea: Int { canvasWidth * canvasHeight }
    var keptHeight: Int { max(0, frameHeight - bottomMargin) }

    init(bottomMargin: Int) {
        self.bottomMargin = max(0, bottomMargin)
    }

    /// 第一帧：整块保留（框选区域）或保留到窗口底部边距以上（整窗）。
    func begin(frame: CGImage) -> Bool {
        guard let sig = ScreenshotStitcher.signature2D(of: frame) else { return false }
        let kept = frame.height - bottomMargin
        guard frame.width > 1, kept > 8 else { return false }

        frames = [frame]
        segments = [ScreenshotStitcher.Segment(
            frameIndex: 0,
            sourceX: 0, sourceY: 0,
            sourceWidth: frame.width, sourceHeight: kept,
            destX: 0, destY: 0
        )]
        canvasWidth = frame.width
        canvasHeight = kept
        frameWidth = frame.width
        frameHeight = frame.height
        anchor = sig
        lastOffset = nil
        rejectedStreak = 0
        prevFrameX = 0
        prevFrameY = 0
        return true
    }

    /// 手动模式专用：用户自由滚动/拖拽，没有请求位移可参考，只接受二维墨迹对齐的高置信结果。
    func appendManual(frame: CGImage) -> AppendOutcome {
        guard let prev = frames.last, let sig = ScreenshotStitcher.signature2D(of: frame) else {
            return .rejected
        }
        let kept = keptHeight
        let aligned = LongCaptureAligner.alignVerticalPage(
            previous: prev, next: frame, maxDy: kept - 8
        ) ?? LongCaptureAligner.align(
            previous: prev,
            next: frame,
            expectedDx: nil,
            expectedDy: nil,
            maxDx: frameWidth - 8,
            maxDy: kept - 8
        )
        guard let aligned,
              aligned.confidence >= 0.55,
              (aligned.dy <= -2 || abs(aligned.dx) >= 20) else {
            return .rejected
        }
        let match = ScreenshotStitcher.Match(dx: aligned.dx, dy: aligned.dy, score: aligned.confidence)
        let regions = newContentRegions(dx: match.dx, dy: match.dy, frameW: frameWidth, keptH: kept)
        addSegments(for: regions, frameIndex: frames.count)
        frames.append(frame)
        anchor = sig
        lastOffset = (match.dx, match.dy)
        prevFrameX -= match.dx
        prevFrameY -= match.dy
        rejectedStreak = 0
        return .appended(match)
    }

    func append(frame raw: CGImage, preferredDx: Int? = nil, preferredDy: Int? = nil) -> AppendOutcome {
        guard let anchor, !frames.isEmpty,
              let frame = ScreenshotStitcher.resized(raw, width: frameWidth, height: frameHeight),
              let sig = ScreenshotStitcher.signature2D(of: frame) else {
            return .rejected
        }

        let kept = keptHeight
        guard kept > 8 else { return .rejected }

        let pref = lastOffset ?? ((preferredDx ?? 0), (preferredDy ?? 0))
        if let edx = preferredDx, let edy = preferredDy {
            // 统一交给二维对齐器：只信实测位移，不再按请求步长兜底。
            guard let prev = frames.last,
                  let aligned = LongCaptureAligner.align(
                    previous: prev,
                    next: frame,
                    expectedDx: edx,
                    expectedDy: edy,
                    maxDx: frameWidth - 8,
                    maxDy: kept - 8
                  ) else {
                if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
                    NSLog("screenshot: 对齐失败 expected=(%d,%d) 视为未变化", edx, edy)
                }
                rejectedStreak = 0
                return .unchanged
            }
            let refined = ScreenshotStitcher.Match(
                dx: aligned.dx, dy: aligned.dy, score: aligned.confidence
            )
            if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
                NSLog("screenshot: 二维对齐 expected=(%d,%d) actual=(%d,%d) conf=%.2f overlap=%.2f",
                      edx, edy, refined.dx, refined.dy, aligned.confidence, aligned.overlap)
            }
            let refinedRegions = newContentRegions(dx: refined.dx, dy: refined.dy, frameW: frameWidth, keptH: kept)
            addSegments(for: refinedRegions, frameIndex: frames.count)
            frames.append(frame)
            self.anchor = sig
            lastOffset = (refined.dx, refined.dy)
            prevFrameX -= refined.dx
            prevFrameY -= refined.dy
            rejectedStreak = 0
            return .appended(refined)
        }
        if let match = ScreenshotStitcher.estimateScroll(
            previous: anchor,
            next: sig,
            preferred: (pref.0, pref.1),
            maxDx: frameWidth,
            maxDy: kept
        ) {
            if abs(match.dx) < ScreenshotStitcher.minOffset,
               abs(match.dy) < ScreenshotStitcher.minOffset {
                rejectedStreak = 0
                return .unchanged
            }

            // match.dy<0 = 向下滚 = 新内容在底部；newContentRegions 的 dy<0 分支
            // 正是「新内容在底部」，两者同约定，直接传。
            let regions = newContentRegions(
                dx: match.dx, dy: match.dy,
                frameW: frameWidth, keptH: kept
            )
            addSegments(for: regions, frameIndex: frames.count)
            frames.append(frame)
            self.anchor = sig
            lastOffset = (match.dx, match.dy)
            prevFrameX -= match.dx
            // 向下滚（dy<0）：新帧顶部在画布更下方，prevFrameY 增大 |dy|。
            prevFrameY -= match.dy
            rejectedStreak = 0
            return .appended(match)
        }
        // 旧签名匹配失败时，再用二维墨迹对齐兜底（主要用于手动模式/拖拽页面）。
        if let prev = frames.last,
           let aligned = LongCaptureAligner.align(
            previous: prev,
            next: frame,
            expectedDx: nil,
            expectedDy: nil,
            maxDx: frameWidth - 8,
            maxDy: kept - 8
           ) {
            let match = ScreenshotStitcher.Match(dx: aligned.dx, dy: aligned.dy, score: aligned.confidence)
            if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
                NSLog("screenshot: 通用二维对齐 actual=(%d,%d) conf=%.2f overlap=%.2f",
                      aligned.dx, aligned.dy, aligned.confidence, aligned.overlap)
            }
            if abs(match.dx) < ScreenshotStitcher.minOffset,
               abs(match.dy) < ScreenshotStitcher.minOffset {
                rejectedStreak = 0
                return .unchanged
            }
            let regions = newContentRegions(dx: match.dx, dy: match.dy, frameW: frameWidth, keptH: kept)
            addSegments(for: regions, frameIndex: frames.count)
            frames.append(frame)
            self.anchor = sig
            lastOffset = (match.dx, match.dy)
            prevFrameX -= match.dx
            prevFrameY -= match.dy
            rejectedStreak = 0
            return .appended(match)
        }

        rejectedStreak += 1
        let still = ScreenshotStitcher.meanDifference2D(anchor, sig)
        if rejectedStreak >= 3, still >= 15 {
            // 整帧续到当前画布右下角
            addFullFrame(frameIndex: frames.count, keptH: kept)
            var maxX = 0, maxY = 0
            for seg in segments {
                maxX = max(maxX, seg.destX + seg.sourceWidth)
                maxY = max(maxY, seg.destY + seg.sourceHeight)
            }
            prevFrameX = maxX
            prevFrameY = maxY
            frames.append(frame)
            self.anchor = sig
            lastOffset = nil
            rejectedStreak = 0
            return .resynced
        }
        return .rejected
    }

    /// 根据滚动位移 (dx, dy) 计算新内容在新帧中的 source rect + 在画布中的 dest point。
    /// dest 相对于上一帧的画布位置；新帧左上角在 (-dx, -dy)。
    /// 任意区域都满足 dest = source - (dx, dy)，对角线滚动分解为最多 2 个不重叠矩形。
    private func newContentRegions(
        dx: Int, dy: Int,
        frameW: Int, keptH: Int
    ) -> [(source: CGRect, dest: CGPoint)] {
        var regions: [(source: CGRect, dest: CGPoint)] = []
        let adx = abs(dx), ady = abs(dy)
        guard adx > 0 || ady > 0 else { return regions }

        // 水平滚动的新内容竖条：dx>0 时在左侧，dx<0 时在右侧。
        let bandX = dx > 0 ? 0 : frameW - adx
        let bandDestX = dx > 0 ? -dx : frameW
        // 垂直滚动的新内容横条：dy>0 时在下方，dy<0 时在上方。
        let bandY = dy > 0 ? 0 : keptH - ady
        let bandDestY = dy > 0 ? -dy : keptH

        if adx == 0 {
            regions.append((
                source: CGRect(x: 0, y: bandY, width: frameW, height: ady),
                dest: CGPoint(x: 0, y: bandDestY)
            ))
        } else if ady == 0 {
            regions.append((
                source: CGRect(x: bandX, y: 0, width: adx, height: keptH),
                dest: CGPoint(x: bandDestX, y: 0)
            ))
        } else {
            // 横条取整行；竖条去掉与横条重叠的部分，避免同像素画两次。
            let verticalY = dy > 0 ? ady : 0
            let verticalHeight = keptH - ady
            if verticalHeight > 0 {
                regions.append((
                    source: CGRect(x: bandX, y: verticalY, width: adx, height: verticalHeight),
                    dest: CGPoint(x: bandDestX, y: verticalY - dy)
                ))
            }
            regions.append((
                source: CGRect(x: 0, y: bandY, width: frameW, height: ady),
                dest: CGPoint(x: -dx, y: bandDestY)
            ))
        }
        return regions
    }

    /// 把新内容区域添加到 segments；dest 是帧相对的，先加 prevFrame 偏移转画布绝对坐标。
    /// 不平移已有 segment——负坐标由 compose 统一归一化。
    private func addSegments(for regions: [(source: CGRect, dest: CGPoint)], frameIndex: Int) {
        for region in regions {
            let sx = Int(region.source.minX), sy = Int(region.source.minY)
            let sw = Int(region.source.width), sh = Int(region.source.height)
            let dx = Int(region.dest.x + CGFloat(prevFrameX))
            let dy = Int(region.dest.y + CGFloat(prevFrameY))
            guard sw > 0, sh > 0 else { continue }
            segments.append(ScreenshotStitcher.Segment(
                frameIndex: frameIndex,
                sourceX: sx, sourceY: sy,
                sourceWidth: sw, sourceHeight: sh,
                destX: dx, destY: dy
            ))
        }
        updateCanvasSize()
    }

    /// 整帧续接（resync）：放在当前画布右下角
    private func addFullFrame(frameIndex: Int, keptH: Int) {
        var maxX = 0, maxY = 0
        for seg in segments {
            maxX = max(maxX, seg.destX + seg.sourceWidth)
            maxY = max(maxY, seg.destY + seg.sourceHeight)
        }
        segments.append(ScreenshotStitcher.Segment(
            frameIndex: frameIndex,
            sourceX: 0, sourceY: 0,
            sourceWidth: frameWidth, sourceHeight: keptH,
            destX: maxX, destY: maxY
        ))
        updateCanvasSize()
    }

    /// 扫描所有 segment 的边界，更新画布尺寸（支持负 dest）
    private func updateCanvasSize() {
        var minX = Int.max, minY = Int.max
        var maxX = 0, maxY = 0
        for seg in segments {
            minX = min(minX, seg.destX)
            minY = min(minY, seg.destY)
            maxX = max(maxX, seg.destX + seg.sourceWidth)
            maxY = max(maxY, seg.destY + seg.sourceHeight)
        }
        guard minX < Int.max, minY < Int.max else { return }
        canvasWidth = maxX - minX
        canvasHeight = maxY - minY
    }
}

// MARK: - 长截屏执行器

/// 长截屏输入队列：按钮、方向键、Esc 都走同一条线，避免跨线程标志竞争。
private final class ScreenshotActionPipe {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var queue: [ScreenshotRegionFrame.Action] = []
    private var monitors: [Any] = []
    private var heldKeyCode: UInt16?
    private var heldScroll: ScreenshotRegionFrame.Action?
    /// Esc 的即时回调：扫描线程靠它立刻收手，不必等队列被轮询到。
    var onEscape: (() -> Void)?

    func post(_ action: ScreenshotRegionFrame.Action) {
        lock.lock()
        queue.append(action)
        lock.unlock()
        semaphore.signal()
    }

    func wait() -> ScreenshotRegionFrame.Action? {
        semaphore.wait()
        return pop()
    }

    /// 手动模式下轮询用：等待动作，超时返回 nil。
    func wait(timeout: TimeInterval) -> ScreenshotRegionFrame.Action? {
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
        return pop()
    }

    /// 不阻塞地处理已经排队的动作，长按滚动时也要能响应 Esc/松手。
    func takeNow() -> ScreenshotRegionFrame.Action? {
        guard semaphore.wait(timeout: .now()) == .success else { return nil }
        return pop()
    }

    private func pop() -> ScreenshotRegionFrame.Action? {
        lock.lock()
        defer { lock.unlock() }
        return queue.isEmpty ? nil : queue.removeFirst()
    }

    func currentHeldScroll() -> ScreenshotRegionFrame.Action? {
        lock.lock()
        defer { lock.unlock() }
        return heldScroll
    }

    func clearHeld() {
        lock.lock()
        heldKeyCode = nil
        heldScroll = nil
        lock.unlock()
    }

    private static func scrollAction(for keyCode: UInt16) -> ScreenshotRegionFrame.Action? {
        switch keyCode {
        case 126: return .scrollUp       // ↑
        case 125: return .scrollDown     // ↓
        case 123: return .scrollLeft     // ←
        case 124: return .scrollRight    // →
        default: return nil
        }
    }

    private static func holdAction(for scroll: ScreenshotRegionFrame.Action) -> ScreenshotRegionFrame.Action? {
        switch scroll {
        case .scrollUp: return .holdScrollUp
        case .scrollDown: return .holdScrollDown
        case .scrollLeft: return .holdScrollLeft
        case .scrollRight: return .holdScrollRight
        default: return nil
        }
    }

    /// 返回是否吞掉这个按键。方向键按下才开始长按；自动重复不会重复入队。
    @discardableResult
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 {
            onEscape?()    // 先置停止位：引擎每 90ms 就会看到，不用等这一步的队列
            post(.finish)  // Esc：结束并生成
            return true
        }
        guard let scroll = Self.scrollAction(for: event.keyCode),
              let hold = Self.holdAction(for: scroll) else { return false }

        lock.lock()
        let isNewPress = heldKeyCode != event.keyCode
        heldKeyCode = event.keyCode
        heldScroll = hold
        lock.unlock()
        if isNewPress { post(hold) }
        return true
    }

    private func handleKeyUp(_ event: NSEvent) {
        lock.lock()
        guard heldKeyCode == event.keyCode else {
            lock.unlock()
            return
        }
        heldKeyCode = nil
        heldScroll = nil
        lock.unlock()
        post(.releaseScroll)  // 松手只暂停，不结束截屏
    }

    /// 必须在主线程安装，事件才会投递到 run loop。
    func installKeyboard() {
        guard monitors.isEmpty else { return }
        let globalDown = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(event)
        }
        let localDown = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handleKeyDown(event) else { return event }
            return nil  // 吞掉方向键，避免在按钮之间移动焦点
        }
        let globalUp = NSEvent.addGlobalMonitorForEvents(matching: .keyUp) { [weak self] event in
            self?.handleKeyUp(event)
        }
        let localUp = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            self?.handleKeyUp(event)
            return event
        }
        monitors = [globalDown, localDown, globalUp, localUp].compactMap { $0 }
    }

    func teardown() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        clearHeld()
    }
}

final class LongScreenshotRunner {
    enum Outcome {
        case success(NSImage)
        case failure(String)
        case cancelled
    }

    private let window: PickerWindow
    private let region: NSRect?
    private let cursorStart: NSPoint
    /// 选取框最后拖到的角，操作按钮贴到这里。
    private let anchor: NSPoint?
    /// 框选区域在窗口内的位置（窗口点坐标，左上原点）；整窗截屏时为 nil
    private let cropSourceRect: CGRect?
    private var cancelled = false
    /// Esc 置位后扫描线程立即退出；与动作队列解耦，避免"按了没反应"。
    private let stopFlagLock = NSLock()
    private var stopFlag = false

    private func requestStop() {
        stopFlagLock.lock()
        stopFlag = true
        stopFlagLock.unlock()
    }

    private var stopRequested: Bool {
        stopFlagLock.lock()
        defer { stopFlagLock.unlock() }
        return stopFlag
    }
    private let actionPipe = ScreenshotActionPipe()
    private var regionFrame: ScreenshotRegionFrame?

    var onProgress: ((Int) -> Void)?
    var onStatus: ((String) -> Void)?

    init(
        window: PickerWindow, region: NSRect? = nil,
        cursorStart: NSPoint, anchor: NSPoint? = nil
    ) {
        self.window = window
        self.region = region
        self.cursorStart = cursorStart
        self.anchor = anchor
        if let region {
            let cgRegion = ScreenshotGeometry.cgRect(fromAppKit: region)
            let local = CGRect(
                x: cgRegion.minX - window.bounds.minX,
                y: cgRegion.minY - window.bounds.minY,
                width: cgRegion.width,
                height: cgRegion.height
            ).intersection(CGRect(origin: .zero, size: window.bounds.size))
            cropSourceRect = (local.width >= 2 && local.height >= 2) ? local : nil
        } else {
            cropSourceRect = nil
        }
    }

    /// 整窗模式裁掉窗口底部的圆角/装饰；框选区域是用户明确要的内容，一行都不裁。
    private var contentBottomMargin: Int {
        cropSourceRect == nil ? ScreenshotStitcher.bottomMargin : 0
    }

    func cancel() {
        cancelled = true
        actionPipe.post(.cancel)
    }

    /// 停止滚动（停止按钮）
    func stopScrolling() { actionPipe.post(.stop) }

    /// 完成截屏（Esc / 完成按钮），一次点击即结束。
    func finish() { actionPipe.post(.finish) }

    func run(completion: @escaping (Outcome) -> Void) {
        // 键盘监听必须在主线程安装，运行期再卸掉。
        actionPipe.onEscape = { [weak self] in self?.requestStop() }
        actionPipe.installKeyboard()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let outcome = self.runSync()
            DispatchQueue.main.async {
                self.actionPipe.teardown()
                completion(outcome)
            }
        }
    }

    /// 在主流上执行并等待，但**带超时**。
    ///
    /// 这里绝不能裸用 DispatchQueue.main.sync：主线程一旦被 AX 调用（目标浏览器
    /// 卡顿时会阻塞数秒到数十秒）或任何模态流程占住，扫描线程就会永久挂死，
    /// 表现为「日志停住、CPU 0%、既不成功也不报错」。超时后跳过这一步，扫描继续。
    @discardableResult
    func onMain(timeout: TimeInterval = 10, _ work: @escaping () -> Void) -> Bool {
        if Thread.isMainThread {
            work()
            return true
        }
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            work()
            semaphore.signal()
        }
        return semaphore.wait(timeout: .now() + timeout) == .success
    }

    private func runSync() -> Outcome {
        // 先把目标窗口带到前台，避免首帧被其它窗口遮挡后无法和滚动后帧对齐。
        if let app = NSRunningApplication(processIdentifier: window.pid) {
            app.activate(options: [.activateAllWindows])
            usleep(300_000)
        }

        // 程序滚动：方向键/按钮触发滚动+抓帧+拼接；松手只暂停，Esc/✓ 才完成。
        let frame = region.map {
            ScreenshotRegionFrame(region: $0, anchor: anchor ?? NSPoint(x: $0.maxX, y: $0.minY))
        }
        self.regionFrame = frame
        func closeFrame() {
            // NSWindow 只能在主线程关闭，否则会触发 "Must only be used from the main thread"
            DispatchQueue.main.async { [weak self] in
                frame?.close()
                self?.regionFrame = nil
            }
        }
        frame?.onAction = { [weak self] action in self?.actionPipe.post(action) }
        if Thread.isMainThread {
            frame?.show()
        } else {
            DispatchQueue.main.sync { frame?.show() }
        }

        guard let firstFull = captureCG(), let firstFrame = cropped(firstFull) else {
            closeFrame()
            return .failure("无法截取该窗口。请确认已授予「屏幕录制」权限，且窗口没有被最小化。")
        }

        // 整窗模式走全新的自动扫描引擎：闭环步长、稳定抓帧、实测位移、蛇形块扫描。
        if region == nil {
            let scale = CGFloat(firstFrame.width) / max(1, window.bounds.width)
            let engine = LongCaptureEngine(
                viewport: CGSize(width: firstFrame.width, height: firstFrame.height),
                moveScale: scale,
                capture: { [weak self] in
                    guard let self, let full = self.captureCG() else { return nil }
                    return self.cropped(full)
                },
                move: { [weak self] dx, dy in
                    // AX/激活/滚轮事件必须在主线程，否则后台线程里会静默失效。
                    self?.onMain { self?.scrollTarget(deltaX: dx, deltaY: dy) }
                },
                dragMove: { [weak self] dx, dy in
                    self?.onMain { self?.dragTarget(dx: dx, dy: dy) }
                },
                reset: { [weak self] in
                    self?.onMain { self?.axResetScroll() }
                },
                resetVertical: { [weak self] in
                    self?.onMain { self?.axResetVertical() }
                },
                status: { [weak self] message in
                    DispatchQueue.main.async { self?.onStatus?(message) }
                },
                progress: { [weak self] count in
                    // 引擎在后台线程推进度；onProgress 会去动 HUD（AppKit），
                    // 必须在主线程执行，否则会破坏主线程状态、把整个扫描拖死。
                    DispatchQueue.main.async { self?.onProgress?(count) }
                },
                shouldStop: { [weak self] in
                    guard let self else { return true }
                    if self.cancelled || self.stopRequested { return true }
                    if let action = self.actionPipe.takeNow(),
                       action == .finish || action == .cancel {
                        return true
                    }
                    return false
                }
            )
            let image = engine.scan()
            closeFrame()
            if cancelled { return .cancelled }
            guard let image else {
                return .failure(engine.failureReason
                    ?? "长图扫描失败：页面没有产生有效位移，或滚动后位置无法还原。请重试。")
            }
            return .success(NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)))
        }

        let assembler = LongCaptureAssembler(bottomMargin: contentBottomMargin)
        guard assembler.begin(frame: firstFrame) else {
            closeFrame()
            return .failure("窗口图像解析失败。")
        }
        dump(firstFrame, "base")

        let debug = ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil
        let frameW = assembler.frameWidth
        let keptH = assembler.keptHeight
        // 一次点击滚动的距离 = 框选区域的宽/高（没框选时用整窗内容高度）
        // 接近一屏，但保留少量重叠用于精确对齐；完全零重叠时无法校验位移。
        // 单步最多移动 60% 视口，至少保留 40% 重叠用于二维对齐和接缝校验。
        let stepH = max(80, ((region.map { Int($0.height.rounded()) } ?? keptH) * 6) / 10)
        let stepW = max(80, (region.map { Int($0.width.rounded()) } ?? frameW) / 2)

        func report(_ message: String) {
            let count = max(0, assembler.frameCount - 1)
            if debug {
                NSLog("screenshot: %@ frame=%d canvas=%dx%d", message, count, assembler.canvasWidth, assembler.canvasHeight)
            }
            DispatchQueue.main.async { [weak self] in
                self?.onProgress?(count)
            }
        }

        func status(_ message: String) {
            DispatchQueue.main.async { [weak self] in
                self?.onStatus?(message)
            }
        }

        @discardableResult
        func captureAndAppend(expectedDx: Int? = nil, expectedDy: Int? = nil, manual: Bool = false) -> Bool {
            usleep(250_000)  // 先等滚动启动
            guard let full = captureStable(), let frame = cropped(full) else { return false }
            dump(frame, "post\(assembler.frameCount)")
            let outcome = manual
                ? assembler.appendManual(frame: frame)
                : assembler.append(frame: frame, preferredDx: expectedDx, preferredDy: expectedDy)
            switch outcome {
            case .appended(let match):
                if debug {
                    NSLog("screenshot: dx=%d dy=%d score=%.2f canvas=%dx%d",
                          match.dx, match.dy, match.score, assembler.canvasWidth, assembler.canvasHeight)
                }
                report("已拼接")
                return true
            case .resynced:
                NSLog("screenshot: 位移过大，整帧续接")
                report("已续接")
                return true
            case .unchanged, .rejected:
                if debug { NSLog("screenshot: 未拼接 outcome=%@ expected=(%d,%d) frame=%dx%d",
                                String(describing: outcome), expectedDx ?? -999, expectedDy ?? -999, frame.width, frame.height) }
                return false
            }
        }

        var scrollingEnabled = true

        // 调试钩子：DA_SHOT_AUTODIR="dx,dy,steps" 自动滚动 N 步（无人值守验证）
        let autoDir = ProcessInfo.processInfo.environment["DA_SHOT_AUTODIR"]
        var autoSteps = 0
        var autoDx = 0, autoDy = 0
        if let raw = autoDir {
            let parts = raw.split(separator: ",").compactMap { Int($0) }
            if parts.count == 3 { autoDx = parts[0]; autoDy = parts[1]; autoSteps = parts[2] }
        }

        var ended = false
        var activeHold: ScreenshotRegionFrame.Action?
        var canvasDragProbeUsed = false
        var manualMode = ProcessInfo.processInfo.environment["DA_SHOT_MANUAL"] == "1"
        var manualFingerprint: UInt64?
        var autoStagnant = 0

        func performMove(dx: Int, dy: Int) {
            scrollTarget(deltaX: dx, deltaY: dy)
            let appended = captureAndAppend(expectedDx: dx, expectedDy: dy)
            guard !appended, !canvasDragProbeUsed else { return }
            // 滚轮完全没让画面移动，很可能是 Canvas/地图这类只能拖拽的页面。
            canvasDragProbeUsed = true
            status("检测到拖拽型页面，尝试拖动…")
            dragTarget(dx: dx, dy: dy)
            if captureAndAppend(expectedDx: dx, expectedDy: dy) {
                status("已切换到拖拽模式")
            } else {
                status("拖动未产生位移 · 可改用手动滚动")
            }
        }

        func performScroll(_ action: ScreenshotRegionFrame.Action) {
            guard scrollingEnabled else { return }
            switch action {
            // 方向语义与滚动条一致：↑ 页面向上、↓ 页面向下、← 页面向左、→ 页面向右
            case .scrollUp:
                performMove(dx: 0, dy: stepH)
            case .scrollDown:
                performMove(dx: 0, dy: -stepH)
            case .scrollLeft:
                performMove(dx: stepW, dy: 0)
            case .scrollRight:
                performMove(dx: -stepW, dy: 0)
            default:
                break
            }
        }

        func apply(_ action: ScreenshotRegionFrame.Action) {
            switch action {
            case .scrollUp, .scrollDown, .scrollLeft, .scrollRight:
                performScroll(action)  // 按钮：一次点击滚动一次
            case .holdScrollUp:
                activeHold = scrollingEnabled ? .scrollUp : nil
            case .holdScrollDown:
                activeHold = scrollingEnabled ? .scrollDown : nil
            case .holdScrollLeft:
                activeHold = scrollingEnabled ? .scrollLeft : nil
            case .holdScrollRight:
                activeHold = scrollingEnabled ? .scrollRight : nil
            case .releaseScroll:
                activeHold = nil  // 松手暂停，不结束
                status("已暂停滚动 · 再按方向键继续")
            case .stop:
                scrollingEnabled = false
                activeHold = nil
                actionPipe.clearHeld()
                status("已暂停滚动 · 点 ▶ 继续")
            case .resume:
                scrollingEnabled = true
                status("已继续滚动")
            case .toggleManual:
                manualMode.toggle()
                activeHold = nil
                actionPipe.clearHeld()
                manualFingerprint = nil
                status(manualMode ? "手动模式 · 自由滚动/拖拽页面，自动检测并拼接"
                                  : "程序模式 · 用方向键或按钮滚动")
            case .finish, .cancel:
                ended = true
            }
        }

        while !ended {
            if cancelled || stopRequested { ended = true; break }

            if autoSteps > 0 {
                // autoDx/autoDy 就是期望的图像位移（负数 = 页面向下/向左）
                scrollTarget(deltaX: autoDx, deltaY: autoDy)
                let appended = captureAndAppend(expectedDx: autoDx, expectedDy: autoDy)
                if !appended, !canvasDragProbeUsed {
                    canvasDragProbeUsed = true
                    dragTarget(dx: autoDx, dy: autoDy)
                    _ = captureAndAppend(expectedDx: autoDx, expectedDy: autoDy)
                }
                autoSteps -= 1
                if autoSteps == 0 {
                    usleep(100_000)
                    break
                }
                continue
            }

            // 整窗长截屏：不显示框选交互，自动向下滚动/拖拽直到页面到底。
            if region == nil, manualMode == false {
                if let action = actionPipe.wait(timeout: 1.2) {
                    apply(action)
                    if ended { continue }
                }
                // 自动小步滚动：只滚约 1/3 屏，保证相邻帧至少有 2/3 重叠，
                // 再等页面完全静止后测真实位移。滚太快会跳过整屏内容。
                let autoStep = max(120, stepH / 3)
                scrollTarget(deltaX: 0, deltaY: -autoStep)
                var appended = captureAndAppend(manual: true)
                if !appended, !canvasDragProbeUsed {
                    canvasDragProbeUsed = true
                    status("滚轮未生效，尝试拖拽…")
                    dragTarget(dx: 0, dy: -autoStep)
                    appended = captureAndAppend(manual: true)
                }
                if appended {
                    autoStagnant = 0
                } else {
                    autoStagnant += 1
                    if autoStagnant >= 2 {
                        manualMode = true
                        manualFingerprint = nil
                        status("自动滚动未生效，请手动滚动窗口页面")
                    } else {
                        status("画面未变化，继续尝试…")
                    }
                }
                continue
            }

            if manualMode, scrollingEnabled, activeHold == nil {
                // 手动模式：用户自己滚动/拖动页面，程序只负责观察画面变化并在稳定后追加。
                if let pending = actionPipe.wait(timeout: 0.35) {
                    apply(pending)
                    continue
                }
                guard let full = captureCG(), let frame = cropped(full) else { continue }
                let fp = Self.fingerprint(frame)
                if manualFingerprint == nil { manualFingerprint = fp }
                guard fp != manualFingerprint else { continue }
                usleep(1_000_000)  // 等惯性/拖动停下来
                if captureAndAppend(manual: true) {
                    status("已捕获新内容 · 继续滚动")
                }
                manualFingerprint = fp
                continue
            }

            if scrollingEnabled, let hold = activeHold {
                performScroll(hold)
                while let pending = actionPipe.takeNow() {
                    apply(pending)
                }
                // 按住期间持续滚动；只有收到 release/stop 才停（不再依赖 currentHeldScroll）
                if activeHold == nil {
                    continue
                }
            } else {
                guard let action = actionPipe.wait() else { continue }
                apply(action)
            }

            if assembler.canvasArea > 100_000_000 { ended = true }
        }

        closeFrame()
        if cancelled { return .cancelled }

        guard let stitched = ScreenshotStitcher.compose(
            frames: assembler.frames,
            segments: assembler.segments,
            canvasWidth: assembler.canvasWidth,
            canvasHeight: assembler.canvasHeight
        ) else {
            return .failure("长图拼接失败（窗口尺寸异常）。")
        }
        let image = NSImage(cgImage: stitched, size: NSSize(width: stitched.width, height: stitched.height))
        return .success(image)
    }

    private static func fingerprint(_ image: CGImage) -> UInt64 {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
            return 0
        }
        let count = CFDataGetLength(data)
        let stride = max(1, count / 4096)
        var hash: UInt64 = 1469598103934665603
        var i = 0
        while i < count {
            hash = (hash ^ UInt64(bytes[i])) &* 1099511628211
            i += stride
        }
        return hash
    }

    /// 多窗口应用里 `activate` 只会把应用带到前台，不保证指定窗口在最上层；
    /// 用辅助功能 API 按标题+位置把目标窗口 raise 起来，滚轮事件才会落到它身上。
    /// 找到目标窗口对应的 AXUIElement。
    /// CGWindowName 通常没有“ - Google Chrome”这类后缀，AX 标题有；因此不能用等值比较。
    /// 评分：标题包含关系（去后缀后相等/前缀）优先，位置接近（同一窗口不同缩放）兜底。
    private func matchAXWindow(_ windows: [AXUIElement]) -> AXUIElement? {
        var best: (element: AXUIElement, score: Int)?
        for axWindow in windows {
            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef)
            let axTitle = (titleRef as? String) ?? ""
            var posValue: CFTypeRef?
            var origin = CGPoint.zero
            if AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posValue) == .success,
               let posValue, CFGetTypeID(posValue) == AXValueGetTypeID() {
                AXValueGetValue(posValue as! AXValue, .cgPoint, &origin)
            }
            let dw = window.title
            var score = 0
            if !dw.isEmpty, !axTitle.isEmpty {
                let trimmed = axTitle.hasSuffix(" - Google Chrome")
                    ? String(axTitle.dropLast(" - Google Chrome".count))
                    : axTitle
                if trimmed == dw { score += 100 }
                else if axTitle.hasPrefix(dw) || trimmed.hasPrefix(dw) || dw.hasPrefix(trimmed) { score += 60 }
                else if axTitle.contains(dw) { score += 40 }
            }
            // 位置匹配：同一窗口的 AX 位置与 CG 位置在 ±12/±40 内（菜单栏/缩放差异）。
            if abs(origin.x - window.bounds.minX) < 12 && abs(origin.y - window.bounds.minY) < 40 {
                score += 25
            }
            if score > (best?.score ?? 0) { best = (axWindow, score) }
        }
        return best?.element
    }

    private func raiseTargetWindow() {
        guard AXIsProcessTrusted() else { return }
        let app = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        if let axWindow = matchAXWindow(windows) {
            AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        }
    }

    /// 通过 AX 滚动条把页面归零到左上角：纵向、横向都归零。
    /// 滚轮手势的增益/方向在不同浏览器里有差异，AX 滚动条最稳。
    private func axResetScroll() {
        guard AXIsProcessTrusted() else { return }
        let app = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        let target = matchAXWindow(windows)
        func zero(_ element: AXUIElement, _ attr: String, depth: Int) -> Bool {
            var barRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attr as CFString, &barRef) == .success,
               let barRef, CFGetTypeID(barRef) == AXUIElementGetTypeID() {
                let bar = barRef as! AXUIElement
                if AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, 0 as CFNumber) == .success {
                    return true
                }
            }
            guard depth < 10,
                  let kids = axValue(element, kAXChildrenAttribute) as? [AXUIElement] else { return false }
            for kid in kids where zero(kid, attr, depth: depth + 1) { return true }
            return false
        }
        guard let target else { return }
        let vertical = zero(target, kAXVerticalScrollBarAttribute, depth: 0)
        let horizontal = zero(target, kAXHorizontalScrollBarAttribute, depth: 0)
        if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            NSLog("screenshot: AX 归零 vertical=%d horizontal=%d", vertical ? 1 : 0, horizontal ? 1 : 0)
        }
    }

    /// 只把纵向滚动条归零（横向保持当前位置）：刷墙扫描每列都从页面
    /// 顶部向下扫，列间只需纵向归零；横向位置由换列实测位移推进。
    private func axResetVertical() {
        guard AXIsProcessTrusted() else { return }
        let app = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        let target = matchAXWindow(windows)
        func zero(_ element: AXUIElement, _ attr: String, depth: Int) -> Bool {
            var barRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attr as CFString, &barRef) == .success,
               let barRef, CFGetTypeID(barRef) == AXUIElementGetTypeID() {
                let bar = barRef as! AXUIElement
                if AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, 0 as CFNumber) == .success {
                    return true
                }
            }
            guard depth < 10,
                  let kids = axValue(element, kAXChildrenAttribute) as? [AXUIElement] else { return false }
            for kid in kids where zero(kid, attr, depth: depth + 1) { return true }
            return false
        }
        guard let target else { return }
        if zero(target, kAXVerticalScrollBarAttribute, depth: 0),
           ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            NSLog("screenshot: AX 纵向归零")
        }
    }

    private func scrollTarget(deltaX: Int = 0, deltaY: Int = 0, at overridePoint: CGPoint? = nil) {
        // CGEvent 滚轮发给“光标下的窗口”。先把光标移到目标窗体中心，
        // 并临时让操作边框穿透鼠标，否则滚动会落到按钮窗口上。
        regionFrame?.setMousePassThrough(true)
        defer { regionFrame?.setMousePassThrough(false) }

        // 已经在前台时不必再 activate + 等 0.3s：每步省 0.3s，整次扫描省十几秒。
        let alreadyFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid
        if !alreadyFront, let app = NSRunningApplication(processIdentifier: window.pid) {
            app.activate(options: [.activateAllWindows])
            usleep(300_000)  // 等目标窗口真正到前台
        }
        raiseTargetWindow()

        let original = NSEvent.mouseLocation
        let target = overridePoint ?? pointerPoint
        if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            var top = "none"
            if let raw = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
                for entry in raw {
                    guard let dict = entry[kCGWindowBounds as String] as? NSDictionary,
                          let r = CGRect(dictionaryRepresentation: dict as CFDictionary),
                          r.contains(ScreenshotGeometry.cgPoint(fromAppKit: target)) else { continue }
                    let num = (entry[kCGWindowNumber as String] as? NSNumber)?.intValue ?? -1
                    let owner = entry[kCGWindowOwnerName as String] as? String ?? "?"
                    let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
                    top = "id=\(num) \(owner) layer=\(layer)"
                    break
                }
            }
            NSLog("screenshot: 滚动目标 point=(%.0f,%.0f) windowCenter=(%.0f,%.0f) 顶层=%@",
                  target.x, target.y, window.bounds.midX, window.bounds.midY, top)
        }
        CGWarpMouseCursorPosition(target)
        usleep(80_000)
        // 垂直和水平都走同一套带阶段的滚轮手势；PageDown 在部分页面会被横向
        // 滚动容器吃掉，导致方向键完全不动。
        postScrollEvents(deltaX: deltaX, deltaY: deltaY, point: target)
        // 平滑滚动过程中不能立刻挪回鼠标，否则动画会被打断，只滚十几像素。
        // 只等 0.25s 让平滑滚动起步，剩下的「是否停稳」由 settledFrame 轮询判定。
        usleep(180_000)
        CGWarpMouseCursorPosition(ScreenshotGeometry.cgPoint(fromAppKit: original))
    }

    /// 优先用页面滚动区的辅助功能动作翻页：它不依赖滚轮惯性，也不会被嵌套滚动容器吃掉。
    @discardableResult
    private func axScrollDownByPage() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return false }
        let target = matchAXWindow(windows)

        func actions(_ e: AXUIElement) -> [String] {
            var names: CFArray?
            AXUIElementCopyActionNames(e, &names)
            return (names as? [String]) ?? []
        }
        func search(_ e: AXUIElement, depth: Int) -> Bool {
            let role = axString(e, kAXRoleAttribute)
            let names = actions(e)
            if names.contains("AXScrollDownByPage"),
               role == "AXWebArea" || role == "AXScrollArea" || depth >= 2 {
                if AXUIElementPerformAction(e, "AXScrollDownByPage" as CFString) == .success {
                    return true
                }
            }
            guard depth < 8,
                  let kids = axValue(e, kAXChildrenAttribute) as? [AXUIElement] else { return false }
            for kid in kids where search(kid, depth: depth + 1) { return true }
            return false
        }
        return target.map { search($0, depth: 0) } ?? false
    }

    private func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return value
    }

    private func axString(_ element: AXUIElement, _ attribute: String) -> String {
        (axValue(element, attribute) as? String) ?? ""
    }

    private func axTitle(of element: AXUIElement) -> String {
        axString(element, kAXTitleAttribute)
    }

    private func pageDownTarget() {
        regionFrame?.setMousePassThrough(true)
        defer { regionFrame?.setMousePassThrough(false) }
        if let app = NSRunningApplication(processIdentifier: window.pid) {
            app.activate(options: [.activateAllWindows])
        }
        raiseTargetWindow()
        usleep(300_000)
        let original = NSEvent.mouseLocation
        let center = pointerPoint
        CGWarpMouseCursorPosition(center)
        usleep(80_000)
        if axScrollDownByPage() {
            if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
                NSLog("screenshot: AX 翻页")
            }
        } else {
            postPageKey(up: false)
        }
        usleep(700_000)
        CGWarpMouseCursorPosition(ScreenshotGeometry.cgPoint(fromAppKit: original))
    }

    /// 滚轮/拖拽事件都会落到「光标处的窗口」。目标窗口的中心可能被其他窗口盖住，
    /// 先找一个目标窗口内不被任何其他窗口遮挡的点，避免事件落到别的窗口上。
    /// 每次移动前现算：扫描期间可能有新窗口（菜单/面板/弹窗）压到旧落点上，
    /// 一次性缓存的落点会让后续滚轮悄悄失效。
    private var pointerPoint: CGPoint {
        let fallback = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        guard let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly], kCGNullWindowID
        ) as? [[String: Any]] else { return fallback }
        var occluders: [CGRect] = []
        for entry in raw {
            guard let number = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  number != window.id,
                  let dict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary) else { continue }
            // 忽略微型浮层（光标、个别像素的装饰窗），它们不接滚轮。
            guard rect.width >= 8, rect.height >= 8 else { continue }
            occluders.append(rect)
        }
        let inset = window.bounds.insetBy(dx: 20, dy: 20)
        guard inset.width > 0, inset.height > 0 else { return fallback }
        var best: (point: CGPoint, distance: CGFloat)?
        let stepX = max(24, inset.width / 12)
        let stepY = max(24, inset.height / 12)
        var gy = inset.minY
        while gy <= inset.maxY {
            var gx = inset.minX
            while gx <= inset.maxX {
                let p = CGPoint(x: gx, y: gy)
                if !occluders.contains(where: { $0.contains(p) }) {
                    let d = hypot(p.x - window.bounds.midX, p.y - window.bounds.midY)
                    if best == nil || d < best!.distance { best = (p, d) }
                }
                gx += stepX
            }
            gy += stepY
        }
        if let best, ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            NSLog("screenshot: 滚轮落点=(%.0f,%.0f)（距中心 %.0f）", best.point.x, best.point.y, best.distance)
        }
        return best?.point ?? fallback
    }

    private func dragTarget(dx: Int, dy: Int) {
        let driver = DragMotionDriver(window: window, pointer: pointerPoint) { [weak self] enabled in
            self?.regionFrame?.setMousePassThrough(enabled)
        }
        driver.move(dx: dx, dy: dy)
    }

    private func postScrollEvents(deltaX: Int, deltaY: Int, point: CGPoint) {
        // 用带手势阶段的连续滚动事件：Chrome/Safari 会忽略没有 phases 的裸 wheel 事件。
        // combinedSessionState 与独立脚本实测可用的事件源保持一致。
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        if deltaX != 0 {
            // 横向同样整包单事件下发：拆碎会被平滑滚动阻尼掉大半位移。
            guard let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel,
                wheelCount: 2, wheel1: 0, wheel2: Int32(deltaX), wheel3: 0
            ) else { return }
            event.location = point
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(deltaX))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(deltaX))
            if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
                NSLog("screenshot: 横向事件 dx=%d", deltaX)
            }
            event.post(tap: .cghidEventTap)
            usleep(120_000)
            return
        }
        // 实测：把一次滚动拆成多个碎事件，Chrome 的平滑滚动会把位移阻尼到 ~35%；
        // 单个整包事件接近 1:1（请求 545 → 实测 543）。默认整包下发。
        let steps = max(1, Int(ProcessInfo.processInfo.environment["DA_SHOT_SCROLL_CHUNKS"] ?? "") ?? 1)
        let stepY = deltaY / steps
        let stepX = deltaX / steps
        let wheelCount: UInt32 = 1

        func post(phase: Int64, x: Int32, y: Int32, dx: Double, dy: Double) {
            guard let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel,
                wheelCount: wheelCount,
                wheel1: y, wheel2: x, wheel3: 0
            ) else { return }
            event.location = point
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: dy)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: dx)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy)
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: dx)
            event.post(tap: .cghidEventTap)
            usleep(phase == 1 ? 40_000 : 30_000)
        }

        post(phase: 1, x: 0, y: 0, dx: 0, dy: 0)  // began
        for _ in 0..<steps {
            post(phase: 2, x: Int32(stepX), y: Int32(stepY), dx: Double(stepX), dy: Double(stepY))
        }
        post(phase: 4, x: 0, y: 0, dx: 0, dy: 0)  // ended
        usleep(120_000)
    }

    private func postPageKey(up: Bool) {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        let code: UInt16 = up ? 116 : 121  // PageUp / PageDown
        let point = CGPoint(x: window.bounds.midX, y: window.bounds.midY)

        func post(_ down: Bool) {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
            event.location = point
            event.post(tap: .cghidEventTap)
            usleep(down ? 120_000 : 60_000)
        }

        post(true)
        post(false)
        usleep(120_000)
    }

    private func dump(_ image: CGImage, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["DA_SHOT_DUMP"] else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    private var fastFilter: SCContentFilter?
    private var fastConfig: SCStreamConfiguration?
    private var fastCapturePrepared = false

    /// ScreenCaptureKit 连续抓帧，避免每帧 spawn 一次 screencapture（那要 ~6 秒）。
    @available(macOS 14.0, *)
    private func prepareFastCapture() {
        guard !fastCapturePrepared else { return }
        fastCapturePrepared = true
        var content: SCShareableContent?
        let sem = DispatchSemaphore(value: 0)
        Task {
            content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 3)
        guard let scWindow = content?.windows.first(where: { $0.windowID == window.id }) else {
            NSLog("screenshot: ScreenCaptureKit 未找到窗口 %d（共 %d 个）", window.id, content?.windows.count ?? -1)
            return
        }
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        // 1x 抓帧足够拼接，且能把每帧采样成本降到 1/4
        config.width = Int(scWindow.frame.width)
        config.height = Int(scWindow.frame.height)
        config.showsCursor = false
        config.scalesToFit = false
        fastFilter = filter
        fastConfig = config
        NSLog("screenshot: SCK filter ready window=%d size=%dx%d", window.id, config.width, config.height)
    }

    @available(macOS 14.0, *)
    private func captureFast() -> CGImage? {
        prepareFastCapture()
        guard let filter = fastFilter, let config = fastConfig else { return nil }
        var image: CGImage?
        let sem = DispatchSemaphore(value: 0)
        let started = Date()
        Task {
            do {
                image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            } catch {
                NSLog("screenshot: ScreenCaptureKit 抓帧出错 %@", String(describing: error))
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2)
        if image == nil {
            NSLog("screenshot: SCK 抓帧超时/为空 elapsed=%.2f", Date().timeIntervalSince(started))
        }
        return image
    }

    /// 等滚动/惯性停下来再取帧，避免把运动中的中间帧拼进去造成错位和接缝。
    private func captureStable(timeout: TimeInterval = 4.0) -> CGImage? {
        var previous = captureCG()
        let deadline = Date().addingTimeInterval(timeout)
        var equalSince: Date?
        while Date() < deadline {
            usleep(320_000)
            guard let next = captureCG() else { return previous }
            if let prev = previous, imagesEqual(prev, next) {
                // 连续 300ms 完全一致才算稳定，避免把滚动动画中的短暂停顿当成终点。
                if let since = equalSince, Date().timeIntervalSince(since) >= 0.3 {
                    return next
                }
                if equalSince == nil { equalSince = Date() }
            } else {
                equalSince = nil
            }
            previous = next
        }
        return previous
    }

    private func imagesEqual(_ lhs: CGImage, _ rhs: CGImage) -> Bool {
        guard lhs.width == rhs.width, lhs.height == rhs.height,
              let a = lhs.dataProvider?.data, let b = rhs.dataProvider?.data else { return false }
        return CFEqual(a, b)
    }

    /// 用 CGWindowListCreateImage（新 SDK 标记为 obsoleted，但运行时仍可用）快速抓窗口，
    /// 实测 ~70ms/帧；ScreenCaptureKit 的 ScreenshotManager 在 macOS 27 上会一直卡住。
    private func captureViaWindowList() -> CGImage? {
        typealias CaptureFn = @convention(c) (CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption) -> Unmanaged<CGImage>?
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        let fn = unsafeBitCast(symbol, to: CaptureFn.self)
        var image: CGImage?
        let take = {
            if let unmanaged = fn(.null, .optionIncludingWindow, self.window.id, [.boundsIgnoreFraming, .bestResolution]) {
                image = unmanaged.takeRetainedValue()
            }
        }
        // 窗口截图 API 在后台线程调用会返回空，放回主线程执行
        if Thread.isMainThread {
            take()
        } else {
            DispatchQueue.main.sync(execute: take)
        }
        if image == nil {
            NSLog("screenshot: CGWindowListCreateImage 返回空 window=%d preflight=%d", window.id, CGPreflightScreenCaptureAccess() ? 1 : 0)
        }
        return image
    }

    /// 用 screencapture -R 直接截窗口所在的屏幕区域：实测约 0.1s，稳定、不依赖有问题的窗口截图 API。
    private func captureScreenRegion() -> CGImage? {
        guard let image = ScreenCaptureCLI.region(window.bounds) else { return nil }
        return ScreenshotGeometry.cgImage(of: image)
    }

    private func captureCG() -> CGImage? {
        // 优先按窗口 id 抓窗口自身内容：不会把选框/按钮浮层截进去，也没有边框，
        // 因此不需要隐藏浮层，避免闪烁。
        if let image = ScreenCaptureCLI.window(window.id) {
            return ScreenshotGeometry.cgImage(of: image)
        }
        var full = captureScreenRegion()
        if full == nil {
            NSLog("screenshot: 区域截图失败，回退窗口截图")
            full = captureViaWindowList()
        }
        if full == nil {
            NSLog("screenshot: 快速抓帧失败，回退 screencapture")
            if let image = ScreenCaptureCLI.window(window.id) {
                full = ScreenshotGeometry.cgImage(of: image)
            }
        }
        return full
    }

    /// 整窗截网页时只截 AXWebArea（浏览器地址栏/标签栏不参与拼接），
    /// 避免固定 chrome 拉偏对齐，也避免长图里出现重复标题栏。
    private lazy var webContentRect: CGRect? = {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(window.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        let target = matchAXWindow(windows)
        func search(_ e: AXUIElement, depth: Int) -> CGRect? {
            let role = axString(e, kAXRoleAttribute)
            if role == "AXWebArea" {
                var frameRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(e, "AXFrame" as CFString, &frameRef) == .success,
                   let frameRef, CFGetTypeID(frameRef) == AXValueGetTypeID() {
                    var rect = CGRect.zero
                    if AXValueGetValue(frameRef as! AXValue, .cgRect, &rect) {
                        return rect
                    }
                }
                if let pos = axCGPoint(e, kAXPositionAttribute), let size = axCGSize(e, kAXSizeAttribute) {
                    return CGRect(origin: pos, size: size)
                }
            }
            guard depth < 10, let kids = axValue(e, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
            for kid in kids { if let rect = search(kid, depth: depth + 1) { return rect } }
            return nil
        }
        guard let frame = target.flatMap({ search($0, depth: 0) }) else { return nil }
        // AX 全局坐标（左上原点）→ 窗口内坐标。
        let origin = CGPoint(x: frame.minX - window.bounds.minX, y: frame.minY - window.bounds.minY)
        let rect = CGRect(origin: origin, size: frame.size)
        guard rect.width >= 80, rect.height >= 80,
              let clipped = Optional(rect.intersection(CGRect(origin: .zero, size: window.bounds.size))),
              clipped.width >= 80, clipped.height >= 80 else { return nil }
        return clipped
    }()

    private func axCGPoint(_ e: AXUIElement, _ attribute: String) -> CGPoint? {
        guard let value = axValue(e, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    private func axCGSize(_ e: AXUIElement, _ attribute: String) -> CGSize? {
        guard let value = axValue(e, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }

    /// 按框选区域裁剪。每次都按当前图像尺寸重算，兼容 SCK(1x) 与 screencapture(2x)
    /// 两种抓帧通道换用；区域内没有固定边框，所以直接用整块内容参与拼接。
    private func cropped(_ full: CGImage) -> CGImage? {
        guard let cropSourceRect = cropSourceRect ?? webContentRect else { return full }
        let sx = CGFloat(full.width) / max(1, window.bounds.width)
        let sy = CGFloat(full.height) / max(1, window.bounds.height)
        guard sx > 0, sy > 0 else { return nil }
        // 选框边框只占边缘 2pt，向内收 2pt 把任何残留边线裁掉。
        var rect = CGRect(
            x: (cropSourceRect.minX + 2) * sx,
            y: (cropSourceRect.minY + 2) * sy,
            width: (cropSourceRect.width - 4) * sx,
            height: (cropSourceRect.height - 4) * sy
        ).integral
        rect = rect.intersection(CGRect(x: 0, y: 0, width: full.width, height: full.height))
        guard rect.width >= 2, rect.height >= 2 else { return nil }
        return full.cropping(to: rect)
    }

}

// MARK: - 长截屏进度窗

/// 长截屏交互边框：方向按钮控制程序滚动，停止/继续/完成控制流程。
final class ScreenshotRegionFrame {
    enum Action {
        case scrollUp, scrollDown, scrollLeft, scrollRight
        case holdScrollUp, holdScrollDown, holdScrollLeft, holdScrollRight
        case releaseScroll
        case stop, resume, finish, cancel
        case toggleManual
    }

    private let region: NSRect
    /// 拖拽最后落点（全局 AppKit 坐标）；按钮条贴到它所在的角。
    private let anchor: NSPoint?
    private var window: NSWindow?
    var onAction: ((Action) -> Void)?

    init(region: NSRect, anchor: NSPoint? = nil) {
        self.region = region
        self.anchor = anchor
    }

    func show() {
        let barHeight: CGFloat = 36
        let barWidth: CGFloat = 290
        let screen = NSScreen.screens.first { $0.frame.intersects(region) }
            ?? NSScreen.main ?? NSScreen.screens[0]
        let screenFrame = screen.frame

        // 默认放右下角；anchor 决定上下左右。
        let target = anchor ?? NSPoint(x: region.maxX, y: region.minY)
        let anchorRight = target.x >= region.midX
        let anchorBottom = target.y <= region.midY
        let barY = anchorBottom ? region.minY - barHeight - 4 : region.maxY + 4
        let rawX = anchorRight ? target.x - barWidth + 24 : target.x - 24
        let barX = max(screenFrame.minX + 4, min(rawX, screenFrame.maxX - barWidth - 4))
        let barFrame = NSRect(x: barX, y: barY, width: barWidth, height: barHeight)

        let frame = region.union(barFrame).insetBy(dx: -3, dy: -3)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        // 接收按钮点击；容器 hitTest 只在按钮范围内命中，其余区域不参与交互。
        window.ignoresMouseEvents = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let container = RegionFrameContainer(frame: NSRect(origin: .zero, size: frame.size))
        container.regionRect = NSRect(
            x: region.minX - frame.minX,
            y: region.minY - frame.minY,
            width: region.width,
            height: region.height
        )
        container.onAction = onAction
        window.contentView = container
        // 必须在视图有正确 frame 之后再装按钮；放在 updateConstraints 里不一定会执行。
        container.installButtons(at: NSPoint(
            x: barFrame.minX - frame.minX,
            y: barFrame.minY - frame.minY
        ))
        window.orderFrontRegardless()
        self.window = window
    }

    func close() {
        window?.orderOut(nil)
        window = nil
    }

    /// 抓帧前把边框/按钮浮层移出屏幕，避免蓝色选框和控件被截进长图。
    func hideForCapture() {
        guard let window else { return }
        let apply = {
            window.alphaValue = 0
            window.orderOut(nil)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.sync { apply() }
        }
    }

    func showAfterCapture() {
        guard let window else { return }
        let apply = {
            window.alphaValue = 1
            window.orderFrontRegardless()
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.sync { apply() }
        }
    }

    /// 滚动目标窗口时临时让边框窗口穿透鼠标，滚动结束后恢复按钮可点击。
    func setMousePassThrough(_ enabled: Bool) {
        guard let window else { return }
        if Thread.isMainThread {
            window.ignoresMouseEvents = enabled
        } else {
            DispatchQueue.main.sync { window.ignoresMouseEvents = enabled }
        }
    }
}

private final class RegionFrameContainer: NSView {
    /// 选取框在容器坐标中的位置（不再是固定的 y=36）。
    var regionRect: NSRect = .zero
    var onAction: ((ScreenshotRegionFrame.Action) -> Void)?
    private var buttons: [NSButton] = []
    private var actions: [Int: ScreenshotRegionFrame.Action] = [:]

    override func draw(_ dirtyRect: NSRect) {
        // 边框
        NSColor.controlAccentColor.setStroke()
        let path = NSBezierPath(rect: regionRect.insetBy(dx: 1, dy: 1))
        path.lineWidth = 2
        path.stroke()

        // 四角手柄
        let handle: CGFloat = 7
        NSColor.controlAccentColor.setFill()
        let corners = [
            NSPoint(x: regionRect.minX, y: regionRect.minY),
            NSPoint(x: regionRect.maxX, y: regionRect.minY),
            NSPoint(x: regionRect.minX, y: regionRect.maxY),
            NSPoint(x: regionRect.maxX, y: regionRect.maxY),
        ]
        for point in corners {
            NSBezierPath(rect: NSRect(
                x: point.x - handle / 2, y: point.y - handle / 2,
                width: handle, height: handle
            )).fill()
        }

        // 尺寸标签
        guard regionRect.height > 20 else { return }
        let text = "\(Int(regionRect.width.rounded())) ￗ \(Int(regionRect.height.rounded()))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let box = NSRect(
            x: regionRect.minX + 6, y: regionRect.maxY - textSize.height - 8,
            width: textSize.width + 12, height: textSize.height + 4
        )
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(at: NSPoint(x: box.minX + 6, y: box.minY + 2), withAttributes: attrs)
    }

    /// 边框本身只画图；只有操作按钮接受鼠标，避免遮住目标窗口的操作。
    override func hitTest(_ point: NSPoint) -> NSView? {
        for button in buttons where button.frame.contains(point) {
            return button
        }
        return nil
    }

    /// 由 ScreenshotRegionFrame.show() 在 frame 确定后调用，保证按钮一定创建。
    func installButtons(at origin: NSPoint) {
        guard buttons.isEmpty else { return }
        let btnSize = NSSize(width: 30, height: 26)
        let gap: CGFloat = 4
        let sep: CGFloat = 8

        // 方向按钮：⬆ ⬇ ⬅ ➡
        let dirActions: [(ScreenshotRegionFrame.Action, String)] = [
            (.scrollUp, "↑"), (.scrollDown, "↓"),
            (.scrollLeft, "←"), (.scrollRight, "→"),
        ]
        var x = origin.x + 6
        for (action, title) in dirActions {
            let btn = makeButton(title: title, action: action, x: x, y: origin.y + 4, size: btnSize)
            buttons.append(btn)
            addSubview(btn)
            x += btnSize.width + gap
        }
        x += sep

        // 控制按钮：手动模式 / ⏹ / ▶ / ✅
        let ctrlActions: [(ScreenshotRegionFrame.Action, String, NSColor)] = [
            (.toggleManual, "手", .systemOrange),
            (.stop, "⏹", .systemRed),
            (.resume, "▶", .systemGreen),
            (.finish, "✓", .systemBlue),
        ]
        for (action, title, color) in ctrlActions {
            let btn = makeButton(title: title, action: action, x: x, y: origin.y + 4, size: btnSize, color: color)
            buttons.append(btn)
            addSubview(btn)
            x += btnSize.width + gap
        }
    }

    private func makeButton(
        title: String, action: ScreenshotRegionFrame.Action,
        x: CGFloat, y: CGFloat, size: NSSize,
        color: NSColor = .controlAccentColor
    ) -> NSButton {
        let tag = buttons.count
        let btn = NSButton(title: title, target: self, action: #selector(buttonPressed(_:)))
        btn.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
        btn.bezelStyle = .regularSquare
        btn.font = .systemFont(ofSize: 14, weight: .bold)
        btn.keyEquivalent = ""
        btn.tag = tag
        actions[tag] = action
        btn.contentTintColor = color
        return btn
    }

    @objc private func buttonPressed(_ sender: NSButton) {
        guard let action = actions[sender.tag] else { return }
        onAction?(action)
    }
}

final class ScreenshotHUD {
    private let panel: NSPanel
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    private let spinner: NSProgressIndicator
    var onCancel: (() -> Void)?

    init(message: String) {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 104),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 360, height: 104))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        panel.contentView = effect

        spinner = NSProgressIndicator(frame: NSRect(x: 20, y: 58, width: 16, height: 16))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        effect.addSubview(spinner)

        titleLabel = NSTextField(labelWithString: message)
        titleLabel.frame = NSRect(x: 44, y: 58, width: 294, height: 18)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        effect.addSubview(titleLabel)

        detailLabel = NSTextField(labelWithString: "截屏中请不要操作该窗口 · Esc 结束")
        detailLabel.frame = NSRect(x: 20, y: 34, width: 250, height: 16)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        effect.addSubview(detailLabel)

        let cancel = NSButton(title: "结束", target: self, action: #selector(cancelPressed))
        cancel.bezelStyle = .rounded
        cancel.controlSize = .small
        cancel.frame = NSRect(x: 268, y: 12, width: 76, height: 24)
        effect.addSubview(cancel)
    }

    func show(on screen: NSScreen? = nil) {
        let target = screen ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = target.visibleFrame
        panel.setFrameOrigin(NSPoint(
            x: visible.midX - panel.frame.width / 2,
            y: visible.maxY - panel.frame.height - 96
        ))
        panel.orderFrontRegardless()
        // 键盘统一由 LongScreenshotRunner 的 local+global 监听处理（global 单监听在
        // 自己 app 成为 key window 时收不到事件，正是之前 Esc 失效的原因）。
    }

    func update(message: String) {
        titleLabel.stringValue = message
    }

    func close() {
        panel.orderOut(nil)
    }

    @objc private func cancelPressed() {
        onCancel?()
    }
}

// MARK: - 保存

extension NSImage {
    var screenshotPNGData: Data? {
        guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

/// 截屏 / 录屏落盘目录。设置 → 通用 里能改，改过就记住，截图窗口「存储」时也用这里。
enum CaptureOutput {
    static let key = "da.captureOutputDir"

    static var defaultDirectory: URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return pictures.appendingPathComponent("Screenshots", isDirectory: true)
    }

    /// 用户手动指定过目录没有。
    static var isCustom: Bool {
        let path = UserDefaults.standard.string(forKey: key) ?? ""
        // 选回默认目录等于没改，别在界面上标成「自定义」。
        return !path.isEmpty && path != defaultDirectory.path
    }

    static var directory: URL {
        let custom = UserDefaults.standard.string(forKey: key) ?? ""
        let dir = custom.isEmpty ? defaultDirectory : URL(fileURLWithPath: custom, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func setDirectory(_ url: URL?) {
        if let url {
            UserDefaults.standard.set(url.path, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// 目录选择框：默认停在当前目录，选定就记住。
    @discardableResult
    static func chooseDirectory(sheetFor window: NSWindow?, completion: @escaping (URL?) -> Void) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = "选择存储目录"
        panel.prompt = "存到这里"
        panel.message = "截屏和录屏都存进这个目录，以后不用再选。"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = directory
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else {
                completion(nil)
                return
            }
            setDirectory(url)
            completion(url)
        }
        if let window, window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
        return panel
    }
}

enum ScreenshotStorage {
    static var directory: URL { CaptureOutput.directory }

    static func filename() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "截屏 \(formatter.string(from: Date())).png"
    }

    @discardableResult
    static func write(_ image: NSImage, name: String = filename()) -> URL? {
        let url = directory.appendingPathComponent(name)
        guard let data = image.screenshotPNGData else { return nil }
        do {
            try data.write(to: url)
            return url
        } catch {
            NSLog("screenshot: 保存失败 \(error)")
            return nil
        }
    }

    static func copyToPasteboard(_ image: NSImage) {
        guard let data = image.screenshotPNGData else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.setData(data, forType: .png)
    }
}

// MARK: - 标注画布

/// 标注（画笔 / 文字 / 方框 / 圆）的数据与画法抽在这里：
/// 截图预览和手动拼接的「摆放画布」共用同一份，保证两边画出来一模一样。
struct ScreenshotAnnotation {
    enum Tool: Int {
        case rectangle, ellipse, pen, text
    }

    var tool: Tool
    var start: CGPoint
    var end: CGPoint
    var points: [CGPoint]
    var text: String
    var color: NSColor
    var lineWidth: CGFloat
    var fontSize: CGFloat

    /// 坐标是"图像像素 / 左上原点"，scale 是显示缩放
    func draw(scale: CGFloat) {
        color.setStroke()
        color.setFill()

        switch tool {
        case .rectangle:
            let path = NSBezierPath(rect: scaledRect(scale: scale))
            path.lineWidth = max(1, lineWidth * scale)
            path.stroke()

        case .ellipse:
            let path = NSBezierPath(ovalIn: scaledRect(scale: scale))
            path.lineWidth = max(1, lineWidth * scale)
            path.stroke()

        case .pen:
            guard points.count > 1 else { return }
            let path = NSBezierPath()
            path.move(to: CGPoint(x: points[0].x * scale, y: points[0].y * scale))
            for point in points.dropFirst() {
                path.line(to: CGPoint(x: point.x * scale, y: point.y * scale))
            }
            path.lineWidth = max(1, lineWidth * scale)
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()

        case .text:
            guard !text.isEmpty else { return }
            let font = NSFont.systemFont(ofSize: max(2, fontSize * scale), weight: .semibold)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            shadow.shadowBlurRadius = 3 * scale
            shadow.shadowOffset = NSSize(width: 0, height: -1 * scale)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .shadow: shadow,
            ]
            (text as NSString).draw(
                at: NSPoint(x: start.x * scale, y: start.y * scale),
                withAttributes: attrs
            )
        }
    }

    private func scaledRect(scale: CGFloat) -> NSRect {
        let minX = min(start.x, end.x) * scale
        let minY = min(start.y, end.y) * scale
        let width = abs(end.x - start.x) * scale
        let height = abs(end.y - start.y) * scale
        return NSRect(x: minX, y: minY, width: width, height: height)
    }
}

final class ScreenshotAnnotationCanvas: NSView, NSTextFieldDelegate {
    typealias Tool = ScreenshotAnnotation.Tool
    typealias Annotation = ScreenshotAnnotation

    let image: NSImage
    let pixelWidth: CGFloat
    let pixelHeight: CGFloat
    private(set) var displayScale: CGFloat

    var tool: Tool = .rectangle
    var strokeColor: NSColor = .systemRed
    var strokeWidth: CGFloat = 8
    var fontSize: CGFloat = 42
    private(set) var annotations: [Annotation] = []
    private var draft: Annotation?
    private var textField: NSTextField?
    private var textAnchor: CGPoint = .zero
    private var textFieldScale: CGFloat = 1

    override var isFlipped: Bool { true }

    init(image: NSImage, displayScale: CGFloat) {
        self.image = image
        self.pixelWidth = max(1, ScreenshotGeometry.pixelSize(of: image).width)
        self.pixelHeight = max(1, ScreenshotGeometry.pixelSize(of: image).height)
        self.displayScale = displayScale
        super.init(frame: NSRect(
            x: 0,
            y: 0,
            width: pixelWidth * displayScale,
            height: pixelHeight * displayScale
        ))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setDisplayScale(_ scale: CGFloat) {
        displayScale = max(0.05, min(8.0, scale))
        setFrameSize(NSSize(width: pixelWidth * displayScale, height: pixelHeight * displayScale))
        needsDisplay = true
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.10, alpha: 1).setFill()
        NSBezierPath(rect: bounds).fill()

        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(
            x: 0,
            y: 0,
            width: pixelWidth * displayScale,
            height: pixelHeight * displayScale
        ))

        for annotation in annotations {
            annotation.draw(scale: displayScale)
        }
        if let draft {
            draft.draw(scale: displayScale)
        }
    }

    // MARK: 鼠标

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        commitTextField()

        let point = convert(event.locationInWindow, from: nil)
        let imagePoint = CGPoint(x: point.x / displayScale, y: point.y / displayScale)
        if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            NSLog("screenshot: canvas down tool=%d point=%.0f,%.0f", tool.rawValue, point.x, point.y)
        }

        switch tool {
        case .text:
            beginText(at: imagePoint, viewPoint: point)
        case .pen:
            draft = Annotation(
                tool: .pen,
                start: imagePoint,
                end: imagePoint,
                points: [imagePoint],
                text: "",
                color: strokeColor,
                lineWidth: strokeWidth,
                fontSize: fontSize
            )
            needsDisplay = true
        case .rectangle, .ellipse:
            draft = Annotation(
                tool: tool,
                start: imagePoint,
                end: imagePoint,
                points: [],
                text: "",
                color: strokeColor,
                lineWidth: strokeWidth,
                fontSize: fontSize
            )
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard var current = draft else { return }
        let point = convert(event.locationInWindow, from: nil)
        let imagePoint = CGPoint(x: point.x / displayScale, y: point.y / displayScale)

        if current.tool == .pen {
            if let last = current.points.last,
               hypot(imagePoint.x - last.x, imagePoint.y - last.y) < 1.2 {
                return
            }
            current.points.append(imagePoint)
        } else {
            current.end = imagePoint
        }
        draft = current
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard var current = draft else {
            if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
                NSLog("screenshot: canvas up without draft")
            }
            return
        }
        draft = nil
        if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            NSLog("screenshot: canvas up tool=%d start=%.0f,%.0f end=%.0f,%.0f", current.tool.rawValue,
                  current.start.x, current.start.y, current.end.x, current.end.y)
        }

        switch current.tool {
        case .rectangle, .ellipse:
            guard abs(current.end.x - current.start.x) >= 3,
                  abs(current.end.y - current.start.y) >= 3 else {
                needsDisplay = true
                return
            }
            let minX = min(current.start.x, current.end.x)
            let minY = min(current.start.y, current.end.y)
            let maxX = max(current.start.x, current.end.x)
            let maxY = max(current.start.y, current.end.y)
            current.start = CGPoint(x: minX, y: minY)
            current.end = CGPoint(x: maxX, y: maxY)
            annotations.append(current)
        case .pen:
            guard current.points.count > 1 else {
                needsDisplay = true
                return
            }
            annotations.append(current)
        case .text:
            break
        }
        needsDisplay = true
    }

    // MARK: 文字

    private func beginText(at imagePoint: CGPoint, viewPoint: CGPoint) {
        let scale = displayScale
        let fieldHeight = max(24, fontSize * scale * 1.4)
        let fieldWidth = min(420, max(120, bounds.width - viewPoint.x - 8))
        let field = NSTextField(frame: NSRect(
            x: max(0, viewPoint.x),
            y: viewPoint.y,
            width: fieldWidth,
            height: fieldHeight
        ))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: max(12, fontSize * scale), weight: .semibold)
        field.textColor = strokeColor
        field.isEditable = true
        field.delegate = self
        field.target = self
        field.action = #selector(textFieldAction(_:))
        addSubview(field)
        textField = field
        textAnchor = imagePoint
        textFieldScale = scale
        window?.makeFirstResponder(field)
    }

    @objc private func textFieldAction(_ sender: NSTextField) {
        commitTextField()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitTextField()
    }

    func commitTextField() {
        guard let field = textField else { return }
        textField = nil
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let color = field.textColor ?? strokeColor
        let pointSize = field.font?.pointSize ?? fontSize * textFieldScale
        field.removeFromSuperview()
        guard !text.isEmpty else {
            needsDisplay = true
            return
        }
        annotations.append(Annotation(
            tool: .text,
            start: textAnchor,
            end: textAnchor,
            points: [],
            text: text,
            color: color,
            lineWidth: strokeWidth,
            fontSize: pointSize / max(0.01, textFieldScale)
        ))
        needsDisplay = true
    }

    // MARK: 操作

    func undo() {
        commitTextField()
        guard !annotations.isEmpty else { return }
        annotations.removeLast()
        needsDisplay = true
    }

    func clearAll() {
        commitTextField()
        annotations.removeAll()
        draft = nil
        needsDisplay = true
    }

    // MARK: 导出

    func renderedImage() -> NSImage? {
        let width = Int(pixelWidth)
        let height = Int(pixelHeight)
        guard width > 0, height > 0,
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
              ),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }

        commitTextField()

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high

        image.draw(in: NSRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))

        // 把上下文翻成左上角原点，和画布坐标一致
        context.cgContext.saveGState()
        context.cgContext.translateBy(x: 0, y: CGFloat(height))
        context.cgContext.scaleBy(x: 1, y: -1)
        let flipped = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = flipped
        for annotation in annotations {
            annotation.draw(scale: 1)
        }
        NSGraphicsContext.restoreGraphicsState()
        context.cgContext.restoreGState()

        NSGraphicsContext.restoreGraphicsState()

        let output = NSImage(size: NSSize(width: CGFloat(width), height: CGFloat(height)))
        output.addRepresentation(rep)
        return output
    }
}

// MARK: - 标注编辑器

final class ScreenshotEditorController: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow!
    private var canvas: ScreenshotAnnotationCanvas!
    private var scrollView: NSScrollView!
    private var statusLabel: NSTextField!
    private var colorWell: NSColorWell!
    private var widthPopup: NSPopUpButton!
    private var toolControl: NSSegmentedControl!
    private var zoomLabel: NSTextField!
    private var fitScale: CGFloat = 1
    private var zoom: CGFloat = 1
    private let image: NSImage

    var onClose: (() -> Void)?

    init(image: NSImage) {
        self.image = image
        super.init()
        buildWindow()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        if let spec = ProcessInfo.processInfo.environment["DA_SHOT_EDITOR_POS"],
           case let parts = spec.split(separator: ","), parts.count == 2,
           let topX = Double(parts[0]), let topY = Double(parts[1]),
           let screen = NSScreen.main {
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(x: CGFloat(topX), y: screen.frame.maxY - CGFloat(topY) - size.height))
        }
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        window.makeFirstResponder(canvas)
        // 长图默认从顶部（截图开头）开始显示，滚动条可继续查看后面内容。
        scrollView.documentView?.scrollToVisible(NSRect(x: 0, y: 0, width: 1, height: 1))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            DispatchQueue.main.async {
                let frame = self.window.frame
                let tools = self.toolControl.convert(self.toolControl.bounds, to: nil)
                NSLog("screenshot: editor frame=%.0f,%.0f,%.0f,%.0f tools=%.0f,%.0f,%.0f,%.0f",
                      frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
                      tools.origin.x, tools.origin.y, tools.size.width, tools.size.height)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    private func buildWindow() {
        let pixel = ScreenshotGeometry.pixelSize(of: image)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxCanvasWidth = min(1200, visible.width - 140)
        let scale = max(0.05, min(1.0, maxCanvasWidth / max(1, pixel.width)))
        fitScale = scale
        let canvasSize = NSSize(
            width: max(1, pixel.width * scale),
            height: max(1, pixel.height * scale)
        )
        let contentWidth = max(640, min(visible.width - 60, canvasSize.width + 32))
        let viewportHeight = min(visible.height * 0.72, max(320, canvasSize.height))
        let contentHeight = viewportHeight + 108

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: contentWidth, height: contentHeight),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "截屏标注 · \(Int(pixel.width)) × \(Int(pixel.height))"
        window.delegate = self
        window.isReleasedWhenClosed = false

        let content = NSView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: contentHeight))
        window.contentView = content

        canvas = ScreenshotAnnotationCanvas(image: image, displayScale: scale)
        canvas.frame = NSRect(origin: .zero, size: canvasSize)

        scrollView = NSScrollView(frame: .zero)
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = false
        scrollView.hasHorizontalScroller = true
        scrollView.usesPredominantAxisScrolling = false
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .windowBackgroundColor
        scrollView.borderType = .noBorder
        canvas.setFrameSize(canvasSize)
        scrollView.documentView = canvas
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(scrollView)

        toolControl = NSSegmentedControl(
            labels: ["矩形", "椭圆", "画笔", "文字"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(toolChanged(_:))
        )
        toolControl.selectedSegment = 0
        toolControl.controlSize = .small
        toolControl.segmentStyle = .rounded

        let undoButton = makeButton("撤销", #selector(undo))
        let clearButton = makeButton("清空", #selector(clear))
        let zoomOutButton = makeButton("－", #selector(zoomOut))
        zoomOutButton.keyEquivalent = "-"
        zoomOutButton.keyEquivalentModifierMask = .command
        let zoomInButton = makeButton("＋", #selector(zoomIn))
        zoomInButton.keyEquivalent = "="
        zoomInButton.keyEquivalentModifierMask = .command
        zoomLabel = NSTextField(labelWithString: "100%")
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        zoomLabel.textColor = .secondaryLabelColor
        zoomLabel.alignment = .center
        zoomLabel.widthAnchor.constraint(equalToConstant: 42).isActive = true
        let fitButton = makeButton("适应", #selector(zoomFit))
        fitButton.keyEquivalent = "0"
        fitButton.keyEquivalentModifierMask = .command
        let leading = NSStackView(views: [toolControl, undoButton, clearButton, zoomOutButton, zoomLabel, zoomInButton, fitButton])
        leading.orientation = .horizontal
        leading.spacing = 8
        leading.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(leading)

        colorWell = NSColorWell(frame: .zero)
        colorWell.color = .systemRed
        colorWell.target = self
        colorWell.action = #selector(colorChanged(_:))
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        colorWell.widthAnchor.constraint(equalToConstant: 40).isActive = true
        colorWell.heightAnchor.constraint(equalToConstant: 24).isActive = true

        widthPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        widthPopup.addItems(withTitles: ["细", "中", "粗"])
        widthPopup.selectItem(at: 1)
        widthPopup.controlSize = .small
        widthPopup.target = self
        widthPopup.action = #selector(widthChanged(_:))
        widthPopup.translatesAutoresizingMaskIntoConstraints = false
        widthPopup.widthAnchor.constraint(equalToConstant: 72).isActive = true

        let copyButton = makeButton("复制", #selector(copyImage))
        let saveButton = makeButton("存储", #selector(saveImage))
        saveButton.keyEquivalent = "s"
        saveButton.keyEquivalentModifierMask = .command
        let doneButton = makeButton("完成", #selector(done))

        let trailing = NSStackView(views: [colorWell, widthPopup, copyButton, saveButton, doneButton])
        trailing.orientation = .horizontal
        trailing.spacing = 8
        trailing.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(trailing)

        statusLabel = NSTextField(labelWithString: "拖拽画框 · 点「文字」在图上点击输入 · 原图已自动保存并复制")
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            leading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            leading.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            trailing.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            trailing.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            leading.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -8),

            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scrollView.topAnchor.constraint(equalTo: leading.bottomAnchor, constant: 10),
            scrollView.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -8),

            statusLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            statusLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
            statusLabel.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    private func makeButton(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 12)
        return button
    }

    // MARK: 动作

    @objc private func toolChanged(_ sender: NSSegmentedControl) {
        canvas.tool = ScreenshotAnnotationCanvas.Tool(rawValue: sender.selectedSegment) ?? .rectangle
        if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            NSLog("screenshot: editor tool=%d", sender.selectedSegment)
        }
        if canvas.tool == .text {
            statusLabel.stringValue = "在图上点一下，直接输入文字；回车确认"
        } else {
            statusLabel.stringValue = "拖拽画框 · Esc 关闭 · ⌘S 存储"
        }
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        canvas.strokeColor = sender.color
    }

    @objc private func widthChanged(_ sender: NSPopUpButton) {
        let widths: [CGFloat] = [4, 8, 14]
        let index = max(0, min(widths.count - 1, sender.indexOfSelectedItem))
        canvas.strokeWidth = widths[index]
    }

    @objc private func zoomIn() {
        applyZoom(zoom * 1.25)
    }

    @objc private func zoomOut() {
        applyZoom(zoom / 1.25)
    }

    @objc private func zoomFit() {
        applyZoom(1)
    }

    private func applyZoom(_ target: CGFloat) {
        let next = max(0.25, min(8, target))
        guard abs(next - zoom) > 0.001 else { return }
        // 以当前视口中心为锚点缩放，放大后仍停留在同一段内容上。
        let oldScale = max(0.01, canvas.displayScale)
        let visible = scrollView.contentView.bounds
        let center = NSPoint(
            x: (visible.midX) / oldScale,
            y: (visible.midY) / oldScale
        )
        zoom = next
        let newScale = fitScale * zoom
        canvas.setDisplayScale(newScale)
        zoomLabel.stringValue = "\(Int(round(zoom * 100)))%"
        let newSize = canvas.frame.size
        let origin = NSPoint(
            x: max(0, min(newSize.width - visible.width, center.x * newScale - visible.width / 2)),
            y: max(0, min(newSize.height - visible.height, center.y * newScale - visible.height / 2))
        )
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        statusLabel.stringValue = "缩放 \(Int(round(zoom * 100)))% · ⌘+ 放大 · ⌘- 缩小 · ⌘0 适应"
    }

    @objc private func undo() {
        canvas.undo()
        statusLabel.stringValue = "已撤销一笔"
    }

    @objc private func clear() {
        canvas.clearAll()
        statusLabel.stringValue = "已清空标注"
    }

    @objc private func copyImage() {
        guard let rendered = canvas.renderedImage() else {
            statusLabel.stringValue = "渲染失败"
            return
        }
        ScreenshotStorage.copyToPasteboard(rendered)
        statusLabel.stringValue = "已复制到剪贴板"
        // 复制完这一步就结束了，窗口留着只会碍事。
        window.close()
    }

    @objc private func saveImage() {
        guard let rendered = canvas.renderedImage() else {
            statusLabel.stringValue = "渲染失败"
            return
        }
        // 第一次存储先问放哪儿，选过就记住，之后直接写进那个目录。
        guard CaptureOutput.isCustom else {
            CaptureOutput.chooseDirectory(sheetFor: window) { [weak self] dir in
                guard let self, let dir else { return }
                self.writeAndClose(rendered, into: dir)
            }
            return
        }
        writeAndClose(rendered, into: CaptureOutput.directory)
    }

    private func writeAndClose(_ image: NSImage, into dir: URL) {
        guard let data = image.screenshotPNGData else {
            statusLabel.stringValue = "渲染失败"
            return
        }
        let url = dir.appendingPathComponent(ScreenshotStorage.filename())
        do {
            try data.write(to: url)
        } catch {
            let alert = NSAlert()
            alert.messageText = "存储失败"
            alert.informativeText = "\(dir.path)\n\(error.localizedDescription)"
            alert.runModal()
            statusLabel.stringValue = "存储失败：\(error.localizedDescription)"
            return
        }
        ScreenshotStorage.copyToPasteboard(image)
        NSLog("screenshot: 已保存 %@", url.path)
        window.close()
    }

    @objc private func done() {
        window.close()
    }
}

// MARK: - 截屏总控

final class ScreenshotController {
    private let hideBall: () -> Void
    private let showBall: () -> Void

    private var overlay: ScreenshotSelectionOverlay?
    private var editor: ScreenshotEditorController?
    private var runner: LongScreenshotRunner?
    private var hud: ScreenshotHUD?
    private var busy = false

    init(hideBall: @escaping () -> Void, showBall: @escaping () -> Void) {
        self.hideBall = hideBall
        self.showBall = showBall
    }

    // MARK: P0 矩形选取

    func beginRegionCapture(autoRect: NSRect? = nil) {
        guard !busy else { return }
        NSLog("screenshot: 开始矩形截屏")
        guard ScreenshotPermission.ensureScreenCapture() else {
            NSLog("screenshot: 屏幕录制权限未授予")
            return
        }
        NSLog("screenshot: 权限就绪")
        busy = true
        hideBall()

        let selection = ScreenshotSelectionOverlay(mode: .region)
        selection.autoSelectRect = autoRect ?? debugAutoRect()
        selection.onRect = { [weak self] rect in
            guard let self else { return }
            NSLog("screenshot: 选区完成 \(rect)")
            self.overlay = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                self.finishRegion(rect)
            }
        }
        selection.onCancel = { [weak self] in
            guard let self else { return }
            self.overlay = nil
            self.busy = false
            self.showBall()
        }
        overlay = selection
        selection.show()
        NSLog("screenshot: 覆盖窗已显示")
    }

    private func finishRegion(_ rect: NSRect) {
        defer {
            busy = false
            showBall()
        }
        NSLog("screenshot: 调用 screencapture rect=\(rect)")
        guard let image = ScreenCaptureCLI.region(rect) else {
            NSLog("screenshot: screencapture 失败")
            presentFailure()
            return
        }
        NSLog("screenshot: screencapture 返回 \(Int(image.size.width))x\(Int(image.size.height))")

        if let path = ProcessInfo.processInfo.environment["DA_SHOT_SAVE"], debugAutoEnabled {
            if let data = image.screenshotPNGData {
                try? data.write(to: URL(fileURLWithPath: path))
                NSLog("screenshot: 调试输出 \(path) \(Int(image.size.width))x\(Int(image.size.height))")
            }
            NSApp.terminate(nil)
            return
        }
        autoSave(image)
        openEditor(with: image)
    }

    // MARK: P2 滚动长截屏

    func beginLongCapture() {
        guard !busy else { return }
        closeEditor()
        guard ScreenshotPermission.ensureScreenCapture() else { return }
        busy = true
        hideBall()

        let cursor = NSEvent.mouseLocation
        let selection = ScreenshotSelectionOverlay(mode: .window)
        selection.onWindow = { [weak self] window, region, anchor in
            guard let self else { return }
            self.overlay = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                self.startLongCapture(window: window, region: region, cursorStart: cursor, anchor: anchor)
            }
        }
        selection.onCancel = { [weak self] in
            guard let self else { return }
            self.overlay = nil
            self.busy = false
            self.showBall()
        }
        overlay = selection
        selection.show()
    }

    // MARK: 手动拼接（相机取景框）

    func beginStitchCapture() {
        guard !busy else { return }
        closeEditor()
        guard ScreenshotPermission.ensureScreenCapture() else { return }
        busy = true
        hideBall()

        StitchCaptureManager.begin { [weak self] image in
            guard let self else { return }
            self.busy = false
            self.showBall()
            guard let image else { return }
            self.closeEditor()
            self.autoSave(image)
            self.openEditor(with: image)
        }
    }

    private func startLongCapture(
        window: PickerWindow, region: NSRect? = nil,
        cursorStart: NSPoint, anchor: NSPoint? = nil
    ) {
        // 程序滚动（CGEvent 滚轮/拖拽）与 AXWebArea 裁剪都依赖辅助功能权限；
        // 没有它时滚轮会被系统静默丢弃，扫描只会得到一帧静止画面。
        guard ScreenshotPermission.ensureAccessibility() else {
            NSLog("screenshot: 辅助功能未授权，长截屏中止")
            busy = false
            showBall()
            return
        }
        NSLog("screenshot: AX 已授权，开始长截屏 window=%d", window.id)
        let hud = ScreenshotHUD(message: "请滚动窗口页面，程序自动拼接")
        let screen = NSScreen.screens.first { $0.frame.intersects(window.appKitBounds) }
        hud.onCancel = { [weak self] in
            self?.runner?.finish()
        }
        hud.show(on: screen)
        self.hud = hud

        let runner = LongScreenshotRunner(
            window: window, region: region, cursorStart: cursorStart, anchor: anchor
        )
        runner.onProgress = { [weak self] frame in
            self?.hud?.update(message: "已拼接 \(frame) 段")
        }
        runner.onStatus = { [weak self] message in
            self?.hud?.update(message: message)
        }
        self.runner = runner

        // 调试钩子：无人值守验证时自动结束（等同于按 Esc）
        if let raw = ProcessInfo.processInfo.environment["DA_SHOT_LONGFINISH"],
           let seconds = Double(raw), seconds > 0 {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
                runner.finish()
            }
        }

        runner.run { [weak self] outcome in
            guard let self else { return }
            self.hud?.close()
            self.hud = nil
            self.runner = nil
            self.busy = false
            self.showBall()

            switch outcome {
            case .success(let image):
                // 先关掉旧批注窗口，再打开新截图的预览/批注窗口
                self.closeEditor()
                self.autoSave(image)
                self.openEditor(with: image)
            case .failure(let message):
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "长截屏失败"
                alert.informativeText = message
                alert.runModal()
            case .cancelled:
                break
            }
        }
    }

    // MARK: 编辑器 / 保存

    func closeEditor() {
        editor?.window.close()
        editor = nil
    }

    func openEditor(with image: NSImage) {
        let controller = ScreenshotEditorController(image: image)
        controller.onClose = { [weak self] in
            self?.editor = nil
        }
        editor = controller
        controller.show()
    }

    private func autoSave(_ image: NSImage) {
        if let path = ProcessInfo.processInfo.environment["DA_SHOT_SAVE"] {
            if let data = image.screenshotPNGData {
                try? data.write(to: URL(fileURLWithPath: path))
                NSLog("screenshot: 调试保存 \(path)")
            }
            return
        }
        ScreenshotStorage.copyToPasteboard(image)
        if let url = ScreenshotStorage.write(image) {
            NSLog("screenshot: 已保存 \(url.path)")
        }
    }

    func openScreenshotFolder() {
        NSWorkspace.shared.open(ScreenshotStorage.directory)
    }

    private func presentFailure() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "截屏失败"
        alert.informativeText = "没有拿到屏幕图像。请确认「屏幕录制」权限已授予，或换一个区域再试。"
        alert.runModal()
    }

    // MARK: 调试钩子

    private var debugAutoEnabled: Bool {
        ProcessInfo.processInfo.environment["DA_SHOT_AUTO"] != nil
    }

    private func debugAutoRect() -> NSRect? {
        guard let raw = ProcessInfo.processInfo.environment["DA_SHOT_AUTO"] else { return nil }
        let parts = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else { return nil }
        return NSRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    private func debugLongRegion() -> NSRect? {
        guard let value = ProcessInfo.processInfo.environment["DA_SHOT_LONGREGION"] else { return nil }
        let parts = value.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else { return nil }
        return NSRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    private func debugLongWindow() -> PickerWindow? {
        guard let raw = ProcessInfo.processInfo.environment["DA_SHOT_LONGWIN"] else { return nil }
        let windows = WindowPicker.windows(excludingPID: getpid())
        if raw == "front" { return windows.first }
        guard let number = UInt32(raw) else { return nil }
        return windows.first { $0.id == CGWindowID(number) }
    }

    func runDebugHooks() {
        let env = ProcessInfo.processInfo.environment

        if env["DA_SHOT_SELFTEST"] != nil {
            let ok = ScreenshotStitchSelfTest.run()
            NSLog("shot-selftest: %@", ok ? "PASS" : "FAIL")
            exit(ok ? 0 : 1)
        }

        if env["DA_STITCH_REG_SELFTEST"] != nil {
            let ok = StitchRegisterSelfTest.run()
            NSLog("stitch-reg-selftest: %@", ok ? "PASS" : "FAIL")
            exit(ok ? 0 : 1)
        }

        if env["DA_STITCH_SELFTEST"] != nil {
            let ok = StitchSelfTest.run()
            NSLog("stitch-selftest: %@", ok ? "PASS" : "FAIL")
            exit(ok ? 0 : 1)
        }

        if env["DA_STITCH_INSPECTOR_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                StitchSelfTest.inspectorDemo(exitAfter: 6)
            }
        }

        if let mode = env["DA_STITCH_UI_DEMO"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                StitchSmokeTest.uiDemo(windowID: nil, savePath: "/tmp/stitch/ui-\(mode).png")
            }
        }

        if let spec = env["DA_STITCH_SMOKE"] {
            // "windowID:输出路径:窗口归属关键字"，三者都可省
            let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let path = (parts.count > 1 && !parts[1].isEmpty)
                ? parts[1]
                : NSTemporaryDirectory() + "stitch-smoke.png"
            let windowID = UInt32(parts[0]).map { CGWindowID($0) }
            let owner = (parts.count > 2 && !parts[2].isEmpty) ? parts[2] : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let ok = StitchSmokeTest.run(savePath: path, windowID: windowID, ownerKeyword: owner)
                exit(ok ? 0 : 1)
            }
        }

        if env["DA_SHOT_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.openEditor(with: ScreenshotDebugImage.make())
            }
        }

        if let mode = env["DA_SHOT_DEMO"], mode != "0" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                if mode == "window" {
                    self?.beginLongCapture()
                } else {
                    self?.beginRegionCapture()
                }
            }
        }

        if let window = debugLongWindow() {
            let region = debugLongRegion()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.startLongCapture(
                    window: window,
                    region: region,
                    cursorStart: NSPoint(x: window.appKitBounds.midX, y: window.appKitBounds.midY)
                )
            }
        }

        if env["DA_SHOT_AUTO"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.beginRegionCapture()
            }
        }
    }
}

// MARK: - 调试图 / 拼接自检

enum ScreenshotDebugImage {
    static func make() -> NSImage {
        let width = 900, height = 620
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        if let gradient = NSGradient(colors: [
            NSColor(calibratedRed: 0.16, green: 0.22, blue: 0.33, alpha: 1),
            NSColor(calibratedRed: 0.52, green: 0.33, blue: 0.24, alpha: 1),
        ]) {
            gradient.draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: -35)
        }
        NSColor.white.withAlphaComponent(0.75).setStroke()
        for index in 0..<5 {
            let path = NSBezierPath(roundedRect: NSRect(
                x: 40 + CGFloat(index) * 150,
                y: 120,
                width: 120,
                height: 260
            ), xRadius: 12, yRadius: 12)
            path.lineWidth = 2
            path.stroke()
        }
        image.unlockFocus()
        return image
    }
}

enum ScreenshotStitchSelfTest {
    /// 从顶部算起裁剪（CGImage 用左下原点，需翻转 Y）
    private static func cropTopLeft(_ image: CGImage, x: Int, y: Int, w: Int, h: Int) -> CGImage? {
        image.cropping(to: CGRect(x: x, y: image.height - y - h, width: w, height: h))
    }

    static func run() -> Bool {
        let down = testScrollDown()
        let up = testScrollUp()
        let right = testScrollRight()
        let left = testScrollLeft()
        let diagonal = testScrollDiagonal()
        let idle = testIdle()
        let manual = testManualGeneric()
        print("selftest: down=\(down) up=\(up) right=\(right) left=\(left) diagonal=\(diagonal) idle=\(idle) manual=\(manual)")
        return down && up && right && left && diagonal && idle && manual
    }

    /// 手动模式没有期望位移，验证通用二维对齐。
    private static func testManualGeneric() -> Bool {
        let fw = 500, fh = 500
        guard let doc = makeImage(width: 3000, height: 500) else { return false }
        let scrolls = [1200, 900, 600, 300, 0]
        let assembler = LongCaptureAssembler(bottomMargin: 0)
        for (i, sx) in scrolls.enumerated() {
            guard let frame = doc.cropping(to: CGRect(x: sx, y: 0, width: fw, height: fh)) else { return false }
            if i == 0 {
                guard assembler.begin(frame: frame) else { return false }
            } else {
                let outcome = assembler.appendManual(frame: frame)
                guard case .appended(let m) = outcome,
                      m.dx == scrolls[i-1] - scrolls[i],
                      m.dy == 0 else {
                    print("selftest-manual: 位移错误 期望=(\(scrolls[i-1] - scrolls[i]),0) 实际=\(outcome)")
                    return false
                }
            }
        }
        return true
    }

    // MARK: 向下滚动：dy < 0，新内容在底部
    private static func testScrollDown() -> Bool {
        let fw = 800, fh = 500
        guard let doc = makeImage(width: fw, height: 3000) else { return false }
        let scrolls = [0, 300, 600, 900, 1200]
        let assembler = LongCaptureAssembler(bottomMargin: 0)
        for (i, sy) in scrolls.enumerated() {
            let frame = doc.cropping(to: CGRect(x: 0, y: sy, width: fw, height: fh))
            guard let frame else { return false }
            if i == 0 {
                guard assembler.begin(frame: frame) else { return false }
            } else {
                let outcome = assembler.append(frame: frame)
                guard case .appended(let m) = outcome,
                      m.dy == -(scrolls[i] - scrolls[i-1]) else {
                    print("selftest-down: 位移错误 期望=\(-(scrolls[i]-scrolls[i-1])) 实际=\(outcome)")
                    return false
                }
            }
        }
        // 与 frame 提取保持同一坐标约定（直接 cropping，左下原点）。
        let expected = doc.cropping(to: CGRect(x: 0, y: 0, width: fw, height: scrolls.last! + fh))
        return matches(assembler, expected: expected, label: "down")
    }

    // MARK: 向上滚动：dy > 0，新内容在顶部
    private static func testScrollUp() -> Bool {
        let fw = 800, fh = 500
        guard let doc = makeImage(width: fw, height: 3000) else { return false }
        let scrolls = [1200, 900, 600, 300, 0]
        let assembler = LongCaptureAssembler(bottomMargin: 0)
        for (i, sy) in scrolls.enumerated() {
            let frame = doc.cropping(to: CGRect(x: 0, y: sy, width: fw, height: fh))
            guard let frame else { return false }
            if i == 0 {
                guard assembler.begin(frame: frame) else { return false }
            } else {
                let outcome = assembler.append(frame: frame)
                guard case .appended(let m) = outcome,
                      m.dy == scrolls[i-1] - scrolls[i] else {
                    print("selftest-up: 位移错误 期望=\(scrolls[i-1]-scrolls[i]) 实际=\(outcome)")
                    return false
                }
            }
        }
        let expected = doc.cropping(to: CGRect(x: 0, y: scrolls.last!, width: fw, height: scrolls.first! + fh))
        return matches(assembler, expected: expected, label: "up")
    }

    // MARK: 向右滚动：dx < 0，新内容在右侧
    private static func testScrollRight() -> Bool {
        let fw = 500, fh = 500
        guard let doc = makeImage(width: 3000, height: fh) else { return false }
        let scrolls = [0, 300, 600, 900, 1200]
        let assembler = LongCaptureAssembler(bottomMargin: 0)
        for (i, sx) in scrolls.enumerated() {
            let frame = doc.cropping(to: CGRect(x: sx, y: 0, width: fw, height: fh))
            guard let frame else { return false }
            if i == 0 {
                guard assembler.begin(frame: frame) else { return false }
            } else {
                let outcome = assembler.append(frame: frame)
                guard case .appended(let m) = outcome,
                      m.dx == -(scrolls[i] - scrolls[i-1]) else {
                    print("selftest-right: 位移错误 期望=\(-(scrolls[i]-scrolls[i-1]))")
                    return false
                }
            }
        }
        let expected = cropTopLeft(doc, x: 0, y: 0, w: scrolls.last! + fw, h: fh)
        return matches(assembler, expected: expected, label: "right")
    }

    // MARK: 向左滚动：dx > 0，新内容在左侧
    private static func testScrollLeft() -> Bool {
        let fw = 500, fh = 500
        guard let doc = makeImage(width: 3000, height: fh) else { return false }
        let scrolls = [1200, 900, 600, 300, 0]
        let assembler = LongCaptureAssembler(bottomMargin: 0)
        for (i, sx) in scrolls.enumerated() {
            let frame = doc.cropping(to: CGRect(x: sx, y: 0, width: fw, height: fh))
            guard let frame else { return false }
            if i == 0 {
                guard assembler.begin(frame: frame) else { return false }
            } else {
                let outcome = assembler.append(frame: frame)
                guard case .appended(let m) = outcome,
                      m.dx == scrolls[i-1] - scrolls[i] else {
                    print("selftest-left: 位移错误 期望=\(scrolls[i-1]-scrolls[i])")
                    return false
                }
            }
        }
        let expected = cropTopLeft(doc, x: scrolls.last!, y: 0, w: scrolls.first! + fw, h: fh)
        return matches(assembler, expected: expected, label: "left")
    }

    // MARK: 斜向滚动：同时覆盖 dx/dy 正负组合
    private static func testScrollDiagonal() -> Bool {
        let fw = 400, fh = 400
        guard let doc = makeImage(width: 2000, height: 2000) else { return false }
        // 沿对角线移动时帧的并集只是一条斜带；补两帧把 500x500 的四个角都覆盖到。
        let scrolls = [(100, 100), (50, 50), (0, 0), (100, 0), (0, 100)]
        let assembler = LongCaptureAssembler(bottomMargin: 0)
        for (i, (sx, sy)) in scrolls.enumerated() {
            // 与 down/up 统一用直接 cropping（左下原点），签名 dy 符号才一致。
            let frame = doc.cropping(to: CGRect(x: sx, y: sy, width: fw, height: fh))
            guard let frame else { return false }
            if i == 0 {
                guard assembler.begin(frame: frame) else { return false }
            } else {
                let outcome = assembler.append(frame: frame)
                let (psx, psy) = scrolls[i-1]
                guard case .appended(let m) = outcome,
                      m.dx == psx - sx, m.dy == psy - sy else {
                    print("selftest-diag: 位移错误 期望=\(psx-sx),\(psy-sy) 实际=\(outcome)")
                    return false
                }
            }
        }
        // 期望画布覆盖 doc[0,0] 到 doc[100+400, 100+400]
        let expected = doc.cropping(to: CGRect(x: 0, y: 0, width: 500, height: 500))
        return matches(assembler, expected: expected, label: "diag")
    }

    // MARK: 同一画面不应被当成滚动
    private static func testIdle() -> Bool {
        guard let image = makeImage(width: 400, height: 300) else { return false }
        let assembler = LongCaptureAssembler(bottomMargin: 0)
        guard assembler.begin(frame: image) else { return false }
        guard case .unchanged = assembler.append(frame: image) else {
            print("selftest-idle: 重复帧被当作滚动")
            return false
        }
        return true
    }

    /// 直接比较原始像素（CGImage 的 data[0] 是底行，两张图同源所以可比）。
    private static func rawPixels(_ image: CGImage) -> [UInt8]? {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            let ctx = CGContext(
                data: base, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            guard let ctx else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? data : nil
    }

    private static func matches(_ assembler: LongCaptureAssembler, expected: CGImage?, label: String) -> Bool {
        guard let expected,
              let stitched = ScreenshotStitcher.compose(
                frames: assembler.frames,
                segments: assembler.segments,
                canvasWidth: assembler.canvasWidth,
                canvasHeight: assembler.canvasHeight
              ),
              let a = rawPixels(stitched), let b = rawPixels(expected),
              a.count == b.count else {
            print("selftest-\(label): 拼接失败 canvas=\(assembler.canvasWidth)x\(assembler.canvasHeight) expected=\(expected?.width ?? 0)x\(expected?.height ?? 0)")
            return false
        }

        var mismatches = 0
        var firstMismatch: String?
        for i in stride(from: 0, to: a.count, by: 4) {
            guard abs(Int(a[i]) - Int(b[i])) > 20 else { continue }
            mismatches += 1
            if firstMismatch == nil {
                let pixel = i / 4
                firstMismatch = "x=\(pixel % stitched.width) y=\(pixel / stitched.width) got=\(a[i]) want=\(b[i])"
            }
        }
        if let firstMismatch, ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            print("selftest-\(label)-first-mismatch: \(firstMismatch)")
            if let dir = ProcessInfo.processInfo.environment["DA_SHOT_DUMP"] {
                for (name, image) in [("\(label)-stitched", stitched), ("\(label)-expected", expected)] {
                    let rep = NSBitmapImageRep(cgImage: image)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
                    }
                }
            }
        }
        print("selftest-\(label): stitched=\(stitched.width)x\(stitched.height) expected=\(expected.width)x\(expected.height) mismatches=\(mismatches)")
        return mismatches == 0
    }

    /// 合成一张有二维结构的图（10px 色块 + 留白行），接近正文页面。
    private static func makeImage(width: Int, height: Int) -> CGImage? {
        var data = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let blankRow = (y % 37) < 4  // 37 是质数，避免周期性导致误匹配
            let rowSeed = UInt32(truncatingIfNeeded: y &* 2654435761)
            for x in 0..<width {
                let index = (y * width + x) * 4
                var value = 248
                if !blankRow {
                    let block = UInt32(x / 10)
                    let mixed = rowSeed ^ (block &* 40503)
                    if mixed % 5 != 0 {
                        value = Int(50 + (mixed % 110))
                    }
                }
                data[index] = UInt8(value)
                data[index + 1] = UInt8(value)
                data[index + 2] = UInt8(min(255, value + 6))
                data[index + 3] = 255
            }
        }
        var image: CGImage?
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }
            image = context.makeImage()
        }
        return image
    }
}

// MARK: - 全局快捷键 ⌃⌥4 / ⌃⌥5

/// 一个可自定义的全局快捷键（keyCode 为 Carbon 虚拟键码，modifiers 为 Carbon 修饰键位）
struct ScreenshotHotKeyCombo: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    static let defaultRegion = ScreenshotHotKeyCombo(
        keyCode: UInt32(kVK_ANSI_4),
        modifiers: UInt32(controlKey) | UInt32(optionKey)
    )
    static let defaultLong = ScreenshotHotKeyCombo(
        keyCode: UInt32(kVK_ANSI_5),
        modifiers: UInt32(controlKey) | UInt32(optionKey)
    )
    static let defaultStitch = ScreenshotHotKeyCombo(
        keyCode: UInt32(kVK_ANSI_X),
        modifiers: UInt32(shiftKey) | UInt32(cmdKey)
    )
    static let defaultMute = ScreenshotHotKeyCombo(
        keyCode: UInt32(kVK_ANSI_M),
        modifiers: UInt32(controlKey) | UInt32(optionKey)
    )
    static let defaultMusic = ScreenshotHotKeyCombo(
        keyCode: UInt32(kVK_ANSI_P),
        modifiers: UInt32(controlKey) | UInt32(optionKey)
    )

    var display: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + ScreenshotHotKeyCombo.keyName(for: keyCode)
    }

    static func keyName(for keyCode: UInt32) -> String {
        let map: [Int: String] = [
            kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
            kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
            kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
            kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
            kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
            kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
            kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
            kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
            kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
            kVK_ANSI_8: "8", kVK_ANSI_9: "9",
            kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[",
            kVK_ANSI_RightBracket: "]", kVK_ANSI_Backslash: "\\", kVK_ANSI_Semicolon: ";",
            kVK_ANSI_Quote: "'", kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".",
            kVK_ANSI_Slash: "/", kVK_ANSI_Grave: "`",
            kVK_Space: "空格", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫",
            kVK_Escape: "⎋", kVK_LeftArrow: "←", kVK_RightArrow: "→",
            kVK_UpArrow: "↑", kVK_DownArrow: "↓",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
            kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
            kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        ]
        return map[Int(keyCode)] ?? "键码 \(keyCode)"
    }
}

final class ScreenshotHotKeys {
    enum Kind { case region, long, stitch, mute, music }

    private static let regionDefaultsKey = "da.screenshot.regionHotKey"
    private static let longDefaultsKey = "da.screenshot.longHotKey"
    private static let stitchDefaultsKey = "da.screenshot.stitchHotKey"
    private static let muteDefaultsKey = "da.hotkey.mute"
    private static let musicDefaultsKey = "da.hotkey.music"

    private var handler: EventHandlerRef?
    private var regionRef: EventHotKeyRef?
    private var longRef: EventHotKeyRef?
    private var stitchRef: EventHotKeyRef?
    private var muteRef: EventHotKeyRef?
    private var musicRef: EventHotKeyRef?
    private var installed = false

    private(set) var regionCombo: ScreenshotHotKeyCombo
    private(set) var longCombo: ScreenshotHotKeyCombo
    private(set) var stitchCombo: ScreenshotHotKeyCombo
    private(set) var muteCombo: ScreenshotHotKeyCombo
    private(set) var musicCombo: ScreenshotHotKeyCombo

    var onRegion: (() -> Void)?
    var onLong: (() -> Void)?
    var onStitch: (() -> Void)?
    var onMute: (() -> Void)?
    var onMusic: (() -> Void)?

    init() {
        regionCombo = ScreenshotHotKeys.load(ScreenshotHotKeys.regionDefaultsKey) ?? .defaultRegion
        longCombo = ScreenshotHotKeys.load(ScreenshotHotKeys.longDefaultsKey) ?? .defaultLong
        stitchCombo = ScreenshotHotKeys.load(ScreenshotHotKeys.stitchDefaultsKey) ?? .defaultStitch
        muteCombo = ScreenshotHotKeys.load(ScreenshotHotKeys.muteDefaultsKey) ?? .defaultMute
        musicCombo = ScreenshotHotKeys.load(ScreenshotHotKeys.musicDefaultsKey) ?? .defaultMusic
    }

    func install() {
        guard !installed else { return }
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
            // 同理：截屏/长截屏的签名之外的按键事件必须放行，交给别的处理器。
            guard hotKeyID.signature == OSType(0x44415348) else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<ScreenshotHotKeys>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                switch hotKeyID.id {
                case 1: owner.onRegion?()
                case 2: owner.onLong?()
                case 3: owner.onStitch?()
                case 4: owner.onMute?()
                case 5: owner.onMusic?()
                default: break
                }
            }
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

        _ = register(regionCombo, identifier: 1, into: &regionRef)
        _ = register(longCombo, identifier: 2, into: &longRef)
        _ = register(stitchCombo, identifier: 3, into: &stitchRef)
        _ = register(muteCombo, identifier: 4, into: &muteRef)
        _ = register(musicCombo, identifier: 5, into: &musicRef)
        installed = true
    }

    /// 更新快捷键；系统不允许（冲突/非法）时回滚并返回 false
    @discardableResult
    func update(kind: Kind, combo: ScreenshotHotKeyCombo) -> Bool {
        switch kind {
        case .region: return setRegion(combo)
        case .long: return setLong(combo)
        case .stitch: return setStitch(combo)
        case .mute: return setMute(combo)
        case .music: return setMusic(combo)
        }
    }

    func setMute(_ combo: ScreenshotHotKeyCombo) -> Bool {
        let previous = muteCombo
        return swap(previous: previous, next: combo, key: ScreenshotHotKeys.muteDefaultsKey) { [self] combo in
            if let ref = muteRef { UnregisterEventHotKey(ref) }
            muteRef = nil
            var ref: EventHotKeyRef?
            guard register(combo, identifier: 4, into: &ref) else {
                var restore: EventHotKeyRef?
                _ = register(previous, identifier: 4, into: &restore)
                muteRef = restore
                return false
            }
            muteRef = ref
            muteCombo = combo
            return true
        }
    }

    func setMusic(_ combo: ScreenshotHotKeyCombo) -> Bool {
        let previous = musicCombo
        return swap(previous: previous, next: combo, key: ScreenshotHotKeys.musicDefaultsKey) { [self] combo in
            if let ref = musicRef { UnregisterEventHotKey(ref) }
            musicRef = nil
            var ref: EventHotKeyRef?
            guard register(combo, identifier: 5, into: &ref) else {
                var restore: EventHotKeyRef?
                _ = register(previous, identifier: 5, into: &restore)
                musicRef = restore
                return false
            }
            musicRef = ref
            musicCombo = combo
            return true
        }
    }

    func setStitch(_ combo: ScreenshotHotKeyCombo) -> Bool {
        let previous = stitchCombo
        return swap(previous: previous, next: combo, key: ScreenshotHotKeys.stitchDefaultsKey) { [self] combo in
            if let ref = stitchRef { UnregisterEventHotKey(ref) }
            stitchRef = nil
            var ref: EventHotKeyRef?
            guard register(combo, identifier: 3, into: &ref) else {
                var restore: EventHotKeyRef?
                _ = register(previous, identifier: 3, into: &restore)
                stitchRef = restore
                return false
            }
            stitchRef = ref
            stitchCombo = combo
            return true
        }
    }

    func setRegion(_ combo: ScreenshotHotKeyCombo) -> Bool {
        let previous = regionCombo
        return swap(previous: previous, next: combo, key: ScreenshotHotKeys.regionDefaultsKey) { [self] combo in
            if let ref = regionRef { UnregisterEventHotKey(ref) }
            regionRef = nil
            var ref: EventHotKeyRef?
            guard register(combo, identifier: 1, into: &ref) else {
                var restore: EventHotKeyRef?
                _ = register(previous, identifier: 1, into: &restore)
                regionRef = restore
                return false
            }
            regionRef = ref
            regionCombo = combo
            return true
        }
    }

    func setLong(_ combo: ScreenshotHotKeyCombo) -> Bool {
        let previous = longCombo
        return swap(previous: previous, next: combo, key: ScreenshotHotKeys.longDefaultsKey) { [self] combo in
            if let ref = longRef { UnregisterEventHotKey(ref) }
            longRef = nil
            var ref: EventHotKeyRef?
            guard register(combo, identifier: 2, into: &ref) else {
                var restore: EventHotKeyRef?
                _ = register(previous, identifier: 2, into: &restore)
                longRef = restore
                return false
            }
            longRef = ref
            longCombo = combo
            return true
        }
    }

    private func swap(
        previous: ScreenshotHotKeyCombo,
        next: ScreenshotHotKeyCombo,
        key: String,
        apply: (ScreenshotHotKeyCombo) -> Bool
    ) -> Bool {
        guard next != previous else { return true }
        guard apply(next) else { return false }
        if let data = try? JSONEncoder().encode(next) {
            UserDefaults.standard.set(data, forKey: key)
        }
        NSLog("screenshot: 快捷键更新为 %@", next.display)
        return true
    }

    @discardableResult
    private func register(_ combo: ScreenshotHotKeyCombo, identifier: UInt32, into ref: inout EventHotKeyRef?) -> Bool {
        let hotKeyID = EventHotKeyID(signature: OSType(0x44415348), id: identifier)
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status != noErr {
            NSLog("screenshot: 注册热键失败 status=%d (%@)", status, combo.display)
            return false
        }
        return true
    }

    private static func load(_ key: String) -> ScreenshotHotKeyCombo? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(ScreenshotHotKeyCombo.self, from: data)
    }
}

/// 快捷键录入面板：按下任意带修饰键的组合即生效，Esc 取消
final class ScreenshotHotKeyRecorder: NSObject {
    private var window: NSWindow?
    private var completion: ((ScreenshotHotKeyCombo) -> Void)?

    static func present(
        title: String,
        current: ScreenshotHotKeyCombo,
        completion: @escaping (ScreenshotHotKeyCombo) -> Void
    ) {
        let recorder = ScreenshotHotKeyRecorder()
        recorder.completion = completion
        recorder.show(title: title, current: current)
        // 持有到窗口关闭
        activeRecorder = recorder
    }

    private static var activeRecorder: ScreenshotHotKeyRecorder?

    private func show(title: String, current: ScreenshotHotKeyCombo) {
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 132),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.level = .floating

        let view = RecorderView(frame: NSRect(x: 0, y: 0, width: 380, height: 132))
        view.onCapture = { [weak self] combo in
            self?.finish(combo)
        }
        view.onCancel = { [weak self] in
            self?.close()
        }
        panel.contentView = view
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeFirstResponder(view)
        view.updateHint(current: current)
        window = panel
    }

    private func finish(_ combo: ScreenshotHotKeyCombo) {
        let callback = completion
        completion = nil
        close()
        callback?(combo)
    }

    private func close() {
        window?.orderOut(nil)
        window = nil
        ScreenshotHotKeyRecorder.activeRecorder = nil
    }
}

private final class RecorderView: NSView {
    var onCapture: ((ScreenshotHotKeyCombo) -> Void)?
    var onCancel: (() -> Void)?

    private var hint: String = "请按下新的快捷键"
    private let hintLabel = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "需包含 ⌃ ⌥ ⌘ ⇧ 中至少一个修饰键　·　Esc 取消")

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        hintLabel.frame = NSRect(x: 20, y: 74, width: 340, height: 30)
        hintLabel.font = .systemFont(ofSize: 22, weight: .semibold)
        hintLabel.alignment = .center
        addSubview(hintLabel)

        subLabel.frame = NSRect(x: 20, y: 46, width: 340, height: 20)
        subLabel.font = .systemFont(ofSize: 11)
        subLabel.textColor = .secondaryLabelColor
        subLabel.alignment = .center
        addSubview(subLabel)
        refreshLabel()
    }

    required init?(coder: NSCoder) { fatalError() }

    func updateHint(current: ScreenshotHotKeyCombo) {
        hint = "当前：\(current.display)　按下新快捷键"
        refreshLabel()
    }

    private func refreshLabel() {
        hintLabel.stringValue = hint
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            onCancel?()
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var carbon: UInt32 = 0
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        guard carbon != 0 else {
            NSSound.beep()
            hint = "至少需要一个修饰键（⌃ ⌥ ⌘ ⇧）"
            refreshLabel()
            return
        }
        let combo = ScreenshotHotKeyCombo(keyCode: UInt32(event.keyCode), modifiers: carbon)
        onCapture?(combo)
    }
}
