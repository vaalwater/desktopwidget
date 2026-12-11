// 快捷键设置页：截屏 / 长截屏 / 手动拼接 / 录屏 / 静音 / 音乐 集中在一处修改。
// 只做界面与转发，实际注册仍由 ScreenshotHotKeys / ScreenRecordingHotKey 负责。

import AppKit
import Carbon.HIToolbox

extension ScreenshotHotKeyCombo {
    /// 录屏侧使用的展示名：在系统键名基础上补齐小键盘等键位。
    var recordingDisplay: String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + recordingKeyName
    }

    /// 单字符键名（用于菜单原生快捷键列），无法原生展示时返回 nil。
    var recordingKeyEquivalent: String? {
        let name = recordingKeyName
        guard name.count == 1, let ch = name.lowercased().first,
              ch.isLetter || ch.isNumber || "`-=[]\\;',./".contains(ch) else { return nil }
        return String(ch)
    }

    private var recordingKeyName: String {
        let keypad: [Int: String] = [
            kVK_ANSI_Keypad0: "小键盘0", kVK_ANSI_Keypad1: "小键盘1",
            kVK_ANSI_Keypad2: "小键盘2", kVK_ANSI_Keypad3: "小键盘3",
            kVK_ANSI_Keypad4: "小键盘4", kVK_ANSI_Keypad5: "小键盘5",
            kVK_ANSI_Keypad6: "小键盘6", kVK_ANSI_Keypad7: "小键盘7",
            kVK_ANSI_Keypad8: "小键盘8", kVK_ANSI_Keypad9: "小键盘9",
            kVK_ANSI_KeypadDecimal: "小键盘.", kVK_ANSI_KeypadPlus: "小键盘+",
            kVK_ANSI_KeypadMinus: "小键盘-", kVK_ANSI_KeypadMultiply: "小键盘*",
            kVK_ANSI_KeypadDivide: "小键盘/", kVK_ANSI_KeypadEnter: "小键盘↩",
            kVK_ANSI_KeypadClear: "小键盘⌧",
            kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16",
            kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
        ]
        return keypad[Int(keyCode)] ?? ScreenshotHotKeyCombo.keyName(for: keyCode)
    }
}

extension ScreenshotHotKeyCombo {
    /// 菜单里能原生展示的单字符键（字母/数字/常见符号），无法表示时返回 nil。
    var menuKeyEquivalent: String? {
        let name = ScreenshotHotKeyCombo.keyName(for: keyCode)
        guard name.count == 1 else { return nil }
        return name.lowercased()
    }

    /// Carbon 修饰键位 → AppKit 修饰键。
    var menuModifierMask: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        return flags
    }
}

final class ShortcutSettingsWindowController: NSObject {
    private enum Kind: Int, CaseIterable {
        case region, long, stitch, recording, mute, music

        var title: String {
            switch self {
            case .region: return "矩形截屏"
            case .long: return "滚动长截屏"
            case .stitch: return "手动拼接"
            case .recording: return "矩形录屏"
            case .mute: return "静音 / 取消静音"
            case .music: return "播放 / 暂停音乐"
            }
        }

        var recorderTitle: String {
            switch self {
            case .region: return "设置矩形截屏快捷键"
            case .long: return "设置长截屏快捷键"
            case .stitch: return "设置手动拼接快捷键"
            case .recording: return "设置录屏快捷键"
            case .mute: return "设置静音快捷键"
            case .music: return "设置播放音乐快捷键"
            }
        }
    }

    var screenshotHotKeys: ScreenshotHotKeys?
    var recordingHotKey: ScreenRecordingHotKey?
    /// 任何快捷键变化后通知主程序刷新菜单。
    var onChange: (() -> Void)?

    private var window: NSWindow?
    private var buttons: [Kind: NSButton] = [:]

    func show() {
        let window = self.window ?? buildWindow()
        self.window = window
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func buildWindow() -> NSWindow {
        let contentRect = NSRect(x: 0, y: 0, width: 460, height: 420)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "快捷键设置"
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.collectionBehavior = [.fullScreenAuxiliary]

        let content = NSView(frame: contentRect)
        window.contentView = content

        let header = NSTextField(labelWithString: "全局快捷键")
        header.font = .systemFont(ofSize: 13, weight: .semibold)
        header.frame = NSRect(x: 28, y: 374, width: 300, height: 18)
        content.addSubview(header)

        let hint = NSTextField(labelWithString: "App 在后台也能触发；点右侧快捷键可重新录制，Esc 取消。")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 28, y: 354, width: 400, height: 16)
        content.addSubview(hint)

        for (index, kind) in Kind.allCases.enumerated() {
            let y = 300 - CGFloat(index) * 44

            let label = NSTextField(labelWithString: kind.title)
            label.font = .systemFont(ofSize: 13)
            label.frame = NSRect(x: 28, y: y + 6, width: 220, height: 18)
            content.addSubview(label)

            let button = NSButton(title: "—", target: self, action: #selector(editShortcut(_:)))
            button.bezelStyle = .rounded
            button.tag = kind.rawValue
            button.frame = NSRect(x: 264, y: y, width: 168, height: 30)
            content.addSubview(button)
            buttons[kind] = button
        }

        let footer = NSTextField(labelWithString: "快捷键至少包含 ⌃ ⌥ ⇧ ⌘ 中的一个修饰键。")
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .secondaryLabelColor
        footer.frame = NSRect(x: 28, y: 24, width: 400, height: 16)
        content.addSubview(footer)

        return window
    }

    private func refresh() {
        for (kind, button) in buttons {
            button.title = currentCombo(for: kind)?.recordingDisplay ?? "—"
        }
    }

    private func currentCombo(for kind: Kind) -> ScreenshotHotKeyCombo? {
        switch kind {
        case .region: return screenshotHotKeys?.regionCombo
        case .long: return screenshotHotKeys?.longCombo
        case .stitch: return screenshotHotKeys?.stitchCombo
        case .recording: return recordingHotKey?.combo
        case .mute: return screenshotHotKeys?.muteCombo
        case .music: return screenshotHotKeys?.musicCombo
        }
    }

    @objc private func editShortcut(_ sender: NSButton) {
        guard let kind = Kind(rawValue: sender.tag), let current = currentCombo(for: kind) else { return }
        ScreenshotHotKeyRecorder.present(title: kind.recorderTitle, current: current) { [weak self] combo in
            self?.apply(kind: kind, combo: combo)
        }
    }

    private func apply(kind: Kind, combo: ScreenshotHotKeyCombo) {
        let succeeded: Bool
        switch kind {
        case .region:
            succeeded = screenshotHotKeys?.update(kind: .region, combo: combo) ?? false
        case .long:
            succeeded = screenshotHotKeys?.update(kind: .long, combo: combo) ?? false
        case .stitch:
            succeeded = screenshotHotKeys?.update(kind: .stitch, combo: combo) ?? false
        case .recording:
            succeeded = recordingHotKey?.update(combo: combo) ?? false
        case .mute:
            succeeded = screenshotHotKeys?.update(kind: .mute, combo: combo) ?? false
        case .music:
            succeeded = screenshotHotKeys?.update(kind: .music, combo: combo) ?? false
        }

        refresh()
        guard succeeded else {
            NSSound.beep()
            let alert = NSAlert()
            alert.messageText = "快捷键不可用"
            alert.informativeText = "系统拒绝注册 \(combo.recordingDisplay)，可能已被其他应用占用，请换一个组合。"
            alert.runModal()
            return
        }
        onChange?()
    }
}
