// 桌面宠物与球内小动物的壳侧控制器。
//
// 职责边界（开发文档 §9）：
// - core 管状态机与姿态；这里只做窗口、命中轮询、坐标换算、菜单、系统通知。
// - **一个 Timer、一次 tick**：宠物与球共用 `frameTick` 的心跳，绝不单独起渲染 timer，
//   否则 `Core.elapsed` 会被双倍累加（云、雨、动物呼吸全错位）。
//
// 关键事实（开发文档 §6.1）：AppKit 在 `mouseDown` 时把整段 dragged/up 派给按下所在窗口。
// 所以"球内拖出"整段手势都归球窗，宠窗只跟着摆位——**不需要跨窗口转发事件**。

import AppKit
import Metal
import QuartzCore

/// 宠窗边长（pt）。固定不 resize，只建一次 surface，避免拖拽时黑闪。
// 鹿/牛在球外要再放大 50%（64 * 1.3 * 1.5 = 124.8pt），96pt 的窗会切头，
// 所以整窗放大到 160pt；anchor/origin 按 96/160 等比缩，脚底相对位置保持不变。
private let petWindowSize: CGFloat = 160
/// 脚底锚点在窗口内的位置（比例）：水平居中，距底 18%。
private let petAnchorX: CGFloat = 0.5
// 猫舍身：模型脚底在贴图里约 0.10 处（离屏实测），desk_pos 语义是"脚底"，
// 所以面板原点要按脚底对齐，否则沿窗口上边框走时会陷进窗口 ~7.5pt。
private let petAnchorY: CGFloat = 0.06 // 0.10 × (96/160)，配合窗口放大

/// 宠物窗的内容视图：持 CAMetalLayer，并把鼠标事件交给控制器。
final class PetContentView: NSView {
    let metalLayer = CAMetalLayer()
    weak var controller: PetController?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = false
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.frame = bounds
        layer = metalLayer
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        metalLayer.frame = bounds
        if let scale = window?.backingScaleFactor {
            metalLayer.contentsScale = scale
        }
    }

    override func mouseDown(with event: NSEvent) {
        controller?.petMouseDown()
    }

    override func mouseDragged(with event: NSEvent) {
        controller?.petMouseDragged()
    }

    override func mouseUp(with event: NSEvent) {
        controller?.petMouseUp()
    }

    override func rightMouseDown(with event: NSEvent) {
        controller?.showPetMenu()
    }
}

final class PetController: NSObject, NSMenuDelegate {
    private let shellProvider: () -> OpaquePointer?
    private weak var ballWindow: NSWindow?

    private var panel: NSPanel?
    private var content: PetContentView?
    private var view: OpaquePointer?
    private var hitTimer: Timer?
    private var scanTimer: Timer?

    /// 桌面段拖动中（手势由宠窗拥有）。
    private var dragging = false
    /// 本次球内手势已交接出球，后续 dragged 只跟随、不再判定。
    private var detached = false
    /// 指针上一帧是否停在宠物身上（只在这条边沿上报悬停交互）。
    private var hovered = false

    private var enabled = true
    /// 引导页等场景下整体压住宠物：不渲染、不显示、不接受交互。
    private var suppressed = false
    /// 性能优先模式：整只宠物停掉（不扫描窗口、不渲染、不交互）。
    private var perfMode = false
    private var lastFromRight: Int32 = -99
    /// 环境变量只读一次：`ProcessInfo.environment` 每次访问都要现拼一份字典，
    /// 而它在 `positionPanel` 里是**每帧**被问到的。
    private lazy var debugLog: Bool = ProcessInfo.processInfo.environment["DA_PET_LOG"] != nil
    private var scalePt: CGFloat = 64
    private var frameParity = 0
    private var lastStateCode: UInt32 = 0
    private var menu: NSMenu?
    private var toggleItem: NSMenuItem?

    init(shell: @escaping () -> OpaquePointer?, ballWindow: NSWindow?) {
        self.shellProvider = shell
        self.ballWindow = ballWindow
        super.init()
    }

    // MARK: - 生命周期

