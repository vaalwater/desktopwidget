// 简单打印：自建打印面板 + 手动双面分批次。
//
// 口径（用户设定）：
// - 打印机、彩色（默认黑白）、打印范围（默认 1-总页数）
// - 手动双面默认关闭；打开后在下方列出「打印批次」卡片
// - 选中页码重新排序后两两配成一张纸：先打背面 → 变绿提示翻面等待 → 再打正面；
//   页数为奇数时最后剩下的一页没有背面，单独放到最后一批单面打
// - 拆分始终基于「打印范围」里解析出来的页码，而不是整份文档

import AppKit
import PDFKit

/// 一张打印批次卡片：批次标题、页码、状态说明，右侧一个动作按钮。
private final class BatchCardView: NSView {
    let titleLabel = NSTextField(labelWithString: "")
    let pagesLabel = NSTextField(labelWithString: "")
    let noteLabel = NSTextField(labelWithString: "")
    let actionButton = NSButton(title: "开始打印", target: nil, action: nil)

    var onAction: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1

        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        pagesLabel.font = NSFont.systemFont(ofSize: 11.5)
        pagesLabel.textColor = .secondaryLabelColor
        pagesLabel.lineBreakMode = .byTruncatingTail
        addSubview(pagesLabel)

        noteLabel.font = NSFont.systemFont(ofSize: 10.5)
        noteLabel.textColor = .tertiaryLabelColor
        noteLabel.lineBreakMode = .byTruncatingTail
        addSubview(noteLabel)

        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .small
        actionButton.font = NSFont.systemFont(ofSize: 11)
        actionButton.target = self
        actionButton.action = #selector(fire)
        addSubview(actionButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func fire() { onAction?() }

    override func layout() {
        super.layout()
        let w = bounds.width
        actionButton.frame = NSRect(x: w - 112, y: (bounds.height - 24) / 2, width: 98, height: 24)
        titleLabel.frame = NSRect(x: 14, y: bounds.height - 28, width: w - 140, height: 18)
        pagesLabel.frame = NSRect(x: 14, y: 26, width: w - 140, height: 16)
        noteLabel.frame = NSRect(x: 14, y: 8, width: w - 140, height: 14)
    }
}

final class SimplePrintPanel: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    /// 记住上次成功打印用的打印机名，下次打开面板直接选它。
    private static let lastPrinterKey = "da.lastPrinterName"
    private static let panelWidth: CGFloat = 520
    private static let cardHeight: CGFloat = 72
    private static let cardGap: CGFloat = 8

    private let sourceURL: URL
    private let totalPages: Int

    /// 按打印范围拆出来的批次，每批是一组页码。
    private var batches: [[Int]] = []
    private var cardViews: [BatchCardView] = []
    /// 当前等待用户点按钮的那一批。
    private var activeIndex = 0
    private var isPrinting = false
    private var finished = false
    private var tempDir: URL?
    private var queueIndex = 0

    private var hintLabel: NSTextField!
    private var printerLabel: NSTextField!
    private var printerPopup: NSPopUpButton!
    private var colorLabel: NSTextField!
    private var colorCheck: NSButton!
    private var rangeLabel: NSTextField!
    private var rangeField: NSTextField!
    private var duplexCheck: NSButton!
    private var cardsTitle: NSTextField!
    private var statusField: NSTextField!
    private var closeButton: NSButton!
    private var actionButton: NSButton!

    var onFinish: (() -> Void)?

    init(pdfURL: URL, name: String) {
        self.sourceURL = pdfURL
        self.totalPages = DocumentTools.pageCount(pdfURL)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SimplePrintPanel.panelWidth, height: 360),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "简单打印 · \(name)"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
        refreshBatches()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 界面

