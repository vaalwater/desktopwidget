// 消息附件处理：页码规则、PDF 拆分、试卷答案页识别、DOCX → 临时 PDF、ZIP 解压。
// 与桌面端 `desktop-assistant/shells/macos/Sources/DocumentTools.swift` 同口径，
// 差异只在实现手段：iOS 没有 textutil / unzip，改用 ZipArchive + CoreText 排版。

import Foundation
import UIKit
import PDFKit
import CoreText

enum DocumentTools {
    /// 菜单分类用的扩展名（小写，不带点）。
    static func ext(_ name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    /// 常规打印（系统打印面板）支持的文档类型。
    static func isDocument(_ ext: String) -> Bool {
        ["pdf", "doc", "docx", "rtf", "txt", "pages", "odt"].contains(ext)
    }

    static func isTextDocument(_ ext: String) -> Bool {
        ["txt", "rtf"].contains(ext)
    }

    // MARK: - 临时目录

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

    // MARK: - 页码规则

    /// 解析 `1,3,5` / `2-8` / `1,3-5,9`，页码 1 起算。
    /// 越界页码会被忽略并记入 `invalid`；空规则返回空页表。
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
                // 起点也可能整段越界（比如只有 1 页却写 2-4），不能直接构造区间。
                let upper = min(to, maxPage)
                if from <= upper {
                    for page in from...upper { selected.insert(page) }
                }
            } else if let page = Int(chunk), page >= 1 {
                if page > maxPage { invalid.append(chunk) } else { selected.insert(page) }
            } else {
                invalid.append(chunk)
            }
        }
        return (selected.sorted(), invalid)
    }

    /// 按规则拆分 PDF：每条规则生成一个文件。`names` 可指定各段文件名，扩展名可省略。
    static func splitPDF(
        at source: URL,
        rules: [String],
        names: [String]? = nil
    ) throws -> (files: [URL], invalid: [String], dir: URL) {
        guard let doc = PDFDocument(url: source) else {
            throw ToolError("打不开这个 PDF，可能已损坏或加密。")
        }
        guard doc.pageCount > 0 else {
            throw ToolError("这个 PDF 没有可抽取的页面。")
        }
        let dir = try makeTempDir("split")
        var files: [URL] = []
        var invalid: [String] = []
        var outputIndex = 0
        let base = source.deletingPathExtension().lastPathComponent.sanitizedFileName

        for rule in rules {
            let parsed = parsePages(rule, maxPage: doc.pageCount)
            invalid.append(contentsOf: parsed.invalid)
            guard !parsed.pages.isEmpty else { continue }
            let out = PDFDocument()
            for page in parsed.pages {
                guard let sourcePage = doc.page(at: page - 1) else { continue }
                out.insert(sourcePage, at: out.pageCount)
            }
            guard out.pageCount > 0 else { continue }
            outputIndex += 1
            var name = "\(base)-拆分\(outputIndex)"
            if let names = names, names.indices.contains(outputIndex - 1), !names[outputIndex - 1].isEmpty {
                name = names[outputIndex - 1]
            }
            let cleanName = name.sanitizedFileName
            let fileName = cleanName.lowercased().hasSuffix(".pdf") ? cleanName : cleanName + ".pdf"
            let dest = dir.appendingPathComponent(fileName)
            guard out.write(to: dest) else {
                removeTempDir(dir)
                throw ToolError("生成第 \(outputIndex) 段 PDF 失败。")
            }
            files.append(dest)
        }
        if files.isEmpty {
            removeTempDir(dir)
            throw ToolError("没有抽出任何页面，请检查规则（例如 1,3,5 或 2-8）。")
        }
        return (files, invalid, dir)
    }

    // MARK: - 试卷拆分（页内切一刀）

    /// 试卷拆分：第 `page` 页在距页顶 `cutFromTop` 处切一刀。
    /// 试卷 = 前面整页 + 这一页的上半；答案 = 这一页的下半 + 后面整页。
    /// 两个输出的页面保持原尺寸，被切走的那一半留白，版心位置不变。
    /// 切点相对这一页的位置：贴页顶（整页归答案）、贴页底（整页归试卷）、还是真的切一半。
    /// 界面上的说明和实际切分都走这一个判断，避免两边各算一套阈值互相打架。
    enum CutEdge { case top, bottom, middle }

    static func cutEdge(pageHeight: CGFloat, cutFromTop: CGFloat) -> CutEdge {
        guard pageHeight > 0 else { return cutFromTop <= 2 ? .top : .middle }
        let edge = max(2, pageHeight * 0.06)
        if cutFromTop <= edge { return .top }
        if cutFromTop >= pageHeight - edge { return .bottom }
        return .middle
    }

    static func splitExamPDF(
        at source: URL,
        page: Int,
        cutFromTop: CGFloat,
        names: [String]? = nil
    ) throws -> (files: [URL], dir: URL) {
        guard let doc = PDFDocument(url: source) else {
            throw ToolError("打不开这个 PDF，可能已损坏或加密。")
        }
        let index = page - 1
        guard index >= 0, index < doc.pageCount, let cutPage = doc.page(at: index) else {
            throw ToolError("切分页超出范围。")
        }
        let height = cutPage.bounds(for: .mediaBox).height
        let cut = min(max(cutFromTop, 0), height)
        let dir = try makeTempDir("exam")
        // 切分中间产物放隐藏子目录，别跟给用户看的成品混在一起。
        let sliceDir = dir.appendingPathComponent(".slices", isDirectory: true)
        try? FileManager.default.createDirectory(at: sliceDir, withIntermediateDirectories: true)
        do {
            let exam = PDFDocument()
            for i in 0..<index {
                if let p = doc.page(at: i) { exam.insert(p, at: exam.pageCount) }
            }
            // 切点贴着页顶/页底时不能切：slicePage 会拒掉宽度不足半点的切片，
            // 那样这一页就从试卷和答案里同时消失。贴着边就让整页归到对应的那一边。
            //
            // 方向别搞反：红线在页顶 0% 表示「这一页整页都在线下面」→ 归答案；
            // 红线在页底 100% 表示「这一页整页都在线上面」→ 归试卷。
            // 贴边的判定不能只给 2pt：答案标题通常离页顶几十点，红线落在
            // “第 9 页 5%”这种位置时，切出来的上半截是一张几乎空白的页，很碍事。
            // 页高 6%（A4 约 50pt）以内都当作「这一页只有边距，没有正文」，
            // 整页让给另一边；这个阈值两方向都安全，因为它的前提就是线上/线下没内容。
            let edgeKind = cutEdge(pageHeight: height, cutFromTop: cut)
            let atTop = edgeKind == .top
            let atBottom = edgeKind == .bottom
            let answers = PDFDocument()
            if atTop {
                // 红线在页顶：线上没有内容，这一页整页是答案的第一页。
                answers.insert(cutPage, at: answers.pageCount)
            } else if atBottom {
                // 红线在页底：整页都在线上，是试卷的最后一页，答案从下一页开始。
                exam.insert(cutPage, at: exam.pageCount)
            } else {
                if let top = try slicePage(cutPage, keepTop: true, cutFromTop: cut, in: sliceDir) {
                    exam.insert(top, at: exam.pageCount)
                }
                if let bottom = try slicePage(cutPage, keepTop: false, cutFromTop: cut, in: sliceDir) {
                    answers.insert(bottom, at: answers.pageCount)
                }
            }
            for i in (index + 1)..<doc.pageCount {
                if let p = doc.page(at: i) { answers.insert(p, at: answers.pageCount) }
            }
            guard exam.pageCount > 0 || answers.pageCount > 0 else {
                throw ToolError("切分点上下都没有内容。")
            }
            // 页数守恒：贴边时整页只归一边，总数等于原页数；中间切时，
            // 被切的那一页会拆成上下两页分别归入试卷和答案，所以总数是原页数 + 1。
            // 少页说明有内容掉地上了，多出来的页数也不对，两种情况都要报错。
            let total = exam.pageCount + answers.pageCount
            let expected = (atTop || atBottom) ? doc.pageCount : doc.pageCount + 1
            guard total == expected else {
                throw ToolError("切分结果页数不对（\(total)，应为 \(expected)），换个位置再试。")
            }

            let base = source.deletingPathExtension().lastPathComponent.sanitizedFileName
            let outNames = names ?? ["\(base)-试卷", "\(base)-答案"]
            var files: [URL] = []
            for (i, out) in [exam, answers].enumerated() where out.pageCount > 0 {
                let raw = i < outNames.count ? outNames[i] : "\(base)-\(i + 1)"
                let clean = raw.sanitizedFileName
                let fileName = clean.lowercased().hasSuffix(".pdf") ? clean : clean + ".pdf"
                let dest = dir.appendingPathComponent(fileName)
                guard out.write(to: dest) else { throw ToolError("写入「\(raw)」失败。") }
                files.append(dest)
            }
            return (files, dir)
        } catch {
            removeTempDir(dir)
            throw error
        }
    }

    /// 把一页裁成上下两半中的一半，输出页仍是原尺寸。
    /// 用 3 倍位图，切掉的那半是真没了（矢量裁剪会留下可搜索的隐藏文字）；
    /// 代价是这一页的文字不可选中，其余页仍是原样矢量。
    private static func slicePage(
        _ page: PDFPage, keepTop: Bool, cutFromTop: CGFloat, in dir: URL
    ) throws -> PDFPage? {
        let size = page.bounds(for: .mediaBox).size
        guard size.height > 0, size.width > 0 else { return nil }
        let keep = min(max(cutFromTop, 0), size.height)
        guard keep > 0.5, keep < size.height - 0.5 else { return nil }

        let url = dir.appendingPathComponent("slice-\(UUID().uuidString).pdf")
        var mediaBox = CGRect(origin: .zero, size: size)
        guard let ctx = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
            throw ToolError("生成切分页失败。")
        }
        ctx.beginPage(mediaBox: &mediaBox)
        let clip = keepTop
            ? CGRect(x: 0, y: size.height - keep, width: size.width, height: keep)
            : CGRect(x: 0, y: 0, width: size.width, height: size.height - keep)
        // 这里必须走位图，不能直接 page.draw 再裁剪：
        // 矢量重画会把整页文字都写进内容流，被裁掉的那半虽然看不见，
        // 但「选中 / 搜索」还能捞出来——试卷里藏着答案就白拆了。
        guard let image = rasterSlice(page, keepTop: keepTop, cutFromTop: keep) else {
            ctx.endPage()
            ctx.closePDF()
            throw ToolError("这一页切分失败，试试换成 PDF 再拆。")
        }
        ctx.draw(image, in: clip)
        ctx.endPage()
        ctx.closePDF()
        guard let out = PDFDocument(url: url)?.page(at: 0) else {
            throw ToolError("生成切分页失败。")
        }
        return out
    }

    /// 整页渲染成 3 倍图（约 216dpi）再裁上半 / 下半。
    private static func rasterSlice(
        _ page: PDFPage, keepTop: Bool, cutFromTop: CGFloat
    ) -> CGImage? {
        let size = page.bounds(for: .mediaBox).size
        guard size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            page.draw(with: .mediaBox, to: ctx.cgContext)
        }
        guard let cg = image.cgImage else { return nil }
        let pxCut = min(CGFloat(cg.height), max(0, cutFromTop / size.height * CGFloat(cg.height)))
        let crop = keepTop
            ? CGRect(x: 0, y: 0, width: CGFloat(cg.width), height: pxCut)
            : CGRect(x: 0, y: pxCut, width: CGFloat(cg.width), height: CGFloat(cg.height) - pxCut)
        guard crop.height >= 1 else { return nil }
        return cg.cropping(to: crop)
    }

    /// 生成只含指定页的临时 PDF，供打印队列使用。
    static func subsetPDF(_ source: URL, pages: [Int], in dir: URL, name: String) throws -> URL {
        guard let doc = PDFDocument(url: source) else {
            throw ToolError("打不开这个 PDF，可能已损坏或加密。")
        }
        let out = PDFDocument()
        for page in pages {
            guard let sourcePage = doc.page(at: page - 1) else { continue }
            out.insert(sourcePage, at: out.pageCount)
        }
        guard out.pageCount > 0 else { throw ToolError("打印范围内没有有效页面。") }
        let dest = dir.appendingPathComponent(name)
        guard out.write(to: dest) else { throw ToolError("生成打印文件失败。") }
        return dest
    }

    static func pageCount(_ url: URL) -> Int {
        PDFDocument(url: url)?.pageCount ?? 0
    }

    /// 答案区识别结果：页码 1 起算，`marker` 是命中的标记文字。
    /// `cutFromTop` 是答案标题上沿距页顶的点数，试卷/答案就在这条线上下分开。
    struct AnswerDetection: Equatable {
        let page: Int
        let marker: String
        let cutFromTop: CGFloat
        let pageHeight: CGFloat
    }

    /// 从 PDF 的可搜索文字里找答案区起始页。
    /// 只认独立成行或很短的标记，避免把正文里的“把答案写在答题卡上”当成答案页。
    /// 扫描件没有文字时返回 nil，由界面提示手动填写。
    static func detectAnswerStartPage(in source: URL) -> AnswerDetection? {
        guard let doc = PDFDocument(url: source), doc.pageCount > 1 else { return nil }
        let markers: [(String, Int)] = [
            ("参考答案与解析", 6),
            ("参考答案及解析", 6),
            ("答案与解析", 6),
            ("试题答案", 6),
            ("参考答案", 6),
            ("答案详解", 6),
            ("答案解析", 5),
            ("答案", 4),
            ("answer key", 5),
            ("answers", 4),
        ]
        let instructionHints = ["写在", "填在", "涂在", "答题卡", "选出", "填写答案"]
        var bestPage = 0
        var bestMarker = ""
        var bestScore = 0

        // 第 1 页通常是题干或封面，不把它当答案页。
        for page in 2...doc.pageCount {
            let text = doc.page(at: page - 1)?.string ?? ""
            for rawLine in text.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: " ", with: "")
                    .replacingOccurrences(of: "\t", with: "")
                guard !line.isEmpty else { continue }
                let lower = line.lowercased()
                let isInstruction = instructionHints.contains { lower.contains($0) }
                var score = 0
                var marker = ""
                for (token, weight) in markers {
                    let needle = token.replacingOccurrences(of: " ", with: "").lowercased()
                    guard lower.contains(needle) else { continue }
                    // 标记独占一行或只带少量序号时给满分；出现在长句里降权。
                    let compactLength = Array(line).count
                    let markerLength = Array(needle).count
                    let candidate = compactLength <= markerLength + 8 ? weight : max(0, weight - 3)
                    if candidate > score {
                        score = candidate
                        marker = token
                    }
                }
                if isInstruction { score = max(0, score - 5) }
                if score >= 4, score > bestScore {
                    bestPage = page
                    bestMarker = marker
                    bestScore = score
                }
            }
        }
        guard bestPage > 0 else { return nil }
        // 把命中那一页里标题那一行的矩形翻出来，切点就定在它上沿。
        // 拿不到几何（少见，比如只有图片占位）就退化成整页，交给用户手动定位。
        let page = doc.page(at: bestPage - 1)
        let height = page?.bounds(for: .mediaBox).height ?? 0
        var cut: CGFloat = 0
        if let page, let raw = page.string {
            let text = raw as NSString
            let range = text.range(of: bestMarker, options: [.caseInsensitive])
            if range.location != NSNotFound, let selection = page.selection(for: range) {
                let rect = selection.bounds(for: page)
                if rect.height > 0, rect.height < height / 2 {
                    cut = max(0, height - rect.maxY - 2)
                }
            }
        }
        return AnswerDetection(
            page: bestPage, marker: bestMarker, cutFromTop: cut, pageHeight: height
        )
    }

    // MARK: - 文档 → PDF

    /// 常规打印 / 简单打印共用：PDF 用原件，其它文档转临时 PDF。
    /// 返回的 `dir` 非空时表示是临时产物，调用方结束打印后要删除。
    static func pdfForPrinting(at source: URL) throws -> (url: URL, dir: URL?) {
        let e = ext(source.lastPathComponent)
        if e == "pdf" { return (source, nil) }
        let dir = try makeTempDir("convert")
        do {
            let dest = dir.appendingPathComponent(
                source.deletingPathExtension().lastPathComponent.sanitizedFileName + ".pdf"
            )
            let attributed = try attributedText(at: source, ext: e)
            try renderPDF(attributed, to: dest)
            return (dest, dir)
        } catch {
            removeTempDir(dir)
            throw error
        }
    }

    static func attributedText(at source: URL, ext: String) throws -> NSAttributedString {
        let font = UIFont.systemFont(ofSize: 12)
        let base: NSAttributedString
        switch ext {
        case "docx":
            base = NSAttributedString(
                string: try DocxReader.plainText(at: source),
                attributes: [.font: font]
            )
        case "doc":
            // 旧版 .doc 是二进制格式，这里只能退到纯文本抽取，排版会丢。
            base = NSAttributedString(
                string: try DocxReader.lenientPlainText(at: source),
                attributes: [.font: font]
            )
        case "rtf":
            guard let parsed = try? NSAttributedString(
                url: source, options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
            ) else {
                throw ToolError("打不开这个 RTF 文档。")
            }
            base = parsed
        case "txt":
            let raw = (try? String(contentsOf: source, encoding: .utf8))
                ?? (try? String(contentsOf: source, encoding: .unicode))
            guard let raw else { throw ToolError("这个文本文件不是 UTF-8 编码，无法打印。") }
            base = NSAttributedString(string: raw, attributes: [.font: font])
        case "html", "htm":
            guard let parsed = try? NSAttributedString(
                url: source, options: [.documentType: NSAttributedString.DocumentType.html],
                documentAttributes: nil
            ) else {
                throw ToolError("打不开这个网页文档。")
            }
            base = parsed
        default:
            throw ToolError("这个格式（\(ext.isEmpty ? "未知" : ext)）暂不支持转换打印，可以先「另存为」再用其它 App 打开。")
        }

        let result = NSMutableAttributedString(attributedString: base)
        if result.length == 0 { result.append(NSAttributedString(string: " ")) }
        // CoreText 需要有显式字体，否则整页空白。
        if result.length > 0, result.attribute(.font, at: 0, effectiveRange: nil) == nil {
            result.addAttribute(
                .font, value: font, range: NSRange(location: 0, length: result.length)
            )
        }
        return result
    }

    /// 用 CoreText 把富文本排成 A4 多页 PDF。
    static func renderPDF(_ attributed: NSAttributedString, to dest: URL) throws {
        let pageSize = CGSize(width: 595.2, height: 841.8)
        let format = UIGraphicsPDFRendererFormat()
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: pageSize), format: format)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        var location = 0
        do {
            try renderer.writePDF(to: dest) { context in
                var wrotePage = false
                while location < attributed.length {
                    context.beginPage()
                    wrotePage = true
                    let cg = context.cgContext
                    // PDF 坐标系原点在左下，CoreText 排版需要翻一下。
                    cg.textMatrix = .identity
                    cg.translateBy(x: 0, y: pageSize.height)
                    cg.scaleBy(x: 1, y: -1)
                    let inset = CGRect(origin: .zero, size: pageSize).insetBy(dx: 48, dy: 48)
                    let path = CGPath(rect: inset, transform: nil)
                    let frame = CTFramesetterCreateFrame(
                        framesetter, CFRange(location: location, length: 0), path, nil
                    )
                    CTFrameDraw(frame, cg)
                    let visible = CTFrameGetVisibleStringRange(frame)
                    if visible.length <= 0 { break }
                    location += visible.length
                }
                if !wrotePage { context.beginPage() }
            }
        } catch {
            throw ToolError("生成临时 PDF 失败：\(error.localizedDescription)")
        }
    }

    // MARK: - ZIP

    /// 解压到临时目录，先校验条目路径，再落盘。
    static func unzipToTemp(at source: URL) throws -> (dir: URL, files: [URL]) {
        let archive: ZipArchive
        do {
            archive = try ZipArchive(url: source)
        } catch {
            throw ToolError((error as? LocalizedError)?.errorDescription ?? "打不开这个压缩包。")
        }
        let dir = try makeTempDir("unzip")
        do {
            let files = try archive.extractAll(to: dir)
            guard !files.isEmpty else {
                removeTempDir(dir)
                throw ToolError("压缩包里没有可查看的文件。")
            }
            return (dir, files)
        } catch {
            removeTempDir(dir)
            throw ToolError((error as? LocalizedError)?.errorDescription ?? "解压失败。")
        }
    }

    struct ToolError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

