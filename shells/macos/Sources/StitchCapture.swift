// 手动拼接（M1）：可拖动的取景框 + 右侧四键控制板 + 按窗口 ID 抓帧 + 分段数据结构。
//
// 与长截屏的分工见 docs/stitch-capture-plan.md：
//   长截屏 = 程序滚动、自动拼；手动拼接 = 用户移动画面、按快门、程序只读抓帧。
// 本文件不含任何"程序去拖动/滚动目标窗口"的逻辑（v1/v2 已否决）。

import AppKit
import CoreGraphics
import QuartzCore

/// 拼接的诊断产物统一放 /tmp/stitch/，别和桌面宠物那套（/tmp/w_*.png、live_*.log）混在一起。
enum StitchDiag {
    static let dir = "/tmp/stitch"
    /// 一行一条，追加写。真机复现后直接看这个文件，不用抓控制台。
    static func log(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let text = f.string(from: Date()) + " " + line + "\n"
        let path = self.path("trace.log")
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(text.data(using: .utf8) ?? Data())
            handle.closeFile()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// 文件名用的时间戳（时分秒），同一步连续失败不会互相覆盖
    static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HHmmss"
        return f.string(from: Date())
    }
    static func path(_ name: String) -> String {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/" + name
    }
}

// MARK: - 抓帧

/// 只抓目标窗口自身的合成结果：上层窗口（包括我们的相机框、鬼影、控制板）都不会入镜。
/// 用 CGWindowListCreateImage 是因为 SCK 的 ScreenshotManager 在本机会一直卡住（见长截屏的实测记录）。
enum StitchWindowCapture {
    typealias CaptureFn = @convention(c) (
        CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption
    ) -> Unmanaged<CGImage>?

    private static let fn: CaptureFn? = {
        guard let handle = dlopen(
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW
        ), let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CaptureFn.self)
    }()

    /// 整屏图（自检用，和上面同一个 dlsym 入口）
    static var fnForScreen: CaptureFn? { fn }

    /// 整窗图（设备像素）。窗口截图 API 在后台线程调用会返回空，必须回主线程。
    static func window(_ id: CGWindowID) -> CGImage? {
        guard let fn else { return nil }
        var image: CGImage?
        let take = {
            if let unmanaged = fn(
                .null, .optionIncludingWindow, id, [.boundsIgnoreFraming, .bestResolution]
            ) {
                image = unmanaged.takeRetainedValue()
            }
        }
        if Thread.isMainThread {
            take()
        } else {
            DispatchQueue.main.sync(execute: take)
        }
        return image
    }

    /// 从整窗图里裁出屏幕矩形（AppKit 坐标）。
    static func crop(
        _ full: CGImage, windowBounds: CGRect, screenRect: NSRect
    ) -> CGImage? {
        let cg = ScreenshotGeometry.cgRect(fromAppKit: screenRect)
        let scale = CGFloat(full.width) / max(windowBounds.width, 1)
        let local = CGRect(
            x: (cg.minX - windowBounds.minX) * scale,
            y: (cg.minY - windowBounds.minY) * scale,
            width: cg.width * scale,
            height: cg.height * scale
        )
        // 允许半个像素的浮点误差，超出窗口的部分向内收。
        let bounds = CGRect(x: 0, y: 0, width: full.width, height: full.height)
        let clipped = local.intersection(bounds)
        guard clipped.width >= 8, clipped.height >= 8 else { return nil }
        return full.cropping(to: clipped.integral)
    }
}

// MARK: - 分段数据

/// 一块已落下的画面。offset 是段内归一化偏移（设备像素，左上原点，y 向下）。
struct StitchFrame {
    let image: CGImage
    let offset: CGPoint
    /// 拍这张时取景框在屏幕上的位置（AppKit 坐标）。撤销之后要拿它重建鬼影基准。
    var frameRect: NSRect = .zero
}

final class StitchSegment {
    let index: Int
    private(set) var frames: [StitchFrame] = []

    private var cachedThumb: NSImage?
    private var cachedMaxSide: CGFloat = 0
    private var thumbnailDirty = true

    init(index: Int) { self.index = index }

    var isEmpty: Bool { frames.isEmpty }
    var last: StitchFrame? { frames.last }

    func append(_ frame: StitchFrame) {
        frames.append(frame)
        thumbnailDirty = true
    }

    @discardableResult
    func popLast() -> StitchFrame? {
        let frame = frames.popLast()
        thumbnailDirty = true
        return frame
    }

    /// 段内内容包围盒（设备像素），已包含宽高。
    var contentBounds: CGRect {
        var union = CGRect.null
        for frame in frames {
            let rect = CGRect(
                origin: frame.offset,
                size: CGSize(width: frame.image.width, height: frame.image.height)
            )
            union = union.isNull ? rect : union.union(rect)
        }
        return union.isNull ? .zero : union
    }

    /// 只裁"真的有帧盖住"的部分，空档留透明（不画斜纹）。
    /// 定位中心时用这块做鬼影：斜纹是"没拼到"，不是内容，让它参与对位只会误导。
    func contentOnlyCrop(of rect: CGRect) -> CGImage? {
        let w = Int(rect.width.rounded()), h = Int(rect.height.rounded())
        guard w > 2, h > 2, !frames.isEmpty else { return nil }
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        var drew = false
        for frame in frames {
            let f = CGRect(
                x: frame.offset.x, y: frame.offset.y,
                width: CGFloat(frame.image.width), height: CGFloat(frame.image.height)
            )
            let inter = f.intersection(rect)
            guard inter.width >= 1, inter.height >= 1 else { continue }
            let sub = CGRect(
                x: inter.minX - f.minX, y: inter.minY - f.minY,
                width: inter.width, height: inter.height
            ).integral
            guard let piece = frame.image.cropping(to: sub) else { continue }
            // 合成坐标 y 向下，CGContext 默认 y 向上，换算一下
            let dest = CGRect(
                x: inter.minX - rect.minX,
                y: CGFloat(h) - (inter.minY - rect.minY) - inter.height,
                width: inter.width, height: inter.height
            )
            ctx.draw(piece, in: dest)
            drew = true
        }
        return drew ? ctx.makeImage() : nil
    }

    /// 这块区域里有多少比例是真的被某一帧覆盖到的（0…1）。
    /// 斜着搬两块时，包围盒有两个角没有任何帧，从那儿裁出来的鬼影会带白边。
    func coverage(of rect: CGRect) -> Double {
        guard rect.width > 1, rect.height > 1, !frames.isEmpty else { return 0 }
        let steps = 24
        var hit = 0
        var total = 0
        for i in 0..<steps {
            for j in 0..<steps {
                let point = CGPoint(
                    x: rect.minX + rect.width * (CGFloat(i) + 0.5) / CGFloat(steps),
                    y: rect.minY + rect.height * (CGFloat(j) + 0.5) / CGFloat(steps)
                )
                total += 1
                let covered = frames.contains { frame in
                    CGRect(
                        x: frame.offset.x, y: frame.offset.y,
                        width: CGFloat(frame.image.width), height: CGFloat(frame.image.height)
                    ).contains(point)
                }
                if covered { hit += 1 }
            }
        }
        return total > 0 ? Double(hit) / Double(total) : 0
    }

