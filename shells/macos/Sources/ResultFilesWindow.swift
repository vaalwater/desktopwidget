// 拆分/解压结果的展示窗口：可打开、另存为、转发；关闭即清理临时目录。

import AppKit

final class ResultFilesWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    private let files: [URL]
    private let tempDir: URL?
    /// 赋值时同步刷新「转发到…」的可用状态：窗口是 init 里建 UI、
    /// 之后才挂回调的，只在 buildUI 里算一次会让按钮永远灰着。
    var onForward: ((URL) -> Void)? {
        didSet { forwardButton?.isEnabled = onForward != nil && !files.isEmpty }
    }
    var onClose: (() -> Void)?

    private var table: NSTableView!
    private var forwardButton: NSButton?

    init(files: [URL], tempDir: URL?, title: String) {
        self.files = files
        self.tempDir = tempDir
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 420),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 280)
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let title = NSTextField(labelWithString: "生成了 \(files.count) 个文件。可以打开、另存为或转发；关闭窗口会清理临时文件。")
        title.frame = NSRect(x: 18, y: 384, width: 584, height: 18)
        title.font = NSFont.systemFont(ofSize: 11.5)
        title.textColor = .secondaryLabelColor
        content.addSubview(title)

        table = NSTableView(frame: NSRect(x: 0, y: 0, width: 620, height: 0))
        table.rowHeight = 30
        table.headerView = nil
        table.allowsEmptySelection = false
        table.target = self
        table.doubleAction = #selector(openSelected)
        table.dataSource = self
        table.delegate = self
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        col.width = 600
        table.addTableColumn(col)

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 62, width: 588, height: 312))
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        content.addSubview(scroll)

        let save = NSButton(title: "另存为…", target: self, action: #selector(saveSelected))
        save.frame = NSRect(x: 16, y: 16, width: 100, height: 30)
        save.bezelStyle = .rounded
        content.addSubview(save)

        let forward = NSButton(title: "转发到…", target: self, action: #selector(forwardSelected))
        forward.frame = NSRect(x: 124, y: 16, width: 100, height: 30)
        forward.bezelStyle = .rounded
        forward.isEnabled = onForward != nil
        forwardButton = forward
        content.addSubview(forward)

        let open = NSButton(title: "打开", target: self, action: #selector(openSelected))
        open.frame = NSRect(x: 232, y: 16, width: 80, height: 30)
        open.bezelStyle = .rounded
        content.addSubview(open)

        let close = NSButton(title: "关闭", target: self, action: #selector(closeWindow))
        close.frame = NSRect(x: 524, y: 16, width: 80, height: 30)
        close.bezelStyle = .rounded
        content.addSubview(close)

        if !files.isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        } else {
            save.isEnabled = false
            open.isEnabled = false
            forward.isEnabled = false
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("result-cell")
        var cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView
        if cell == nil {
            let c = NSTableCellView(frame: NSRect(x: 0, y: 0, width: 580, height: 30))
            c.identifier = id
            let tf = NSTextField(labelWithString: "")
            tf.frame = NSRect(x: 4, y: 6, width: 570, height: 18)
            tf.font = NSFont.systemFont(ofSize: 12)
            tf.lineBreakMode = .byTruncatingMiddle
            c.textField = tf
            c.addSubview(tf)
            cell = c
        }
        let url = files[row]
        let pages = DocumentTools.pageCount(url)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        cell?.textField?.stringValue = "\(url.lastPathComponent)   ·   \(pages > 0 ? "\(pages) 页" : "文件")   ·   \(fmt.string(fromByteCount: Int64(size)))"
        return cell
    }

    private func selectedFile() -> URL? {
        let row = table.selectedRow
        return row >= 0 && row < files.count ? files[row] : nil
    }

    @objc private func openSelected() {
        guard let url = selectedFile() else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func saveSelected() {
        guard let url = selectedFile() else { return }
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
            alert("另存为失败：\(error.localizedDescription)")
        }
    }

    @objc private func forwardSelected() {
        guard let url = selectedFile() else { return }
        onForward?(url)
    }

    @objc private func closeWindow() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
        onClose = nil
        onForward = nil
    }

    private func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = "仔坞Docklet"
        a.informativeText = text
        a.addButton(withTitle: "好")
        a.runModal()
    }
}

/// 「文档拆分」面板：每行一段页码规则，第一段默认 1-总页数。
/// 「提取奇数页 / 偶数页」把完整页码写进最后一段，与 iOS 端同一套交互。
final class SplitRulePanel: NSWindowController, NSWindowDelegate {
    var onConfirm: (([String]) -> Void)?
    var onClose: (() -> Void)?
    private let totalPages: Int
    private let fileName: String
    private var rows: [(field: NSTextField, row: NSStackView)] = []
    private var stack: NSStackView!

