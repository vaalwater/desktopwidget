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
        dragStartMouse = NSEvent.mouseLocation
        dragStartOrigin = window?.frame.origin
        moved = false
        arrowZone = arrowZoneAt(NSEvent.mouseLocation)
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var window: NSWindow!
    private var ballView: BallView!
    private var shell: OpaquePointer?
    private var frameTimer: Timer?
    private var hoverTimer: Timer?
    private var statusItem: NSStatusItem!
    private var settingsPanel: SettingsPanel!
    private var rainAudioItem: NSMenuItem!
    private var windAudioItem: NSMenuItem!
    private var waterAudioItem: NSMenuItem!
    private var ambienceSlider: NSSlider!
    /// 背景音效音量（0 = 关）与 雨/风/水 开关位（bit0 雨、bit1 风、bit2 水）。
    private var ambienceVolume: Float = 1.0
    private var weatherAudioMask: UInt32 = 0
    /// 菜单是否正在显示：滑杆会随菜单布局收到 action，未打开时不采纳，避免自己改自己。
    private var menuIsOpen = false
    private var autoStartItem: NSMenuItem!
    private var muteItem: NSMenuItem!
    private var weatherOverlay: WeatherOverlay!
    private var weatherHeaderItem: NSMenuItem!
    private var weatherNowItem: NSMenuItem!
    private var weatherRowItem: NSMenuItem!
    private var weatherRowView: WeatherForecastRow!
    private var weatherCityItems: [NSMenuItem] = []
    private var muted = false
    private var musicItem: NSMenuItem!
    private var musicPrevItem: NSMenuItem!
    private var musicNextItem: NSMenuItem!
    private var musicCreditItem: NSMenuItem!
    private var musicTimer: Timer?
    private var remoteCommandsInstalled = false
    private var lastFrame = DispatchTime.now()
    private var hidden = false
    private var firstFrameLogged = false
    /// 上一次的命中结果，避免每 120ms 都往 core 里推一次相同的值
    private var lastOverBall: Bool?
    /// 当前景色（0 山地湖 1 沙漠 2 海洋 3 小岛 4 乡村 5 城市）。
    private var scene: UInt32 = 0
    /// 箭头悬停强度（0 无 / 1 球内 / 2 箭头热区），逐帧平滑后推给 core。
    private var hoverValue: Float = 0
    private var lastHoverSent: Float = -1

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildStatusItem()
        buildWindow()
        guard startShell() else { return }
        // 先让帧循环跑起来，再注册媒体键；MediaPlayer 初始化不应阻塞渲染。
        startTimers()
        startWeather()
        // 调试钩子：`DA_MENU_DUMP=1` 打印菜单结构并自测雨/风/水开关（回归用）。
        let dumpEnv = ProcessInfo.processInfo.environment["DA_MENU_DUMP"]
        if dumpEnv != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, let menu = self.statusItem?.menu else { return }
                for item in menu.items {
                    let state = item.state == .on ? "on" : "off"
                    let kind = item.view == nil ? "item" : "view"
                    NSLog("menu: [%@] %@ state=%@ enabled=%d", kind, item.title, state, item.isEnabled ? 1 : 0)
                }
                self.refreshWeatherMenu()
                NSLog("menu: 天气=%@ 现在=%@", self.weatherHeaderItem.title, self.weatherNowItem.title)
                NSLog("menu: 自测雨声开关")
                let savedMask = self.weatherAudioMask
                self.toggleRainAudio()
                NSLog("menu: mask=%d 雨声=%@ 标题=%@", self.weatherAudioMask, self.rainAudioItem.state == .on ? "on" : "off", self.rainAudioItem.title)
                self.toggleRainAudio()
                self.weatherAudioMask = savedMask
                self.applyAudioSettings(self.shell!)
                self.saveAudioSettings()
                NSLog("menu: 复位 mask=%d", self.weatherAudioMask)
            }
        }
        refreshMusic()
        setupRemoteCommands()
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
    }

    func applicationWillTerminate(_ notification: Notification) {
        frameTimer?.invalidate()
        hoverTimer?.invalidate()
        musicTimer?.invalidate()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        if let shell {
            da_shell_free(shell)
            self.shell = nil
        }
    }

    // MARK: - 窗口

    private func buildWindow() {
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
        window.contentView = ballView

        weatherOverlay = WeatherOverlay(frame: frame)
        ballView.addSubview(weatherOverlay)

        placeWindowTopRight()
        window.orderFrontRegardless()
        window.displayIfNeeded()
        ballView.layoutSubtreeIfNeeded()
    }

    /// 贴到当前屏幕右上角，留 40pt 边距（菜单栏不在 visibleFrame 里，不会撞上）。
    private func placeWindowTopRight() {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        window.setFrameOrigin(
            NSPoint(x: visible.maxX - ballSize - 40, y: visible.maxY - ballSize - 40)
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
        // 调试钩子：`DA_WEATHER_AUDIO=1`（bit0 雨 bit1 风 bit2 水）开机即开天气床。
        if let raw = ProcessInfo.processInfo.environment["DA_WEATHER_AUDIO"],
           let mask = UInt32(raw) {
            weatherAudioMask = mask & 0b111
            ambienceSlider?.doubleValue = Double(ambienceVolume)
        }
        if let raw = ProcessInfo.processInfo.environment["DA_AMB_VOL"], let v = Float(raw) {
            ambienceVolume = min(max(v, 0), 1)
            ambienceSlider?.doubleValue = Double(ambienceVolume)
        }
        applyAudioSettings(newShell)
        // 先回灌设置面板里保存的时间锁，再让调试钩子覆盖它（与 DA_SCENE 同口径）。
        settingsPanel = SettingsPanel(shellProvider: { [weak self] in self?.shell })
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
        frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) {
            [weak self] _ in
            self?.frameTick()
        }
        if let frameTimer {
            RunLoop.main.add(frameTimer, forMode: .common)
        }

        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) {
            [weak self] _ in
            self?.updateHitTest()
        }
        if let hoverTimer {
            RunLoop.main.add(hoverTimer, forMode: .common)
        }

        // 播放器状态与署名变化较慢，半秒刷新足够，避免每帧改菜单。
        musicTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) {
            [weak self] _ in
            self?.refreshMusic()
        }
        if let musicTimer {
            RunLoop.main.add(musicTimer, forMode: .common)
        }
    }

    private func frameTick() {
        guard let shell else { return }
        let now = DispatchTime.now()
        let elapsedMs = Double(now.uptimeNanoseconds - lastFrame.uptimeNanoseconds) / 1_000_000
        lastFrame = now
        if hidden {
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
        da_shell_tick(shell, dt)
        let code = da_shell_render(shell)
        if !firstFrameLogged {
            firstFrameLogged = true
            NSLog("DesktopAssistant: first frame rc=\(code)")
        } else if code != 0 {
            NSLog("DesktopAssistant: render rc=\(code)")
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

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let symbol = NSImage(
                systemSymbolName: "circle.hexagongrid.fill",
                accessibilityDescription: "桌面小助理"
            ) {
                symbol.isTemplate = true
                button.image = symbol
            } else {
                button.title = "◉"
            }
            button.toolTip = "桌面小助理"
        }

        let menu = NSMenu()

        let toggle = NSMenuItem(
            title: "显示 / 隐藏悬浮球",
            action: #selector(toggleWindow),
            keyEquivalent: "h"
        )
        toggle.target = self
        menu.addItem(toggle)

        let sceneItem = NSMenuItem(
            title: "下一个景色",
            action: #selector(nextScene),
            keyEquivalent: "s"
        )
        sceneItem.target = self
        menu.addItem(sceneItem)
        menu.addItem(.separator())

        // 12 小时天气预报：标题项 + 当前天气 + 一行横向的逐小时图标预报（可用「天气城市…」切城市）。
        weatherHeaderItem = NSMenuItem(title: "天气", action: nil, keyEquivalent: "")
        weatherHeaderItem.isEnabled = false
        menu.addItem(weatherHeaderItem)
        weatherNowItem = NSMenuItem(title: "正在获取…", action: nil, keyEquivalent: "")
        weatherNowItem.isEnabled = false
        menu.addItem(weatherNowItem)
        weatherRowView = WeatherForecastRow(frame: .zero)
        weatherRowItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        weatherRowItem.isEnabled = false
        weatherRowItem.view = weatherRowView
        menu.addItem(weatherRowItem)
        let cityItem = NSMenuItem(title: "天气城市…", action: nil, keyEquivalent: "")
        let cityMenu = NSMenu()
        let cities: [(String, Double, Double)] = [
            ("自动（系统定位）", .nan, .nan),
            ("东京", 35.68, 139.77), ("大阪", 34.69, 135.50),
            ("北京", 39.90, 116.41), ("上海", 31.23, 121.47),
            ("香港", 22.32, 114.17), ("台北", 25.03, 121.56),
            ("首尔", 37.57, 126.98), ("新加坡", 1.35, 103.82),
            ("伦敦", 51.51, -0.13), ("巴黎", 48.86, 2.35),
            ("纽约", 40.71, -74.01), ("洛杉矶", 34.05, -118.24),
        ]
        for (name, lat, lon) in cities {
            let item = NSMenuItem(title: name, action: #selector(chooseWeatherCity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [name, lat, lon]
            cityMenu.addItem(item)
            weatherCityItems.append(item)
        }
        cityItem.submenu = cityMenu
        menu.addItem(cityItem)
        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())

        muteItem = NSMenuItem(title: "静音", action: #selector(toggleMute), keyEquivalent: "p")
        muteItem.target = self
        muteItem.state = muted ? .on : .off
        menu.addItem(muteItem)

        menu.addItem(.separator())

        // 音效：滑杆到最左就是关闭；三个天气床开关打开时景色音效自动让位。
        loadAudioSettings()
        let ambTitle = NSMenuItem(title: "音效大小（左 = 关闭）", action: nil, keyEquivalent: "")
        ambTitle.isEnabled = false
        menu.addItem(ambTitle)

        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 30))
        ambienceSlider = NSSlider(
            value: Double(ambienceVolume),
            minValue: 0,
            maxValue: 1,
            target: self,
            action: #selector(changeAmbienceVolume(_:))
        )
        ambienceSlider.frame = NSRect(x: 12, y: 5, width: 196, height: 20)
        ambienceSlider.isContinuous = true
        ambienceSlider.toolTip = "背景音效音量；拉到最左即关闭"
        holder.addSubview(ambienceSlider)
        let sliderItem = NSMenuItem()
        sliderItem.view = holder
        menu.addItem(sliderItem)

        rainAudioItem = NSMenuItem(title: "雨声", action: #selector(toggleRainAudio), keyEquivalent: "")
        rainAudioItem.target = self
        rainAudioItem.toolTip = "打开后景色背景音关闭"
        rainAudioItem.state = weatherAudioMask & 1 != 0 ? .on : .off
        menu.addItem(rainAudioItem)

        windAudioItem = NSMenuItem(title: "风声", action: #selector(toggleWindAudio), keyEquivalent: "")
        windAudioItem.target = self
        windAudioItem.toolTip = "打开后景色背景音关闭"
        windAudioItem.state = weatherAudioMask & 2 != 0 ? .on : .off
        menu.addItem(windAudioItem)

        waterAudioItem = NSMenuItem(title: "水声", action: #selector(toggleWaterAudio), keyEquivalent: "")
        waterAudioItem.target = self
        waterAudioItem.toolTip = "打开后景色背景音关闭"
        waterAudioItem.state = weatherAudioMask & 4 != 0 ? .on : .off
        menu.addItem(waterAudioItem)

        menu.addItem(.separator())

        musicItem = NSMenuItem(
            title: "播放 Jamendo 环境曲",
            action: #selector(toggleMusic),
            keyEquivalent: "m"
        )
        musicItem.target = self
        menu.addItem(musicItem)

        musicPrevItem = NSMenuItem(title: "上一首", action: #selector(prevMusic), keyEquivalent: "[")
        musicPrevItem.target = self
        menu.addItem(musicPrevItem)

        musicNextItem = NSMenuItem(title: "下一首", action: #selector(nextMusic), keyEquivalent: "]")
        musicNextItem.target = self
        menu.addItem(musicNextItem)

        musicCreditItem = NSMenuItem(title: "Jamendo：未选择曲目", action: nil, keyEquivalent: "")
        musicCreditItem.isEnabled = false
        menu.addItem(musicCreditItem)

        menu.addItem(.separator())

        let recenter = NSMenuItem(
            title: "回到右上角",
            action: #selector(recenterBall),
            keyEquivalent: "0"
        )
        recenter.target = self
        menu.addItem(recenter)

        autoStartItem = NSMenuItem(
            title: "开机自启",
            action: #selector(toggleAutoStart),
            keyEquivalent: ""
        )
        autoStartItem.target = self
        if #available(macOS 13.0, *) {
            autoStartItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
        menu.addItem(autoStartItem)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        menu.delegate = self
        statusItem.menu = menu
    }

    /// 点球 / 右键球：在指针位置弹出同一份菜单（菜单栏是第二入口，这里是对等的第一入口）。
    private func popUpMenu() {
        guard let menu = statusItem.menu else { return }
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
        hidden.toggle()
        if hidden {
            window.orderOut(nil)
            lastOverBall = false
        } else {
            window.orderFrontRegardless()
        }
    }

    /// 静音：只把背景音效音量推到 0（滑杆位置保留），再点一次恢复。
    @objc private func toggleMute() {
        muted.toggle()
        UserDefaults.standard.set(muted, forKey: "daMuted")
        if let shell {
            da_shell_set_ambience_volume(shell, muted ? 0 : ambienceVolume)
        }
        muteItem.state = muted ? .on : .off
    }

    // MARK: - 天气

    @objc private func chooseWeatherCity(_ sender: NSMenuItem) {
        guard let tuple = sender.representedObject as? [Any], tuple.count == 3 else { return }
        let name = tuple[0] as? String ?? "本地"
        let lat = tuple[1] as? Double ?? .nan
        let lon = tuple[2] as? Double ?? .nan
        if lat.isNaN || lon.isNaN {
            UserDefaults.standard.removeObject(forKey: "daWeatherManual")
            WeatherService.shared.manualPlace = nil
            WeatherService.shared.refresh(force: true)
        } else {
            WeatherService.shared.manualPlace = WeatherPlace(name: name, lat: lat, lon: lon)
        }
        refreshWeatherUI()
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
              service.place.name,
              service.now.map { "\($0.code)" } ?? "nil",
              service.now?.temp ?? 0,
              times,
              TimeZone.current.identifier,
              f.string(from: Date()))
    }

    private func refreshWeatherUI() {
        let service = WeatherService.shared
        weatherOverlay?.update(
            now: service.now,
            next: service.hourly.first,
            failed: service.now == nil && service.lastError != nil
        )
        logWeatherDebug()
        refreshWeatherMenu()
    }

    private func refreshWeatherMenu() {
        let service = WeatherService.shared
        let placeName = service.place.name
        weatherHeaderItem?.title = "天气 · \(placeName)"

        // 城市子菜单勾选：没手选就勾「自动（系统定位）」，手选了勾对应城市。
        let manual = service.manualPlace
        for item in weatherCityItems {
            guard let tuple = item.representedObject as? [Any],
                  let lat = tuple[1] as? Double else { continue }
            if lat.isNaN {
                item.state = manual == nil ? .on : .off
            } else {
                item.state = manual != nil && item.title == manual?.name ? .on : .off
            }
        }

        guard let now = service.now else {
            weatherNowItem?.title = service.lastError == nil ? "正在获取…" : "天气暂不可用"
            weatherRowItem?.isHidden = true
            return
        }
        let current = "\(weatherConditionText(code: now.code, windKmh: now.wind)) \(Int(now.temp.rounded()))°"
        let when = service.lastSuccess.map {
            DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short)
        } ?? ""
        weatherNowItem?.title = "现在 \(current)　更新于 \(when)"

        let hourFormatter = DateFormatter()
        hourFormatter.dateFormat = "H时"
        hourFormatter.timeZone = service.displayTimeZone
        let hours = service.hourly.prefix(12).map {
            WeatherForecastRow.Hour(
                icon: weatherIconName(code: $0.code, windKmh: $0.wind),
                temp: Int($0.temp.rounded()),
                time: hourFormatter.string(from: $0.date)
            )
        }
        if hours.isEmpty {
            weatherRowItem?.isHidden = true
        } else {
            weatherRowView?.update(Array(hours))
            weatherRowItem?.isHidden = false
        }
    }

    // MARK: - 背景音效

    private func loadAudioSettings() {
        let defaults = UserDefaults.standard
        ambienceVolume = defaults.object(forKey: "daAmbienceVolume") as? Float ?? 1.0
        weatherAudioMask = UInt32(defaults.integer(forKey: "daWeatherAudioMask"))
        muted = defaults.bool(forKey: "daMuted")
    }

    private func applyAudioSettings(_ shell: OpaquePointer) {
        da_shell_set_ambience_volume(shell, muted ? 0 : ambienceVolume)
        da_shell_set_weather(shell, weatherAudioMask)
    }

    private func saveAudioSettings() {
        let defaults = UserDefaults.standard
        defaults.set(ambienceVolume, forKey: "daAmbienceVolume")
        defaults.set(Int(weatherAudioMask), forKey: "daWeatherAudioMask")
    }

    private func refreshWeatherAudioItems() {
        rainAudioItem?.state = weatherAudioMask & 1 != 0 ? .on : .off
        windAudioItem?.state = weatherAudioMask & 2 != 0 ? .on : .off
        waterAudioItem?.state = weatherAudioMask & 4 != 0 ? .on : .off
        rainAudioItem?.title = weatherAudioMask != 0 ? "雨声（景色音效已关闭）" : "雨声"
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        ambienceSlider?.doubleValue = Double(ambienceVolume)
        WeatherService.shared.refreshIfStale()
        refreshWeatherMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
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

    private func toggleWeatherAudio(_ bit: UInt32) {
        weatherAudioMask ^= bit
        if let shell {
            da_shell_set_weather(shell, weatherAudioMask)
        }
        saveAudioSettings()
        refreshWeatherAudioItems()
    }

    @objc private func toggleRainAudio() { toggleWeatherAudio(1) }
    @objc private func toggleWindAudio() { toggleWeatherAudio(2) }
    @objc private func toggleWaterAudio() { toggleWeatherAudio(4) }

    // MARK: - Jamendo 音乐

    @objc private func toggleMusic() {
        guard let shell else { return }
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
        _ = NSApp.perform(NSSelectorFromString("beginReceivingRemoteControlEvents"))
    }

    private func handleRemote(_ action: RemoteAction) -> MPRemoteCommandHandlerStatus {
        guard let shell else { return .commandFailed }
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
        case 1: return "Jamendo：未配置 client_id（DA_JAMENDO_CLIENT_ID）"
        case 2: return "Jamendo：曲库暂不可用"
        case 3: return "Jamendo：网络不可用"
        case 4: return "Jamendo：请求过于频繁，稍后再试"
        case 5: return "Jamendo：音频解码失败"
        default: return "Jamendo：未选择曲目"
        }
    }

    private func refreshMusic() {
        guard let shell else { return }
        let state = da_music_state(shell)
        let errorCode = da_music_error(shell)
        let playing = da_music_playing(shell)
        let hasClientId = da_music_has_client_id(shell)

        let credit = musicString(4)
        let title = musicString(1)
        let artist = musicString(2)
        let album = musicString(3)
        let license = musicString(6)

        musicItem.title = playing ? "暂停音乐" : "播放 Jamendo 环境曲"
        musicItem.state = playing ? .on : .off
        musicPrevItem.isEnabled = hasClientId && state != 0
        musicNextItem.isEnabled = hasClientId && state != 0

        if !credit.isEmpty {
            musicCreditItem.title = credit
        } else if state == 1 {
            musicCreditItem.title = "Jamendo：加载中…"
        } else {
            musicCreditItem.title = musicMessage(errorCode)
        }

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

    @objc private func nextScene() {
        stepScene(1)
    }

    @objc private func openSettings() {
        settingsPanel?.show()
    }

    @objc private func recenterBall() {
        placeWindowTopRight()
    }

    @objc private func toggleAutoStart() {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                    autoStartItem.state = .off
                } else {
                    try SMAppService.mainApp.register()
                    autoStartItem.state = .on
                }
            } catch {
                NSLog("DesktopAssistant: 开机自启设置失败: \(error)")
                NSSound.beep()
            }
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
