// 消息操作的文档工具：页码规则、PDF 拆分、DOCX 转 PDF、ZIP 解压。
// 所有产物都放在独立临时目录，由调用方在窗口关闭 / 打印结束后清理。

import AppKit
import PDFKit
import CoreText

/// 消息气泡包装：只额外处理右键（含 Ctrl+左键），其它交互保持原样。
///
/// 单击不在这里做手势：气泡上有收藏星、重新发送这类 NSButton，
/// 挂在气泡上的点击手势会把按钮的点击一起吃掉（按钮不响应、反而把文件打开了）。
/// 单击统一交给文档视图上那个带 NSButton 排除的识别器。
final class MessageBubbleView: NSView {
    var onContextMenu: ((NSView) -> Void)?
    /// 单击气泡（按钮以外的地方）：文件消息打开文件，文本消息按需响应。
    var onTap: (() -> Void)?
    /// 单击右上角的收藏星。
    var onFavorite: (() -> Void)?
    /// 收藏星所占的矩形（气泡内坐标）。星是画的标签，不是按钮：
    /// 子按钮在这层滚动视图里拿不到完整的按下/抬起，点了会毫无反应。
    var starRect: NSRect = .zero

    /// 气泡底色 / 边线。存成动态色，跟随明暗外观重新解析：
    /// 直接把 NSColor 的 CGColor 塞给 layer 会固定在创建时的那一档，
    /// 切到深色模式后就是「白底白字」。
    var fillColor: NSColor = .controlBackgroundColor {
        didSet { needsDisplay = true }
    }
    var strokeColor: NSColor = .separatorColor {
        didSet { needsDisplay = true }
    }

    override var wantsUpdateLayer: Bool { true }

    /// 气泡里只有按钮需要自己接事件；标签、图标这些不参与命中，
    /// 点击一律落到气泡本身，这样「点哪儿都能打开」和「按钮优先」能同时成立。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var view: NSView? = hit
        while let current = view {
            if current is NSButton { return current }
            if current === self { return self }
            view = current.superview
        }
        return hit
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // 按下和抬起都在气泡内才算一次单击，拖拽滚页不触发。
        guard bounds.contains(point) else { return }
        if starRect.contains(point) {
            onFavorite?()
        } else {
            onTap?()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        guard let layer else { return }
        layer.backgroundColor = resolved(fillColor).cgColor
        if layer.borderWidth > 0 {
            layer.borderColor = resolved(strokeColor).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// 把动态色解析成当前外观下的具体颜色（performAsCurrentDrawingAppearance 返回 Void，得在外面接）。
    private func resolved(_ color: NSColor) -> NSColor {
        var out = color
        effectiveAppearance.performAsCurrentDrawingAppearance {
            out = color.usingColorSpace(.sRGB) ?? color
        }
        return out
    }

    override func rightMouseDown(with event: NSEvent) {
        onContextMenu?(self)
    }

    /// 触控板 / 鼠标的 Ctrl+左键在部分路径下是普通 mouseDown，
    /// 必须自己吞掉，否则菜单不弹还会把事件传给父视图。
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onContextMenu?(self)
            return
        }
        super.mouseDown(with: event)
    }
}

