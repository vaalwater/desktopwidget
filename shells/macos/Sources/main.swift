// P0-3 macOS 壳：AppKit 窗口 + 菜单栏 + 把 CAMetalLayer 交给 Rust core 渲染。
//
// 设计约束（DESIGN §9.1）：
// - 壳只做窗口、系统集成、菜单；不写业务逻辑。
// - 透明/置顶/点击穿透/菜单栏退出由壳负责；球体内容全部来自 da-ffi。

import AppKit
import MediaPlayer
import Metal
import QuartzCore
import ServiceManagement
import UserNotifications

private let ballSize: CGFloat = 250
/// 位移超过这个距离就当成拖拽，而不是"点一下"
private let clickSlop: CGFloat = 2.0

/// 持有 CAMetalLayer 的视图。wgpu 会在这个 layer 上建 surface 并自行设置
/// device / pixelFormat / drawableSize（见 wgpu-hal metal/surface.rs）。
final class BallView: NSView {
    let metalLayer = CAMetalLayer()
    /// 点一下（没拖动）时回调：弹菜单
    var onClick: (() -> Void)?
    /// 点在球左右两侧的白色箭头上：-1 = 上一景，+1 = 下一景。
    var onArrow: ((Int) -> Void)?
    /// 球内小动物：按下返回 true 表示这次手势归宠物（不要再拖窗口）。
    var onPetDown: ((NSPoint) -> Bool)?
    var onPetDrag: ((NSPoint) -> Void)?
    var onPetUp: ((NSPoint) -> Void)?
    var onPetClick: ((NSPoint) -> Void)?

    private var petGesture = false
    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?
    private var moved = false
    /// 本次按下落在哪个箭头热区（0 = 不在箭头上）。
    private var arrowZone = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = false
        metalLayer.frame = bounds
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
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

    // MARK: 拖拽 / 点击

    override func mouseDown(with event: NSEvent) {
        let screen = NSEvent.mouseLocation
        // 判定顺序：动物 > 箭头 > 空白（箭头是功能，动物是装饰，但动物在箭头前方）。
        if let onPetDown, onPetDown(screen) {
            petGesture = true
            moved = false
            dragStartMouse = screen
            return
        }
        petGesture = false
        dragStartMouse = screen
        dragStartOrigin = window?.frame.origin
        moved = false
        arrowZone = arrowZoneAt(screen)
    }

    /// 箭头热区：和 shader 里画的位置同口径（球半径归一化后的 q 坐标）。
    /// 箭头画在 q.x = ±0.78、|q.y| < 0.15，这里放宽到 ±0.60 / |q.y| < 0.30 好点。
    private func arrowZoneAt(_ mouse: NSPoint) -> Int {
        guard let window else { return 0 }
        let frame = window.frame
        let radius = frame.width / 2.0
        let qx = (mouse.x - frame.midX) / radius
        let qy = (mouse.y - frame.midY) / radius
        guard qx * qx + qy * qy <= 1.0, abs(qy) < 0.30 else { return 0 }
        if qx < -0.60 { return -1 }
        if qx > 0.60 { return 1 }
        return 0
    }

    override func mouseDragged(with event: NSEvent) {
        if petGesture {
            let screen = NSEvent.mouseLocation
            if let m0 = dragStartMouse,
               abs(screen.x - m0.x) > clickSlop || abs(screen.y - m0.y) > clickSlop {
                moved = true
            }
            onPetDrag?(screen)
            return
        }
        guard let window,
              let m0 = dragStartMouse,
              let origin0 = dragStartOrigin
        else { return }

        let mouse = NSEvent.mouseLocation
        if abs(mouse.x - m0.x) > clickSlop || abs(mouse.y - m0.y) > clickSlop {
            moved = true
        }
        window.setFrameOrigin(
            NSPoint(x: origin0.x + (mouse.x - m0.x), y: origin0.y + (mouse.y - m0.y))
        )
    }

    override func mouseUp(with event: NSEvent) {
        if petGesture {
            let screen = NSEvent.mouseLocation
            onPetUp?(screen)
            // 没位移就是"点一下动物"：交给 core 做反应动作。
            if !moved {
                onPetClick?(screen)
            }
            petGesture = false
            moved = false
            return
        }
        if !moved {
            if arrowZone != 0 {
                onArrow?(arrowZone)
            } else {
                onClick?()
            }
        }
        dragStartMouse = nil
        dragStartOrigin = nil
        arrowZone = 0
    }

    override func rightMouseDown(with event: NSEvent) {
        onClick?()
    }
}

/// 右键菜单里的「左标题 + 右控件」行，标题与控件同一行左右排布。
private let audioRowWidth: CGFloat = 272
private let audioRowHeight: CGFloat = 28

private func makeAudioRowLabel(_ text: String, width: CGFloat) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: 13)
    label.textColor = .labelColor
    // 与 NSMenu 标准项的文字左缘对齐（菜单留了约 22pt 的勾选缩进列）。
    label.frame = NSRect(x: 22, y: 5, width: width, height: 18)
    return label
}

/// 音效大小：左标题，右滑杆。
final class AudioVolumeRow: NSView {
    let slider: NSSlider

    init(title: String = "环境音音量", toolTip: String = "背景音效音量；拉到最左即关闭", value: Double) {
        slider = NSSlider(value: value, minValue: 0, maxValue: 1, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: audioRowWidth, height: audioRowHeight))
        addSubview(makeAudioRowLabel(title, width: 132))
        slider.frame = NSRect(x: 156, y: 4, width: 104, height: 20)
        slider.isContinuous = true
        slider.toolTip = toolTip
        addSubview(slider)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 自定义环境音：左标题，右滑动开关；打开后才显示各路音效设置。
final class CustomAmbienceRow: NSView {
    let toggle = TourSwitch(scale: 0.7)

    init(enabled: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: audioRowWidth, height: audioRowHeight))
        addSubview(makeAudioRowLabel("自定义环境音", width: 132))
        toggle.translatesAutoresizingMaskIntoConstraints = true
        toggle.frame = NSRect(x: 231, y: 5, width: 31, height: 18)
        toggle.state = enabled ? .on : .off
        addSubview(toggle)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 雨/风/水：左标题，右「关/弱/中/强」四个单选小方块 + 可点击的间隔按钮。
/// 菜单里的 NSPopUpButton 抢不到点击，所以这里自绘并自己处理鼠标事件。
final class WeatherAudioRow: NSView {
    private static let intervals = [0, 3, 5, 7, 11, 13, 15, 29, 60]
    private static let levelTitles = ["关", "弱", "中", "强"]

    var onLevelChanged: ((Int) -> Void)?
    var onIntervalChanged: ((Int) -> Void)?

    private let title: String
    private var level: Int
    private var interval: Int

    private let titleRect = NSRect(x: 22, y: 6, width: 44, height: 16)
    private let blockX: CGFloat = 70
    private let blockW: CGFloat = 30
    private let blockGap: CGFloat = 2
    private let intervalRect = NSRect(x: 204, y: 4, width: 64, height: 20)

    init(title: String, level: Int, interval: Int) {
        self.title = title
        self.level = min(max(level, 0), 3)
        self.interval = interval
        super.init(frame: NSRect(x: 0, y: 0, width: audioRowWidth, height: audioRowHeight))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(level: Int, interval: Int) {
        self.level = min(max(level, 0), 3)
        self.interval = interval
        needsDisplay = true
    }

    private func blockRect(_ index: Int) -> NSRect {
        NSRect(x: blockX + CGFloat(index) * (blockW + blockGap), y: 4, width: blockW, height: 20)
    }

    override func draw(_ dirtyRect: NSRect) {
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.labelColor,
        ]
        (title as NSString).draw(in: titleRect, withAttributes: titleAttrs)

        for i in 0..<4 {
            let r = blockRect(i)
            let selected = i == level
            let path = NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4)
            if selected {
                NSColor.controlAccentColor.setFill()
                path.fill()
            } else {
                NSColor.controlBackgroundColor.setFill()
                path.fill()
                NSColor.separatorColor.setStroke()
                path.lineWidth = 1
                path.stroke()
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: selected ? .medium : .regular),
                .foregroundColor: selected ? NSColor.white : NSColor.secondaryLabelColor,
            ]
            let text = Self.levelTitles[i] as NSString
            let size = text.size(withAttributes: attrs)
            text.draw(
                at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2),
                withAttributes: attrs
            )
        }

        let box = NSBezierPath(roundedRect: intervalRect, xRadius: 4, yRadius: 4)
        NSColor.controlBackgroundColor.setFill()
        box.fill()
        NSColor.separatorColor.setStroke()
        box.lineWidth = 1
        box.stroke()
        let label = interval == 0 ? "间隔 0" : "间隔 \(interval)s"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.labelColor,
        ]
        let text = label as NSString
        let size = text.size(withAttributes: attrs)
        text.draw(
            at: NSPoint(x: intervalRect.midX - size.width / 2, y: intervalRect.midY - size.height / 2),
            withAttributes: attrs
        )
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        for i in 0..<4 where blockRect(i).contains(point) {
            level = i
            needsDisplay = true
            onLevelChanged?(i)
            return
        }
        if intervalRect.contains(point) {
            let index = Self.intervals.firstIndex(of: interval) ?? 0
            interval = Self.intervals[(index + 1) % Self.intervals.count]
            needsDisplay = true
            onIntervalChanged?(interval)
        }
    }
}