    /// 引导页打开 / 关闭时调用：压住宠物，结束后按核心状态自然恢复。
    func setSuppressed(_ value: Bool) {
        guard suppressed != value else { return }
        suppressed = value
        if value {
            panel?.orderOut(nil)
            dragging = false
            detached = false
            hovered = false
        }
    }

    /// 启动：只在需要时建面板（懒创建）。`DA_PET=0` 时全程不建。
    func start() {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["DA_PET"], raw == "0" {
            enabled = false
        }
        // 尺寸：短边 ≤900pt 的屏幕自动降到 48，避免小屏上宠物显得过大。
        let shortSide = NSScreen.screens.map { min($0.frame.width, $0.frame.height) }.min() ?? 1080
        scalePt = shortSide <= 900 ? 48 : 64
        if let raw = env["DA_PET_SCALE"], let v = Double(raw), v >= 32, v <= 96 {
            scalePt = CGFloat(v)
        }
        if let shell = shellProvider() {
            da_pet_set_enabled(shell, enabled ? 1 : 0)
            da_pet_set_scale(shell, UInt32(scalePt))
        }
        // 调试钩子：`DA_PET_DESK=1200,300` 启动即把动物放到桌面指定点（验收/回归用，
        // 省得手拖）。坐标是 AppKit 全局 pt（左下原点）。
        if let raw = env["DA_PET_DESK"] {
            let parts = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count == 2, let shell = shellProvider(), warmUp() {
                da_pet_detach(shell, Float(parts[0]), Float(parts[1]))
                _ = da_pet_follow(shell, Float(parts[0]), Float(parts[1]))
                showPanelIfNeeded()
                positionPanel()
                _ = da_pet_view_render(shell, view)
                NSLog("pet: DA_PET_DESK 落位 (%.0f, %.0f)", parts[0], parts[1])
            }
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
    }

    func shutdown() {
        hitTimer?.invalidate()
        scanTimer?.invalidate()
        hitTimer = nil
        scanTimer = nil
        // 顺序要求：先释放 wgpu view/surface，再让面板与 layer 走人。
        if let view {
            da_pet_view_free(view)
            self.view = nil
        }
        panel?.orderOut(nil)
        panel = nil
        content = nil
    }

    @objc private func screensChanged() {
        guard let shell = shellProvider() else { return }
        // 只重算尺寸与摆位；靠屏参数变化时 core 里若在桌面会自己钳制/回球。
        let shortSide = NSScreen.screens.map { min($0.frame.width, $0.frame.height) }.min() ?? 1080
        let next: CGFloat = scalePt <= 48 ? 48 : (shortSide <= 900 ? 48 : 64)
        if next != scalePt {
            scalePt = next
            da_pet_set_scale(shell, UInt32(scalePt))
        }
    }

    /// 懒创建：首次拖出前不建 panel / layer / surface。预算 150ms。
    @discardableResult
    private func warmUp() -> Bool {
        if panel != nil, view != nil { return true }
        guard let shell = shellProvider() else { return false }

        let rect = NSRect(x: 0, y: 0, width: petWindowSize, height: petWindowSize)
        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let content = PetContentView(frame: rect)
        content.controller = self
        panel.contentView = content

        let backing = panel.backingScaleFactor
        let px = UInt32((petWindowSize * backing).rounded())
        let layerPtr = Unmanaged.passUnretained(content.metalLayer).toOpaque()
        guard let view = da_pet_view_new(shell, layerPtr, px, px, Float(backing)) else {
            NSLog("pet: da_pet_view_new 失败，本次交接回滚")
            return false
        }

        self.panel = panel
        self.content = content
        self.view = view
        startTimers()
        return true
    }

    private func startTimers() {
        guard hitTimer == nil else { return }
        // 16ms 命中轮询：只决定 ignoresMouseEvents（穿透/交互）。
        let hit = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.pollHit()
        }
        hit.tolerance = 0.004
        RunLoop.main.add(hit, forMode: .common)
        hitTimer = hit

        // 1s 扫一次窗口，给"游到窗口边上"当目标。
        // 1s→2s：窗口边缘对"游过去"的目标不敏感，2 秒够用，顺便少一半唤醒。
        let scan = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.pushCandidates()
        }
        scan.tolerance = 0.5
        RunLoop.main.add(scan, forMode: .common)
        scanTimer = scan
        pushCandidates()
    }

    /// 性能优先模式开/关：开时把宠物整体收起来，不留后台扫描与渲染。
    func setPerfMode(_ on: Bool) {
        guard perfMode != on else { return }
        perfMode = on
        if on {
            panel?.orderOut(nil)
            dragging = false
            detached = false
            hovered = false
        }
    }

    /// 宠物窗此刻是否在显示：球被遮挡时，只要它还在桌面上就不能停主循环。
    var needsFrames: Bool {
        guard enabled, !suppressed, !perfMode else { return false }
        return panel?.isVisible ?? false
    }

    private func pushCandidates() {
        // 宠物被收起来时（引导、手动隐藏、性能档）就不再枚举全系统窗口：
        // 看得见才有意义，看不见每秒扫一次纯属浪费唤醒。
        guard enabled, !perfMode, let panel, panel.isVisible,
              let shell = shellProvider() else { return }
        // 调试钩子：量"每秒一次全窗口枚举"到底值多少。
        if ProcessInfo.processInfo.environment["DA_PET_NOSCAN"] == "1" { return }
        var rects = WindowScanner.candidates(excluding: ProcessInfo.processInfo.processIdentifier)
        // 联调：`DA_PET_FAKE_WIN="x,y,w,h"` 指定一个假窗口，免得受"看不到别的窗口"影响
        if let spec = ProcessInfo.processInfo.environment["DA_PET_FAKE_WIN"] {
            let v = spec.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if v.count == 4 {
                rects = [CGRect(x: v[0], y: v[1], width: v[2], height: v[3])]
            }
        }
        if debugLog {
            NSLog("pet scan: %d candidates", rects.count)
        }
        let packed = WindowScanner.pack(rects)
        if packed.isEmpty {
            da_pet_set_candidates(shell, nil, 0)
        } else {
            packed.withUnsafeBufferPointer { buf in
                da_pet_set_candidates(shell, buf.baseAddress, UInt32(buf.count / 4))
            }
        }
    }

    // MARK: - 每帧

    /// 由 `AppDelegate.frameTick` 调用，与球共用同一个 dt。
    func tick(dtMs: UInt32) {
        guard enabled, let shell = shellProvider() else { return }
        if perfMode {
            if let panel, panel.isVisible { panel.orderOut(nil) }
            return
        }
        if suppressed {
            if let panel, panel.isVisible { panel.orderOut(nil) }
            return
        }

        // 球心与半径：core 用它做"吸附回家"和漫游目标。
        if let window = ballWindow {
            let f = window.frame
            da_pet_set_ball(shell, Float(f.midX), Float(f.midY), Float(f.width / 2.0))
            // 屏幕尺寸：漫游要往"球反方向的底角"走
            if let scr = window.screen ?? NSScreen.screens.first {
                da_pet_set_screen(shell, Float(scr.frame.width), Float(scr.frame.height))
            }
            // 入场方向跟随球在屏幕的左右位置：球在右半边就从右边入场、向左走。
            if let scr = window.screen ?? NSScreen.main {
                let fromRight: Int32 = f.midX > scr.frame.midX ? 1 : 0
                if fromRight != lastFromRight {
                    lastFromRight = fromRight
                    da_pet_set_side(shell, fromRight)
                }
            }
        }

        let state = da_pet_state(shell)
        lastStateCode = state
        let onDesk = state == 5 || state == 6 || state == 7 || state == 8
            || state == 9 || state == 10 || state == 11

        if onDesk {
            if warmUp() {
                showPanelIfNeeded()
                positionPanel()
                frameParity = (frameParity + 1) % 2
                // 待机时降到 15fps：奇数帧跳过，画面保留上一帧。
                let animating = da_pet_need_frame(shell) != 0
                if animating || frameParity == 0 {
                    _ = da_pet_view_render(shell, view)
                }
            }
        } else if let panel, panel.isVisible {
            panel.orderOut(nil)
            dragging = false
            detached = false
        }
    }

    private func showPanelIfNeeded() {
        guard let panel else { return }
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private var logTick = 0

    private func positionPanel() {
        guard let panel, let shell = shellProvider() else { return }
        var xy: [Float] = [0, 0]
        guard da_pet_pos(shell, &xy) != 0 else { return }
        let origin = NSPoint(
            x: CGFloat(xy[0]) - petWindowSize * petAnchorX,
            y: CGFloat(xy[1]) - petWindowSize * petAnchorY
        )
        if abs(panel.frame.origin.x - origin.x) > 0.2 || abs(panel.frame.origin.y - origin.y) > 0.2 {
            panel.setFrameOrigin(origin)
        }
        if debugLog, logTick % 60 == 0 {
            NSLog("[panel] pos=(%.0f,%.0f) origin=(%.0f,%.0f) size=%.0f screen=%@",
                  xy[0], xy[1], origin.x, origin.y, petWindowSize, NSScreen.screens.first?.frame.debugDescription ?? "-")
        }
        logTick &+= 1
    }

    /// 命中轮询：指针在宠物身上就关掉穿透，否则打开（事件落到下层真实窗口）。
    private func pollHit() {
        guard let panel, panel.isVisible, !dragging, let shell = shellProvider() else { return }
        let mouse = NSEvent.mouseLocation
        let hit = da_pet_hit(shell, Float(mouse.x), Float(mouse.y)) != 0
        if panel.ignoresMouseEvents == hit {
            panel.ignoresMouseEvents = !hit
        }
        // 悬停交互：只在进出那一下通知，免得每帧都喂
        if hovered != hit {
            hovered = hit
            da_pet_hover(shell, hit ? 1 : 0)
        }
    }

    // MARK: - 桌面交互

    fileprivate func petMouseDown() {
        guard let shell = shellProvider() else { return }
        let mouse = NSEvent.mouseLocation
        // 同步再判一次：不依赖上一帧轮询，避免"看见却点不到"。
        if da_pet_hit(shell, Float(mouse.x), Float(mouse.y)) == 0 {
            panel?.ignoresMouseEvents = true
            return
        }
        if da_pet_begin_drag(shell, Float(mouse.x), Float(mouse.y)) != 0 {
            dragging = true
        }
    }

    fileprivate func petMouseDragged() {
        guard dragging, let shell = shellProvider() else { return }
        let mouse = NSEvent.mouseLocation
        da_pet_drag(shell, Float(mouse.x), Float(mouse.y))
        positionPanel()
    }

    fileprivate func petMouseUp() {
        guard let shell = shellProvider() else { return }
        let mouse = NSEvent.mouseLocation
        if dragging {
            da_pet_end_drag(shell, Float(mouse.x), Float(mouse.y), 0)
            dragging = false
        }
        // mouseUp 后立刻恢复轮询语义
        panel?.ignoresMouseEvents = false
        pollHit()
    }

    fileprivate func showPetMenu() {
        guard let event = NSApp.currentEvent, let content else { return }
        let menu = NSMenu()
        menu.addItem(withTitle: "让它回家", action: #selector(menuGoHome), keyEquivalent: "").target = self
        menu.addItem(withTitle: "藏起来 1 小时", action: #selector(menuHide), keyEquivalent: "").target = self
        menu.addItem(withTitle: "换一只", action: #selector(menuNextKind), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "关闭小动物", action: #selector(menuDisable), keyEquivalent: "").target = self
        NSMenu.popUpContextMenu(menu, with: event, for: content)
    }

    @objc private func menuGoHome() {
        guard let shell = shellProvider() else { return }
        da_pet_go_home(shell)
    }

    @objc private func menuHide() {
        guard let shell = shellProvider() else { return }
        da_pet_hide(shell)
        panel?.orderOut(nil)
    }

    @objc private func menuNextKind() {
        guard let shell = shellProvider() else { return }
        da_pet_cycle_kind(shell)
    }

    @objc private func menuDisable() {
        setEnabled(false)
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        guard let shell = shellProvider() else { return }
        da_pet_set_enabled(shell, on ? 1 : 0)
        if !on {
            panel?.orderOut(nil)
        }
        toggleItem?.title = on ? "关闭小动物" : "打开小动物"
    }

    // MARK: - 球内交互（由 BallView 转发）

    /// 球内按下：命中动物则吃下这次手势（壳不要再拖窗口）。
    func ballMouseDown(_ screen: NSPoint) -> Bool {
        guard enabled, let shell = shellProvider(), let window = ballWindow else { return false }
        guard let q = screenToQ(screen, ball: window.frame) else { return false }
        guard da_pet_ball_hit(shell, q.0, q.1) != 0 else { return false }
        if debugLog { NSLog("pet: ballMouseDown at %@", NSStringFromPoint(screen)) }
        detached = false
        return da_pet_ball_begin_drag(shell, q.0, q.1) != 0
    }

    /// 球内拖动：越过阈值就交接出球（宠窗此时才创建）。
    func ballMouseDragged(_ screen: NSPoint) {
        guard let shell = shellProvider(), let window = ballWindow else { return }
        if detached {
            _ = da_pet_follow(shell, Float(screen.x), Float(screen.y))
            positionPanel()
            return
        }
        guard let q = screenToQ(screen, ball: window.frame) else { return }
        if da_pet_drag_ball(shell, q.0, q.1) != 0 {
            da_pet_detach(shell, Float(screen.x), Float(screen.y))
            detached = true
            if warmUp() {
                showPanelIfNeeded()
                positionPanel()
                _ = da_pet_view_render(shell, view)
            }
        }
    }

    /// 球内松手。`attached` 交给 core 的 Detaching 结束判定（落在球内会自动吸附回去）。
    func ballMouseUp(_ screen: NSPoint) {
        guard let shell = shellProvider() else { return }
        if detached {
            _ = da_pet_follow(shell, Float(screen.x), Float(screen.y))
            detached = false
        } else {
            da_pet_cancel_drag(shell)
        }
    }

    /// 球内点一下（没拖动）：动物做一次反应动作。
    func ballClick() {
        guard enabled, let shell = shellProvider() else { return }
        let mouse = NSEvent.mouseLocation
        guard let window = ballWindow, let q = screenToQ(mouse, ball: window.frame) else { return }
        guard da_pet_ball_hit(shell, q.0, q.1) != 0 else { return }
        da_pet_click(shell)
    }

    // MARK: - 坐标

    /// 屏幕 pt → 球归一化 q（[-1,1]，y 向上）。球是正方形窗口，半径 = 半宽。
    private func screenToQ(_ p: NSPoint, ball: NSRect) -> (Float, Float)? {
        guard ball.width > 0 else { return nil }
        let radius = ball.width / 2.0
        let qx = (p.x - ball.midX) / radius
        let qy = (p.y - ball.midY) / radius
        return (Float(qx), Float(qy))
    }

    // MARK: - 菜单

    /// 在状态栏菜单里挂"小动物"子菜单（幂等：重复调用不会重复添加）。
    func attachMenuItems(to menu: NSMenu) {
        if self.menu != nil { return }
        let submenu = NSMenu()
        let item = NSMenuItem(title: "小动物", action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)

        let goHome = NSMenuItem(title: "让它回家", action: #selector(menuGoHome), keyEquivalent: "")
        goHome.target = self
        submenu.addItem(goHome)
        let hide = NSMenuItem(title: "藏起来 1 小时", action: #selector(menuHide), keyEquivalent: "")
        hide.target = self
        submenu.addItem(hide)
        let next = NSMenuItem(title: "换一只", action: #selector(menuNextKind), keyEquivalent: "")
        next.target = self
        submenu.addItem(next)
        submenu.addItem(.separator())
        let toggle = NSMenuItem(
            title: enabled ? "关闭小动物" : "打开小动物",
            action: #selector(menuToggleEnabled), keyEquivalent: ""
        )
        toggle.target = self
        submenu.addItem(toggle)

        self.menu = submenu
        self.toggleItem = toggle
    }

    @objc private func menuToggleEnabled() {
        setEnabled(!enabled)
    }
}
