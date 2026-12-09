// 文件工具面板：PDF 拆分、文档转 PDF、ZIP 解压，以及生成结果的逐项操作。
// 底层能力在 FileActions/DocumentTools.swift，本文件只负责入口与结果展示。

import SwiftUI

enum FileToolsIntent {
    case general
    case split
    case unzip
}

struct FileToolsRequest: Identifiable {
    let url: URL
    var intent: FileToolsIntent = .general

    var id: String {
        let suffix: String
        switch intent {
        case .general: suffix = "general"
        case .split: suffix = "split"
        case .unzip: suffix = "unzip"
        }
        return "\(url.absoluteString)-\(suffix)"
    }
}

struct FileToolsSheet: View {
    let url: URL
    var intent: FileToolsIntent

    init(url: URL, intent: FileToolsIntent = .general) {
        self.url = url
        self.intent = intent
    }

    @EnvironmentObject private var store: TransferStore
    @Environment(\.dismiss) private var dismiss

    @State private var pageSpec = ""
    @State private var outputs: [URL] = []
    @State private var tempDir: URL?
    @State private var message: String?
    @State private var preview: URL?
    @State private var action: FileActionSheet?
    @State private var errorMessage: String?
    @State private var working = false
    @State private var didAutoRun = false

    private var ext: String { DocumentTools.ext(url.lastPathComponent) }

    /// 有可用动作的文件才显示入口：ZIP、PDF、可转换的文档。
    static func supports(_ url: URL) -> Bool {
        let fileExt = DocumentTools.ext(url.lastPathComponent)
        return fileExt == "zip" || DocumentTools.isDocument(fileExt)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("文件") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(url.lastPathComponent)
                            .font(.subheadline.weight(.medium))
                        Text(sizeLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        action = .share(DocumentDelivery.share(items: [url]))
                    } label: {
                        Label("分享给微信", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        action = .export(url)
                    } label: {
                        Label("另存为…", systemImage: "folder.badge.plus")
                    }
                }

                if ext == "pdf" {
                    Section {
                        TextField("例如 1,3,5 或 2-8，多段用分号隔开", text: $pageSpec)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("按规则拆分") { split() }
                            .disabled(working || pageSpec.trimmingCharacters(in: .whitespaces).isEmpty)
                    } header: {
                        Text("拆分 PDF")
                    } footer: {
                        Text("每条规则生成一个 PDF，结果放在临时目录，关闭面板后自动清理。")
                    }
                }

                if DocumentTools.isDocument(ext) {
                    Section {
                        Button("生成可打印的 PDF") { convertToPDF() }
                            .disabled(working)
                    } header: {
                        Text("转成 PDF")
                    } footer: {
                        Text("PDF 原件直接可用；docx / doc / rtf / txt 会抽取文字重新排版成 A4。")
                    }
                }

                if ext == "zip" {
                    Section {
                        Button("解压到临时目录") { unzip() }
                            .disabled(working)
                    } header: {
                        Text("解压")
                    } footer: {
                        Text("只支持 stored / deflate 两种压缩方式，遇到路径穿越或符号链接会整体放弃。")
                    }
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if !outputs.isEmpty {
                    Section {
                        ForEach(outputs, id: \.absoluteString) { file in
                            resultRow(file)
                        }
                    } header: {
                        Text("生成的文件（\(outputs.count) 个）")
                    } footer: {
                        Text("点文件名直接预览；右侧菜单可以另存为、分享、打印或转发。")
                    }
                }
            }
            .navigationTitle("文件工具")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .overlay {
                if working { ProgressView().controlSize(.large) }
            }
            .sheet(item: $preview) { file in
                QuickLookView(url: file)
                    .ignoresSafeArea()
            }
            .fileActionSheets($action)
            .alert("文件工具", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .task { autoRunIfNeeded() }
            .onDisappear {
                DocumentTools.removeTempDir(tempDir)
                tempDir = nil
            }
        }
    }

