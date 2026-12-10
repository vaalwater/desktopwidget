// 消息附件处理：页码规则、PDF 拆分、DOCX → 临时 PDF、ZIP 解压。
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

    /// 按规则拆分 PDF：每条规则生成一个文件。
    static func splitPDF(at source: URL, rules: [String]) throws -> (files: [URL], invalid: [String], dir: URL) {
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
            let dest = dir.appendingPathComponent("\(base)-拆分\(outputIndex).pdf")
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