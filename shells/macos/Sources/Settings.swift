// 设置面板：右键菜单「设置…」打开。
//
// 设计要点（DESIGN §9.1「壳只做系统集成，不写业务逻辑」的延伸）：
// - 日月轨迹、日出日落都来自 da-ffi，壳不自己算天文。
// - 壳只负责控件、UserDefaults 持久化，并把时间锁推给 core。
// - 面板是 NSPanel（utility 风格），accessory 策略下要主动 activate 才能拿到键盘焦点。
//
// 布局（2026-12 整理）：浅色磨砂底 + 分组卡片，自上而下
//   时间 → 天气 → 场景更换 → 通用 → 性能
// 每张卡片：小标题（图标 + 文字）+ 设置行（左标题、右控件、下行说明）。
// 开关统一用 TourSwitch，按钮统一用 SoftButton，避免复选框 / 圆角按钮混排。
// 内容超高时进滚动视图，不靠算总高度硬撑窗口。

import AppKit
import ServiceManagement

private func hourString(_ hour: Double) -> String {
    let h = max(0, min(24, hour))
    let hh = Int(h)
    let mm = Int(((h - Double(hh)) * 60).rounded())
    // 24:00 这种边界统一成 00:00
    if hh == 24 { return "00:00" }
    return String(format: "%02d:%02d", hh, mm < 60 ? mm : 0)
}

/// 性能优先模式的持久化开关。壳（帧循环、宠物）和设置面板共用这一份，
/// 默认关闭；打开后关掉桌面宠物、帧率砍半、shader 走省电档。
enum PerfMode {
    static let key = "da.perfMode"
    static let didChange = Notification.Name("da.perfModeChanged")

    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }

    static func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}

// MARK: - 视觉常量

private enum SettingsStyle {
    static let accent = NSColor.controlAccentColor

    static var cardFill: NSColor {
        dynamic(light: NSColor.white.withAlphaComponent(0.82),
                dark: NSColor.white.withAlphaComponent(0.07))
    }

    static var cardStroke: NSColor {
        dynamic(light: NSColor.black.withAlphaComponent(0.06),
                dark: NSColor.white.withAlphaComponent(0.09))
    }

    static var fieldFill: NSColor {
        dynamic(light: NSColor.black.withAlphaComponent(0.04),
                dark: NSColor.white.withAlphaComponent(0.08))
    }

    static var hairline: NSColor {
        dynamic(light: NSColor.black.withAlphaComponent(0.09),
                dark: NSColor.white.withAlphaComponent(0.12))
    }

    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }
}

/// 圆角卡片，浅色磨砂底上的一层“纸”。外观切换时重新取动态色。
private final class SettingsCardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = SettingsStyle.cardFill.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = SettingsStyle.cardStroke.cgColor
    }
}

/// 滚动视图的文档容器：翻转让内容从顶部往下排。
private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// 卡片内部的竖向列：加入的每一行都自动撑满列宽，
/// 免得只靠 NSStackView 的 alignment 在宽度未落定时把控件挤到中间。
private final class CardColumnStack: NSStackView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .leading
        spacing = 12
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func addArrangedSubview(_ view: NSView) {
        super.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }
}

/// 设置面板里的轻量胶囊按钮：不用系统圆角按钮，免得和自绘开关打架。
private final class SoftButton: NSButton {
    enum Style { case quiet, primary, link }

    private let style: Style
    private var hovering = false {
        didSet { applyStyle() }
    }

    init(title: String, style: Style, target: AnyObject?, action: Selector?) {
        self.style = style
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        focusRingType = .none
        font = .systemFont(ofSize: 11.5, weight: .medium)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        size.width += style == .link ? 10 : 22
        size.height = 26
        return size
    }

    override var isEnabled: Bool {
        didSet { alphaValue = isEnabled ? 1 : 0.45 }
    }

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

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    private func applyStyle() {
        switch style {
        case .primary:
            let base = hovering
                ? (SettingsStyle.accent.blended(withFraction: 0.12, of: .white) ?? SettingsStyle.accent)
                : SettingsStyle.accent
            layer?.backgroundColor = base.cgColor
            contentTintColor = .white
            layer?.borderWidth = 0
        case .quiet:
            layer?.backgroundColor = (hovering ? SettingsStyle.hairline : SettingsStyle.fieldFill).cgColor
            contentTintColor = .labelColor
            layer?.borderWidth = 1
            layer?.borderColor = SettingsStyle.cardStroke.cgColor
        case .link:
            layer?.backgroundColor = (hovering ? SettingsStyle.fieldFill : NSColor.clear).cgColor
            contentTintColor = hovering ? .labelColor : .secondaryLabelColor
            layer?.borderWidth = 0
        }
    }
}