    /// 摊平成段内一张图（相对 contentBounds 左上角）。
    func compose() -> CGImage? {
        let bounds = contentBounds
        let width = Int(bounds.width.rounded()), height = Int(bounds.height.rounded())
        guard width > 0, height > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        // 先铺一层"空档"标记：斜向细线。以前这里是透明，grayscale() 会填成纯白，
        // 于是鬼影上多出一条白条——看着像内容，其实是没拼到的地方，照着对越对越偏。
        ctx.setFillColor(gray: 0.97, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setStrokeColor(gray: 0.74, alpha: 1)
        ctx.setLineWidth(1)
        var hatch = -CGFloat(height)
        while hatch < CGFloat(width) {
            ctx.move(to: CGPoint(x: hatch, y: 0))
            ctx.addLine(to: CGPoint(x: hatch + CGFloat(height), y: CGFloat(height)))
            hatch += 9
        }
        ctx.strokePath()
        for frame in frames {
            // 落整像素：offset 是亚像素拟合出来的小数，按小数画会在接缝处留下
            // 一条半透明缝——拼得越多越明显，从那儿裁鬼影就是一道白边。
            let x = (frame.offset.x - bounds.minX).rounded()
            // CGContext 原点在左下，offset 的 y 向下，所以翻转。
            let y = (bounds.height - (frame.offset.y - bounds.minY) - CGFloat(frame.image.height)).rounded()
            ctx.draw(frame.image, in: CGRect(
                x: x, y: y, width: CGFloat(frame.image.width), height: CGFloat(frame.image.height)
            ))
        }
        return ctx.makeImage()
    }

    /// 删掉某一块（检视窗"删除块"用）。中间块删掉不影响后面块的绝对偏移。
    @discardableResult
    func remove(at index: Int) -> StitchFrame? {
        guard frames.indices.contains(index) else { return nil }
        thumbnailDirty = true
        return frames.remove(at: index)
    }

    /// 在给定区域里挑一块"百分之百有内容"的样本（和某一帧的交集里取最大的一块）。
    /// 定位中心时拿它做配准：斜纹空档是不透明但没内容的，混进去会把对位带偏。
    func coveredSubrect(of rect: CGRect) -> CGRect? {
        var best = CGRect.null
        for frame in frames {
            let f = CGRect(
                x: frame.offset.x, y: frame.offset.y,
                width: CGFloat(frame.image.width), height: CGFloat(frame.image.height)
            )
            let inter = f.intersection(rect)
            guard inter.width >= 1, inter.height >= 1 else { continue }
            if best.isNull || inter.width * inter.height > best.width * best.height {
                best = inter
            }
        }
        guard !best.isNull, best.width >= 24, best.height >= 24 else { return nil }
        let snapped = best.integral
        return (snapped.width >= 24 && snapped.height >= 24) ? snapped : nil
    }

    /// 最新一块在段内图里的位置（视图坐标，原点左下），检视窗用它画虚线框。
    func latestFrameRectInContent() -> CGRect? {
        guard let frame = frames.last else { return nil }
        let bounds = contentBounds
        return CGRect(
            x: frame.offset.x - bounds.minX,
            y: bounds.height - (frame.offset.y - bounds.minY) - CGFloat(frame.image.height),
            width: CGFloat(frame.image.width),
            height: CGFloat(frame.image.height)
        )
    }

    /// 缩略图：按段内偏移缩小绘制，长边不超过 maxSide。结果缓存——每帧重画都重合成会把拖动拖卡。
    func thumbnail(maxSide: CGFloat) -> NSImage? {
        if !thumbnailDirty, let cachedThumb, cachedMaxSide == maxSide {
            return cachedThumb
        }
        let image = renderThumbnail(maxSide: maxSide)
        cachedThumb = image
        cachedMaxSide = maxSide
        thumbnailDirty = false
        return image
    }

    private func renderThumbnail(maxSide: CGFloat) -> NSImage? {
        guard let composed = compose() else { return nil }
        let scale = min(1, maxSide / CGFloat(max(composed.width, composed.height)))
        let width = max(1, Int((CGFloat(composed.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(composed.height) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(composed, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = ctx.makeImage() else { return nil }
        return NSImage(cgImage: scaled, size: NSSize(width: width, height: height))
    }
}

final class StitchSession {
    private(set) var segments: [StitchSegment] = []

    init() { segments = [StitchSegment(index: 1)] }

    var current: StitchSegment { segments[segments.count - 1] }
    var segmentCount: Int { segments.count }
    var totalFrames: Int { segments.reduce(0) { $0 + $1.frames.count } }

    func startNewSegment() {
        guard !current.isEmpty else { return }
        segments.append(StitchSegment(index: segments.count + 1))
    }

    /// 撤销：段内弹一块；已到段首则退回上一段末尾；空段直接消失。
    @discardableResult
    func undo() -> Bool {
        if current.isEmpty {
            guard segments.count > 1 else { return false }
            segments.removeLast()
            return true
        }
        current.popLast()
        if current.isEmpty && segments.count > 1 {
            segments.removeLast()
        }
        return true
    }

    /// 多段合并成一张（每段一张整图，按段顺序纵向摞），返回每段的顶边 y（像素，左上原点）。
    /// 摆放画布只负责"摆"，段内按自己的真实偏移拼好，不做跨段自动合边。
    func composeAll() -> (images: [CGImage], tops: [CGFloat])? {
        var images: [CGImage] = []
        for segment in segments {
            guard let image = segment.compose() else { return nil }
            images.append(image)
        }
        guard !images.isEmpty else { return nil }
        var tops: [CGFloat] = []
        var y: CGFloat = 0
        for image in images {
            tops.append(y)
            y += CGFloat(image.height)
        }
        return (images, tops)
    }
}

// MARK: - 面板

final class StitchCameraPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - 相机总控

enum StitchHitRegion: Equatable {
    case frame
    case corner(Int)      // 0 左下 1 右下 2 右上 3 左上
    case button(Int)      // 0 撤销 1 快门 2 新起一段 3 完成 4 放弃
    case thumbnail
    case boardBar         // 控制板上的拖拽条（连同板背景）
    case ghostLock        // 鬼影角上的锁定/解锁小按钮
    case ghostChoice(Int) // "中心"选位置时，四个候选鬼影（0 左 1 右 2 上 3 下）
    case centerButton     // 缩略图角上的"中心"按钮
    case centerCancel     // 定位调整里的"取消定位调整"
    case centerConfirm    // 定位调整里的"已对齐 · 落块"
    case none
}

final class StitchCameraController {
    static let boardWidth: CGFloat = 220
    /// 上拖拽条 10 + 按钮行 48 + 间隙 8 + 缩略图 92 + 间隙 6 + 下拖拽条 10
    static let boardHeight: CGFloat = 174
    static let thumbHeight: CGFloat = 92
    static let gap: CGFloat = 10
    static let shadowPad: CGFloat = 12
    static let statusPad: CGFloat = 30
    static let dragBarHeight: CGFloat = 10
    static let cornerSize: CGFloat = 18
    static let borderBand: CGFloat = 18
    static let minFrameSize = NSSize(width: 160, height: 120)

    let target: PickerWindow
    var onFinish: ((NSImage?) -> Void)?

    private(set) var frameScreen: NSRect
    private(set) var boardScreen: NSRect = .zero
    private(set) var boardOnLeft = false
    private(set) var boardDecoupled = false

    private let panel: StitchCameraPanel
    private let view: StitchCameraView
    private let session = StitchSession()

    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    private var passthroughTimer: Timer?
    private var dragMonitor: Any?
    private var zoomMonitor: Any?
    private var flashUntil: Date?
    private var flashTimer: Timer?

    /// 上一次快门时的框位置，用来算相机位移
    private var lastShotFrame: NSRect?
    /// 上一张的灰度版，做鬼影用
    private var ghost: CGImage?
    /// 用户直接拖下层画布产生的位移（全局监听），只当先验
    private var contentDragStart: NSPoint?
    private var contentDragTotal: CGPoint = .zero
    /// 上一次快门配准出来的真实位移（AppKit 点坐标），用来对齐鬼影
    private var measuredRelative: CGPoint?
    /// 鬼影方向的锁（轴向 + 方向），一次拖动内保持不变
    private var ghostLock: (axis: Int, sign: CGFloat)?
    /// 上一次快门的配准结果，供状态栏/检视窗展示
    private var lastMatch: StitchMatch?

    /// 拖动过程中的"现在按快门能不能成"实时判断
    struct LiveCheck {
        var ok: Bool
        var text: String
    }

    private(set) var liveCheck: LiveCheck?
    private var liveMisses = 0
    private var liveTimer: Timer?
    /// 鬼影探测的配准计算跑在这条串行队列上（不进主线程）。
    private let probeQueue = DispatchQueue(label: "da.stitch.ghostprobe", qos: .userInitiated)
    /// 上一次探测还没算完就不再发新的：宁可少一次，也不排队。
    private var probeInFlight = false

    /// 鬼影取哪一截内容：默认取上一张的边缘一条；
    /// "中心"功能可以让用户从缩略图里指定一块（内容不在边上时靠这个）
    enum GhostSource: Equatable {
        case edge
        /// 段内合成图坐标（左上原点，像素）
        case composed(CGRect)
    }

    private(set) var ghostSource: GhostSource = .edge
    /// 鬼影被钉住（锁按钮，或"中心"里选好了位置）：下次快门成功前不动
    private(set) var ghostPinned = false
    private var pinnedRelative: CGPoint?

    /// 中心选择：off 正常 / picking 在缩略图上挪小框、同时在相机框里选方向
    enum CenterMode: Equatable { case off, picking }
    private(set) var centerMode: CenterMode = .off
    /// picking 时的选择框（缩略图视图坐标，原点左下）
    private(set) var centerPickRect: NSRect = .zero
    /// picking 时鼠标悬在哪个三角区上（0 左 1 右 2 上 3 下）
    private(set) var centerHoverSide: Int?
    /// 进 picking 时缓存整段合成图：拖框预览直接从这里裁，不再每帧重合成
    private var pickCanvas: CGImage?
    /// 中心内容锁定后用的那张灰度图（从合成画布裁出来的那一块）
    private var pickedGhost: CGImage?
    private var centerDragStart: NSPoint?
    private var centerDragRect: NSRect = .zero

    /// 最近一次抓帧的 设备像素/点
    private var captureScale: CGFloat = 2
    /// 页面不能缩放这类提示的临时覆盖文案
    private var hintText: String?
    private var hintUntil: Date?

    private var hoveredButton: Int? = nil
    private var pressedButton: Int? = nil
    private var dragMode: DragMode = .none
    private var dragStartMouse: NSPoint = .zero
    private var dragStartFrame: NSRect = .zero
    private var closed = false

    private enum DragMode { case none, move, resize(Int) }

    // 快门节流：抓帧 ~70ms，连按不要排队
    private var lastShotAt = Date.distantPast

    var statusTitle: String = "按快门拍第一张"
    var statusDetail: String = "拖动取景框 · Return 也可"

    init(target: PickerWindow, initialFrame: NSRect) {
        self.target = target
        let clamped = StitchCameraController.clamp(
            initialFrame, to: target.appKitBounds
        )
        self.frameScreen = clamped

        panel = StitchCameraPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        view = StitchCameraView()

        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.acceptsMouseMovedEvents = true
        panel.ignoresMouseEvents = false
        panel.sharingType = .none
        view.controller = self
        panel.contentView = view
    }

    // MARK: 生命周期

    func show() {
        startLiveProbe()
        relayout()
        refreshStatus()
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(view)
        installMonitors()
        // 光靠 mouseMoved 更新穿透状态会漏：鼠标从窗口上方直接压到按钮/边框时，
        // 那一下点击可能还被忽略着。定时对一次状态，代价极低。
        passthroughTimer?.invalidate()
        // 只决定 ignoresMouseEvents，10Hz 已远超人手能感知的差别；
        // 原来 30Hz 且 tolerance=0，等于每秒 30 次固定唤醒。
        let pass = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.updatePassthrough()
        }
        pass.tolerance = 0.02
        RunLoop.main.add(pass, forMode: .common)
        passthroughTimer = pass
    }

    func close() {
        guard !closed else { return }
        closed = true
        flashTimer?.invalidate()
        flashTimer = nil
        liveTimer?.invalidate()
        liveTimer = nil
        probeInFlight = false
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        if let zoomMonitor { NSEvent.removeMonitor(zoomMonitor) }
        passthroughTimer?.invalidate()
        passthroughTimer = nil
        StitchInspector.close()
        mouseMonitor = nil
        keyMonitor = nil
        dragMonitor = nil
        zoomMonitor = nil
        panel.orderOut(nil)
    }

    private func finish(_ image: NSImage?) {
        close()
        onFinish?(image)
    }

    // MARK: 布局

    private var visibleFrame: NSRect {
        let screen = NSScreen.screens.first { $0.frame.intersects(frameScreen) } ?? NSScreen.main
        return screen?.visibleFrame ?? ScreenshotGeometry.allScreensBounds()
    }

    private static func clamp(_ rect: NSRect, to bounds: NSRect) -> NSRect {
        var result = rect
        result.size.width = min(result.width, bounds.width)
        result.size.height = min(result.height, bounds.height)
        result.origin.x = min(max(result.minX, bounds.minX), bounds.maxX - result.width)
        result.origin.y = min(max(result.minY, bounds.minY), bounds.maxY - result.height)
        return result
    }

    func relayout() {
        let visible = visibleFrame

        // 板优先放右侧；右侧不够 180 就翻到左侧
        let rightSpace = visible.maxX - frameScreen.maxX
        boardOnLeft = rightSpace < StitchCameraController.boardWidth + StitchCameraController.gap
        var bx = boardOnLeft
            ? frameScreen.minX - StitchCameraController.gap - StitchCameraController.boardWidth
            : frameScreen.maxX + StitchCameraController.gap

        // 垂直：板顶与框顶对齐，越界则整体上移贴住可视区底部
        var by = min(frameScreen.maxY, visible.maxY) - StitchCameraController.boardHeight
        if by < visible.minY { by = visible.minY }
        boardDecoupled = by + StitchCameraController.boardHeight < frameScreen.maxY - 1

        bx = min(max(bx, visible.minX), visible.maxX - StitchCameraController.boardWidth)
        boardScreen = NSRect(
            x: bx, y: by,
            width: StitchCameraController.boardWidth,
            height: StitchCameraController.boardHeight
        )

        let pad = StitchCameraController.shadowPad
        let union = frameScreen.union(boardScreen)
        let windowRect = NSRect(
            x: union.minX - pad,
            y: union.minY - pad,
            width: union.width + pad * 2,
            height: union.height + pad * 2 + StitchCameraController.statusPad
        )
        panel.setFrame(windowRect, display: true)
        view.needsDisplay = true
    }

    var frameInWindow: NSRect {
        frameScreen.offsetBy(dx: -panel.frame.minX, dy: -panel.frame.minY)
    }

    var boardInWindow: NSRect {
        boardScreen.offsetBy(dx: -panel.frame.minX, dy: -panel.frame.minY)
    }

    var statusInWindow: NSRect {
        NSRect(
            x: frameInWindow.minX,
            y: panel.frame.height - StitchCameraController.statusPad + 2,
            width: max(frameInWindow.width, 260),
            height: 22
        )
    }

    static func buttonRects(in board: NSRect) -> [NSRect] {
        let sizes: [CGFloat] = [32, 44, 32, 32, 32]
        let gap: CGFloat = 8
        let total = sizes.reduce(0, +) + gap * CGFloat(sizes.count - 1)
        var x = board.midX - total / 2
        let rowBottom = board.minY + dragBarHeight + 6 + thumbHeight + 8
        var rects: [NSRect] = []
        for size in sizes {
            rects.append(NSRect(
                x: x, y: rowBottom + (48 - size) / 2, width: size, height: size
            ))
            x += size + gap
        }
        return rects
    }

    /// 板上下的拖拽条：抓这里也能搬相机，比够那条 18px 的框边容易。
    static func dragBarRects(in board: NSRect) -> [NSRect] {
        [
            NSRect(
                x: board.minX, y: board.maxY - dragBarHeight,
                width: board.width, height: dragBarHeight
            ),
            NSRect(
                x: board.minX, y: board.minY,
                width: board.width, height: dragBarHeight
            ),
        ]
    }

    var thumbnailRectInWindow: NSRect {
        let board = boardInWindow
        return NSRect(
            x: board.minX + 10,
            y: board.minY + StitchCameraController.dragBarHeight + 6,
            width: board.width - 20,
            height: StitchCameraController.thumbHeight
        )
    }

    // MARK: 命中

    func region(at point: NSPoint) -> StitchHitRegion {
        let frame = frameInWindow

        // "中心"：整块镜头区 + 整块板都要吃事件（点镜头区某一角就是确认）
        if centerMode == .picking {
            if centerCancelRect().contains(point) { return .centerCancel }
            if centerConfirmRect().contains(point) { return .centerConfirm }
            // 框里任何地方点一下都算"已对齐"：这一步不需要再选方向了
            if frame.contains(point) { return .centerConfirm }
            return boardInWindow.contains(point) ? .boardBar : .none
        }

        // 鬼影上的小锁（在镜头区里，必须先于框命中）
        if let lock = ghostLockRect(), lock.contains(point) { return .ghostLock }

        let corners = cornerRects(frame)
        for (index, rect) in corners.enumerated() where rect.contains(point) {
            return .corner(index)
        }
        if frame.contains(point) { return .frame }
        if boardInWindow.contains(point) {
            for (index, rect) in StitchCameraController.buttonRects(in: boardInWindow).enumerated()
            where rect.contains(point) {
                return .button(index)
            }
            if centerButtonRect().contains(point) { return .centerButton }
            if thumbnailRectInWindow.contains(point) { return .thumbnail }
            // 板上的空白（含上下两条拖拽条）都用来搬相机
            return .boardBar
        }
        return .none
    }

    /// 缩略图右下角的"中心"按钮
    func centerButtonRect() -> NSRect {
        let thumb = thumbnailRectInWindow
        return NSRect(x: thumb.maxX - 34, y: thumb.minY + 2, width: 32, height: 16)
    }

    /// 0 左下 1 右下 2 右上 3 左上
    private func cornerRectsScreen() -> [NSRect] {
        let size = StitchCameraController.cornerSize
        let frame = frameScreen
        return [
            NSRect(x: frame.minX - 6, y: frame.minY - 6, width: size, height: size),
            NSRect(x: frame.maxX - size + 6, y: frame.minY - 6, width: size, height: size),
            NSRect(x: frame.maxX - size + 6, y: frame.maxY - size + 6, width: size, height: size),
            NSRect(x: frame.minX - 6, y: frame.maxY - size + 6, width: size, height: size),
        ]
    }

    private func cornerRects(_ frame: NSRect) -> [NSRect] {
        let size = StitchCameraController.cornerSize
        return [
            NSRect(x: frame.minX - 4, y: frame.minY - 4, width: size, height: size),
            NSRect(x: frame.maxX - size + 4, y: frame.minY - 4, width: size, height: size),
            NSRect(x: frame.maxX - size + 4, y: frame.maxY - size + 4, width: size, height: size),
            NSRect(x: frame.minX - 4, y: frame.maxY - size + 4, width: size, height: size),
        ]
    }

    /// 镜头区（框内侧）不接事件，让下层画布能被直接拖动；边框带、四角、控制板才吃事件。
    func isInteractive(_ point: NSPoint) -> Bool {
        // "中心"选位置时必须吃住整个镜头区，否则点不到三角区
        if centerMode == .picking {
            if boardScreen.contains(point) || frameScreen.contains(point) { return true }
            let cancel = centerCancelRect()
            return NSRect(
                x: cancel.minX + panel.frame.minX, y: cancel.minY + panel.frame.minY,
                width: cancel.width, height: cancel.height
            ).contains(point)
        }
        if boardScreen.contains(point) { return true }
        // 鬼影上的小锁在镜头区里，得让它能点
        if let lock = ghostLockRect(),
           NSRect(x: lock.minX + panel.frame.minX, y: lock.minY + panel.frame.minY,
                  width: lock.width, height: lock.height).contains(point) { return true }
        guard frameScreen.contains(point) else { return false }
        // 按住 ⌥：整块镜头区都用来搬相机（边框太细不好抓时的第二条通道）
        if NSEvent.modifierFlags.contains(.option) { return true }
        for rect in cornerRectsScreen() where rect.contains(point) { return true }
        return !frameScreen.insetBy(dx: StitchCameraController.borderBand, dy: StitchCameraController.borderBand)
            .contains(point)
    }

    // MARK: 拖动 / 缩放

    func beginDrag(at point: NSPoint, region: StitchHitRegion) {
        dragStartMouse = point
        dragStartFrame = frameScreen
        switch region {
        case .frame, .boardBar: dragMode = .move
        case .corner(let index): dragMode = .resize(index)
        default: dragMode = .none
        }
        // 一旦开始搬相机，上一张测出来的位移就不作数了，鬼影要回到用实时位移；
        // 但用户钉住的鬼影是故意不动的，别给他清掉
        measuredRelative = nil
        if !ghostPinned { ghostLock = nil }
    }

    func continueDrag(to point: NSPoint) {
        let dx = point.x - dragStartMouse.x
        let dy = point.y - dragStartMouse.y
        let bounds = target.appKitBounds
        let minSize = StitchCameraController.minFrameSize

        switch dragMode {
        case .none:
            return
        case .move:
            var next = dragStartFrame.offsetBy(dx: dx, dy: dy)
            next.origin.x = min(max(next.minX, bounds.minX), bounds.maxX - next.width)
            next.origin.y = min(max(next.minY, bounds.minY), bounds.maxY - next.height)
            frameScreen = next
        case .resize(let index):
            var rect = dragStartFrame
            switch index {
            case 0: // 左下
                let newMinX = min(max(rect.minX + dx, bounds.minX), rect.maxX - minSize.width)
                let newMinY = min(max(rect.minY + dy, bounds.minY), rect.maxY - minSize.height)
                rect = NSRect(x: newMinX, y: newMinY, width: rect.maxX - newMinX, height: rect.maxY - newMinY)
            case 1: // 右下
                let newMaxX = min(max(rect.maxX + dx, rect.minX + minSize.width), bounds.maxX)
                let newMinY = min(max(rect.minY + dy, bounds.minY), rect.maxY - minSize.height)
                rect = NSRect(x: rect.minX, y: newMinY, width: newMaxX - rect.minX, height: rect.maxY - newMinY)
            case 2: // 右上
                let newMaxX = min(max(rect.maxX + dx, rect.minX + minSize.width), bounds.maxX)
                let newMaxY = min(max(rect.maxY + dy, rect.minY + minSize.height), bounds.maxY)
                rect = NSRect(x: rect.minX, y: rect.minY, width: newMaxX - rect.minX, height: newMaxY - rect.minY)
            default: // 左上
                let newMinX = min(max(rect.minX + dx, bounds.minX), rect.maxX - minSize.width)
                let newMaxY = min(max(rect.maxY + dy, rect.minY + minSize.height), bounds.maxY)
                rect = NSRect(x: newMinX, y: rect.minY, width: rect.maxX - newMinX, height: newMaxY - rect.minY)
            }
            frameScreen = rect
        }
        relayout()
    }

    func endDrag() {
        dragMode = .none
    }

    /// 仅供自检/冒烟：程序直接把框挪到指定位置（不模拟鼠标事件）。
    func debugSetFrame(_ rect: NSRect) {
        frameScreen = StitchCameraController.clamp(rect, to: target.appKitBounds)
        relayout()
    }

    // MARK: 按钮

    func setHovered(_ button: Int?) {
        guard hoveredButton != button else { return }
        hoveredButton = button
        view.needsDisplay = true
    }

    func pressButton(_ index: Int) {
        pressedButton = index
        view.needsDisplay = true
    }

    func releaseButton(_ index: Int) {
        pressedButton = nil
        view.needsDisplay = true
        switch index {
        case 0: undo()
        case 1: shutter()
        case 2: newSegment()
        case 3: complete()
        case 4: cancel()
        default: break
        }
    }

    func undo() {
        guard session.undo() else { return }
        resetShotBaseline()
        refreshStatus()
        view.needsDisplay = true
    }

    func newSegment() {
        guard !session.current.isEmpty else { return }
        session.startNewSegment()
        resetShotBaseline()
        refreshStatus()
        view.needsDisplay = true
    }

    // MARK: 鬼影锁 / 中心 / 提示

    /// 鬼影上那个小锁：钉住后鬼影不再随移动改方向，直到下次快门成功
    func toggleGhostLock() {
        guard ghost != nil else { return }
        ghostPinned.toggle()
        if ghostPinned {
            pinnedRelative = stableGhostRelative() ?? CGPoint(x: 200, y: 0)
        } else {
            pinnedRelative = nil
            ghostLock = nil
        }
        refreshStatus()
        view.needsDisplay = true
    }

    /// "中心"：从缩略图上指定一块内容当鬼影（内容不在画面边上时用）
    func beginCenterPick() {
        guard session.current.last != nil else {
            showHint("先拍一张，才能指定中心内容")
            return
        }
        if centerMode != .off {
            cancelCenterPick()
            return
        }
        // 小框的宽高比必须跟"一屏"（相机框）一致：这块内容要按比例铺满相机框。
        guard let m = thumbMetrics(),
              let last = session.current.last,
              let screenThumb = thumbRect(fromComposed: CGRect(
                x: last.offset.x, y: last.offset.y,
                width: CGFloat(last.image.width), height: CGFloat(last.image.height)
              )) else {
            showHint("先拍一张，才能指定中心内容")
            return
        }
        // 整段合成图缓存一份（灰度）：拖框预览直接裁，够快也不卡
        pickCanvas = session.current.compose().flatMap { StitchCameraController.grayscale($0) }
        guard pickCanvas != nil else {
            showHint("这一段的图还合不出来，稍等一下再试")
            return
        }
        pickedGhost = nil
        // 小框默认就按"一屏"给：框多大 = 一屏多大，框里看到的就是相机框里 1:1 的画面。
        // 整张画布上都能挪（不限于上一张），默认放在画布中间
        let imageRect = m.imageRect
        var w = min(screenThumb.width, imageRect.width)
        var h = min(screenThumb.height, imageRect.height)
        if min(w, h) < 24 {
            let k = 24 / max(min(w, h), 1)
            w = min(w * k, imageRect.width)
            h = min(h * k, imageRect.height)
        }
        w = min(w, imageRect.width)
        h = min(h, imageRect.height)
        // 默认摆中间，但画布四角可能是空档（斜着搬出来的包围盒有两角没内容）：
        // 中间不行就往几个方向挪，挑覆盖率最高的一处，省得用户一进来看见斜线条。
        var bestRect = NSRect(x: imageRect.midX - w / 2, y: imageRect.midY - h / 2, width: w, height: h)
        var bestCover = -1.0
        // 上一张自己那块的覆盖率是 100%（它就是实拍的一屏），默认先占这个位：
        // 从这儿裁出来的鬼影绝对干净，不会带空档。
        if let screenRect = thumbRect(fromComposed: CGRect(
            x: last.offset.x, y: last.offset.y,
            width: CGFloat(last.image.width), height: CGFloat(last.image.height)
        )) {
            let snapped = NSRect(
                x: min(max(screenRect.minX, imageRect.minX), imageRect.maxX - w),
                y: min(max(screenRect.minY, imageRect.minY), imageRect.maxY - h),
                width: min(w, screenRect.width), height: min(h, screenRect.height)
            )
            if let composed = composedRect(fromThumbRect: snapped) {
                let cover = session.current.coverage(of: composed)
                if cover > bestCover {
                    bestCover = cover
                    bestRect = snapped
                }
            }
        }
        for shift in [(0.0, 0.0), (-0.3, 0.0), (0.3, 0.0), (0.0, -0.3), (0.0, 0.3),
                      (-0.3, -0.3), (0.3, -0.3), (-0.3, 0.3), (0.3, 0.3)] {
            var x = imageRect.midX - w / 2 + CGFloat(shift.0) * w
            var y = imageRect.midY - h / 2 + CGFloat(shift.1) * h
            x = min(max(x, imageRect.minX), imageRect.maxX - w)
            y = min(max(y, imageRect.minY), imageRect.maxY - h)
            let candidate = NSRect(x: x, y: y, width: w, height: h)
            guard let composed = composedRect(fromThumbRect: candidate) else { continue }
            let cover = session.current.coverage(of: composed)
            if cover > bestCover {
                bestCover = cover
                bestRect = candidate
            }
        }
        centerPickRect = bestRect
        centerHoverSide = nil
        centerMode = .picking
        statusTitle = "指定中心内容"
        statusDetail = "先挪小框选一块内容，再把页面拖到鬼影重合，点「已对齐」"
        view.needsDisplay = true
    }

    /// 在相机框里点了某个三角区：这块内容 + 这个方向一次定下来，直接回到正常鬼影
    func lockCenterSide(_ side: Int) {
        guard centerMode == .picking else { return }
        guard let rect = currentPickComposedRect(),
              let image = cropFromCanvas(rect) else {
            showHint("这块内容不在这张画布上，换个位置")
            return
        }
        // 画布四角常常是空的（斜着搬两块，并集的包围盒有两个角没有任何帧覆盖）。
        // 从那种地方裁出来的鬼影会带一条白边——用户会以为那是内容，照着对反而越对越偏。
        // 配准只能拿"上一张"当基准：这块内容如果和上一张没有重叠，
        // 再怎么对准也对不上（两张图里根本没有共同画面）。所以锁定前就卡住。
        // 重叠要算"和任意一块"，不是只算上一张：跨块搬的时候新的一屏可能压到更早的块，
        // 配准能认出来。所以看所有块里最好的那个重叠比例。
        let bestOverlap: Double = session.current.frames.reduce(0.0) { best, frame in
            let frameRect = CGRect(
                x: frame.offset.x, y: frame.offset.y,
                width: CGFloat(frame.image.width), height: CGFloat(frame.image.height)
            )
            let share = rect.intersection(frameRect)
            let ratio = share.isNull ? 0 : (share.width * share.height) / max(rect.width * rect.height, 1)
            return max(best, Double(ratio))
        }
        do {
            let ratio = bestOverlap
            if ratio < 0.45 {
                showHint(String(
                    format: "这块只有 %.0f%% 和上一张重叠，配准对不上 · 选离上一张更近的内容",
                    ratio * 100
                ))
                view.needsDisplay = true
                return
            }
        }
        let covered = session.current.coverage(of: rect)
        if covered < 0.85 {
            showHint(String(
                format: "这块有 %.0f%% 是没拼到的空档（斜线条）· 把小框挪开一点再确认",
                (1 - covered) * 100
            ))
            view.needsDisplay = true
            return
        }
        pickedGhost = image
        if ProcessInfo.processInfo.environment["DA_STITCH_DEBUG"] != nil {
            StitchSelfTest.dump(image, to: StitchDiag.path("pick-ghost.png"))
            NSLog("stitch-debug: 锁定中心 画布=%dx%d 选区=(%.0f,%.0f,%.0fx%.0f) 裁到=%dx%d",
                  pickCanvas?.width ?? 0, pickCanvas?.height ?? 0,
                  rect.minX, rect.minY, rect.width, rect.height, image.width, image.height)
        }
        ghostSource = .composed(rect)
        // 点右边 = 那块内容在右边、相机要往右走 → 鬼影画在**左边**（内容整体左移后才重合）
        pinnedRelative = StitchCameraController.sideRelative(
            StitchCameraController.oppositeSide(side)
        )
        ghostPinned = true
        ghostLock = nil
        centerMode = .off
        centerHoverSide = nil
        pickCanvas = nil
        view.needsDisplay = true
        showHint("鬼影已钉住这块内容 · 对齐后按快门")
    }

    /// 用户把鬼影和真实内容对上了：这一块就按小框选的位置落下，不需要再跑配准。
    /// 之后鬼影回到"上一张"的正常流程，位置都是实拍出来的真实位置。
    func confirmCenterAlign() {
        guard centerMode == .picking else { return }
        guard let rect = currentPickComposedRect() else {
            showHint("这块内容算不出位置 · 换个地方再试")
            return
        }
        // 空档不再拦：小框里那部分本来就没有内容，鬼影上也是透明的，
        // 用有内容的地方对上就行，落块后这块自然被新画面填满。
        let covered = session.current.coverage(of: rect)
        if covered < 0.15 {
            showHint("这块几乎全是空档 · 挪一下小框，选有内容的区域")
            return
        }
        guard let full = StitchWindowCapture.window(target.id),
              let cropped = StitchWindowCapture.crop(
                full, windowBounds: target.bounds, screenRect: frameScreen
              ) else {
            showHint("抓帧失败 · 请确认屏幕录制权限")
            return
        }
        let scale = CGFloat(full.width) / max(target.bounds.width, 1)
        captureScale = scale

        // 用户说"对上了"不算数，还得验：只取"实心"那块做样本（斜纹空档不参与），
        // 和当前画面同一位置比，位移应当接近 0。差得远就拦住并说清往哪挪。
        var snap = CGPoint.zero
        var verified = false
        if let sample = session.current.coveredSubrect(of: rect),
           let picked = cropFromCanvas(sample),
           let currentSample = cropped.cropping(to: CGRect(
               x: sample.minX - rect.minX, y: sample.minY - rect.minY,
               width: sample.width, height: sample.height
           )) {
            let check = verifyCenterAlign(picked: picked, current: currentSample)
            guard check.ok else {
                showHint(check.message ?? "这块内容对不上 · 挪一点再按")
                view.needsDisplay = true
                return
            }
            snap = CGPoint(x: check.dx, y: check.dy)
            verified = true
        }

        // 位置由用户的对齐给出：这块鬼影就来自画布的这个位置，所以当前这一屏
        // 的真实位置就是它（再减掉验证出来的那一点偏差，等于吸附校准）。
        let landed = CGPoint(x: rect.origin.x - snap.x, y: rect.origin.y - snap.y)
        session.current.append(StitchFrame(image: cropped, offset: landed, frameRect: frameScreen))
        lastShotFrame = frameScreen
        contentDragTotal = .zero
        contentDragStart = nil
        measuredRelative = nil
        lastMatch = nil
        ghostSource = .edge
        ghostPinned = false
        ghostLock = nil
        pickedGhost = nil
        pickCanvas = nil
        // 关键：鬼影图必须换成这一张。位置换了、图没换，鬼影就还是上一张的内容，
        // 对上去的位置全是错的。
        ghost = StitchCameraController.grayscale(cropped)
        lastGhostDest = nil
        centerMode = .off
        centerHoverSide = nil
        if covered < 0.999 {
            showHint(String(
                format: "已对齐 · 这块有 %.0f%% 是空档，已用有内容的部分对位",
                (1 - covered) * 100
            ))
        } else if verified && hypot(snap.x, snap.y) >= 2 {
            showHint(String(format: "已对齐 · 吸附校准了 %.0f px", hypot(snap.x, snap.y)))
        } else {
            showHint("已对齐 · 这一块按你选的位置落下")
        }
        refreshStatus()
        view.needsDisplay = true
    }

    func cancelCenterPick() {
        centerMode = .off
        centerHoverSide = nil
        ghostSource = .edge
        pinnedRelative = nil
        ghostPinned = false
        pickedGhost = nil
        pickCanvas = nil
        refreshStatus()
        view.needsDisplay = true
    }

    /// 从缓存的分段合成图上裁一块（合成坐标 → 图像像素，左上原点）
    private func cropFromCanvas(_ composedRect: CGRect) -> CGImage? {
        guard let canvas = pickCanvas else { return nil }
        let bounds = session.current.contentBounds
        let r = CGRect(
            x: composedRect.minX - bounds.minX, y: composedRect.minY - bounds.minY,
            width: composedRect.width, height: composedRect.height
        ).integral
        let limit = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height)
        let clipped = r.intersection(limit)
        guard clipped.width >= 4, clipped.height >= 4 else { return nil }
        return canvas.cropping(to: clipped)
    }

    /// 缩略图里"图片实际画出来的矩形" + 缩放比（像素 → 点）+ 段内容包围盒。
    /// 缩略图是按 contentBounds 等比居中画进去的，所有坐标换算都以它为准。
    private func thumbMetrics() -> (imageRect: NSRect, k: CGFloat, bounds: CGRect)? {
        let thumb = thumbnailRectInWindow
        let bounds = session.current.contentBounds
        guard thumb.width > 4, thumb.height > 4, bounds.width > 1, bounds.height > 1 else {
            return nil
        }
        let size = composedSize(by: bounds.size, in: thumb)
        guard size.width > 4, size.height > 4 else { return nil }
        return (
            NSRect(
                x: thumb.midX - size.width / 2, y: thumb.midY - size.height / 2,
                width: size.width, height: size.height
            ),
            size.width / bounds.width,
            bounds
        )
    }

    /// 缩略图坐标 → 段内合成图坐标（左上原点，像素）。
    /// 注意这里给的是**绝对**合成坐标（和 frame.offset 同一套），
    /// 不是相对 contentBounds 左上角的坐标：regionSource 要拿它直接减 offset，
    /// 之前少加了 bounds.origin，一旦画布往左上长出去就会整体错位。
    private func composedRect(fromThumbRect rect: NSRect) -> CGRect? {
        guard let m = thumbMetrics(), m.k > 0 else { return nil }
        let clamped = rect.intersection(m.imageRect)
        guard clamped.width >= 8, clamped.height >= 8 else { return nil }
        return CGRect(
            x: m.bounds.minX + (clamped.minX - m.imageRect.minX) / m.k,
            y: m.bounds.minY + (m.imageRect.maxY - clamped.maxY) / m.k,
            width: clamped.width / m.k,
            height: clamped.height / m.k
        )
    }

    /// 反过来：段内合成坐标（绝对） → 缩略图坐标
    private func thumbRect(fromComposed rect: CGRect) -> NSRect? {
        guard let m = thumbMetrics(), m.k > 0 else { return nil }
        return NSRect(
            x: m.imageRect.minX + (rect.minX - m.bounds.minX) * m.k,
            y: m.imageRect.maxY - (rect.maxY - m.bounds.minY) * m.k,
            width: rect.width * m.k, height: rect.height * m.k
        )
    }

    /// 上一张在缩略图里占的矩形：小框只能在这一块里挪（鬼影的内容就来自这一张）
    private func lastFrameThumbRect() -> NSRect? {
        guard let last = session.current.last else { return nil }
        return thumbRect(fromComposed: CGRect(
            x: last.offset.x, y: last.offset.y,
            width: CGFloat(last.image.width), height: CGFloat(last.image.height)
        ))
    }

    private func composedSize(by size: CGSize, in thumb: NSRect) -> NSSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(1, min(thumb.width / size.width, thumb.height / size.height))
        return NSSize(width: size.width * scale, height: size.height * scale)
    }


    func setCenterHover(_ side: Int?) {
        guard centerHoverSide != side else { return }
        centerHoverSide = side
        view.needsDisplay = true
    }

    // MARK: 缩略图上的选择框拖动

    func beginCenterDrag(at point: NSPoint) {
        centerDragStart = point
        centerDragRect = centerPickRect
    }

    func continueCenterDrag(to point: NSPoint) {
        guard let start = centerDragStart else { return }
        var rect = centerDragRect.offsetBy(dx: point.x - start.x, dy: point.y - start.y)
        // 整张画布上都能挪：上半部分是别的帧的内容，一样能当鬼影
        let area = thumbMetrics()?.imageRect ?? thumbnailRectInWindow
        let maxX = max(area.minX, area.maxX - rect.width)
        let maxY = max(area.minY, area.maxY - rect.height)
        rect.origin.x = min(max(rect.minX, area.minX), maxX)
        rect.origin.y = min(max(rect.minY, area.minY), maxY)
        centerPickRect = rect
        view.needsDisplay = true
    }

    func endCenterDrag() {
        centerDragStart = nil
    }

    /// 临时提示（页面不能缩放之类），几秒后回到正常状态文案
    func showHint(_ text: String) {
        hintText = text
        hintUntil = Date().addingTimeInterval(3)
        statusTitle = "提示"
        statusDetail = text
        view.needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.05) { [weak self] in
            guard let self, let until = self.hintUntil, Date() >= until else { return }
            self.hintText = nil
            self.hintUntil = nil
            self.refreshStatus()
        }
    }

    /// 撤销/切段后重新建立"上一张"的基准。
    /// 段里还有块：拿剩下最后一块当鬼影基准（否则撤销完就再也对不上了）；
    /// 段空了：没有可参照的内容，把鬼影清掉。
    private func resetShotBaseline() {
        lastMatch = nil
        contentDragTotal = .zero
        contentDragStart = nil
        measuredRelative = nil
        ghostLock = nil
        ghostPinned = false
        pinnedRelative = nil
        centerMode = .off
        centerHoverSide = nil
        pickedGhost = nil
        pickCanvas = nil
        lastGhostDest = nil
        liveCheck = nil
        liveMisses = 0
        if let last = session.current.last {
            ghost = StitchCameraController.grayscale(last.image)
            lastShotFrame = last.frameRect == .zero ? frameScreen : last.frameRect
        } else {
            ghost = nil
            lastShotFrame = frameScreen
        }
    }

    struct GhostLayout {
        let image: CGImage
        let source: NSRect   // NSImage 坐标（原点左下）
        let dest: NSRect     // 窗口坐标
    }

    /// 鬼影：默认取上一张对应侧 1/4，贴在相机的反侧；"中心"选过就贴那一块。
    func ghostLayout() -> GhostLayout? {
        guard let ghost, lastShotFrame != nil else { return nil }
        guard let rel = stableGhostRelative() else { return nil }
        switch ghostSource {
        case .edge:
            guard let sides = StitchCameraController.ghostSides(
                relative: rel,
                imageSize: CGSize(width: ghost.width, height: ghost.height),
                frame: frameInWindow
            ) else { return nil }
            lastGhostDest = sides.dest
            return GhostLayout(image: ghost, source: sides.source, dest: sides.dest)
        case .composed(let rect):
            // "中心"锁定的那块是自己裁的图，直接按锁定方向贴回去
            if let picked = pickedGhost, let pinned = pinnedRelative {
                let side = StitchCameraController.side(fromRelative: pinned)
                if let layout = StitchCameraController.sideGhostLayout(
                    image: picked, side: side, frame: frameInWindow,
                    screenPx: screenPixelSize()
                ) {
                    lastGhostDest = layout.dest
                    return layout
                }
            }
            guard let sides = StitchCameraController.regionSides(
                composedRect: rect,
                relative: rel,
                lastFrame: session.current.last,
                frame: frameInWindow,
                imageSize: CGSize(width: ghost.width, height: ghost.height)
            ) else {
                // 选的那块已经不在上一张里了：退回边缘鬼影，不要让鬼影凭空消失
                guard let sides = StitchCameraController.ghostSides(
                    relative: rel,
                    imageSize: CGSize(width: ghost.width, height: ghost.height),
                    frame: frameInWindow
                ) else { return nil }
                lastGhostDest = sides.dest
                return GhostLayout(image: ghost, source: sides.source, dest: sides.dest)
            }
            lastGhostDest = sides.dest
            return GhostLayout(image: ghost, source: sides.source, dest: sides.dest)
        }
    }

    /// 定位调整：框内两条对角线把画面切成四块，返回点落在哪一块
    /// （0 左 1 右 2 上 3 下）
    static func quadrant(of point: NSPoint, in rect: NSRect) -> Int? {
        guard rect.contains(point), rect.width > 2, rect.height > 2 else { return nil }
        let u = (point.x - rect.minX) / rect.width
        let v = (point.y - rect.minY) / rect.height
        if v >= u && v >= 1 - u { return 2 }
        if v <= u && v <= 1 - u { return 3 }
        return u <= 0.5 ? 0 : 1
    }

    /// 四块里的一块（对角线切出来的三角形）
    static func quadrantPath(side: Int, in rect: NSRect) -> NSBezierPath {
        let a = NSPoint(x: rect.minX, y: rect.minY)
        let b = NSPoint(x: rect.maxX, y: rect.minY)
        let c = NSPoint(x: rect.maxX, y: rect.maxY)
        let d = NSPoint(x: rect.minX, y: rect.maxY)
        let path = NSBezierPath()
        switch side {
        case 0: path.move(to: a); path.line(to: d); path.line(to: NSPoint(x: rect.midX, y: rect.midY))
        case 1: path.move(to: b); path.line(to: c); path.line(to: NSPoint(x: rect.midX, y: rect.midY))
        case 2: path.move(to: c); path.line(to: d); path.line(to: NSPoint(x: rect.midX, y: rect.midY))
        default: path.move(to: a); path.line(to: b); path.line(to: NSPoint(x: rect.midX, y: rect.midY))
        }
        path.close()
        return path
    }

    /// 方向 → 相对量（0 左 1 右 2 上 3 下）
    static func side(fromRelative rel: CGPoint) -> Int {
        if abs(rel.x) >= abs(rel.y) { return rel.x > 0 ? 0 : 1 }
        return rel.y < 0 ? 2 : 3
    }

    static func sideRelative(_ side: Int) -> CGPoint {
        switch side {
        case 0: return CGPoint(x: 200, y: 0)
        case 1: return CGPoint(x: -200, y: 0)
        case 2: return CGPoint(x: 0, y: -200)
        default: return CGPoint(x: 0, y: 200)
        }
    }

    /// 把"段内合成图里的某块"换算到最后一张帧图（NSImage 坐标，原点左下）
    static func regionSource(
        composedRect: CGRect, lastFrame: StitchFrame?, imageSize: CGSize
    ) -> NSRect? {
        guard let lastFrame, imageSize.height > 0 else { return nil }
        let local = CGRect(
            x: composedRect.minX - lastFrame.offset.x,
            y: composedRect.minY - lastFrame.offset.y,
            width: composedRect.width, height: composedRect.height
        )
        let bounds = CGRect(
            x: 0, y: 0,
            width: CGFloat(lastFrame.image.width), height: CGFloat(lastFrame.image.height)
        )
        let clipped = local.intersection(bounds)
        guard clipped.width >= 8, clipped.height >= 8 else { return nil }
        return NSRect(
            x: clipped.minX, y: imageSize.height - clipped.maxY,
            width: clipped.width, height: clipped.height
        )
    }

    /// 一屏的像素尺寸（用上一张帧图当基准；没有就用相机框 × 缩放比）
    private func screenPixelSize() -> CGSize {
        if let last = session.current.last {
            return CGSize(width: CGFloat(last.image.width), height: CGFloat(last.image.height))
        }
        let scale = captureScale > 0 ? captureScale : 2
        return CGSize(width: frameScreen.width * scale, height: frameScreen.height * scale)
    }

    /// 定位调整的预览：小框里那块内容按比例铺满整个相机框。
    /// 直接从缓存的合成画布上裁，所以画布任何位置（含上半部分）都取得出来。
    func centerPreviewLayout(composedRect: CGRect) -> GhostLayout? {
        // 斜纹（空档）不进鬼影：那些地方本来就"没有内容"，放进来只会让人照着错的条纹去对
        guard let image = session.current.contentOnlyCrop(of: composedRect)
            ?? cropFromCanvas(composedRect) else { return nil }
        return GhostLayout(
            image: image,
            source: NSRect(x: 0, y: 0, width: image.width, height: image.height),
            dest: frameInWindow
        )
    }

    /// 指到某个三角区时的预览：内容按原比例贴在框的那一侧（画的时候再裁成三角形）
    func centerSideLayout(_ side: Int) -> GhostLayout? {
        guard let rect = currentPickComposedRect(), let image = cropFromCanvas(rect) else {
            return nil
        }
        return StitchCameraController.sideGhostLayout(
            image: image, side: side, frame: frameInWindow,
            screenPx: screenPixelSize()
        )
    }

    /// 把一张图按屏幕像素比例贴到某个三角区那一侧（纯算术，可单测）
    static func sideGhostLayout(
        image: CGImage, side: Int, frame: NSRect, screenPx: CGSize, ghostFraction: CGFloat = 0.5
    ) -> GhostLayout? {
        guard frame.width > 4, screenPx.width > 1 else { return nil }
        let k = frame.width / screenPx.width
        let size = NSSize(width: CGFloat(image.width) * k, height: CGFloat(image.height) * k)
        // 鬼影贴在"下一步该走到的地方"：整块按半步（框的一半）错开。
        // 之前是只露框边一条 25%，那等于暗示"搬一屏"，一搬就过半屏、重叠不够，
        // 空白页上配准直接没戏——鬼影摆多远，决定用户会走多远。
        let stepX = frame.width * ghostFraction
        let stepY = frame.height * ghostFraction
        var dest: NSRect
        switch side {
        case 0:
            dest = NSRect(x: frame.minX - stepX, y: frame.midY - size.height / 2, width: size.width, height: size.height)
        case 1:
            dest = NSRect(x: frame.minX + stepX, y: frame.midY - size.height / 2, width: size.width, height: size.height)
        case 2:
            dest = NSRect(x: frame.midX - size.width / 2, y: frame.minY + stepY, width: size.width, height: size.height)
        default:
            dest = NSRect(x: frame.midX - size.width / 2, y: frame.minY - stepY, width: size.width, height: size.height)
        }
        // 至少留一条能看见、能用的重叠边：鬼影图和框一样大时，按 0.5 屏错开会让它
        // 正好贴在框外（可见宽度 0），鬼影就整个消失了，用户什么参照都看不到。
        let keepW = min(size.width, max(24, frame.width * 0.18))
        let keepH = min(size.height, max(24, frame.height * 0.18))
        switch side {
        case 0:
            dest.origin.x = max(dest.origin.x, frame.minX + keepW - size.width)
        case 1:
            dest.origin.x = min(dest.origin.x, frame.maxX - keepW)
        case 2:
            dest.origin.y = min(dest.origin.y, frame.maxY - keepH)
        default:
            dest.origin.y = max(dest.origin.y, frame.minY + keepH - size.height)
        }
        let visible = dest.intersection(frame)
        guard visible.width >= 4, visible.height >= 4 else { return nil }
        return GhostLayout(
            image: image, source: NSRect(x: 0, y: 0, width: image.width, height: image.height),
            dest: dest
        )
    }

    /// 三角区 → 鬼影画到哪一侧（内容在那边进来，鬼影画在反侧才和真实画面对得上）
    static func oppositeSide(_ side: Int) -> Int {
        switch side {
        case 0: return 1
        case 1: return 0
        case 2: return 3
        default: return 2
        }
    }

    /// 定位调整里那块内容（段内合成坐标），每帧现算，拖框时预览跟着变
    func currentPickComposedRect() -> CGRect? {
        composedRect(fromThumbRect: centerPickRect)
    }

    /// "已对齐"按钮：摆在相机框正中，对上了一眼就能按到
    func centerConfirmRect() -> NSRect {
        let frame = frameInWindow
        let width: CGFloat = 148
        let height: CGFloat = 32
        return NSRect(
            x: frame.midX - width / 2, y: frame.midY - height / 2,
            width: width, height: height
        )
    }

    /// 取消定位调整按钮
    func centerCancelRect() -> NSRect {
        let frame = frameInWindow
        let width: CGFloat = 116
        return NSRect(
            x: frame.midX - width / 2, y: frame.minY + 10, width: width, height: 24
        )
    }

    /// 鬼影方向带滞回。对准的时候手总要来回微调，如果直接按位移符号选边，
    /// 往回拖一点鬼影就从左边翻到右边，看起来像"位置来回变"；
    /// 轴向（横/竖）也会在斜拖时来回跳。所以一次拖动里先定下轴向和方向，
    /// 只有反向拖过死区才换边。
    func stableGhostRelative() -> CGPoint? {
        // 钉住的鬼影不跟移动变：方向、位置都冻住，直到下次快门成功
        if let pinned = pinnedRelative { return pinned }
        let raw = measuredRelative ?? pendingRelative()
        let shortSide = min(frameScreen.width, frameScreen.height)
        let deadZone = max(12, shortSide * 0.06)
        guard let lock = StitchCameraController.ghostLock(after: ghostLock, raw: raw, deadZone: deadZone)
        else { return nil }
        ghostLock = lock
        let value = lock.axis == 0 ? raw.x : raw.y
        // 另一轴归零，量级给个下限：鬼影只负责"告诉你该往哪边补"，
        // 不该随着位移趋零忽隐忽现
        let magnitude = max(abs(value), 6)
        return lock.axis == 0
            ? CGPoint(x: lock.sign * magnitude, y: 0)
            : CGPoint(x: 0, y: lock.sign * magnitude)
    }

    /// 鬼影方向锁：一次拖动内保持同一个轴向和方向。
    /// - 轴向只有在"另一轴明显更大"（`> 当前 × 1.6 + 12`）时才换：
    ///   竖向拖动时手难免带横向分量，只比大小会让鬼影在上下/左右之间来回切。
    /// - 方向只在"反向超过死区"时才翻：微调时不会左右跳。
    static func ghostLock(
        after lock: (axis: Int, sign: CGFloat)?, raw: CGPoint, deadZone: CGFloat
    ) -> (axis: Int, sign: CGFloat)? {
        guard abs(raw.x) > 2 || abs(raw.y) > 2 else { return lock }
        var current = lock ?? (abs(raw.x) >= abs(raw.y)
            ? (axis: 0, sign: raw.x >= 0 ? 1 : -1)
            : (axis: 1, sign: raw.y >= 0 ? 1 : -1))

        let magnitudeX = abs(raw.x), magnitudeY = abs(raw.y)
        let mine = current.axis == 0 ? magnitudeX : magnitudeY
        let other = current.axis == 0 ? magnitudeY : magnitudeX
        if other > mine * 1.6 + 12 {
            let newAxis = current.axis == 0 ? 1 : 0
            let newValue = newAxis == 0 ? raw.x : raw.y
            current = (newAxis, newValue >= 0 ? 1 : -1)
        }

        let value = current.axis == 0 ? raw.x : raw.y
        if value * current.sign < -deadZone {
            current.sign = -current.sign
        }
        return current
    }

    /// 纯几何：按相对位移算出该取哪一侧、该贴到哪一侧。
    /// source 是 NSImage 坐标（原点左下），dest 是视图坐标。
    /// 取 1/4 而不是 1/3：鬼影是要"对上去"的参考，盖太多会看不清下面的实时画面。
    static let ghostFraction: CGFloat = 0.25

    static func ghostSides(
        relative rel: CGPoint, imageSize: CGSize, frame: NSRect
    ) -> (source: NSRect, dest: NSRect)? {
        guard abs(rel.x) > 2 || abs(rel.y) > 2 else { return nil }
        let w = imageSize.width, h = imageSize.height
        guard w > 0, h > 0 else { return nil }
        let f = ghostFraction

        if abs(rel.x) >= abs(rel.y) {
            // 相机右移 → 旧内容留在左侧 → 取上一张的右 1/4 画在左侧
            if rel.x > 0 {
                return (
                    NSRect(x: w * (1 - f), y: 0, width: w * f, height: h),
                    NSRect(x: frame.minX, y: frame.minY, width: frame.width * f, height: frame.height)
                )
            }
            return (
                NSRect(x: 0, y: 0, width: w * f, height: h),
                NSRect(x: frame.maxX - frame.width * f, y: frame.minY, width: frame.width * f, height: frame.height)
            )
        }
        // 相机上移 → 旧内容留在下方 → 取上一张的上 1/4 画在底部
        if rel.y > 0 {
            return (
                NSRect(x: 0, y: h * (1 - f), width: w, height: h * f),
                NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height * f)
            )
        }
        return (
            NSRect(x: 0, y: 0, width: w, height: h * f),
            NSRect(x: frame.minX, y: frame.maxY - frame.height * f, width: frame.width, height: frame.height * f)
        )
    }

    /// 用户在缩略图上指定了一块：把它从"段内合成图坐标"换算到最后一张帧图，
    /// 再按选定的方向贴到相机框的对应边。
    static func regionSides(
        composedRect: CGRect, relative rel: CGPoint, lastFrame: StitchFrame?,
        frame: NSRect, imageSize: CGSize
    ) -> (source: NSRect, dest: NSRect)? {
        guard let source = regionSource(
            composedRect: composedRect, lastFrame: lastFrame, imageSize: imageSize
        ) else { return nil }
        let w = imageSize.width, h = imageSize.height
        guard w > 0, h > 0, frame.width > 1 else { return nil }

        let sx = frame.width / w, sy = frame.height / h
        let size = NSSize(width: source.width * sx, height: source.height * sy)

        var dest: NSRect
        if abs(rel.x) >= abs(rel.y) {
            dest = NSRect(
                x: rel.x > 0 ? frame.minX : frame.maxX - size.width,
                y: frame.midY - size.height / 2,
                width: size.width, height: size.height
            )
        } else {
            dest = NSRect(
                x: frame.midX - size.width / 2,
                y: rel.y > 0 ? frame.minY : frame.maxY - size.height,
                width: size.width, height: size.height
            )
        }
        dest = dest.intersection(frame)
        guard dest.width >= 4, dest.height >= 4 else { return nil }
        return (source, dest)
    }

    /// 鬼影锁定按钮：画在鬼影角上，18×18
    static let ghostLockSize: CGFloat = 18

    /// 上一帧画出来的鬼影位置。命中测试要 30Hz 调一次，
    /// 不能每次都重算布局（里面会推进方向锁的状态）。
    private var lastGhostDest: NSRect?

    func ghostLockRect() -> NSRect? {
        guard let dest = lastGhostDest else { return nil }
        let size = StitchCameraController.ghostLockSize
        // 放在鬼影靠框中心那一侧的角上，避免被框边压住
        let onLeft = dest.midX < frameInWindow.midX
        let onBottom = dest.midY < frameInWindow.midY
        let x = onLeft ? dest.maxX - size - 3 : dest.minX + 3
        let y = onBottom ? dest.maxY - size - 3 : dest.minY + 3
        return NSRect(x: x, y: y, width: size, height: size)
    }


    /// 由"鬼影贴在框里的哪一处"反推上一张 → 这一张的内容位移（设备像素，y 向下）。
    /// 用户把鬼影对上去的那一刻，鬼影里的内容（上一张的 G）就出现在当前帧的 D：
    ///   C(x) = P(x + d)，取 x = D 得 d = D − G。
    /// 只用来给吸附一个搜索中心（±24px），不是硬约束。
    func ghostSnapShift(scale: CGFloat) -> CGPoint? {
        guard let layout = ghostLayout() else { return nil }
        // "中心"挑出来的图不是上一帧的裁剪，source 也不是帧内坐标：
        // 用它在画布上的真实位置 C 和它被摆到的位置 D 反推（否则先验会偏出几百像素，
        // 落在 ±30px 的吸附窗外面，明明对上了也判失败）
        if pickedGhost != nil, case .composed(let rect) = ghostSource,
           let last = session.current.last {
            let dx = (layout.dest.minX - frameInWindow.minX) * scale
            let dy = (frameInWindow.maxY - layout.dest.maxY) * scale
            return StitchCameraController.pickedSnapShift(
                canvasRect: rect, destPx: CGPoint(x: dx, y: dy), lastOffset: last.offset
            )
        }
        return StitchCameraController.snapShift(
            dest: layout.dest, source: layout.source, frame: frameInWindow,
            imageHeight: CGFloat(layout.image.height), scale: scale
        )
    }

    /// 中心挑出来的那块（不在上一帧坐标里）：内容在画布上的位置 C，
    /// 现在出现在帧内 D（像素，左上原点）；上一帧里它在 C − lastOffset。
    /// 内容位移 d = D − (C − lastOffset)，和边缘鬼影的 D − G 是同一个式子。
    static func pickedSnapShift(canvasRect: CGRect, destPx: CGPoint, lastOffset: CGPoint) -> CGPoint {
        CGPoint(
            x: destPx.x - canvasRect.minX + lastOffset.x,
            y: destPx.y - canvasRect.minY + lastOffset.y
        )
    }

    /// 纯算术版（可单测）：d = D − G
    static func snapShift(
        dest: NSRect, source: NSRect, frame: NSRect, imageHeight: CGFloat, scale: CGFloat
    ) -> CGPoint? {
        guard frame.width > 1, dest.width > 1, imageHeight > 1 else { return nil }
        let dx = (dest.minX - frame.minX) * scale
        let dy = (frame.maxY - dest.maxY) * scale
        let gx = source.minX
        let gy = imageHeight - source.maxY
        return CGPoint(x: dx - gx, y: dy - gy)
    }

    func shutter() {
        guard Date().timeIntervalSince(lastShotAt) > 0.12 else { return }
        lastShotAt = Date()

        flashUntil = Date().addingTimeInterval(0.08)
        flashTimer?.invalidate()
        flashTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: false) { [weak self] _ in
            self?.flashUntil = nil
            self?.view.needsDisplay = true
        }
        view.needsDisplay = true

        guard let full = StitchWindowCapture.window(target.id) else {
            statusTitle = "抓帧失败"
            statusDetail = "请确认屏幕录制权限"
            view.needsDisplay = true
            return
        }
        guard let cropped = StitchWindowCapture.crop(
            full, windowBounds: target.bounds, screenRect: frameScreen
        ) else {
            statusTitle = "框超出窗口范围"
            statusDetail = "把取景框收回窗口内"
            view.needsDisplay = true
            return
        }

        let scale = CGFloat(full.width) / max(target.bounds.width, 1)
        captureScale = scale
        let relative = pendingRelative()
        // 位移只用来"指个方向"，绝不当位置先验用。
        // 对齐必须来自内容本身（鬼影就是上一张的内容，用户把它对上的那块才是真解）：
        // 鼠标位移不等于画面位移——滚轮、滚动条、惯性、页面自身的吸附都会让两者错开，
        // 一旦拿它限死搜索窗，"明明对齐了"也会被判没对上。
        // 符号：relative 是取景框在屏幕上的位移（AppKit 原点左下），
        // 配准要的是"内容在帧里的位移"（左上原点、y 向下）：x 取反、y 同号。
        // docDelta 是画布上的落块增量（y 向下的像素），两者互为相反数。
        let docDelta = CGPoint(x: relative.x * scale, y: -relative.y * scale)
        let expected = CGPoint(x: -docDelta.x, y: -docDelta.y)
        let hasDirection = hypot(relative.x, relative.y) > 1
            || hypot(contentDragTotal.x, contentDragTotal.y) > 1
        // 吸附：鬼影就摆在框里的某个位置、尺寸也已知，用户把它对上之后
        // 真实位移必然落在"鬼影位置反推出来的那个点"附近 ±30px。
        // 这比"只给方向"强得多：搜索窗小、抗干扰、失败还会自动放开重打一次。
        let snapGuess = ghostSnapShift(scale: scale)
        let prior: StitchRegister.Prior
        if let snapGuess,
           ghostPinned || (hasDirection && hypot(snapGuess.x - expected.x, snapGuess.y - expected.y) <= 120) {
            // 鬼影位置和"相机搬了多少"互相印证 → 在 ±30px 内吸附即可
            prior = .approx(snapGuess, tolerance: 30)
        } else if hasDirection {
            prior = .direction(expected)
        } else {
            prior = .none
        }

        var offset: CGPoint = .zero
        var measured: CGPoint? = nil
        let debugging = ProcessInfo.processInfo.environment["DA_STITCH_DEBUG"] != nil
        if debugging {
            StitchSelfTest.dump(cropped, to: StitchDiag.path("frame-\(session.totalFrames + 1).png"))
            if let snapGuess {
                NSLog("stitch-debug: 吸附中心=(%.0f, %.0f) 方向期望=(%.0f, %.0f) 先验=%@",
                      snapGuess.x, snapGuess.y, expected.x, expected.y,
                      prior.point == nil ? "方向" : "吸附")
            }
            NSLog("stitch-debug: 第%d张 %dx%d 方向=(%.1f, %.1f) 拖动=(%.1f, %.1f)",
                  session.totalFrames + 1, cropped.width, cropped.height,
                  expected.x, expected.y, contentDragTotal.x, contentDragTotal.y)
        }
        StitchDiag.log(String(
            format: "快门 #%d %dx%d 先验=%@ 相位移=(%.0f,%.0f) 拖内容=(%.0f,%.0f) 钉住=%@ 信息量=%@",
            session.totalFrames + 1, cropped.width, cropped.height,
            prior.point == nil ? "无" : "有", relative.x, relative.y,
            contentDragTotal.x, contentDragTotal.y,
            ghostPinned ? "是" : "否",
            StitchRegister.lowInformation(cropped) ? "低" : "高"
        ))
        if let anchor0 = session.current.last {
            var last = anchor0
            var bestMatch = StitchRegister.match(previous: last.image, current: cropped, prior: prior)
            // 先验只是"指个大概"，不能拿它判生死：窗口里没峰/分很低时放开一档重试
            // （吸附窗 ±30px 一旦算偏，明明重合了也会报"梯度相关太低"）
            if prior.point != nil, bestMatch == nil || bestMatch!.confidence < 0.35 {
                // 第一档：只给方向；还不行就全范围扫
                var retries: [StitchRegister.Prior] = []
                if hasDirection { retries.append(.direction(expected)) }
                retries.append(.none)
                for retryPrior in retries {
                    guard let retried = StitchRegister.match(
                        previous: last.image, current: cropped, prior: retryPrior
                    ) else { continue }
                    if bestMatch == nil || retried.confidence > bestMatch!.confidence {
                        NSLog("stitch-debug: 吸附窗里没匹配好，放开先验重试 → conf=%.2f", retried.confidence)
                        bestMatch = retried
                    }
                    // 只有"挺有把握"才提前收工：0.35 这种刚过线的分数，
                    // 常常是先验窗口里蹭出来的假峰，必须再让全范围扫一遍比一比。
                    if bestMatch!.confidence >= 0.55 { break }
                }
            }
            // 上一张对不上时，先别急着判失败：这一屏可能压到的是**更早的某一块**
            // （跨块搬、或者回头补一块）。配准仍然只认内容，不认滚了多远。
            if bestMatch == nil, session.current.frames.count > 1 {
                for frame in session.current.frames.dropLast().suffix(6).reversed() {
                    guard let older = StitchRegister.match(
                        previous: frame.image, current: cropped, prior: .none
                    ) else { continue }
                    guard older.confidence >= 0.45, older.overlap >= 0.20 else { continue }
                    NSLog("stitch-debug: 上一张对不上，但和更早的一块对上了 conf=%.2f", older.confidence)
                    bestMatch = older
                    last = frame
                    break
                }
            }
            if let match = bestMatch {
                if match.overlap < 0.20 {
                    statusTitle = "这一块重叠太少"
                    statusDetail = String(format: "只压到 %.0f%%，往回拖一点再拍", match.overlap * 100)
                    view.needsDisplay = true
                    return
                }
                // 有效内容太少（大面积空白 + 一层点阵/网格底纹）：
                // 这种画面上"像不像"说明不了位置对不对，空白对空白也像。
                // 该说清楚的就说清楚，不要拿一个 33% 之类的分数骗用户重拍。
                let sparse = match.evidence < 0.05
                // 两处分数一样高：点阵/网格底纹的周期解，落哪边都是猜的
                if match.ambiguous && !sparse {
                    statusTitle = "这块背景重复"
                    statusDetail = String(format: "底纹周期对得上两处（有效内容 %.0f%%）· 挪一点让内容进来再拍",
                                          match.evidence * 100)
                    view.needsDisplay = true
                    return
                }
                // 粗层峰和精修结果对不上，多半是重复纹理跳了周期：宁可不落块
                if !match.consistent && match.confidence < 0.70 && !sparse {
                    statusTitle = "这块对不准"
                    statusDetail = "落点和粗配不一致 · 挪一点再拍"
                    view.needsDisplay = true
                    return
                }
                // 分数低又有一堆别的峰：这块只有重复底纹，配准给不出位置
                if match.confidence < 0.35 && match.multiPeak && !sparse {
                    statusTitle = "这块只有底纹"
                    statusDetail = String(format: "点阵/网格对不齐（把握 %.0f%%）· 挪一点让内容进来再拍",
                                          match.confidence * 100)
                    view.needsDisplay = true
                    return
                }
                if match.confidence < 0.35 && !sparse {
                    statusTitle = "这块对不准"
                    statusDetail = String(format: "把握只有 %.0f%% · 往回拖一点再拍", match.confidence * 100)
                    view.needsDisplay = true
                    return
                }
                StitchDiag.log(String(
                    format: "  → 匹配 d=(%.0f,%.0f) conf=%.2f 重叠=%.2f 一致=%@ 来源=%@",
                    match.dx, match.dy, match.confidence, match.overlap,
                    match.consistent ? "是" : "否",
                    last.frameRect == anchor0.frameRect ? "上一张" : "更早的块"
                ))
                // match 是"内容在帧里移动了多少"，画布位置正好相反
                offset = CGPoint(x: last.offset.x - match.dx, y: last.offset.y - match.dy)
                measured = CGPoint(x: -match.dx / scale, y: match.dy / scale)
                lastMatch = match
                if debugging {
                    NSLog("stitch-debug: 配准 d=(%.1f, %.1f) conf=%.2f overlap=%.2f 一致=%@",
                          match.dx, match.dy, match.confidence, match.overlap,
                          match.consistent ? "是" : "否")
                }
            } else if StitchRegister.lowInformation(cropped) {
                StitchDiag.log("  → 信息量太低，按先验落块（没做配准）")
                // 纯色/无纹理画面，配准无从下手；这种页面本来怎么摆都一样，按先验落块
                offset = CGPoint(x: last.offset.x + docDelta.x, y: last.offset.y + docDelta.y)
                lastMatch = nil
            } else {
                // 失败时把两帧落到 /tmp，出问题能直接看是哪一步不对
                StitchDiag.log(String(
                    format: "  → 配准失败 %@ 梯度=%.2f 亮度=%.2f",
                    StitchRegister.lastFailure?.reason.rawValue ?? "-",
                    StitchRegister.lastFailure?.score ?? -1,
                    StitchRegister.lastFailure?.luma ?? -1
                ))
                let n = session.totalFrames + 1
                // 带时间戳：同一个位置可能连续失败好几次，别互相覆盖掉
                let stamp = StitchDiag.stamp()
                StitchSelfTest.dump(cropped, to: StitchDiag.path("fail-\(n)-\(stamp)-cur.png"))
                StitchSelfTest.dump(last.image, to: StitchDiag.path("fail-\(n)-\(stamp)-prev.png"))
                if let f = StitchRegister.lastFailure {
                    NSLog("stitch-fail: 第%d张 原因=%@ 梯度=%.2f 留出=%.2f 亮度=%.2f 最佳位置=(%.0f,%.0f) 方向期望=(%.0f,%.0f) 吸附=(%.0f,%.0f)",
                          n, f.reason.rawValue, f.score, f.holdout, f.luma,
                          f.d.x, f.d.y, expected.x, expected.y,
                          snapGuess?.x ?? .nan, snapGuess?.y ?? .nan)
                } else {
                    NSLog("stitch-fail: 第%d张 没有任何诊断信息", n)
                }
                // 相机几乎没搬、画面却完全对不上：多半是页面自己滚了/换了内容，
                // 不是搬得太远。这两件事的处置完全不同，不能都推给"重叠太少"。
                let moved = hypot(relative.x, relative.y)
                let dragged = hypot(contentDragTotal.x, contentDragTotal.y)
                let frameSpan = min(frameScreen.width, frameScreen.height)
                // 注意 relative 已经把"拖动内容"扣掉了，所以画面被拖出去很远时
                // relative 反而很小——单看它会误报"画面自己变了"。
                if dragged > 0.6 * frameSpan {
                    statusTitle = "这块离上一张太远"
                    statusDetail = String(
                        format: "画面被拖走 %.0f px，两块没有共同内容 · 往回拖一点再拍",
                        dragged
                    )
                    view.needsDisplay = true
                    return
                }
                // 鬼影钉着、位置也对上了，还是配不出：那就是这块画面太空
                // （白底点阵 + 一两张小卡片），不是"页面自己变了"。
                if ghostPinned {
                    statusTitle = "这块画面太空"
                    statusDetail = "鬼影对上了，但这块几乎只有点阵底纹 · 把带文字/边框的地方框进来再拍"
                    view.needsDisplay = true
                    return
                }
                let smallMove = moved < 0.40 * frameSpan
                statusTitle = smallMove ? "画面自己变了" : "这一块没对上"
                if smallMove {
                    statusDetail = String(
                        format: "相机只挪了 %.0f px，但两帧找不到共同内容 · 页面可能自己滚动了，退回去再拍",
                        moved
                    )
                    view.needsDisplay = true
                    return
                }
                if let f = StitchRegister.lastFailure {
                    // 分低到几乎没有细节：别拿"梯度太低"吓人，说清楚是画面本身太空
                    // （白底 + 一层点阵/网格，或整屏纯色），这种画面配准给不出位置。
                    if f.score < 0.25 && f.luma < 0.25 {
                        statusDetail = String(
                            format: "这块几乎没细节（梯度 %.2f / 亮度 %.2f）· 把有内容的地方框进来，或多压一点再拍",
                            f.score, f.luma
                        )
                    } else {
                        statusDetail = String(
                            format: "%@（梯度 %.2f / 亮度 %.2f）· 多半是两帧压得太少，往回拖一点再拍",
                            f.reason.rawValue, f.score, f.luma
                        )
                    }
                } else {
                    statusDetail = "画面变化太大或重叠太少，重拍这一块"
                }
                view.needsDisplay = true
                return
            }
        } else {
            lastMatch = nil
        }
        // 先更新快门基准，再做后面的合成，避免同一张被算两次位移
        lastShotFrame = frameScreen
        contentDragTotal = .zero
        contentDragStart = nil
        measuredRelative = measured
        ghostLock = nil
        // 拍完了：这一块的锁定任务结束，鬼影换成新的一张
        ghostPinned = false
        pinnedRelative = nil
        // 这一块拼完，"定位调整"指定的中心内容就完成使命了：
        // 鬼影回到默认的边缘一条，下次继续按实时位移调整
        ghostSource = .edge
        pickedGhost = nil
        ghost = StitchCameraController.grayscale(cropped)

        session.current.append(StitchFrame(image: cropped, offset: offset, frameRect: frameScreen))
        refreshStatus()
        view.needsDisplay = true
    }

