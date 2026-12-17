// 启动引导页（Tour 风格）。
//
// 结构：步骤计数 + 分段进度 + 聚光主视觉 + 单一主操作的浮动卡片，
// 浅色磨砂玻璃底，与天气 / 设置面板同一套原生语言；逐页展示：
// 功能介绍 → 设备昵称 → 权限请求（定位 / 录屏）→ 偏好设置 → 完成。
//
// 引导期间由 AppDelegate 隐藏悬浮球与桌面宠物；点「确定」后面板淡出，
// 悬浮球在面板原位淡入并滑到屏幕右上角（见 main.swift finishOnboarding）。
//
// 壳只做 UI 与 UserDefaults 持久化：时间锁经 SettingsPanel.hourKey 同口径，
// 固定城市经 WeatherService 取数；昵称新增 da.deviceNickname，供后续局域网互传使用。

import AppKit
import CoreGraphics
import CoreLocation
import QuartzCore

// MARK: - 主题

private enum TourTheme {
    static let accent = NSColor.controlAccentColor


    static let sheetSize = NSSize(width: 520, height: 640)
    static let sideInset: CGFloat = 28

    static var surface: NSColor {
        dynamic(
            light: NSColor.white.withAlphaComponent(0.66),
            dark: NSColor(calibratedWhite: 0.10, alpha: 0.72)
        )
    }

    static var cardFill: NSColor {
        dynamic(
            light: NSColor.white.withAlphaComponent(0.78),
            dark: NSColor.white.withAlphaComponent(0.07)
        )
    }

    static var cardStroke: NSColor {
        dynamic(
            light: NSColor.black.withAlphaComponent(0.07),
            dark: NSColor.white.withAlphaComponent(0.10)
        )
    }

    static var fieldFill: NSColor {
        dynamic(
            light: NSColor.black.withAlphaComponent(0.045),
            dark: NSColor.white.withAlphaComponent(0.08)
        )
    }

    static var hairline: NSColor {
        dynamic(
            light: NSColor.black.withAlphaComponent(0.10),
            dark: NSColor.white.withAlphaComponent(0.14)
        )
    }

    /// 动态色：同一个语义色在浅色 / 深色外观下各取一支。
    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }
}

// MARK: - 引导页控制器

final class OnboardingWindowController: NSObject, NSWindowDelegate, NSTextFieldDelegate {

    // MARK: 对外契约

    /// 引导完成标记；true 后启动直接进悬浮球。
    static let doneKey = "da.onboardingDone"
    /// 设备昵称（局域网互传会用到）。空值时回落到主机名。
    static let nicknameKey = "da.deviceNickname"
    /// 与设置面板的时间锁同口径：da.lockHour >= 0 即锁定。
    static let lockHourKey = SettingsPanel.hourKey

    enum Page: Int, CaseIterable {
        case features, device, permissions, settings, done

        var caption: String {
            switch self {
            case .features: return "认识它"
            case .device: return "这台设备"
            case .permissions: return "权限"
            case .settings: return "偏好"
            case .done: return "完成"
            }
        }

        var isLast: Bool { self == .done }
    }

    // MARK: 依赖

    private let shellProvider: () -> OpaquePointer?
    /// 完成时悬浮球最终落点（屏幕坐标）；壳负责算，引导页只负责动画。
    private let ballFrameProvider: () -> NSRect?
    private let onComplete: () -> Void
    private let onCancel: () -> Void

    // MARK: 视图

    private(set) var panel: NSPanel!
    private var contentArea = NSView()
    private var currentPageView: NSView?
    private var stepLabel = NSTextField(labelWithString: "")
    private var stepCaptionLabel = NSTextField(labelWithString: "")
    private var progress = StepProgressView()
    private var backButton: PillButton!
    private var forwardButton: PillButton!
    private var closeButton: PillButton!

    private var currentPage: Page = .features

    // 权限页
    private var locationToggle: TourSwitch?
    private var locationStatus: NSTextField?
    private var locationLink: PillButton?
    private var screenToggle: TourSwitch?
    private var screenStatus: NSTextField?
    private var screenLink: PillButton?
    private var screenRequested = false
    // 天气云图（本机开关，不是系统权限）
    private var cloudMapToggle: TourSwitch?
    private var cloudMapStatus: NSTextField?

    // 设备页
    private var nicknameField: NSTextField?

    // 设置页
    private var lockSwitch: TourSwitch?
    private var timeArea: NSView?
    private var hourSlider: NSSlider?
    private var hourValueLabel: NSTextField?
    private var quickButtons: [PillButton] = []
    private var citySwitch: TourSwitch?
    private var cityArea: NSView?
    private var cityField: NSTextField?
    private var captureDirLabel: NSTextField?
    private var filesDirLabel: NSTextField?

    // 观察者
    private var observers: [NSObjectProtocol] = []

    // MARK: 生命周期

    init(
        shellProvider: @escaping () -> OpaquePointer?,
        ballFrameProvider: @escaping () -> NSRect?,
        onComplete: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.shellProvider = shellProvider
        self.ballFrameProvider = ballFrameProvider
        self.onComplete = onComplete
        self.onCancel = onCancel
        super.init()
    }

    deinit {
        removeObservers()
    }

    func show() {
        if panel == nil { build() }
        // 回归钩子：`DA_TOUR_PAGE=1…5` 直接落在指定页，方便截图验收。
        let start = Int(ProcessInfo.processInfo.environment["DA_TOUR_PAGE"] ?? "")
            .flatMap { Page(rawValue: $0 - 1) } ?? .features
        transition(to: start, animated: false)
        centerOnMainScreen()
        panel.alphaValue = 1
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeFirstResponder(nil)
        observe()
        refreshPermissions()
    }

    /// 关闭并释放面板；再次打开会重新建一套（避免复用已关闭窗口的脏状态）。
    func close() {
        removeObservers()
        panel?.orderOut(nil)
        panel = nil
        currentPageView = nil
    }

    /// 完成动画专用：面板交出去继续参与形变，所以不 orderOut。
    /// 做法：把当前这一页抓成一张快照，换成一个没有 Auto Layout 的纯视图，
    /// 之后壳把窗口收成 250×250 时，快照会等比缩下去——读到的是整页被压成球，
    /// 而不是文字被裁掉两边。
    func detachForMorph(completion: @escaping (NSPanel?) -> Void) {
        removeObservers()
        let morphPanel = panel
        panel = nil
        currentPageView = nil
        guard let morphPanel, let root = morphPanel.contentView else {
            completion(morphPanel)
            return
        }

        let size = root.bounds.size
        let card = NSView(frame: NSRect(origin: .zero, size: size))
        card.wantsLayer = true
        card.layer?.cornerRadius = 26
        card.layer?.cornerCurve = .continuous
        card.layer?.masksToBounds = true
        card.layer?.backgroundColor = TourTheme.surface.cgColor

        if let snapshot = captureSnapshot(of: morphPanel, root: root, size: size) {
            let imageView = NSImageView(frame: NSRect(origin: .zero, size: size))
            imageView.image = snapshot
            imageView.imageScaling = .scaleAxesIndependently
            imageView.autoresizingMask = [.width, .height]
            card.addSubview(imageView)
        }

        card.autoresizingMask = [.width, .height]
        let host = NSView(frame: NSRect(origin: .zero, size: size))
        host.addSubview(card)
        morphPanel.contentView = host
        completion(morphPanel)
    }