/// 系统通知的代言人：前台也要显示（不然球在角落里根本没提示），
/// 点一下回到备忘面板。
final class ReminderPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ReminderPresenter()
    var onOpen: ((String) -> Void)?

    func install() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if let ledger = info["ledger"] as? String {
            let open = onOpen
            DispatchQueue.main.async { open?(ledger) }
        } else if (info["open"] as? String) == "transfer" {
            // 新消息通知：点一下把「网上邻居」面板翻出来。
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .daOpenTransferRequested, object: nil)
            }
        }
        completionHandler()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var window: NSWindow!
    private var ballView: BallView!
    private var shell: OpaquePointer?
    /// 菜单里的「备忘…」：有未读改动时改成「备忘（2）…」并标红。
    private var ledgerMenuItem: NSMenuItem?
    private var frameTimer: Timer?
    private var statusItem: NSStatusItem!
    private var settingsPanel: SettingsPanel!
    private var settingsMenuItem: NSMenuItem!
    private var shortcutSettingsMenuItem: NSMenuItem?
    private var pet: PetController?
    /// 性能优先模式（通用设置里可开关）：关宠物、帧率砍半、shader 走省电档。
    private var perfMode = PerfMode.isOn
    /// 基础帧率（`DA_FPS` 可覆盖），交互/动画时用它。
    private var baseHz: Double = 30
    /// 静止帧率：没有悬停、没有宠物动作、没有面板、鼠标也离开一段时间后降到这档。
    private var idleHz: Double = 8
    /// 当前帧定时器实际跑的频率（0 = 没有定时器）。
    private var frameHz: Double = 0
    /// 最后一次"看得见的交互"（指针靠近球 / 点了菜单 / 拖了球）。
    private var lastInteractionAt = Date()
    private var lastMousePos = NSPoint(x: -1, y: -1)
    /// 屏幕休眠、锁屏、App 隐藏时整个帧循环停掉，醒来再重建。
    private var framesSuspended = false
    private var launchAt = Date()
    private var lastActiveReason: String?
    private var screenshot: ScreenshotController!
    private var screenshotHotKeys: ScreenshotHotKeys?
    private var screenRecorder: ScreenRecorderController!
    private var screenRecordingHotKey: ScreenRecordingHotKey?
    private var recordMenuItem: NSMenuItem!
    private var shortcutSettingsWindow: ShortcutSettingsWindowController?
    private var onboarding: OnboardingWindowController?
    private var regionShotItem: NSMenuItem?
    private var longShotItem: NSMenuItem?
    private var stitchShotItem: NSMenuItem?
    private var weatherRows: [WeatherAudioRow] = []
    private var weatherItems: [NSMenuItem] = []
    private var ambienceRow: AudioVolumeRow!
    private var customAmbienceRow: CustomAmbienceRow!
    /// 自定义环境音默认关闭：菜单里不显示各路音效设置。
    private var customAmbienceEnabled = false
    private var musicVolumeRow: AudioVolumeRow!
    private var musicVolume: Float = 1.0
    /// 背景音效音量（0 = 关）。
    private var ambienceVolume: Float = 1.0
    /// 七路天气床（雨/风/水/雷/虫/浪/鸟）各自档位与循环间隔秒数（0 无缝循环）。
    private var weatherLevels: [Int] = Array(repeating: 0, count: 7)
    private var weatherIntervals: [Int] = Array(repeating: 0, count: 7)
    /// 由档位派生：bit0 雨、1 风、2 水、3 雷、4 虫、5 浪、6 鸟。
    private var weatherAudioMask: UInt32 {
        var mask: UInt32 = 0
        for i in 0..<7 where weatherLevels[i] > 0 { mask |= 1 << i }
        return mask
    }
    /// 菜单是否正在显示：滑杆会随菜单布局收到 action，未打开时不采纳，避免自己改自己。
    private var menuIsOpen = false
    private var muteItem: NSMenuItem!
    private var weatherOverlay: WeatherOverlay!
    private var musicOverlay: MusicOverlay!
    /// 上一帧的音乐播放态：只在 false→true 那一下自动关背景音效。
    private var lastMusicPlaying = false
    /// 菜单/Now Playing 只在内容变化时重写，避免 0.5s 轮询空转。
    private var lastMusicSignature = ""
    private var weatherMapPanel: WeatherMapPanel?
    private var transferPanel: TransferPanel?
    private var ledgerPanel: LedgerWindowController?
    private var muted = false
    private var musicItem: NSMenuItem!
    private var repeatOneItem: NSMenuItem!
    /// 单曲循环：开启时不计入「自然衰老」播放统计。
    private var repeatOne = false
    /// 手选播放氛围：0 自动 / 1 专注 / 2 放松 / 3 入睡。
    private var musicMood = 0
    private var musicMoodItems: [NSMenuItem] = []
    private var musicPrevItem: NSMenuItem!
    private var musicNextItem: NSMenuItem!
    private var musicControlRoot: NSMenuItem!
    private var musicCreditItem: NSMenuItem!
    private var musicTimer: Timer?
    private var remoteCommandsInstalled = false
    private var lastFrame = DispatchTime.now()
    private var hidden = false
    /// Core / 音频的暂停态只在变化时推给 C 侧，避免每帧写 FFI。
    private var lastCorePaused = false
    private var firstFrameLogged = false
    /// 上一次的命中结果，避免每 120ms 都往 core 里推一次相同的值
    private var lastOverBall: Bool?
    /// 当前景色（0 山地湖 1 沙漠 2 海洋 3 小岛 4 乡村 5 城市）。
    private var scene: UInt32 = 0
    /// 箭头悬停强度（0 无 / 1 球内 / 2 箭头热区），逐帧平滑后推给 core。
    private var hoverValue: Float = 0
    private var lastHoverSent: Float = -1
    /// 备忘收件箱的轮询定时器。
    ///
    /// 以前挂在帧循环里：球被别的窗口盖住 / 浮球隐藏时 `frameTick` 直接 return，
    /// 收件箱就没人来取，攒到 64 帧开始丢最旧的——后台放一会儿再回来就少同步。
    /// 现在独立成 App 级 Timer，跟渲染暂停、窗口可见性都无关。
    private var ledgerTimer: Timer?
    private var reminderTimer: Timer?

    /// 内核日志也写一份到盘上：mac 端以前只有 stderr，出了问题只能靠猜。
    /// `~/Library/Logs/仔坞Docklet/da-core.log`，超过 4MB 自动轮转一份 `.1`。
    private func startLogFile() {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/仔坞Docklet", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        da_log_set_file(base.appendingPathComponent("da-core.log").path)
        da_log_set_timezone_offset(8 * 3600)
    }

    /// 菜单栏 App 默认只有一条应用菜单，没有「编辑」一项，于是所有文本框里
    /// ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z 都不起作用。补上一条标准编辑菜单。
    private func installEditMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "关于 仔坞Docklet",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "退出 仔坞Docklet",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installEditMenu()
        startLogFile()
        // 首次启动（或 DA_ONBOARDING=1 的回归）直接走引导：建窗时就不要把球闪出来。
        let startWithOnboarding = needsOnboarding()
        buildStatusItem()
        buildWindow(showBall: !startWithOnboarding)
        announceBuild()
        guard startShell() else { return }
        startReminderWatch()
        // 先让帧循环跑起来，再注册媒体键；MediaPlayer 初始化不应阻塞渲染。
        startTimers()
        setupRenderSuspendObservers()
        // 回归钩子：`DA_SUSPEND_TEST=50` 在第 50 秒模拟一次"不可见"停渲，
        // 15 秒后恢复，用来量停渲期间到底还剩多少 CPU。
        if let raw = ProcessInfo.processInfo.environment["DA_SUSPEND_TEST"], let at = Double(raw) {
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
                self?.suspendRendering("测试钩子")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + at + 15) { [weak self] in
                self?.resumeRendering("测试钩子")
            }
        }
        pet = PetController(shell: { [weak self] in self?.shell }, ballWindow: window)
        pet?.start()
        pet?.setPerfMode(perfMode)
        NotificationCenter.default.addObserver(
            forName: PerfMode.didChange, object: nil, queue: .main
        ) { [weak self] _ in self?.perfModeChanged() }
        startWeather()
        // 调试钩子：`DA_OPEN_TRANSFER=1` 启动后直接打开网上邻居页（UI 回归用）。
        if ProcessInfo.processInfo.environment["DA_OPEN_TRANSFER"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.openTransfer()
            }
        }
        // 调试钩子：`DA_OPEN_SETTINGS=1` 启动后直接打开设置面板（UI 回归用）。
        if ProcessInfo.processInfo.environment["DA_OPEN_SETTINGS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.openSettings()
            }
        }
        setupScreenshot()
        setupScreenRecorder()
        // 调试钩子：`DA_SHORTCUTS=1` 启动即打开快捷键设置页（UI 回归用）。
        if ProcessInfo.processInfo.environment["DA_SHORTCUTS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.openShortcutSettings()
            }
        }
        // 调试钩子：`DA_MENU_DUMP=1` 打印菜单结构并自测雨/风/水开关（回归用）。
        let dumpEnv = ProcessInfo.processInfo.environment["DA_MENU_DUMP"]
        if dumpEnv != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, let menu = self.statusItem?.menu else { return }
                for item in menu.items {
                    let state = item.state == .on ? "on" : "off"
                    let kind = item.view == nil ? "item" : "view"
                    NSLog("menu: [%@] %@ state=%@ enabled=%d key=%@ mask=%lu", kind, item.title, state, item.isEnabled ? 1 : 0, item.keyEquivalent, item.keyEquivalentModifierMask.rawValue)
                    if let submenu = item.submenu {
                        for child in submenu.items {
                            let childState = child.state == .on ? "on" : "off"
                            NSLog("menu:   └ %@ state=%@", child.title, childState)
                        }
                    }
                }
                NSLog("menu: 自测雨声档位")
                let savedLevel = self.weatherLevels[0]
                self.toggleRainAudio()
                NSLog("menu: mask=%d 雨声档位=%ld", self.weatherAudioMask, self.weatherLevels[0])
                self.toggleRainAudio()
                self.weatherLevels[0] = savedLevel
                self.applyAudioSettings(self.shell!)
                self.saveAudioSettings()
                NSLog("menu: 复位 mask=%d", self.weatherAudioMask)
            }
        }
        if ProcessInfo.processInfo.environment["DA_MAP_DEBUG"] != nil {
            NSLog("da-map-debug: auto open scheduled")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                NSLog("da-map-debug: auto open fire")
                self?.openWeatherMap()
            }
        }
        refreshMusic()
        setupRemoteCommands()
        // 调试钩子：`DA_MUSIC=1` 启动即开始播放（截图回归 / 验收球面音乐行用）。
        if ProcessInfo.processInfo.environment["DA_MUSIC"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.toggleMusic()
            }
        }
        // 调试钩子：`DA_MUSIC_PAUSE_AFTER=3` 启动 N 秒后按一次播放/暂停（验证暂停不被后台加载顶开）。
        if let raw = ProcessInfo.processInfo.environment["DA_MUSIC_PAUSE_AFTER"],
           let after = Double(raw) {
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
                self?.toggleMusic()
            }
        }
        // 调试钩子：`DA_MUSIC_MOOD=1` 播放中切氛围（验证 reload 立即换一批）。
        if let raw = ProcessInfo.processInfo.environment["DA_MUSIC_MOOD"], let mood = Int(raw) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                self?.applyMusicMood(mood, reloadIfPlaying: true)
            }
        }
        // 调试钩子：`DA_MENU=1` 启动即弹出右键菜单（截图回归用）。
        if let raw = ProcessInfo.processInfo.environment["DA_MENU"], raw != "0" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                self?.popUpMenu()
            }
        }
        // 调试钩子：`DA_SETTINGS=1` 启动即打开设置面板（截图回归用，避免手点菜单）。
        if ProcessInfo.processInfo.environment["DA_SETTINGS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.openSettings()
            }
        }
        // 首次启动：显示引导页（期间悬浮球隐藏）；完成或已走过引导就直接进球。
        if startWithOnboarding {
            showOnboarding()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard let shell else { return }
        _ = da_transfer_start(shell)
        _ = da_transfer_announce(shell)
        applyPowerPolicy()
    }

    /// 通用设置里「性能优先」被拨动：立即生效，不用重启。
    private func perfModeChanged() {
        perfMode = PerfMode.isOn
        pet?.setPerfMode(perfMode)
        applyPowerPolicy()
        // 恢复时让宠物重新出场，否则要等下一个漫游周期。
        if !perfMode, let shell { da_pet_show(shell) }
        NSLog("DesktopAssistant: perf mode = \(perfMode)")
    }

    /// 省电档：热节流或低电量时让 shader 降质量（云层少两级 FBM、粒子减到六成）。
    /// `DA_LOWPOWER=1|0` 可强制，用于视觉回归对比。
    private func applyPowerPolicy() {
        guard let shell else { return }
        let info = ProcessInfo.processInfo
        let forced = ProcessInfo.processInfo.environment["DA_LOWPOWER"]
            .flatMap { Int32($0) }
        let on: Bool
        switch forced {
        case 1?: on = true
        case 0?: on = false
        default:
            let hot = info.thermalState == .serious || info.thermalState == .critical
            // 性能优先也走同一条降级路径：云层 octave 降、粒子减到六成。
            on = hot || info.isLowPowerModeEnabled || perfMode
        }
        da_shell_set_low_power(shell, on)
        NSLog("DesktopAssistant: low power = \(on) (thermal=\(info.thermalState.rawValue), forced=\(forced.map(String.init) ?? "-"))")
    }

    func applicationWillTerminate(_ notification: Notification) {
        frameTimer?.invalidate()
        musicTimer?.invalidate()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        pet?.shutdown()
        pet = nil
        if let shell {
            da_shell_free(shell)
            self.shell = nil
        }
    }

    // MARK: - 窗口

    private func buildWindow(showBall: Bool = true) {
        let frame = NSRect(x: 0, y: 0, width: ballSize, height: ballSize)
        window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.collectionBehavior = [
            .canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary,
        ]
        window.ignoresMouseEvents = true

        ballView = BallView(frame: frame)
        ballView.onClick = { [weak self] in self?.popUpMenu() }
        ballView.onArrow = { [weak self] step in self?.stepScene(step) }
        ballView.onPetDown = { [weak self] p in self?.pet?.ballMouseDown(p) ?? false }
        ballView.onPetDrag = { [weak self] p in self?.pet?.ballMouseDragged(p) }
        ballView.onPetUp = { [weak self] p in self?.pet?.ballMouseUp(p) }
        ballView.onPetClick = { [weak self] p in self?.pet?.ballClick() }
        window.contentView = ballView

        weatherOverlay = WeatherOverlay(frame: frame)
        weatherOverlay.onWeatherTap = { [weak self] in self?.openWeatherMap() }
        ballView.addSubview(weatherOverlay)

        musicOverlay = MusicOverlay(frame: frame)
        musicOverlay.onPrev = { [weak self] in self?.prevMusic() }
        musicOverlay.onPlayPause = { [weak self] in self?.toggleMusic() }
        musicOverlay.onNext = { [weak self] in self?.nextMusic() }
        ballView.addSubview(musicOverlay)

        placeWindowTopRight()
        if showBall {
            window.orderFrontRegardless()
        }
        window.displayIfNeeded()
        ballView.layoutSubtreeIfNeeded()
    }

    /// 贴到当前屏幕右上角，留 40pt 边距（菜单栏不在 visibleFrame 里，不会撞上）。
    private func placeWindowTopRight() {
        window.setFrame(topRightBallFrame(), display: false)
    }

    /// 悬浮球的最终落点（屏幕坐标）。
    private func topRightBallFrame() -> NSRect {
        let screen = window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else {
            return NSRect(x: 0, y: 0, width: ballSize, height: ballSize)
        }
        return NSRect(
            x: visible.maxX - ballSize - 40,
            y: visible.maxY - ballSize - 40,
            width: ballSize,
            height: ballSize
        )
    }

    private func startShell() -> Bool {
        let scale = window.backingScaleFactor
        let pixelWidth = UInt32(max(1, (ballSize * scale).rounded()))
        let pixelHeight = pixelWidth
        let layerPtr = Unmanaged.passUnretained(ballView.metalLayer).toOpaque()

        guard let newShell = da_shell_new(layerPtr, pixelWidth, pixelHeight) else {
            let alert = NSAlert()
            alert.messageText = "渲染层初始化失败"
            alert.informativeText = "da_shell_new 返回空指针，请查看终端 stderr。"
            alert.runModal()
            NSApp.terminate(nil)
            return false
        }
        shell = newShell
        applyPowerPolicy()
        // 热节流 / 低电量变化时重新评估省电档（合盖外接显示照样会烫）。
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.applyPowerPolicy() }
        NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in self?.applyPowerPolicy() }
        // 设备 id 由本机身份公钥派生，必须在互传服务启动之前交给 core。
        _ = DLCrypto.deviceIDHex().withCString { da_shell_set_device_id(newShell, $0) }
        // 设备名同理：备忘里每一行都记着「谁改的」，而这个名字以前只有用户
        // 手动去设置里改过才会进 core，没改过就落成「本机」——对端读到「本机」
        // 会以为是它自己改的。开机就报一次真名。
        _ = OnboardingWindowController.savedNickname().withCString { da_transfer_set_name(newShell, $0) }
        // 互传服务开机即启动并立即广播：即使没打开网上邻居，Mac 也要能在手机端显示在线。
        _ = da_transfer_start(newShell)
        _ = da_transfer_announce(newShell)
        // 直连是会话级开关：不记忆、不开机自启，只在用户于面板里手动打开时运行。
        // 调试钩子：`DA_WEATHER_AUDIO=1`（bit0 雨 bit1 风 bit2 水）开机即开天气床。
        if let raw = ProcessInfo.processInfo.environment["DA_WEATHER_AUDIO"],
           let mask = UInt32(raw) {
            for i in 0..<7 { weatherLevels[i] = (mask & (1 << i)) != 0 ? 3 : 0 }
            ambienceRow?.slider.doubleValue = Double(ambienceVolume)
        }
        if let raw = ProcessInfo.processInfo.environment["DA_AMB_VOL"], let v = Float(raw) {
            ambienceVolume = min(max(v, 0), 1)
            ambienceRow?.slider.doubleValue = Double(ambienceVolume)
        }
        applyAudioSettings(newShell)
        // 先回灌设置面板里保存的时间锁，再让调试钩子覆盖它（与 DA_SCENE 同口径）。
        settingsPanel = SettingsPanel(
            shellProvider: { [weak self] in self?.shell },
            onSceneChanged: { [weak self] index in self?.applyScene(UInt32(index)) },
            onOpenShortcuts: { [weak self] in self?.openShortcutSettings() },
            onResetOnboarding: { [weak self] in self?.showOnboarding() }
        )
        SettingsPanel.applySaved(shell: newShell)
        // 调试钩子：`DA_HOUR=7.5` 把时钟钉在本地 7:30（日出/正午/黄昏/夜对照用）。
        if let raw = ProcessInfo.processInfo.environment["DA_HOUR"],
           let value = Float(raw) {
            da_shell_set_hour(newShell, value)
        }
        // 调试钩子：与 da-demo 的 DA_RAIN 对齐，方便截图回归。
        if let raw = ProcessInfo.processInfo.environment["DA_RAIN"],
           let value = Float(raw), value > 0 {
            da_shell_set_rain(newShell, value)
        }
        // 调试钩子：雪 / 雷 / 风（与 DA_RAIN 同一套，截图回归用）。
        if let raw = ProcessInfo.processInfo.environment["DA_SNOW"], let value = Float(raw) {
            da_shell_set_snow(newShell, value)
        }
        if let raw = ProcessInfo.processInfo.environment["DA_THUNDER"], let value = Float(raw) {
            da_shell_set_thunder(newShell, value)
        }
        if let raw = ProcessInfo.processInfo.environment["DA_WIND"], let value = Float(raw) {
            da_shell_set_wind(newShell, value)
        }
        // 调试钩子：`DA_SCENE=2` 启动即切景色（截图回归用，优先于持久化值）。
        let debugScene = ProcessInfo.processInfo.environment["DA_SCENE"].flatMap { UInt32($0) }
        if let debugScene {
            applyScene(debugScene)
        } else {
            // 上次看的景色（默认山地湖）。
            let savedScene = UserDefaults.standard.object(forKey: "da.sceneIndex") as? Int ?? 0
            applyScene(UInt32(max(0, savedScene)))
        }
        NSLog(
            "DesktopAssistant: renderer ready, scale=\(scale), \(pixelWidth)x\(pixelWidth), abi=\(da_abi_version())"
        )
        return true
    }

    // MARK: - 帧循环与命中测试

    private func startTimers() {
        lastFrame = DispatchTime.now()
        // 定时器一律给 tolerance：默认 0 意味着"到点必须立刻唤醒"，
        // 系统就没法把相邻几次唤醒合并，表现为功耗高、CPU 锯齿。见 docs/性能瓶颈分析.md P1-2。
        // 调试钩子：`DA_FPS=8` 直接改基础帧率，用来量"每帧固定成本"；
        // `DA_IDLE_HZ=4` 改静止档，用来量自适应逻辑本身省了多少。
        baseHz = ProcessInfo.processInfo.environment["DA_FPS"]
            .flatMap { Double($0) } .map { min(max($0, 0.1), 60) } ?? 30.0
        if let raw = ProcessInfo.processInfo.environment["DA_IDLE_HZ"], let v = Double(raw) {
            idleHz = min(max(v, 0.5), baseHz)
        }
        startFrameTimer(hz: perfMode ? max(2, baseHz / 2) : baseHz)
        // 命中测试（球内/球外）并进帧循环：原来单独一个 8.3Hz 的 timer，
        // 只是为了翻 ignoresMouseEvents，白多一份唤醒。

        // 播放器状态与署名变化较慢，1s 刷新足够（原来 0.5s），少一半唤醒。
        // 备忘：每 0.4 秒收一次件。独立于帧循环，后台也照收。
        ledgerTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.ledgerPump()
        }
        if let ledgerTimer {
            ledgerTimer.tolerance = 0.1
            RunLoop.main.add(ledgerTimer, forMode: .common)
        }

        musicTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) {
            [weak self] _ in
            self?.refreshMusic()
        }
        if let musicTimer {
            musicTimer.tolerance = 0.3
            RunLoop.main.add(musicTimer, forMode: .common)
        }
    }

    /// 收一次台账收件箱。变了就通知窗口重画（不用等窗口自己那只 8 秒的表）。
    private func ledgerPump() {
        guard let shell else { return }
        guard let data = ledgerJSON({ da_shell_ledger_tick(UnsafeMutableRawPointer(shell), $0, $1) }),
              let str = String(data: data, encoding: .utf8), str != "[]" else { return }
        NotificationCenter.default.post(name: .daLedgerDidChange, object: nil)
    }

    private func frameTick() {
        guard let shell else { return }
        // 球内/球外：指针压到球上才接收鼠标，否则穿透给桌面。并进帧循环。
        updateHitTest()
        detectNearbyInteraction()
        let now = DispatchTime.now()
        let elapsedMs = Double(now.uptimeNanoseconds - lastFrame.uptimeNanoseconds) / 1_000_000
        lastFrame = now
        // 隐藏、引导、截屏/录屏期间的 orderOut 都应停掉模拟与音频床，
        // 不再让 30fps 定时器空跑完整渲染。
        // 另外：整个球被别的窗口盖住（occlusionState 不含 visible）时也停——
        // 用户看不见的东西没必要每帧算一遍着色器（DESIGN §13 的"停渲"一档）。
        // 但小动物正在桌面上活动时不能停：它和球是两个窗口，球被盖住不影响它。
        let occluded = !window.occlusionState.contains(.visible)
        let petAlive = pet?.needsFrames ?? false
        let shouldPause = hidden || onboardingActive || !window.isVisible || (occluded && !petAlive)
        if shouldPause != lastCorePaused {
            da_shell_set_paused(shell, shouldPause)
            lastCorePaused = shouldPause
        }
        if shouldPause {
            return
        }
        // 箭头透明度：指针在球里淡出一层，指到左右箭头上再提亮一档。
        let target = hoverTargetNow()
        hoverValue += (target - hoverValue) * 0.20
        if abs(hoverValue - lastHoverSent) > 0.02 || (hoverValue < 0.01 && lastHoverSent != 0) {
            lastHoverSent = hoverValue
            da_shell_set_hover(shell, hoverValue)
        }

        let dt = UInt32(max(1, min(100, elapsedMs)))
        let env = ProcessInfo.processInfo.environment
        let skipTick = env["DA_NOTICK"] == "1"
        let skipRender = env["DA_NORENDER"] == "1"
        if !skipTick {
            da_shell_tick(shell, dt)
            pet?.tick(dtMs: dt)
        }
        let code = skipRender ? 0 : da_shell_render(shell)
        if !firstFrameLogged {
            firstFrameLogged = true
            NSLog("DesktopAssistant: first frame rc=\(code)")
        } else if code != 0 {
            NSLog("DesktopAssistant: render rc=\(code)")
        }
        // 这一帧画完再决定下一帧按什么频率跑：静止就降到 idleHz，一动就回 30。
        applyFrameRateIfNeeded()
    }

    /// 建/换帧定时器。频率没变就不动，避免每帧重建 runloop source。
    private func startFrameTimer(hz: Double) {
        let target = max(0.1, hz)
        if frameTimer != nil, abs(target - frameHz) < 0.01 { return }
        frameTimer?.invalidate()
        frameHz = target
        lastFrame = DispatchTime.now()
        NSLog("DesktopAssistant: 帧率 → \(String(format: "%.1f", target))Hz (\(activeReason() ?? "静止"))")
        let t = Timer.scheduledTimer(withTimeInterval: 1.0 / target, repeats: true) {
            [weak self] _ in
            self?.frameTick()
        }
        // 30fps 时留 3ms（约 1/10 帧）给系统合并唤醒；越低频越可以放宽。
        t.tolerance = min(0.05, 0.1 / target)
        RunLoop.main.add(t, forMode: .common)
        frameTimer = t
    }

    /// 指针进了球的近场（1.6 倍半径）就算"人回来了"，先把帧率顶上去，
    /// 这样 8fps 的静止档不会让点击响应慢半拍。
    private func detectNearbyInteraction() {
        let mouse = NSEvent.mouseLocation
        guard mouse != lastMousePos else { return }
        lastMousePos = mouse
        guard let frame = window?.frame else { return }
        let r = frame.width * 0.8
        let dx = mouse.x - frame.midX
        let dy = mouse.y - frame.midY
        if dx * dx + dy * dy <= r * r {
            lastInteractionAt = Date()
        }
    }

    /// 现在该跑多少帧：有看得见的动态就基础帧率，否则静止档。
    private func activeReason() -> String? {
        if Date().timeIntervalSince(launchAt) < 5 { return "启动 5s 内" }
        if pet?.needsFrames == true { return "宠物在动" }
        if hoverValue > 0.02 { return "指针在球上" }
        if menuIsOpen { return "菜单打开" }
        // 任何自家面板/浮层露着都按交互态跑（设置、网上邻居、云图、快捷键…），
        // 反正这些时候球本来就在被看。
        // 状态栏项自己也是个 NSWindow，而且永远"可见"，得排掉。
        let others = NSApp.windows.filter {
            $0 !== window && $0.isVisible && !$0.className.contains("StatusBar")
        }
        if !others.isEmpty {
            let names = others.map { "\(type(of: $0))/\($0.title)" }.joined(separator: ",")
            return "有面板露着(\(names))"
        }
        if Date().timeIntervalSince(lastInteractionAt) < 2.5 { return "刚动过指针" }
        return nil
    }

    private func wantsActiveFrames() -> Bool { activeReason() != nil }

    private func applyFrameRateIfNeeded() {
        let active = perfMode ? max(8, baseHz / 2) : baseHz
        let idle = perfMode ? min(idleHz, 6) : idleHz
        let reason = activeReason()
        let hz = reason == nil ? idle : active
        if reason != lastActiveReason {
            lastActiveReason = reason
            NSLog("DesktopAssistant: 帧率档位 = \(String(format: "%.1f", hz))Hz，原因：\(reason ?? "静止")")
        }
        startFrameTimer(hz: hz)
    }

    // MARK: - 不可见就彻底停

    /// 系统睡眠/锁屏/切用户/App 隐藏：把帧定时器整个拆掉，CPU 归零。
    private func suspendRendering(_ reason: String) {
        guard !framesSuspended else { return }
        framesSuspended = true
        frameTimer?.invalidate()
        frameTimer = nil
        frameHz = 0
        if let shell {
            da_shell_set_paused(shell, true)
            lastCorePaused = true
        }
        NSLog("DesktopAssistant: 停渲（\(reason)）")
    }

    private func resumeRendering(_ reason: String) {
        guard framesSuspended else { return }
        framesSuspended = false
        lastFrame = DispatchTime.now()
        NSLog("DesktopAssistant: 恢复渲染（\(reason)）")
        // 先按静止档起，下一帧再自己升上去，避免一醒就 30fps 空转。
        startFrameTimer(hz: idleHz)
    }

    private func setupRenderSuspendObservers() {
        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) {
            [weak self] _ in self?.suspendRendering("显示器休眠")
        }
        wc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
            [weak self] _ in self?.suspendRendering("系统睡眠")
        }
        wc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) {
            [weak self] _ in self?.suspendRendering("切换用户")
        }
        wc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.resumeRendering("显示器唤醒")
        }
        wc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.resumeRendering("系统唤醒")
        }
        wc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) {
            [weak self] _ in self?.resumeRendering("会话激活")
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didHideNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.suspendRendering("App 隐藏") }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didUnhideNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.resumeRendering("App 取消隐藏") }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.resumeRendering("App 激活") }
        // 锁屏不走 NSWorkspace，只有这条分布式通知。
        let dc = DistributedNotificationCenter.default()
        dc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) {
            [weak self] _ in self?.suspendRendering("锁屏")
        }
        dc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) {
            [weak self] _ in self?.resumeRendering("解锁")
        }
    }

    /// 指针相对球的"悬停强度"：0 球外、1 球内、1.1–2 越靠近箭头越高。
    private func hoverTargetNow() -> Float {
        guard let window, !hidden else { return 0 }
        let mouse = NSEvent.mouseLocation
        let frame = window.frame
        let radius = frame.width / 2.0
        let qx = (mouse.x - frame.midX) / radius
        let qy = (mouse.y - frame.midY) / radius
        guard qx * qx + qy * qy <= 1.0 else { return 0 }
        if abs(qy) < 0.30 && abs(qx) > 0.60 {
            let d = abs(abs(qx) - 0.78)
            return 2.0 - Float(min(1.0, d / 0.18)) * 0.9
        }
        return 1.0
    }

    /// 120ms 轮询指针：球内可交互，球外点击穿透（DESIGN §9.1）。只决定 ignoresMouseEvents。
    private func updateHitTest() {
        guard let window, !hidden else { return }
        let mouse = NSEvent.mouseLocation
        let frame = window.frame
        let dx = mouse.x - frame.midX
        let dy = mouse.y - frame.midY
        let radius = frame.width / 2.0
        let overBall = dx * dx + dy * dy <= radius * radius

        if window.ignoresMouseEvents == overBall {
            window.ignoresMouseEvents = !overBall
        }
        lastOverBall = overBall   // 只用于命中判定；球体不再做悬停放大
    }

    // MARK: - 菜单栏

    /// 这一份二进制是什么时候编出来的：状态栏 toolTip 会带上它，
    /// 免得"改完重启还是旧的"分不清到底是没重启还是跑的是另一个实例。
    private func buildStamp() -> String {
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        guard let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate]
                as? Date else { return "未知" }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    /// 启动时把版本和"是不是已经有旧实例在跑"说清楚
    private func announceBuild() {
        let stamp = buildStamp()
        statusItem.button?.toolTip = "仔坞Docklet · 构建 \(stamp)"
        NSLog("da-build: 构建时间 %@ 进程 %d", stamp, ProcessInfo.processInfo.processIdentifier)
        guard let id = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        guard !others.isEmpty else { return }
        // 不再弹模态窗打扰：多实例只写日志，版本信息挂在菜单栏 tooltip 上
        NSLog("da-build: 已有 %d 个旧实例在跑，热键/界面可能仍归旧的管（构建 %@）", others.count, stamp)
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let symbol = NSImage(
                systemSymbolName: "circle.hexagongrid.fill",
                accessibilityDescription: "仔坞Docklet"
            ) {
                symbol.isTemplate = true
                button.image = symbol
            } else {
                button.title = "◉"
            }
            button.toolTip = "仔坞Docklet"
        }

        let menu = NSMenu()

        let toggle = NSMenuItem(
            title: "显示 / 隐藏悬浮球",
            action: #selector(toggleWindow),
            keyEquivalent: "h"
        )
        toggle.target = self
        menu.addItem(toggle)

        menu.addItem(.separator())

        // 右键菜单只保留一个天气入口，点击直接打开「天气」弹窗。
        let weatherItem = NSMenuItem(
            title: "查看天气",
            action: #selector(openWeatherMap),
            keyEquivalent: ""
        )
        weatherItem.target = self
        menu.addItem(weatherItem)

        let transferItem = NSMenuItem(
            title: "网上邻居",
            action: #selector(openTransfer),
            keyEquivalent: ""
        )
        transferItem.target = self
        menu.addItem(transferItem)

        let ledgerItem = NSMenuItem(
            title: "备忘",
            action: #selector(openLedger),
            keyEquivalent: ""
        )
        ledgerItem.target = self
        menu.addItem(ledgerItem)
        ledgerMenuItem = ledgerItem
        menu.addItem(.separator())

        // 截屏：矩形选取 / 滚动长截屏；快捷键 ⌃⌥4、⌃⌥5 由 Carbon 全局热键注册。
        let screenshotRoot = NSMenuItem(title: "截屏", action: nil, keyEquivalent: "")
        let screenshotMenu = NSMenu()

        let regionItem = NSMenuItem(
            title: "矩形截屏",
            action: #selector(startRegionShot),
            keyEquivalent: ""
        )
        regionItem.target = self
        screenshotMenu.addItem(regionItem)
        regionShotItem = regionItem

        let longItem = NSMenuItem(
            title: "滚动长截屏",
            action: #selector(startLongShot),
            keyEquivalent: ""
        )
        longItem.target = self
        screenshotMenu.addItem(longItem)
        longShotItem = longItem

        let stitchItem = NSMenuItem(
            title: "手动拼接",
            action: #selector(startStitchShot),
            keyEquivalent: ""
        )
        stitchItem.target = self
        screenshotMenu.addItem(stitchItem)
        stitchShotItem = stitchItem

        screenshotMenu.addItem(.separator())
        let folderItem = NSMenuItem(
            title: "打开截屏文件夹",
            action: #selector(openScreenshotFolder),
            keyEquivalent: ""
        )
        folderItem.target = self
        screenshotMenu.addItem(folderItem)

        screenshotRoot.submenu = screenshotMenu
        menu.addItem(screenshotRoot)

        // 屏幕录制：一级菜单项，快捷键由可自定义的全局热键注册。
        let recordItem = NSMenuItem(
            title: "录屏",
            action: #selector(startScreenRecording),
            keyEquivalent: ""
        )
        recordItem.target = self
        recordMenuItem = recordItem
        applyRecordingItemShortcut()
        menu.addItem(recordItem)
        menu.addItem(.separator())

        muteItem = NSMenuItem(title: "静音", action: #selector(toggleMute), keyEquivalent: "")
        muteItem.target = self
        muteItem.state = muted ? .on : .off
        menu.addItem(muteItem)

        menu.addItem(.separator())

        // 音效：标题与滑杆同一行左右排布；雨/风/水用档位 + 间隔选择框。
        loadAudioSettings()
        ambienceRow = AudioVolumeRow(value: Double(ambienceVolume))
        ambienceRow.slider.target = self
        ambienceRow.slider.action = #selector(changeAmbienceVolume(_:))
        let ambienceItem = NSMenuItem()
        ambienceItem.view = ambienceRow
        menu.addItem(ambienceItem)

        customAmbienceRow = CustomAmbienceRow(enabled: customAmbienceEnabled)
        customAmbienceRow.toggle.target = self
        customAmbienceRow.toggle.action = #selector(toggleCustomAmbience)
        let customAmbienceItem = NSMenuItem()
        customAmbienceItem.view = customAmbienceRow
        menu.addItem(customAmbienceItem)

        let weatherSpecs: [(String, Int)] = [
            ("雨声", 0), ("风声", 1), ("水声", 2),
            ("雷声", 3), ("虫鸣", 4), ("波浪", 5), ("鸟鸣", 6),
        ]
        let weatherRows: [WeatherAudioRow] = weatherSpecs.map { title, index in
            let row = WeatherAudioRow(
                title: title,
                level: weatherLevels[index],
                interval: weatherIntervals[index]
            )
            row.onLevelChanged = { [weak self] level in self?.setWeatherLevel(index, level) }
            row.onIntervalChanged = { [weak self] seconds in self?.setWeatherInterval(index, seconds) }
            let item = NSMenuItem()
            item.view = row
            item.isHidden = !customAmbienceEnabled
            menu.addItem(item)
            weatherItems.append(item)
            return row
        }
        self.weatherRows = weatherRows

        menu.addItem(.separator())

        musicItem = NSMenuItem(
            title: "播放音乐",
            action: #selector(toggleMusic),
            keyEquivalent: "m"
        )
        musicItem.target = self
        menu.addItem(musicItem)

        // 上一首 / 下一首 / 单曲循环收进「播放控制」，点过音乐播放后才出现。
        musicPrevItem = NSMenuItem(title: "上一首", action: #selector(prevMusic), keyEquivalent: "[")
        musicPrevItem.target = self
        musicNextItem = NSMenuItem(title: "下一首", action: #selector(nextMusic), keyEquivalent: "]")
        musicNextItem.target = self
        repeatOneItem = NSMenuItem(title: "单曲循环", action: #selector(toggleRepeatOne), keyEquivalent: "")
        repeatOneItem.target = self
        repeatOneItem.state = repeatOne ? .on : .off
        let controlMenu = NSMenu()
        controlMenu.addItem(musicPrevItem)
        controlMenu.addItem(musicNextItem)
        controlMenu.addItem(repeatOneItem)
        musicControlRoot = NSMenuItem(title: "播放控制", action: nil, keyEquivalent: "")
        musicControlRoot.submenu = controlMenu
        musicControlRoot.isHidden = true
        menu.addItem(musicControlRoot)

        musicVolumeRow = AudioVolumeRow(
            title: "音乐音量（左 = 关闭）",
            toolTip: "Jamendo 音乐音量；拉到最左即关闭",
            value: Double(musicVolume)
        )
        musicVolumeRow.slider.target = self
        musicVolumeRow.slider.action = #selector(changeMusicVolume(_:))
        let musicVolumeItem = NSMenuItem()
        musicVolumeItem.view = musicVolumeRow
        menu.addItem(musicVolumeItem)

        // 「播放氛围」手选档：非自动档盖过天气/时段，自动档恢复跟随。
        let moodRoot = NSMenuItem(title: "播放氛围", action: nil, keyEquivalent: "")
        let moodMenu = NSMenu()
        musicMoodItems = []
        for (index, title) in ["自动（跟随天气/时段）", "专注", "放松", "入睡"].enumerated() {
            let item = NSMenuItem(title: title, action: #selector(selectMusicMood), keyEquivalent: "")
            item.target = self
            item.representedObject = index
            moodMenu.addItem(item)
            musicMoodItems.append(item)
        }
        moodRoot.submenu = moodMenu
        menu.addItem(moodRoot)
        refreshMusicMoodItems()

        musicCreditItem = NSMenuItem(title: "未选择曲目", action: nil, keyEquivalent: "")
        musicCreditItem.isEnabled = false
        menu.addItem(musicCreditItem)

        menu.addItem(.separator())

        // 底部顺序：快捷键设置 → 设置 → 退出（⌘, 仍可直接打开设置）。
        let shortcutItem = NSMenuItem(
            title: "快捷键设置",
            action: #selector(openShortcutSettings),
            keyEquivalent: ""
        )
        shortcutItem.target = self
        shortcutSettingsMenuItem = shortcutItem
        menu.addItem(shortcutItem)

        settingsMenuItem = NSMenuItem(
            title: "设置",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsMenuItem.target = self
        menu.addItem(settingsMenuItem)
        // macOS 会给标准「设置…」项自动挂一个齿轮图标，这里清掉，保持菜单干净。
        settingsMenuItem.image = NSImage(size: NSSize(width: 0.01, height: 0.01))

        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        menu.delegate = self
        statusItem.menu = menu
        applySoundItemShortcuts()
    }

    /// 点球 / 右键球：在指针位置弹出同一份菜单（菜单栏是第二入口，这里是对等的第一入口）。
    private func popUpMenu() {
        guard let menu = statusItem.menu else { return }
        pet?.attachMenuItems(to: menu)
        // 小动物子菜单是弹出时动态挂到末尾的；挪到「快捷键设置」之前，保证底部顺序是
        // 小动物 → 快捷键设置 → 设置 → 退出。
        if let anchor = shortcutSettingsMenuItem {
            let index = menu.index(of: anchor)
            if index >= 0, index != NSNotFound,
               let petItem = menu.items.last, petItem.title == "小动物" {
                menu.removeItem(petItem)
                menu.insertItem(petItem, at: max(0, index))
            }
        }
        // 指针在球内时菜单会盖住球，先让它错开一点点，靠下左弹出
        let mouse = NSEvent.mouseLocation
        var at = NSPoint(x: mouse.x - 8, y: mouse.y + 6)
        if let screen = window.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            at.x = min(max(at.x, visible.minX + 8), visible.maxX - 180)
            at.y = min(max(at.y, visible.minY + 8), visible.maxY - 8)
        }
        menu.popUp(positioning: nil, at: at, in: nil)
    }

    @objc private func toggleWindow() {
        // 引导进行中不响应显隐，避免球被菜单拉回引导页之上。
        guard !onboardingActive else { return }
        hidden.toggle()
        if hidden {
            window.orderOut(nil)
            lastOverBall = false
        } else {
            window.orderFrontRegardless()
        }
    }

    /// 把音效大小彻底归零：状态值、实际音量、菜单滑杆显示三处同步。
    private func zeroAmbienceVolume() {
        ambienceVolume = 0
        UserDefaults.standard.set(0, forKey: "daAmbienceVolume")
        ambienceRow?.slider.doubleValue = 0
        if let shell { da_shell_set_ambience_volume(shell, 0) }
    }

    /// 静音：背景音效归零（滑杆也显示为 0），同时暂停音乐并隐藏球上的音乐信息。
    /// 再点一次取消静音；音乐不自动续播，音效大小仍为 0，需要手动拖滑杆恢复。
    @objc private func toggleMute() {
        muted.toggle()
        UserDefaults.standard.set(muted, forKey: "daMuted")
        if muted {
            zeroAmbienceVolume()
        } else if let shell {
            da_shell_set_ambience_volume(shell, ambienceVolume)
        }
        if let shell, muted, da_music_playing(shell) {
            da_music_play_pause(shell)
        }
        muteItem.state = muted ? .on : .off
        refreshMusic()
    }

    // MARK: - 天气

    @objc private func openWeatherMap() {
        if weatherMapPanel == nil { weatherMapPanel = WeatherMapPanel() }
        weatherMapPanel?.show()
    }

    // MARK: - 提醒到点

    /// 「提醒」列只在本机，到点了得自己喊一声。用系统通知（走通知中心），
    /// 面板关着、球在后台也能看见；点通知回到这本备忘。
    private func startReminderWatch() {
        ReminderPresenter.shared.onOpen = { [weak self] _ in self?.openLedger() }
        NotificationCenter.default.addObserver(
            forName: .daOpenLedgerRequested, object: nil, queue: .main
        ) { [weak self] note in
            self?.openLedgerPanel(id: note.object as? String)
        }
        NotificationCenter.default.addObserver(
            forName: .daOpenFilesRequested, object: nil, queue: .main
        ) { [weak self] note in
            self?.openFilesPanel(selecting: note.object as? String)
        }
        NotificationCenter.default.addObserver(
            forName: .daOpenTransferRequested, object: nil, queue: .main
        ) { [weak self] _ in
            self?.openTransfer()
        }
        ReminderPresenter.shared.install()
        NSLog("提醒监视已启动")
        // 15 秒一次足够：提醒是分钟级的，用户也不会拿它当秒表。
        reminderTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.fireDueMemos()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.fireDueMemos()
        }
    }

    private func fireDueMemos() {
        guard let shell else { return }
        let due = LedgerMemoStore.shared.dueMemos()
        guard !due.isEmpty else { return }
        var titles: [String: String] = [:]
        for memo in due {
            if titles[memo.ledger] == nil {
                titles[memo.ledger] = ledgerTitle(memo.ledger, shell: shell) ?? "备忘"
            }
            let title = titles[memo.ledger] ?? "备忘"
            let content = UNMutableNotificationContent()
            content.title = "备忘提醒 · \(title)"
            content.body = ledgerRowText(memo.ledger, row: memo.row, shell: shell) ?? "有一条提醒到点了"
            content.sound = .default
            content.userInfo = ["ledger": memo.ledger]
            let request = UNNotificationRequest(
                identifier: "ledger-memo-\(memo.ledger)-\(memo.row)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request) { error in
                if let error { NSLog("提醒通知投递失败：%@", error.localizedDescription) }
            }
            // 只响一次。改时间会把这条记录清掉，到点再响。
            LedgerMemoStore.shared.markFired(ledger: memo.ledger, row: memo.row)
        }
    }

    /// 读一坨台账 JSON。缓冲不够时 FFI 会回「需要多少字节」，这里扩了再要一次。
    ///
    /// 以前固定 256KB 且截断也算成功：大台账会拿到半截 JSON，
    /// 表现是「列表空了」「提醒标题丢了」，一点线索都没有。
    private func ledgerJSON(_ body: (UnsafeMutablePointer<CChar>, Int) -> Int32) -> Data? {
        var cap = 64 * 1024
        while cap <= 32 * 1024 * 1024 {
            var buffer = [CChar](repeating: 0, count: cap)
            let rc = buffer.withUnsafeMutableBufferPointer { body($0.baseAddress!, $0.count) }
            if rc == 0 { return String(validatingUTF8: buffer)?.data(using: .utf8) }
            if rc < 0 { return nil }
            cap = max(Int(rc), cap * 2)
        }
        return nil
    }

    /// 从备忘列表里捞标题：通知抬头写「备忘提醒 · 天天」比只写「备忘」好认。
    private func ledgerTitle(_ id: String, shell: OpaquePointer) -> String? {
        guard let data = ledgerJSON({ da_shell_ledger_list(UnsafeMutableRawPointer(shell), $0, $1) }),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["items"] as? [[String: Any]] else { return nil }
        return items.first { ($0["id"] as? String) == id }?["title"] as? String
    }

    /// 通知正文用那一行的原文；行已经没了就只报一句。
    private func ledgerRowText(_ ledger: String, row: String, shell: OpaquePointer) -> String? {
        guard let data = ledgerJSON({ da_shell_ledger_detail(UnsafeMutableRawPointer(shell), ledger, $0, $1) }),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["rows"] as? [[String: Any]] else { return nil }
        let text = rows.first { ($0["id"] as? String) == row }?["text"] as? String
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 有多少本备忘带着没看过的对端改动。
    ///
    /// 菜单是系统画的，塞不了自绘角标，所以把数字写进标题再整条标红——
    /// 在 macOS 菜单上这就是最接近「红色数字角标」的表达了。
    private func refreshLedgerBadge() {
        guard let item = ledgerMenuItem, let shell else { return }
        var unread = 0
        if let json = ledgerJSON({ da_shell_ledger_list(UnsafeMutableRawPointer(shell), $0, $1) }),
           let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
           let items = obj["items"] as? [[String: Any]] {
            unread = items.filter { (($0["unread"] as? Int) ?? 0) > 0 }.count
        }
        guard unread > 0 else {
            item.attributedTitle = nil
            item.title = "备忘"
            return
        }
        let title = "备忘（\(unread)）"
        item.title = title
        let attr = NSMutableAttributedString(string: title)
        attr.addAttribute(.foregroundColor, value: NSColor.systemRed,
                          range: NSRange(location: 0, length: (title as NSString).length))
        item.attributedTitle = attr
    }

    @objc private func openLedger() {
        openLedgerPanel(id: nil)
    }

    /// 备忘里点了文件引用：翻到「文件」页并选中那一份。
    private func openFilesPanel(selecting path: String?) {
        if transferPanel == nil {
            transferPanel = TransferPanel(shellProvider: { [weak self] in self?.shell })
        }
        transferPanel?.showFiles(selecting: path)
    }

    /// 打开备忘窗；带 id 时直接落到那一本（聊天里的邀请、提醒通知都走这儿）。
    private func openLedgerPanel(id: String?) {
        if ledgerPanel == nil {
            ledgerPanel = LedgerWindowController(shellProvider: { [weak self] in self?.shell })
        }
        ledgerPanel?.show(ledger: id)
    }

    @objc private func openTransfer() {
        if transferPanel == nil {
            transferPanel = TransferPanel(shellProvider: { [weak self] in self?.shell })
        }
        transferPanel?.show()
    }

    private func startWeather() {
        WeatherService.shared.onChange = { [weak self] in
            self?.refreshWeatherUI()
        }
        WeatherService.shared.start()
        refreshWeatherUI()
    }

    private func logWeatherDebug() {
        guard ProcessInfo.processInfo.environment["DA_WEATHER_DEBUG"] != nil else { return }
        let service = WeatherService.shared
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        let times = service.hourly.prefix(4).map { f.string(from: $0.date) }.joined(separator: ",")
        NSLog("weather: place=%@ now=%@ temp=%.1f hourly=%@ tz=%@ clock=%@",
              service.place?.name ?? "nil",
              service.now.map { "\($0.code)" } ?? "nil",
              service.now?.temp ?? 0,
              times,
              TimeZone.current.identifier,
              f.string(from: Date()))
    }

    private func refreshWeatherUI() {
        let service = WeatherService.shared
        weatherOverlay?.update(
            state: service.locationState,
            now: service.now,
            change: service.nextChange,
            failed: service.now == nil && service.lastError != nil
        )
        // 把天气码推给 core：下一批 Jamendo 曲目按「天气 + 时段」选关键词。
        da_music_set_weather_code(shell, service.now.map { UInt32($0.code) } ?? UInt32.max)
        // 调试钩子：`DA_WMO=73` 直接钉一个 WMO 天气码，用来验收"天气码 → 特效"这条链路。
        if let raw = ProcessInfo.processInfo.environment["DA_WMO"], let forced = UInt32(raw) {
            let wind = Float(ProcessInfo.processInfo.environment["DA_WMO_WIND"] ?? "18") ?? 18
            da_shell_set_weather_code(shell, forced, wind)
            return
        }
        // 同一份天气码也推给球内天气：外面下雪，球里就下雪（WMO 码 + 风速 km/h）。
        if let now = service.now {
            da_shell_set_weather_code(shell, UInt32(now.code), Float(now.wind))
        } else {
            da_shell_set_weather_code(shell, UInt32.max, 0)
        }
        weatherMapPanel?.updateWeather(service)
        logWeatherDebug()
    }

    // MARK: - 背景音效

    private func loadAudioSettings() {
        let defaults = UserDefaults.standard
        // 首次启动默认静音（DESIGN §7.2）；有保存过音量才沿用用户设置。
        ambienceVolume = defaults.object(forKey: "daAmbienceVolume") as? Float ?? 0.0
        let savedLevels = defaults.array(forKey: "daWeatherLevels") as? [Int] ?? [0, 0, 0]
        let savedIntervals = defaults.array(forKey: "daWeatherIntervals") as? [Int] ?? [0, 0, 0]
        let allowedIntervals = [0, 3, 5, 7, 11, 13, 15, 29, 60]
        weatherLevels = (0..<7).map { i in
            min(max(i < savedLevels.count ? savedLevels[i] : 0, 0), 3)
        }
        weatherIntervals = (0..<7).map { i in
            let v = i < savedIntervals.count ? savedIntervals[i] : 0
            return allowedIntervals.contains(v) ? v : 0
        }
        muted = defaults.bool(forKey: "daMuted")
        customAmbienceEnabled = defaults.bool(forKey: "da.customAmbienceEnabled")
        musicVolume = defaults.object(forKey: "daMusicVolume") as? Float ?? 1.0
        repeatOne = defaults.bool(forKey: "daMusicRepeatOne")
        musicMood = min(max(defaults.integer(forKey: "daMusicMood"), 0), 3)
    }

    private func applyAudioSettings(_ shell: OpaquePointer) {
        da_shell_set_ambience_volume(shell, muted ? 0 : ambienceVolume)
        applyWeatherAudio(shell)
        da_music_set_mood(shell, UInt32(musicMood))
        da_music_set_repeat_one(shell, repeatOne)
        da_music_set_volume(shell, musicVolume)
    }

    /// 把七路档位与间隔一次性推给 core；弱/中/强分别对应 0.35 / 0.65 / 1.0 增益。
    /// 自定义环境音关闭时不下发任何音效，但保留用户已存的档位，便于再次打开时恢复。
    private func applyWeatherAudio(_ shell: OpaquePointer) {
        var levels: [Float] = customAmbienceEnabled
            ? weatherLevels.map { Float([0.0, 0.35, 0.65, 1.0][$0]) }
            : Array(repeating: 0, count: 7)
        var intervals = weatherIntervals.map { UInt32($0) }
        da_shell_set_weather_levels(shell, &levels, &intervals)
    }

    private func saveAudioSettings() {
        let defaults = UserDefaults.standard
        defaults.set(ambienceVolume, forKey: "daAmbienceVolume")
        defaults.set(weatherLevels, forKey: "daWeatherLevels")
        defaults.set(weatherIntervals, forKey: "daWeatherIntervals")
    }

    private func refreshWeatherAudioItems() {
        for (i, row) in weatherRows.enumerated() where i < weatherLevels.count {
            row.update(level: weatherLevels[i], interval: weatherIntervals[i])
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        refreshLedgerBadge()
        ambienceRow?.slider.doubleValue = Double(ambienceVolume)
        customAmbienceRow?.toggle.state = customAmbienceEnabled ? .on : .off
        for item in weatherItems { item.isHidden = !customAmbienceEnabled }
        musicVolumeRow?.slider.doubleValue = Double(musicVolume)
        refreshMusicMoodItems()
        refreshMusicControlVisibility()
        WeatherService.shared.refreshIfStale()
    }

    /// 点过音乐播放（core 有曲目态）才显示「播放控制」子菜单。
    private func refreshMusicControlVisibility() {
        guard let shell else {
            musicControlRoot.isHidden = true
            return
        }
        musicControlRoot.isHidden = da_music_state(shell) == 0
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
    }

    @objc private func toggleCustomAmbience() {
        guard menuIsOpen else { return }
        customAmbienceEnabled = customAmbienceRow.toggle.state == .on
        UserDefaults.standard.set(customAmbienceEnabled, forKey: "da.customAmbienceEnabled")
        for item in weatherItems { item.isHidden = !customAmbienceEnabled }
        if let shell { applyWeatherAudio(shell) }
    }

    @objc private func changeAmbienceVolume(_ sender: NSSlider) {
        guard menuIsOpen else { return }
        ambienceVolume = Float(min(max(sender.doubleValue, 0), 1))
        if muted, ambienceVolume > 0 {
            muted = false
            UserDefaults.standard.set(false, forKey: "daMuted")
            muteItem?.state = .off
        }
        if let shell {
            da_shell_set_ambience_volume(shell, muted ? 0 : ambienceVolume)
        }
        saveAudioSettings()
    }

    @objc private func changeMusicVolume(_ sender: NSSlider) {
        guard menuIsOpen else { return }
        musicVolume = Float(min(max(sender.doubleValue, 0), 1))
        UserDefaults.standard.set(musicVolume, forKey: "daMusicVolume")
        if let shell { da_music_set_volume(shell, musicVolume) }
    }

    /// 档位选择框回调：0 关闭 / 1 弱 / 2 中 / 3 强。
    private func setWeatherLevel(_ index: Int, _ level: Int) {
        weatherLevels[index] = min(max(level, 0), 3)
        if let shell { applyWeatherAudio(shell) }
        saveAudioSettings()
        refreshWeatherAudioItems()
    }

    /// 间隔选择框回调：0 为无缝循环。
    private func setWeatherInterval(_ index: Int, _ seconds: Int) {
        weatherIntervals[index] = seconds
        if let shell { applyWeatherAudio(shell) }
        saveAudioSettings()
        refreshWeatherAudioItems()
    }

    /// 调试自测用：在「关闭 / 强」之间切换。
    private func toggleWeatherAudio(_ index: Int) {
        setWeatherLevel(index, weatherLevels[index] == 0 ? 3 : 0)
    }

    @objc private func toggleRainAudio() { toggleWeatherAudio(0) }
    @objc private func toggleWindAudio() { toggleWeatherAudio(1) }
    @objc private func toggleWaterAudio() { toggleWeatherAudio(2) }

    // MARK: - Jamendo 音乐

    private func refreshMusicMoodItems() {
        for item in musicMoodItems {
            item.state = (item.representedObject as? Int) == musicMood ? .on : .off
        }
    }

    @objc private func selectMusicMood(_ sender: NSMenuItem) {
        applyMusicMood(sender.representedObject as? Int ?? 0, reloadIfPlaying: true)
    }

    @objc private func toggleRepeatOne() {
        repeatOne.toggle()
        UserDefaults.standard.set(repeatOne, forKey: "daMusicRepeatOne")
        repeatOneItem?.state = repeatOne ? .on : .off
        if let shell {
            da_music_set_repeat_one(shell, repeatOne)
        }
    }

    private func applyMusicMood(_ mood: Int, reloadIfPlaying: Bool) {
        let clamped = min(max(mood, 0), 3)
        guard clamped != musicMood else { return }
        musicMood = clamped
        UserDefaults.standard.set(clamped, forKey: "daMusicMood")
        refreshMusicMoodItems()
        guard let shell else { return }
        da_music_set_mood(shell, UInt32(clamped))
        // 已经有曲目单（加载/播放/暂停）就丢掉重拉；暂停时只换列表，保持暂停。
        if reloadIfPlaying, da_music_state(shell) != 0 {
            da_music_reload(shell)
        }
        refreshMusic()
    }

    @objc private func toggleMusic() {
        guard let shell else { return }
        // 点「开始播放」：取消静音状态（球面音乐信息随之显示），
        // 同时把音效大小彻底归零（状态、实际音量、滑杆显示同步）。
        if !da_music_playing(shell) {
            muted = false
            UserDefaults.standard.set(false, forKey: "daMuted")
            muteItem?.state = .off
            zeroAmbienceVolume()
            if ProcessInfo.processInfo.environment["DA_MUSIC_DEBUG"] != nil {
                NSLog("music: 点击开始播放，取消静音并把背景音效关到 0")
            }
        }
        da_music_play_pause(shell)
        refreshMusic()
    }

    @objc private func prevMusic() {
        guard let shell else { return }
        da_music_prev(shell)
        refreshMusic()
    }

    @objc private func nextMusic() {
        guard let shell else { return }
        da_music_next(shell)
        refreshMusic()
    }

    private enum RemoteAction {
        case play, pause, toggle, next, previous
    }

    private func setupRemoteCommands() {
        guard !remoteCommandsInstalled else { return }
        remoteCommandsInstalled = true

        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true

        center.playCommand.addTarget { [weak self] _ in self?.handleRemote(.play) ?? .commandFailed }
        center.pauseCommand.addTarget { [weak self] _ in self?.handleRemote(.pause) ?? .commandFailed }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.handleRemote(.toggle) ?? .commandFailed
        }
        center.nextTrackCommand.addTarget { [weak self] _ in self?.handleRemote(.next) ?? .commandFailed }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.handleRemote(.previous) ?? .commandFailed
        }

        // macOS 上这个方法由 AppKit 提供；用 selector 调用，避免部署版本差异。
        // 新版系统已不可用时直接跳过（MPRemoteCommandCenter 本身够用，
        // 未实现的选择器会让 AppKit 抛异常并把当前调用栈弹掉）。
        let remoteEvents = NSSelectorFromString("beginReceivingRemoteControlEvents")
        if NSApp.responds(to: remoteEvents) {
            _ = NSApp.perform(remoteEvents)
        }
    }

    private func handleRemote(_ action: RemoteAction) -> MPRemoteCommandHandlerStatus {
        guard let shell else { return .commandFailed }
        if ProcessInfo.processInfo.environment["DA_MUSIC_DEBUG"] != nil {
            NSLog("music: 收到系统远程命令（%@）", String(describing: action))
        }
        switch action {
        case .play:
            if !da_music_playing(shell) { da_music_play_pause(shell) }
        case .pause:
            if da_music_playing(shell) { da_music_play_pause(shell) }
        case .toggle:
            da_music_play_pause(shell)
        case .next:
            da_music_next(shell)
        case .previous:
            da_music_prev(shell)
        }
        refreshMusic()
        return .success
    }

    /// 字段编号与 da_ffi.h 的 DA_MUSIC_FIELD_* 一致。
    private func musicString(_ field: UInt32) -> String {
        guard let shell else { return "" }
        var buffer = [CChar](repeating: 0, count: 512)
        let rc = da_music_track_string(shell, field, &buffer, buffer.count)
        return rc == 0 ? String(cString: buffer) : ""
    }

    private func musicMessage(_ code: UInt32) -> String {
        switch code {
        case 1: return "未配置音乐源"
        case 2: return "曲库暂不可用"
        case 3: return "网络不可用"
        case 4: return "请求过于频繁，稍后再试"
        case 5: return "音频解码失败"
        default: return "未选择曲目"
        }
    }

    private func refreshMusic() {
        guard let shell else { return }
        let state = da_music_state(shell)
        let errorCode = da_music_error(shell)
        let playing = da_music_playing(shell)
        let hasClientId = da_music_has_client_id(shell)

        // 音乐真正开始播放的那一下再把音效大小归零（兜底其他启动入口）。
        if playing && !lastMusicPlaying {
            zeroAmbienceVolume()
            if ProcessInfo.processInfo.environment["DA_MUSIC_DEBUG"] != nil {
                NSLog("music: 开始播放，自动把背景音效关到 0")
            }
        }
        lastMusicPlaying = playing

        let credit = musicString(4)
        let title = musicString(1)
        let artist = musicString(2)
        let album = musicString(3)
        let license = musicString(6)

        if ProcessInfo.processInfo.environment["DA_MUSIC_DEBUG"] != nil {
            NSLog("music: state=%u err=%u playing=%d client=%d title=%@",
                  state, errorCode, playing ? 1 : 0, hasClientId ? 1 : 0, title)
        }

        let signature = [
            String(state), String(errorCode), playing ? "1" : "0",
            hasClientId ? "1" : "0", muted ? "1" : "0",
            credit, title, artist, album, license,
        ].joined(separator: "\u{1}")
        guard signature != lastMusicSignature else { return }
        lastMusicSignature = signature

        musicItem.state = playing ? .on : .off
        applySoundShortcut(
            to: musicItem,
            title: playing ? "暂停音乐" : "播放音乐",
            combo: screenshotHotKeys?.musicCombo
        )
        musicPrevItem.isEnabled = hasClientId && state != 0
        musicNextItem.isEnabled = hasClientId && state != 0

        if !credit.isEmpty {
            musicCreditItem.title = credit
        } else if state == 1 {
            musicCreditItem.title = "加载中…"
        } else {
            musicCreditItem.title = musicMessage(errorCode)
        }

        // 球面：loading / playing / paused 且有曲目时显示「曲名 + 按钮」，天气整体下移。
        // 静音时一并收掉音乐行，不显示曲名与按钮。
        let musicVisible = !muted && hasClientId && (state == 1 || state == 2 || state == 3)
        if musicVisible {
            musicOverlay?.show(title: title.isEmpty ? "加载中…" : title, playing: playing)
        } else {
            musicOverlay?.hideRow()
        }
        weatherOverlay?.setMusicMode(musicVisible)

        let center = MPNowPlayingInfoCenter.default()
        guard playing, !title.isEmpty else {
            center.nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        if !album.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        _ = license // CC 协议常驻显示在菜单署名项里
        center.nowPlayingInfo = info
    }

    // MARK: - 景色

    /// 把景色推给 core 并记住（箭头、菜单都走这里）。
    private func applyScene(_ index: UInt32) {
        let count = max(1, da_scene_count())
        scene = index % count
        if let shell {
            da_shell_set_scene(shell, scene)
        }
        UserDefaults.standard.set(Int(scene), forKey: "da.sceneIndex")
    }

    /// 左右箭头：在最后一个之后回到第一个，反之亦然。
    private func stepScene(_ step: Int) {
        let count = Int(max(1, da_scene_count()))
        let next = (Int(scene) + (step > 0 ? 1 : count - 1)) % count
        applyScene(UInt32(next))
        NSLog("DesktopAssistant: scene -> \(next)")
    }

    @objc private func openSettings() {
        settingsPanel?.show()
    }

    // MARK: - 引导页

    /// 是否需要在启动时进入引导：首次启动，或 `DA_ONBOARDING=1` 的回归钩子。
    private func needsOnboarding() -> Bool {
        if ProcessInfo.processInfo.environment["DA_ONBOARDING"] != nil { return true }
        return !UserDefaults.standard.bool(forKey: OnboardingWindowController.doneKey)
    }

    /// 引导进行中：悬浮球、桌面宠物都不该出现，菜单里的显隐也不该把它拉回来。
    private var onboardingActive: Bool { onboarding != nil }

    /// 打开引导页并隐藏悬浮球与宠物（设置面板「重新设置」也走这里）。
    private func showOnboarding() {
        guard onboarding == nil else { return }
        window.orderOut(nil)
        window.alphaValue = 1
        pet?.setSuppressed(true)

        let controller = OnboardingWindowController(
            shellProvider: { [weak self] in self?.shell },
            ballFrameProvider: { [weak self] in self?.topRightBallFrame() },
            onComplete: { [weak self] in self?.finishOnboarding() },
            onCancel: { [weak self] in self?.closeOnboarding() }
        )
        onboarding = controller
        controller.show()
        if ProcessInfo.processInfo.environment["DA_MORPH_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.finishOnboarding()
            }
        }
    }

    /// 引导页关闭（未点确定 / Esc / 关闭窗口）：恢复悬浮球。
    private func closeOnboarding() {
        guard let controller = onboarding else { return }
        onboarding = nil
        controller.close()
        pet?.setSuppressed(false)

        // 引导期间可能被拖到别的屏，回到当前屏右上角更符合预期。
        placeWindowTopRight()
        window.alphaValue = 1
        if !hidden {
            window.orderFrontRegardless()
        }
    }

    private func finishOnboarding() {
        guard let controller = onboarding else { return }
        onboarding = nil
        UserDefaults.standard.set(true, forKey: OnboardingWindowController.doneKey)
        pet?.setSuppressed(false)

        let target = topRightBallFrame()
        let panelFrame = controller.panel?.frame

        // 面板先换成一张整页快照，整块卡片就能连同内容一起被压成球。
        controller.detachForMorph { [weak self] morphPanel in
            guard let self else { return }
            guard let morphPanel, let source = panelFrame else {
                self.window.alphaValue = 1
                self.window.setFrame(target, display: true)
                if !self.hidden { self.window.orderFrontRegardless() }
                return
            }

            let stage = NSRect(
                x: source.midX - ballSize / 2,
                y: source.midY - ballSize / 2,
                width: ballSize,
                height: ballSize
            )

            // 球先就位但不可见，等卡片收成圆再浮现。
            self.window.alphaValue = 0
            self.window.setFrame(stage, display: false)
            if !self.hidden { self.window.orderFrontRegardless() }

            // 卡片连同整页快照一起等比缩到球大小，圆角收成半圆。
            if let card = morphPanel.contentView?.subviews.first, let layer = card.layer {
                let corner = CABasicAnimation(keyPath: "cornerRadius")
                corner.fromValue = layer.cornerRadius
                corner.toValue = ballSize / 2
                corner.duration = 0.34
                corner.timingFunction = CAMediaTimingFunction(name: .easeIn)
                corner.fillMode = .forwards
                corner.isRemovedOnCompletion = false
                layer.cornerRadius = ballSize / 2
                layer.add(corner, forKey: "onboardingMorphCorner")
            }

            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.34
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                morphPanel.animator().setFrame(stage, display: true)
            }, completionHandler: {
                morphPanel.orderOut(nil)
            })

            // 卡片收圆的同时，球在同一位置浮现，交棒后再滑向右上角。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self] in
                guard let self else { return }
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.22
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    self.window.animator().alphaValue = 1
                })
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in
                guard let self else { return }
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.62
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    self.window.animator().setFrame(target, display: true)
                }, completionHandler: {
                    self.window.alphaValue = 1
                    self.window.setFrame(target, display: true)
                })
            }
        }
    }

    // MARK: - 截屏

    /// 截屏能力放在壳里：选区覆盖窗 / TCC 权限 / screencapture / 滚动与标注都属系统集成。
    private func setupScreenshot() {
        screenshot = ScreenshotController(
            hideBall: { [weak self] in
                guard let self, !self.hidden else { return }
                self.window.orderOut(nil)
            },
            showBall: { [weak self] in
                guard let self, !self.hidden, self.onboarding == nil else { return }
                self.window.orderFrontRegardless()
            }
        )

        let hotKeys = ScreenshotHotKeys()
        hotKeys.onRegion = { [weak self] in self?.startRegionShot() }
        hotKeys.onLong = { [weak self] in self?.startLongShot() }
        hotKeys.onStitch = { [weak self] in self?.startStitchShot() }
        hotKeys.onMute = { [weak self] in self?.toggleMute() }
        hotKeys.onMusic = { [weak self] in self?.toggleMusic() }
        hotKeys.install()
        screenshotHotKeys = hotKeys
        applyDebugHotKeys(to: hotKeys)
        refreshScreenshotMenuTitles()
        applySoundItemShortcuts()

        screenshot.runDebugHooks()
    }

    @objc private func startRegionShot() {
        screenshot?.beginRegionCapture()
    }

    @objc private func startLongShot() {
        screenshot?.beginLongCapture()
    }

    @objc private func startStitchShot() {
        screenshot?.beginStitchCapture()
    }

    /// 调试用：DA_SHOT_HOTKEYS="region:keycode:mods;long:keycode:mods"
    private func applyDebugHotKeys(to hotKeys: ScreenshotHotKeys) {
        guard let spec = ProcessInfo.processInfo.environment["DA_SHOT_HOTKEYS"] else { return }
        for part in spec.split(separator: ";") {
            let fields = part.split(separator: ":")
            guard fields.count == 3,
                  let keyCode = UInt32(fields[1]),
                  let modifiers = UInt32(fields[2]) else { continue }
            let combo = ScreenshotHotKeyCombo(keyCode: keyCode, modifiers: modifiers)
            switch fields[0] {
            case "region": _ = hotKeys.update(kind: .region, combo: combo)
            case "long": _ = hotKeys.update(kind: .long, combo: combo)
            default: break
            }
        }
    }

    private func refreshScreenshotMenuTitles() {
        guard let hotKeys = screenshotHotKeys else { return }
        regionShotItem?.title = "矩形截屏　\(hotKeys.regionCombo.display)"
        regionShotItem?.keyEquivalent = ""
        longShotItem?.title = "滚动长截屏　\(hotKeys.longCombo.display)"
        longShotItem?.keyEquivalent = ""
        stitchShotItem?.title = "手动拼接　\(hotKeys.stitchCombo.display)"
        stitchShotItem?.keyEquivalent = ""
    }

    @objc private func openShortcutSettings() {
        if shortcutSettingsWindow == nil {
            let controller = ShortcutSettingsWindowController()
            controller.onChange = { [weak self] in
                self?.refreshScreenshotMenuTitles()
                self?.applyRecordingItemShortcut()
                self?.applySoundItemShortcuts()
            }
            shortcutSettingsWindow = controller
        }
        shortcutSettingsWindow?.screenshotHotKeys = screenshotHotKeys
        shortcutSettingsWindow?.recordingHotKey = screenRecordingHotKey
        shortcutSettingsWindow?.show()
    }

    /// 菜单项显示当前录屏快捷键；能原生展示的键走右侧快捷键列。
    private func applyRecordingItemShortcut() {
        guard let item = recordMenuItem else { return }
        let combo = screenRecordingHotKey?.combo ?? ScreenRecordingHotKey.storedCombo
        if let key = combo.recordingKeyEquivalent {
            item.title = "录屏"
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = combo.menuModifierMask
        } else {
            item.title = "录屏　\(combo.display)"
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
        }
    }

    /// 静音 / 播放音乐的快捷键既可全局触发，也显示在菜单项右侧。
    private func applySoundItemShortcuts() {
        applySoundShortcut(to: muteItem, title: "静音", combo: screenshotHotKeys?.muteCombo)
        let musicTitle = musicItem?.state == .on ? "暂停音乐" : "播放音乐"
        applySoundShortcut(to: musicItem, title: musicTitle, combo: screenshotHotKeys?.musicCombo)
    }

    private func applySoundShortcut(
        to item: NSMenuItem?,
        title: String,
        combo: ScreenshotHotKeyCombo?
    ) {
        guard let item, let combo else { return }
        if let key = combo.recordingKeyEquivalent {
            item.title = title
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = combo.menuModifierMask
        } else {
            item.title = "\(title)　\(combo.recordingDisplay)"
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
        }
    }

    @objc private func openScreenshotFolder() {
        screenshot?.openScreenshotFolder()
    }

    // MARK: - 录屏

    private func setupScreenRecorder() {
        screenRecorder = ScreenRecorderController(
            hideBall: { [weak self] in
                guard let self, !self.hidden else { return }
                self.window.orderOut(nil)
            },
            showBall: { [weak self] in
                guard let self, !self.hidden, self.onboarding == nil else { return }
                self.window.orderFrontRegardless()
            }
        )

        let hotKey = ScreenRecordingHotKey()
        hotKey.onTrigger = { [weak self] in self?.startScreenRecording() }
        hotKey.install()
        screenRecordingHotKey = hotKey
        applyRecordingItemShortcut()

        // 上次异常退出可能留下临时录屏，启动时清掉超过一小时的残留。
        RecordingStorage.purgeStaleFiles()
        screenRecorder.runDebugHooks()
    }

    @objc private func startScreenRecording() {
        screenRecorder?.beginRecording()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
