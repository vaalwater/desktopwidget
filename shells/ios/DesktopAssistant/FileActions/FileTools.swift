// 文件工具面板：把 PDF 拆分、文档转 PDF、ZIP 解压接到消息气泡和收件箱上。
// 底层能力在 FileActions/DocumentTools.swift，本文件只负责入口与结果展示。

import SwiftUI

struct FileToolsRequest: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct FileToolsSheet: View {
    let url: URL

    @Environment(\.dismiss) private var dismiss

    @State private var pageSpec = ""
    @State private var outputs: [URL] = []
    @State private var tempDir: URL?
    @State private var message: String?
    @State private var preview: URL?
    @State private var working = false

    private var ext: String { DocumentTools.ext(url.lastPathComponent) }

    /// 有可用动作的文件才显示入口：ZIP、PDF、可转换的文档。
    static func supports(_ url: URL) -> Bool {
        let ext = DocumentTools.ext(url.lastPathComponent)
        return ext == "zip" || DocumentTools.isDocument(ext)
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
                    Section("生成的文件") {
                        ForEach(outputs, id: \.absoluteString) { file in
                            Button {
                                preview = file
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "doc.text")
                                        .foregroundStyle(.tint)
                                    Text(file.lastPathComponent)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "eye")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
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
            .onDisappear {
                DocumentTools.removeTempDir(tempDir)
            }
        }
    }

    private var sizeLabel: String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value
        guard let size else { return ext.uppercased() }
        return "\(ext.uppercased()) · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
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
