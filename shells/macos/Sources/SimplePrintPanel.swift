// 简单打印：自建打印面板 + 手动双面分队列。
// 用户口径：偶数页 → 暂停翻纸 → 奇数页 → 总页数为奇数时再打第 1 页。

import AppKit
import PDFKit

final class SimplePrintPanel: NSWindowController, NSWindowDelegate {
    private enum Phase {
        case setup, waitEven, waitFirst, done
    }

    private let sourceURL: URL
    private let documentName: String
    private var phase: Phase = .setup
    private var selectedPages: [Int] = []
    private var evenPages: [Int] = []
    private var oddPages: [Int] = []
    private var tempDir: URL?
    private var queueIndex = 0

    private var printerPopup: NSPopUpButton!
    private var colorPopup: NSPopUpButton!
    private var rangeField: NSTextField!
    private var duplexButton: NSButton!
    private var statusField: NSTextField!
    private var actionButton: NSButton!

    var onFinish: (() -> Void)?

    init(pdfURL: URL, name: String) {
        self.sourceURL = pdfURL
        self.documentName = name
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "简单打印 · \(name)"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let hint = NSTextField(labelWithString: "手动双面默认开启：先打印偶数页，翻面后再打印奇数页。")
        hint.frame = NSRect(x: 18, y: 302, width: 464, height: 18)
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        content.addSubview(hint)

        content.addSubview(label("打印机", x: 20, y: 264))
        printerPopup = NSPopUpButton(frame: NSRect(x: 110, y: 258, width: 360, height: 26))
        let printers = NSPrinter.printerNames
        if printers.isEmpty {
            printerPopup.addItem(withTitle: "未检测到打印机（可稍后在系统设置中添加）")
            printerPopup.isEnabled = false
        } else {
            printerPopup.addItems(withTitles: printers)
        }
        content.addSubview(printerPopup)

        content.addSubview(label("颜色", x: 20, y: 224))
        colorPopup = NSPopUpButton(frame: NSRect(x: 110, y: 218, width: 160, height: 26))
        colorPopup.addItems(withTitles: ["彩色", "黑白"])
        content.addSubview(colorPopup)

        content.addSubview(label("打印范围", x: 20, y: 184))
        rangeField = NSTextField(string: "")
        rangeField.frame = NSRect(x: 110, y: 182, width: 360, height: 26)
        rangeField.placeholderString = "留空为全部页；例如 1-5,8"
        content.addSubview(rangeField)

        duplexButton = NSButton(
            checkboxWithTitle: "手动双面（默认开启）", target: self, action: #selector(duplexToggled)
        )
        duplexButton.frame = NSRect(x: 110, y: 146, width: 260, height: 24)
        duplexButton.state = .on
        content.addSubview(duplexButton)

        statusField = NSTextField(labelWithString: "共 \(DocumentTools.pageCount(sourceURL)) 页。")
        statusField.frame = NSRect(x: 20, y: 102, width: 460, height: 32)
        statusField.font = NSFont.systemFont(ofSize: 11.5)
        statusField.textColor = .secondaryLabelColor
        statusField.lineBreakMode = .byWordWrapping
        statusField.maximumNumberOfLines = 2
        content.addSubview(statusField)

        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        cancel.frame = NSRect(x: 292, y: 36, width: 80, height: 30)
        cancel.bezelStyle = .rounded
        content.addSubview(cancel)

        actionButton = NSButton(title: "打印偶数页", target: self, action: #selector(advance))
        actionButton.frame = NSRect(x: 380, y: 36, width: 100, height: 30)
        actionButton.bezelStyle = .rounded
        actionButton.keyEquivalent = "\r"
        content.addSubview(actionButton)
    }

    private func label(_ text: String, x: CGFloat, y: CGFloat) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.frame = NSRect(x: x, y: y, width: 84, height: 18)
        l.font = NSFont.systemFont(ofSize: 12)
        l.alignment = .right
        return l
    }

    @objc private func duplexToggled() {
        if phase == .setup {
            actionButton.title = duplexButton.state == .on ? "打印偶数页" : "打印"
        }
    }

    @objc private func cancel() { window?.close() }