    /// 灰度化：鬼影用灰度而不是彩色，免得用户把鬼影的色偏当成内容差异。
    static func grayscale(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    func showInspector() {
        guard let composed = session.current.compose() else { return }
        // 只有一块时它就是整张图，画虚线框反而像图自带边框
        let latest = session.current.frames.count > 1
            ? session.current.latestFrameRectInContent()
            : nil
        let bounds = session.current.contentBounds
        let blocks = session.current.frames.map { frame in
            CGRect(
                x: frame.offset.x - bounds.minX,
                y: bounds.height - (frame.offset.y - bounds.minY) - CGFloat(frame.image.height),
                width: CGFloat(frame.image.width), height: CGFloat(frame.image.height)
            )
        }
        StitchInspector.show(
            image: composed,
            latest: latest,
            title: "第 \(session.current.index)/\(session.segmentCount) 段 · 已拼 \(session.current.frames.count) 块",
            blocks: blocks,
            onDelete: { [weak self] index in
                self?.retakeFrame(at: index)
            }
        )
    }

    func complete() {
        guard session.totalFrames > 0 else {
            showHint("先拍一张再完成")
            return
        }
        if session.totalFrames == 1 && session.segmentCount == 1 {
            showHint("只有一张 · 再拍一块才能拼（或直接矩形截屏）")
            return
        }
        // 相机框先收掉：接着要么出图，要么进摆放画布，别让它一直压着画面
        hideCameraUIForExport()

        if session.segmentCount > 1 {
            guard let all = session.composeAll() else {
                finish(nil)
                return
            }
            StitchArrange.present(images: all.images) { [weak self] image in
                guard let self else { return }
                if let image {
                    self.finish(image)
                } else {
                    // 摆放里点了取消：把相机框放回来继续拍
                    self.showCameraUIAfterExport()
                }
            }
            return
        }

        guard let composed = session.current.compose() else {
            finish(nil)
            return
        }
        finish(NSImage(cgImage: composed, size: NSSize(
            width: composed.width, height: composed.height
        )))
    }

    func cancel() {
        finish(nil)
    }

    // MARK: 自检钩子

    /// 自检用：不走抓帧，直接塞一块进来并把基准建好
    func debugPushFrame(_ image: CGImage, frame: NSRect) {
        session.current.append(StitchFrame(image: image, offset: .zero, frameRect: frame))
        resetShotBaseline()
    }

    /// 自检用：面板平时 sharingType=.none（不进任何截屏），
    /// 界面自检要把它拍进去，就先临时放开
    func debugAllowCapture(_ on: Bool) {
        panel.sharingType = on ? .readOnly : .none
        view.needsDisplay = true
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    }

    /// 自检用：只把相机面板自己拍下来（细看绘制）
    func debugCaptureSelf(to path: String) {
        guard let image = StitchWindowCapture.window(CGWindowID(panel.windowNumber)) else {
            NSLog("stitch-ui: 抓不到自己的面板")
            return
        }
        StitchSelfTest.dump(image, to: path)
    }

    /// 鬼影是不是"中心"挑出来的那块（这块要画得更实）
    var usesPickedGhost: Bool { pickedGhost != nil }

    /// 自检用：上一张在缩略图里的可挪范围
    var debugLastFrameThumbArea: NSRect? { lastFrameThumbRect() }

    /// 自检用：把小框中心挪到某个缩略图位置（走和拖拽同一套夹取逻辑）
    func debugMoveCenterPick(to point: NSPoint) {
        centerDragRect = centerPickRect
        centerDragStart = NSPoint(x: centerPickRect.midX, y: centerPickRect.midY)
        continueCenterDrag(to: point)
        endCenterDrag()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }

    /// 自检用：定位调整里小框 / 预览的比例是否和相机框一致
    var debugPickInfo: (box: NSSize, frame: NSSize, preview: NSRect?, source: CGRect?)? {
        guard thumbMetrics() != nil else { return nil }
        let rect = currentPickComposedRect()
        let preview = rect.flatMap { centerPreviewLayout(composedRect: $0) }
        return (centerPickRect.size, frameInWindow.size, preview?.dest, rect)
    }

    /// 自检用：鬼影与基准状态
    var debugGhostState: (hasGhost: Bool, frame: NSRect) {
        (ghost != nil, lastShotFrame ?? .zero)
    }

    // MARK: 落块前校验 / 实时判断 / 删块 / 收框

    struct CenterAlignCheck {
        var ok: Bool
        var dx: CGFloat
        var dy: CGFloat
        var confidence: Double
        var message: String?
    }

    /// 用户说"内容对上了"之后还得验一遍：拿选中那块和当前画面同一位置比，
    /// 真对上了位移应当接近 0。差得远就拦住，别把歪的块装进去。
    func verifyCenterAlign(picked: CGImage, current: CGImage) -> CenterAlignCheck {
        guard let match = StitchRegister.match(previous: picked, current: current, prior: .none) else {
            return CenterAlignCheck(ok: false, dx: 0, dy: 0, confidence: 0,
                                    message: "这块内容对不上 · 把鬼影压到内容上再按")
        }
        let dist = (match.dx * match.dx + match.dy * match.dy).squareRoot()
        // 纯色/空白块本来就没法配准：放行，让用户自己判断
        if StitchRegister.lowInformation(current) {
            return CenterAlignCheck(ok: true, dx: CGFloat(match.dx), dy: CGFloat(match.dy),
                                    confidence: match.confidence, message: nil)
        }
        if match.confidence < 0.45 {
            return CenterAlignCheck(ok: false, dx: CGFloat(match.dx), dy: CGFloat(match.dy),
                                    confidence: match.confidence,
                                    message: "这块内容看不清 · 让鬼影和内容对得更实一点")
        }
        if dist > 10 {
            let sideX = match.dx > 0 ? "往左" : "往右"
            let sideY = match.dy > 0 ? "往上" : "往下"
            return CenterAlignCheck(
                ok: false, dx: CGFloat(match.dx), dy: CGFloat(match.dy), confidence: match.confidence,
                message: String(format: "还差 %.0f px：%@、%@ 挪一点再按", dist, sideX, sideY)
            )
        }
        return CenterAlignCheck(ok: true, dx: CGFloat(match.dx), dy: CGFloat(match.dy),
                                confidence: match.confidence, message: nil)
    }

    /// 拖动时每 0.2s 猜一次"这一块按下去配得上吗"，只读抓帧、不改任何状态。
    /// 面板一直压在同一窗口上，所以这里拍到的是窗口本身的像素。
    func startLiveProbe() {
        guard liveTimer == nil else { return }
        // 必须挂 .common：鼠标拖动期间主 runloop 在 eventTracking mode，
        // scheduledTimer 只会进 default mode，一帧都不走。
        // 0.2 → 0.33s：单次配准搬到后台后，主线程只剩一次抓帧；
        // 角标晚 0.13s 更新，人手感知不到，但抓帧次数少了四成。
        let timer = Timer(timeInterval: 1.0 / 3.0, repeats: true) { [weak self] _ in
            self?.probeLive()
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        liveTimer = timer
        probeLive()
    }

    /// 角标只跟鬼影同生同灭：有内容在动就确保判断在跑，但绝不"停手就收"。
    func bumpLiveProbe() {
        startLiveProbe()
    }

    func stopLiveProbe() {
        liveTimer?.invalidate()
        liveTimer = nil
        if liveCheck != nil {
            liveCheck = nil
            view.needsDisplay = true
        }
    }

    /// 只看鬼影那一条：鬼影图在这条位置上的像素 vs 实时画面同一位置的像素。
    /// 拿整屏跟上一张比量的是"这一屏变了多少"，鬼影对上了反而分数低。
    ///
    /// 这里只做**几何裁剪**（微秒级），真正的相关计算交给后台队列（见 `probeLive`）：
    /// 一个宽 3000px 的条带做稠密 NCC 搜索是几十毫秒到上百毫秒的量级，
    /// 原来每 200ms 在主线程跑一次，正是拼接面板"发涩"的根源。
    private func ghostProbeInputs(current: CGImage) -> (template: CGImage, sample: CGImage)? {
        // 没有鬼影要画 = 相对位移已经归零，内容正好对上就是 100%
        guard let layout = ghostLayout() else { return nil }
        let frame = frameInWindow
        let band = layout.dest.intersection(frame)
        guard band.width >= 32, band.height >= 24,
              layout.dest.width > 1, layout.dest.height > 1 else { return nil }

        let imageH = CGFloat(layout.image.height)
        let kx = layout.source.width / layout.dest.width
        let ky = layout.source.height / layout.dest.height
        let topInset = layout.dest.maxY - band.maxY
        let leftInset = band.minX - layout.dest.minX
        let srcX = layout.source.minX + leftInset * kx
        let srcTopBottom = layout.source.maxY - topInset * ky
        let srcW = band.width * kx
        let srcH = band.height * ky
        let srcTopLeftY = imageH - srcTopBottom
        guard srcW >= 32, srcH >= 24,
              let template = layout.image.cropping(to: CGRect(
                  x: srcX, y: srcTopLeftY, width: srcW, height: srcH
              )) else { return nil }

        let sx = CGFloat(current.width) / max(frame.width, 1)
        let sy = CGFloat(current.height) / max(frame.height, 1)
        let crop = CGRect(
            x: (band.minX - frame.minX) * sx,
            y: (frame.maxY - band.maxY) * sy,
            width: band.width * sx,
            height: band.height * sy
        )
        guard let sample = current.cropping(to: crop.integral) else { return nil }
        return (template, sample)
    }

    /// 把后台算好的结论落到角标上（主线程）。
    private func applyGhostProbe(hadInput: Bool, match: StitchMatch?) {
        guard !closed, ghost != nil else { return }
        guard hadInput else {
            // 这一帧算不出来：留着上次结论别闪；连着多次都不行才换成"等待"
            liveMisses += 1
            if liveMisses >= 5 {
                liveCheck = LiveCheck(ok: false, text: "等待画面…")
                view.needsDisplay = true
            }
            return
        }
        liveMisses = 0
        guard let match else {
            liveCheck = LiveCheck(ok: false, text: "鬼影没对上 · 把那条内容挪到鬼影下面")
            view.needsDisplay = true
            return
        }
        let dist = (match.dx * match.dx + match.dy * match.dy).squareRoot()
        let percent = max(0, min(100, (1 - dist / 64) * 100))
        let ok = match.confidence >= 0.45 && dist <= 6
        if ok {
            liveCheck = LiveCheck(
                ok: true, text: String(format: "鬼影对齐 %.0f%% · 可以按", percent)
            )
        } else {
            liveCheck = LiveCheck(
                ok: false,
                text: String(format: "鬼影对齐 %.0f%% · 还差 %.0f px", percent, dist)
            )
        }
        view.needsDisplay = true
    }

    private func probeLive() {
        guard !closed else { return }
        // 有鬼影就有角标，没鬼影立刻收掉。注意不能要求 ghostLayout() 非空：
        // 对上之后相对位移归零，边缘鬼影本来就不画了，绿色 100% 得留着。
        guard ghost != nil, session.current.last != nil else {
            if liveCheck != nil {
                liveCheck = nil
                view.needsDisplay = true
            }
            return
        }
        guard let full = StitchWindowCapture.window(target.id),
              let cropped = StitchWindowCapture.crop(
                full, windowBounds: target.bounds, screenRect: frameScreen
              ) else { return }

        if centerMode == .picking {
            guard let rect = currentPickComposedRect(),
                  let sample = session.current.coveredSubrect(of: rect),
                  let picked = cropFromCanvas(sample),
                  let currentSample = cropped.cropping(to: CGRect(
                      x: sample.minX - rect.minX, y: sample.minY - rect.minY,
                      width: min(sample.width, CGFloat(cropped.width)),
                      height: min(sample.height, CGFloat(cropped.height))
                  )) else {
                liveCheck = LiveCheck(ok: false, text: "这块没什么内容可对")
                view.needsDisplay = true
                return
            }
            let check = verifyCenterAlign(picked: picked, current: currentSample)
            let dist = (check.dx * check.dx + check.dy * check.dy).squareRoot()
            liveCheck = check.ok
                ? LiveCheck(ok: true, text: String(format: "已对上 · 偏 %.0f px，可以按", dist))
                : LiveCheck(ok: false, text: check.message ?? "对不上")
            view.needsDisplay = true
            return
        }

        // 上一帧还在算就跳过这一拍：宁可角标慢 0.2s，也不排队把主线程拖住。
        guard !probeInFlight else { return }
        guard let input = ghostProbeInputs(current: cropped) else {
            applyGhostProbe(hadInput: false, match: nil)
            return
        }
        probeInFlight = true
        probeQueue.async { [weak self] in
            // 纯函数版本：不碰 StitchRegister 的 static，可以安全地在后台跑。
            let verdict = StitchRegister.matchValue(
                previous: input.template, current: input.sample, prior: .none
            )
            let match = verdict.match
            DispatchQueue.main.async {
                guard let self else { return }
                self.probeInFlight = false
                self.applyGhostProbe(hadInput: true, match: match)
            }
        }
    }

    /// 检视窗里点某一块 = 删掉重拍：撤掉这一块，收干净基准，让用户重新定中心。
    func retakeFrame(at index: Int) {
        guard session.current.frames.indices.contains(index),
              session.current.remove(at: index) != nil else { return }
        pickCanvas = nil
        StitchInspector.close()
        resetShotBaseline()
        if session.current.isEmpty {
            ghost = nil
            lastShotFrame = frameScreen
            showHint("这一段清空了 · 重新框一块开始拍")
        } else {
            showHint("已删除这一块 · 请重新校对中心：把页面拖到鬼影重合，再点「已对齐」")
            beginCenterPick()
        }
        refreshStatus()
        view.needsDisplay = true
    }

    /// 导出前把取景框收掉（保留控制器，导出还要用它）
    private func hideCameraUIForExport() {
        stopLiveProbe()
        panel.orderOut(nil)
    }

    private func showCameraUIAfterExport() {
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(view)
        startLiveProbe()
        view.needsDisplay = true
    }

    // MARK: 状态文案

    func refreshStatus() {
        if session.current.isEmpty {
            statusTitle = "按快门拍第一张"
            statusDetail = "拖边框搬相机（按住 ⌥ 可拖任意处）· 页面不能缩放，请滚动/拖动内容"
        } else {
            statusTitle = "已拼接 \(session.current.frames.count) 屏"
            let total = session.segmentCount
            var detail = total > 1
                ? "第 \(session.current.index)/\(total) 段 · 拖边框继续搬相机"
                : "拖边框搬相机到下一块 · 点缩略图可放大检查"
            // 一次搬太多 → 两帧只剩一条缝重叠，配准必然没信息。
            // 这不是算法问题，当场提醒比拍完再拒绝有用。
            let pending = pendingRelative()
            let overW = abs(pending.x) / max(frameScreen.width, 1)
            let overH = abs(pending.y) / max(frameScreen.height, 1)
            if max(overW, overH) > 0.60 {
                detail += " · 这步搬得有点远，重叠可能不够，建议一次半屏以内"
            }
            if ghostPinned { detail += " · 鬼影已锁" }
            if let match = lastMatch {
                if match.evidence < 0.05 {
                    detail += String(format: " · 这块基本空白（有效内容 %.0f%%），按方向放置",
                                     match.evidence * 100)
                } else if match.confidence < 0.45 {
                    detail += " · 这块对齐把握不大，建议重拍"
                }
            }
            statusDetail = detail
        }
        view.needsDisplay = true
    }

    // MARK: 事件

    private func installMonitors() {
        // 框外必须真穿透：鼠标在框/板之外时让面板忽略事件，事件自然落到下层画布。
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            DispatchQueue.main.async { self?.updatePassthrough() }
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            return self.handleKey(event) ? nil : event
        }

        // 用户在框外的画布上拖动时我们自己收不到事件（窗口已经穿透），
        // 用全局监听只读地记下位移方向与量级——当先验用，绝不回放事件。
        dragMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            let type = event.type
            let point = NSEvent.mouseLocation
            DispatchQueue.main.async {
                self?.handleContentDrag(type: type, point: point)
                self?.bumpLiveProbe()
            }
        }

        // 页面缩放是做不到的：抓到用户在缩放（⌘+滚轮 / 捏合）就把这句话说清楚，
        // 否则他只会觉得"滚了没反应"
        zoomMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.scrollWheel, .magnify]
        ) { [weak self] event in
            guard let self else { return }
            // 滚动页面也算"内容在动"：这条路径上没有 leftMouseDown，得单独刷
            DispatchQueue.main.async { self.bumpLiveProbe() }
            guard self.isZoomAttempt(event) else { return }
            DispatchQueue.main.async { self.noteZoomAttempt() }
        }
    }

    private func isZoomAttempt(_ event: NSEvent) -> Bool {
        if event.type == .magnify { return true }
        return event.type == .scrollWheel && event.modifierFlags.contains(.command)
    }

    private var lastZoomHintAt = Date.distantPast

    func noteZoomAttempt() {
        guard !closed, Date().timeIntervalSince(lastZoomHintAt) > 2 else { return }
        lastZoomHintAt = Date()
        showHint("不支持缩放页面 · 请滚动或拖动内容来搬画面")
    }

    private func handleContentDrag(type: NSEvent.EventType, point: NSPoint) {
        switch type {
        case .leftMouseDown:
            contentDragStart = point
            contentDragTotal = .zero
            // 上一张的实测位移只对"那一对帧"成立；开始新一轮拖动后必须作废，
            // 否则鬼影会一直按上一对的方向贴（拍完第二张再拖就贴反了）
            measuredRelative = nil
            if !ghostPinned { ghostLock = nil }
            view.needsDisplay = true
        case .leftMouseDragged:
            guard let start = contentDragStart else { return }
            contentDragTotal = CGPoint(x: point.x - start.x, y: point.y - start.y)
            view.needsDisplay = true
        case .leftMouseUp:
            contentDragStart = nil
            view.needsDisplay = true
        default:
            break
        }
    }

    /// 相对位移（AppKit 点）：相机位移 − 内容位移。两者等价，只认相对量。
    func pendingRelative() -> CGPoint {
        guard let last = lastShotFrame else { return .zero }
        return CGPoint(
            x: frameScreen.minX - last.minX - contentDragTotal.x,
            y: frameScreen.minY - last.minY - contentDragTotal.y
        )
    }

    func updatePassthrough() {
        guard !closed else { return }
        // 拖动过程中绝不切换穿透：按下 ⌥ 走的是镜头区，中途松手会把事件送走
        if case .none = dragMode {} else { return }
        let point = NSEvent.mouseLocation
        let inside = isInteractive(point)
        if panel.ignoresMouseEvents == inside {
            panel.ignoresMouseEvents = !inside
        }
        if !inside { setHovered(nil) }
    }

    @discardableResult
    func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 36, 76: // Return / Enter
            if centerMode == .picking {
                if let side = centerHoverSide {
                    lockCenterSide(side)
                } else {
                    showHint("在相机框里点一下要贴的那一边")
                }
                return true
            }
            shutter()
            return true
        case 53: // Esc
            if centerMode != .off {
                cancelCenterPick()
                return true
            }
            cancel()
            return true
        case 6 where event.modifierFlags.contains(.command): // ⌘Z
            undo()
            return true
        default:
            return false
        }
    }

    // 供视图读取
    var sessionForDisplay: StitchSession { session }
    var hoveredButtonForDisplay: Int? { hoveredButton }
    var pressedButtonForDisplay: Int? { pressedButton }
    var centerHoverSideForDisplay: Int? { centerHoverSide }
    var isFlashing: Bool {
        guard let until = flashUntil else { return false }
        return Date() < until
    }
}

