// 设置面板：时间锁（固定本地时刻）。
//
// 设计要点（DESIGN §9.1「壳只做系统集成，不写业务逻辑」的延伸）：
// - 日月轨迹、日出日落都来自 da-ffi，壳不自己算天文。
// - 壳只负责控件、UserDefaults 持久化，并把时间锁推给 core。
// - 面板是 NSPanel（utility 风格），accessory 策略下要主动 activate 才能拿到键盘焦点。

import AppKit

private func hourString(_ hour: Double) -> String {
    let h = max(0, min(24, hour))
    let hh = Int(h)
    let mm = Int(((h - Double(hh)) * 60).rounded())
    // 24:00 这种边界统一成 00:00
    if hh == 24 { return "00:00" }
    return String(format: "%02d:%02d", hh, mm < 60 ? mm : 0)
}

final class SettingsPanel: NSObject, NSWindowDelegate {
    static let hourKey = "da.lockHour"         // -1 = 跟随系统时间

    private let shellProvider: () -> OpaquePointer?

    private var panel: NSPanel!
    private var lockCheck: NSButton!
    private var hourSlider: NSSlider!
    private var hourLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var quickButtons: [NSButton] = []
    private var statusTimer: Timer?

    init(shellProvider: @escaping () -> OpaquePointer?) {
        self.shellProvider = shellProvider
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

    private func build() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 260),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "桌面小助理 · 设置"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.delegate = self
        panel.hidesOnDeactivate = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        // ---- 时间 ----
        stack.addArrangedSubview(sectionTitle("时间"))

        lockCheck = NSButton(
            checkboxWithTitle: "固定时间（不跟随系统时钟）",
            target: self,
            action: #selector(lockToggled)
        )
        lockCheck.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(lockCheck)

        hourLabel = monoLabel("07:30", size: 13, weight: .medium)
        hourSlider = NSSlider(value: 12, minValue: 0, maxValue: 24, target: self, action: #selector(hourSlid))
        hourSlider.isContinuous = true
        hourSlider.numberOfTickMarks = 25
        hourSlider.allowsTickMarkValuesOnly = false
        hourSlider.translatesAutoresizingMaskIntoConstraints = false
        let sliderRow = NSStackView(views: [hourSlider, hourLabel])
        sliderRow.orientation = .horizontal
        sliderRow.spacing = 12
        sliderRow.alignment = .centerY
        hourLabel.widthAnchor.constraint(equalToConstant: 52).isActive = true
        hourSlider.widthAnchor.constraint(equalToConstant: 260).isActive = true
        stack.addArrangedSubview(sliderRow)

        let quickTitles = ["日出", "上午", "正午", "傍晚", "夜"]
        var quickRow = [NSView]()
        for (i, title) in quickTitles.enumerated() {
            let button = NSButton(title: title, target: self, action: #selector(quickPicked(_:)))
            button.tag = i
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11)
            button.translatesAutoresizingMaskIntoConstraints = false
            quickButtons.append(button)
            quickRow.append(button)
        }
        let quickStack = NSStackView(views: quickRow)
        quickStack.orientation = .horizontal
        quickStack.spacing = 6
        stack.addArrangedSubview(quickStack)

        statusLabel = monoLabel("", size: 11)
        stack.addArrangedSubview(statusLabel)

        stack.addArrangedSubview(spacer(4))
        let reset = NSButton(title: "跟随真实时间", target: self, action: #selector(resetToLive))
        reset.bezelStyle = .rounded
        reset.controlSize = .small
        reset.font = .systemFont(ofSize: 11)
        stack.addArrangedSubview(reset)

        panel.contentView = NSView()
        panel.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor),
            stack.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor),
        ])
        panel.setContentSize(stack.fittingSize)
        panel.minSize = NSSize(width: 380, height: 260)
    }

    // MARK: - 数据 <-> 控件

    private func refresh() {
        guard shellProvider() != nil else { return }

        // 时间锁
        let savedHour = UserDefaults.standard.object(forKey: Self.hourKey) as? Double ?? -1
        let locked = savedHour >= 0
        lockCheck.state = locked ? .on : .off
        let shownHour = locked ? savedHour : currentLocalHour()
        hourSlider.doubleValue = shownHour
        hourLabel.stringValue = hourString(shownHour)
        hourSlider.isEnabled = locked
        updateQuickTitles()
        updateStatus()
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
            RunLoop.main.add(statusTimer, forMode: .common)
        }
    }

    private func stopStatusTimer() {
        statusTimer?.invalidate()
        statusTimer = nil
    }

    // MARK: - 动作

    @objc private func lockToggled() {
        guard let shell = shellProvider() else { return }
        let locked = lockCheck.state == .on
        hourSlider.isEnabled = locked
        applyHour(locked ? hourSlider.doubleValue : nil, shell: shell)
        updateStatus()
    }

    @objc private func hourSlid() {
        guard let shell = shellProvider() else { return }
        // 拖动滑杆本身就意味着要锁定时间
        if lockCheck.state == .off {
            lockCheck.state = .on
            hourSlider.isEnabled = true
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
        hourSlider.isEnabled = true
        hourSlider.doubleValue = hour
        hourLabel.stringValue = hourString(hour)
        applyHour(hour, shell: shell)
        updateStatus()
    }

    @objc private func resetToLive() {
        guard let shell = shellProvider() else { return }
        lockCheck.state = .off
        hourSlider.isEnabled = false
        applyHour(nil, shell: shell)
        updateStatus()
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

    // MARK: - 控件工厂

    private func sectionTitle(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    private func monoLabel(_ text: String, size: CGFloat = 11, weight: NSFont.Weight = .regular) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .monospacedDigitSystemFont(ofSize: size, weight: weight)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func spacer(_ height: CGFloat) -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: height).isActive = true
        return view
    }

}