    init(totalPages: Int, fileName: String) {
        self.totalPages = max(totalPages, 1)
        self.fileName = fileName
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 386),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "文档拆分"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let name = NSTextField(labelWithString: fileName)
        name.frame = NSRect(x: 16, y: 362, width: 448, height: 18)
        name.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        name.lineBreakMode = .byTruncatingMiddle
        name.toolTip = fileName
        content.addSubview(name)

        let pages = NSTextField(labelWithString: "总页数：\(totalPages) 页")
        pages.frame = NSRect(x: 16, y: 340, width: 448, height: 18)
        pages.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        content.addSubview(pages)

        let hint = NSTextField(labelWithString: "1,3,5 是提取第 1、3、5 页，1-5 是第 1 到第 5 页。每段生成一个新文档。")
        hint.frame = NSRect(x: 16, y: 316, width: 448, height: 20)
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byWordWrapping
        hint.maximumNumberOfLines = 2
        content.addSubview(hint)

        stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 96, width: 448, height: 214))
        // 用翻转容器当 documentView，否则第一段会被拉到滚动区底部。
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: 448, height: 214))
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 4),
            stack.widthAnchor.constraint(equalTo: doc.widthAnchor, constant: -12),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        addRow("1-\(totalPages)")

        let add = NSButton(title: "文档分段", target: self, action: #selector(addRowButton))
        add.frame = NSRect(x: 16, y: 56, width: 100, height: 28)
        add.bezelStyle = .rounded
        content.addSubview(add)

        let odd = NSButton(title: "提取奇数页", target: self, action: #selector(fillOdd))
        odd.frame = NSRect(x: 124, y: 56, width: 96, height: 28)
        odd.bezelStyle = .rounded
        content.addSubview(odd)

        let even = NSButton(title: "提取偶数页", target: self, action: #selector(fillEven))
        even.frame = NSRect(x: 228, y: 56, width: 96, height: 28)
        even.bezelStyle = .rounded
        content.addSubview(even)

        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        cancel.frame = NSRect(x: 336, y: 16, width: 60, height: 28)
        cancel.bezelStyle = .rounded
        content.addSubview(cancel)

        let confirm = NSButton(title: "确定", target: self, action: #selector(confirm))
        confirm.frame = NSRect(x: 404, y: 16, width: 60, height: 28)
        confirm.bezelStyle = .rounded
        confirm.keyEquivalent = "\r"
        content.addSubview(confirm)
    }

    private func addRow(_ value: String = "") {
        let field = NSTextField(string: value)
        field.placeholderString = "例如 1,3,5 或 1-5"
        field.font = NSFont.systemFont(ofSize: 12)
        field.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let row = NSStackView(views: [field])
        row.orientation = .horizontal
        row.spacing = 6
        field.widthAnchor.constraint(equalToConstant: 356).isActive = true
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -8).isActive = true
        rows.append((field, row))
        refreshDeleteButtons()
    }

    /// 第一段不能删；后面每段右侧挂一个减号。
    private func refreshDeleteButtons() {
        for (index, item) in rows.enumerated() {
            let existing = item.row.arrangedSubviews.compactMap { $0 as? NSButton }.first
            if index == 0 {
                existing?.removeFromSuperview()
            } else if existing == nil {
                let remove = NSButton(title: "－", target: self, action: #selector(removeRow(_:)))
                remove.bezelStyle = .circular
                remove.tag = index
                remove.toolTip = "删除这一段"
                item.row.addArrangedSubview(remove)
            } else {
                existing?.tag = index
            }
        }
    }

    @objc private func addRowButton() { addRow() }

    @objc private func removeRow(_ sender: NSButton) {
        guard sender.tag > 0, sender.tag < rows.count else { return }
        let item = rows.remove(at: sender.tag)
        stack.removeArrangedSubview(item.row)
        item.row.removeFromSuperview()
        refreshDeleteButtons()
    }

    /// 快捷按钮只改最后一段：多段时不会覆盖前面已经填好的规则。
    private func fill(last pages: [Int]) {
        guard !pages.isEmpty else { return }
        let text = pages.map(String.init).joined(separator: ",")
        (rows.last?.field ?? rows[0].field).stringValue = text
    }

    @objc private func fillOdd() { fill(last: stride(from: 1, through: totalPages, by: 2).map { $0 }) }
    @objc private func fillEven() { fill(last: stride(from: 2, through: totalPages, by: 2).map { $0 }) }

    @objc private func cancel() { window?.close() }

    @objc private func confirm() {
        let rules = rows.map { $0.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rules.isEmpty else {
            let a = NSAlert()
            a.messageText = "文档拆分"
            a.informativeText = "至少填写一段页码规则。"
            a.addButton(withTitle: "好")
            a.runModal()
            return
        }
        onConfirm?(rules)
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
        onClose = nil
        onConfirm = nil
    }
}

/// NSStackView 放进 NSScrollView 时用得上：让内容从顶部开始排。
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