    private func buildUI() {
        guard let content = window?.contentView else { return }

        hintLabel = NSTextField(labelWithString: "手动双面关闭时单面打印；打开后先打每张纸的背面，翻面后再打正面。")
        hintLabel.font = NSFont.systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        content.addSubview(hintLabel)

        printerLabel = rowLabel("打印机")
        content.addSubview(printerLabel)

        printerPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        let printers = NSPrinter.printerNames
        if printers.isEmpty {
            printerPopup.addItem(withTitle: "未检测到打印机（可稍后在系统设置中添加）")
            printerPopup.isEnabled = false
        } else {
            printerPopup.addItems(withTitles: printers)
            // 优先选上次真正用过的打印机，其次是系统默认，减少每次重选。
            let last = UserDefaults.standard.string(forKey: Self.lastPrinterKey) ?? ""
            let def = NSPrintInfo.shared.printer.name
            if !last.isEmpty, printers.contains(last) {
                printerPopup.selectItem(withTitle: last)
            } else if !def.isEmpty, printers.contains(def) {
                printerPopup.selectItem(withTitle: def)
            }
        }
        content.addSubview(printerPopup)

        colorLabel = rowLabel("颜色")
        content.addSubview(colorLabel)

        colorCheck = NSButton(
            checkboxWithTitle: "彩色打印（关闭为黑白）", target: nil, action: nil
        )
        colorCheck.state = .off
        colorCheck.font = NSFont.systemFont(ofSize: 12)
        content.addSubview(colorCheck)

        rangeLabel = rowLabel("打印范围")
        content.addSubview(rangeLabel)

        rangeField = NSTextField(string: totalPages > 0 ? "1-\(totalPages)" : "")
        rangeField.font = NSFont.systemFont(ofSize: 12)
        rangeField.placeholderString = "例如 1-5,8；留空为全部页"
        rangeField.delegate = self
        rangeField.target = self
        rangeField.action = #selector(rangeEdited)
        content.addSubview(rangeField)

        duplexCheck = NSButton(
            checkboxWithTitle: "手动双面（先打背面，翻面后再打正面）",
            target: self, action: #selector(duplexToggled)
        )
        duplexCheck.state = .off
        duplexCheck.font = NSFont.systemFont(ofSize: 12)
        content.addSubview(duplexCheck)

        cardsTitle = NSTextField(labelWithString: "打印批次")
        cardsTitle.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        cardsTitle.textColor = .secondaryLabelColor
        cardsTitle.isHidden = true
        content.addSubview(cardsTitle)

        statusField = NSTextField(labelWithString: "")
        statusField.font = NSFont.systemFont(ofSize: 11.5)
        statusField.textColor = .secondaryLabelColor
        statusField.lineBreakMode = .byWordWrapping
        statusField.maximumNumberOfLines = 2
        content.addSubview(statusField)

        closeButton = NSButton(title: "关闭", target: self, action: #selector(cancel))
        closeButton.bezelStyle = .rounded
        content.addSubview(closeButton)

        actionButton = NSButton(title: "打印", target: self, action: #selector(printAll))
        actionButton.bezelStyle = .rounded
        actionButton.keyEquivalent = "\r"
        content.addSubview(actionButton)

        if totalPages <= 0 {
            rangeField.isEnabled = false
            duplexCheck.isEnabled = false
            actionButton.isEnabled = false
            statusField.stringValue = "这个 PDF 没有可打印的页面。"
        } else {
            statusField.stringValue = "共 \(totalPages) 页，默认打印全部页。"
        }
        layoutContent()
    }

    private func rowLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: 12)
        l.alignment = .right
        return l
    }

    private func layoutContent() {
        guard let content = window?.contentView else { return }
        let H = content.bounds.height

        hintLabel.frame = NSRect(x: 18, y: H - 30, width: Self.panelWidth - 36, height: 18)

        printerLabel.frame = NSRect(x: 20, y: H - 72, width: 84, height: 18)
        printerPopup.frame = NSRect(x: 110, y: H - 78, width: Self.panelWidth - 130, height: 26)

        colorLabel.frame = NSRect(x: 20, y: H - 110, width: 84, height: 18)
        colorCheck.frame = NSRect(x: 110, y: H - 112, width: 300, height: 20)

        rangeLabel.frame = NSRect(x: 20, y: H - 148, width: 84, height: 18)
        rangeField.frame = NSRect(x: 110, y: H - 154, width: Self.panelWidth - 130, height: 26)

        duplexCheck.frame = NSRect(x: 110, y: H - 188, width: Self.panelWidth - 130, height: 20)

        cardsTitle.frame = NSRect(x: 20, y: H - 216, width: 200, height: 18)

        var top = H - 226
        for card in cardViews {
            card.frame = NSRect(
                x: 20, y: top - Self.cardHeight,
                width: Self.panelWidth - 40, height: Self.cardHeight
            )
            top -= (Self.cardHeight + Self.cardGap)
        }

        statusField.frame = NSRect(x: 20, y: 96, width: Self.panelWidth - 40, height: 36)

        closeButton.frame = NSRect(x: Self.panelWidth - 220, y: 16, width: 88, height: 30)
        actionButton.frame = NSRect(x: Self.panelWidth - 124, y: 16, width: 96, height: 30)
    }

    /// 改窗口高度时保持顶边不动，面板看起来是向下长出来的。
    private func resizePanel(toContentHeight height: CGFloat) {
        guard let window else { return }
        let top = window.frame.maxY
        window.setContentSize(NSSize(width: Self.panelWidth, height: height))
        window.setFrameOrigin(NSPoint(x: window.frame.minX, y: top - window.frame.height))
        layoutContent()
    }

    // MARK: - 批次拆分