    /// 抓一张“当前页面”的像素：直接渲染根图层树，收缩时整张图跟着一起缩。
    private func captureSnapshot(of panel: NSPanel, root: NSView, size: NSSize) -> NSImage? {
        guard
            let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds),
            let context = NSGraphicsContext(bitmapImageRep: rep)
        else { return nil }
        root.displayIfNeeded()
        root.cacheDisplay(in: root.bounds, to: rep)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        root.layer?.render(in: context.cgContext)
        NSGraphicsContext.restoreGraphicsState()
        let snapshot = NSImage(size: size)
        snapshot.addRepresentation(rep)
        return snapshot
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // 交给壳统一收尾；异步一拍，避免在窗口回调里释放面板。
        DispatchQueue.main.async { [weak self] in self?.onCancel() }
        return false
    }

    // MARK: 窗口骨架

    private func build() {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: TourTheme.sheetSize),
            styleMask: [.titled, .fullSizeContentView, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "仔坞Docklet · 引导"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.delegate = self
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        self.panel = panel

        // 底板：圆角 + 磨砂 + 一层浅色罩，保证暗色壁纸上也够干净。
        let root = NSView(frame: NSRect(origin: .zero, size: TourTheme.sheetSize))
        root.wantsLayer = true
        root.layer?.cornerRadius = 26
        root.layer?.cornerCurve = .continuous
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1
        root.layer?.borderColor = TourTheme.hairline.cgColor
        panel.contentView = root

        let blur = NSVisualEffectView(frame: root.bounds)
        blur.material = .popover
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.autoresizingMask = [.width, .height]
        root.addSubview(blur)

        let tint = NSView(frame: root.bounds)
        tint.wantsLayer = true
        tint.layer?.backgroundColor = TourTheme.surface.cgColor
        tint.autoresizingMask = [.width, .height]
        root.addSubview(tint)

        // 顶栏：步骤计数 + 说明，右上角关闭。
        stepLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        stepLabel.textColor = TourTheme.accent
        stepLabel.translatesAutoresizingMaskIntoConstraints = false

        stepCaptionLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        stepCaptionLabel.textColor = .tertiaryLabelColor
        stepCaptionLabel.translatesAutoresizingMaskIntoConstraints = false

        closeButton = PillButton(title: "", style: .icon, target: self, action: #selector(cancelTapped))
        closeButton.imageName = "xmark"
        closeButton.keyEquivalent = "\u{1b}"
        closeButton.toolTip = "关闭引导（Esc）"

        progress.translatesAutoresizingMaskIntoConstraints = false

        contentArea.translatesAutoresizingMaskIntoConstraints = false

        backButton = PillButton(title: "上一步", style: .link, target: self, action: #selector(goBack))
        forwardButton = PillButton(title: "下一步", style: .primary, target: self, action: #selector(goForward))
        forwardButton.keyEquivalent = "\r"

        root.addSubview(stepLabel)
        root.addSubview(stepCaptionLabel)
        root.addSubview(closeButton)
        root.addSubview(progress)
        root.addSubview(contentArea)
        root.addSubview(backButton)
        root.addSubview(forwardButton)

        NSLayoutConstraint.activate([
            stepLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 26),
            stepLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: TourTheme.sideInset),

            stepCaptionLabel.centerYAnchor.constraint(equalTo: stepLabel.centerYAnchor),
            stepCaptionLabel.leadingAnchor.constraint(equalTo: stepLabel.trailingAnchor, constant: 10),
            stepCaptionLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -12),

            closeButton.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            closeButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            progress.topAnchor.constraint(equalTo: stepLabel.bottomAnchor, constant: 12),
            progress.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: TourTheme.sideInset),
            progress.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -TourTheme.sideInset),

            contentArea.topAnchor.constraint(equalTo: progress.bottomAnchor, constant: 22),
            contentArea.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: TourTheme.sideInset),
            contentArea.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -TourTheme.sideInset),
            contentArea.bottomAnchor.constraint(equalTo: forwardButton.topAnchor, constant: -18),

            forwardButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            forwardButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -22),

            backButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            backButton.centerYAnchor.constraint(equalTo: forwardButton.centerYAnchor),
        ])
    }

    private func centerOnMainScreen() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(
            NSPoint(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2
            )
        )
    }

    private func observe() {
        removeObservers()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: WeatherService.locationStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.refreshPermissions() })
        // 从系统设置返回、授权弹窗关闭都要立刻刷新状态。
        observers.append(center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.refreshPermissions() })
    }

    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    // MARK: 翻页

    @objc private func goBack() {
        guard currentPage.rawValue > Page.features.rawValue else { return }
        commitFields()
        transition(to: Page(rawValue: currentPage.rawValue - 1)!, animated: true)
    }

    @objc private func goForward() {
        guard currentPage != .done else {
            finish()
            return
        }
        // 权限页最后一站先收走输入焦点，避免带着半截输入进入下一步。
        panel.makeFirstResponder(nil)
        commitFields()
        transition(to: Page(rawValue: currentPage.rawValue + 1)!, animated: true)
    }

    @objc private func cancelTapped() {
        onCancel()
    }

    private func transition(to page: Page, animated: Bool) {
        currentPage = page
        resetPageReferences()

        let next = makePage(page)
        next.translatesAutoresizingMaskIntoConstraints = false
        next.alphaValue = animated ? 0 : 1

        let previous = currentPageView
        contentArea.addSubview(next)
        NSLayoutConstraint.activate([
            next.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            next.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
            next.topAnchor.constraint(equalTo: contentArea.topAnchor),
            next.bottomAnchor.constraint(lessThanOrEqualTo: contentArea.bottomAnchor),
        ])
        currentPageView = next

        if let previous {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                previous.animator().alphaValue = 0
            }, completionHandler: {
                previous.removeFromSuperview()
            })
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.26
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                next.animator().alphaValue = 1
            })
        }

        // 顶栏与导航
        stepLabel.stringValue = String(format: "%02d", page.rawValue + 1)
        stepCaptionLabel.stringValue = "/ \(String(format: "%02d", Page.allCases.count))  \(page.caption)"
        progress.current = page.rawValue
        backButton.isHidden = page == .features
        forwardButton.setText(page.isLast ? "确定" : "下一步")
        refreshPermissions()
    }

    private func resetPageReferences() {
        locationToggle = nil
        locationStatus = nil
        locationLink = nil
        screenToggle = nil
        screenStatus = nil
        screenLink = nil
        cloudMapToggle = nil
        cloudMapStatus = nil
        nicknameField = nil
        lockSwitch = nil
        timeArea = nil
        hourSlider = nil
        hourValueLabel = nil
        quickButtons = []
        citySwitch = nil
        cityArea = nil
        cityField = nil
        captureDirLabel = nil
        filesDirLabel = nil
    }

    private func finish() {
        panel.makeFirstResponder(nil)
        commitFields()
        UserDefaults.standard.set(true, forKey: Self.doneKey)
        removeObservers()
        onComplete()
    }

    // MARK: - 各页

    private func makePage(_ page: Page) -> NSView {
        switch page {
        case .features: return makeFeaturesPage()
        case .device: return makeDevicePage()
        case .permissions: return makePermissionsPage()
        case .settings: return makeSettingsPage()
        case .done: return makeDonePage()
        }
    }

    // MARK: 第 1 页 · 功能介绍

    private func makeFeaturesPage() -> NSView {
        let stack = pageStack()

        stack.addArrangedSubview(titleLabel("把一个小世界放进桌面"))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(bodyLabel(
            "在屏幕一角，替你留一点天色、一点声音，和几件顺手的小事。",
            size: 13
        ))

        let deck = FeatureDeckView(items: FeatureDeckView.items)
        stack.setCustomSpacing(18, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(deck)
        deck.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        deck.heightAnchor.constraint(equalToConstant: 320).isActive = true

        let hint = noteLabel("点一下最上面的卡片，它会沉到堆底")
        stack.setCustomSpacing(6, after: deck)
        stack.addArrangedSubview(hint)

        stack.addArrangedSubview(flexibleSpace())
        return stack
    }

    // MARK: 第 2 页 · 设备昵称

    private func makeDevicePage() -> NSView {
        let stack = pageStack()

        stack.addArrangedSubview(centered(SpotlightView(symbol: "laptopcomputer", diameter: 84)))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(titleLabel("给这台 Mac 起个名字"))
        stack.addArrangedSubview(bodyLabel(
            "它会出现在球的菜单里；以后局域网互传，别的设备也靠这个名字找到你。",
            size: 13
        ))

        // 昵称卡片
        let card = makeCard()
        let caption = fieldCaption("设备昵称")
        let field = NSTextField(string: Self.savedNickname())
        field.font = .systemFont(ofSize: 20, weight: .semibold)
        field.textColor = .labelColor
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.placeholderString = "例如：书房里的 Mac"
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        nicknameField = field

        let fieldBox = NSView()
        fieldBox.wantsLayer = true
        fieldBox.layer?.cornerRadius = 10
        fieldBox.layer?.backgroundColor = TourTheme.fieldFill.cgColor
        fieldBox.translatesAutoresizingMaskIntoConstraints = false
        fieldBox.addSubview(field)

        let hint = NSTextField(labelWithString: "默认取本机电脑名，随时可以改；最多 24 个字符。")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        hint.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(caption)
        card.addSubview(fieldBox)
        card.addSubview(hint)
        NSLayoutConstraint.activate([
            caption.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            caption.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),

            fieldBox.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 8),
            fieldBox.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            fieldBox.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            fieldBox.heightAnchor.constraint(equalToConstant: 44),

            field.leadingAnchor.constraint(equalTo: fieldBox.leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: fieldBox.trailingAnchor, constant: -12),
            field.centerYAnchor.constraint(equalTo: fieldBox.centerYAnchor),

            hint.topAnchor.constraint(equalTo: fieldBox.bottomAnchor, constant: 8),
            hint.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            hint.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -16),
            hint.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        ])
        stack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let info = NSStackView()
        info.orientation = .vertical
        info.spacing = 6
        info.alignment = .leading
        info.translatesAutoresizingMaskIntoConstraints = false
        info.addArrangedSubview(infoRow("系统", Self.osDescription()))
        info.addArrangedSubview(infoRow("主机名", Self.hostName()))
        info.addArrangedSubview(infoRow("天气城市", Self.weatherPlaceText()))
        stack.addArrangedSubview(info)
        info.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(flexibleSpace())
        return stack
    }

    // MARK: 第 3 页 · 权限

    private func makePermissionsPage() -> NSView {
        let stack = pageStack()

        stack.addArrangedSubview(titleLabel("先开几个权限"))
        stack.addArrangedSubview(bodyLabel(
            "前两项由系统弹窗授权，只在本机使用；天气云图是本机开关，随时能关。",
            size: 13
        ))

        // 定位
        let locationCard = makeCard()
        let locationRow = PermissionRow(
            symbol: "location.fill",
            title: "定位",
            detail: "天气预报与 5km 云图需要你的位置。"
        )
        locationRow.toggle.target = self
        locationRow.toggle.action = #selector(locationSwitchToggled(_:))
        locationRow.settingsLink.target = self
        locationRow.settingsLink.action = #selector(openLocationSettings)
        locationToggle = locationRow.toggle
        locationStatus = locationRow.status
        locationLink = locationRow.settingsLink
        locationCard.addSubview(locationRow)
        pin(locationRow, to: locationCard)
        stack.addArrangedSubview(locationCard)
        locationCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 屏幕录制
        let screenCard = makeCard()
        let screenRow = PermissionRow(
            symbol: "display",
            title: "屏幕录制",
            detail: "矩形截屏、滚动长截屏与录屏都需要它；授权后需重启一次 App 生效。"
        )
        screenRow.toggle.target = self
        screenRow.toggle.action = #selector(screenSwitchToggled(_:))
        screenRow.settingsLink.target = self
        screenRow.settingsLink.action = #selector(openScreenSettings)
        screenToggle = screenRow.toggle
        screenStatus = screenRow.status
        screenLink = screenRow.settingsLink
        screenCard.addSubview(screenRow)
        pin(screenRow, to: screenCard)
        stack.addArrangedSubview(screenCard)
        screenCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 天气云图：不是系统权限，只在本机开关，控制天气详情里的地图与水汽图层。
        let mapCard = makeCard()
        let mapRow = PermissionRow(
            symbol: "cloud.sun.fill",
            title: "天气云图",
            detail: "天气详情里的云层地图：雷达回波来自 RainViewer，云图来自风云卫星（NSMC FY-4B）。"
        )
        mapRow.toggle.target = self
        mapRow.toggle.action = #selector(cloudMapToggled(_:))
        cloudMapToggle = mapRow.toggle
        cloudMapStatus = mapRow.status
        mapCard.addSubview(mapRow)
        pin(mapRow, to: mapCard)
        stack.addArrangedSubview(mapCard)
        mapCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        updateCloudMapRow()

        stack.addArrangedSubview(noteLabel("未授权时开关保持关闭；点了开关会弹系统授权框，拒绝后可从「打开系统设置」手动开启。"))
        stack.addArrangedSubview(flexibleSpace())
        return stack
    }

    @objc private func cloudMapToggled(_ sender: TourSwitch) {
        WeatherMapPanel.setCloudMapEnabled(sender.state == .on)
        updateCloudMapRow()
    }

    @objc private func locationSwitchToggled(_ sender: TourSwitch) {
        if sender.state == .on {
            switch WeatherService.shared.locationState {
            case .denied:
                openPrivacyPane("Privacy_LocationServices")
            default:
                WeatherService.shared.requestPreciseLocation()
            }
        } else {
            // 系统授权 App 无法主动撤销，只能把人送到设置页；回来会按真实状态刷新。
            openPrivacyPane("Privacy_LocationServices")
        }
        // 授权框是异步的：稍等一拍再按真实状态回填，避免开关先跳回关闭。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.refreshPermissions()
        }
    }

    @objc private func screenSwitchToggled(_ sender: TourSwitch) {
        if sender.state == .off {
            openPrivacyPane("Privacy_ScreenCapture")
            return
        }
        if CGPreflightScreenCaptureAccess() { return }
        screenRequested = true
        // 授权弹窗是同步阻塞的，别卡住面板。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = CGRequestScreenCaptureAccess()
            DispatchQueue.main.async {
                self?.refreshPermissions()
                // 系统弹窗关闭后状态可能延迟一拍。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self?.refreshPermissions()
                }
            }
        }
    }

    @objc private func openLocationSettings() {
        openPrivacyPane("Privacy_LocationServices")
    }

    @objc private func openScreenSettings() {
        openPrivacyPane("Privacy_ScreenCapture")
    }

    private func openPrivacyPane(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// 天气云图：本机开关，状态直接读 UserDefaults。
    private func updateCloudMapRow() {
        guard let cloudMapToggle, let cloudMapStatus else { return }
        let enabled = WeatherMapPanel.isCloudMapEnabled
        cloudMapToggle.state = enabled ? .on : .off
        cloudMapStatus.stringValue = enabled
            ? "已开启 · 天气详情显示地图与云层"
            : "已关闭 · 天气详情不显示地图与时间轴"
        cloudMapStatus.textColor = enabled ? .systemGreen : .tertiaryLabelColor
    }

    private func refreshPermissions() {
        updateCloudMapRow()
        // 只在权限页存在时更新；其它页无需处理。
        guard let locationToggle, let locationStatus, let locationLink,
              let screenToggle, let screenStatus, let screenLink
        else { return }

        let state = WeatherService.shared.locationState
        locationToggle.state = (state == .ready || state == .locating) ? .on : .off
        switch state {
        case .ready:
            locationStatus.stringValue = "已授权"
            locationStatus.textColor = .systemGreen
        case .locating:
            locationStatus.stringValue = "正在获取位置…"
            locationStatus.textColor = TourTheme.accent
        case .denied:
            locationStatus.stringValue = "已被系统关闭"
            locationStatus.textColor = .systemOrange
        case .unauthorized:
            locationStatus.stringValue = "尚未授权"
            locationStatus.textColor = .tertiaryLabelColor
        }
        locationLink.isHidden = state != .denied

        let granted = CGPreflightScreenCaptureAccess()
        screenToggle.state = granted ? .on : .off
        if granted {
            screenStatus.stringValue = "已授权 · 重启 App 后生效"
            screenStatus.textColor = .systemGreen
            screenLink.isHidden = true
        } else {
            screenStatus.stringValue = screenRequested ? "尚未开启，可去系统设置勾选" : "尚未授权"
            screenStatus.textColor = screenRequested ? .systemOrange : .tertiaryLabelColor
            screenLink.isHidden = !screenRequested
        }
    }

    // MARK: 第 4 页 · 偏好设置

    private func makeSettingsPage() -> NSView {
        let stack = pageStack()
        stack.addArrangedSubview(titleLabel("按你的习惯来"))
        stack.addArrangedSubview(bodyLabel(
            "默认都跟着这台电脑走；关掉开关才会展开手动设置，右键菜单里也能随时改。",
            size: 13
        ))

        // 时间：开关 = 使用电脑时间（on 时锁关闭）
        let timeSwitch = TourSwitch()
        timeSwitch.controlSize = .small
        timeSwitch.target = self
        timeSwitch.action = #selector(timeToggled(_:))
        lockSwitch = timeSwitch
        let timeExtra = makeTimeArea()
        timeArea = timeExtra
        let timeCard = settingsCard(
            title: "使用电脑时间",
            detail: "跟随系统时钟，球里的天色随时间自然变化。",
            toggle: timeSwitch,
            extra: timeExtra
        )
        stack.addArrangedSubview(timeCard)
        timeCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 城市：开关 = 使用当前位置城市（on 时不用固定城市）
        let locationSwitch = TourSwitch()
        locationSwitch.controlSize = .small
        locationSwitch.target = self
        locationSwitch.action = #selector(cityToggled(_:))
        citySwitch = locationSwitch
        let cityExtra = makeCityArea()
        cityArea = cityExtra
        let cityCard = settingsCard(
            title: "使用当前位置城市",
            detail: "用定位取当前城市的天气；关掉后可以指定一个固定城市。",
            toggle: locationSwitch,
            extra: cityExtra
        )
        stack.addArrangedSubview(cityCard)
        cityCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // 存储路径：截屏 / 录屏和收到的文件放哪儿，装好后在设置里也能改。
        let storageCard = makeStorageCard()
        stack.addArrangedSubview(storageCard)
        storageCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(noteLabel("设置都会立刻生效；存储路径之后也能在右键菜单 → 设置 里改。"))
        stack.addArrangedSubview(flexibleSpace())

        // 回灌当前值：lockHour >= 0 表示已经锁定时间，此时“使用电脑时间”为关。
        let savedHour = UserDefaults.standard.object(forKey: Self.lockHourKey) as? Double ?? -1
        timeSwitch.state = savedHour >= 0 ? .off : .on
        if savedHour >= 0 { hourSlider?.doubleValue = savedHour }
        updateTimeArea()
        let useFixedCity = WeatherService.useFixedCity()
        locationSwitch.state = useFixedCity ? .off : .on
        updateCityArea()
        refreshStorageCard()
        return stack
    }

    // MARK: 存储路径卡（引导页第 4 页）

    /// 一张卡两行：标题在左、当前目录当说明，「修改…」靠右。
    private func makeStorageCard() -> NSView {
        let card = makeCard()

        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 10
        column.translatesAutoresizingMaskIntoConstraints = false

        let head = NSTextField(labelWithString: "存储路径")
        head.font = .systemFont(ofSize: 13.5, weight: .semibold)
        head.textColor = .labelColor
        column.addArrangedSubview(head)

        let capture = makeStorageRow(title: "截屏 / 录屏", action: #selector(changeCaptureDirInTour))
        captureDirLabel = capture.path
        column.addArrangedSubview(capture.row)
        capture.row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true

        let files = makeStorageRow(title: "文件接收", action: #selector(changeFilesDirInTour))
        filesDirLabel = files.path
        column.addArrangedSubview(files.row)
        files.row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true

        card.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            column.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            column.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            column.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        ])
        return card
    }

    private func makeStorageRow(title: String, action: Selector) -> (row: NSView, path: NSTextField) {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 12.5)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let button = PillButton(title: "修改…", style: .quiet, target: self, action: action)
        button.setSmallFont()
        button.setContentHuggingPriority(.required, for: .horizontal)

        let header = NSStackView(views: [titleLabel, button])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        header.spacing = 12
        header.translatesAutoresizingMaskIntoConstraints = false

        let path = NSTextField(labelWithString: "")
        path.font = .systemFont(ofSize: 11)
        path.textColor = .tertiaryLabelColor
        path.lineBreakMode = .byTruncatingMiddle
        path.alignment = .left
        path.translatesAutoresizingMaskIntoConstraints = false

        let column = NSStackView(views: [header, path])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 2
        column.translatesAutoresizingMaskIntoConstraints = false
        header.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        path.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        return (column, path)
    }

    private func refreshStorageCard() {
        let capture = CaptureOutput.directory.path
        captureDirLabel?.stringValue = CaptureOutput.isCustom ? capture : "\(capture)（默认）"
        let files = currentReceiveDir()
        filesDirLabel?.stringValue = files.isEmpty ? "（还没设置）" : files
    }

    private func currentReceiveDir() -> String {
        guard let shell = shellProvider() else { return "" }
        var buf = [CChar](repeating: 0, count: 128 * 1024)
        guard da_transfer_snapshot(shell, &buf, buf.count) == 0 else { return "" }
        guard let data = String(cString: buf).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ""
        }
        return obj["receive_dir"] as? String ?? ""
    }

    @objc private func changeCaptureDirInTour() {
        CaptureOutput.chooseDirectory(sheetFor: panel) { [weak self] _ in
            self?.refreshStorageCard()
        }
    }

    @objc private func changeFilesDirInTour() {
        guard let shell = shellProvider() else { return }
        let picker = NSOpenPanel()
        picker.title = "选择文件接收文件夹"
        picker.prompt = "用这个"
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.allowsMultipleSelection = false
        let dir = currentReceiveDir()
        if !dir.isEmpty { picker.directoryURL = URL(fileURLWithPath: dir, isDirectory: true) }
        guard picker.runModal() == .OK, let url = picker.url else { return }
        if url.path.withCString({ da_transfer_set_receive_dir(shell, $0) }) != 0 {
            let alert = NSAlert()
            alert.messageText = "这个文件夹不可写"
            alert.informativeText = "换一个文件夹试试。"
            alert.runModal()
            return
        }
        refreshStorageCard()
    }

    /// 设置卡片：标题 + 开关 + 说明 +（可选）展开区。
    private func settingsCard(title: String, detail: String, toggle: TourSwitch, extra: NSView?) -> NSView {
        let card = makeCard()

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let header = NSStackView(views: [titleLabel, toggle])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        header.spacing = 12
        header.translatesAutoresizingMaskIntoConstraints = false

        let detailLabel = NSTextField(labelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11.5)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.maximumNumberOfLines = 2
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 4
        content.translatesAutoresizingMaskIntoConstraints = false
        content.addArrangedSubview(header)
        content.addArrangedSubview(detailLabel)
        header.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        detailLabel.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        if let extra {
            content.setCustomSpacing(12, after: detailLabel)
            content.addArrangedSubview(extra)
            extra.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }

        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        ])
        return card
    }

    // MARK: 时间设置区（同右键菜单「设置」里的时间输入）

    private func makeTimeArea() -> NSView {
        let area = NSView()
        area.translatesAutoresizingMaskIntoConstraints = false

        let savedHour = UserDefaults.standard.object(forKey: Self.lockHourKey) as? Double ?? currentLocalHour()
        let slider = NSSlider(value: max(0, min(24, savedHour)), minValue: 0, maxValue: 24, target: self, action: #selector(hourSlid(_:)))
        slider.isContinuous = true
        slider.numberOfTickMarks = 25
        slider.allowsTickMarkValuesOnly = false
        slider.controlSize = .small
        slider.translatesAutoresizingMaskIntoConstraints = false
        hourSlider = slider

        let value = NSTextField(labelWithString: Self.hourText(savedHour))
        value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        value.textColor = TourTheme.accent
        value.alignment = .right
        value.translatesAutoresizingMaskIntoConstraints = false
        hourValueLabel = value

        let row = NSStackView(views: [slider, value])
        row.orientation = .horizontal
        row.spacing = 10
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        value.widthAnchor.constraint(equalToConstant: 44).isActive = true

        let quick = NSStackView()
        quick.orientation = .horizontal
        quick.distribution = .fillEqually
        quick.spacing = 6
        quick.translatesAutoresizingMaskIntoConstraints = false
        let titles = ["日出", "上午", "正午", "傍晚", "夜"]
        quickButtons = []
        for (index, title) in titles.enumerated() {
            let button = PillButton(title: title, style: .quiet, target: self, action: #selector(quickPicked(_:)))
            button.tag = index
            button.setSmallFont()
            quickButtons.append(button)
            quick.addArrangedSubview(button)
        }

        area.addSubview(row)
        area.addSubview(quick)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: area.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: area.trailingAnchor),
            row.topAnchor.constraint(equalTo: area.topAnchor),

            quick.leadingAnchor.constraint(equalTo: area.leadingAnchor),
            quick.trailingAnchor.constraint(equalTo: area.trailingAnchor),
            quick.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 8),
            quick.bottomAnchor.constraint(equalTo: area.bottomAnchor),
        ])
        return area
    }

    private func updateTimeArea() {
        guard let lockSwitch, let timeArea, let hourSlider, let hourValueLabel else { return }
        let useComputerTime = lockSwitch.state == .on
        timeArea.isHidden = useComputerTime
        timeArea.alphaValue = useComputerTime ? 0 : 1

        let hour = UserDefaults.standard.object(forKey: Self.lockHourKey) as? Double ?? currentLocalHour()
        hourValueLabel.stringValue = Self.hourText(hour)
        if !useComputerTime {
            hourSlider.doubleValue = max(0, min(24, hour))
        }
        hourSlider.isEnabled = !useComputerTime
        for button in quickButtons { button.isEnabled = !useComputerTime }
    }

    @objc private func timeToggled(_ sender: TourSwitch) {
        let defaults = UserDefaults.standard
        if sender.state == .on {
            // 使用电脑时间 = 解开时间锁。
            defaults.set(-1.0, forKey: Self.lockHourKey)
            if let shell = shellProvider() { da_shell_set_hour(shell, -1) }
            hourSlider?.doubleValue = currentLocalHour()
        } else {
            let hour = currentLocalHour()
            defaults.set(hour, forKey: Self.lockHourKey)
            if let shell = shellProvider() { da_shell_set_hour(shell, Float(hour)) }
            hourSlider?.doubleValue = hour
            hourSlider?.isEnabled = true
        }
        updateTimeArea()
    }

    @objc private func hourSlid(_ sender: NSSlider) {
        guard lockSwitch?.state == .off else { return }
        let hour = sender.doubleValue
        hourValueLabel?.stringValue = Self.hourText(hour)
        UserDefaults.standard.set(hour, forKey: Self.lockHourKey)
        if let shell = shellProvider() { da_shell_set_hour(shell, Float(hour)) }
    }

    @objc private func quickPicked(_ sender: PillButton) {
        let hour: Double
        if let shell = shellProvider() {
            switch sender.tag {
            case 0: hour = da_shell_sunrise(shell) > 0 ? Double(da_shell_sunrise(shell)) : 6.5
            case 1: hour = 10
            case 2: hour = 12
            case 3: hour = da_shell_sunset(shell) > 0 ? Double(da_shell_sunset(shell)) : 17.5
            default: hour = 22
            }
        } else {
            hour = [6.5, 10, 12, 17.5, 22][max(0, min(4, sender.tag))]
        }
        lockSwitch?.state = .off
        hourSlider?.doubleValue = hour
        hourValueLabel?.stringValue = Self.hourText(hour)
        UserDefaults.standard.set(hour, forKey: Self.lockHourKey)
        if let shell = shellProvider() { da_shell_set_hour(shell, Float(hour)) }
        updateTimeArea()
    }

    // MARK: 城市设置区

    private func makeCityArea() -> NSView {
        let area = NSView()
        area.translatesAutoresizingMaskIntoConstraints = false

        let field = NSTextField(string: UserDefaults.standard.string(forKey: WeatherService.fixedCityKey) ?? "")
        field.placeholderString = "城市名，如：北京、上海、Tokyo"
        field.font = .systemFont(ofSize: 12.5)
        field.bezelStyle = .roundedBezel
        field.controlSize = .large
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        cityField = field

        area.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: area.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: area.trailingAnchor),
            field.topAnchor.constraint(equalTo: area.topAnchor),
            field.bottomAnchor.constraint(equalTo: area.bottomAnchor),
            field.heightAnchor.constraint(equalToConstant: 30),
        ])
        return area
    }

    private func updateCityArea() {
        guard let citySwitch, let cityArea else { return }
        let useLocation = citySwitch.state == .on
        cityArea.isHidden = useLocation
        cityArea.alphaValue = useLocation ? 0 : 1
        cityField?.isEnabled = !useLocation
    }

    @objc private func cityToggled(_ sender: TourSwitch) {
        if sender.state == .on {
            // 使用当前位置城市：关掉固定城市，回到系统定位。
            UserDefaults.standard.set(false, forKey: WeatherService.useFixedCityKey)
            updateCityArea()
            WeatherService.shared.applyFixedCity()
        } else {
            updateCityArea()
            let city = cityField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if city.isEmpty {
                panel.makeFirstResponder(cityField)
            } else {
                UserDefaults.standard.set(true, forKey: WeatherService.useFixedCityKey)
                UserDefaults.standard.set(city, forKey: WeatherService.fixedCityKey)
                WeatherService.shared.applyFixedCity()
            }
        }
    }

    // MARK: 第 5 页 · 完成

    private func makeDonePage() -> NSView {
        let stack = pageStack()

        stack.addArrangedSubview(centered(SpotlightView(symbol: "checkmark", diameter: 100)))
        stack.setCustomSpacing(2, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(titleLabel("一切就绪"))
        stack.addArrangedSubview(bodyLabel(
            "点「确定」，它会缩成一团光落到右上角。点小球或菜单栏图标都能打开菜单。",
            size: 13
        ))

        let summary = makeCard()
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.spacing = 0
        rows.alignment = .leading
        rows.translatesAutoresizingMaskIntoConstraints = false

        let items: [(String, String)] = [
            ("设备", Self.savedNickname()),
            ("天气", Self.weatherSummaryText()),
            ("时间", Self.lockSummaryText()),
        ]
        for (index, item) in items.enumerated() {
            let row = summaryRow(item.0, item.1)
            rows.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            if index < items.count - 1 {
                let line = NSView()
                line.wantsLayer = true
                line.layer?.backgroundColor = TourTheme.cardStroke.cgColor
                line.translatesAutoresizingMaskIntoConstraints = false
                rows.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
                line.heightAnchor.constraint(equalToConstant: 1).isActive = true
            }
        }
        summary.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: summary.topAnchor, constant: 6),
            rows.leadingAnchor.constraint(equalTo: summary.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: summary.trailingAnchor),
            rows.bottomAnchor.constraint(equalTo: summary.bottomAnchor, constant: -6),
        ])
        stack.addArrangedSubview(summary)
        summary.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(flexibleSpace())
        return stack
    }

    // MARK: - 持久化

    /// 昵称与城市字段在翻页 / 完成时统一落盘，避免只按了「确定」没触发失焦回调。
    private func commitFields() {
        if let nicknameField { saveNickname(nicknameField.stringValue) }
        if let cityField, citySwitch?.state == .off {
            let city = cityField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !city.isEmpty {
                UserDefaults.standard.set(true, forKey: WeatherService.useFixedCityKey)
                UserDefaults.standard.set(city, forKey: WeatherService.fixedCityKey)
                WeatherService.shared.applyFixedCity()
            }
        }
    }

    private func saveNickname(_ raw: String) {
        UserDefaults.standard.set(Self.normalizedNickname(raw), forKey: Self.nicknameKey)
    }

    /// 设备名统一口径：去空白、最多 24 字、空值回落主机名。
    static func normalizedNickname(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count > 24 { name = String(name.prefix(24)) }
        if name.isEmpty { name = hostName() }
        return name
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === nicknameField {
            saveNickname(field.stringValue)
            field.stringValue = Self.savedNickname()
        } else if field === cityField {
            let city = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if citySwitch?.state == .off {
                if city.isEmpty {
                    // 空城市等于没设置：开关回到「当前位置城市」，别停在一个取不到数的状态。
                    citySwitch?.state = .on
                    updateCityArea()
                    UserDefaults.standard.set(false, forKey: WeatherService.useFixedCityKey)
                } else {
                    UserDefaults.standard.set(true, forKey: WeatherService.useFixedCityKey)
                    UserDefaults.standard.set(city, forKey: WeatherService.fixedCityKey)
                }
                WeatherService.shared.applyFixedCity()
            }
        }
    }

    // MARK: 静态取值

    static func savedNickname() -> String {
        let saved = UserDefaults.standard.string(forKey: nicknameKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let saved, !saved.isEmpty { return saved }
        return hostName()
    }

    static func hostName() -> String {
        let host = ProcessInfo.processInfo.hostName
        return host.split(separator: ".").first.map(String.init) ?? host
    }

    private static func osDescription() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion)"
    }

    private static func weatherPlaceText() -> String {
        if let name = WeatherService.shared.place?.name { return name }
        if WeatherService.useFixedCity(), let city = WeatherService.fixedCity(), !city.isEmpty { return city }
        return "授权定位后自动获取"
    }

    private static func weatherSummaryText() -> String {
        if WeatherService.useFixedCity(), let city = WeatherService.fixedCity(), !city.isEmpty {
            return "固定城市 · \(city)"
        }
        return "当前位置"
    }

    private static func lockSummaryText() -> String {
        let hour = UserDefaults.standard.object(forKey: lockHourKey) as? Double ?? -1
        return hour >= 0 ? "固定 \(hourText(hour))" : "跟随电脑"
    }

    private func currentLocalHour() -> Double {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: Date())
        return Double(comps.hour ?? 0) + Double(comps.minute ?? 0) / 60.0
    }

    private static func hourText(_ hour: Double) -> String {
        let h = max(0, min(24, hour))
        let hh = Int(h)
        let mm = Int(((h - Double(hh)) * 60).rounded())
        if hh == 24 { return "00:00" }
        return String(format: "%02d:%02d", hh, mm < 60 ? mm : 0)
    }

    // MARK: - 组件工厂

    private func pageStack() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private func makeCard() -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.cornerCurve = .continuous
        card.layer?.backgroundColor = TourTheme.cardFill.cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = TourTheme.cardStroke.cgColor
        card.translatesAutoresizingMaskIntoConstraints = false
        return card
    }

    private func pin(_ child: NSView, to card: NSView) {
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            child.topAnchor.constraint(equalTo: card.topAnchor),
            child.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
    }

    private func titleLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 24, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func bodyLabel(_ text: String, size: CGFloat) -> NSTextField {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        let label = NSTextField(labelWithString: "")
        label.attributedStringValue = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: size),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style,
            ]
        )
        label.maximumNumberOfLines = 0
        label.cell?.wraps = true
        label.cell?.isScrollable = false
        label.preferredMaxLayoutWidth = TourTheme.sheetSize.width - TourTheme.sideInset * 2
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func noteLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .tertiaryLabelColor
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2
        // 不限制最大宽度的话，单行固有宽度会把整页撑得比面板还宽。
        label.preferredMaxLayoutWidth = TourTheme.sheetSize.width - TourTheme.sideInset * 2
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func fieldCaption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .tertiaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func infoRow(_ name: String, _ value: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .firstBaseline
        row.translatesAutoresizingMaskIntoConstraints = false

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 11.5)
        nameLabel.textColor = .tertiaryLabelColor
        nameLabel.widthAnchor.constraint(equalToConstant: 60).isActive = true

        let valueLabel = NSTextField(labelWithString: value)
        valueLabel.font = .systemFont(ofSize: 11.5)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.lineBreakMode = .byTruncatingTail

        row.addArrangedSubview(nameLabel)
        row.addArrangedSubview(valueLabel)
        return row
    }

    private func summaryRow(_ name: String, _ value: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 12
        row.alignment = .centerY
        row.edgeInsets = NSEdgeInsets(top: 11, left: 16, bottom: 11, right: 16)
        row.translatesAutoresizingMaskIntoConstraints = false

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 12)
        nameLabel.textColor = .tertiaryLabelColor
        nameLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true

        let valueLabel = NSTextField(labelWithString: value)
        valueLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        valueLabel.textColor = .labelColor
        valueLabel.alignment = .right
        valueLabel.lineBreakMode = .byTruncatingTail

        row.addArrangedSubview(nameLabel)
        row.addArrangedSubview(valueLabel)
        valueLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])
        return wrapper
    }

    private func centered(_ view: NSView) -> NSView {
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(view)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
            view.topAnchor.constraint(equalTo: wrapper.topAnchor),
            view.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            wrapper.heightAnchor.constraint(equalTo: view.heightAnchor),
        ])
        return wrapper
    }

    private func flexibleSpace() -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.init(1), for: .vertical)
        view.setContentCompressionResistancePriority(.init(1), for: .vertical)
        view.heightAnchor.constraint(greaterThanOrEqualToConstant: 1).isActive = true
        return view
    }
}