// MARK: - 视图

final class StitchCameraView: NSView {
    weak var controller: StitchCameraController?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    /// 面板不是 key 的时候，第一次点击默认被吞掉用来激活窗口——
    /// 用户看到的就是"快门要点两下"。这里一律接受第一下。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        guard let controller else { return }
        // 只有可以抓住的边框带显示抓手指针；镜头区是穿透的，不抢光标
        let frame = controller.frameInWindow
        let band: CGFloat = 8
        let bands = [
            NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: band),
            NSRect(x: frame.minX, y: frame.maxY - band, width: frame.width, height: band),
            NSRect(x: frame.minX, y: frame.minY, width: band, height: frame.height),
            NSRect(x: frame.maxX - band, y: frame.minY, width: band, height: frame.height),
        ]
        for rect in bands {
            addCursorRect(rect, cursor: .openHand)
        }
        for rect in StitchCameraController.buttonRects(in: controller.boardInWindow) {
            addCursorRect(rect, cursor: .pointingHand)
        }
        for rect in StitchCameraController.dragBarRects(in: controller.boardInWindow) {
            addCursorRect(rect, cursor: .openHand)
        }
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
        guard let controller else { return }
        drawFrame(controller)
        drawGhost(controller)
        drawStatus(controller)
        drawBoard(controller)
        drawLiveBadge(controller)
        if controller.isFlashing {
            NSColor.white.withAlphaComponent(0.08).setFill()
            controller.frameInWindow.fill()
        }
    }

    // 鬼影：用户把老内容拖到它下面重合，两者一致时视觉上就"消失"了
    private func drawGhost(_ controller: StitchCameraController) {
        // 定位调整：蓝框 + 实时预览 + 四区选择
        if controller.centerMode != .off {
            drawCenterMode(controller)
            return
        }
        guard let layout = controller.ghostLayout() else { return }
        let image = NSImage(
            cgImage: layout.image,
            size: NSSize(width: layout.image.width, height: layout.image.height)
        )
        // "中心"指定的那块是用户特意挑的参照，画实一些，否则压在内容上看不清；
        // 默认的边缘鬼影淡一点，避免抢了画面本身的注意力
        let solid = controller.usesPickedGhost
        // 一屏大小的鬼影有一截在框外：必须裁在镜头框里，否则会糊到框外的页面上
        let clipRect = layout.dest.intersection(controller.frameInWindow)
        guard clipRect.width >= 2, clipRect.height >= 2 else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: clipRect).addClip()
        image.draw(
            in: layout.dest, from: layout.source,
            operation: .sourceOver, fraction: solid ? 0.78 : 0.55
        )
        NSGraphicsContext.restoreGraphicsState()

        if controller.liveCheck?.ok == true {
            NSColor.systemGreen.withAlphaComponent(0.95).setStroke()
        } else {
            NSColor.white.withAlphaComponent(0.7).setStroke()
        }
        let edge = NSBezierPath(rect: layout.dest.intersection(controller.frameInWindow))
        edge.lineWidth = 1
        edge.stroke()

        // 内缘辅助线：对齐基准
        NSColor.systemTeal.withAlphaComponent(0.9).setStroke()
        let guide = NSBezierPath()
        guide.lineWidth = 1
        if layout.dest.width < layout.dest.height {
            guide.move(to: NSPoint(x: layout.dest.maxX - 0.5, y: layout.dest.minY))
            guide.line(to: NSPoint(x: layout.dest.maxX - 0.5, y: layout.dest.maxY))
        } else {
            guide.move(to: NSPoint(x: layout.dest.minX, y: layout.dest.maxY - 0.5))
            guide.line(to: NSPoint(x: layout.dest.maxX, y: layout.dest.maxY - 0.5))
        }
        guide.stroke()

        drawGhostLock(controller)
    }

    /// 拖动中的实时判断："现在按下去能不能成"，对上了就变绿
    private func drawLiveBadge(_ controller: StitchCameraController) {
        guard let live = controller.liveCheck else { return }
        let frame = controller.frameInWindow
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let text = live.text as NSString
        let size = text.size(withAttributes: [.font: font])
        var box = NSRect(
            x: frame.minX + 10, y: frame.maxY - size.height - 16,
            width: size.width + 16, height: size.height + 8
        )
        if box.maxX > frame.maxX - 8 { box.size.width = frame.maxX - 8 - box.minX }
        (live.ok
            ? NSColor.systemGreen.withAlphaComponent(0.9)
            : NSColor.black.withAlphaComponent(0.62)).setFill()
        NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        text.draw(
            at: NSPoint(x: box.minX + 8, y: box.minY + 4),
            withAttributes: [.font: font, .foregroundColor: NSColor.white]
        )

        // 普通拼接：对上了给快门套个绿环，等于"可以按了"
        guard live.ok, controller.centerMode == .off else { return }
        let buttons = StitchCameraController.buttonRects(in: controller.boardInWindow)
        guard buttons.count > 1 else { return }
        let ring = NSBezierPath(
            roundedRect: buttons[1].insetBy(dx: -3, dy: -3), xRadius: 8, yRadius: 8
        )
        ring.lineWidth = 2
        NSColor.systemGreen.withAlphaComponent(0.95).setStroke()
        ring.stroke()
    }

    /// 鬼影角上的小锁：钉住 / 解锁
    private func drawGhostLock(_ controller: StitchCameraController) {
        guard let rect = controller.ghostLockRect() else { return }
        let pinned = controller.ghostPinned
        // 不用 emoji（不同系统字体会画成别的样子），直接用路径画小锁：
        // 锁着 = 锁梁压在锁体上；开着 = 锁梁右移、右侧缺口朝上
        NSColor.black.withAlphaComponent(pinned ? 0.82 : 0.6).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        (pinned ? NSColor.systemYellow : NSColor.white.withAlphaComponent(0.75)).setStroke()
        let ring = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        ring.lineWidth = 1
        ring.stroke()

        let body = NSRect(
            x: rect.midX - 5.5, y: rect.minY + 4, width: 11, height: 8
        )
        let ink = pinned ? NSColor.systemYellow : NSColor.white.withAlphaComponent(0.9)
        ink.setFill()
        NSBezierPath(roundedRect: body, xRadius: 2, yRadius: 2).fill()

        ink.setStroke()
        let shackle = NSBezierPath()
        shackle.lineWidth = 1.8
        shackle.lineCapStyle = .round
        let r: CGFloat = 3.2
        let cx = body.midX
        let cy = body.maxY + 1.0
        // 锁梁：上半圆 + 两条腿伸进锁体
        shackle.appendArc(
            withCenter: NSPoint(x: cx, y: cy), radius: r,
            startAngle: 0, endAngle: 180, clockwise: false
        )
        shackle.move(to: NSPoint(x: cx - r, y: cy))
        shackle.line(to: NSPoint(x: cx - r, y: cy - 2.2))
        shackle.move(to: NSPoint(x: cx + r, y: cy))
        shackle.line(to: NSPoint(x: cx + r, y: cy - 2.2))
        if !pinned {
            // 开机：整条锁梁绕左脚转开 35°——小尺寸下"歪着"比"抬起来"更一眼看懂
            let pivot = NSPoint(x: cx - r, y: cy - 2.2)
            var t = AffineTransform()
            t.translate(x: pivot.x, y: pivot.y)
            t.rotate(byDegrees: 38)
            t.translate(x: -pivot.x, y: -pivot.y)
            shackle.transform(using: t)
        }
        shackle.stroke()

        // 锁孔
        NSColor.black.withAlphaComponent(0.85).setFill()
        NSBezierPath(ovalIn: NSRect(
            x: body.midX - 1, y: body.minY + 3, width: 2, height: 3.5
        )).fill()
    }

    /// 定位调整：整框显示鬼影，用户拖动页面把鬼影和真实内容重合，再点「已对齐」
    private func drawCenterMode(_ controller: StitchCameraController) {
        let frame = controller.frameInWindow

        // 蓝框：明确告诉用户"现在在改鬼影，不是在拍照"
        NSColor.systemBlue.withAlphaComponent(0.95).setStroke()
        let border = NSBezierPath(rect: frame)
        border.lineWidth = 2
        border.stroke()

        guard let rect = controller.currentPickComposedRect(),
              controller.sessionForDisplay.current.last != nil else {
            drawCenterGate(controller, in: frame)
            return
        }

        // 整框鬼影：半透明度，既要看得清鬼影，也要看得见下面的真实内容——
        // 这一步就是让用户自己把两者重合，全不透明就没法比对了。
        if let layout = controller.centerPreviewLayout(composedRect: rect) {
            drawPreview(layout, hovered: false, alpha: 0.55)
            // 外沿线：鬼影边界压在框边缘，方便判断"是不是这一屏"
            NSColor.systemBlue.withAlphaComponent(0.55).setStroke()
            let edge = NSBezierPath(rect: frame.insetBy(dx: 0.5, dy: 0.5))
            edge.lineWidth = 1
            edge.stroke()
        }

        drawCenterHint(
            "把当前相机移到指定内容区域，对齐后按此按钮锚定新中心",
            in: frame, aboveButton: true
        )
        drawCenterGate(controller, in: frame)
    }

    /// 底部两个按钮：已对齐 / 取消
    private func drawCenterGate(_ controller: StitchCameraController, in frame: NSRect) {
        drawCenterConfirm(controller)
        drawCenterCancel(controller)
    }

    /// "已对齐"：鬼影和真实内容重合了，这一块就按选中的位置落
    private func drawCenterConfirm(_ controller: StitchCameraController) {
        let rect = controller.centerConfirmRect()
        NSColor.systemGreen.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        let text = "已对齐 · 落块" as NSString
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let size = text.size(withAttributes: [.font: font])
        text.draw(
            at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            withAttributes: [.font: font, .foregroundColor: NSColor.white]
        )
    }

    /// 预览：可指定透明度，可裁进某个形状（三角区）
    private func drawPreview(
        _ layout: StitchCameraController.GhostLayout,
        hovered: Bool,
        alpha: CGFloat? = nil,
        clip: NSBezierPath? = nil
    ) {
        let image = NSImage(
            cgImage: layout.image,
            size: NSSize(width: layout.image.width, height: layout.image.height)
        )
        NSGraphicsContext.saveGraphicsState()
        if let clip {
            clip.addClip()
        } else {
            NSBezierPath(rect: layout.dest).addClip()
        }
        image.draw(
            in: layout.dest, from: layout.source,
            operation: .sourceOver, fraction: alpha ?? (hovered ? 0.85 : 0.7)
        )
        NSGraphicsContext.restoreGraphicsState()
        guard clip == nil else { return }
        (hovered ? NSColor.systemYellow : NSColor.white).setStroke()
        let edge = NSBezierPath(rect: layout.dest.insetBy(dx: 3, dy: 3))
        edge.lineWidth = hovered ? 2 : 1
        edge.setLineDash([5, 3], count: 2, phase: 0)
        edge.stroke()
    }

    private func drawCenterHint(_ text: NSString, in frame: NSRect, aboveButton: Bool = false) {
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let size = text.size(withAttributes: [.font: font])
        // 放在框内侧顶上：框外那条位置已经被状态药丸占了
        var box = NSRect(
            x: frame.midX - size.width / 2 - 10, y: frame.maxY - size.height - 34,
            width: size.width + 20, height: size.height + 8
        )
        if aboveButton {
            // 贴着中间的按钮，眼睛不用来回找
            box.origin.y = frame.midY + 26
        }
        // 字长了就压回框里，别飘到框外面去
        if box.width > frame.width - 16 {
            box.size.width = frame.width - 16
        }
        box.origin.x = min(max(box.minX, frame.minX + 8), frame.maxX - box.width - 8)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        text.draw(
            at: NSPoint(x: box.minX + 10, y: box.minY + 4),
            withAttributes: [.font: font, .foregroundColor: NSColor.white]
        )
    }

    /// "取消定位调整"按钮：一直在，随时能退回去
    private func drawCenterCancel(_ controller: StitchCameraController) {
        let rect = controller.centerCancelRect()
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        NSColor.systemRed.withAlphaComponent(0.9).setStroke()
        let ring = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        ring.lineWidth = 1
        ring.stroke()
        let text = "取消定位调整" as NSString
        let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let size = text.size(withAttributes: [.font: font])
        text.draw(
            at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            withAttributes: [.font: font, .foregroundColor: NSColor.white]
        )
    }


    // 框
    private func drawFrame(_ controller: StitchCameraController) {
        let frame = controller.frameInWindow
        guard frame.width > 1 else { return }

        // 框外一圈暗影，保证浅色/深色内容上都看得见
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 10
        shadow.shadowOffset = .zero
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        NSColor.black.withAlphaComponent(0.35).setStroke()
        let halo = NSBezierPath(rect: frame.insetBy(dx: -2.5, dy: -2.5))
        halo.lineWidth = 5
        halo.stroke()
        NSGraphicsContext.restoreGraphicsState()

        // 1px 亮边框
        NSColor.white.withAlphaComponent(0.92).setStroke()
        let border = NSBezierPath(rect: frame)
        border.lineWidth = 1
        border.stroke()

        // 四角短角标
        NSColor.white.withAlphaComponent(0.95).setStroke()
        let tick: CGFloat = 18
        let lines = NSBezierPath()
        lines.lineWidth = 2
        // 左下
        lines.move(to: NSPoint(x: frame.minX, y: frame.minY + tick))
        lines.line(to: NSPoint(x: frame.minX, y: frame.minY))
        lines.line(to: NSPoint(x: frame.minX + tick, y: frame.minY))
        // 右下
        lines.move(to: NSPoint(x: frame.maxX - tick, y: frame.minY))
        lines.line(to: NSPoint(x: frame.maxX, y: frame.minY))
        lines.line(to: NSPoint(x: frame.maxX, y: frame.minY + tick))
        // 右上
        lines.move(to: NSPoint(x: frame.maxX, y: frame.maxY - tick))
        lines.line(to: NSPoint(x: frame.maxX, y: frame.maxY))
        lines.line(to: NSPoint(x: frame.maxX - tick, y: frame.maxY))
        // 左上
        lines.move(to: NSPoint(x: frame.minX + tick, y: frame.maxY))
        lines.line(to: NSPoint(x: frame.minX, y: frame.maxY))
        lines.line(to: NSPoint(x: frame.minX, y: frame.maxY - tick))
        lines.stroke()

        // 板上贴底解耦时画一条引导线，避免用户觉得板"漂走了"
        if controller.boardDecoupled {            let board = controller.boardInWindow
            let y = board.midY
            let fromX = controller.boardOnLeft ? board.maxX : board.minX
            let toX = controller.boardOnLeft ? frame.minX : frame.maxX
            if abs(toX - fromX) > 1 {
                NSColor.white.withAlphaComponent(0.35).setStroke()
                let guide = NSBezierPath()
                guide.lineWidth = 1
                guide.move(to: NSPoint(x: fromX, y: y))
                guide.line(to: NSPoint(x: toX, y: y))
                guide.stroke()
            }
        }

        drawReadOnlyBadge(frame, controller: controller)
    }

    /// 框内左上角的小字：只读抓帧，页面不能缩放——用户最容易误会成"滚一下就能缩"
    private func drawReadOnlyBadge(_ frame: NSRect, controller: StitchCameraController) {
        guard controller.centerMode == .off else { return }
        let text = "只读抓帧 · 不支持缩放页面" as NSString
        let font = NSFont.systemFont(ofSize: 10, weight: .medium)
        let size = text.size(withAttributes: [.font: font])
        let box = NSRect(
            x: frame.minX + 6, y: frame.maxY - size.height - 8,
            width: size.width + 12, height: size.height + 4
        )
        NSColor.black.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        text.draw(
            at: NSPoint(x: box.minX + 6, y: box.minY + 2),
            withAttributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.8)]
        )
    }

    // 状态条
    private func drawStatus(_ controller: StitchCameraController) {
        let title = controller.statusTitle
        let detail = controller.statusDetail
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let small = NSFont.systemFont(ofSize: 11)
        let titleSize = (title as NSString).size(withAttributes: [.font: font])
        let detailSize = (detail as NSString).size(withAttributes: [.font: small])
        let width = min(440, titleSize.width + detailSize.width + 34)
        let rect = NSRect(
            x: controller.frameInWindow.minX,
            y: controller.statusInWindow.minY,
            width: width,
            height: 22
        )
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()

        (title as NSString).draw(
            at: NSPoint(x: rect.minX + 9, y: rect.minY + 4),
            withAttributes: [.font: font, .foregroundColor: NSColor.white]
        )
        (detail as NSString).draw(
            at: NSPoint(x: rect.minX + 9 + titleSize.width + 8, y: rect.minY + 5),
            withAttributes: [.font: small, .foregroundColor: NSColor.white.withAlphaComponent(0.7)]
        )
    }

    // 控制板
    private func drawBoard(_ controller: StitchCameraController) {
        let board = controller.boardInWindow
        NSColor(white: 0.12, alpha: 0.9).setFill()
        let path = NSBezierPath(roundedRect: board, xRadius: 12, yRadius: 12)
        path.fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        path.lineWidth = 1
        path.stroke()

        drawDragBars(board)

        let rects = StitchCameraController.buttonRects(in: board)
        let glyphs = ["↺", "◉", "⫼", "✓", "✕"]
        for (index, rect) in rects.enumerated() {
            let hovered = controller.hoveredButtonForDisplay == index
            let pressed = controller.pressedButtonForDisplay == index
            let enabled = isEnabled(index, controller: controller)
            let bg = NSColor.white.withAlphaComponent(pressed ? 0.28 : (hovered ? 0.20 : 0.12))
            bg.setFill()
            NSBezierPath(ovalIn: rect).fill()

            var color = NSColor.white.withAlphaComponent(enabled ? 0.95 : 0.3)
            if index == 1 { color = NSColor.systemYellow.withAlphaComponent(enabled ? 1 : 0.4) }
            if index == 4 { color = NSColor.systemRed.withAlphaComponent(enabled ? 0.95 : 0.4) }
            color.setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            ring.lineWidth = index == 1 ? 2 : 1
            ring.stroke()

            let font = NSFont.systemFont(ofSize: index == 1 ? 18 : 14, weight: .medium)
            let text = glyphs[index] as NSString
            let size = text.size(withAttributes: [.font: font])
            text.draw(
                at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                withAttributes: [.font: font, .foregroundColor: color]
            )
        }

        // 段数直接挂在"分段"按钮右上角：一眼看出攒了几段
        let segments = controller.sessionForDisplay.segmentCount
        if segments > 1, rects.count > 2 {
            let font = NSFont.systemFont(ofSize: 10, weight: .bold)
            let text = "\(segments)" as NSString
            let size = text.size(withAttributes: [.font: font])
            let side = max(size.width + 8, 14)
            let badge = NSRect(
                x: rects[2].maxX - side * 0.35,
                y: rects[2].maxY - side * 0.65,
                width: side, height: side
            )
            NSColor.systemTeal.withAlphaComponent(0.95).setFill()
            NSBezierPath(ovalIn: badge).fill()
            text.draw(
                at: NSPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2),
                withAttributes: [.font: font, .foregroundColor: NSColor.white]
            )
        }

        drawThumbnail(controller)
    }

    /// 上下两条拖拽条：抓这里就能搬相机（板上空白处同样有效）
    private func drawDragBars(_ board: NSRect) {
        for rect in StitchCameraController.dragBarRects(in: board) {
            NSColor.white.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 8, dy: 2), xRadius: 3, yRadius: 3).fill()
            NSColor.white.withAlphaComponent(0.35).setFill()
            for i in -2...2 {
                let dot = NSRect(x: board.midX + CGFloat(i) * 10 - 1, y: rect.midY - 1, width: 2, height: 2)
                NSBezierPath(ovalIn: dot).fill()
            }
        }
    }

    private func isEnabled(_ index: Int, controller: StitchCameraController) -> Bool {
        switch index {
        case 0: return controller.sessionForDisplay.totalFrames > 0
        case 2: return !controller.sessionForDisplay.current.isEmpty
        case 3: return controller.sessionForDisplay.totalFrames > 0
        case 4: return true
        default: return true
        }
    }

    private func drawThumbnail(_ controller: StitchCameraController) {
        let rect = controller.thumbnailRectInWindow
        let segment = controller.sessionForDisplay.current
        if let image = segment.thumbnail(maxSide: max(rect.width, rect.height) * 1.6) {
            let scale = min(rect.width / image.size.width, rect.height / image.size.height)
            let size = NSSize(
                width: image.size.width * scale,
                height: image.size.height * scale
            )
            let target = NSRect(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
            image.draw(in: target)
            NSColor.white.withAlphaComponent(0.25).setStroke()
            let edge = NSBezierPath(rect: target)
            edge.lineWidth = 1
            edge.stroke()

            // 段角标
            let badge = "\(segment.index)/\(controller.sessionForDisplay.segmentCount)" as NSString
            let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
            let size2 = badge.size(withAttributes: [.font: font])
            let badgeRect = NSRect(
                x: rect.minX + 2, y: rect.maxY - size2.height - 4,
                width: size2.width + 8, height: size2.height + 2
            )
            NSColor.black.withAlphaComponent(0.65).setFill()
            NSBezierPath(roundedRect: badgeRect, xRadius: 3, yRadius: 3).fill()
            badge.draw(
                at: NSPoint(x: badgeRect.minX + 4, y: badgeRect.minY + 1),
                withAttributes: [.font: font, .foregroundColor: NSColor.white]
            )
        } else {
            NSColor.white.withAlphaComponent(0.35).setStroke()
            let dashed = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            dashed.lineWidth = 1
            dashed.setLineDash([4, 4], count: 2, phase: 0)
            dashed.stroke()
            let hint = "尚无画面" as NSString
            let font = NSFont.systemFont(ofSize: 11)
            let size = hint.size(withAttributes: [.font: font])
            hint.draw(
                at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                withAttributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.45)]
            )
        }

        // 右下角"中心"按钮：从缩略图里指定一块内容当鬼影
        let button = controller.centerButtonRect()
        let active = controller.centerMode != .off || controller.ghostSource != .edge
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: button, xRadius: 4, yRadius: 4).fill()
        (active ? NSColor.systemTeal : NSColor.white.withAlphaComponent(0.6)).setStroke()
        let ring = NSBezierPath(roundedRect: button, xRadius: 4, yRadius: 4)
        ring.lineWidth = 1
        ring.stroke()
        let title = (active ? "中心●" : "中心") as NSString
        let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        let size = title.size(withAttributes: [.font: font])
        title.draw(
            at: NSPoint(x: button.midX - size.width / 2, y: button.midY - size.height / 2),
            withAttributes: [.font: font, .foregroundColor: active ? NSColor.systemTeal : NSColor.white]
        )

        // 选中心时：压暗缩略图 + 画出小框
        if controller.centerMode == .picking {
            NSColor.black.withAlphaComponent(0.45).setFill()
            rect.fill()
        }
        if controller.centerMode == .picking {
            let pick = controller.centerPickRect
            NSColor.systemTeal.withAlphaComponent(0.22).setFill()
            pick.fill()
            NSColor.systemTeal.setStroke()
            let path = NSBezierPath(rect: pick)
            path.lineWidth = 1.5
            path.setLineDash([5, 3], count: 2, phase: 0)
            path.stroke()
            let tip = "拖小框 · 对上点「已对齐」" as NSString
            let font = NSFont.systemFont(ofSize: 9, weight: .medium)
            let size = tip.size(withAttributes: [.font: font])
            tip.draw(
                at: NSPoint(x: pick.midX - size.width / 2, y: pick.minY - size.height - 2),
                withAttributes: [.font: font, .foregroundColor: NSColor.white]
            )
        }
    }

    // MARK: 鼠标

    override func mouseDown(with event: NSEvent) {
        guard let controller else { return }
        let point = convert(event.locationInWindow, from: nil)

        if case .centerCancel = controller.region(at: point) {
            controller.cancelCenterPick()
            return
        }
        // "中心"：在缩略图上挪小框；在相机框里点三角区 = 确认 + 选方向
        if controller.centerMode == .picking {
            if controller.thumbnailRectInWindow.contains(point) {
                if controller.centerPickRect.contains(point) {
                    controller.beginCenterDrag(at: point)
                } else {
                    // 点小框外面 = 不选了
                    controller.cancelCenterPick()
                }
                return
            }
            switch controller.region(at: point) {
            case .centerConfirm:
                controller.confirmCenterAlign()
            case .frame:
                controller.confirmCenterAlign()
            default:
                break
            }
            return
        }

        let region = controller.region(at: point)
        switch region {
        case .button(let index):
            controller.pressButton(index)
        case .thumbnail:
            controller.showInspector()
        case .centerButton:
            controller.beginCenterPick()
        case .ghostLock:
            controller.toggleGhostLock()
        case .frame, .corner, .boardBar:
            NSCursor.closedHand.set()
            // 必须用屏幕坐标：窗口会跟着拖一起动，窗口内坐标的位移恒为 0
            controller.beginDrag(at: NSEvent.mouseLocation, region: region)
        default:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let controller else { return }
        if controller.centerMode == .picking {
            controller.continueCenterDrag(to: convert(event.locationInWindow, from: nil))
            return
        }
        controller.continueDrag(to: NSEvent.mouseLocation)
    }

    override func scrollWheel(with event: NSEvent) {
        // 指针压在我们窗口上时全局监听收不到这条：本地补一下对角标的刷新
        controller?.bumpLiveProbe()
    }

    override func mouseUp(with event: NSEvent) {
        guard let controller else { return }
        if controller.centerMode == .picking {
            controller.endCenterDrag()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let region = controller.region(at: point)
        if let pressed = controller.pressedButtonForDisplay {
            if case .button(let index) = region, index == pressed {
                controller.releaseButton(index)
            } else {
                controller.releaseButton(-1)
            }
            return
        }
        controller.endDrag()
        NSCursor.openHand.set()
    }

    override func mouseMoved(with event: NSEvent) {
        guard let controller else { return }
        controller.bumpLiveProbe()
        let point = convert(event.locationInWindow, from: nil)
        if controller.centerMode == .picking {
            // 三角区只看框内；框外的悬停一律清掉，免得预览乱跳
            let side = StitchCameraController.quadrant(of: point, in: controller.frameInWindow)
            controller.setCenterHover(side)
            if side != nil { NSCursor.pointingHand.set() }
            return
        }
        if case .button(let index) = controller.region(at: point) {
            controller.setHovered(index)
        } else {
            controller.setHovered(nil)
        }
        // 可选区域/小锁上给个可点的光标
        switch controller.region(at: point) {
        case .ghostLock, .centerButton, .thumbnail:
            NSCursor.pointingHand.set()
        default:
            break
        }
    }
}

// MARK: - 检视窗

/// 点缩略图打开：大图可缩放平移，最新一块用虚线框标出，方便确认有没有错位。
/// 缩略图预览窗：可缩放、可拖、可看最新一块的虚线框。
/// 缩放有三种入口——按钮、⌘+/⌘−/⌘0、触控板捏合（以及 ⌘+滚轮），双击在"适应"和"100%"之间切。
enum StitchInspector {
    private static var panel: StitchInspectorPanel?

    static func show(
        image: CGImage, latest: CGRect?, title: String,
        blocks: [CGRect] = [], onDelete: ((Int) -> Void)? = nil
    ) {
        panel?.close()
        let next = StitchInspectorPanel(
            image: image, latest: latest, title: title, blocks: blocks, onDelete: onDelete
        )
        panel = next
        next.show()
    }

    static func close() {
        panel?.close()
        panel = nil
    }

    static var panelForDebug: StitchInspectorPanel? { panel }

    /// 自检用：缩放倍率
    static func debugZoom(_ factor: CGFloat) -> String {
        guard let panel else { return "nil" }
        return String(format: "%.2f → %.2f", panel.debugZoom(1 / factor), panel.debugZoom(factor))
    }

    /// 自检用：滚轮缩放 / 拖拽平移
    static func debugWheelCheck() -> String {
        panel?.debugWheelCheck() ?? "nil"
    }

    static func debugPanCheck() -> String {
        panel?.debugPanCheck() ?? "nil"
    }

    /// 自检用：窗口缩窄/变宽后按钮还在不在
    static func debugResize(_ width: CGFloat) -> String {
        guard let panel else { return "nil" }
        let result = panel.debugResizeCheck(width: width)
        return (result.ok ? "OK " : "FAIL ") + result.detail
    }

    /// 诊断用：窗口在不在、在哪、是否可见
    static func debugWindowFrame() -> String {
        panel?.debugFrame() ?? "nil"
    }
}

final class StitchInspectorPanel: NSObject {
    private let scroll: StitchZoomScrollView
    private let imageSize: NSSize
    private let window: NSWindow
    private var fitScale: CGFloat = 1
    private var zoomLabel: NSTextField?
    private var zoomBar: NSView?
    private var zoomButtons: [NSButton] = []

    private var deleteButton: NSButton?
    private var onDelete: ((Int) -> Void)?
    private var view: StitchInspectorView!
    private var baseTitle: String = "拼接结果"

    init(
        image: CGImage, latest: CGRect?, title: String,
        blocks: [CGRect] = [], onDelete: ((Int) -> Void)? = nil
    ) {
        imageSize = NSSize(width: CGFloat(image.width), height: CGFloat(image.height))
        self.onDelete = onDelete
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 800)
        let barHeight: CGFloat = 36
        // 弹出来别占满屏：图再大也只给屏幕的 72%（上限 1180×780），其余靠缩放看
        let maxWidth = min(visible.width * 0.72, 1180)
        let maxHeight = min(visible.height * 0.72, 780)
        let width = min(max(imageSize.width + 32, 640), maxWidth)
        let height = min(max(imageSize.height + barHeight + 32, 420), maxHeight)

        scroll = StitchZoomScrollView(
            frame: NSRect(x: 0, y: 0, width: width, height: height - barHeight)
        )
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        super.init()

        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.05
        scroll.maxMagnification = 8
        scroll.backgroundColor = .windowBackgroundColor
        scroll.drawsBackground = true
        scroll.onMagnify = { [weak self] in self?.updateLabel() }

        let view = StitchInspectorView(frame: NSRect(origin: .zero, size: imageSize))
        view.image = image
        view.latest = latest
        view.blocks = blocks
        view.onDeleteBlock = { [weak self] index in
            self?.onDelete?(index)
        }
        self.view = view
        scroll.documentView = view

        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        scroll.frame = NSRect(x: 0, y: 0, width: width, height: height - barHeight)
        scroll.autoresizingMask = [.width, .height]
        container.addSubview(scroll)

        let bar = NSView(frame: NSRect(x: 0, y: height - barHeight, width: width, height: barHeight))
        bar.autoresizingMask = [.width, .minYMargin]
        container.addSubview(bar)
        zoomBar = bar

        // 倍率靠左、按钮靠右，全部走 Auto Layout：
        // 原来按初始宽度算死 x 坐标，窗口一改大小按钮就跑到窗口外，看起来"不见了"。
        let label = NSTextField(labelWithString: "")
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.alignment = .left
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        bar.addSubview(label)
        zoomLabel = label

        // 顺序按使用频率：适应窗口 → 100% → 缩小 → 放大
        let items: [(String, Selector, String, CGFloat)] = [
            ("适应窗口", #selector(fitToWindow(_:)), "", 84),
            ("100%", #selector(actualSize(_:)), "0", 56),
            ("－", #selector(zoomOut(_:)), "-", 40),
            ("＋", #selector(zoomIn(_:)), "+", 40),
        ]
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)

        for (title, action, key, buttonWidth) in items {
            let button = NSButton(title: title, target: self, action: action)
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = NSFont.systemFont(ofSize: 12)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            if !key.isEmpty {
                button.keyEquivalent = key
                button.keyEquivalentModifierMask = .command
            }
            button.widthAnchor.constraint(equalToConstant: buttonWidth).isActive = true
            stack.addArrangedSubview(button)
            zoomButtons.append(button)
        }

        // 删除块：开了以后点哪块删哪块，删完要求重新定中心
        let delete = NSButton(title: "删除块", target: self, action: #selector(toggleDelete(_:)))
        delete.bezelStyle = .rounded
        delete.controlSize = .small
        delete.setButtonType(.toggle)
        delete.font = NSFont.systemFont(ofSize: 12)
        delete.translatesAutoresizingMaskIntoConstraints = false
        delete.widthAnchor.constraint(equalToConstant: 74).isActive = true
        bar.addSubview(delete)
        deleteButton = delete

        NSLayoutConstraint.activate([
            delete.trailingAnchor.constraint(equalTo: stack.leadingAnchor, constant: -8),
            delete.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 46),
            label.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            // 窗口拖窄时按钮组优先保住，压缩留给左侧倍率文字
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let fit = min(
            scroll.contentView.bounds.width / max(imageSize.width, 1),
            scroll.contentView.bounds.height / max(imageSize.height, 1)
        )
        fitScale = max(0.05, min(fit, 1))
        scroll.magnification = fitScale

        view.onDoubleClick = { [weak self] in
            guard let self else { return }
            let big = self.scroll.magnification > self.fitScale * 1.2
            self.setScale(big ? self.fitScale : max(1, self.fitScale))
        }

        // 触控板捏合后同步倍率文字
        NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveMagnifyNotification, object: scroll, queue: .main
        ) { [weak self] _ in
            self?.updateLabel()
        }
        // 窗口改大小后重算"适应"基准，否则"适应窗口"会回到打开时的旧比例
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: .main
        ) { [weak self] _ in
            self?.recomputeFit()
        }

        baseTitle = title + " · 已拼 \(image.width)×\(image.height)px"
        window.title = baseTitle
        window.contentView = container
        window.isReleasedWhenClosed = false
        // 工具条按钮组本身约 240pt 宽，加倍率文字和边距约 320。
        // 给个下限，免得拖到极窄时按钮被挤没（Auto Layout 会先压倍率文字）。
        window.contentMinSize = NSSize(width: 360, height: 240)
        // 必须比相机面板（.statusBar）更高，否则缩略图预览会被相机压住
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        // 自检要能把它拍进去
        window.sharingType = ProcessInfo.processInfo.environment["DA_STITCH_DEBUG"] != nil
            ? .readOnly : .none
        window.collectionBehavior.insert(.fullScreenAuxiliary)
        window.center()
        updateLabel()
    }

    func show() {
        // 相机面板是 nonactivating，应用可能还在后台；不激活的话
        // 滚轮/⌘+ 都收不到，看起来就是"点了没反应，放大不了"
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // 上屏之后再设一次：documentView 刚挂上时 AppKit 会用 clipView 的
        // 初始 bounds 把 magnification 顶回去，只设一次会停在 100% 或错的比例
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.setScale(self.fitScale)
            self.window.makeFirstResponder(self.scroll)
        }
    }

    /// 自检用：改窗口宽度后检查按钮是否还在工具条里
    func debugResizeCheck(width: CGFloat) -> (ok: Bool, detail: String) {
        window.setContentSize(NSSize(width: width, height: 600))
        window.contentView?.layoutSubtreeIfNeeded()
        guard let bar = zoomBar else { return (false, "没有工具条") }
        bar.layoutSubtreeIfNeeded()
        var bad: [String] = []
        for button in zoomButtons {
            let rect = button.convert(button.bounds, to: bar)
            let inside = rect.minX >= -0.5 && rect.maxX <= bar.bounds.width + 0.5
                && rect.minY >= -0.5 && rect.maxY <= bar.bounds.height + 0.5
            if !inside {
                bad.append("\(button.title)@\(Int(rect.minX))..\(Int(rect.maxX))")
            }
        }
        let labelRect = zoomLabel?.convert(zoomLabel?.bounds ?? .zero, to: bar) ?? .zero
        let labelVisible = labelRect.intersects(bar.bounds)
        return (
            bad.isEmpty && labelVisible,
            "宽 \(Int(width)) 按钮 \(bad.isEmpty ? "全在" : bad.joined(separator: ",")) 倍率文字\(labelVisible ? "可见" : "丢了")"
        )
    }

    /// 自检用：造一个滚轮事件走真实的 scrollWheel 路径，确认"滚轮=缩放"
    func debugWheelCheck() -> String {
        guard let cg = CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
            wheel1: 3, wheel2: 0, wheel3: 0
        ), let event = NSEvent(cgEvent: cg) else { return "FAIL 造不出滚轮事件" }
        let before = scroll.magnification
        scroll.scrollWheel(with: event)
        let after = scroll.magnification
        let up = after > before * 1.05
        // 反向再滚一次应该变回去
        guard let cg2 = CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
            wheel1: -3, wheel2: 0, wheel3: 0
        ), let event2 = NSEvent(cgEvent: cg2) else { return "FAIL 造不出滚轮事件" }
        scroll.scrollWheel(with: event2)
        let back = scroll.magnification
        return (up && abs(back - before) < 0.05 ? "OK " : "FAIL ")
            + String(format: "滚轮 %.2f → %.2f → %.2f", before, after, back)
    }

    /// 自检用：在内容上按住拖，确认画布跟着平移
    func debugPanCheck() -> String {
        guard let view = scroll.documentView else { return "FAIL 没有内容视图" }
        setScale(1.5)
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 120, y: 90))
        scroll.reflectScrolledClipView(clip)
        let start = NSPoint(x: 200, y: 200)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            )
        }
        guard let down = event(.leftMouseDown, start),
              let drag = event(.leftMouseDragged, NSPoint(x: start.x - 60, y: start.y - 30)),
              let up = event(.leftMouseUp, NSPoint(x: start.x - 60, y: start.y - 30)) else {
            return "FAIL 造不出鼠标事件"
        }
        view.mouseDown(with: down)
        view.mouseDragged(with: drag)
        view.mouseUp(with: up)
        let moved = clip.bounds.origin
        let expect = NSPoint(x: 120 + 60 / 1.5, y: 90 + 30 / 1.5)
        let ok = abs(moved.x - expect.x) < 1 && abs(moved.y - expect.y) < 1
        return (ok ? "OK " : "FAIL ")
            + String(format: "拖拽后原点 (%.0f,%.0f) 期望 (%.0f,%.0f)",
                     moved.x, moved.y, expect.x, expect.y)
    }

    /// 自检用：改缩放并返回新的倍率
    func debugZoom(_ factor: CGFloat) -> CGFloat {
        setScale(scroll.magnification * factor)
        return scroll.magnification
    }

    func close() {
        window.orderOut(nil)
        window.close()
    }

    func debugFrame() -> String {
        "visible=\(window.isVisible) frame=\(window.frame) level=\(window.level.rawValue) mag=\(scroll.magnification)"
    }

    /// 按当前可视区重算"适应"倍率（不改用户当前倍率）
    private func recomputeFit() {
        let viewport = scroll.contentView.bounds.size
        guard viewport.width > 1, viewport.height > 1 else { return }
        let fit = min(
            viewport.width / max(imageSize.width, 1),
            viewport.height / max(imageSize.height, 1)
        )
        fitScale = max(0.05, min(fit, 1))
    }

    private func updateLabel() {
        zoomLabel?.stringValue = "\(Int((scroll.magnification * 100).rounded()))%"
    }

    private func setScale(_ value: CGFloat) {
        scroll.magnification = min(scroll.maxMagnification, max(scroll.minMagnification, value))
        updateLabel()
    }

    @objc private func toggleDelete(_ sender: NSButton) {
        let on = sender.state == .on
        view.deleteMode = on
        if on {
            window.title = "删块模式 · 点一下要删掉的那块 · 删完要重新定位中心"
            if let label = zoomLabel {
                label.stringValue = "删除模式 · 删完要重新定位中心"
            }
            NSCursor.crosshair.set()
        } else {
            window.title = baseTitle
            updateLabel()
            NSCursor.arrow.set()
        }
    }

    @objc private func zoomIn(_ sender: Any?) { setScale(scroll.magnification * 1.4) }
    @objc private func zoomOut(_ sender: Any?) { setScale(scroll.magnification / 1.4) }
    @objc private func actualSize(_ sender: Any?) { setScale(1) }
    @objc private func fitToWindow(_ sender: Any?) { setScale(fitScale) }
}