    private func resultRow(_ file: URL) -> some View {
        HStack(spacing: 10) {
            Button {
                preview = file
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "doc.text")
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.lastPathComponent)
                            .font(.subheadline)
                            .lineLimit(1)
                        Text(detail(for: file))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    preview = file
                } label: {
                    Label("打开", systemImage: "eye")
                }
                Button {
                    action = .export(file)
                } label: {
                    Label("另存为…", systemImage: "folder.badge.plus")
                }
                Button {
                    action = .share(DocumentDelivery.share(items: [file]))
                } label: {
                    Label("分享给微信", systemImage: "square.and.arrow.up")
                }
                if DocumentTools.isDocument(DocumentTools.ext(file.lastPathComponent)) {
                    Button {
                        PrintEntry.systemPrint(url: file, failure: { errorMessage = $0 })
                    } label: {
                        Label("打印…", systemImage: "printer")
                    }
                }
                if DocumentTools.ext(file.lastPathComponent) == "pdf" {
                    Button {
                        prepareSimplePrint(file)
                    } label: {
                        Label("简单打印…", systemImage: "printer.dotmatrix")
                    }
                }
                Button {
                    action = .forward(ForwardRequest(
                        fileURL: file, text: nil, title: "转发文件"
                    ))
                } label: {
                    Label("转发…", systemImage: "arrowshape.turn.up.right")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var sizeLabel: String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value
        guard let size else { return ext.uppercased() }
        return "\(ext.uppercased()) · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
    }

    private func detail(for file: URL) -> String {
        let pages = DocumentTools.pageCount(file)
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        return pages > 0 ? "\(pages) 页 · \(sizeText)" : sizeText
    }

    /// 从「文档拆分…」「解压查看…」进来时直接跑对应动作。
    private func autoRunIfNeeded() {
        guard !didAutoRun else { return }
        didAutoRun = true
        #if DEBUG
        // 调试钩子：DA_IOS_SPLIT_RULES="1,3,5;2-8" / DA_IOS_UNZIP=1 免手点，
        // 用于在没有对端设备时回归拆分与解压。
        let env = ProcessInfo.processInfo.environment
        if let rules = env["DA_IOS_SPLIT_RULES"], !rules.isEmpty {
            pageSpec = rules
            split()
            return
        }
        if env["DA_IOS_UNZIP"] == "1", ext == "zip" {
            unzip()
            return
        }
        if env["DA_IOS_CONVERT"] == "1", DocumentTools.isDocument(ext) {
            convertToPDF()
            return
        }
        if env["DA_IOS_SIMPLE_PRINT"] == "1", ext == "pdf" {
            prepareSimplePrint(url)
            return
        }
        #endif
        switch intent {
        case .general:
            break
        case .split:
            if ext == "pdf", pageSpec.isEmpty { pageSpec = "1" }
        case .unzip:
            if ext == "zip", outputs.isEmpty { unzip() }
        }
    }

    private func prepareSimplePrint(_ file: URL) {
        Task {
            do {
                let prepared = try await PrintEntry.prepareSimplePrint(url: file)
                action = .simplePrint(url: prepared.pdf, tempDir: prepared.tempDir)
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func split() {
        let rules = pageSpec
            .split(whereSeparator: { $0 == ";" || $0 == "\n" || $0 == "；" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !rules.isEmpty else { return }
        run {
            let result = try DocumentTools.splitPDF(at: url, rules: rules)
            return {
                tempDir = result.dir
                outputs = result.files
                message = result.invalid.isEmpty
                    ? nil
                    : "这些页码超出范围，已跳过：\(result.invalid.joined(separator: "、"))"
            }
        }
    }

    private func convertToPDF() {
        run {
            let result = try DocumentTools.pdfForPrinting(at: url)
            return {
                tempDir = result.dir
                outputs = [result.url]
                message = result.dir == nil ? "PDF 原文件可以直接打印。" : nil
            }
        }
    }

    private func unzip() {
        run {
            let result = try DocumentTools.unzipToTemp(at: url)
            return {
                tempDir = result.dir
                outputs = result.files
                message = "解出 \(result.files.count) 个文件。"
            }
        }
    }

    /// 在后台执行耗时操作，回到主线程再改 @State。
    private func run(_ body: @escaping () throws -> () -> Void) {
        working = true
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let apply = try body()
                DispatchQueue.main.async {
                    working = false
                    apply()
                }
            } catch {
                let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    working = false
                    message = text
                }
            }
        }
    }
}