// MARK: - 分段进度

private final class StepProgressView: NSView {
    var current: Int = 0 {
        didSet { needsDisplay = true }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 4)
    }

    override func draw(_ dirtyRect: NSRect) {
        let count = OnboardingWindowController.Page.allCases.count
        let gap: CGFloat = 6
        let width = (bounds.width - gap * CGFloat(count - 1)) / CGFloat(count)
        guard width > 0 else { return }
        for i in 0..<count {
            let rect = NSRect(
                x: CGFloat(i) * (width + gap),
                y: (bounds.height - 4) / 2,
                width: width,
                height: 4
            )
            let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
            if i < current {
                TourTheme.accent.setFill()
            } else if i == current {
                TourTheme.accent.withAlphaComponent(0.55).setFill()
            } else {
                TourTheme.hairline.withAlphaComponent(0.55).setFill()
            }
            path.fill()
        }
    }
}

// MARK: - 聚光主视觉

private final class SpotlightView: NSView {
    private let tint: NSColor
    private let diameter: CGFloat
    private let symbolView = NSImageView()

    init(symbol: String, tint: NSColor = TourTheme.accent, diameter: CGFloat) {
        self.tint = tint
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        translatesAutoresizingMaskIntoConstraints = false

        let config = NSImage.SymbolConfiguration(pointSize: 30, weight: .medium)
        symbolView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        symbolView.contentTintColor = tint
        symbolView.imageScaling = .scaleProportionallyUpOrDown
        symbolView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(symbolView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
            symbolView.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: centerYAnchor),
            symbolView.widthAnchor.constraint(equalToConstant: 34),
            symbolView.heightAnchor.constraint(equalToConstant: 34),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)