final class StitchZoomScrollView: NSScrollView {
    /// 缩放后通知工具条更新倍率文字
    var onMagnify: (() -> Void)?

    /// 鼠标滚轮 = 缩放（不用按 ⌘，用户就是这么期望的）；
    /// 触控板双指滑动仍旧 = 平移，双指捏合 = 缩放。
    override func scrollWheel(with event: NSEvent) {
        let precise = event.hasPreciseScrollingDeltas
        if precise && !event.modifierFlags.contains(.command) {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }
        let factor = 1 + delta * (precise ? 0.01 : 0.06)
        zoom(by: factor, around: convert(event.locationInWindow, from: nil))
    }

    /// 以鼠标位置为中心缩放，别让画面从底下"跑掉"
    func zoom(by factor: CGFloat, around point: NSPoint? = nil) {
        let before = magnification
        let target = min(maxMagnification, max(minMagnification, before * factor))
        guard abs(target - before) > 0.0001 else { return }
        if let point {
            let clip = contentView
            // 鼠标在文档里的位置（缩放前）
            let anchor = NSPoint(
                x: (clip.bounds.origin.x + point.x) / before,
                y: (clip.bounds.origin.y + point.y) / before
            )
            magnification = target
            let origin = NSPoint(
                x: anchor.x * target - point.x,
                y: anchor.y * target - point.y
            )
            clip.scroll(to: origin)
            reflectScrolledClipView(clip)
        } else {
            magnification = target
        }
        onMagnify?()
    }
}