private extension String {
    /// 生成文件名时去掉可能破坏路径的字符。
    var sanitizedFileName: String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let cleaned = components(separatedBy: invalid).joined(separator: "_")
        return cleaned.isEmpty ? "文档" : cleaned
    }
}

/// DOCX 正文抽取：docx 本质是 zip，正文在 word/document.xml。
/// 只取文本与段落，样式一律走默认字体——够打印，不追求还原排版。
enum DocxReader {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func plainText(at url: URL) throws -> String {
        let archive: ZipArchive
        do {
            archive = try ZipArchive(url: url)
        } catch {
            throw DocumentTools.ToolError(
                (error as? LocalizedError)?.errorDescription ?? "打不开这个 Word 文档。"
            )
        }
        let entries: [ZipArchive.Entry]
        do {
            entries = try archive.entries()
        } catch {
            throw DocumentTools.ToolError(
                (error as? LocalizedError)?.errorDescription ?? "打不开这个 Word 文档。"
            )
        }
        guard let body = entries.first(where: { $0.name == "word/document.xml" }) else {
            throw DocumentTools.ToolError("这个文件里没有 Word 正文，可能不是有效的 docx。")
        }
        let data: Data
        do {
            data = try archive.extract(body)
        } catch {
            throw DocumentTools.ToolError("docx 正文读取失败。")
        }
        let collector = WordXMLTextCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        guard parser.parse() else {
            throw DocumentTools.ToolError("docx 正文解析失败。")
        }
        let text = collector.paragraphs
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
        return text.isEmpty ? "（这个文档没有可提取的文字，可能全是图片。）" : text
    }