        // 外圈同心环：Tour 的「聚光」隐喻，克制到只在边缘留影。
        for (index, ratio) in [0.50, 0.385, 0.27].enumerated() {
            let radius = diameter * ratio
            let ring = NSBezierPath(ovalIn: NSRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            ))
            ring.lineWidth = 1
            tint.withAlphaComponent(0.10 + CGFloat(index) * 0.05).setStroke()
            ring.stroke()
        }

        // 中心柔光
        if let gradient = NSGradient(colors: [
            tint.withAlphaComponent(0.22),
            tint.withAlphaComponent(0.02),
        ]) {
            let glow = NSBezierPath(ovalIn: NSRect(
                x: center.x - diameter * 0.32,
                y: center.y - diameter * 0.32,
                width: diameter * 0.64,
                height: diameter * 0.64
            ))
            gradient.draw(in: glow, relativeCenterPosition: .zero)
        }
    }
}

// MARK: - 功能卡片牌堆

/// 第一页的功能牌堆：一张张海报卡按固定的错位叠在一起，
/// 点任意一张露出的部分，就把它翻到最前面。文字只留标题和一句说明。
private final class FeatureDeckView: NSView {
    struct Item {
        let symbol: String
        let title: String
        let blurb: String
        let colors: (NSColor, NSColor)
    }