    /// 把当前打印范围拆成批次。
    /// 只看页码在范围里重新排序后的「第几次」，两两配成一张纸：
    /// 每对的第二个先打（背面），翻面后再打第一个（正面）；
    /// 页数为奇数时最后剩下的一页没有背面，单独放到最后一批单面打印。
    private func computeBatches(_ pages: [Int]) -> [[Int]] {
        guard !pages.isEmpty else { return [] }
        let sorted = pages.sorted()
        guard sorted.count > 1 else { return [sorted] }
        let pairCount = sorted.count / 2
        var fronts: [Int] = []
        var backs: [Int] = []
        for k in 0..<pairCount {
            fronts.append(sorted[k * 2])
            backs.append(sorted[k * 2 + 1])
        }
        var result: [[Int]] = [backs, fronts]
        if sorted.count % 2 == 1, let last = sorted.last {
            result.append([last])
        }
        return result
    }

    /// 解析打印范围；空串按全部页处理。
    private func selectedPages() -> (pages: [Int], invalid: [String])? {
        let spec = rangeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if spec.isEmpty { return (Array(1...max(totalPages, 1)), []) }
        let parsed = DocumentTools.parsePages(spec, maxPage: totalPages)
        return (parsed.pages, parsed.invalid)
    }

    private func batchDescription(_ pages: [Int], index: Int) -> String {
        if batches.count == 1 { return "全部页" }
        if index == 0 { return "先打印" }
        // 最后多出来的一页没有背面，单面打。
        if index == batches.count - 1, pages.count == 1, batches.count >= 3 {
            return "最后补打（单面）"
        }
        return "翻面后打印"
    }

    @objc private func duplexToggled() {
        refreshBatches()
    }

    @objc private func rangeEdited() {
        refreshBatches()
    }

    func controlTextDidChange(_ obj: Notification) {
        refreshBatches()
    }

    /// 重建批次卡片；打印进行中不重建，避免状态错位。
    private func refreshBatches() {
        guard !isPrinting else { return }
        let manualDuplex = duplexCheck.state == .on

        for card in cardViews { card.removeFromSuperview() }
        cardViews = []
        activeIndex = 0
        finished = false

        guard totalPages > 0, let parsed = selectedPages() else {
            batches = []
            applyLayoutForNoBatches(manualDuplex: manualDuplex)
            return
        }
        guard !parsed.pages.isEmpty else {
            batches = []
            statusField.stringValue = "打印范围里没有有效页码，请用 1-5,8 这样的写法。"
            applyLayoutForNoBatches(manualDuplex: manualDuplex)
            actionButton.isEnabled = false
            return
        }

        var note = "共 \(totalPages) 页，本次打印 \(parsed.pages.count) 页。"
        if !parsed.invalid.isEmpty {
            note += "已忽略无效页码：\(parsed.invalid.joined(separator: "、"))。"
        }
        statusField.stringValue = note

        if manualDuplex {
            batches = computeBatches(parsed.pages)
            buildCards()
        } else {
            batches = [parsed.pages]
        }

        cardsTitle.isHidden = !manualDuplex
        actionButton.isHidden = manualDuplex
        actionButton.isEnabled = true
        actionButton.title = "打印"
        renderCards()
        resizePanel(toContentHeight: manualDuplex ? requiredHeight(cardCount: cardViews.count) : 360)
    }

    private func applyLayoutForNoBatches(manualDuplex: Bool) {
        cardsTitle.isHidden = true
        actionButton.isHidden = manualDuplex
        renderCards()
        resizePanel(toContentHeight: 360)
    }

    private func requiredHeight(cardCount: Int) -> CGFloat {
        guard cardCount > 0 else { return 360 }
        let cardsHeight = CGFloat(cardCount) * Self.cardHeight + CGFloat(cardCount - 1) * Self.cardGap
        return 226 + cardsHeight + 150
    }

    private func buildCards() {
        for (i, pages) in batches.enumerated() {
            let card = BatchCardView(frame: .zero)
            card.titleLabel.stringValue = "第 \(i + 1) 批 · \(batchDescription(pages, index: i))"
            card.pagesLabel.stringValue = pages.map(String.init).joined(separator: "、")
            card.actionButton.title = i == 0 ? "开始打印" : "继续打印"
            card.onAction = { [weak self] in self?.printBatch(i) }
            cardViews.append(card)
            window?.contentView?.addSubview(card)
        }
    }