    @objc private func advance() {
        switch phase {
        case .setup:
            guard prepare() else { return }
            if duplexButton.state == .off {
                runQueue(selectedPages, label: "全部页")
                finish(note: "已按单面提交全部页。")
                return
            }
            evenPages = selectedPages.filter { $0 % 2 == 0 }
            oddPages = selectedPages.filter { $0 % 2 == 1 }
            // 范围里只有奇数页时没有「第一队」，直接单面打完，不能假装已经翻过纸。
            if evenPages.isEmpty {
                runQueue(oddPages, label: "奇数页")
                finish(note: "所选页都是奇数页，已按单面提交。")
                return
            }
            guard runQueue(evenPages, label: "偶数页") else { return }
            phase = .waitEven
            statusField.stringValue = "偶数页已提交到打印队列。请把纸张翻面放回纸盒，然后点击「继续打印奇数页」。"
            actionButton.title = "继续打印奇数页"
        case .waitEven:
            if oddPages.isEmpty {
                finish(note: "所选页都是偶数页，不需要翻面，双面打印结束。")
                return
            }
            guard runQueue(oddPages, label: "奇数页") else { return }
            // 第三队：只有「范围内的奇数页比偶数页多一页」才多出一张纸的正面。
            // 全选页码时这条等价于方案 §6 的「总页数为奇数」。
            if oddPages.count > evenPages.count {
                phase = .waitFirst
                statusField.stringValue = "奇数页已提交。还多出一张纸的正面，请放入新纸并单独打印第 1 页。"
                actionButton.title = "打印第 1 页"
            } else {
                finish(note: "奇数页已提交，双面打印结束。")
            }
        case .waitFirst:
            runQueue([1], label: "第 1 页")
            finish(note: "已提交全部打印任务。")
        case .done:
            window?.close()
        }
    }

    private func prepare() -> Bool {
        let total = DocumentTools.pageCount(sourceURL)
        guard total > 0 else { alert("这个 PDF 没有可打印的页面。"); return false }
        let spec = rangeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if spec.isEmpty {
            selectedPages = Array(1...total)
        } else {
            let parsed = DocumentTools.parsePages(spec, maxPage: total)
            guard !parsed.pages.isEmpty else {
                alert("打印范围里没有有效页码。请用 1-5,8 这样的写法。")
                return false
            }
            selectedPages = parsed.pages
            if !parsed.invalid.isEmpty {
                statusField.stringValue = "以下页码超出范围或格式有误，已忽略：\(parsed.invalid.joined(separator: "、"))"
            }
        }
        do {
            tempDir = try DocumentTools.makeTempDir("print")
        } catch {
            alert("无法创建临时目录：\(error.localizedDescription)")
            return false
        }
        return true
    }

    /// 提交一队打印任务。每队生成只含目标页的临时 PDF，直接发往选定打印机。
    /// 返回是否成功入队，调用方据此决定状态文字。
    @discardableResult
    private func runQueue(_ pages: [Int], label: String) -> Bool {
        guard !pages.isEmpty else {
            alert("「\(label)」这一队没有可打印的页，已跳过。")
            return false
        }
        guard let tempDir else { return false }
        queueIndex += 1
        do {
            let subset = try DocumentTools.subsetPDF(
                sourceURL, pages: pages, in: tempDir, name: "queue-\(queueIndex)-\(label).pdf"
            )
            guard let doc = PDFDocument(url: subset) else {
                alert("打印文件生成失败，已跳过这一队。")
                return false
            }
            let info = NSPrintInfo()
            if let name = printerPopup.titleOfSelectedItem,
               name.hasPrefix("未检测到打印机") == false,
               let printer = NSPrinter(name: name) {
                info.printer = printer
            }
            info.printSettings["ColorMode"] = colorPopup.indexOfSelectedItem == 0 ? "Color" : "Gray"
            guard let op = doc.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: true) else {
                alert("无法创建打印任务。")
                return false
            }
            op.showsPrintPanel = false
            op.showsProgressPanel = true
            // run() 返回 false 说明这一队没真的发出去（通常是打印机离线 / 被取消），
            // 不能继续提示用户翻纸，否则后面的页会打在空纸盒上。
            if !op.run() {
                alert("「\(label)」这一队没有发送成功，请检查打印机后重试。")
                return false
            }
            return true
        } catch {
            alert("打印失败：\(error.localizedDescription)")
            return false
        }
    }

    private func finish(note: String) {
        phase = .done
        statusField.stringValue = note
        actionButton.title = "完成"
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