    static let items: [Item] = [
        Item(symbol: "pawprint.fill", title: "桌面宠物",
             blurb: "会从球里跳出来散步的小猫。",
             colors: (NSColor.systemOrange.withAlphaComponent(0.34),
                      NSColor.systemPink.withAlphaComponent(0.20))),
        Item(symbol: "waveform", title: "环境音与音乐",
             blurb: "雨声、风声，按天气自动铺底。",
             colors: (NSColor.systemTeal.withAlphaComponent(0.30),
                      NSColor.systemBlue.withAlphaComponent(0.18))),
        Item(symbol: "cloud.sun.fill", title: "天气",
             blurb: "天色、气温与逐小时预报。",
             colors: (NSColor.systemBlue.withAlphaComponent(0.28),
                      NSColor.systemCyan.withAlphaComponent(0.20))),
        Item(symbol: "camera.viewfinder", title: "截屏与录屏",
             blurb: "矩形、滚动长截屏与录屏。",
             colors: (NSColor.systemIndigo.withAlphaComponent(0.26),
                      NSColor.systemPurple.withAlphaComponent(0.18))),
        Item(symbol: "arrow.left.arrow.right", title: "网上邻居",
             blurb: "局域网里直接传文件、发消息。",
             colors: (NSColor.systemGreen.withAlphaComponent(0.28),
                      NSColor.systemTeal.withAlphaComponent(0.18))),
        Item(symbol: "doc.text.magnifyingglass", title: "文档助手",
             blurb: "PDF 拆页、DOCX 转换、ZIP 解压。",
             colors: (NSColor.systemYellow.withAlphaComponent(0.32),
                      NSColor.systemOrange.withAlphaComponent(0.20))),
        Item(symbol: "printer.fill", title: "简单打印",
             blurb: "选中文件，一键排版打印。",
             colors: (NSColor.systemGray.withAlphaComponent(0.24),
                      NSColor.systemPurple.withAlphaComponent(0.14))),
    ]