final class StitchInspectorView: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }
    /// 最新一块的位置（视图坐标）
    var latest: CGRect? { didSet { needsDisplay = true } }
    var onDoubleClick: (() -> Void)?
    /// 缩放/平移变化后回调，工具条用它更新倍率文字
    var onZoomChange: (() -> Void)?

    private var panStart: NSPoint?
    private var panOrigin: NSPoint?

    /// 每一块在视图里的位置（和 image 同坐标系，原点左下）
    var blocks: [CGRect] = [] { didSet { needsDisplay = true } }
    /// 删除模式：点块 = 删掉这块
    var deleteMode = false { didSet { needsDisplay = true } }
    var onDeleteBlock: ((Int) -> Void)?
    private var hoveredBlock: Int?
    private var pressPoint: NSPoint = .zero

    override var isFlipped: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: deleteMode ? .crosshair : .openHand)
    }

    private func block(at point: NSPoint) -> Int? {
        for (i, rect) in blocks.enumerated().reversed() where rect.contains(point) {
            return i
        }
        return nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseMoved, .activeInKeyWindow], owner: self, userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        guard deleteMode else { return }
        let index = block(at: convert(event.locationInWindow, from: nil))
        if index != hoveredBlock {
            hoveredBlock = index
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, !deleteMode {
            onDoubleClick?()
            return
        }
        pressPoint = convert(event.locationInWindow, from: nil)
        if deleteMode {
            // 点一下就要删：拖开一点算误触，不删
            return
        }
        panStart = event.locationInWindow
        panOrigin = enclosingScrollView?.contentView.bounds.origin
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let panStart, let panOrigin, let scroll = enclosingScrollView else { return }
        let now = event.locationInWindow
        let mag = max(scroll.magnification, 0.001)
        let origin = NSPoint(
            x: panOrigin.x - (now.x - panStart.x) / mag,
            y: panOrigin.y - (now.y - panStart.y) / mag
        )
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func mouseUp(with event: NSEvent) {
        if deleteMode {
            let point = convert(event.locationInWindow, from: nil)
            guard hypot(point.x - pressPoint.x, point.y - pressPoint.y) < 4,
                  let index = block(at: point) else { return }
            hoveredBlock = nil
            onDeleteBlock?(index)
            return
        }
        panStart = nil
        panOrigin = nil
        if !deleteMode { NSCursor.openHand.set() }
    }

    override func scrollWheel(with event: NSEvent) {
        // 滚轮交给 scroll view（缩放），这里只做兜底转发
        enclosingScrollView?.scrollWheel(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image else { return }
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: image, size: bounds.size).draw(in: bounds)

        if deleteMode {
            // 每块画淡虚线框，鼠标底下那块高亮成青色，点下去就删它
            for (i, rect) in blocks.enumerated() {
                let path = NSBezierPath(rect: rect)
                path.lineWidth = 2 / max(window?.backingScaleFactor ?? 1, 1)
                path.setLineDash([6, 4], count: 2, phase: 0)
                if i == hoveredBlock {
                    NSColor.systemTeal.withAlphaComponent(0.95).setStroke()
                } else {
                    NSColor.white.withAlphaComponent(0.55).setStroke()
                }
                path.stroke()
            }
            return
        }

        guard let latest else { return }
        let path = NSBezierPath(rect: latest)
        path.lineWidth = 2 / max(window?.backingScaleFactor ?? 1, 1)
        path.setLineDash([6, 4], count: 2, phase: 0)
        NSColor.systemYellow.withAlphaComponent(0.95).setStroke()
        path.stroke()
    }
}

// MARK: - 自检

/// 不依赖界面的自检：段落合成、跨段撤销、贴边翻转/贴底、抓帧裁切、命中分区。
enum StitchSelfTest {
    /// 检视窗冒烟：造一张带明显横竖条纹的大图丢进去，看它到底出不出来
    static func inspectorDemo(exitAfter seconds: Double) {
        let w = 1600, h = 1000
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }
        ctx.setFillColor(CGColor(red: 0.16, green: 0.18, blue: 0.24, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.6, blue: 0.2, alpha: 1))
        for x in stride(from: 0, to: w, by: 64) {
            ctx.fill(CGRect(x: x, y: 0, width: 16, height: h))
        }
        ctx.setFillColor(CGColor(red: 0.3, green: 0.8, blue: 0.6, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 400, width: w, height: 60))
        guard let image = ctx.makeImage() else { return }
        StitchInspector.show(
            image: image,
            latest: CGRect(x: 900, y: 500, width: 500, height: 320),
            title: "检视窗自检"
        )
        NSLog("stitch-inspector-demo: 已调用 show，窗口 %@",
              StitchInspector.debugWindowFrame())
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            NSLog("stitch-inspector-demo: 缩放 %@ · 窗口 %@",
                  StitchInspector.debugZoom(1.5), StitchInspector.debugWindowFrame())
            for width in [760.0, 520.0, 420.0, 1400.0] {
                NSLog("stitch-inspector-demo: %@", StitchInspector.debugResize(CGFloat(width)))
            }
            NSLog("stitch-inspector-demo: %@", StitchInspector.debugWheelCheck())
            NSLog("stitch-inspector-demo: %@", StitchInspector.debugPanCheck())
            if ProcessInfo.processInfo.environment["DA_STITCH_DEBUG"] != nil {
                StitchInspector.panelForDebug?.debugResizeCheck(width: 900)
                RunLoop.current.run(until: Date().addingTimeInterval(0.4))
                StitchSelfTest.captureScreen(to: StitchDiag.path("insp-screen.png"))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { exit(0) }
    }