/// 行菜单按「右键位置」自己算行号的表格。
/// 走 `NSMenu.delegate + clickedRow` 这条路时，右键经常拿不到 clickedRow（会停在 -1），
/// 菜单就变成空的、什么都不弹；这里直接从事件坐标取行，保证弹出来一定带操作项。
final class RowMenuTableView: NSTableView {
    var rowMenuProvider: ((Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        guard row >= 0, row < numberOfRows else { return nil }
        if selectedRow != row {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        return rowMenuProvider?(row)
    }
}

enum DocumentTools {    /// 消息菜单分类用的扩展名（小写，不带点）。
    static func ext(_ name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    static func isDocument(_ ext: String) -> Bool {
        ["pdf", "doc", "docx", "rtf", "txt", "pages", "odt"].contains(ext)
    }

    static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("docklet-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func removeTempDir(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 解析 `1,3,5` / `2-8` / `1,3-5,9` 这类页码规则，页码 1 起算。
    /// 越界页码会被忽略并记入 `invalid`，空规则返回空页表。
    static func parsePages(_ spec: String, maxPage: Int) -> (pages: [Int], invalid: [String]) {
        var selected = Set<Int>()
        var invalid: [String] = []
        let chunks = spec.split(separator: ",").map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for chunk in chunks where !chunk.isEmpty {
            if chunk.contains("-") {
                let parts = chunk.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2,
                      let from = Int(parts[0]), let to = Int(parts[1]),
                      from >= 1, to >= from else {
                    invalid.append(chunk)
                    continue
                }
                if to > maxPage { invalid.append(chunk) }
                for p in from...min(to, maxPage) { selected.insert(p) }
            } else if let page = Int(chunk), page >= 1 {
                if page > maxPage { invalid.append(chunk) } else { selected.insert(page) }
            } else {
                invalid.append(chunk)
            }
        }
        return (selected.sorted(), invalid)
    }

    /// 按规则拆分 PDF。每条规则生成一个新文件，返回生成文件的 URL 与非法规则提示。
    static func splitPDF(at source: URL, rules: [String]) throws -> (files: [URL], invalid: [String]) {
        guard let doc = PDFDocument(url: source) else {
            throw ToolError("打不开这个 PDF，可能已损坏或加密。")
        }
        guard doc.pageCount > 0 else {
            throw ToolError("这个 PDF 没有可抽取的页面。")
        }
        let dir = try makeTempDir("split")
        var files: [URL] = []
        var invalid: [String] = []
        let base = (source.deletingPathExtension().lastPathComponent as NSString).sanitizedFileName

        for (idx, rule) in rules.enumerated() {
            // idx 是「第几条规则」，但无效规则不生成文件，
            // 直接用 idx 命名会让产物从「拆分2」起跳，按实际产出数量编号。
            let parsed = parsePages(rule, maxPage: doc.pageCount)
            invalid.append(contentsOf: parsed.invalid)
            guard !parsed.pages.isEmpty else { continue }
            let out = PDFDocument()
            for page in parsed.pages {
                guard let src = doc.page(at: page - 1) else { continue }
                out.insert(src, at: out.pageCount)
            }
            let name = "\(base)-拆分\(files.count + 1).pdf"
            let dest = dir.appendingPathComponent(name)
            guard out.write(to: dest) else {
                removeTempDir(dir)
                throw ToolError("生成第 \(idx + 1) 条规则的 PDF 失败。")
            }
            files.append(dest)
        }
        if files.isEmpty {
            removeTempDir(dir)
            throw ToolError("没有抽出任何页面，请检查规则（例如 1,3,5 或 2-8）。")
        }
        return (files, invalid)
    }

    /// 生成只含指定页的临时 PDF；用于打印队列。
    static func subsetPDF(_ source: URL, pages: [Int], in tempDir: URL, name: String) throws -> URL {
        guard let doc = PDFDocument(url: source) else {
            throw ToolError("打不开这个 PDF，可能已损坏或加密。")
        }
        let out = PDFDocument()
        for page in pages {
            guard let src = doc.page(at: page - 1) else { continue }
            out.insert(src, at: out.pageCount)
        }
        guard out.pageCount > 0 else { throw ToolError("打印范围内没有有效页面。") }
        let dest = tempDir.appendingPathComponent(name)
        guard out.write(to: dest) else { throw ToolError("生成打印文件失败。") }
        return dest
    }

    static func pageCount(_ url: URL) -> Int {
        PDFDocument(url: url)?.pageCount ?? 0
    }

    /// DOCX（及其它 textutil 能读的文本文档）转临时 PDF。
    static func convertToPDF(at source: URL) throws -> URL {
        let task = Process()
        task.launchPath = "/usr/bin/textutil"
        task.arguments = ["-convert", "html", "-stdout", source.path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
        } catch {
            throw ToolError("无法启动文档转换：\(error.localizedDescription)")
        }
        let html = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, !html.isEmpty else {
            throw ToolError("文档转换失败，这个文件可能不是有效的 Word 文档。")
        }

        let dir = try makeTempDir("convert")
        let dest = dir.appendingPathComponent(
            (source.deletingPathExtension().lastPathComponent as NSString).sanitizedFileName + ".pdf"
        )
        do {
            try renderHTMLToPDF(html, at: dest)
        } catch {
            removeTempDir(dir)
            throw error
        }
        return dest
    }

    /// 用 CoreText 把 HTML 排版成多页 PDF，供「简单打印」使用。
    private static func renderHTMLToPDF(_ html: Data, at dest: URL) throws {
        guard let attributed = NSAttributedString(html: html, documentAttributes: nil) else {
            throw ToolError("文档内容解析失败。")
        }
        let text = NSMutableAttributedString(attributedString: attributed)
        if text.length == 0 {
            text.append(NSAttributedString(string: " "))
        }
        // textutil 输出的 HTML 不保证每段都带字体，CoreText 需要显式给出。
        if text.attribute(.font, at: 0, effectiveRange: nil) == nil {
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: 12), range: NSRange(location: 0, length: text.length))
        }

        let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        guard let context = CGContext(dest as CFURL, mediaBox: nil, nil) else {
            throw ToolError("无法创建临时 PDF。")
        }
        let media = CGRect(x: 0, y: 0, width: 595.2, height: 841.8) // A4
        var location = 0
        var madePage = false
        while location < text.length {
            var pageBox = media
            context.beginPage(mediaBox: &pageBox)
            let inset = media.insetBy(dx: 48, dy: 48)
            let path = CGPath(rect: inset, transform: nil)
            let frame = CTFramesetterCreateFrame(
                framesetter, CFRange(location: location, length: 0), path, nil
            )
            CTFrameDraw(frame, context)
            let visible = CTFrameGetVisibleStringRange(frame)
            context.endPage()
            madePage = true
            if visible.length <= 0 { break }
            location += visible.length
        }
        if !madePage {
            var pageBox = media
            context.beginPage(mediaBox: &pageBox)
            context.endPage()
        }
        context.closePDF()
    }

    /// ZIP 解压到临时目录；先列条目做路径校验，再调用系统 unzip。
    static func unzipToTemp(at source: URL) throws -> (dir: URL, entries: [URL]) {
        let listing = Process()
        listing.launchPath = "/usr/bin/unzip"
        listing.arguments = ["-Z1", source.path]
        let pipe = Pipe()
        listing.standardOutput = pipe
        listing.standardError = Pipe()
        do { try listing.run() } catch { throw ToolError("无法启动解压：\(error.localizedDescription)") }
        let raw = pipe.fileHandleForReading.readDataToEndOfFile()
        listing.waitUntilExit()
        guard listing.terminationStatus == 0 else { throw ToolError("打不开这个压缩包，可能已损坏。") }
        let names = String(data: raw, encoding: .utf8)?
            .split(whereSeparator: \.isNewline).map(String.init) ?? []
        for name in names {
            if name.hasPrefix("/") || name.split(separator: "/").contains("..") {
                throw ToolError("压缩包里有不安全的路径，已取消解压。")
            }
        }

        let dir = try makeTempDir("unzip")
        let task = Process()
        task.launchPath = "/usr/bin/unzip"
        task.arguments = ["-o", "-q", source.path, "-d", dir.path]
        task.standardOutput = nil
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            removeTempDir(dir)
            throw ToolError("无法启动解压：\(error.localizedDescription)")
        }
        guard task.terminationStatus == 0 else {
            removeTempDir(dir)
            throw ToolError("解压失败，压缩包可能已损坏。")
        }
        // unzip 会照着归档里的符号链接建链，之后落在链后的条目可以写到沙盒外。
        // 这里做两件事：发现符号链接直接整包放弃；再确认每个文件的真实路径还在临时目录里。
        var entries: [URL] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        let root = dir.standardizedFileURL.path
        if let enumerator = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
                if values.isSymbolicLink == true {
                    removeTempDir(dir)
                    throw ToolError("压缩包里有符号链接（\(url.lastPathComponent)），已取消解压。")
                }
                guard values.isRegularFile == true else { continue }
                let real = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard real == root || real.hasPrefix(root + "/") else {
                    removeTempDir(dir)
                    throw ToolError("解压后有文件指到临时目录外（\(url.lastPathComponent)），已取消。")
                }
                entries.append(url)
            }
        }
        guard !entries.isEmpty else {
            removeTempDir(dir)
            throw ToolError("压缩包里没有可查看的文件。")
        }
        return (dir, entries.sorted { $0.path < $1.path })
    }

    /// 常规打印入口：PDF 直接用原件，其它文档先转临时 PDF。
    static func printablePDF(for source: URL, ext: String) throws -> (url: URL, temporary: Bool) {
        if ext == "pdf" { return (source, false) }
        return (try convertToPDF(at: source), true)
    }

    struct ToolError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

private extension NSString {
    /// 生成文件名时去掉可能破坏路径的字符。
    var sanitizedFileName: String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return (self as String).components(separatedBy: invalid).joined(separator: "_")
    }
}