    private let cardSize = NSSize(width: 370, height: 205)
    private var cards: [FeatureCardView] = []
    /// 从前到后的顺序，存 items 的下标。
    private var order: [Int] = []

    init(items: [Item]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        order = Array(items.indices)
        for index in items.indices {
            let card = FeatureCardView(item: items[index], index: index, total: items.count)
            card.onPick = { [weak self] in self?.advance() }
            addSubview(card)
            cards.append(card)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        place(animated: false)
    }

    /// 点最上面那张：它滑到堆底，下一张接上来，循环翻看。
    private func advance() {
        guard order.count > 1 else { return }
        let front = order.removeFirst()
        order.append(front)
        place(animated: true)
    }

    private func place(animated: Bool) {
        guard bounds.width > 0 else { return }
        var frames: [(FeatureCardView, NSRect, CGFloat)] = []
        for (depth, itemIndex) in order.enumerated() {
            let card = cards[itemIndex]
            let origin = CGPoint(
                x: 8 + CGFloat(depth) * 10,
                y: 22 + CGFloat(depth) * 10
            )
            let rect = NSRect(origin: origin, size: cardSize)
            // 左右交替一点点角度，看起来像随手摊开的一叠牌。
            let angle = CGFloat(depth) * (depth % 2 == 0 ? 1.5 : -1.5)
            frames.append((card, rect, angle))
        }

        // 先按「从后往前」的顺序重新挂一遍，最后挂上的就是最前面那张。
        for itemIndex in order.reversed() {
            addSubview(cards[itemIndex], positioned: .above, relativeTo: nil)
        }

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                for (card, rect, angle) in frames {
                    card.animator().frame = rect
                    card.frameCenterRotation = angle
                }
            }
        } else {
            for (card, rect, angle) in frames {
                card.frame = rect
                card.frameCenterRotation = angle
            }
        }
    }
}

