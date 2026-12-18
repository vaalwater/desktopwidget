// 网上邻居面板：IM 形态（DESIGN §8.9.7）。
//
// 左侧会话列表（设备），右侧消息流；文件以气泡形式出现。
// 本机口令、对方口令、接收文件夹统一收进左下角「通用设置」菜单。

import AppKit
import CoreText
import Network
import PDFKit
import UserNotifications

extension Notification.Name {
    /// 通知中心点了新消息：把「网上邻居」面板翻出来。
    static let daOpenTransferRequested = Notification.Name("da.openTransferRequested")
}

private struct Conversation {
    let id: String
    var name: String
    var platform: String
    var status: String
    var trusted: Bool
    var lastText: String
    var lastAt: Int
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 消息区文档视图：支持把文件从 Finder 拖进会话，松手即自动选中并发送。
final class FileDropView: NSView {
    var onDropFiles: (([URL]) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func fileURLs(from sender: NSDraggingInfo) -> [URL] {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        return urls.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(from: sender).isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(from: sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        onDropFiles?(urls)
        return true
    }
}

private final class ConversationCell: NSTableCellView {
    let dot = NSView()
    let nameLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dot.frame = NSRect(x: 8, y: 33, width: 7, height: 7)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        addSubview(dot)

        nameLabel.frame = NSRect(x: 21, y: 30, width: 175, height: 18)
        nameLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        addSubview(nameLabel)

        detailLabel.frame = NSRect(x: 21, y: 10, width: 175, height: 16)
        detailLabel.font = NSFont.systemFont(ofSize: 10.5)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        addSubview(detailLabel)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ c: Conversation) {
        nameLabel.stringValue = c.name
        let state = c.status == "online" ? "在线" : (c.status == "busy" ? "传输中" : "离线")
        let verify = c.trusted ? state : "未验证 · \(state)"
        let preview = c.lastText.isEmpty ? "暂无传输" : c.lastText
        detailLabel.stringValue = "\(verify) · \(preview)"
        switch c.status {
        case "online": dot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        case "busy": dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        default: dot.layer?.backgroundColor = NSColor.tertiaryLabelColor.cgColor
        }
    }
}

final class TransferPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate, NSMenuDelegate {
    private let shellProvider: () -> OpaquePointer?

    private var panel: NSPanel!
    private var conversationTable: NSTableView!
    private var messagesScroll: NSScrollView!
    private var emptyLabel: NSTextField!
    private var chatTitle: NSTextField!
    private var chatStatus: NSTextField!
    private var noteField: NSTextField!
    private var textButton: NSButton!
    private var fileButton: NSButton!
    private var pendingFile: URL?
    private var chatViews: [NSView] = []
    private var filesButton: NSButton!
    private var filesPane: NSView!
    private var filesTable: NSTableView!
    private var filesScroll: NSScrollView!
    private var filesEmpty: NSTextField!
    private var sortControl: NSSegmentedControl!
    private var fileSearch: NSSearchField!
    /// 文件页的筛选词：多个词用空格隔开就是「都要包含」。
    private var fileFilter = ""
    private var showingFiles = false
    /// 程序化选中会话（恢复选中、刷新后重排）不应被当成用户点击，
    /// 否则每次刷新都会把文件页弹回会话页，看起来像在两张页面之间来回跳。
    private var syncingSelection = false
    /// 「引用已复制」那类一次性提示。
    private var toastView: NSView?
    /// `DA_DEMO_FILES=1` 只在启动后自动翻一次文件页，避免和用户操作打架。
    private var didAutoOpenFiles = false
    private var fileSort: FileSort = .time
    private var retentionDays: UInt32 = 90
    /// 通用设置里"删除 N 天前"操作完成后给用户看的统计。
    private var lastPruneNote = ""

    private var peers: [[String: Any]] = []
    private var jobs: [[String: Any]] = []
    private var conversations: [Conversation] = []
    private var selectedPeerId: String?
    private var peerCodes: [String: String] = [:]
    /// 被手动「删除设备」的设备：core 只撤销信任，附近仍会发现，
    /// 所以壳子这层再记一笔，把它从设备列表里藏起来，直到重新用口令添加。
    private var forgottenPeers: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "daMacForgottenPeers") ?? [])
    private static let forgottenPeersKey = "daMacForgottenPeers"

    private var receiveDir = ""
    private var localCode = "----"
    private var lastSeq: UInt64 = 0
    private var primed = false
    /// 「已发送」提醒：离线排队后由 core 自动补发成功的那几条（auto_sent）。
    private var sentUnread = 0
    private static let sentSeenAtKey = "daMacSentSeenAt"
    private var bellButton: NSButton!
    private var lastConvSig = ""
    private var lastMsgSig = ""
    private var lastMessageCount = 0
    /// 上一次渲染的是哪个设备的会话：切会话要贴底，别沿用上一个会话的滚动位置。
    private var lastMsgPeerId: String?
    /// 每个气泡在文档视图里的位置，单击时用来判断点到了哪一条。
    /// 消息操作产生的临时窗口，必须强持有到关闭（关闭回调里清理临时文件）。
    private var resultWindow: ResultFilesWindowController?
    private var splitPanel: SplitRulePanel?
    private var printPanel: SimplePrintPanel?
    private var timer: Timer?
    /// 面板关闭后的后台通知轮询降到 1s；面板可见时仍保持 0.5s。
    private var backgroundTick = 0

    // 无路由器直连（AWDL）：临时开关，倒计时到点自动关。
    private var directLinkSwitch: NSSwitch!
    private var directLinkMinutesLabel: NSTextField!
    private var directLinkMinutesPopup: NSPopUpButton!
    private var directLinkNote: NSTextField!
    private var directLinkTitle: NSTextField!
    private var sidebarScroll: NSScrollView!
    /// 本机是否有网络：有网就不该出现 AWDL 开关，恢复网络也要把直连关掉。
    private let netMonitor = NWPathMonitor()
    private var netOnline = true
    private var sidebarSubtitle: NSTextField!
    private var directLinkDeadline: Date?
    private var directLinkTimer: Timer?
    private var directLinkAutoClosed = false
    private static let directLinkMinutesKey = "daMacDirectLinkMinutes"
    /// 0 表示不自动关闭；没有存过值时按 10 分钟。
    private static let directLinkChoices = [10, 15, 30, 60, 0]

    private var directLinkMinutes: Int {
        guard UserDefaults.standard.object(forKey: Self.directLinkMinutesKey) != nil else { return 10 }
        let v = UserDefaults.standard.integer(forKey: Self.directLinkMinutesKey)
        return Self.directLinkChoices.contains(v) ? v : 10
    }