    /// 按当前进度刷新卡片颜色与按钮可见性。
    private func renderCards() {
        for (i, card) in cardViews.enumerated() {
            let printed = i < activeIndex
            let active = i == activeIndex && !finished
            card.actionButton.isHidden = !active
            if printed {
                card.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.16).cgColor
                card.layer?.borderColor = NSColor.systemGreen.withAlphaComponent(0.55).cgColor
                card.pagesLabel.textColor = .secondaryLabelColor
                card.noteLabel.textColor = .systemGreen
                let last = i == cardViews.count - 1
                card.noteLabel.stringValue = last
                    ? "已打印完成 · 全部批次结束"
                    : "已打印完成 · 请手工翻面并等待"
            } else if active {
                card.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
                card.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.6).cgColor
                card.pagesLabel.textColor = .secondaryLabelColor
                card.noteLabel.textColor = .secondaryLabelColor
                card.noteLabel.stringValue = i == 0
                    ? "点右侧「开始打印」提交这一批"
                    : "上一批完成后点右侧「继续打印」"
                card.actionButton.isEnabled = true
            } else {
                card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.4).cgColor
                card.layer?.borderColor = NSColor.separatorColor.cgColor
                card.pagesLabel.textColor = .tertiaryLabelColor
                card.noteLabel.textColor = .tertiaryLabelColor
                card.noteLabel.stringValue = "等待上一批完成"
            }
        }
    }

    // MARK: - 打印动作

    @objc private func printAll() {
        if finished { window?.close(); return }
        guard !isPrinting else { return }
        guard let parsed = selectedPages(), !parsed.pages.isEmpty else {
            alert("打印范围里没有有效页码。")
            return
        }
        isPrinting = true
        defer { isPrinting = false }
        if runQueue(parsed.pages, label: "全部页") {
            finished = true
            statusField.stringValue = "已按单面提交 \(parsed.pages.count) 页。"
            actionButton.title = "完成"
        }
    }

    private func printBatch(_ index: Int) {
        guard !isPrinting, !finished, index == activeIndex, index < batches.count else { return }
        isPrinting = true
        defer { isPrinting = false }

        let pages = batches[index]
        let label = "第 \(index + 1) 批"
        guard runQueue(pages, label: label) else { return }

        activeIndex = index + 1
        if activeIndex >= batches.count {
            finished = true
            statusField.stringValue = "全部批次已提交，双面打印流程结束。"
            actionButton.isHidden = false
            actionButton.title = "完成"
            actionButton.isEnabled = true
            renderCards()
            return
        }
        statusField.stringValue = index == 0
            ? "第 1 批已提交。请把纸张翻面放回纸盒，再点下一批的「继续打印」。"
            : "第 \(index + 1) 批已提交。请按提示准备纸张，再点下一批的「继续打印」。"
        renderCards()
    }

    @objc private func cancel() { window?.close() }

    /// 提交一队打印任务：生成只含目标页的临时 PDF，直接发往选定打印机。
    @discardableResult
    private func runQueue(_ pages: [Int], label: String) -> Bool {
        guard !pages.isEmpty else {
            alert("「\(label)」没有可打印的页，已跳过。")
            return false
        }
        if tempDir == nil {
            do {
                tempDir = try DocumentTools.makeTempDir("print")
            } catch {
                alert("无法创建临时目录：\(error.localizedDescription)")
                return false
            }
        }
        guard let tempDir else { return false }
        queueIndex += 1
        do {
            let subset = try DocumentTools.subsetPDF(
                sourceURL, pages: pages, in: tempDir, name: "queue-\(queueIndex).pdf"
            )
            guard let doc = PDFDocument(url: subset) else {
                alert("打印文件生成失败，已跳过这一队。")
                return false
            }
            let info = NSPrintInfo()
            if let name = printerPopup.titleOfSelectedItem,
               !name.hasPrefix("未检测到打印机"),
               let printer = NSPrinter(name: name) {
                info.printer = printer
            }
            info.printSettings["ColorMode"] = colorCheck.state == .on ? "Color" : "Gray"
            guard let op = doc.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: true) else {
                alert("无法创建打印任务。")
                return false
            }
            op.showsPrintPanel = false
            op.showsProgressPanel = true
            // run() 返回 false 说明这一队没真的发出去（打印机离线 / 被取消），
            // 不能继续提示用户翻纸，否则后面的页会打在空纸盒上。
            if !op.run() {
                alert("「\(label)」没有发送成功，请检查打印机后重试。")
                return false
            }
            if let used = printerPopup.titleOfSelectedItem, !used.hasPrefix("未检测到打印机") {
                UserDefaults.standard.set(used, forKey: Self.lastPrinterKey)
            }
            return true
        } catch {
            alert("打印失败：\(error.localizedDescription)")
            return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let tempDir {
            DocumentTools.removeTempDir(tempDir)
            self.tempDir = nil
        }
        onFinish?()
        onFinish = nil
    }

    private func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = "简单打印"
        a.informativeText = text
        a.addButton(withTitle: "好")
        a.runModal()
    }
}