/// 一张功能海报卡：渐变底 + 一个大号符号水印 + 标题和一句说明。
private final class FeatureCardView: NSView {
    var onPick: (() -> Void)?

    private let gradient = CAGradientLayer()

    init(item: FeatureDeckView.Item, index: Int, total: Int) {
        super.init(frame: NSRect(x: 0, y: 0, width: 370, height: 205))
        wantsLayer = true
        layer?.cornerRadius = 20
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
        layer?.backgroundColor = NSColor.white.cgColor

        gradient.frame = bounds
        gradient.colors = [item.colors.0.cgColor, item.colors.1.cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 0)
        gradient.endPoint = CGPoint(x: 1, y: 1)
        gradient.cornerRadius = 20
        layer?.insertSublayer(gradient, at: 0)

        let indexLabel = NSTextField(labelWithString: String(format: "%02d / %02d", index + 1, total))
        indexLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        indexLabel.textColor = .secondaryLabelColor

        // 简约功能图标：白底圆角小块 + 一枚符号，和标题同一行。
        let iconTile = NSView()
        iconTile.wantsLayer = true
        iconTile.layer?.cornerRadius = 11
        iconTile.layer?.cornerCurve = .continuous
        iconTile.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.72).cgColor
        iconTile.layer?.borderWidth = 1
        iconTile.layer?.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: item.title)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        icon.contentTintColor = NSColor.labelColor.withAlphaComponent(0.72)
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconTile.addSubview(icon)

        let titleLabel = NSTextField(labelWithString: item.title)
        titleLabel.font = .systemFont(ofSize: 16.5, weight: .semibold)
        titleLabel.textColor = .labelColor

        let blurbLabel = NSTextField(wrappingLabelWithString: item.blurb)
        blurbLabel.font = .systemFont(ofSize: 11.5)
        blurbLabel.textColor = .secondaryLabelColor

        // 右下角一枚很淡的大符号，充当海报底纹。
        let watermark = NSImageView()
        watermark.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)
        watermark.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 46, weight: .regular)
        watermark.contentTintColor = NSColor.labelColor.withAlphaComponent(0.12)
        watermark.imageScaling = .scaleProportionallyDown

        [indexLabel, iconTile, titleLabel, blurbLabel, watermark].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }

        NSLayoutConstraint.activate([
            indexLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            indexLabel.topAnchor.constraint(equalTo: topAnchor, constant: 18),

            iconTile.leadingAnchor.constraint(equalTo: indexLabel.leadingAnchor),
            iconTile.topAnchor.constraint(equalTo: indexLabel.bottomAnchor, constant: 10),
            iconTile.widthAnchor.constraint(equalToConstant: 40),
            iconTile.heightAnchor.constraint(equalToConstant: 40),

            icon.centerXAnchor.constraint(equalTo: iconTile.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconTile.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),

            titleLabel.leadingAnchor.constraint(equalTo: iconTile.trailingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: iconTile.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: watermark.leadingAnchor, constant: -8),

            blurbLabel.leadingAnchor.constraint(equalTo: indexLabel.leadingAnchor),
            blurbLabel.topAnchor.constraint(equalTo: iconTile.bottomAnchor, constant: 12),
            blurbLabel.widthAnchor.constraint(equalToConstant: 236),

            watermark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            watermark.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            watermark.widthAnchor.constraint(equalToConstant: 66),
            watermark.heightAnchor.constraint(equalToConstant: 66),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        onPick?()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

// MARK: - 权限行

private final class PermissionRow: NSView {
    let toggle = TourSwitch()
    let detail = NSTextField(labelWithString: "")
    let status = NSTextField(labelWithString: "")
    let settingsLink = PillButton(title: "打开系统设置", style: .link, target: nil, action: nil)

    init(symbol: String, title: String, detail text: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let iconTile = IconTile(symbol: symbol)
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        // 文案变长时宁可换行，也不要把整块面板顶宽。
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        toggle.controlSize = .small
        toggle.translatesAutoresizingMaskIntoConstraints = false

        detail.stringValue = text
        detail.font = .systemFont(ofSize: 11.5)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byWordWrapping
        detail.maximumNumberOfLines = 3
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.translatesAutoresizingMaskIntoConstraints = false

        status.font = .systemFont(ofSize: 11)
        status.textColor = .tertiaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.translatesAutoresizingMaskIntoConstraints = false

        settingsLink.isHidden = true

        addSubview(iconTile)
        addSubview(titleLabel)
        addSubview(toggle)
        addSubview(detail)
        addSubview(status)
        addSubview(settingsLink)

        NSLayoutConstraint.activate([
            iconTile.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            iconTile.topAnchor.constraint(equalTo: topAnchor, constant: 16),

            titleLabel.leadingAnchor.constraint(equalTo: iconTile.trailingAnchor, constant: 11),
            titleLabel.centerYAnchor.constraint(equalTo: iconTile.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -12),

            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            toggle.centerYAnchor.constraint(equalTo: iconTile.centerYAnchor),

            detail.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            detail.topAnchor.constraint(equalTo: iconTile.bottomAnchor, constant: 8),

            status.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            status.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 6),
            status.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),

            settingsLink.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            settingsLink.leadingAnchor.constraint(equalTo: status.trailingAnchor, constant: 6),
            settingsLink.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - 图标块

private final class IconTile: NSView {
    init(symbol: String, muted: Bool = false) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = TourTheme.accent.withAlphaComponent(muted ? 0.07 : 0.12).cgColor
        translatesAutoresizingMaskIntoConstraints = false

        let imageView = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        imageView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        imageView.contentTintColor = muted ? .secondaryLabelColor : TourTheme.accent
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 32),
            heightAnchor.constraint(equalToConstant: 32),
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 18),
            imageView.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - 胶囊按钮

private final class PillButton: NSButton {
    enum Style { case primary, quiet, link, icon }

    private let style: Style
    private var hovering = false
    private var iconName: String?

    var imageName: String? {
        get { iconName }
        set {
            iconName = newValue
            applyStyle()
        }
    }

    init(title: String, style: Style, target: AnyObject?, action: Selector?) {
        self.style = style
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        focusRingType = .none
        font = .systemFont(ofSize: 13, weight: .medium)
        translatesAutoresizingMaskIntoConstraints = false
        let fixedHeight: CGFloat
        switch style {
        case .icon: fixedHeight = 28
        case .quiet: fixedHeight = 28
        case .link: fixedHeight = 26
        case .primary: fixedHeight = 34
        }
        heightAnchor.constraint(equalToConstant: fixedHeight).isActive = true
        if style == .icon {
            widthAnchor.constraint(equalToConstant: 28).isActive = true
        }
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    func setText(_ text: String) {
        title = text
        applyStyle()
    }

    /// 快捷时间按钮等窄场景用的小号字。
    func setSmallFont() {
        font = .systemFont(ofSize: 11, weight: .medium)
        applyStyle()
    }

    override var isEnabled: Bool {
        didSet { applyStyle() }
    }

    override var intrinsicContentSize: NSSize {
        if style == .icon { return NSSize(width: 28, height: 28) }
        var size = super.intrinsicContentSize
        size.width += style == .link ? 4 : (style == .quiet ? 22 : 32)
        size.height = style == .quiet ? 28 : (style == .link ? 26 : 34)
        return size    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        applyStyle()
    }

    private func applyStyle() {
        var textColor: NSColor
        var background: NSColor

        switch style {
        case .primary:
            background = hovering ? TourTheme.accent.blended(withFraction: 0.12, of: .white) ?? TourTheme.accent
                : TourTheme.accent
            textColor = .white
        case .quiet:
            background = hovering ? TourTheme.hairline.withAlphaComponent(0.20) : TourTheme.fieldFill
            textColor = .labelColor
        case .link:
            background = hovering ? TourTheme.hairline.withAlphaComponent(0.16) : .clear
            textColor = .secondaryLabelColor
        case .icon:
            background = hovering ? TourTheme.hairline.withAlphaComponent(0.20) : .clear
            textColor = .secondaryLabelColor
        }

        layer?.backgroundColor = background.cgColor
        switch style {
        case .icon: layer?.cornerRadius = 14
        case .quiet: layer?.cornerRadius = 8
        case .link: layer?.cornerRadius = 13
        case .primary: layer?.cornerRadius = 17
        }

        if style == .icon, let iconName {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            image = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            imagePosition = .imageOnly
            contentTintColor = textColor
            attributedTitle = NSAttributedString(string: "")
        } else {
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: font ?? NSFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: textColor,
                ]
            )
            image = nil
        }

        alphaValue = isEnabled ? 1 : 0.45
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
    }
}