    init(shellProvider: @escaping () -> OpaquePointer?) {
        self.shellProvider = shellProvider
        super.init()
        // 系统通知权限：第一次会弹系统授权，用户拒了就只能去系统设置里开。
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { NSLog("通知授权失败：%@", error.localizedDescription) }
            if !granted { NSLog("通知权限未开启：新消息不会弹通知") }
        }
    }

    /// 面板此刻是否露着（帧率/轮询频率判断要用）。
    var isShowing: Bool { panel?.isVisible ?? false }

    func show() {
        if panel == nil { build() }
        // 面板露出来了：轮询提速到 0.5s（隐藏时是 1.5s）。
        startTimer()
        refresh()
        if let vf = (panel.screen ?? NSScreen.main)?.visibleFrame {
            var f = panel.frame
            f.origin.x = vf.midX - f.width / 2
            f.origin.y = vf.midY - f.height / 2
            panel.setFrame(f, display: false)
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startTimer()
        DispatchQueue.main.async { [weak self] in self?.rebuildMessages(force: true) }
    }

    // MARK: - 布局

    private func build() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 620),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "仔坞Docklet · 网上邻居"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.delegate = self
        panel.hidesOnDeactivate = false

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 620))
        panel.contentView = content

        // 侧边栏
        let sidebar = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 220, height: 620))
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.state = .active
        content.addSubview(sidebar)

        let title = NSTextField(labelWithString: "网上邻居")
        title.frame = NSRect(x: 16, y: 580, width: 92, height: 24)
        title.font = NSFont.systemFont(ofSize: 17, weight: .semibold)
        sidebar.addSubview(title)

        let subtitle = NSTextField(labelWithString: "局域网设备")
        subtitle.frame = NSRect(x: 16, y: 562, width: 188, height: 16)
        subtitle.font = NSFont.systemFont(ofSize: 10.5)
        subtitle.textColor = .secondaryLabelColor
        sidebar.addSubview(subtitle)
        sidebarSubtitle = subtitle

        // 标题右侧的小按钮：和「网上邻居」同一行，把纵向空间让给设备列表。
        let addButton = NSButton(title: "添加", target: self, action: #selector(addPeer))
        addButton.bezelStyle = .rounded
        addButton.controlSize = .small
        addButton.font = NSFont.systemFont(ofSize: 10.5)
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "添加")
        addButton.imagePosition = .imageLeading
        addButton.imageScaling = .scaleProportionallyDown
        addButton.frame = NSRect(x: 98, y: 581, width: 52, height: 22)
        addButton.toolTip = "用口令验证并添加附近设备"
        sidebar.addSubview(addButton)

        // 手工探活：给记得地址的设备补发一轮发现包，再拉快照。
        let refreshButton = NSButton(title: "刷新", target: self, action: #selector(refreshPeers))
        refreshButton.bezelStyle = .rounded
        refreshButton.controlSize = .small
        refreshButton.font = NSFont.systemFont(ofSize: 10.5)
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "刷新")
        refreshButton.imagePosition = .imageLeading
        refreshButton.imageScaling = .scaleProportionallyDown
        refreshButton.frame = NSRect(x: 156, y: 581, width: 52, height: 22)
        refreshButton.toolTip = "向上次记录的设备发一轮探活包"
        sidebar.addSubview(refreshButton)

        conversationTable = NSTableView()
        conversationTable.rowHeight = 56
        conversationTable.headerView = nil
        conversationTable.usesAlternatingRowBackgroundColors = false
        conversationTable.selectionHighlightStyle = .sourceList
        conversationTable.allowsEmptySelection = true
        conversationTable.delegate = self
        conversationTable.dataSource = self
        // 右键菜单按点击行现拼，避免为没有设备的空行给出「删除」。
        let convMenu = NSMenu()
        convMenu.delegate = self
        conversationTable.menu = convMenu
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("conversation"))
        col.width = 204
        conversationTable.addTableColumn(col)

        let scroll = NSScrollView(frame: NSRect(x: 8, y: 146, width: 204, height: 400))
        scroll.documentView = conversationTable
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        sidebar.addSubview(scroll)
        sidebarScroll = scroll

        // 无路由器直连：放设备列表上方，用滑动开关。默认关，开了才露「倒计时自动关闭」。
        directLinkTitle = NSTextField(labelWithString: "无路由器直连（AWDL）")
        directLinkTitle.frame = NSRect(x: 12, y: 532, width: 160, height: 16)
        directLinkTitle.font = NSFont.systemFont(ofSize: 11)
        directLinkTitle.textColor = .secondaryLabelColor
        sidebar.addSubview(directLinkTitle)

        directLinkSwitch = NSSwitch(frame: NSRect(x: 172, y: 530, width: 36, height: 20))
        directLinkSwitch.controlSize = .small
        directLinkSwitch.target = self
        directLinkSwitch.action = #selector(toggleDirectLink(_:))
        directLinkSwitch.toolTip = "没有 Wi-Fi 时让两台苹果设备直接互传；只支持苹果设备之间"
        directLinkSwitch.state = .off
        sidebar.addSubview(directLinkSwitch)

        directLinkMinutesLabel = NSTextField(labelWithString: "自动关闭")
        directLinkMinutesLabel.frame = NSRect(x: 12, y: 508, width: 96, height: 16)
        directLinkMinutesLabel.font = NSFont.systemFont(ofSize: 11)
        directLinkMinutesLabel.textColor = .secondaryLabelColor
        sidebar.addSubview(directLinkMinutesLabel)

        directLinkMinutesPopup = NSPopUpButton(
            frame: NSRect(x: 104, y: 506, width: 104, height: 22),
            pullsDown: false
        )
        directLinkMinutesPopup.controlSize = .small
        directLinkMinutesPopup.font = NSFont.systemFont(ofSize: 11)
        for m in Self.directLinkChoices {
            directLinkMinutesPopup.addItem(withTitle: m == 0 ? "不自动关闭" : "\(m) 分钟")
        }
        directLinkMinutesPopup.selectItem(at: Self.directLinkChoices.firstIndex(of: directLinkMinutes) ?? 0)
        directLinkMinutesPopup.target = self
        directLinkMinutesPopup.action = #selector(directLinkMinutesChanged(_:))
        sidebar.addSubview(directLinkMinutesPopup)

        directLinkNote = NSTextField(labelWithString: "")
        directLinkNote.frame = NSRect(x: 12, y: 492, width: 196, height: 12)
        directLinkNote.font = NSFont.systemFont(ofSize: 9.5)
        directLinkNote.textColor = .tertiaryLabelColor
        directLinkNote.lineBreakMode = .byTruncatingTail
        sidebar.addSubview(directLinkNote)

        filesButton = NSButton(title: "文件", target: self, action: #selector(toggleFiles(_:)))
        filesButton.bezelStyle = .rounded
        filesButton.frame = NSRect(x: 12, y: 52, width: 196, height: 28)
        filesButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "文件")
        filesButton.imagePosition = .imageLeading
        filesButton.toolTip = "查看所有传过的文件"
        sidebar.addSubview(filesButton)

        let generalButton = NSButton(title: "通用设置", target: self, action: #selector(showGeneralMenu(_:)))
        generalButton.bezelStyle = .rounded
        generalButton.frame = NSRect(x: 12, y: 16, width: 196, height: 30)
        generalButton.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "通用设置")
        generalButton.imagePosition = .imageLeading
        sidebar.addSubview(generalButton)

        // 会话标题
        chatTitle = NSTextField(labelWithString: "选择设备")
        chatTitle.frame = NSRect(x: 244, y: 580, width: 420, height: 22)
        chatTitle.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        content.addSubview(chatTitle)

        chatStatus = NSTextField(labelWithString: "从左侧选择一台设备开始")
        chatStatus.frame = NSRect(x: 244, y: 560, width: 500, height: 17)
        chatStatus.font = NSFont.systemFont(ofSize: 11)
        chatStatus.textColor = .secondaryLabelColor
        content.addSubview(chatStatus)

        bellButton = NSButton(title: "", target: self, action: #selector(showSentList(_:)))
        bellButton.isBordered = false
        bellButton.bezelStyle = .regularSquare
        bellButton.image = NSImage(systemSymbolName: "bell", accessibilityDescription: "已发送提醒")
        bellButton.contentTintColor = .secondaryLabelColor
        bellButton.frame = NSRect(x: 700, y: 566, width: 32, height: 30)
        bellButton.toolTip = "已发送提醒"
        content.addSubview(bellButton)

        let sep = NSBox(frame: NSRect(x: 232, y: 548, width: 512, height: 1))
        sep.boxType = .separator
        content.addSubview(sep)

        // 消息流
        messagesScroll = NSScrollView(frame: NSRect(x: 232, y: 92, width: 512, height: 448))
        messagesScroll.hasVerticalScroller = true
        messagesScroll.scrollerStyle = .overlay
        messagesScroll.autohidesScrollers = true
        messagesScroll.drawsBackground = false
        messagesScroll.borderType = .noBorder
        let doc = FileDropView(frame: NSRect(x: 0, y: 0, width: 512, height: 448))
        doc.onDropFiles = { [weak self] urls in self?.sendDroppedFiles(urls) }
        messagesScroll.documentView = doc
        content.addSubview(messagesScroll)

        emptyLabel = NSTextField(labelWithString: "选择一个设备，发送第一个文件")
        emptyLabel.frame = NSRect(x: 282, y: 290, width: 412, height: 20)
        emptyLabel.alignment = .center
        emptyLabel.font = NSFont.systemFont(ofSize: 12)
        emptyLabel.textColor = .tertiaryLabelColor
        content.addSubview(emptyLabel)

        // 输入区
        let composer = NSBox(frame: NSRect(x: 220, y: 0, width: 540, height: 92))
        composer.boxType = .custom
        composer.borderType = .noBorder
        composer.fillColor = .windowBackgroundColor
        content.addSubview(composer)

        let line = NSBox(frame: NSRect(x: 12, y: 82, width: 512, height: 1))
        line.boxType = .separator
        composer.addSubview(line)

        fileButton = NSButton(title: "选择文件", target: self, action: #selector(pickFile))
        fileButton.bezelStyle = .rounded
        fileButton.frame = NSRect(x: 12, y: 40, width: 88, height: 28)
        fileButton.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: "选择文件")
        fileButton.imagePosition = .imageLeading
        fileButton.isEnabled = false
        composer.addSubview(fileButton)

        noteField = NSTextField(frame: NSRect(x: 108, y: 40, width: 348, height: 28))
        noteField.placeholderString = "输入消息…"
        noteField.font = NSFont.systemFont(ofSize: 12)
        noteField.bezelStyle = .roundedBezel
        noteField.target = self
        noteField.action = #selector(sendAction)
        composer.addSubview(noteField)

        textButton = NSButton(title: "发送", target: self, action: #selector(sendAction))
        textButton.bezelStyle = .rounded
        textButton.frame = NSRect(x: 464, y: 40, width: 64, height: 28)
        textButton.isEnabled = false
        composer.addSubview(textButton)

        let hint = NSTextField(labelWithString: "口令与接收文件夹在左下角「通用设置」中管理")
        hint.frame = NSRect(x: 12, y: 14, width: 516, height: 16)
        hint.font = NSFont.systemFont(ofSize: 10)
        hint.textColor = .tertiaryLabelColor
        composer.addSubview(hint)

        chatViews = [chatTitle, chatStatus, sep, messagesScroll, emptyLabel, composer]

        buildFilesPane(content: content)

        // 直连是「临时无网」的应急手段：默认关，且只在本机没网时才露出来。
        directLinkSwitch.state = .off
        applyDirectLinkState()
        startNetworkWatch()
    }

    // MARK: - 无路由器直连（AWDL）

    private func startNetworkWatch() {
        netMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            DispatchQueue.main.async { self?.networkChanged(online) }
        }
        netMonitor.start(queue: DispatchQueue(label: "docklet.mac.network"))
        applyDirectLinkVisibility()
    }

    private func networkChanged(_ online: Bool) {
        guard online != netOnline else { return }
        netOnline = online
        // 网络回来了就不需要直连：自动关掉，避免下次无网时它还在悄悄跑。
        if online, directLinkSwitch.state == .on {
            directLinkSwitch.state = .off
            toggleDirectLink(directLinkSwitch)
        }
        applyDirectLinkVisibility()
    }

    private func applyDirectLinkVisibility() {
        let show = !netOnline
        directLinkSwitch.isHidden = !show
        directLinkTitle.isHidden = !show
        let expanded = show && directLinkSwitch.state == .on
        directLinkMinutesLabel.isHidden = !expanded
        directLinkMinutesPopup.isHidden = !expanded
        directLinkNote.isHidden = !expanded
        if !expanded { directLinkNote.stringValue = "" }
        // 倒计时那两行要占地方，展开时把列表压矮一点，收起来就恢复。
        if let scroll = sidebarScroll {
            let height: CGFloat = show ? (expanded ? 336 : 380) : 400
            if scroll.frame.height != height {
                scroll.frame = NSRect(x: scroll.frame.minX, y: scroll.frame.minY,
                                      width: scroll.frame.width, height: height)
            }
        }
    }

    @objc private func toggleDirectLink(_ sender: NSControl) {
        let on = (sender as? NSSwitch)?.state == .on || (sender as? NSButton)?.state == .on
        directLinkAutoClosed = false
        if on {
            armDirectLinkCountdown()
        } else {
            directLinkDeadline = nil
            directLinkTimer?.invalidate()
            directLinkTimer = nil
        }
        applyDirectLinkRuntime(on)
        applyDirectLinkState()
        applyDirectLinkVisibility()
    }

    @objc private func directLinkMinutesChanged(_ sender: NSPopUpButton) {
        let idx = min(max(0, sender.indexOfSelectedItem), Self.directLinkChoices.count - 1)
        let minutes = Self.directLinkChoices[idx]
        UserDefaults.standard.set(minutes, forKey: Self.directLinkMinutesKey)
        if directLinkSwitch.state == .on { armDirectLinkCountdown() }
        applyDirectLinkState()
    }

    private func armDirectLinkCountdown() {
        let minutes = directLinkMinutes
        directLinkDeadline = minutes > 0 ? Date().addingTimeInterval(Double(minutes) * 60) : nil
        directLinkTimer?.invalidate()
        directLinkTimer = nil
        guard directLinkDeadline != nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tickDirectLink()
        }
        t.tolerance = 0.3
        directLinkTimer = t
    }

    private func tickDirectLink() {
        guard let deadline = directLinkDeadline else { return }
        let left = deadline.timeIntervalSinceNow
        guard left > 0 else {
            directLinkTimer?.invalidate()
            directLinkTimer = nil
            directLinkDeadline = nil
            directLinkAutoClosed = true
            directLinkSwitch.state = .off
            applyDirectLinkRuntime(false)
            applyDirectLinkState()
            return
        }
        directLinkNote.stringValue = "剩余 \(Self.countdownText(left)) · 到点自动关"
    }

    private func applyDirectLinkState() {
        let on = directLinkSwitch.state == .on
        directLinkMinutesLabel.isHidden = !on
        directLinkMinutesPopup.isHidden = !on
        sidebarSubtitle.stringValue = on ? "直连模式 · 仅苹果设备" : "局域网设备"

        if on {
            if let deadline = directLinkDeadline {
                let left = deadline.timeIntervalSinceNow
                directLinkNote.stringValue = left > 0
                    ? "剩余 \(Self.countdownText(left)) · 到点自动关"
                    : "正在关闭…"
            } else {
                directLinkNote.stringValue = "已开启 · 不自动关闭"
            }
            directLinkNote.textColor = .tertiaryLabelColor
        } else if directLinkAutoClosed {
            directLinkNote.stringValue = "倒计时结束，已自动关闭"
            directLinkNote.textColor = .systemOrange
        } else {
            directLinkNote.stringValue = ""
            directLinkNote.textColor = .tertiaryLabelColor
        }
    }

    /// 把开关状态交给直连层：起/停 NWListener 与 NWBrowser。
    private func applyDirectLinkRuntime(_ on: Bool) {
        guard let shell = shellProvider() else { return }
        var buf = [CChar](repeating: 0, count: 64)
        let id = da_shell_self_id(shell, &buf, buf.count) == 0 ? String(cString: buf) : ""
        DirectLinkService.shared.attach(
            core: shell,
            localID: id,
            name: OnboardingWindowController.savedNickname(),
            platform: "macos",
            shell: true
        )
        if on {
            DirectLinkService.shared.start()
        } else {
            DirectLinkService.shared.stop()
        }
    }

    private static func countdownText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// 文件页：和会话页共用右侧区域，靠显示/隐藏切换。
    private func buildFilesPane(content: NSView) {
        let pane = NSView(frame: NSRect(x: 232, y: 0, width: 512, height: 620))
        pane.isHidden = true
        content.addSubview(pane)
        filesPane = pane

        let title = NSTextField(labelWithString: "文件")
        title.frame = NSRect(x: 14, y: 586, width: 200, height: 22)
        title.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        pane.addSubview(title)

        sortControl = NSSegmentedControl(
            labels: ["时间", "类型", "接收人"], trackingMode: .selectOne,
            target: self, action: #selector(sortChanged(_:))
        )
        sortControl.frame = NSRect(x: 296, y: 586, width: 202, height: 22)
        sortControl.selectedSegment = 0
        sortControl.controlSize = .small
        pane.addSubview(sortControl)

        // 筛选框：边打边筛，多个词用空格隔开 = 都要命中。
        fileSearch = NSSearchField(frame: NSRect(x: 12, y: 552, width: 488, height: 26))
        fileSearch.placeholderString = "按文件名筛选（空格分隔多个词）"
        fileSearch.font = NSFont.systemFont(ofSize: 12)
        fileSearch.sendsSearchStringImmediately = true
        fileSearch.sendsWholeSearchString = false
        fileSearch.target = self
        fileSearch.action = #selector(fileFilterChanged(_:))
        pane.addSubview(fileSearch)

        let sep2 = NSBox(frame: NSRect(x: 0, y: 538, width: 512, height: 1))
        sep2.boxType = .separator
        pane.addSubview(sep2)

        filesTable = RowMenuTableView(frame: NSRect(x: 0, y: 0, width: 512, height: 0))
        (filesTable as? RowMenuTableView)?.rowMenuProvider = { [weak self] row in
            guard let self else { return nil }
            let list = self.sortedFiles()
            guard row >= 0, row < list.count else { return nil }
            return self.actionMenu(for: list[row], inFilesPane: true)
        }
        filesTable.rowHeight = 34
        // 不让表格按宽度拉伸列：否则最后一列（收藏）会被推到可视区外面。
        filesTable.columnAutoresizingStyle = .noColumnAutoresizing
        filesTable.intercellSpacing = NSSize(width: 6, height: 2)
        filesTable.headerView = nil
        filesTable.backgroundColor = .clear
        filesTable.usesAlternatingRowBackgroundColors = false
        filesTable.selectionHighlightStyle = .regular
        filesTable.allowsEmptySelection = true
        filesTable.target = self
        // 单击就打开：这一列没有别的用途，选中态只服务于右键菜单。
        filesTable.action = #selector(openSelectedFile)
        filesTable.delegate = self
        filesTable.dataSource = self
        let fileMenu = NSMenu()
        fileMenu.delegate = self
        filesTable.menu = fileMenu
        for (id, w, align) in [
            ("fname", 200.0, NSTextAlignment.left),
            ("ftype", 45.0, NSTextAlignment.left),
            ("fpeer", 115.0, NSTextAlignment.left),
            ("ftime", 92.0, NSTextAlignment.right),
            ("ffav", 30.0, NSTextAlignment.center),
        ] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.width = w
            c.minWidth = w
            c.resizingMask = []
            c.headerCell.alignment = align
            filesTable.addTableColumn(c)
        }

        filesScroll = NSScrollView(frame: NSRect(x: 0, y: 8, width: 512, height: 522))
        filesScroll.documentView = filesTable
        filesScroll.hasVerticalScroller = true
        filesScroll.scrollerStyle = .overlay
        filesScroll.autohidesScrollers = true
        filesScroll.drawsBackground = false
        pane.addSubview(filesScroll)

        filesEmpty = NSTextField(labelWithString: "还没有传过文件")
        filesEmpty.frame = NSRect(x: 52, y: 240, width: 408, height: 20)
        filesEmpty.alignment = .center
        filesEmpty.font = NSFont.systemFont(ofSize: 12)
        filesEmpty.textColor = .tertiaryLabelColor
        pane.addSubview(filesEmpty)
    }

    // MARK: - 会话 / 文件 切换

    private enum FileSort: Int {
        case time = 0, type = 1, peer = 2
    }

    @objc private func toggleFiles(_ sender: Any?) {
        setShowingFiles(!showingFiles)
    }

    private func setShowingFiles(_ on: Bool) {
        guard on != showingFiles else { return }
        showingFiles = on
        for v in chatViews { v.isHidden = on }
        filesPane.isHidden = !on
        filesButton.title = on ? "返回会话" : "文件"
        filesButton.image = NSImage(
            systemSymbolName: on ? "bubble.left.and.bubble.right" : "folder",
            accessibilityDescription: nil
        )
        if on {
            rebuildFiles(force: true)
        } else {
            rebuildMessages(force: true)
        }
    }

    /// 文件页数据：只取文件类任务，按当前排序方式排。
    private func sortedFiles() -> [[String: Any]] {
        var files = jobs.filter {
            ($0["kind"] as? String) != "text" && ($0["files_cleared"] as? Bool) != true
        }
        let tokens = fileFilter
            .split(separator: " ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !tokens.isEmpty {
            files = files.filter { job in
                let name = job["file_name"] as? String ?? ""
                return tokens.allSatisfy { name.localizedCaseInsensitiveContains($0) }
            }
        }
        func at(_ j: [String: Any]) -> Int {
            (j["updated_at"] as? NSNumber)?.intValue ?? 0
        }
        switch fileSort {
        case .time:
            return files.sorted { at($0) > at($1) }
        case .type:
            return files.sorted {
                let a = ext($0), b = ext($1)
                if a != b { return a < b }
                return at($0) > at($1)
            }
        case .peer:
            return files.sorted {
                let a = $0["peer_name"] as? String ?? "", b = $1["peer_name"] as? String ?? ""
                if a != b { return a.localizedStandardCompare(b) == .orderedAscending }
                return at($0) > at($1)
            }
        }
    }

    private func ext(_ j: [String: Any]) -> String {
        let name = j["file_name"] as? String ?? ""
        let e = (name as NSString).pathExtension
        return e.isEmpty ? "其他" : e.lowercased()
    }

    private func rebuildFiles(force: Bool) {
        filesTable.reloadData()
        let filtered = !fileFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        filesEmpty.stringValue = filtered ? "没有匹配的文件" : "还没有传过文件"
        filesEmpty.isHidden = !sortedFiles().isEmpty
    }

    @objc private func fileFilterChanged(_ sender: NSSearchField) {
        fileFilter = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        rebuildFiles(force: true)
    }

    @objc private func sortChanged(_ sender: NSSegmentedControl) {
        fileSort = FileSort(rawValue: sender.selectedSegment) ?? .time
        rebuildFiles(force: true)
    }

    /// 单击文件行：用默认 App 打开；「在访达中显示」留在右键菜单里。
    @objc private func openSelectedFile() {
        let row = filesTable.clickedRow >= 0 ? filesTable.clickedRow : filesTable.selectedRow
        let list = sortedFiles()
        guard row >= 0, row < list.count else { return }
        guard let url = localURL(for: list[row]) else {
            alertSheet(missingFileTip(for: list[row]))
            return
        }
        openWithDefaultApp(url)
    }

    @objc private func toggleFavorite(_ sender: NSButton) {
        let row = sender.tag
        let list = showingFiles ? sortedFiles() : selectedJobs()
        guard row >= 0, row < list.count, let shell = shellProvider() else { return }
        let job = list[row]
        let id = job["id"] as? String ?? ""
        let now = !((job["favorite"] as? Bool) ?? false)
        let rc = id.withCString { da_transfer_set_favorite(shell, $0, now ? 1 : 0) }
        if rc == 0 {
            refresh(force: true)
        } else {
            alertSheet("收藏失败，请稍后重试。")
        }
    }


    // MARK: - 数据

    private func refresh(force: Bool = true) {
        guard let shell = shellProvider() else { return }
        if !force, !(panel?.isVisible ?? false) {
            backgroundTick += 1
            if backgroundTick % 2 == 1 { return }
        } else {
            backgroundTick = 0
        }
        var buf = [CChar](repeating: 0, count: 128 * 1024)
        guard da_transfer_snapshot(shell, &buf, buf.count) == 0 else { return }
        let json = String(cString: buf)
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        peers = obj["peers"] as? [[String: Any]] ?? []
        // 配对时互存的口令由 core 带下来：已配对的设备直接发，不再弹框问口令。
        for p in peers {
            guard let pid = p["id"] as? String else { continue }
            if let code = p["code"] as? String, code.count == 4 {
                peerCodes[pid] = code
            }
        }
        jobs = obj["jobs"] as? [[String: Any]] ?? []
        // 调试钩子：`DA_DEMO_MSGS=1` 用一组固定消息替换真实数据，专做气泡布局回归
        // （样式问题往往要靠真实会话才复现，有了这个钩子就能稳定复现）。
        if ProcessInfo.processInfo.environment["DA_DEMO_MSGS"] != nil {
            peers = Self.demoPeers
            jobs = Self.demoJobs
        }
        updateSentState()
        // `DA_DEMO_FILES=1` 启动后直接翻到文件页，配合上面的假数据做布局回归。
        if ProcessInfo.processInfo.environment["DA_DEMO_FILES"] != nil, !didAutoOpenFiles {
            didAutoOpenFiles = true
            DispatchQueue.main.async { [weak self] in self?.setShowingFiles(true) }
        }
        receiveDir = obj["receive_dir"] as? String ?? ""
        localCode = obj["code"] as? String ?? "----"
        retentionDays = (obj["retention_days"] as? NSNumber)?.uint32Value ?? 90
        if ProcessInfo.processInfo.environment["DA_DEBUG_TRANSFER"] != nil {
            NSLog("DATRANSFER code=\(localCode) dir=\(receiveDir)")
        }

        rebuildConversations()
        let convSig = conversations.map { "\($0.id):\($0.status):\($0.trusted):\($0.lastAt):\($0.lastText)" }.joined(separator: "|")
        if convSig != lastConvSig {
            lastConvSig = convSig
            conversationTable.reloadData()
        }
        restoreSelection()
        updateHeader()
        if showingFiles {
            rebuildFiles(force: false)
        } else {
            rebuildMessages(force: false)
        }
        deliverNotifications(obj["notifications"] as? [[String: Any]] ?? [])
    }

    // MARK: - 演示数据（仅 `DA_DEMO_MSGS=1` 时启用）

    private static let demoPeerId = "demo-peer"

    private static var demoPeers: [[String: Any]] {
        [[
            "id": demoPeerId,
            "name": "iPhone13-小葡萄",
            "platform": "ios",
            "status": "online",
            "trusted": true,
        ]]
    }

    /// 演示用的真实文件：PDF / DOCX / ZIP 各一份，落在临时目录里，
    /// 让 `DA_DEMO_MSGS=1` 也能点开打印、拆分、解压、另存为这些文件类动作。
    private static let demoAssetsDir: URL = {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("docklet-demo-msgs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 8 页 PDF，页脚印上页码，拆分 / 双面打印时一眼能对上。
        let pdf = dir.appendingPathComponent("八页测试.pdf")
        if !FileManager.default.fileExists(atPath: pdf.path) {
            var box = CGRect(x: 0, y: 0, width: 595, height: 842)
            if let ctx = CGContext(pdf as CFURL, mediaBox: &box, nil) {
                for page in 1...8 {
                    ctx.beginPage(mediaBox: &box)
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 28),
                    ]
                    let line = CTLineCreateWithAttributedString(
                        NSAttributedString(string: "演示文档 · 第 \(page) 页", attributes: attrs)
                    )
                    ctx.textPosition = CGPoint(x: 60, y: 720)
                    CTLineDraw(line, ctx)
                    ctx.endPage()
                }
                ctx.closePDF()
            }
        }

        // DOCX：先写 RTF，再交给 textutil 转，避免手搓 zip 容器。
        let docx = dir.appendingPathComponent("演示文档.docx")
        if !FileManager.default.fileExists(atPath: docx.path) {
            let rtf = NSMutableAttributedString(
                string: "仔坞演示文档\n\n这是 DA_DEMO_MSGS 生成的样例文件，用来验证菜单里的打印与简单打印。"
            )
            rtf.addAttribute(
                .font, value: NSFont.systemFont(ofSize: 14),
                range: NSRange(location: 0, length: rtf.length)
            )
            let rtfURL = dir.appendingPathComponent("演示文档.rtf")
            if let data = try? rtf.data(
                from: NSRange(location: 0, length: rtf.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
            ) {
                try? data.write(to: rtfURL)
                let convert = Process()
                convert.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
                convert.arguments = ["-convert", "docx", "-output", docx.path, rtfURL.path]
                try? convert.run()
                convert.waitUntilExit()
            }
        }

        // ZIP：两个小文件，验证「解压查看」的结果列表。
        let zip = dir.appendingPathComponent("素材包.zip")
        if !FileManager.default.fileExists(atPath: zip.path) {
            let pack = dir.appendingPathComponent("素材包", isDirectory: true)
            try? FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
            try? "第一个文件".write(
                to: pack.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8
            )
            try? "second file".write(
                to: pack.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8
            )
            let zipper = Process()
            zipper.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zipper.arguments = ["-q", "-r", zip.path, "素材包"]
            zipper.currentDirectoryURL = dir
            try? zipper.run()
            zipper.waitUntilExit()
        }

        return dir
    }()

    private static var demoJobs: [[String: Any]] {
        let now = Date().timeIntervalSince1970
        let assets = demoAssetsDir
        func job(
            _ seq: Int, dir: String, kind: String, state: String,
            text: String = "", file: String = "",
            done: Int = 0, size: Int = 0, error: String = "",
            favorite: Bool = false, savePath: String = "", sourcePath: String = ""
        ) -> [String: Any] {
            [
                "id": "demo-\(seq)",
                "peer_id": demoPeerId,
                "peer_name": "iPhone13-小葡萄",
                "direction": dir,
                "kind": kind,
                "state": state,
                "text": text,
                "file_name": file,
                "transferred": done,
                "size": size,
                "error": error,
                "favorite": favorite,
                "save_path": savePath,
                "source_path": sourcePath,
                "created_at": now - Double(900 - seq * 20),
                "updated_at": now - Double(900 - seq * 20),
            ]
        }
        func fileSize(_ url: URL) -> Int {
            (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        }
        let pdf = assets.appendingPathComponent("八页测试.pdf")
        let docx = assets.appendingPathComponent("演示文档.docx")
        let zip = assets.appendingPathComponent("素材包.zip")
        return [
            job(1, dir: "recv", kind: "text", state: "received", text: "在"),
            job(2, dir: "recv", kind: "file", state: "received",
                file: "八页测试.pdf", done: fileSize(pdf), size: fileSize(pdf), savePath: pdf.path),
            job(3, dir: "recv", kind: "file", state: "received",
                file: "演示文档.docx", done: fileSize(docx), size: fileSize(docx), savePath: docx.path),
            job(4, dir: "recv", kind: "file", state: "received",
                file: "素材包.zip", done: fileSize(zip), size: fileSize(zip), savePath: zip.path),
            // 自己发的文件：source_path 指回原文件，用来验证「查看 / 另存 / 访达」。
            job(5, dir: "send", kind: "file", state: "received",
                file: "八页测试.pdf", done: fileSize(pdf), size: fileSize(pdf),
                sourcePath: pdf.path),
            job(6, dir: "recv", kind: "file", state: "received",
                file: "edited-941C89BC-E72B-4D5B-9DB6-47526B3C46A3.jpg",
                done: 4_100_000, size: 4_100_000, favorite: true, savePath: "/tmp/tp5_panel.png"),
            job(7, dir: "send", kind: "text", state: "sent",
                text: "这是一条比较长的消息，用来检查自动换行之后气泡的高度对不对、时间戳有没有压在文字上。"),
            job(8, dir: "send", kind: "file", state: "received",
                file: "素材包.zip", done: fileSize(zip), size: fileSize(zip),
                sourcePath: zip.path),
            job(9, dir: "recv", kind: "file", state: "failed",
                file: "录屏.mov", done: 0, size: 180_000_000, error: "连接已断开"),
        ]
    }

    private func rebuildConversations() {
        var map: [String: Conversation] = [:]
        for p in peers {
            guard let id = p["id"] as? String else { continue }
            // 核心侧已经是信任设备（对方加我时双向配对，口令双方各留一份），
            // 就不能再被「删除过的设备」名单挡住：否则明明配对好了还逼着输口令。
            if forgottenPeers.contains(id) {
                if p["trusted"] as? Bool == true { unforget(id) } else { continue }
            }
            map[id] = Conversation(
                id: id,
                name: p["name"] as? String ?? "未命名",
                platform: p["platform"] as? String ?? "unknown",
                status: p["status"] as? String ?? "offline",
                trusted: p["trusted"] as? Bool ?? false,
                lastText: "",
                lastAt: 0
            )
        }
        for j in jobs {
            guard let pid = j["peer_id"] as? String else { continue }
            // 设备被删掉后只留收藏的消息，这些要能在列表里继续看到。
            let isFavorite = j["favorite"] as? Bool ?? false
            if forgottenPeers.contains(pid) && !isFavorite { continue }
            let at = (j["updated_at"] as? NSNumber)?.intValue ?? 0
            var c = map[pid] ?? Conversation(
                id: pid,
                name: j["peer_name"] as? String ?? "未知设备",
                platform: "unknown",
                status: "offline",
                trusted: false,
                lastText: "",
                lastAt: 0
            )
            if at >= c.lastAt {
                c.lastAt = at
                c.lastText = preview(j)
                if let n = j["peer_name"] as? String, !n.isEmpty { c.name = n }
            }
            map[pid] = c
        }
        conversations = map.values.sorted {
            if $0.lastAt != $1.lastAt { return $0.lastAt > $1.lastAt }
            let ao = $0.status == "offline", bo = $1.status == "offline"
            if ao != bo { return !ao }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func preview(_ j: [String: Any]) -> String {
        let state = stateLabel(
            j["state"] as? String ?? "",
            outgoing: (j["direction"] as? String) == "send"
        )
        if (j["kind"] as? String) == "text" {
            let t = (j["text"] as? String ?? "").replacingOccurrences(of: "\n", with: " ")
            return "\(t) · \(state)"
        }
        let name = j["file_name"] as? String ?? "文件"
        return "\(name) · \(state)"
    }

    private func restoreSelection() {
        syncingSelection = true
        defer { syncingSelection = false }
        guard !conversations.isEmpty else {
            selectedPeerId = nil
            conversationTable.deselectAll(nil)
            return
        }
        if let id = selectedPeerId, let idx = conversations.firstIndex(where: { $0.id == id }) {
            if conversationTable.selectedRow != idx {
                conversationTable.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            }
            return
        }
        selectedPeerId = conversations[0].id
        conversationTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    }

    private func updateHeader() {
        guard let id = selectedPeerId,
              let c = conversations.first(where: { $0.id == id }) else {
            chatTitle.stringValue = "选择设备"
            chatStatus.stringValue = "从左侧选择一台设备开始"
            textButton.isEnabled = false
            fileButton.isEnabled = false
            return
        }
        chatTitle.stringValue = c.name
        let state = c.status == "online" ? "在线 · 局域网" : (c.status == "busy" ? "正在传输" : "离线 · 等待重新发现")
        chatStatus.stringValue = "\(state) · \(platformLabel(c.platform))"
        // 对方离线也允许发：消息进列表停在「等待」，等它上线自动补发。
        textButton.isEnabled = true
        fileButton.isEnabled = true
    }

    private func selectedJobs() -> [[String: Any]] {
        guard let id = selectedPeerId else { return [] }
        return jobs
            .filter { ($0["peer_id"] as? String) == id }
            .sorted { ((($0["created_at"] as? NSNumber)?.intValue ?? 0) < (($1["created_at"] as? NSNumber)?.intValue ?? 0)) }
    }

    // MARK: - 消息气泡

    private func rebuildMessages(force: Bool) {
        let list = selectedJobs()
        let sig = list.map {
            "\($0["id"] as? String ?? ""):\($0["state"] as? String ?? ""):\(($0["transferred"] as? NSNumber)?.intValue ?? 0):\($0["text"] as? String ?? ""):\((($0["files_cleared"] as? Bool) == true) ? 1 : 0):\((($0["favorite"] as? Bool) == true) ? 1 : 0)"
        }.joined(separator: "|") + "#\(selectedPeerId ?? "")"

        emptyLabel.isHidden = !list.isEmpty
        guard force || sig != lastMsgSig else { return }
        lastMsgSig = sig

        let width = max(320, messagesScroll.contentView.bounds.width)
        let doc = FileDropView(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        doc.onDropFiles = { [weak self] urls in self?.sendDroppedFiles(urls) }
        var y: CGFloat = 12
        // 右侧要给状态点留出位置：气泡贴到最右边时点会被滚动条压住。
        let maxBubbleWidth = min(380, width - 48)

        var bubbleFrames: [(row: Int, rect: NSRect)] = []
        for (idx, j) in list.enumerated() {
            let outgoing = (j["direction"] as? String) == "send"
            let bubbleWidth = isText(j) ? textBubbleWidth(j, maxWidth: maxBubbleWidth) : maxBubbleWidth
            let x = outgoing ? width - 32 - bubbleWidth : 16
            let h = bubbleHeight(j, width: bubbleWidth)
            bubbleFrames.append((idx, NSRect(x: x, y: y, width: bubbleWidth, height: h)))
            let bubble = makeBubble(j, row: idx, frame: NSRect(x: x, y: y, width: bubbleWidth, height: h))
            bubble.layer?.zPosition = 1
            doc.addSubview(bubble)

            // 状态点贴在气泡上沿第一行的外侧。原先 y 用的是 `h - 15`，漏了气泡自身的
            // 纵向偏移，结果所有点都堆在消息流最顶上，跟气泡对不上。
            let dotX = outgoing ? x + bubbleWidth + 8 : x - 14
            let dot = NSView(frame: NSRect(
                x: min(max(0, dotX), width - 8), y: y + 12, width: 8, height: 8
            ))
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 2
            dot.layer?.backgroundColor = statusColor(j["state"] as? String ?? "").cgColor
            dot.toolTip = stateLabel(j["state"] as? String ?? "", outgoing: outgoing)
            doc.addSubview(dot)

            y += h + 10
        }
        doc.frame.size.height = max(y + 8, messagesScroll.contentView.bounds.height)

        // 单击由每个气泡自己处理（按钮优先）；不再在文档视图上挂手势：
        // 挂在父视图上的点击手势会先吃掉收藏星、重新发送这些按钮的点击。

        let oldCount = lastMessageCount
        let peerChanged = lastMsgPeerId != selectedPeerId
        // 换 documentView 会把滚动位置丢回顶部：重建前先记下用户在哪，重建后照原样回去。
        let clip = messagesScroll.contentView
        let oldOffset = clip.bounds.origin.y
        let oldHeight = messagesScroll.documentView?.frame.height ?? 0
        let wasAtBottom = oldHeight - (oldOffset + clip.bounds.height) < 40
        messagesScroll.documentView = doc
        doc.layoutSubtreeIfNeeded()
        let maxOffset = max(0, doc.frame.height - clip.bounds.height)
        if peerChanged || list.count != oldCount || force {
            // 有新消息：跟到底。
            clip.scroll(to: NSPoint(x: 0, y: maxOffset))
        } else if wasAtBottom {
            // 只是状态变化（发送中→已送达、失败→待发）：本来就在底部，继续贴底。
            clip.scroll(to: NSPoint(x: 0, y: maxOffset))
        } else {
            // 用户停在中间看历史：保持原来的位置，别把人弹走。
            clip.scroll(to: NSPoint(x: 0, y: min(oldOffset, maxOffset)))
        }
        messagesScroll.reflectScrolledClipView(clip)
        lastMessageCount = list.count
        lastMsgPeerId = selectedPeerId
    }

    private func isText(_ j: [String: Any]) -> Bool {
        (j["kind"] as? String) == "text"
    }

    private func textBubbleWidth(_ j: [String: Any], maxWidth: CGFloat) -> CGFloat {
        let text = j["text"] as? String ?? ""
        if text.contains("\n") { return maxWidth }
        let font = NSFont.systemFont(ofSize: 12.5)
        let oneLine = (text as NSString).size(withAttributes: [.font: font]).width
        // 底下那行「14:22 · 15:07 已送达」也得放得下，不然短消息会把送达时间截掉。
        let metaWidth = (metaText(j) as NSString)
            .size(withAttributes: [.font: NSFont.systemFont(ofSize: 9.5)]).width
        return min(maxWidth, max(96, ceil(oneLine) + 48, ceil(metaWidth) + 52))
    }

    /// 随文件一起发的那句留言。收 / 发两侧都要显示，否则看起来像「文字丢了」。
    private func noteText(_ j: [String: Any]) -> String? {
        let s = ((j["note"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private func noteHeight(_ text: String, width: CGFloat) -> CGFloat {
        let rect = (text as NSString).boundingRect(
            with: NSSize(width: width - 24, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 12)]
        )
        return min(ceil(rect.height), 60)
    }

    private func bubbleHeight(_ j: [String: Any], width: CGFloat) -> CGFloat {
        guard isText(j) else {
            var h: CGFloat = 84
            if let note = noteText(j) {
                h += noteHeight(note, width: width) + 8
            }
            return h
        }
        let text = j["text"] as? String ?? ""
        let font = NSFont.systemFont(ofSize: 12.5)
        // 邀请卡片只画第一行文字，下面还有一行按钮，得单独留高度。
        let shown = LedgerInviteLink.ledgerID(in: text) != nil
            ? (text.split(separator: "\n").first.map(String.init) ?? text)
            : text
        let rect = (shown as NSString).boundingRect(
            with: NSSize(width: width - 24, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        return max(52, ceil(rect.height) + (LedgerInviteLink.ledgerID(in: text) != nil ? 62 : 34))
    }

    private func makeBubble(_ j: [String: Any], row: Int, frame: NSRect) -> MessageBubbleView {
        let bubble = MessageBubbleView(frame: frame)
        let outgoing = (j["direction"] as? String) == "send"
        // 自己发出去的消息也给菜单：打开原件、在访达中显示、另存、拆分都在里面。
        bubble.onContextMenu = { [weak self] view in
            guard let self else { return }
            let menu = self.actionMenu(for: j)
            menu.popUp(positioning: nil, at: NSPoint(x: 10, y: 10), in: view)
        }
        // 单击打开：按钮（收藏、重新发送）自己处理，其余区域落到气泡上。
        bubble.onTap = { [weak self] in
            self?.openMessage(job: j)
        }
        bubble.layer?.cornerRadius = 10
        // 单击不挂在气泡上（会把收藏星等按钮的点击吃掉），统一走文档视图上的识别器。
        if outgoing {
            bubble.fillColor = .controlAccentColor.withAlphaComponent(0.16)
        } else {
            // 动态色，深色模式下自动跟着变，不会再出现白底白字。
            bubble.fillColor = .controlBackgroundColor
            bubble.strokeColor = .separatorColor
            bubble.layer?.borderWidth = 1
        }

        if isText(j) {
            let text = j["text"] as? String ?? ""
            // 邀请类消息不把链接晾在气泡里：正文只留「谁把哪本共享给你」，
            // 底下给一个按钮，点开直达那本备忘。
            if let ledger = LedgerInviteLink.ledgerID(in: text) {
                let head = text.split(separator: "\n").first.map(String.init) ?? "备忘邀请"
                let body = NSTextField(wrappingLabelWithString: head)
                body.frame = NSRect(x: 12, y: 44, width: frame.width - 24, height: frame.height - 62)
                body.font = NSFont.systemFont(ofSize: 12.5)
                body.textColor = .labelColor
                body.maximumNumberOfLines = 0
                bubble.addSubview(body)

                let open = NSButton(title: "打开这份备忘", target: self, action: #selector(openInvitedLedger(_:)))
                open.identifier = NSUserInterfaceItemIdentifier(ledger)
                open.bezelStyle = .inline
                open.controlSize = .small
                open.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
                open.sizeToFit()
                open.frame = NSRect(x: 12, y: 22, width: min(open.frame.width, frame.width - 60), height: 20)
                bubble.addSubview(open)

                let meta = NSTextField(labelWithString: metaText(j))
                meta.frame = NSRect(x: 12, y: 4, width: frame.width - 46, height: 14)
                meta.font = NSFont.systemFont(ofSize: 9.5)
                meta.textColor = .tertiaryLabelColor
                meta.lineBreakMode = .byTruncatingTail
                bubble.addSubview(meta)
                attachFavorite(to: bubble, job: j, x: frame.width - 26, y: 0)
                return bubble
            }

            let body = NSTextField(wrappingLabelWithString: text)
            body.frame = NSRect(x: 12, y: 22, width: frame.width - 24, height: frame.height - 32)
            body.font = NSFont.systemFont(ofSize: 12.5)
            body.textColor = .labelColor
            body.maximumNumberOfLines = 0
            bubble.addSubview(body)

            let retry = retryButton(j, row: row, x: frame.width - 96, y: 4)
            let meta = NSTextField(labelWithString: metaText(j))
            meta.frame = NSRect(
                x: 12, y: 6,
                width: frame.width - (retry == nil ? 46 : 112), height: 14
            )
            meta.font = NSFont.systemFont(ofSize: 9.5)
            meta.textColor = .tertiaryLabelColor
            meta.lineBreakMode = .byTruncatingTail
            bubble.addSubview(meta)
            if let retry { bubble.addSubview(retry) }
            attachFavorite(to: bubble, job: j, x: frame.width - 26, y: 2)
            return bubble
        }

        let icon = NSImageView(frame: NSRect(x: 12, y: 30, width: 28, height: 28))
        icon.image = NSImage(systemSymbolName: "doc.fill", accessibilityDescription: "文件")
        icon.contentTintColor = outgoing ? .controlAccentColor : .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        bubble.addSubview(icon)

        let name = NSTextField(labelWithString: j["file_name"] as? String ?? "文件")
        name.frame = NSRect(x: 50, y: 50, width: frame.width - 64, height: 18)
        name.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        bubble.addSubview(name)

        let detail = NSTextField(labelWithString: detailText(j))
        detail.frame = NSRect(x: 50, y: 30, width: frame.width - 64, height: 17)
        detail.font = NSFont.systemFont(ofSize: 10.5)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        bubble.addSubview(detail)

        let retry = retryButton(j, row: row, x: frame.width - 100, y: 10)
        let meta = NSTextField(labelWithString: metaText(j))
        meta.frame = NSRect(
            x: 50, y: 11,
            width: frame.width - (retry == nil ? 86 : 154), height: 16
        )
        meta.font = NSFont.systemFont(ofSize: 9.5)
        meta.textColor = (j["state"] as? String) == "failed" ? .systemRed : .tertiaryLabelColor
        meta.lineBreakMode = .byTruncatingTail
        bubble.addSubview(meta)
        if let retry { bubble.addSubview(retry) }
        attachFavorite(to: bubble, job: j, x: frame.width - 26, y: 6)

        // 留言画在气泡顶部，文件名那一块整体留在下面。
        if let note = noteText(j) {
            let nh = noteHeight(note, width: frame.width)
            let body = NSTextField(wrappingLabelWithString: note)
            body.font = NSFont.systemFont(ofSize: 12)
            body.textColor = .labelColor
            body.maximumNumberOfLines = 3
            body.frame = NSRect(x: 12, y: frame.height - 12 - nh, width: frame.width - 24, height: nh)
            bubble.addSubview(body)
        }

        return bubble
    }

    /// 失败的自己消息给一个「重新发送」：按原内容重发同一条记录。
    private func retryButton(_ j: [String: Any], row: Int, x: CGFloat, y: CGFloat) -> NSButton? {
        guard (j["direction"] as? String) == "send" else { return nil }
        let state = j["state"] as? String ?? ""
        guard state == "failed" || state == "canceled" else { return nil }
        let b = NSButton(frame: NSRect(x: x, y: y, width: 70, height: 14))
        b.isBordered = false
        b.attributedTitle = NSAttributedString(
            string: "重新发送",
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                .foregroundColor: NSColor.controlAccentColor,
            ]
        )
        b.tag = row
        b.target = self
        b.action = #selector(retryJob(_:))
        b.toolTip = "按原内容重新发送这条消息"
        return b
    }

    @objc private func retryJob(_ sender: NSButton) {
        let list = selectedJobs()
        let row = sender.tag
        guard row >= 0, row < list.count, let shell = shellProvider() else { return }
        let id = list[row]["id"] as? String ?? ""
        guard !id.isEmpty else { return }
        if id.withCString({ da_transfer_retry(shell, $0) }) != 0 {
            let reason = sendFailureReason(fallback: "重新发送失败，请稍后重试。")
            if reason.contains("磁盘访问权限") || reason.contains("无法读取") {
                alertUnreadable(reason)
            } else {
                alertSheet(reason)
            }
        }
        refresh(force: true)
    }

    /// 气泡右下角的收藏星；收藏的文件不会被清理。
    /// 气泡上的收藏星。这里刻意不用 NSButton：气泡所在的滚动视图会给子视图
    /// 送出「按下却没有抬起」的残缺事件序列，NSButton 的跟踪循环因此永远结束不了，
    /// 表现为点星毫无反应。改成画一个标签，由气泡自己在 mouseUp 里按 starRect 判定。
    private func attachFavorite(to bubble: MessageBubbleView, job: [String: Any], x: CGFloat, y: CGFloat) {
        let fav = (job["favorite"] as? Bool) ?? false
        let star = NSTextField(labelWithString: fav ? "★" : "☆")
        star.font = NSFont.systemFont(ofSize: 13)
        star.textColor = fav ? .systemYellow : .tertiaryLabelColor
        star.alignment = .center
        star.frame = NSRect(x: x, y: y, width: 18, height: 16)
        star.toolTip = fav ? "取消收藏（收藏的文件不会被清理）" : "收藏这条消息"
        bubble.addSubview(star)
        bubble.starRect = NSRect(x: x - 3, y: y - 3, width: 24, height: 22)
        let id = job["id"] as? String ?? ""
        bubble.onFavorite = { [weak self] in
            self?.setFavorite(id: id, to: !fav)
        }
    }

    private func setFavorite(id: String, to on: Bool) {
        guard let shell = shellProvider(), !id.isEmpty else { return }
        let rc = id.withCString { da_transfer_set_favorite(shell, $0, on ? 1 : 0) }
        if rc == 0 {
            refresh(force: true)
        } else {
            alertSheet("收藏失败，请稍后重试。")
        }
    }

    private func detailText(_ j: [String: Any]) -> String {
        let outgoing = (j["direction"] as? String) == "send"
        if (j["files_cleared"] as? Bool) == true {
            let label = outgoing ? "已移出文件列表" : "文件已删除"
            return "\(label) · \(stateLabel(j["state"] as? String ?? "", outgoing: outgoing))"
        }
        let state = stateLabel(j["state"] as? String ?? "", outgoing: outgoing)
        let done = (j["transferred"] as? NSNumber)?.int64Value ?? 0
        let total = (j["size"] as? NSNumber)?.int64Value ?? 0
        if total > 0 {
            let pct = Int(Double(done) / Double(total) * 100)
            return "\(state) · \(byteString(done)) / \(byteString(total)) · \(pct)%"
        }
        return state
    }

    /// 格式化器只建一次：每条消息每次重建都要算宽度和文案，现建 DateFormatter 太贵。
    private static let clockFormat: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()
    private static let dayFormat: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm"
        return df
    }()

    /// 今天的消息只写时间，隔天才补上日期，扫一眼不会一列全是重复的日期。
    private func stamp(_ seconds: Double) -> String {
        guard seconds > 0 else { return "" }
        let date = Date(timeIntervalSince1970: seconds)
        return Calendar.current.isDateInToday(date)
            ? Self.clockFormat.string(from: date)
            : Self.dayFormat.string(from: date)
    }

    /// 只取时分，用于「x 已送达」。
    private func clock(_ seconds: Double) -> String {
        guard seconds > 0 else { return "" }
        return Self.clockFormat.string(from: Date(timeIntervalSince1970: seconds))
    }

    private func metaText(_ j: [String: Any]) -> String {
        let created = (j["created_at"] as? NSNumber)?.doubleValue ?? 0
        let updated = (j["updated_at"] as? NSNumber)?.doubleValue ?? 0
        let outgoing = (j["direction"] as? String) == "send"
        // 离线排队后由 core 自动补发的那几条：created_at 是用户点发送的时间，
        // updated_at 才是真正发出去的时间，两个都写出来才看得出在队列里等了多久。
        let wasQueued = (j["auto_sent"] as? Bool) == true
        var parts: [String] = []
        if wasQueued, outgoing {
            parts.append(stamp(created > 0 ? created : updated))
            let sent = clock(updated)
            if !sent.isEmpty { parts.append("\(sent) 已送达") }
        } else {
            parts.append(stamp(updated))
            // 文件气泡下面那行已经有「已发送」，这里只给文字消息补状态，免得重复。
            if outgoing && (j["kind"] as? String) == "text" { parts.append("已发送") }
        }
        if let err = j["error"] as? String, !err.isEmpty { parts.append(err) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: - NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === filesTable { return sortedFiles().count }
        return conversations.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === filesTable {
            return fileCell(column: tableColumn, row: row)
        }
        guard row < conversations.count else { return nil }
        let id = NSUserInterfaceItemIdentifier("conversation-cell")
        var cell = tableView.makeView(withIdentifier: id, owner: self) as? ConversationCell
        if cell == nil {
            cell = ConversationCell(frame: NSRect(x: 0, y: 0, width: 204, height: 56))
            cell?.identifier = id
        }
        cell?.configure(conversations[row])
        return cell
    }

    /// 文件页的单元格：五列都用同一套标识，回收复用。
    private func fileCell(column: NSTableColumn?, row: Int) -> NSView? {
        let list = sortedFiles()
        guard row < list.count else { return nil }
        let job = list[row]
        let colId = column?.identifier.rawValue ?? "fname"

        if colId == "ffav" {
            let id = NSUserInterfaceItemIdentifier("fav-cell")
            var btn = filesTable.makeView(withIdentifier: id, owner: self) as? NSButton
            if btn == nil {
                btn = NSButton(frame: NSRect(x: 2, y: 5, width: 24, height: 24))
                btn?.identifier = id
                btn?.isBordered = false
                btn?.target = self
                btn?.action = #selector(toggleFavorite(_:))
            }
            let fav = (job["favorite"] as? Bool) ?? false
            // 用文字星星：无边框按钮配 SF Symbol 在列表里会画不出来（模板图 + 空标题）。
            btn?.title = fav ? "★" : "☆"
            btn?.font = NSFont.systemFont(ofSize: 14)
            btn?.contentTintColor = fav ? .systemYellow : .tertiaryLabelColor
            btn?.toolTip = fav ? "取消收藏（收藏的文件不会被清理）" : "收藏"
            btn?.tag = row
            return btn
        }

        let id = NSUserInterfaceItemIdentifier("file-\(colId)")
        var cell = filesTable.makeView(withIdentifier: id, owner: self) as? NSTableCellView
        if cell == nil {
            let c = NSTableCellView(frame: NSRect(x: 0, y: 0, width: 170, height: 34))
            c.identifier = id
            // 单元格自己裁一次：文字再长也只能在自己的列里省略，
            // 不会压到隔壁的类型 / 接收人上。
            c.wantsLayer = true
            c.layer?.masksToBounds = true
            let tf = NSTextField(labelWithString: "")
            tf.font = NSFont.systemFont(ofSize: 11.5)
            tf.lineBreakMode = .byTruncatingMiddle
            tf.maximumNumberOfLines = 1
            tf.isSelectable = false
            c.textField = tf
            c.addSubview(tf)
            cell = c
        }
        guard let tf = cell?.textField else { return cell }
        // 宽度跟着列走，别写死：列宽一调，写死的宽度就会伸到隔壁列去。
        let colWidth = column?.width ?? 120
        tf.frame = NSRect(x: 4, y: 8, width: max(20, colWidth - 10), height: 18)
        switch colId {
        case "fname":
            tf.stringValue = job["file_name"] as? String ?? "文件"
            tf.textColor = .labelColor
            tf.font = NSFont.systemFont(ofSize: 12)
            tf.lineBreakMode = .byTruncatingMiddle
            tf.toolTip = job["file_name"] as? String
        case "ftype":
            tf.stringValue = ext(job)
            tf.textColor = .secondaryLabelColor
        case "fpeer":
            let dir = (job["direction"] as? String) == "send" ? "发给" : "来自"
            let peer = job["peer_name"] as? String ?? "-"
            tf.stringValue = "\(dir) \(peer)"
            tf.textColor = .secondaryLabelColor
            tf.toolTip = "\(dir) \(peer)"
        case "ftime":
            let at = (job["updated_at"] as? NSNumber)?.doubleValue ?? 0
            let df = DateFormatter()
            df.dateFormat = "MM-dd HH:mm"
            tf.stringValue = at > 0 ? df.string(from: Date(timeIntervalSince1970: at)) : ""
            tf.textColor = .tertiaryLabelColor
            tf.alignment = .right
        default:
            tf.stringValue = ""
        }
        // 表格自己的 menu 传不到单元格里的文字控件上，右键就什么都不弹；
        // 每个单元格（和它的 textField）各挂一份按行现拼的菜单。
        // 这里必须是「文件页」的菜单：文件项不该再出现「删除消息…」。
        let rowMenu = actionMenu(for: job, inFilesPane: true)
        tf.menu = rowMenu
        cell?.menu = rowMenu
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if notification.object as? NSTableView === filesTable { return }
        // 刷新时自动恢复的选中项不算用户操作，不能因此跳出文件页。
        if syncingSelection { return }
        let row = conversationTable.selectedRow
        guard row >= 0, row < conversations.count else { return }
        if selectedPeerId != conversations[row].id {
            pendingFile = nil
            noteField.placeholderString = "输入消息…"
        }
        selectedPeerId = conversations[row].id
        if showingFiles { setShowingFiles(false) }
        updateHeader()
        rebuildMessages(force: true)
    }

    // MARK: - 通用菜单

    @objc private func refreshPeers() {
        guard let shell = shellProvider() else { return }
        _ = da_transfer_announce(shell)
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, let shell = self.shellProvider() else { return }
            _ = da_transfer_announce(shell)
            self.refresh()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            self?.refresh()
        }
    }

    @objc private func showGeneralMenu(_ sender: NSButton) {
        let menu = NSMenu()

        let nameItem = NSMenuItem(
            title: "更改设备名称…（\(OnboardingWindowController.savedNickname())）",
            action: #selector(changeDeviceName),
            keyEquivalent: ""
        )
        nameItem.target = self
        menu.addItem(nameItem)
        menu.addItem(.separator())

        let codeItem = NSMenuItem(title: "本机连接口令：\(localCode)", action: nil, keyEquivalent: "")
        codeItem.isEnabled = false
        menu.addItem(codeItem)

        let refresh = NSMenuItem(title: "刷新本机口令", action: #selector(refreshCode), keyEquivalent: "")
        refresh.target = self
        menu.addItem(refresh)
        menu.addItem(.separator())

        let peerName = conversations.first(where: { $0.id == selectedPeerId })?.name
        let peerCode = selectedPeerId.flatMap { peerCodes[$0] }
        let peerItem = NSMenuItem(
            title: peerName == nil ? "对方口令：先选择设备" : "\(peerName!) 的口令：\(peerCode ?? "未设置")",
            action: nil,
            keyEquivalent: ""
        )
        peerItem.isEnabled = false
        menu.addItem(peerItem)

        let setPeer = NSMenuItem(title: "输入对方口令…", action: #selector(promptPeerCode), keyEquivalent: "")
        setPeer.target = self
        setPeer.isEnabled = selectedPeerId != nil
        menu.addItem(setPeer)
        menu.addItem(.separator())

        let dirItem = NSMenuItem(title: "接收文件夹：\(prettyPath(receiveDir))", action: nil, keyEquivalent: "")
        dirItem.isEnabled = false
        menu.addItem(dirItem)

        let changeDir = NSMenuItem(title: "更改接收文件夹…", action: #selector(changeReceiveDir), keyEquivalent: "")
        changeDir.target = self
        menu.addItem(changeDir)

        let openDir = NSMenuItem(title: "在访达中打开", action: #selector(openReceiveDir), keyEquivalent: "")
        openDir.target = self
        menu.addItem(openDir)
        menu.addItem(.separator())

        // 消息保留期
        let keepTitle = retentionDays == 0 ? "消息保留：永久" : "消息保留：\(retentionDays) 天"
        let keepItem = NSMenuItem(title: keepTitle, action: nil, keyEquivalent: "")
        let keepMenu = NSMenu()
        for days in [30, 90, 180, 365] {
            let it = NSMenuItem(
                title: "保留 \(days) 天", action: #selector(setRetentionDays(_:)), keyEquivalent: ""
            )
            it.target = self
            it.tag = days
            it.state = retentionDays == UInt32(days) ? .on : .off
            keepMenu.addItem(it)
        }
        let forever = NSMenuItem(title: "永久保留", action: #selector(setRetentionDays(_:)), keyEquivalent: "")
        forever.target = self
        forever.tag = 0
        forever.state = retentionDays == 0 ? .on : .off
        keepMenu.addItem(forever)
        keepItem.submenu = keepMenu
        menu.addItem(keepItem)

        let pruneTitle = retentionDays == 0
            ? "删除 N 天前的消息…"
            : "删除 \(retentionDays) 天前的消息…"
        let pruneItem = NSMenuItem(title: pruneTitle, action: #selector(pruneOldMessages(_:)), keyEquivalent: "")
        pruneItem.target = self
        menu.addItem(pruneItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func setRetentionDays(_ sender: NSMenuItem) {
        guard let shell = shellProvider() else { return }
        let days = UInt32(max(0, sender.tag))
        _ = da_transfer_set_retention(shell, days)
        retentionDays = days
        alertSheet(days == 0
            ? "已改为永久保留消息。注意：文件本身还是会越来越大，可以手动清理。"
            : "已把消息保留期设为 \(days) 天，超出这个时间的消息会在下次启动或手动清理时删除。")
        refresh(force: true)
    }

    /// 手动清理：消息记录连同接收目录里的文件一起删，收藏的一律保留。
    @objc private func pruneOldMessages(_ sender: Any?) {
        guard let shell = shellProvider() else { return }
        let days = retentionDays == 0 ? 90 : retentionDays
        let alert = NSAlert()
        alert.messageText = "删除 \(days) 天前的消息？"
        alert.informativeText = "会同时删掉这些消息在接收文件夹里的文件。收藏的消息和文件不会动，你自己发出去的原文件也不会动。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var removedFiles: UInt32 = 0
        let removed = da_transfer_prune(shell, days, &removedFiles)
        RefIndex.pruneMissing()
        alertSheet(removed < 0
            ? "清理失败，请稍后重试。"
            : "已删除 \(removed) 条消息、\(removedFiles) 个文件。")
        refresh(force: true)
    }

    @objc private func refreshCode() {
        guard let shell = shellProvider() else { return }
        _ = da_transfer_refresh_code(shell)
        refresh()
    }

    /// 通用设置里的「更改设备名称」：与引导页共用昵称口径，并立即同步给互传服务。
    @objc private func changeDeviceName() {
        let alert = NSAlert()
        alert.messageText = "更改设备名称"
        alert.informativeText = "局域网里的其他设备会看到这个名字，最多 24 个字。"
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = OnboardingWindowController.savedNickname()
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let name = OnboardingWindowController.normalizedNickname(field.stringValue)
        UserDefaults.standard.set(name, forKey: OnboardingWindowController.nicknameKey)
        guard let shell = shellProvider() else {
            alertSheet("设备名已保存，但互传服务未就绪，下次启动后生效。")
            refresh(force: true)
            return
        }
        let ok = name.withCString { da_transfer_set_name(shell, $0) } == 0
        if !ok { alertSheet("设备名已保存，但广播失败，下次启动互传服务后生效。") }
        _ = da_transfer_announce(shell)
        refresh(force: true)
    }

    @objc private func promptPeerCode() {
        guard let id = selectedPeerId,
              let c = conversations.first(where: { $0.id == id }) else { return }
        if let code = requestCode(for: id, name: c.name) {
            peerCodes[id] = code
        }
    }

    /// 左侧「添加」：复用协议层的口令握手，验证通过才写入「我的设备」。
    @objc private func addPeer() {
        guard let shell = shellProvider() else { return }
        // 候选直接取快照里的设备，而不是侧栏会话：被「删除设备」藏起来的设备
        // 仍然要能在添加弹窗里重新验证并加回来。
        let candidates: [(id: String, name: String, platform: String, trusted: Bool, status: String)] =
            peers.compactMap { p in
                guard let id = p["id"] as? String else { return nil }
                return (
                    id: id,
                    name: p["name"] as? String ?? "未命名",
                    platform: p["platform"] as? String ?? "unknown",
                    trusted: p["trusted"] as? Bool ?? false,
                    status: p["status"] as? String ?? "offline"
                )
            }.sorted {
                if $0.trusted != $1.trusted { return !$0.trusted }
                if ($0.status == "offline") != ($1.status == "offline") { return $0.status != "offline" }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        guard !candidates.isEmpty else {
            alertSheet("附近没有可添加的设备，请确认两台设备已打开且在同一局域网。")
            return
        }
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 108))

        let devicePopup = NSPopUpButton(frame: NSRect(x: 0, y: 76, width: 350, height: 26), pullsDown: false)
        for c in candidates {
            let suffix = c.trusted ? " · 已验证" : ""
            let item = NSMenuItem(
                title: "\(c.name)（\(platformLabel(c.platform))）\(suffix)",
                action: nil,
                keyEquivalent: ""
            )
            item.representedObject = c.id
            devicePopup.menu?.addItem(item)
        }
        devicePopup.selectItem(at: 0)
        accessory.addSubview(devicePopup)

        let codeField = NSTextField(frame: NSRect(x: 0, y: 42, width: 350, height: 26))
        codeField.placeholderString = "对方 4 位连接口令"
        codeField.alignment = .center
        codeField.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        accessory.addSubview(codeField)

        let groupField = NSTextField(frame: NSRect(x: 0, y: 8, width: 350, height: 26))
        groupField.placeholderString = "分组（可选）"
        groupField.stringValue = "家"
        accessory.addSubview(groupField)

        let alert = NSAlert()
        alert.messageText = "添加设备"
        alert.informativeText = "在对方设备左下角「通用设置」中查看 4 位口令。"
        alert.accessoryView = accessory
        alert.addButton(withTitle: "验证并添加")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        guard let peerId = devicePopup.selectedItem?.representedObject as? String else { return }
        let code = codeField.stringValue.trimmingCharacters(in: .whitespaces)
        guard code.count == 4, code.allSatisfy({ $0.isNumber }) else {
            alertSheet("口令应为 4 位数字。")
            return
        }
        let rawGroup = groupField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = rawGroup.isEmpty ? "未分组" : rawGroup

        DispatchQueue.global(qos: .userInitiated).async {
            let rc = peerId.withCString { p in
                code.withCString { c in
                    group.withCString { g in da_transfer_verify_peer(shell, p, c, g) }
                }
            }
            DispatchQueue.main.async { [self] in
                switch rc {
                case 0:
                    self.peerCodes[peerId] = code
                    self.unforget(peerId)
                    self.selectedPeerId = peerId
                    self.refresh(force: true)
                case 1:
                    self.alertSheet("口令不正确，请核对对方屏幕上的 4 位数字。")
                case 2:
                    self.alertSheet("连接失败，请确认两台设备在同一局域网、对方 App 已打开。")
                default:
                    self.alertSheet("添加失败，请稍后重试。")
                }
            }
        }
    }

    private func requestCode(for id: String, name: String) -> String? {
        if let code = peerCodes[id] { return code }
        let alert = NSAlert()
        alert.messageText = "输入「\(name)」的连接口令"
        alert.informativeText = "在对方设备左下角「通用设置」中查看 4 位口令。"
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "4 位数字"
        field.alignment = .center
        alert.accessoryView = field
        let resp = alert.runModal()
        guard resp == .alertFirstButtonReturn else { return nil }
        let code = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard code.count == 4, code.allSatisfy({ $0.isNumber }) else {
            alertSheet("口令应为 4 位数字。")
            return nil
        }
        peerCodes[id] = code
        return code
    }

    // MARK: - 操作

    /// 文件拖进消息区：直接选中并按当前会话发送，带上的留言写在第一条上。
    private func sendDroppedFiles(_ urls: [URL]) {
        guard let shell = shellProvider() else { return }
        guard let id = selectedPeerId,
              let c = conversations.first(where: { $0.id == id }) else {
            alertSheet("先在左侧选择一台设备，再把文件拖进消息区。")
            return
        }
        guard let code = requestCode(for: id, name: c.name) else { return }
        let note = noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var failed: [(String, String)] = []
        var sent = 0
        var firstUnreadable: String?
        for (i, url) in urls.enumerated() {
            let rc = send(shell: shell, peer: id, path: url.path, code: code, note: i == 0 && !note.isEmpty ? note : nil)
            if rc == 0 {
                sent += 1
            } else {
                let reason = sendFailureReason(fallback: "设备可能已离线，或文件不可读")
                if firstUnreadable == nil,
                   reason.contains("磁盘访问权限") || reason.contains("无法读取") {
                    firstUnreadable = reason
                }
                failed.append((url.lastPathComponent, reason))
            }
        }
        if sent > 0 { noteField.stringValue = "" }
        if let reason = firstUnreadable {
            alertUnreadable(reason)
        } else if !failed.isEmpty {
            let lines = failed.map { "\($0.0)：\($0.1)" }.joined(separator: "\n")
            alertSheet("这些文件发送失败：\n\(lines)")
        }
        refresh()
    }

    @objc private func pickFile() {
        guard let id = selectedPeerId,
              let c = conversations.first(where: { $0.id == id }) else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.prompt = "选择"
        picker.message = "选择要发送的文件"
        guard picker.runModal() == .OK, let url = picker.url else { return }
        pendingFile = url
        noteField.placeholderString = "已选择：\(url.lastPathComponent)（可加留言）"
        noteField.becomeFirstResponder()
    }

    @objc private func sendAction() {
        if pendingFile != nil {
            sendFile()
        } else {
            sendText()
        }
    }

    @objc private func sendText() {
        guard let shell = shellProvider() else { return }
        guard let id = selectedPeerId,
              let c = conversations.first(where: { $0.id == id }) else { return }
        let text = noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text.count <= 2000 else {
            alertSheet("消息最多 2000 字，分几条发吧。")
            return
        }
        guard let code = requestCode(for: id, name: c.name) else { return }

        let rc = text.withCString { t in
            id.withCString { pid in
                code.withCString { cd in
                    da_transfer_send_text(shell, pid, t, cd, nil)
                }
            }
        }
        if rc != 0 {
            alertSheet(sendFailureReason(fallback: "发送失败：设备可能已离线，或消息为空。"))
        } else {
            noteField.stringValue = ""
        }
        refresh()
    }

    @objc private func sendFile() {
        guard let shell = shellProvider() else { return }
        guard let id = selectedPeerId,
              let c = conversations.first(where: { $0.id == id }) else { return }
        guard let code = requestCode(for: id, name: c.name) else { return }
        guard let url = pendingFile else { return }

        let note = noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let rc = send(shell: shell, peer: id, path: url.path, code: code, note: note.isEmpty ? nil : note)
        if rc != 0 {
            let reason = sendFailureReason(fallback: "发送失败：设备可能已离线，或文件不可读。")
            if reason.contains("磁盘访问权限") || reason.contains("无法读取") {
                alertUnreadable(reason)
            } else {
                alertSheet(reason)
            }
        } else {
            noteField.stringValue = ""
            pendingFile = nil
            noteField.placeholderString = "输入消息…"
        }
        refresh()
    }

    private func send(shell: OpaquePointer, peer: String, path: String, code: String, note: String?) -> Int32 {
        path.withCString { p in
            peer.withCString { pid in
                code.withCString { c in
                    if let note {
                        return note.withCString { n in da_transfer_send(shell, pid, p, c, n) }
                    }
                    return da_transfer_send(shell, pid, p, c, nil)
                }
            }
        }
    }

    @objc private func changeReceiveDir() {
        guard let shell = shellProvider() else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = "选择"
        picker.message = "选择接收文件的文件夹"
        guard picker.runModal() == .OK, let url = picker.url else { return }
        let rc = url.path.withCString { da_transfer_set_receive_dir(shell, $0) }
        if rc != 0 {
            alertSheet("这个文件夹不可写，换一个试试。")
        }
        refresh()
    }

    @objc private func openReceiveDir() {
        guard !receiveDir.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: receiveDir))
    }

    /// 单击消息气泡：文件消息用默认 App 打开，文本消息不动。
    private func openMessage(job: [String: Any]) {
        if isText(job) {
            // 文本里可能是一条「备忘邀请」：点一下就把那本备忘开出来。
            if let text = job["text"] as? String,
               let id = LedgerInviteLink.ledgerID(in: text) {
                NotificationCenter.default.post(name: .daOpenLedgerRequested, object: id)
            }
            return
        }
        guard let url = localURL(for: job) else {
            alertSheet(missingFileTip(for: job))
            return
        }
        openWithDefaultApp(url)
    }

    /// 交给系统用默认 App 打开；没有关联 App 时给个提示，别静默失败。
    private func openWithDefaultApp(_ url: URL) {
        guard NSWorkspace.shared.open(url) else {
            alertSheet("系统打不开「\(url.lastPathComponent)」，可能没有对应的 App。")
            return
        }
    }

    @objc private func openInvitedLedger(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, !id.isEmpty else { return }
        NotificationCenter.default.post(name: .daOpenLedgerRequested, object: id)
    }

    private func alertSheet(_ text: String) {
        let a = NSAlert()
        a.messageText = "网上邻居"
        a.informativeText = text
        a.addButton(withTitle: "好")
        a.runModal()
    }

    /// 发送失败的原因：core 那边只回 -1，真正的文案从 da_transfer_last_error 取。
    private func sendFailureReason(fallback: String) -> String {
        var buf = [CChar](repeating: 0, count: 1024)
        let rc = da_transfer_last_error(&buf, buf.count)
        guard rc >= 0 else { return fallback }
        let msg = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? fallback : msg
    }

    /// 「读不了这个文件」的提示，多给一个直接跳系统设置的按钮。
    private func alertUnreadable(_ reason: String) {
        let a = NSAlert()
        a.messageText = "发送失败：读不了这个文件"
        a.informativeText = reason
        a.addButton(withTitle: "去授权")
        a.addButton(withTitle: "取消")
        if a.runModal() == .alertFirstButtonReturn {
            let urls = [
                "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles",
                "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
            ]
            for u in urls {
                if let url = URL(string: u), NSWorkspace.shared.open(url) { break }
            }
        }
    }

    // MARK: - 通知 / 定时

    private func startTimer() {
        timer?.invalidate()
        // 页面关掉也要轮询通知，否则新消息不弹；但没人看的时候 1.5s 一次
        // 已经足够（原来 0.5s 一次，等于每秒两次白唤醒）。
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: isShowing ? 0.5 : 1.5, repeats: true) {
            [weak self] _ in
            self?.refresh(force: false)
        }
        // 通知轮询晚 100ms 完全看不出来，但系统就能把这次唤醒和别人合并。
        timer?.tolerance = isShowing ? 0.1 : 0.5
    }

    private func deliverNotifications(_ list: [[String: Any]]) {
        let maxSeq = list.compactMap { ($0["seq"] as? NSNumber)?.uint64Value }.max() ?? 0
        if !primed {
            primed = true
            lastSeq = maxSeq
            updateSentState()
            return
        }
        for item in list {
            guard let seq = (item["seq"] as? NSNumber)?.uint64Value, seq > lastSeq else { continue }
            // 只弹需要人看一眼的：收到消息 / 文件、收文件失败、口令错误、发送失败。
            // 「已发送」「发现设备」这类自己刚做过的动作不弹，不然每发一条都响一下。
            let kind = item["kind"] as? String ?? ""
            let wanted = ["received", "receive_failed", "bad_code", "send_failed"]
            guard wanted.contains(kind) else { continue }
            let system = UNMutableNotificationContent()
            system.title = item["title"] as? String ?? "网上邻居"
            system.body = item["body"] as? String ?? ""
            system.sound = .default
            // 点通知把「网上邻居」面板翻出来。NSUserNotification 在这版 macOS
            // 上早就不工作了，新消息一条都不弹，只能换成 UNUserNotificationCenter。
            system.userInfo = ["open": "transfer"]
            let request = UNNotificationRequest(
                identifier: "da-transfer-\(seq)",
                content: system,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request) { error in
                if let error { NSLog("本机通知投递失败：%@", error.localizedDescription) }
            }
        }
        lastSeq = max(lastSeq, maxSeq)
    }

    /// 自动补发成功的消息，按时间从新到旧。
    private var autoSentJobs: [[String: Any]] {
        jobs
            .filter { ($0["auto_sent"] as? Bool) == true }
            .sorted {
                (($0["updated_at"] as? NSNumber)?.intValue ?? 0) > (($1["updated_at"] as? NSNumber)?.intValue ?? 0)
            }
    }

    private func updateSentState() {
        let seen = UserDefaults.standard.integer(forKey: Self.sentSeenAtKey)
        sentUnread = autoSentJobs.filter {
            (($0["updated_at"] as? NSNumber)?.intValue ?? 0) > seen
        }.count
        updateBell()
    }

    @objc private func showSentList(_ sender: NSButton) {
        UserDefaults.standard.set(Int(Date().timeIntervalSince1970), forKey: Self.sentSeenAtKey)
        sentUnread = 0
        updateBell()
        let menu = NSMenu()
        let list = autoSentJobs
        if list.isEmpty {
            let item = NSMenuItem(title: "还没有补发成功的消息", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            for job in list.prefix(20) {
                let peer = job["peer_name"] as? String ?? "对方"
                let kind = job["kind"] as? String ?? "file"
                let what = kind == "text"
                    ? (job["text"] as? String ?? "文本消息")
                    : (job["file_name"] as? String ?? "文件")
                let at = Date(timeIntervalSince1970: (job["updated_at"] as? NSNumber)?.doubleValue ?? 0)
                let item = NSMenuItem(
                    title: "给 \(peer)：\(what)  ·  \(f.string(from: at))",
                    action: nil, keyEquivalent: ""
                )
                item.isEnabled = false
                menu.addItem(item)
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    private func updateBell() {
        guard let bell = bellButton else { return }
        bell.image = NSImage(
            systemSymbolName: sentUnread > 0 ? "bell.badge.fill" : "bell",
            accessibilityDescription: "已发送提醒"
        )
        bell.contentTintColor = sentUnread > 0 ? .systemRed : .secondaryLabelColor
    }

    // MARK: - 文案

    private func statusColor(_ s: String) -> NSColor {
        switch s {
        case "queued", "waiting_connection": return .systemGray
        case "sending", "receiving": return .systemOrange
        case "received": return .systemGreen
        case "failed": return .systemRed
        case "canceled": return .systemGray
        default: return .systemGray
        }
    }

    /// `outgoing` 只影响 success 这一档：同一条记录（state=received）自己发出去的要写「已发送」，
    /// 收到的才写「已接收」。
    private func stateLabel(_ s: String, outgoing: Bool = false) -> String {
        if outgoing && s == "received" { return "已发送" }
        switch s {
        case "waiting_connection": return "等待"
        case "queued": return "待发送"
        case "sending": return "发送中"
        case "receiving": return "接收中"
        case "received": return "已接收"
        case "failed": return "失败"
        case "canceled": return "已取消"
        default: return s
        }
    }

    private func platformLabel(_ p: String) -> String {
        switch p {
        case "macos": return "Mac"
        case "windows": return "Windows"
        case "ios": return "iPhone"
        case "android": return "Android"
        default: return p
        }
    }

    private func byteString(_ n: Int64) -> String {
        // ByteCountFormatter 对 0 会输出 "Zero KB"，在气泡里看着像 bug。
        guard n > 0 else { return "0 KB" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: n)
    }

    @objc private func copyReference(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let url = localURL(for: job)
        else { return }
        let link = LedgerFileRef.make(path: url.path)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(link, forType: .string)
        showToast("引用已复制，粘到备忘里点一下就能打开")
    }

    /// 备忘里点了文件引用：把「文件」页翻出来，并选中那一条。
    func showFiles(selecting path: String?) {
        if panel == nil { build() }
        show()
        setShowingFiles(true)
        guard let path else { return }
        let list = sortedFiles()
        if let index = list.firstIndex(where: { ($0["save_path"] as? String) == path }) {
            filesTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            filesTable.scrollRowToVisible(index)
        }
    }

    /// 底部一闪而过的提示：复制这种动作用它回一句，比弹框轻。
    private func showToast(_ text: String) {
        guard let panel, let content = panel.contentView else { return }
        toastView?.removeFromSuperview()
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11.5)
        label.textColor = .white
        label.alignment = .center
        label.sizeToFit()
        let width = label.frame.width + 26
        let box = NSView(frame: NSRect(x: (content.bounds.width - width) / 2, y: 70, width: width, height: 28))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
        box.layer?.cornerRadius = 14
        box.autoresizingMask = [.minXMargin, .maxXMargin]
        label.frame.origin = NSPoint(x: 13, y: (28 - label.frame.height) / 2)
        box.addSubview(label)
        content.addSubview(box)
        toastView = box
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self, weak box] in
            guard let self, let box, self.toastView === box else { return }
            box.removeFromSuperview()
            self.toastView = nil
        }
    }

    private func prettyPath(_ p: String) -> String {
        guard !p.isEmpty else { return "未设置" }
        let home = NSHomeDirectory()
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }
}

// MARK: - 消息右键操作

extension TransferPanel {
    /// 这条消息对应的本地文件：收到的看接收目录，自己发的看发送时的源文件。
    private func localURL(for job: [String: Any]) -> URL? {
        let candidates = [job["save_path"] as? String, job["source_path"] as? String]
        for case let path? in candidates where !path.isEmpty {
            if FileManager.default.fileExists(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    /// 「文件已经没了」要说清是哪种：自己发的＝原文件被移走，收到的＝删掉了。
    private func missingFileTip(for job: [String: Any]) -> String {
        let cleared = (job["files_cleared"] as? Bool) == true
        if (job["direction"] as? String) == "send" {
            if cleared { return "这条文件记录已经移出文件列表，你自己的原文件没动。" }
            let p = job["source_path"] as? String ?? ""
            return p.isEmpty
                ? "这个文件的原始位置不记得了。"
                : "原文件已经不在原位置了：\(prettyPath(p))"
        }
        return cleared ? "文件已删除。" : "文件不在本机。"
    }

    /// `inFilesPane`：同一个 `actionMenu` 在文件页和会话气泡里共用，
    /// 但「删除」的含义不一样——文件页删的是这份文件，气泡里删的是这条记录。
    private func actionMenu(for job: [String: Any], inFilesPane: Bool = false) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = job
            item.isEnabled = enabled
            menu.addItem(item)
        }
        let file = localURL(for: job)
        let outgoing = (job["direction"] as? String) == "send"
        if outgoing {
            // 自己发出去的消息同样能查看、另存、去访达找原件。
            add("转发…", #selector(forwardMessage(_:)))
            add("分享给微信", #selector(shareToWeChat(_:)))
            if !isText(job) {
                add("打开", #selector(openJobMessage(_:)), enabled: file != nil)
                add("在访达中显示", #selector(revealJobFile(_:)), enabled: file != nil)
                add("另存为…", #selector(saveAsMessage(_:)), enabled: file != nil)
                add("复制引用链接", #selector(copyReference(_:)), enabled: file != nil)
            }
            let oe = ext(job)
            if DocumentTools.isDocument(oe) {
                add("文档拆分…", #selector(splitDocument(_:)), enabled: file != nil)
                add("简单打印…", #selector(simplePrintMessage(_:)), enabled: file != nil)
            } else if oe == "docx" {
                add("简单打印…", #selector(simplePrintMessage(_:)), enabled: file != nil)
            } else if oe == "zip" {
                add("解压查看…", #selector(unzipMessage(_:)), enabled: file != nil)
            }
            let st = job["state"] as? String ?? ""
            if st == "failed" || st == "canceled" {
                add("重新发送", #selector(retryJobFromMenu(_:)))
            }
            menu.addItem(.separator())
            if inFilesPane && !isText(job) {
                // 文件页里删的是「这份文件」：把它从文件页移走，会话记录留着，
                // 你自己选的位置上那份原文件绝不动。
                add("删除文件…", #selector(deleteFileOnly(_:)))
            } else {
                // 只删这条消息记录，绝不碰你自己那份原文件。
                add("删除这条消息…", #selector(deleteSentJob(_:)))
            }
            return menu
        }
        add("转发…", #selector(forwardMessage(_:)))
        add("分享给微信", #selector(shareToWeChat(_:)))
        if !isText(job) {
            add("打开", #selector(openJobMessage(_:)), enabled: file != nil)
            // 把这一份文件复制成一条链接，粘进备忘里就能点开——图片直接预览，
            // 其它类型跳到文件页并选中它。
            add("复制引用链接", #selector(copyReference(_:)), enabled: file != nil)
            add("另存为…", #selector(saveAsMessage(_:)), enabled: file != nil)
            add("在访达中显示", #selector(revealJobFile(_:)), enabled: file != nil)
        }
        let e = ext(job)
        if DocumentTools.isDocument(e) {
            add("文档拆分…", #selector(splitDocument(_:)), enabled: file != nil)
            add("简单打印…", #selector(simplePrintMessage(_:)), enabled: file != nil)
        } else if e == "docx" {
            add("简单打印…", #selector(simplePrintMessage(_:)), enabled: file != nil)
        } else if e == "zip" {
            add("解压查看…", #selector(unzipMessage(_:)), enabled: file != nil)
        }
        menu.addItem(.separator())
        if isText(job) {
            add("删除消息…", #selector(deleteJob(_:)))
        } else {
            // 文件消息只删文件：消息留在会话里，显示成「文件已删除」。
            add("删除文件…", #selector(deleteFileOnly(_:)))
        }
        return menu
    }

    // MARK: - 右键菜单 / 删除

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === conversationTable.menu {
            let row = conversationTable.clickedRow >= 0
                ? conversationTable.clickedRow : conversationTable.selectedRow
            guard row >= 0, row < conversations.count else { return }
            let c = conversations[row]
            let item = NSMenuItem(
                title: "删除设备「\(c.name)」…",
                action: #selector(deleteConversation(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = c.id
            menu.addItem(item)
            return
        }
        if menu === filesTable.menu {
            let row = filesTable.clickedRow >= 0 ? filesTable.clickedRow : filesTable.selectedRow
            let list = sortedFiles()
            guard row >= 0, row < list.count else { return }
            // 右键顺手选中这一行，操作结果在列表里看得见。
            if filesTable.clickedRow >= 0, filesTable.selectedRow != row {
                filesTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            // 和会话气泡用同一套菜单，避免两处操作项对不上。
            let shared = actionMenu(for: list[row], inFilesPane: true)
            for item in shared.items {
                menu.addItem(item)
            }
        }
    }

    @objc private func openJobMessage(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any] else { return }
        guard let url = localURL(for: job) else {
            alertSheet(missingFileTip(for: job))
            return
        }
        openWithDefaultApp(url)
    }

    /// 只删文件：磁盘上的原件删掉、从文件页移除，会话里的那条消息留着，显示成「文件已删除」。
    @objc private func deleteFileOnly(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let shell = shellProvider() else { return }
        let id = job["id"] as? String ?? ""
        guard !id.isEmpty else { return }
        let name = job["file_name"] as? String ?? "文件"
        let outgoing = (job["direction"] as? String) == "send"
        let alert = NSAlert()
        alert.messageText = "删除「\(name)」？"
        alert.informativeText = outgoing
            ? "这条文件记录会从文件页移走；你自己的原文件不动，会话里的这条消息保留。"
            : "文件会从本机和文件页删掉，会话里的这条消息保留，显示为「文件已删除」。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除文件")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if id.withCString({ da_transfer_clear_job_file(shell, $0) }) != 0 {
            alertSheet("删除失败，请稍后重试。")
            return
        }
        if let path = job["save_path"] as? String, !path.isEmpty { RefIndex.forget(path: path) }
        RefIndex.pruneMissing()
        refresh(force: true)
    }

    @objc private func retryJobFromMenu(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let shell = shellProvider() else { return }
        let id = job["id"] as? String ?? ""
        guard !id.isEmpty else { return }
        if id.withCString({ da_transfer_retry(shell, $0) }) != 0 {
            let reason = sendFailureReason(fallback: "重新发送失败，请稍后重试。")
            if reason.contains("磁盘访问权限") || reason.contains("无法读取") {
                alertUnreadable(reason)
            } else {
                alertSheet(reason)
            }
        }
        refresh(force: true)
    }

    /// 删除自己发出去的一条消息：只删这边的记录，原文件不动，也不影响对方。
    @objc private func deleteSentJob(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let shell = shellProvider() else { return }
        let id = job["id"] as? String ?? ""
        guard !id.isEmpty else { return }
        let isTextJob = isText(job)
        let label = isTextJob ? "这条消息" : "「\(job["file_name"] as? String ?? "文件")」"
        let alert = NSAlert()
        alert.messageText = "删除\(label)？"
        alert.informativeText = isTextJob
            ? "只删你这边这条记录，对方已经收到的不会撤回。"
            : "只删你这边这条记录：你自己的原文件不会被删除，对方已经收到的也不会撤回。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if id.withCString({ da_transfer_delete_job(shell, $0) }) != 0 {
            alertSheet("删除失败，请稍后重试。")
        }
        if let path = job["source_path"] as? String, !path.isEmpty { RefIndex.forget(path: path) }
        refresh(force: true)
    }

    @objc private func revealJobFile(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let url = localURL(for: job) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// 删除一条消息：记录和接收目录里的原件一起清掉。
    @objc private func deleteJob(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let shell = shellProvider() else { return }
        let id = job["id"] as? String ?? ""
        guard !id.isEmpty else { return }
        let label = isText(job) ? "这条消息" : "「\(job["file_name"] as? String ?? "文件")」"
        let alert = NSAlert()
        alert.messageText = "删除\(label)？"
        var info = "删除后不可恢复。"
        if let path = job["save_path"] as? String, !path.isEmpty {
            info += "接收目录里的原件也会一并删掉。"
        }
        alert.informativeText = info
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if id.withCString({ da_transfer_delete_job(shell, $0) }) != 0 {
            alertSheet("删除失败，请稍后重试。")
        }
        if let path = job["save_path"] as? String, !path.isEmpty { RefIndex.forget(path: path) }
        RefIndex.pruneMissing()
        refresh(force: true)
    }

    /// 删除设备：撤销口令信任并把它从列表里藏起来（附近广播仍能发现）。
    @objc private func deleteConversation(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let conv = conversations.first(where: { $0.id == id }),
              let shell = shellProvider() else { return }
        let alert = NSAlert()
        alert.messageText = "删除设备「\(conv.name)」？"
        alert.informativeText = "会从「我的设备」里移除，附近的设备仍会被发现；重新添加需要再输入对方的口令。与这台设备的消息记录会一起删除（已收藏的保留，接收目录里的原件一并删掉）。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        _ = id.withCString { da_transfer_forget_peer(shell, $0) }
        peerCodes.removeValue(forKey: id)
        forgottenPeers.insert(id)
        persistForgottenPeers()
        if selectedPeerId == id { selectedPeerId = nil }
        refresh(force: true)
    }

    private func persistForgottenPeers() {
        UserDefaults.standard.set(Array(forgottenPeers), forKey: Self.forgottenPeersKey)
    }

    /// 重新验证成功后要解除隐藏。
    private func unforget(_ peerId: String) {
        guard forgottenPeers.contains(peerId) else { return }
        forgottenPeers.remove(peerId)
        persistForgottenPeers()
    }

    /// 用系统弹窗选一台在线设备，避免右键菜单里再嵌一层菜单难以回归。
    private func choosePeer(_ completion: (Conversation) -> Void) {
        let candidates = conversations.filter { $0.status == "online" || $0.status == "busy" }
        guard !candidates.isEmpty else {
            alertSheet("没有在线设备可转发，等对方重新出现再试。")
            return
        }
        let alert = NSAlert()
        alert.messageText = "转发到"
        alert.informativeText = "选择一台在线设备"
        alert.addButton(withTitle: "转发")
        alert.addButton(withTitle: "取消")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 26))
        popup.addItems(withTitles: candidates.map { "\($0.name) · \(platformLabel($0.platform))" })
        alert.accessoryView = popup
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        completion(candidates[popup.indexOfSelectedItem])
    }

    private func forwardFile(_ url: URL, to peer: Conversation) {
        guard let shell = shellProvider(),
              let code = requestCode(for: peer.id, name: peer.name) else { return }
        let rc = send(shell: shell, peer: peer.id, path: url.path, code: code, note: "转发")
        if rc != 0 { alertSheet("转发失败，请确认设备在线且文件可读。") }
        refresh()
    }

    @objc private func forwardMessage(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any] else { return }
        choosePeer { [weak self] peer in
            guard let self, let shell = shellProvider(),
                  let code = requestCode(for: peer.id, name: peer.name) else { return }
            if isText(job) {
                let text = "转发：" + (job["text"] as? String ?? "")
                let rc = text.withCString { t in
                    peer.id.withCString { pid in
                        code.withCString { cd in da_transfer_send_text(shell, pid, t, cd, nil) }
                    }
                }
                if rc != 0 { alertSheet("转发失败，请确认设备在线。") }
            } else if let url = localURL(for: job) {
                forwardFile(url, to: peer)
            } else {
                alertSheet("这个文件不在本机，无法转发。")
            }
            refresh()
        }
    }

    @objc private func shareToWeChat(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any] else { return }
        let wechat = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.tencent.WeChat")
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.tencent.wechat")
        guard wechat != nil else {
            alertSheet("没有检测到 macOS 版微信。安装微信后重试。")
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        var tip = "已复制文字"
        if isText(job) {
            pasteboard.setString(job["text"] as? String ?? "", forType: .string)
        } else if let url = localURL(for: job) {
            pasteboard.writeObjects([url as NSURL])
            NSWorkspace.shared.activateFileViewerSelecting([url])
            tip = "已复制文件，可粘贴到微信聊天框发送"
        } else {
            alertSheet("这个文件不在本机，无法分享。")
            return
        }
        alertSheet("\(tip)。即将打开微信，请在聊天框粘贴发送。")
        if let url = URL(string: "weixin://") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func saveAsMessage(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let url = localURL(for: job) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.prompt = "存储"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: url, to: dest)
        } catch {
            alertSheet("另存为失败：\(error.localizedDescription)")
        }
    }

    @objc private func simplePrintMessage(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let url = localURL(for: job) else { return }
        do {
            let result = try DocumentTools.printablePDF(for: url, ext: ext(job))
            let panel = SimplePrintPanel(pdfURL: result.url, name: url.lastPathComponent)
            panel.onFinish = { [weak self] in
                if result.temporary { DocumentTools.removeTempDir(result.url.deletingLastPathComponent()) }
                self?.printPanel = nil
            }
            printPanel = panel
            panel.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        } catch {
            alertSheet("转换或打印失败：\(error.localizedDescription)")
        }
    }

    @objc private func splitDocument(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let url = localURL(for: job) else { return }
        // 非 PDF（docx / txt 等）先导成临时 PDF，拆完一起清理。
        let prepared: (url: URL, temporary: Bool)
        do {
            let printable = try DocumentTools.printablePDF(for: url, ext: ext(job))
            prepared = (printable.url, printable.temporary)
        } catch {
            alertSheet("转换或打印失败：\(error.localizedDescription)")
            return
        }
        let pages = DocumentTools.pageCount(prepared.url)
        guard pages > 0 else {
            if prepared.temporary { DocumentTools.removeTempDir(prepared.url.deletingLastPathComponent()) }
            alertSheet("这个文件没有可拆分的页面。")
            return
        }
        let panel = SplitRulePanel(totalPages: pages, fileName: url.lastPathComponent)
        panel.onConfirm = { [weak self] rules in
            do {
                let result = try DocumentTools.splitPDF(at: prepared.url, rules: rules)
                let temp = result.files.first?.deletingLastPathComponent()
                self?.showResultFiles(result.files, tempDir: temp, title: "文档拆分结果")
                if !result.invalid.isEmpty {
                    self?.alertSheet("已忽略无效或越界页码：\(result.invalid.joined(separator: "、"))")
                }
            } catch {
                self?.alertSheet("拆分失败：\(error.localizedDescription)")
            }
        }
        panel.onClose = { [weak self] in
            if prepared.temporary { DocumentTools.removeTempDir(prepared.url.deletingLastPathComponent()) }
            self?.splitPanel = nil
        }
        splitPanel = panel
        panel.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func unzipMessage(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? [String: Any],
              let url = localURL(for: job) else { return }
        do {
            let result = try DocumentTools.unzipToTemp(at: url)
            showResultFiles(result.entries, tempDir: result.dir, title: "解压查看")
        } catch {
            alertSheet("解压失败：\(error.localizedDescription)")
        }
    }

    private func showResultFiles(_ files: [URL], tempDir: URL?, title: String) {
        let window = ResultFilesWindowController(files: files, tempDir: tempDir, title: title)
        window.onForward = { [weak self] url in
            self?.choosePeer { peer in self?.forwardFile(url, to: peer) }
        }
        window.onClose = { [weak self] in
            DocumentTools.removeTempDir(tempDir)
            self?.resultWindow = nil
        }
        resultWindow = window
        window.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}