    /// .doc 等二进制格式没有可靠解析器，只能把可读片段捞出来，避免直接失败。
    static func lenientPlainText(at url: URL) throws -> String {
        guard let data = try? Data(contentsOf: url) else {
            throw DocumentTools.ToolError("读不到这个文档。")
        }
        let text = String(decoding: data, as: UTF8.self)
            .unicodeScalars
            .filter { $0.properties.isAlphabetic || $0 == " " || $0 == "\n" || (0x4E00...0x9FFF).contains($0.value) }
        let joined = String(String.UnicodeScalarView(text))
        return joined.isEmpty ? "（无法提取这个文档的文字。）" : joined
    }
}

private final class WordXMLTextCollector: NSObject, XMLParserDelegate {
    private(set) var paragraphs: [String] = []
    private var current = ""
    private var inText = false

    func parser(
        _ parser: XMLParser, didStartElement elementName: String,
        namespaceURI: String?, qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        switch localName(elementName) {
        case "t": inText = true
        case "tab": current += "\t"
        case "br", "cr": current += "\n"
        default: break
        }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String,
        namespaceURI: String?, qualifiedName qName: String?
    ) {
        switch localName(elementName) {
        case "t": inText = false
        case "p":
            paragraphs.append(current)
            current = ""
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { current += string }
    }

    private func localName(_ name: String) -> String {
        guard let colon = name.lastIndex(of: ":") else { return name }
        return String(name[name.index(after: colon)...])
    }
}