/// 场景选择块：图标在上、名字在下，整块内容居中，选中时描边 + 淡强调色底。
/// 用 NSControl 自绘而不是 NSButton 的 imageAbove：后者算出的内容矩形略偏左，
/// 图标看着不在正中。
private final class SceneTileButton: NSControl {
    var isChosen = false {
        didSet { applyStyle() }
    }

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var hovering = false {
        didSet { applyStyle() }
    }

    init(title: String, symbol: String, tag: Int, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        self.tag = tag
        self.target = target
        self.action = action
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false

        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        titleLabel.alignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [iconView, titleLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 18),
        ])
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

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

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        sendAction(action, to: target)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { titleLabel.stringValue }

    private func applyStyle() {
        if isChosen {
            layer?.backgroundColor = SettingsStyle.accent.withAlphaComponent(0.16).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = SettingsStyle.accent.withAlphaComponent(0.55).cgColor
            iconView.contentTintColor = SettingsStyle.accent
            titleLabel.textColor = SettingsStyle.accent
        } else {
            let fill = hovering
                ? SettingsStyle.hairline
                : SettingsStyle.fieldFill
            layer?.backgroundColor = fill.cgColor
            layer?.borderWidth = 1
            layer?.borderColor = SettingsStyle.cardStroke.cgColor
            iconView.contentTintColor = .labelColor
            titleLabel.textColor = .labelColor
        }
    }
}

// MARK: - 面板

final class SettingsPanel: NSObject, NSWindowDelegate {
    static let hourKey = "da.lockHour"         // -1 = 跟随系统时间

    private static let panelWidth: CGFloat = 480

    private let shellProvider: () -> OpaquePointer?
    private let onSceneChanged: (Int) -> Void
    private let onOpenShortcuts: () -> Void
    private let onResetOnboarding: () -> Void

    private var panel: NSPanel!
    private var lockCheck: TourSwitch!
    private var hourSlider: NSSlider!
    private var hourLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var quickButtons: [SoftButton] = []
    /// 时间卡片里「固定时间」打开时才显示的两行：滑杆、五个建议时刻。
    private var sliderRow: NSStackView!
    private var quickRow: NSStackView!
    private var liveReset: SoftButton?
    private var statusTimer: Timer?
    private var mapSwitch: TourSwitch!
    private var perfCheck: TourSwitch!
    private var sceneButtons: [SceneTileButton] = []
    private var autoStartCheck: TourSwitch!
    /// 「存储路径」子页：在同一个窗口里把设置列表换成目录管理，带返回。
    private var mainScroll: NSScrollView?
    private var storagePageView: NSView?
    private var capturePathLabel: NSTextField?
    private var filesPathLabel: NSTextField?

    init(
        shellProvider: @escaping () -> OpaquePointer?,
        onSceneChanged: @escaping (Int) -> Void,
        onOpenShortcuts: @escaping () -> Void,
        onResetOnboarding: @escaping () -> Void
    ) {
        self.shellProvider = shellProvider
        self.onSceneChanged = onSceneChanged
        self.onOpenShortcuts = onOpenShortcuts
        self.onResetOnboarding = onResetOnboarding
        super.init()
    }

    // MARK: - 启动时套用上次的选择

    /// App 启动、core 就绪后调用：把上次保存的时间锁推回 core。
    static func applySaved(shell: OpaquePointer?) {
        guard let shell else { return }
        let defaults = UserDefaults.standard
        if defaults.object(forKey: hourKey) != nil {
            let hour = defaults.double(forKey: hourKey)
            da_shell_set_hour(shell, hour < 0 ? -1 : Float(hour))
        }
    }

    // MARK: - 显示面板

    /// 设置面板此刻是否露着（帧率/停渲判断要用）。
    var isShowing: Bool { panel?.isVisible ?? false }