    /// 整屏截图落盘（界面自检用）
    static func captureScreen(to path: String) {
        guard let fn = StitchWindowCapture.fnForScreen else { return }
        guard let image = fn(CGRect.infinite, .optionOnScreenOnly, 0, [.bestResolution])?
            .takeRetainedValue() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    /// 调试图落盘，仅自检用
    static func dump(_ image: CGImage, to path: String) {
        let rep = NSBitmapImageRep(cgImage: image)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    /// 读某一像素的 alpha（0…255）。给"空档必须透明"这类断言用。
    static func pixelAlpha(_ image: CGImage, x: Int, y: Int) -> Int {
        let w = image.width, h = image.height
        guard x >= 0, y >= 0, x < w, y < h else { return -1 }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return -1 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Int(data[(y * w + x) * 4 + 3])
    }

    static func run() -> Bool {
        var failures: [String] = []

        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        func makeImage(_ width: Int, _ height: Int, gray: CGFloat) -> CGImage? {
            guard let ctx = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return nil }
            ctx.setFillColor(CGColor(gray: gray, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return ctx.makeImage()
        }

        // 1. 段落包围盒与合成
        guard let tile = makeImage(100, 100, gray: 0.5) else {
            NSLog("stitch-selftest: 无法创建测试图")
            return false
        }
        let segment = StitchSegment(index: 1)
        segment.append(StitchFrame(image: tile, offset: CGPoint(x: 0, y: 0)))
        segment.append(StitchFrame(image: tile, offset: CGPoint(x: 10, y: 100)))
        let bounds = segment.contentBounds
        check("包围盒宽 110", Int(bounds.width) == 110)
        check("包围盒高 200", Int(bounds.height) == 200)
        if let composed = segment.compose() {
            check("合成尺寸 110x200", composed.width == 110 && composed.height == 200)
        } else {
            failures.append("合成失败")
        }

        // 2. 分段与跨段撤销
        let session = StitchSession()
        session.current.append(StitchFrame(image: tile, offset: .zero))
        session.startNewSegment()
        session.current.append(StitchFrame(image: tile, offset: .zero))
        check("两段", session.segmentCount == 2)
        _ = session.undo()
        check("撤到段首后空段消失", session.segmentCount == 1)
        check("段内仍有一张", session.current.frames.count == 1)
        session.startNewSegment()
        check("有内容时可以起新段", session.segmentCount == 2)
        _ = session.undo()
        check("空段被撤销后消失", session.segmentCount == 1)
        _ = session.undo()
        check("单段撤空后只剩一个空段", session.segmentCount == 1 && session.current.isEmpty)
        session.startNewSegment()
        check("空段不能凭空新建", session.segmentCount == 1)

        // 3. 布局：贴右缘翻转、贴底上移
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let windowBounds = ScreenshotGeometry.cgRect(fromAppKit: NSRect(
            x: visible.minX, y: visible.minY, width: 2800, height: 1600
        ))
        let target = PickerWindow(
            id: 1, pid: 1, bounds: windowBounds, owner: "selftest", title: "selftest"
        )

        let rightFrame = NSRect(
            x: visible.maxX - 400, y: visible.midY, width: 380, height: 400
        )
        let rightCamera = StitchCameraController(target: target, initialFrame: rightFrame)
        rightCamera.relayout()
        check("贴近右缘时板翻到左侧", rightCamera.boardOnLeft)
        check(
            "板不越出可视区右缘",
            rightCamera.boardScreen.maxX <= visible.maxX + 0.5
        )

        let bottomFrame = NSRect(
            x: visible.midX, y: visible.minY + 10, width: 400, height: 300
        )
        let bottomCamera = StitchCameraController(target: target, initialFrame: bottomFrame)
        bottomCamera.relayout()
        check(
            "贴底时板被夹在可视区内",
            bottomCamera.boardScreen.minY >= visible.minY - 0.5
        )

        // 4. 抓帧裁切：2x 窗口图，裁中间一块
        if let full = makeImage(1600, 1200, gray: 0.8) {
            // 屏幕矩形按 CG 坐标给，再由 appKitRect 反推，避免主屏高度换算误差
            let windowCG = CGRect(x: 300, y: 400, width: 800, height: 600)
            let cropScreen = ScreenshotGeometry.appKitRect(
                fromCG: CGRect(x: 400, y: 500, width: 200, height: 100)
            )
            if let cropped = StitchWindowCapture.crop(
                full, windowBounds: windowCG, screenRect: cropScreen
            ) {
                check("裁切宽度 400", cropped.width == 400)
                check("裁切高度 200", cropped.height == 200)
            } else {
                failures.append("裁切返回空")
            }
        }

        // 5. 拖动按屏幕位移走（窗口内坐标会随窗口一起移动，位移恒 0）
        let moveCamera = StitchCameraController(
            target: target,
            initialFrame: NSRect(x: visible.midX - 200, y: visible.midY - 150, width: 400, height: 300)
        )
        moveCamera.relayout()
        let before = moveCamera.frameScreen
        moveCamera.beginDrag(at: NSPoint(x: 100, y: 100), region: .frame)
        moveCamera.continueDrag(to: NSPoint(x: 140, y: 130))
        check(
            "拖相机按屏幕位移移动",
            abs(moveCamera.frameScreen.minX - (before.minX + 40)) < 0.5
                && abs(moveCamera.frameScreen.minY - (before.minY + 30)) < 0.5
        )
        moveCamera.endDrag()

        // 6. 命中分区
        let camera = StitchCameraController(
            target: target,
            initialFrame: NSRect(x: visible.midX - 200, y: visible.midY - 150, width: 400, height: 300)
        )
        camera.relayout()
        let buttons = StitchCameraController.buttonRects(in: camera.boardInWindow)
        check("五个按钮", buttons.count == 5)
        let boardRect = camera.boardInWindow
        check(
            "按钮都在板内",
            buttons.allSatisfy { boardRect.insetBy(dx: 2, dy: 2).contains($0) }
        )
        let bars = StitchCameraController.dragBarRects(in: boardRect)
        check("两条拖拽条", bars.count == 2)
        check(
            "拖拽条不压按钮/缩略图",
            bars.allSatisfy { bar in
                !buttons.contains { $0.intersects(bar) }
                    && !camera.thumbnailRectInWindow.intersects(bar)
            }
        )
        check(
            "拖拽条命中搬相机",
            camera.region(at: NSPoint(x: bars[0].midX, y: bars[0].midY)) == .boardBar
        )
        check(
            "快门按钮命中",
            camera.region(at: NSPoint(x: buttons[1].midX, y: buttons[1].midY)) == .button(1)
        )
        let thumb = camera.thumbnailRectInWindow
        check(
            "缩略图命中预览",
            camera.region(at: NSPoint(x: thumb.midX, y: thumb.midY)) == .thumbnail
        )
        check(
            "缩略图不与按钮重叠",
            !buttons.contains { $0.intersects(thumb) }
        )

        // 鬼影方向锁：竖着拖不该被横向分量掰成左右
        let startX = StitchCameraController.ghostLock(after: nil, raw: CGPoint(x: 30, y: 4), deadZone: 12)
        check("先横向", startX?.axis == 0)
        let toY = StitchCameraController.ghostLock(after: startX, raw: CGPoint(x: 6, y: -80), deadZone: 12)
        check("竖直明显占优时换到竖向", toY?.axis == 1 && toY?.sign == -1)
        let stayY = StitchCameraController.ghostLock(after: toY, raw: CGPoint(x: -70, y: -90), deadZone: 12)
        check("横向分量不能把竖向顶掉", stayY?.axis == 1 && stayY?.sign == -1)
        let micro = StitchCameraController.ghostLock(after: toY, raw: CGPoint(x: 4, y: -8), deadZone: 12)
        check("回拖不到死区不翻面", micro?.sign == -1)
        let flipped = StitchCameraController.ghostLock(after: toY, raw: CGPoint(x: 4, y: 40), deadZone: 12)
        check("反向超过死区才翻面", flipped?.sign == 1)
        check(
            "框内命中平移",
            camera.region(at: NSPoint(x: camera.frameInWindow.midX, y: camera.frameInWindow.midY)) == .frame
        )
        check(
            "框外命中 none",
            camera.region(at: NSPoint(x: camera.frameInWindow.minX - 6, y: camera.frameInWindow.midY)) == .none
        )

        // 6. 撤销之后鬼影要接上：段里还有块就拿它当基准
        let rectA = NSRect(x: 40, y: 40, width: 120, height: 90)
        let rectB = rectA.offsetBy(dx: 0, dy: 60)
        camera.debugPushFrame(tile, frame: rectA)
        check("拍完一块有鬼影", camera.debugGhostState.hasGhost)
        check("基准落在该块位置", camera.debugGhostState.frame == rectA)
        camera.debugPushFrame(tile, frame: rectB)
        check("第二块更新基准", camera.debugGhostState.frame == rectB)
        camera.undo()
        check("撤销后鬼影不消失", camera.debugGhostState.hasGhost)
        check("撤销后基准回到上一块", camera.debugGhostState.frame == rectA)
        camera.undo()
        check("段空了就没有鬼影", !camera.debugGhostState.hasGhost)

        // 6.5 定位中心的鬼影只能取"真有内容"的部分：斜纹空档要留透明
        do {
            let seg = StitchSegment(index: 99)
            let h = CGFloat(tile.height)      // 100
            seg.append(StitchFrame(image: tile, offset: CGPoint(x: 0, y: 0), frameRect: .zero))
            // 第二块留 30px 竖直空档，制造"斜纹区"
            seg.append(StitchFrame(image: tile, offset: CGPoint(x: 0, y: h + 30), frameRect: .zero))
            let pick = CGRect(x: 0, y: 0, width: 40, height: h + 30 + 20)
            check("空档区也能裁出图（否则落块直接失败）", seg.contentOnlyCrop(of: pick) != nil)
            if let crop = seg.contentOnlyCrop(of: pick) {
                check("有内容处不透明", StitchSelfTest.pixelAlpha(crop, x: 10, y: 10) > 250)
                check("空档处透明", StitchSelfTest.pixelAlpha(crop, x: 10, y: Int(h) + 12) == 0)
            }
            check("空档覆盖率算得对", seg.coverage(of: pick) > 0.7 && seg.coverage(of: pick) < 0.9)
        }

        // 7. 鬼影方向：取上一张对应侧，贴到相机的反侧
        let gFrame = NSRect(x: 0, y: 0, width: 300, height: 300)
        let gSize = CGSize(width: 600, height: 600)
        if let right = StitchCameraController.ghostSides(
            relative: CGPoint(x: 100, y: 0), imageSize: gSize, frame: gFrame
        ) {
            check("右移取上一张右侧 1/4", right.source.minX == 450 && right.source.width == 150)
            check("右移鬼影贴在左侧", right.dest.minX == 0 && right.dest.width == 75)
        } else {
            failures.append("右移算不出鬼影")
        }
        if let up = StitchCameraController.ghostSides(
            relative: CGPoint(x: 0, y: 100), imageSize: gSize, frame: gFrame
        ) {
            check("上移取上一张上方 1/4", up.source.minY == 450 && up.source.height == 150)
            check("上移鬼影贴在底部", up.dest.minY == 0 && up.dest.height == 75)
        } else {
            failures.append("上移算不出鬼影")
        }
        if let left = StitchCameraController.ghostSides(
            relative: CGPoint(x: -100, y: 0), imageSize: gSize, frame: gFrame
        ) {
            check("左移鬼影贴在右侧", left.dest.maxX == gFrame.maxX)
        } else {
            failures.append("左移算不出鬼影")
        }
        // 7.1 "中心"：段内合成坐标 → 帧图坐标 → 贴到指定边；吸附反推的符号
        let centerFrame = NSRect(x: 0, y: 0, width: 300, height: 300)
        if let region = StitchCameraController.regionSides(
            composedRect: CGRect(x: 10, y: 20, width: 40, height: 30),
            relative: CGPoint(x: 200, y: 0),
            lastFrame: StitchFrame(image: tile, offset: CGPoint(x: 0, y: 0), frameRect: .zero),
            frame: centerFrame,
            imageSize: CGSize(width: 100, height: 100)
        ) {
            check("中心块贴在左边", region.dest.minX == centerFrame.minX)
            check("中心块按比例缩放", abs(region.dest.width - 120) < 0.01
                  && abs(region.dest.height - 90) < 0.01)
            check("中心块映射回帧图坐标", region.source.minX == 10
                  && abs(region.source.height - 30) < 0.01)
        } else {
            failures.append("中心块算不出鬼影")
        }
        if let outside = StitchCameraController.regionSides(
            composedRect: CGRect(x: 900, y: 900, width: 100, height: 100),
            relative: CGPoint(x: 200, y: 0),
            lastFrame: StitchFrame(image: tile, offset: .zero, frameRect: .zero),
            frame: centerFrame,
            imageSize: CGSize(width: 100, height: 100)
        ) {
            _ = outside
            failures.append("中心块跑到上一张外面还给了位置")
        }
        // 定位调整：对角线把框切成四块，方向别搞反
        let qFrame = NSRect(x: 0, y: 0, width: 400, height: 300)
        check("上半 → 贴上边",
              StitchCameraController.quadrant(of: NSPoint(x: 200, y: 280), in: qFrame) == 2)
        check("下半 → 贴下边",
              StitchCameraController.quadrant(of: NSPoint(x: 200, y: 20), in: qFrame) == 3)
        check("左侧 → 贴左边",
              StitchCameraController.quadrant(of: NSPoint(x: 10, y: 150), in: qFrame) == 0)
        check("右侧 → 贴右边",
              StitchCameraController.quadrant(of: NSPoint(x: 390, y: 150), in: qFrame) == 1)
        check("框外不算",
              StitchCameraController.quadrant(of: NSPoint(x: 500, y: 150), in: qFrame) == nil)
        // 悬停三角区：内容贴到那一侧，按屏幕像素比例缩放（不拉伸）
        check("相对量 → 左边", StitchCameraController.side(fromRelative: CGPoint(x: 90, y: 0)) == 0)
        check("相对量 → 上边", StitchCameraController.side(fromRelative: CGPoint(x: 10, y: -90)) == 2)
        if let left = StitchCameraController.sideGhostLayout(
            image: tile, side: 0, frame: qFrame, screenPx: CGSize(width: 200, height: 150)
        ) {
            // 一屏大小的鬼影只露 1/4：整块向左推出去，右侧 100pt 落在框里
            // 露多少由实现决定（曾经 1/4、现在半步），但必须有一条能看见的重叠边
            let visibleWidth = min(left.dest.maxX, qFrame.maxX) - max(left.dest.minX, qFrame.minX)
            check("三角区鬼影露一条边（≥15% 框宽，且不被推出框外）",
                  visibleWidth >= qFrame.width * 0.15 && visibleWidth <= qFrame.width)
            check("三角区预览按原比例", abs(left.dest.width / left.dest.height
                  - CGFloat(tile.width) / CGFloat(tile.height)) < 0.01)
        } else {
            failures.append("三角区预览算不出位置")
        }
        // 中心那块：画布右边 (1000, 0) 的内容被摆到帧左上 (0,0)，内容就是往左移了 1000
        let picked = StitchCameraController.pickedSnapShift(
            canvasRect: CGRect(x: 1000, y: 40, width: 400, height: 300),
            destPx: CGPoint(x: 0, y: 0), lastOffset: CGPoint(x: 100, y: 10)
        )
        check("中心块的位移先验 x", abs(picked.x + 900) < 0.01)
        check("中心块的位移先验 y", abs(picked.y + 30) < 0.01)
        check("点右边 → 鬼影画左边",
              StitchCameraController.oppositeSide(1) == 0
              && StitchCameraController.oppositeSide(2) == 3)

        // 右移取右 1/4 贴左边：d 应该是 −(图宽 × 3/4)
        if let shift = StitchCameraController.snapShift(
            dest: NSRect(x: 0, y: 0, width: 75, height: 300),
            source: NSRect(x: 450, y: 0, width: 150, height: 600),
            frame: centerFrame, imageHeight: 600, scale: 2
        ) {
            check("吸附反推位移 x=−450", abs(shift.x + 450) < 0.5)
            check("吸附反推位移 y=0", abs(shift.y) < 0.5)
        } else {
            failures.append("吸附反推算不出位移")
        }
        check(
            "位移太小时不出鬼影",
            StitchCameraController.ghostSides(
                relative: CGPoint(x: 1, y: 1), imageSize: gSize, frame: gFrame
            ) == nil
        )

        // 7. 配准 → 落块 → 合成，端到端必须和真值对得上（顺便守住符号）
        func grayBuffer(_ image: CGImage) -> [UInt8]? {
            let w = image.width, h = image.height
            guard let ctx = CGContext(
                data: nil, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return nil }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let data = ctx.data else { return nil }
            let buffer = data.bindMemory(to: UInt8.self, capacity: w * h)
            return Array(UnsafeBufferPointer(start: buffer, count: w * h))
        }

        if let canvas = StitchRegisterSelfTest.texture(width: 600, height: 500, seed: 21),
           let first = canvas.cropping(to: CGRect(x: 100, y: 100, width: 300, height: 240)),
           let second = canvas.cropping(to: CGRect(x: 63, y: 79, width: 300, height: 240)) {
            let seg = StitchSegment(index: 1)
            seg.append(StitchFrame(image: first, offset: .zero))
            var secondOffset = CGPoint.zero
            if let match = StitchRegister.match(
                previous: first, current: second,
                prior: .exact(CGPoint(x: 37, y: 21))
            ) {
                check("配准位移 ≈ (37, 21)", abs(match.dx - 37) < 1 && abs(match.dy - 21) < 1)
                secondOffset = CGPoint(x: -match.dx, y: -match.dy)
                check(
                    "落块位置符号反转",
                    abs(secondOffset.x + 37) < 1 && abs(secondOffset.y + 21) < 1
                )
            } else {
                failures.append("端到端配准返回 nil")
            }
            // 吸附：鬼影对好之后我们知道大致位置，±24px 内找一遍应该不跑偏
            if let snap = StitchRegister.match(
                previous: first, current: second,
                prior: .approx(CGPoint(x: 33, y: 25), tolerance: 24)
            ) {
                check("吸附位移 ≈ (37, 21)", abs(snap.dx - 37) < 1 && abs(snap.dy - 21) < 1)
            } else {
                failures.append("吸附配准返回 nil")
            }
            seg.append(StitchFrame(image: second, offset: secondOffset))

            if let composed = seg.compose(),
               let truth = canvas.cropping(to: CGRect(x: 63, y: 79, width: 337, height: 261)) {
                check("拼图尺寸 337×261", composed.width == 337 && composed.height == 261)
                if ProcessInfo.processInfo.environment["DA_STITCH_DEBUG"] != nil {
                    StitchSelfTest.dump(composed, to: StitchDiag.path("composed.png"))
                    StitchSelfTest.dump(truth, to: StitchDiag.path("truth.png"))
                }
                if let a = grayBuffer(composed), let b = grayBuffer(truth), a.count == b.count {
                    // 两块的并集是个 L 形，角落本来就没内容；只在两块都覆盖的中段比较
                    var maxDiff = 0
                    var mismatched = 0
                    var compared = 0
                    for y in 23..<239 {
                        for x in 40..<299 {
                            let index = y * a.count / 261 + x
                            guard index < a.count else { continue }
                            let diff = abs(Int(a[index]) - Int(b[index]))
                            if diff > maxDiff { maxDiff = diff }
                            if diff > 6 { mismatched += 1 }
                            compared += 1
                        }
                    }
                    check("拼图与真值一致（最大差 \(maxDiff)）", maxDiff <= 6)
                    check(
                        "错位像素比例 <0.5%",
                        Double(mismatched) / Double(max(compared, 1)) < 0.005
                    )
                } else {
                    failures.append("拼图/真值像素读取失败")
                }
            } else {
                failures.append("端到端合成失败")
            }
        } else {
            failures.append("端到端素材构造失败")
        }

        // 6.6 落块前校验：原地放行，偏 60px 拦住
        if let canvas = StitchRegisterSelfTest.texture(width: 320, height: 280, seed: 7),
           let ref = canvas.cropping(to: CGRect(x: 40, y: 40, width: 120, height: 100)) {
            let same = StitchRegister.match(previous: ref, current: ref, prior: .none)
            let distSame = same.map { ($0.dx * $0.dx + $0.dy * $0.dy).squareRoot() } ?? 999
            check("同一块内容放行", same != nil && distSame <= 10)
            if let shifted = canvas.cropping(to: CGRect(x: 100, y: 40, width: 120, height: 100)),
               let off = StitchRegister.match(previous: ref, current: shifted, prior: .none) {
                let dist = (off.dx * off.dx + off.dy * off.dy).squareRoot()
                check("偏 60px 会被拦住", dist > 10)
            } else {
                failures.append("偏移样本比不出来")
            }
        } else {
            failures.append("造不出校验样本")
        }

        // 6.7 删块 + 多段合并
        if let tile = StitchRegisterSelfTest.texture(width: 120, height: 80, seed: 9) {
            let seg = StitchSegment(index: 1)
            seg.append(StitchFrame(image: tile, offset: CGPoint(x: 0, y: 0), frameRect: .zero))
            seg.append(StitchFrame(image: tile, offset: CGPoint(x: 0, y: 100), frameRect: .zero))
            seg.append(StitchFrame(image: tile, offset: CGPoint(x: 0, y: 200), frameRect: .zero))
            check("删中间那块", seg.remove(at: 1) != nil && seg.frames.count == 2)
            check("删完后面的块还在原位", seg.frames.last?.offset.y == 200)
            check("实心样本落在有内容的块里",
                  seg.coveredSubrect(of: CGRect(x: 0, y: 150, width: 120, height: 100)) != nil)

            let multi = StitchSession()
            multi.current.append(StitchFrame(image: tile, offset: .zero, frameRect: .zero))
            multi.startNewSegment()
            multi.current.append(StitchFrame(image: tile, offset: .zero, frameRect: .zero))
            if let all = multi.composeAll() {
                check("两段各出一张图", all.images.count == 2)
                check("第二段顶边落在第一段高度处", all.tops.last == 80)
            } else {
                failures.append("多段合并不出图")
            }
        } else {
            failures.append("造不出多段样本")
        }

        // 6.8 摆放画布 + 6.9 画布上的画笔 / 文字
        if let a = StitchRegisterSelfTest.texture(width: 120, height: 80, seed: 3),
           let b = StitchRegisterSelfTest.texture(width: 100, height: 60, seed: 4) {
            let arrange = StitchArrangeView(images: [a, b])
            check("摆放画布两块都在", arrange.items.count == 2)
            check("摆放画布四周留了余地",
                  arrange.bounds.height > 140 && arrange.bounds.width > 120)
            if let composed = arrange.compose() {
                check("摆放合成按包围盒出图", composed.width == 120 && composed.height == 140)
            } else {
                failures.append("摆放画布合不出图")
            }

            arrange.debugAddAnnotation(ScreenshotAnnotation(
                tool: .pen,
                start: CGPoint(x: 230, y: 310), end: CGPoint(x: 330, y: 310),
                points: [CGPoint(x: 230, y: 310), CGPoint(x: 330, y: 310)],
                text: "", color: .systemRed, lineWidth: 8, fontSize: 30
            ))
            arrange.debugAddAnnotation(ScreenshotAnnotation(
                tool: .text,
                start: CGPoint(x: 232, y: 336), end: CGPoint(x: 232, y: 336),
                points: [], text: "标注", color: .systemBlue, lineWidth: 8, fontSize: 24
            ))
            check("标注都记上了", arrange.annotations.count == 2)
            if let composed = arrange.compose() {
                let rep = NSBitmapImageRep(cgImage: composed)
                if let data = rep.bitmapData {
                    let bpr = rep.bytesPerRow
                    let spp = rep.samplesPerPixel
                    var redPixels = 0
                    var bluePixels = 0
                    for y in 0..<rep.pixelsHigh {
                        for x in 0..<rep.pixelsWide {
                            let p = data + y * bpr + x * spp
                            guard spp >= 3 else { continue }
                            let r = Int(p[0]), g = Int(p[1]), b = Int(p[2])
                            if r > 150 && g < 110 && b < 110 { redPixels += 1 }
                            if b > 120 && r < 120 { bluePixels += 1 }
                        }
                    }
                    NSLog("stitch-selftest: 标注像素 红=%d 蓝=%d (spp=%d)", redPixels, bluePixels, spp)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: "/tmp/stitch/selftest-annotate.png"))
                    }
                    check("画笔进了合成图", redPixels > 400)
                    check("文字进了合成图", bluePixels > 60)
                } else {
                    failures.append("标注合成读不出像素")
                }
            }
            // 画布自适应：把两块收拢，画布要跟着缩，不能只长不缩
            let before = arrange.bounds.height
            arrange.debugSetItemRect(1, CGRect(x: 220, y: 240, width: 100, height: 60))
            arrange.debugRefitCanvas()
            check("段收拢后画布跟着缩", arrange.bounds.height < before)
            check("缩完还包得住内容", arrange.bounds.height >= 60)

            arrange.undoLastAnnotation()
            check("撤销只撤最后一条", arrange.annotations.count == 1)
            arrange.clearAnnotations()
            check("清空标注", arrange.annotations.isEmpty)
        } else {
            failures.append("造不出摆放样本")
        }

        if failures.isEmpty {
            NSLog("stitch-selftest: 全部通过")
            return true
        }
        NSLog("stitch-selftest: 失败 %@", failures.joined(separator: " / "))
        return false
    }
}

// MARK: - 入口

/// 手动拼接的总入口：先选窗口，选中后框原地变成相机。
enum StitchCaptureManager {
    private static var picker: ScreenshotSelectionOverlay?
    private static var camera: StitchCameraController?

    static func begin(onFinish: @escaping (NSImage?) -> Void) {
        guard camera == nil else { return }

        let selection = ScreenshotSelectionOverlay(mode: .windowFrame)
        selection.onWindow = { window, region, _ in
            picker = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                openCamera(on: window, frame: region, onFinish: onFinish)
            }
        }
        selection.onCancel = {
            picker = nil
            onFinish(nil)
        }
        picker = selection
        selection.show()
    }

    private static func openCamera(
        on window: PickerWindow, frame: NSRect?, onFinish: @escaping (NSImage?) -> Void
    ) {
        let initial = frame ?? window.appKitBounds
        let controller = StitchCameraController(target: window, initialFrame: initial)
        controller.onFinish = { image in
            camera = nil
            onFinish(image)
        }
        camera = controller
        controller.show()
        // 框一松手就是"拍下第一张"：用户拖的这块就是他要的开始
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak controller] in
            controller?.shutter()
        }
    }
}

/// 冒烟测试：自动开相机 → 拍上半屏 → 把框挪到下半屏 → 再拍 → 合成落盘 → 退出。
/// 用于验证真实抓帧、裁切、落块偏移，全程不模拟任何鼠标/滚轮事件。
enum StitchSmokeTest {
    static func run(savePath: String, windowID: CGWindowID?, ownerKeyword: String? = nil) -> Bool {
        let windows = WindowPicker.windows(excludingPID: getpid())
        let filtered = ownerKeyword.map { keyword in
            windows.filter { $0.owner.localizedCaseInsensitiveContains(keyword) }
        } ?? windows
        guard let target = windowID.flatMap({ id in filtered.first { $0.id == id } })
                ?? filtered.first else {
            NSLog("stitch-smoke: 找不到目标窗口")
            return false
        }

        let bounds = target.appKitBounds
        // 半宽半高的框：纵向、横向各挪一次，两个方向的符号都能验到
        let half = NSRect(
            x: bounds.minX, y: bounds.minY,
            width: bounds.width / 2, height: bounds.height / 2
        )
        let controller = StitchCameraController(target: target, initialFrame: half)
        controller.show()

        // 等窗口上屏、抓帧通道就绪
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        controller.shutter()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        // 往上挪 35% 窗高，两块重叠 15% 窗高（约 30% 块高），配准才有重叠可用
        controller.debugSetFrame(NSRect(
            x: half.minX, y: bounds.minY + bounds.height * 0.35,
            width: half.width, height: half.height
        ))
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        controller.shutter()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        // 再往右挪 35% 窗宽，验横向位移与符号
        controller.debugSetFrame(NSRect(
            x: bounds.minX + bounds.width * 0.35, y: bounds.minY + bounds.height * 0.35,
            width: half.width, height: half.height
        ))
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        controller.shutter()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        NSLog("stitch-smoke: 第三张后 %d 块，状态 %@ / %@",
              controller.sessionForDisplay.current.frames.count,
              controller.statusTitle, controller.statusDetail)

        let session = controller.sessionForDisplay
        let frameCount = session.current.frames.count
        guard frameCount == 3, let composed = session.current.compose() else {
            NSLog("stitch-smoke: FAIL 抓到 %d 块，期望 3 块", frameCount)
            controller.close()
            return false
        }
        let rep = NSBitmapImageRep(cgImage: composed)
        var ok = false
        if let data = rep.representation(using: .png, properties: [:]) {
            do {
                try data.write(to: URL(fileURLWithPath: savePath))
                ok = true
            } catch {
                NSLog("stitch-smoke: 写文件失败 %@", String(describing: error))
            }
        }
        NSLog(
            "stitch-smoke: %@ 块=%d 尺寸=%dx%d 帧高=%.0f 保存=%@",
            ok ? "PASS" : "FAIL", frameCount, composed.width, composed.height,
            half.height, savePath
        )
        controller.close()
        return ok
    }
}

/// 界面演示/自检：把相机真的摆到屏幕上、拍两张，然后把整屏截下来看画得对不对。
extension StitchSmokeTest {
    static func uiDemo(windowID: CGWindowID?, savePath: String) {
        let windows = WindowPicker.windows(excludingPID: getpid())
        guard let target = windowID.flatMap({ id in windows.first { $0.id == id } })
                ?? windows.first else {
            NSLog("stitch-ui: 找不到目标窗口")
            exit(1)
        }
        let bounds = target.appKitBounds
        let half = NSRect(
            x: bounds.minX + bounds.width * 0.08, y: bounds.minY + bounds.height * 0.08,
            width: bounds.width * 0.5, height: bounds.height * 0.5
        )
        // 摆放画布 + 标注的界面自检：拼两块，画一笔、写一句，拍下来看
        if ProcessInfo.processInfo.environment["DA_STITCH_UI_DEMO"] == "arrange" {
            func tile(_ title: String, _ color: NSColor) -> CGImage? {
                let size = NSSize(width: 520, height: 300)
                let image = NSImage(size: size, flipped: false) { rect in
                    color.setFill()
                    rect.fill()
                    NSColor.white.setFill()
                    NSRect(x: 0, y: rect.height - 60, width: rect.width, height: 60).fill()
                    (title as NSString).draw(
                        at: NSPoint(x: 20, y: rect.height - 46),
                        withAttributes: [
                            .font: NSFont.systemFont(ofSize: 26, weight: .semibold),
                            .foregroundColor: NSColor.black,
                        ]
                    )
                    return true
                }
                var rect = NSRect(origin: .zero, size: size)
                return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            }
            if let a = tile("第一段", NSColor(calibratedRed: 0.82, green: 0.90, blue: 0.97, alpha: 1)),
               let b = tile("第二段", NSColor(calibratedRed: 0.96, green: 0.92, blue: 0.84, alpha: 1)) {
                let panel = StitchArrangePanel(images: [a, b]) { _ in }
                panel.show()
                RunLoop.current.run(until: Date().addingTimeInterval(0.6))
                let canvas = panel.debugCanvas
                canvas.debugAddAnnotation(ScreenshotAnnotation(
                    tool: .pen,
                    start: CGPoint(x: 260, y: 330), end: CGPoint(x: 460, y: 330),
                    points: (0...20).map { CGPoint(x: 260 + Double($0) * 10, y: 330 + sin(Double($0)) * 12) },
                    text: "", color: .systemRed, lineWidth: 7, fontSize: 30
                ))
                canvas.debugAddAnnotation(ScreenshotAnnotation(
                    tool: .text,
                    start: CGPoint(x: 260, y: 372), end: CGPoint(x: 260, y: 372),
                    points: [], text: "这里标一下", color: .systemRed, lineWidth: 7, fontSize: 28
                ))
                canvas.needsDisplay = true
                RunLoop.current.run(until: Date().addingTimeInterval(0.4))
                StitchSelfTest.captureScreen(to: savePath)
                NSLog("stitch-ui: 摆放+标注 已存 %@ 标注=%d", savePath, canvas.annotations.count)
                exit(0)
            }
            NSLog("stitch-ui: 造不出摆放样本")
            exit(1)
        }


        let controller = StitchCameraController(target: target, initialFrame: half)
        controller.show()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        controller.shutter()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        controller.debugSetFrame(NSRect(
            x: half.minX, y: half.minY + bounds.height * 0.2,
            width: half.width, height: half.height
        ))
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        // 拍第二张：拍完就有鬼影；再往左挪一点让鬼影露出来
        controller.shutter()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        controller.debugSetFrame(NSRect(
            x: half.minX, y: half.minY + bounds.height * 0.2 + 80,
            width: half.width, height: half.height
        ))
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        if ProcessInfo.processInfo.environment["DA_STITCH_UI_DEMO"] == "lock" {
            controller.toggleGhostLock()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
        let demoMode = ProcessInfo.processInfo.environment["DA_STITCH_UI_DEMO"]
        if demoMode == "centerflow" {
            // 回归"定位中心后搬一块，快门经常报梯度不足"：真拍一块 → 选中心并锁方向 → 挪框 → 再拍
            controller.beginCenterPick()
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            controller.lockCenterSide(1)
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            NSLog("stitch-ui: 锁定后 状态=%@", controller.statusDetail)
            let env = ProcessInfo.processInfo.environment
            let dx = CGFloat(Double(env["DA_FLOW_DX"] ?? "-120") ?? -120)
            let dy = CGFloat(Double(env["DA_FLOW_DY"] ?? "60") ?? 60)
            controller.debugSetFrame(NSRect(
                x: half.minX + dx, y: half.minY + dy, width: half.width, height: half.height
            ))
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            controller.shutter()
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            NSLog("stitch-ui: 第二快门 状态=%@", controller.statusDetail)
            if let f = StitchRegister.lastFailure {
                NSLog("stitch-ui: 失败诊断 原因=%@ 梯度=%.2f 留出=%.2f 亮度=%.2f",
                      f.reason.rawValue, f.score, f.holdout, f.luma)
            }
            controller.close()
            exit(0)
        }
        if demoMode == "pickhover" {
            // 复现"鼠标移到相机框里预览就没了"：把指针真的挪进框中心
            controller.beginCenterPick()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            let f = controller.frameScreen
            let screenH = NSScreen.screens.first?.frame.height ?? 1000
            CGWarpMouseCursorPosition(CGPoint(x: f.midX, y: screenH - f.midY))
            controller.setCenterHover(0)
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            NSLog("stitch-ui: 指针在框内 模式=%d 预览=%@", controller.centerMode == .picking ? 1 : 0,
                  controller.debugPickInfo?.preview.map { NSStringFromRect($0) } ?? "nil")
            controller.debugAllowCapture(true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            StitchSelfTest.captureScreen(to: savePath)
            controller.debugCaptureSelf(to: savePath.replacingOccurrences(of: ".png", with: "-panel.png"))
            controller.close()
            exit(0)
        }
        if demoMode == "pick" || demoMode == "center" {
            controller.beginCenterPick()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            if let info = controller.debugPickInfo {
                let boxAR = info.box.width / max(info.box.height, 1)
                let frameAR = info.frame.width / max(info.frame.height, 1)
                NSLog(
                    "stitch-ui: 小框 %.1f×%.1f（比 %.2f）相机框 %.0f×%.0f（比 %.2f）预览=%@ 源=%@",
                    info.box.width, info.box.height, boxAR,
                    info.frame.width, info.frame.height, frameAR,
                    info.preview.map { NSStringFromRect($0) } ?? "-",
                    info.source.map { NSStringFromRect($0) } ?? "-"
                )
                if abs(boxAR - frameAR) > 0.03 * frameAR {
                    NSLog("stitch-ui: FAIL 小框比例和相机框不一致")
                }
            }
            // 挪到右上角：预览应当跟着变成右上角那一块，而不是一条细边
            if let area = controller.debugLastFrameThumbArea {
                controller.debugMoveCenterPick(
                    to: NSPoint(x: area.maxX - controller.centerPickRect.width / 2 - 1,
                                y: area.maxY - controller.centerPickRect.height / 2 - 1)
                )
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                if let info = controller.debugPickInfo, let src = info.source {
                    NSLog("stitch-ui: 右上角预览 选区=%@ 预览=%@（选区应在画布右上角）",
                          NSStringFromRect(src), info.preview.map { NSStringFromRect($0) } ?? "-")
                }
            }
            if demoMode == "center" {
                controller.setCenterHover(0)
                RunLoop.current.run(until: Date().addingTimeInterval(0.4))
                controller.lockCenterSide(0)
                RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            }
        }
        controller.debugAllowCapture(true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        StitchSelfTest.captureScreen(to: savePath)
        controller.debugCaptureSelf(to: savePath.replacingOccurrences(of: ".png", with: "-panel.png"))
        if let layout = controller.ghostLayout() {
            NSLog("stitch-ui: 鬼影 dest=%@ source=%@", NSStringFromRect(layout.dest),
                  NSStringFromRect(layout.source))
        }
        NSLog("stitch-ui: 已存 %@ 状态=%@ 框=%@ 板=%@", savePath, controller.statusDetail,
              NSStringFromRect(controller.frameScreen), NSStringFromRect(controller.boardScreen))
        controller.close()
        exit(0)
    }
}

/// 调试入口：不经过选窗口，直接对指定窗口开相机。
extension StitchCaptureManager {
    static func begin(
        target: PickerWindow, frame: NSRect?, onFinish: @escaping (NSImage?) -> Void
    ) {
        guard camera == nil else { return }
        let controller = StitchCameraController(
            target: target, initialFrame: frame ?? target.appKitBounds
        )
        controller.onFinish = { image in
            camera = nil
            onFinish(image)
        }
        camera = controller
        controller.show()
        // 框一松手就是"拍下第一张"：用户拖的这块就是他要的开始
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak controller] in
            controller?.shutter()
        }
    }
}
// MARK: - 多段摆放（人工拖拽，不做自动合边）

enum StitchArrange {
    private static var panel: StitchArrangePanel?

    static func present(images: [CGImage], onDone: @escaping (NSImage?) -> Void) {
        panel?.close()
        panel = nil
        let next = StitchArrangePanel(images: images) { image in
            panel = nil
            guard let image else {
                onDone(nil)
                return
            }
            onDone(NSImage(cgImage: image, size: NSSize(
                width: image.width, height: image.height
            )))
        }
        panel = next
        next.show()
    }

    static func close() {
        let current = panel
        panel = nil
        current?.close()
    }
}

final class StitchArrangeView: NSView, NSTextFieldDelegate {
    private(set) var items: [(image: CGImage, rect: CGRect)] = []
    private var dragIndex: Int?
    private var dragOffset: NSPoint = .zero
    private var panStart: NSPoint?
    private var panOrigin: NSPoint?
    private var hoverIndex: Int?
    private var trackingAreaRef: NSTrackingArea?

    /// 画布四周的余地：一上来就贴边的话，往左/下一拖就被裁掉一半
    private static let canvasMargin: CGFloat = 220
    /// 画布最小尺寸：内容很少时也别缩成一条
    private static let minCanvasWidth: CGFloat = 480
    private static let minCanvasHeight: CGFloat = 360

    // MARK: 标注（和截图预览复用同一套 ScreenshotAnnotation）

    /// 拖动摆段 / 画笔 / 文字，三种模式互斥
    enum AnnotateTool: Int {
        case drag, pen, text
    }

    var annotateTool: AnnotateTool = .drag {
        didSet {
            guard annotateTool != oldValue else { return }
            commitTextField()
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
    }

    var strokeColor: NSColor = .systemRed
    var strokeWidth: CGFloat = 8
    var fontSize: CGFloat = 30
    private(set) var annotations: [ScreenshotAnnotation] = []
    private var draft: ScreenshotAnnotation?
    private var textField: NSTextField?
    private var textAnchor: CGPoint = .zero

    /// 标注点存的是"左上原点"的坐标（画布本身是左下原点），画和合成时再翻一下
    private func topPoint(_ point: NSPoint) -> CGPoint {
        CGPoint(x: point.x, y: bounds.height - point.y)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: annotateTool == .drag ? .openHand : .crosshair)
    }

    init(images: [CGImage]) {
        let widest: Int = images.map { $0.width }.max() ?? 1
        let tallest: Int = images.reduce(0) { $0 + $1.height }
        let contentWidth: CGFloat = CGFloat(max(1, widest))
        let contentHeight: CGFloat = CGFloat(max(1, tallest))
        let margin: CGFloat = StitchArrangeView.canvasMargin
        super.init(frame: NSRect(
            x: 0, y: 0,
            width: contentWidth + margin * 2, height: contentHeight + margin * 2
        ))
        var y = CGFloat(contentHeight) + margin
        for image in images {
            let h = CGFloat(image.height), w = CGFloat(image.width)
            items.append((image, CGRect(x: margin, y: y - h, width: w, height: h)))
            y -= h
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    override var isFlipped: Bool { false }

    /// 画布始终"刚好"包住内容 + 四周 220 余地：
    /// 拖到边上就撑大，把段收拢回来就跟着缩小（以前只长不缩，收完还留一大片空白）。
    /// 内容整体平移多少，滚动原点就同步挪多少，所以屏幕上看不出跳动。
    private func refitCanvas() {
        guard !items.isEmpty else { return }
        let margin = StitchArrangeView.canvasMargin
        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for item in items {
            minX = min(minX, item.rect.minX)
            minY = min(minY, item.rect.minY)
            maxX = max(maxX, item.rect.maxX)
            maxY = max(maxY, item.rect.maxY)
        }
        // 标注也算内容：画布缩到标注外面会把字裁掉
        for annotation in annotations {
            for box in annotationBoxes(annotation) {
                minX = min(minX, box.minX)
                minY = min(minY, box.minY)
                maxX = max(maxX, box.maxX)
                maxY = max(maxY, box.maxY)
            }
        }

        let shiftX = margin - minX
        let shiftY = margin - minY
        let needWidth = max(StitchArrangeView.minCanvasWidth, (maxX - minX) + margin * 2)
        let needHeight = max(StitchArrangeView.minCanvasHeight, (maxY - minY) + margin * 2)
        guard abs(shiftX) > 0.5 || abs(shiftY) > 0.5
            || abs(needWidth - bounds.width) > 0.5
            || abs(needHeight - bounds.height) > 0.5 else { return }

        if abs(shiftX) > 0.5 || abs(shiftY) > 0.5 {
            for i in items.indices {
                items[i].rect = items[i].rect.offsetBy(dx: shiftX, dy: shiftY)
            }
            shiftAnnotations(dx: shiftX, dy: shiftY)
            // 内容整体挪了，滚动位置同步挪，用户看到的位置不动
            if let scroll = enclosingScrollView {
                var origin = scroll.contentView.bounds.origin
                origin.x += shiftX
                origin.y += shiftY
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        setFrameSize(NSSize(width: needWidth, height: needHeight))
    }

    /// 标注在画布上的包围盒（左上原点坐标）
    private func annotationBoxes(_ annotation: ScreenshotAnnotation) -> [CGRect] {
        switch annotation.tool {
        case .pen:
            guard let first = annotation.points.first else { return [] }
            var box = CGRect(origin: first, size: .zero)
            for point in annotation.points.dropFirst() {
                box = box.union(CGRect(origin: point, size: .zero))
            }
            let pad = max(4, annotation.lineWidth)
            return [box.insetBy(dx: -pad, dy: -pad)]
        case .text:
            guard !annotation.text.isEmpty else { return [] }
            let font = NSFont.systemFont(ofSize: max(2, annotation.fontSize), weight: .semibold)
            let size = (annotation.text as NSString).size(withAttributes: [.font: font])
            return [CGRect(x: annotation.start.x, y: annotation.start.y,
                           width: size.width + 4, height: size.height + 4)]
        case .rectangle, .ellipse:
            let box = CGRect(
                x: min(annotation.start.x, annotation.end.x),
                y: min(annotation.start.y, annotation.end.y),
                width: abs(annotation.end.x - annotation.start.x),
                height: abs(annotation.end.y - annotation.start.y)
            )
            return [box]
        }
    }

    /// 画布平移时标注跟着走（标注存的是画布坐标）
    private func shiftAnnotations(dx: CGFloat, dy: CGFloat) {
        for i in annotations.indices {
            annotations[i].start.x += dx
            annotations[i].start.y += dy
            annotations[i].end.x += dx
            annotations[i].end.y += dy
            annotations[i].points = annotations[i].points.map {
                CGPoint(x: $0.x + dx, y: $0.y + dy)
            }
        }
        if var current = draft {
            current.start.x += dx
            current.start.y += dy
            current.end.x += dx
            current.end.y += dy
            current.points = current.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            draft = current
        }
        if textField != nil {
            textAnchor.x += dx
            textAnchor.y += dy
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    func hitIndex(_ point: NSPoint) -> Int? {
        for (i, item) in items.enumerated().reversed() where item.rect.contains(point) {
            return i
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if annotateTool != .drag {
            // 标注模式：不再拖段，先把正在编辑的文字收掉，再落笔/落字
            window?.makeFirstResponder(self)
            commitTextField()
            let anchor = topPoint(point)
            switch annotateTool {
            case .pen:
                draft = ScreenshotAnnotation(
                    tool: .pen, start: anchor, end: anchor, points: [anchor],
                    text: "", color: strokeColor,
                    lineWidth: strokeWidth, fontSize: fontSize
                )
                needsDisplay = true
            case .text:
                beginText(at: anchor, viewPoint: point)
            case .drag:
                break
            }
            return
        }
        guard let index = hitIndex(point) else {
            // 空白处按住 = 平移画布：放大以后边角看不到，全靠这个拖
            panStart = event.locationInWindow
            panOrigin = enclosingScrollView?.contentView.bounds.origin
            NSCursor.closedHand.set()
            return
        }
        dragIndex = index
        dragOffset = NSPoint(
            x: point.x - items[index].rect.minX, y: point.y - items[index].rect.minY
        )
        // 拖谁就把谁提到最上层，压在别的段上面
        let item = items.remove(at: index)
        items.append(item)
        dragIndex = items.count - 1
        needsDisplay = true
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        if let panStart, let panOrigin, let scroll = enclosingScrollView {
            let now = event.locationInWindow
            let mag = max(scroll.magnification, 0.001)
            let origin = NSPoint(
                x: panOrigin.x - (now.x - panStart.x) / mag,
                y: panOrigin.y - (now.y - panStart.y) / mag
            )
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
            return
        }
        if var current = draft {
            let point = convert(event.locationInWindow, from: nil)
            let anchor = topPoint(point)
            if current.tool == .pen {
                if let last = current.points.last,
                   hypot(anchor.x - last.x, anchor.y - last.y) < 1.2 {
                    return
                }
                current.points.append(anchor)
            } else {
                current.end = anchor
            }
            draft = current
            needsDisplay = true
            return
        }
        guard let index = dragIndex, items.indices.contains(index) else { return }
        let point = convert(event.locationInWindow, from: nil)
        var rect = items[index].rect
        rect.origin = NSPoint(x: point.x - dragOffset.x, y: point.y - dragOffset.y)
        items[index].rect = rect
        refitCanvas()
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if let current = draft {
            draft = nil
            if current.tool == .pen, current.points.count > 1 {
                annotations.append(current)
            }
            needsDisplay = true
            return
        }
        panStart = nil
        panOrigin = nil
        dragIndex = nil
        if annotateTool == .drag { NSCursor.openHand.set() }
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let index = hitIndex(convert(event.locationInWindow, from: nil))
        if index != hoverIndex {
            hoverIndex = index
            needsDisplay = true
        }
    }

    // MARK: 文字（和截图预览一样的浮层输入）

    private func beginText(at anchor: CGPoint, viewPoint: NSPoint) {
        let fieldHeight = max(24, fontSize * 1.4)
        let fieldWidth = min(420, max(140, bounds.width - viewPoint.x - 12))
        let field = NSTextField(frame: NSRect(
            x: max(0, viewPoint.x),
            y: max(0, viewPoint.y - fieldHeight / 2),
            width: fieldWidth,
            height: fieldHeight
        ))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: max(12, fontSize), weight: .semibold)
        field.textColor = strokeColor
        field.isEditable = true
        field.delegate = self
        field.target = self
        field.action = #selector(textFieldAction(_:))
        addSubview(field)
        textField = field
        textAnchor = anchor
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
        let pointSize = field.font?.pointSize ?? fontSize
        field.removeFromSuperview()
        guard !text.isEmpty else {
            needsDisplay = true
            return
        }
        annotations.append(ScreenshotAnnotation(
            tool: .text, start: textAnchor, end: textAnchor, points: [],
            text: text, color: color, lineWidth: strokeWidth, fontSize: pointSize
        ))
        needsDisplay = true
    }

    func undoLastAnnotation() {
        commitTextField()
        guard !annotations.isEmpty else { return }
        annotations.removeLast()
        needsDisplay = true
    }

    func clearAnnotations() {
        commitTextField()
        annotations.removeAll()
        draft = nil
        needsDisplay = true
    }

    /// 自检用：挪某块到指定位置（走和拖动一样的流程）
    func debugSetItemRect(_ index: Int, _ rect: CGRect) {
        guard items.indices.contains(index) else { return }
        items[index].rect = rect
        refitCanvas()
    }

    /// 自检用：强制按内容重算画布
    func debugRefitCanvas() { refitCanvas() }

    /// 自检用：直接塞一条标注
    func debugAddAnnotation(_ annotation: ScreenshotAnnotation) {
        annotations.append(annotation)
        needsDisplay = true
    }

    /// 按当前摆位合成一张（包围盒裁剪，越界的部分自然被裁掉）
    func compose() -> CGImage? {
        guard !items.isEmpty else { return nil }
        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        let canvasH = bounds.height
        for item in items {
            let top = canvasH - item.rect.maxY
            minX = min(minX, item.rect.minX)
            minY = min(minY, top)
            maxX = max(maxX, item.rect.maxX)
            maxY = max(maxY, top + item.rect.height)
        }
        let width = Int((maxX - minX).rounded())
        let height = Int((maxY - minY).rounded())
        guard width > 0, height > 0 else { return nil }

        // 画笔/方框用裸 CGContext 也能画，但文字（NSString.draw）在裸上下文里不出字，
        // 所以整张合成走 NSBitmapImageRep + NSGraphicsContext，和截屏预览一个路子。
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let nsctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }

        commitTextField()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsctx
        nsctx.imageInterpolation = .high
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)).fill()
        for item in items {
            let top = canvasH - item.rect.maxY
            let dx = item.rect.minX - minX
            let dy = top - minY
            NSImage(cgImage: item.image, size: item.rect.size).draw(in: NSRect(
                x: dx, y: CGFloat(height) - dy - item.rect.height,
                width: item.rect.width, height: item.rect.height
            ))
        }

        // 标注：存的是画布左上原点坐标，翻成位图坐标再画
        if !annotations.isEmpty {
            nsctx.cgContext.saveGState()
            nsctx.cgContext.translateBy(x: 0, y: CGFloat(height))
            nsctx.cgContext.scaleBy(x: 1, y: -1)
            nsctx.cgContext.translateBy(x: -minX, y: -minY)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: nsctx.cgContext, flipped: true)
            for annotation in annotations {
                annotation.draw(scale: 1)
            }
            NSGraphicsContext.restoreGraphicsState()
            nsctx.cgContext.restoreGState()
        }
        NSGraphicsContext.restoreGraphicsState()

        let output = NSImage(size: NSSize(width: CGFloat(width), height: CGFloat(height)))
        output.addRepresentation(rep)
        var outRect = NSRect(origin: .zero, size: output.size)
        return output.cgImage(forProposedRect: &outRect, context: nil, hints: nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.imageInterpolation = .high
        for (index, item) in items.enumerated() {
            NSImage(cgImage: item.image, size: item.rect.size).draw(in: item.rect)
            let active = index == dragIndex || index == hoverIndex
            (active ? NSColor.systemTeal : NSColor.white).withAlphaComponent(active ? 0.95 : 0.35)
                .setStroke()
            let box = NSBezierPath(rect: item.rect)
            box.lineWidth = active ? 2 : 1
            box.stroke()
        }

        // 标注画在最上面：画布是左下原点，标注存的是左上原点，翻转后画
        if !annotations.isEmpty || draft != nil {
            NSGraphicsContext.saveGraphicsState()
            let flip = NSAffineTransform()
            flip.translateX(by: 0, yBy: bounds.height)
            flip.scaleX(by: 1, yBy: -1)
            flip.concat()
            for annotation in annotations {
                annotation.draw(scale: 1)
            }
            draft?.draw(scale: 1)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

final class StitchArrangePanel: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let canvas: StitchArrangeView
    private var onDone: ((CGImage?) -> Void)?
    private var toolControl: NSSegmentedControl?
    private var colorWell: NSColorWell?
    private var undoButton: NSButton?
    private var scroll: StitchZoomScrollView!
    private var zoomLabel: NSTextField?
    private var fitScale: CGFloat = 1

    init(images: [CGImage], onDone: @escaping (CGImage?) -> Void) {
        self.canvas = StitchArrangeView(images: images)
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 800)
        let barHeight: CGFloat = 46
        let maxWidth = min(visible.width * 0.8, 1200)
        let maxHeight = min(visible.height * 0.8, 820)
        let width = min(max(canvas.bounds.width + 40, 760), maxWidth)
        let height = min(max(canvas.bounds.height + barHeight + 40, 480), maxHeight)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        super.init()
        self.onDone = onDone

        window.title = "摆好再完成 · 自己拖，不做自动合边"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()

        let scroll = StitchZoomScrollView(
            frame: NSRect(x: 0, y: 0, width: width, height: height - barHeight)
        )
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.05
        scroll.maxMagnification = 4
        scroll.backgroundColor = .windowBackgroundColor
        scroll.drawsBackground = true
        scroll.documentView = canvas

        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        scroll.autoresizingMask = [.width, .height]
        container.addSubview(scroll)

        let bar = NSView(frame: NSRect(x: 0, y: height - barHeight, width: width, height: barHeight))
        bar.autoresizingMask = [.width, .minYMargin]
        container.addSubview(bar)

        let hint = NSTextField(labelWithString: "拖动摆段 · 画笔/文字可直接标注 · 叠压处上层盖下层（越靠后越上）")
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hint.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(hint)

        // 标注工具：和截屏预览同一套（画笔 / 文字），落笔即所见，完成时一起导出
        let toolControl = NSSegmentedControl(
            labels: ["拖动", "画笔", "文字"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(toolChanged(_:))
        )
        toolControl.selectedSegment = 0
        toolControl.segmentStyle = .rounded
        toolControl.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(toolControl)
        self.toolControl = toolControl

        let colorWell = NSColorWell(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        colorWell.color = .systemRed
        colorWell.target = self
        colorWell.action = #selector(colorChanged(_:))
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(colorWell)
        self.colorWell = colorWell

        let undo = NSButton(title: "撤销标注", target: self, action: #selector(undoAnnotationTapped))
        undo.bezelStyle = .rounded
        undo.controlSize = .small
        undo.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(undo)
        self.undoButton = undo

        // 缩放：－ 100% ＋ 适应，和检视窗操作一致
        let zoomLabel = NSTextField(labelWithString: "100%")
        zoomLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoomLabel.textColor = .secondaryLabelColor
        zoomLabel.alignment = .center
        zoomLabel.translatesAutoresizingMaskIntoConstraints = false
        zoomLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        bar.addSubview(zoomLabel)
        self.zoomLabel = zoomLabel

        let zoomOut = NSButton(title: "－", target: self, action: #selector(zoomOutTapped))
        let zoomIn = NSButton(title: "＋", target: self, action: #selector(zoomInTapped))
        let actual = NSButton(title: "1:1", target: self, action: #selector(actualSizeTapped))
        let fit = NSButton(title: "适应", target: self, action: #selector(fitTapped))
        for button in [zoomOut, actual, zoomIn, fit] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = NSFont.systemFont(ofSize: 12)
            button.translatesAutoresizingMaskIntoConstraints = false
            if button === zoomOut || button === zoomIn {
                button.widthAnchor.constraint(equalToConstant: 34).isActive = true
            }
            bar.addSubview(button)
        }

        let done = NSButton(title: "完成", target: self, action: #selector(finishTapped))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(done)

        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelTapped))
        cancel.bezelStyle = .rounded
        cancel.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(cancel)

        NSLayoutConstraint.activate([
            toolControl.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            toolControl.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            colorWell.leadingAnchor.constraint(equalTo: toolControl.trailingAnchor, constant: 8),
            colorWell.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            colorWell.widthAnchor.constraint(equalToConstant: 22),
            colorWell.heightAnchor.constraint(equalToConstant: 22),
            undo.leadingAnchor.constraint(equalTo: colorWell.trailingAnchor, constant: 8),
            undo.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            hint.leadingAnchor.constraint(equalTo: undo.trailingAnchor, constant: 12),
            hint.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            // 缩放组贴右侧按钮之前
            fit.trailingAnchor.constraint(equalTo: cancel.leadingAnchor, constant: -10),
            fit.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            zoomIn.trailingAnchor.constraint(equalTo: fit.leadingAnchor, constant: -6),
            zoomIn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            zoomLabel.trailingAnchor.constraint(equalTo: zoomIn.leadingAnchor, constant: -6),
            zoomLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            actual.trailingAnchor.constraint(equalTo: zoomLabel.leadingAnchor, constant: -6),
            actual.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            zoomOut.trailingAnchor.constraint(equalTo: actual.leadingAnchor, constant: -6),
            zoomOut.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            cancel.trailingAnchor.constraint(equalTo: done.leadingAnchor, constant: -8),
            done.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            done.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            cancel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            hint.trailingAnchor.constraint(lessThanOrEqualTo: zoomOut.leadingAnchor, constant: -10),
        ])

        window.contentView = container
        self.scroll = scroll
        recomputeFit(scroll)
        scroll.magnification = fitScale
        scroll.onMagnify = { [weak self] in
            guard let self else { return }
            self.recomputeFit(scroll)
            self.updateZoomLabel()
        }
        updateZoomLabel()
    }

    private func recomputeFit(_ scroll: StitchZoomScrollView) {
        let viewport = scroll.contentView.bounds.size
        guard viewport.width > 1, viewport.height > 1 else { return }
        let fit = min(
            viewport.width / max(canvas.bounds.width, 1),
            viewport.height / max(canvas.bounds.height, 1)
        )
        fitScale = max(0.05, min(fit, 1))
    }

    private func updateZoomLabel() {
        zoomLabel?.stringValue = "\(Int((scroll.magnification * 100).rounded()))%"
    }

    private func setScale(_ value: CGFloat) {
        // 走 scroll.zoom(around:)，鼠标不指向某点时以可视区中心为准，缩放不跑偏
        let target = min(scroll.maxMagnification, max(scroll.minMagnification, value))
        guard abs(target - scroll.magnification) > 0.001 else { return }
        let factor = target / max(scroll.magnification, 0.0001)
        let center = NSPoint(
            x: scroll.contentView.bounds.width / 2,
            y: scroll.contentView.bounds.height / 2
        )
        scroll.zoom(by: factor, around: center)
        updateZoomLabel()
    }

    @objc private func zoomInTapped() { setScale(scroll.magnification * 1.25) }
    @objc private func zoomOutTapped() { setScale(scroll.magnification / 1.25) }
    @objc private func actualSizeTapped() { setScale(1) }
    @objc private func fitTapped() {
        recomputeFit(scroll)
        setScale(fitScale)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.recomputeFit(self.scroll)
            self.setScale(self.fitScale)
            self.window.makeFirstResponder(self.canvas)
        }
    }

    func close() {
        onDone = nil
        window.delegate = nil
        window.orderOut(nil)
        window.close()
    }

    @objc private func toolChanged(_ sender: NSSegmentedControl) {
        canvas.annotateTool = StitchArrangeView.AnnotateTool(rawValue: sender.selectedSegment) ?? .drag
        // 切到标注模式后让画布拿到键盘焦点，文字输入才顺手
        window.makeFirstResponder(canvas)
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        canvas.strokeColor = sender.color
    }

    @objc private func undoAnnotationTapped() {
        canvas.undoLastAnnotation()
    }

    @objc private func finishTapped() {
        let composed = canvas.compose()
        let callback = onDone
        close()
        callback?(composed)
    }

    @objc private func cancelTapped() {
        let callback = onDone
        close()
        callback?(nil)
    }

    func windowWillClose(_ notification: Notification) {
        StitchArrange.close()
    }

    var debugCanvas: StitchArrangeView { canvas }
}