    func show() {
        if panel == nil {
            build()
        }
        refresh()
        // 面板贴在球下方；球被拖到别处也跟着走
        if let ballWindow = NSApp.windows.first(where: { $0 !== panel && $0.isVisible }),
           let screen = ballWindow.screen ?? NSScreen.main {
            let size = panel.frame.size
            var origin = NSPoint(
                x: ballWindow.frame.midX - size.width / 2,
                y: ballWindow.frame.minY - size.height - 12
            )
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX + 12), visible.maxX - size.width - 12)
            origin.y = min(max(origin.y, visible.minY + 12), visible.maxY - size.height - 12)
            panel.setFrameOrigin(origin)
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startStatusTimer()
    }

    // MARK: - 构建

    private func build() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 560),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "仔坞Docklet · 设置"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.delegate = self
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true

        // 浅色磨砂底，与引导页 / 天气面板同一套语言。
        let backdrop = NSVisualEffectView()
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        panel.contentView = backdrop

        let cards = NSStackView()
        cards.orientation = .vertical
        cards.alignment = .leading
        cards.spacing = 14
        cards.edgeInsets = NSEdgeInsets(top: 18, left: 22, bottom: 18, right: 22)
        cards.translatesAutoresizingMaskIntoConstraints = false

        // 五张卡片同宽：都钉到内容区宽度（stack 宽度减去左右边距）。
        for card in [makeTimeCard(), makeWeatherCard(), makeSceneCard(), makeGeneralCard(), makePerfCard()] {
            cards.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: cards.widthAnchor, constant: -44).isActive = true
        }

        let doc = FlippedContainerView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(cards)
        NSLayoutConstraint.activate([
            cards.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            cards.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            cards.topAnchor.constraint(equalTo: doc.topAnchor),
            cards.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .allowed
        scroll.documentView = doc
        mainScroll = scroll
        backdrop.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: backdrop.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])

        // 宽度落定后再量高度，避免换行标签算小。
        cards.layoutSubtreeIfNeeded()
        doc.layoutSubtreeIfNeeded()
        let needed = cards.fittingSize.height
        let maxHeight = (NSScreen.main?.visibleFrame.height ?? 900) * 0.84
        let height = min(max(needed, 380), maxHeight)
        panel.setContentSize(NSSize(width: Self.panelWidth, height: height))
        panel.minSize = NSSize(width: Self.panelWidth, height: 380)
    }

    // MARK: - 卡片

    private func makeTimeCard() -> NSView {
        let column = cardColumn()

        column.addArrangedSubview(sectionHeader("时间", symbol: "clock"))

        lockCheck = TourSwitch()
        lockCheck.controlSize = .small
        lockCheck.target = self
        lockCheck.action = #selector(lockToggled)
        column.addArrangedSubview(settingRow(
            title: "固定时间",
            detail: "关闭时跟随电脑时钟；打开后可以把天色停在一天中的任意时刻。",
            control: lockCheck
        ))

        // 时刻滑杆：去掉了 25 个刻度线，只留轨道和当前值。
        hourLabel = NSTextField(labelWithString: "07:30")
        hourLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        hourLabel.textColor = SettingsStyle.accent
        hourLabel.alignment = .right
        hourLabel.translatesAutoresizingMaskIntoConstraints = false
        hourLabel.widthAnchor.constraint(equalToConstant: 56).isActive = true

        hourSlider = NSSlider(value: 12, minValue: 0, maxValue: 24, target: self, action: #selector(hourSlid))
        hourSlider.isContinuous = true
        hourSlider.numberOfTickMarks = 0
        hourSlider.allowsTickMarkValuesOnly = false
        hourSlider.controlSize = .small
        hourSlider.translatesAutoresizingMaskIntoConstraints = false

        let sliderRow = NSStackView(views: [hourSlider, hourLabel])
        self.sliderRow = sliderRow
        sliderRow.orientation = .horizontal
        sliderRow.alignment = .centerY
        sliderRow.spacing = 12
        sliderRow.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(sliderRow)

        // 快捷时刻：等宽五格，点了就锁到该时刻。
        let quickTitles = ["日出", "上午", "正午", "傍晚", "夜"]
        let quickStack = NSStackView()
        self.quickRow = quickStack
        quickStack.orientation = .horizontal
        quickStack.distribution = .fillEqually
        quickStack.spacing = 6
        quickStack.translatesAutoresizingMaskIntoConstraints = false
        for (i, title) in quickTitles.enumerated() {
            let button = SoftButton(title: title, style: .quiet, target: self, action: #selector(quickPicked(_:)))
            button.tag = i
            button.font = .systemFont(ofSize: 10.5, weight: .medium)
            quickButtons.append(button)
            quickStack.addArrangedSubview(button)
        }
        column.addArrangedSubview(quickStack)

        statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let reset = SoftButton(title: "跟随真实时间", style: .link, target: self, action: #selector(resetToLive))
        liveReset = reset
        let statusRow = NSStackView(views: [statusLabel, reset])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.distribution = .fill
        statusRow.spacing = 12
        statusRow.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(statusRow)

        return card(containing: column)
    }

    private func makeWeatherCard() -> NSView {
        let column = cardColumn()
        column.addArrangedSubview(sectionHeader("天气", symbol: "cloud.sun"))

        mapSwitch = TourSwitch()
        mapSwitch.controlSize = .small
        mapSwitch.target = self
        mapSwitch.action = #selector(mapToggled)
        mapSwitch.toolTip = "天气详情里的云层地图：雷达回波来自 RainViewer，云图来自风云卫星"
        column.addArrangedSubview(settingRow(
            title: "天气云图",
            detail: "关闭后天气详情只保留预报与趋势，不显示地图、时间轴与视野选择。",
            control: mapSwitch
        ))

        return card(containing: column)
    }

    private func makeSceneCard() -> NSView {
        let column = cardColumn()
        column.addArrangedSubview(sectionHeader("场景更换", symbol: "square.grid.2x2"))

        let sceneNames = ["山地湖", "沙漠", "海洋", "小岛", "乡村", "城市"]
        let sceneIcons = [
            "mountain.2.fill", "sun.max.fill", "water.waves",
            "leaf.fill", "house.fill", "building.2.fill",
        ]
        let row = NSStackView()
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        sceneButtons = sceneNames.enumerated().map { index, title in
            let tile = SceneTileButton(
                title: title,
                symbol: sceneIcons[index],
                tag: index,
                target: self,
                action: #selector(scenePicked(_:))
            )
            tile.heightAnchor.constraint(equalToConstant: 62).isActive = true
            row.addArrangedSubview(tile)
            return tile
        }
        column.addArrangedSubview(row)

        column.addArrangedSubview(noteLabel("点选后立即切换；球内左右箭头仍可逐景翻。"))
        return card(containing: column)
    }

    private func makeGeneralCard() -> NSView {
        let column = cardColumn()
        column.addArrangedSubview(sectionHeader("通用", symbol: "gearshape"))

        autoStartCheck = TourSwitch()
        autoStartCheck.controlSize = .small
        autoStartCheck.target = self
        autoStartCheck.action = #selector(autoStartToggled)
        column.addArrangedSubview(settingRow(
            title: "开机自启动",
            detail: "登录后自动把悬浮球放回桌面。",
            control: autoStartCheck
        ))

        column.addArrangedSubview(settingRow(
            title: "存储路径",
            detail: "截屏、录屏和收到文件的落盘目录，点开一处改。",
            control: SoftButton(title: "管理", style: .quiet, target: self, action: #selector(openStoragePaths))
        ))

        column.addArrangedSubview(settingRow(
            title: "快捷键",
            detail: "截屏、录屏、备忘和网上邻居的组合键。",
            control: SoftButton(title: "设置", style: .quiet, target: self, action: #selector(openShortcuts))
        ))

        column.addArrangedSubview(settingRow(
            title: "重新设置",
            detail: "重新走一遍昵称、权限和偏好设置。",
            control: SoftButton(title: "引导", style: .quiet, target: self, action: #selector(resetOnboarding))
        ))

        return card(containing: column)
    }

    private func makePerfCard() -> NSView {
        let column = cardColumn()
        column.addArrangedSubview(sectionHeader("性能", symbol: "bolt"))

        perfCheck = TourSwitch()
        perfCheck.controlSize = .small
        perfCheck.target = self
        perfCheck.action = #selector(perfToggled)
        column.addArrangedSubview(settingRow(
            title: "性能优先",
            detail: "关闭桌面宠物，渲染降到 15fps，云层走省电档。",
            control: perfCheck
        ))

        return card(containing: column)
    }

    // MARK: - 小部件

    private func cardColumn() -> NSStackView {
        CardColumnStack(frame: .zero)
    }

    private func card(containing content: NSView) -> NSView {
        let card = SettingsCardView()
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
        return card
    }

    private func sectionHeader(_ text: String, symbol: String) -> NSView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        icon.contentTintColor = .tertiaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [icon, label, spacer])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.distribution = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    /// 一行设置：标题在左、控件在右，说明另起一行。
    private func settingRow(title: String, detail: String?, control: NSView) -> NSView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 12.5)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .left
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        control.setContentHuggingPriority(.required, for: .horizontal)

        let header = NSStackView(views: [titleLabel, control])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        header.spacing = 12
        header.translatesAutoresizingMaskIntoConstraints = false

        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 3
        column.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true

        if let detail {
            let note = noteLabel(detail)
            column.setCustomSpacing(3, after: header)
            column.addArrangedSubview(note)
            note.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        return column
    }

    private func noteLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.preferredMaxLayoutWidth = 380
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    // MARK: - 数据 <-> 控件

    /// 固定时间关掉时，滑杆、五个建议时刻和「跟随真实时间」一起收起来，只留一行状态。
    private func updateTimeControls(locked: Bool) {
        hourSlider.isEnabled = locked
        sliderRow?.isHidden = !locked
        quickRow?.isHidden = !locked
        liveReset?.isHidden = !locked
        for button in quickButtons { button.isEnabled = locked }
    }

    private func refresh() {
        guard shellProvider() != nil else { return }

        // 时间锁
        let savedHour = UserDefaults.standard.object(forKey: Self.hourKey) as? Double ?? -1
        let locked = savedHour >= 0
        lockCheck.state = locked ? .on : .off
        let shownHour = locked ? savedHour : currentLocalHour()
        hourSlider.doubleValue = shownHour
        hourLabel.stringValue = hourString(shownHour)
        updateTimeControls(locked: locked)
        updateQuickTitles()
        updateStatus()
        mapSwitch.state = WeatherMapPanel.isCloudMapEnabled ? .on : .off
        perfCheck.state = PerfMode.isOn ? .on : .off
        updateSceneButtons()
        refreshAutoStart()
    }

    private func updateSceneButtons() {
        let current = max(0, UserDefaults.standard.integer(forKey: "da.sceneIndex"))
        for tile in sceneButtons {
            tile.isChosen = tile.tag == current
        }
    }

    private func refreshAutoStart() {
        if #available(macOS 13.0, *) {
            autoStartCheck.state = SMAppService.mainApp.status == .enabled ? .on : .off
        } else {
            autoStartCheck.state = .off
        }
    }

    private func currentLocalHour() -> Double {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: Date())
        return Double(comps.hour ?? 0) + Double(comps.minute ?? 0) / 60.0
    }

    private func updateQuickTitles() {
        guard let shell = shellProvider() else { return }
        let rise = da_shell_sunrise(shell)
        let set = da_shell_sunset(shell)
        let titles: [String] = [
            rise > 0 ? "日出 \(hourString(Double(rise)))" : "日出 —",
            "上午 10:00",
            "正午 12:00",
            set > 0 ? "日落 \(hourString(Double(set)))" : "日落 —",
            "夜 22:00",
        ]
        for (i, button) in quickButtons.enumerated() where i < titles.count {
            button.title = titles[i]
        }
    }

    private func updateStatus() {
        guard let shell = shellProvider() else { return }
        let alt = da_shell_sun_alt(shell)
        let az = da_shell_sun_az(shell)
        let day = da_shell_daylight(shell)
        guard alt.isFinite else { return }
        let phase: String
        switch alt {
        case 10...: phase = "白天"
        case 0..<10: phase = "低角度"
        case -6..<0: phase = "晨昏"
        default: phase = "夜"
        }
        let stamp = lockCheck.state == .on ? hourString(hourSlider.doubleValue) : hourString(currentLocalHour())
        statusLabel.stringValue = String(
            format: "%@ %@ · 太阳 %.1f° · 方位 %.0f° · 昼 %.2f",
            stamp, phase, alt, az, day
        )
        if lockCheck.state == .off {
            // 跟随模式下时间和滑杆也跟着走，直观看到"现在在一天中的哪一刻"
            hourSlider.doubleValue = currentLocalHour()
            hourLabel.stringValue = hourString(currentLocalHour())
        }
    }

    private func startStatusTimer() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.updateStatus()
        }
        if let statusTimer {
            statusTimer.tolerance = 0.2
            RunLoop.main.add(statusTimer, forMode: .common)
        }
    }

    private func stopStatusTimer() {
        statusTimer?.invalidate()
        statusTimer = nil
    }

    // MARK: - 动作

    @objc private func mapToggled() {
        WeatherMapPanel.setCloudMapEnabled(mapSwitch.state == .on)
    }

    @objc private func perfToggled() {
        PerfMode.set(perfCheck.state == .on)
    }

    @objc private func lockToggled() {
        guard let shell = shellProvider() else { return }
        let locked = lockCheck.state == .on
        updateTimeControls(locked: locked)
        applyHour(locked ? hourSlider.doubleValue : nil, shell: shell)
        updateStatus()
    }

    @objc private func hourSlid() {
        guard let shell = shellProvider() else { return }
        // 拖动滑杆本身就意味着要锁定时间
        if lockCheck.state == .off {
            lockCheck.state = .on
            updateTimeControls(locked: true)
        }
        hourLabel.stringValue = hourString(hourSlider.doubleValue)
        applyHour(hourSlider.doubleValue, shell: shell)
        updateStatus()
    }

    @objc private func quickPicked(_ sender: NSButton) {
        guard let shell = shellProvider() else { return }
        let hour: Double
        switch sender.tag {
        case 0: hour = da_shell_sunrise(shell) > 0 ? Double(da_shell_sunrise(shell)) : 6.5
        case 1: hour = 10
        case 2: hour = 12
        case 3: hour = da_shell_sunset(shell) > 0 ? Double(da_shell_sunset(shell)) : 17.5
        default: hour = 22
        }
        lockCheck.state = .on
        updateTimeControls(locked: true)
        hourSlider.doubleValue = hour
        hourLabel.stringValue = hourString(hour)
        applyHour(hour, shell: shell)
        updateStatus()
    }

    @objc private func resetToLive() {
        guard let shell = shellProvider() else { return }
        lockCheck.state = .off
        updateTimeControls(locked: false)
        applyHour(nil, shell: shell)
        updateStatus()
    }

    @objc private func scenePicked(_ sender: NSControl) {
        let index = min(max(sender.tag, 0), sceneButtons.count - 1)
        onSceneChanged(index)
        updateSceneButtons()
    }

    // MARK: - 存储路径子页

    @objc private func openStoragePaths() {
        guard let backdrop = panel?.contentView else { return }
        if storagePageView == nil {
            storagePageView = buildStoragePage()
        }
        guard let page = storagePageView else { return }
        if page.superview == nil {
            backdrop.addSubview(page)
            NSLayoutConstraint.activate([
                page.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
                page.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
                page.topAnchor.constraint(equalTo: backdrop.topAnchor),
                page.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
            ])
        }
        mainScroll?.isHidden = true
        page.isHidden = false
        refreshStorageSheet()
    }

    @objc private func hideStoragePage() {
        storagePageView?.isHidden = true
        mainScroll?.isHidden = false
    }

    private func buildStoragePage() -> NSView {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let back = SoftButton(title: "‹ 返回", style: .quiet, target: self, action: #selector(hideStoragePage))
        let title = NSTextField(labelWithString: "存储路径")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .labelColor
        title.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [back, title, spacer])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 10
        header.translatesAutoresizingMaskIntoConstraints = false

        let captureSection = makeStorageSection(
            caption: "截屏 / 录屏",
            hint: "截图窗口点「存储」、录屏另存为都默认到这里。",
            buttons: [
                SoftButton(title: "修改…", style: .quiet, target: self, action: #selector(changeCaptureDir)),
                SoftButton(title: "打开", style: .quiet, target: self, action: #selector(openCaptureDir)),
                SoftButton(title: "恢复默认", style: .quiet, target: self, action: #selector(resetCaptureDir)),
            ]
        )
        capturePathLabel = captureSection.pathLabel

        let filesSection = makeStorageSection(
            caption: "文件接收",
            hint: "对方发来的图片、文件都存进这个文件夹。",
            buttons: [
                SoftButton(title: "修改…", style: .quiet, target: self, action: #selector(changeReceiveDir)),
                SoftButton(title: "打开", style: .quiet, target: self, action: #selector(openReceiveDir)),
            ]
        )
        filesPathLabel = filesSection.pathLabel

        let column = NSStackView(views: [header, captureSection.view, filesSection.view])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 14
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)

        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            column.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            column.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            header.widthAnchor.constraint(equalTo: column.widthAnchor),
            captureSection.view.widthAnchor.constraint(equalTo: column.widthAnchor),
            filesSection.view.widthAnchor.constraint(equalTo: column.widthAnchor),
        ])
        return root
    }

    /// 子页里的一个目录区块：小标题 + 路径 + 几个按钮。
    private func makeStorageSection(caption: String, hint: String, buttons: [NSView]) -> (view: NSView, pathLabel: NSTextField) {
        let head = NSTextField(labelWithString: caption)
        head.font = .systemFont(ofSize: 11.5, weight: .semibold)
        head.textColor = .secondaryLabelColor
        head.translatesAutoresizingMaskIntoConstraints = false

        let path = noteLabel("")
        path.font = .systemFont(ofSize: 11.5)
        path.lineBreakMode = .byTruncatingMiddle
        path.maximumNumberOfLines = 1

        let tip = noteLabel(hint)
        tip.font = .systemFont(ofSize: 11)

        let row = NSStackView(views: buttons)
        row.orientation = .horizontal
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false

        let column = NSStackView(views: [head, path, row, tip])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 6
        column.translatesAutoresizingMaskIntoConstraints = false
        path.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        tip.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true

        let card = SettingsCardView()
        card.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            column.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            column.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            column.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
        ])
        return (card, path)
    }

    private func refreshStorageSheet() {
        let capture = CaptureOutput.directory.path
        capturePathLabel?.stringValue = CaptureOutput.isCustom ? capture : "\(capture)（默认）"
        let files = currentReceiveDir()
        filesPathLabel?.stringValue = files.isEmpty ? "（还没设置）" : files
    }

    private func currentReceiveDir() -> String {
        guard let shell = shellProvider() else { return "" }
        var buf = [CChar](repeating: 0, count: 128 * 1024)
        guard da_transfer_snapshot(shell, &buf, buf.count) == 0 else { return "" }
        let json = String(cString: buf)
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ""
        }
        return obj["receive_dir"] as? String ?? ""
    }

    @objc private func changeCaptureDir() {
        // 子页在设置窗口里，目录选择直接走模态，避免再叠一层 sheet。
        CaptureOutput.chooseDirectory(sheetFor: nil) { [weak self] _ in
            self?.refreshStorageSheet()
        }
    }

    @objc private func resetCaptureDir() {
        CaptureOutput.setDirectory(nil)
        refreshStorageSheet()
    }

    @objc private func openCaptureDir() {
        NSWorkspace.shared.open(CaptureOutput.directory)
    }

    @objc private func changeReceiveDir() {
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
        refreshStorageSheet()
    }

    @objc private func openReceiveDir() {
        let path = currentReceiveDir()
        guard !path.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }

    @objc private func openShortcuts() {
        onOpenShortcuts()
    }

    @objc private func resetOnboarding() {
        panel.close()
        onResetOnboarding()
    }

    @objc private func autoStartToggled() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("DesktopAssistant: 开机自启设置失败: \(error)")
            NSSound.beep()
        }
        refreshAutoStart()
    }

    private func applyHour(_ hour: Double?, shell: OpaquePointer) {
        if let hour {
            da_shell_set_hour(shell, Float(hour))
            UserDefaults.standard.set(hour, forKey: Self.hourKey)
        } else {
            da_shell_set_hour(shell, -1)
            UserDefaults.standard.set(-1.0, forKey: Self.hourKey)
        }
    }

    func windowWillClose(_ notification: Notification) {
        stopStatusTimer()
    }
}