// 「文档拆分」独立功能页。
// 输入是任意文档：PDF 直接用，docx / doc / rtf / txt 先导出成临时 PDF，
// 页面里按段输入页码规则，确定后每段生成一个新 PDF。

import SwiftUI

/// 一段拆分规则。
struct SplitSegment: Identifiable {
    let id = UUID()
    var text: String
}

struct DocumentSplitView: View {
    let url: URL

    @Environment(\.dismiss) private var dismiss

    @State private var segments: [SplitSegment] = []
    @State private var totalPages = 0
    @State private var workingPDF: URL?
    @State private var tempDir: URL?
    @State private var preparing = true
    @State private var splitting = false
    @State private var errorMessage: String?
    @State private var note: String?
    @State private var outputs: [URL] = []
    @State private var preview: URL?
    @State private var action: FileActionSheet?
    /// 免费版只能拆两段；三段起算专业版，每天给几次试用。说清楚，别让人点完才知道。
    private var multiSplitNote: String {
        guard !ProStore.shared.isPro else { return "" }
        let left = TrialQuota.shared.remaining(.multiSplit)
        return left > 0
            ? "免费版支持两段；多段拆分每天可试用 \(trial.limit(.multiSplit)) 次，今天还剩 \(left) 次。"
            : "免费版支持两段；今天的多段试用已用完。"
    }

    /// 多段试用用完时弹付费页。
    @State private var showPaywall = false
    @ObservedObject private var trial = TrialQuota.shared

    private var ext: String { DocumentTools.ext(url.lastPathComponent) }

    /// 结果行里的 Menu 收起后再弹 sheet，否则 set 的 sheet 会挂在正在消失的菜单上。
    private func presentAction(_ next: FileActionSheet) {
        SheetPresentation.present(next, into: $action)
    }

    /// 能进入这一页的格式：PDF 直接拆，可转换的文档先转 PDF。
    static func supports(_ url: URL) -> Bool {
        let e = DocumentTools.ext(url.lastPathComponent)
        return e == "pdf" || DocumentTools.isDocument(e)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if preparing {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(ext == "pdf" ? "正在读取页数…" : "正在把 \(ext.uppercased()) 转成 PDF…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else if totalPages > 0 {
                        LabeledContent("文件", value: url.lastPathComponent)
                        LabeledContent("总页数", value: "\(totalPages) 页")
                        if ext != "pdf" {
                            Text("已导出临时 PDF（\(ext.uppercased()) 排版会简化）。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if totalPages > 0 {
                    Section {
                        ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                            HStack(spacing: 8) {
                                TextField("例如 1,3,5 或 1-5", text: binding(for: segment.id))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                if index > 0 {
                                    Button {
                                        segments.removeAll { $0.id == segment.id }
                                    } label: {
                                        Image(systemName: "minus.circle.fill")
                                            .foregroundStyle(.red)
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("删除第 \(index + 1) 段")
                                }
                            }
                        }

                        HStack(spacing: 12) {
                            Button {
                                segments.append(SplitSegment(text: ""))
                            } label: {
                                Label("文档分段", systemImage: "plus.circle")
                            }
                            .buttonStyle(.borderless)

                            Spacer()

                            Button("提取奇数页") { fill(set: .odd) }
                                .buttonStyle(.borderless)
                            Button("提取偶数页") { fill(set: .even) }
                                .buttonStyle(.borderless)
                        }
                        .font(.footnote)
                    } header: {
                        Text("分段")
                    } footer: {
                        Text("1,3,5 是提取第 1、3、5 页，1-5 是第 1 到第 5 页。每一段会生成一个新文档。" + multiSplitNote)
                    }

                    Section {
                        Button {
                            split()
                        } label: {
                            HStack {
                                Spacer()
                                Text(splitting ? "正在拆分…" : "确定")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                        }
                        .disabled(splitting || preparedSpecs.isEmpty)
                    }
                }

                if let note, !note.isEmpty {
                    Section {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if !outputs.isEmpty {
                    Section {
                        ForEach(outputs, id: \.absoluteString) { file in
                            ToolResultRow(
                                file: file,
                                onPreview: { preview = file },
                                onAction: { action in presentAction(action) }
                            )
                        }
                    } header: {
                        Text("生成的文件（\(outputs.count) 个）")
                    } footer: {
                        Text("点文件名预览；右侧菜单可以另存为、分享、打印或转发。离开本页后临时文件会清理。")
                    }
                }
            }
            .navigationTitle("文档拆分")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .overlay {
                if splitting { ProgressView().controlSize(.large) }
            }
            .sheet(item: $preview) { file in
                QuickLookView(url: file).ignoresSafeArea()
            }
            .sheet(isPresented: $showPaywall) {
                PaywallView()
            }
            .fileActionSheets($action)
            .alert("文档拆分", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .task { await prepare() }
            .onDisappear {
                DocumentTools.removeTempDir(tempDir)
                tempDir = nil
            }
        }
    }

    // MARK: - 数据

    private func binding(for id: UUID) -> Binding<String> {
        Binding(
            get: { segments.first(where: { $0.id == id })?.text ?? "" },
            set: { value in
                if let index = segments.firstIndex(where: { $0.id == id }) {
                    segments[index].text = value
                }
            }
        )
    }

    /// 去掉空段后的规则。
    private var preparedSpecs: [String] {
        segments
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private enum PageSet { case odd, even }

    /// 「提取奇数页 / 偶数页」只写进最后一段：多段时不会覆盖前面填好的规则。
    private func fill(set: PageSet) {
        guard totalPages > 0 else { return }
        let start = set == .odd ? 1 : 2
        let pages = stride(from: start, through: totalPages, by: 2).map(String.init)
        guard !pages.isEmpty else { return }
        let rule = pages.joined(separator: ",")
        if segments.isEmpty {
            segments = [SplitSegment(text: rule)]
        } else {
            segments[segments.count - 1].text = rule
        }
    }

    // MARK: - 准备

    private func prepare() async {
        guard totalPages == 0 else { return }
        preparing = true
        defer { preparing = false }
        do {
            let pdf: URL
            if ext == "pdf" {
                pdf = url
            } else if DocumentTools.isDocument(ext) {
                let converted = try await Task.detached(priority: .userInitiated) {
                    try DocumentTools.pdfForPrinting(at: url)
                }.value
                pdf = converted.url
                if let dir = converted.dir {
                    tempDir = dir
                }
            } else {
                throw DocumentTools.ToolError(
                    "这个格式（\(ext.isEmpty ? "未知" : ext.uppercased())）没法自动转成 PDF，请先用其它 App 转成 PDF 再拆分。"
                )
            }
            let count = DocumentTools.pageCount(pdf)
            guard count > 0 else {
                throw DocumentTools.ToolError("这个 PDF 没有可处理的页面。")
            }
            workingPDF = pdf
            totalPages = count
            segments = [SplitSegment(text: "1-\(count)")]
            #if DEBUG
            // 调试钩子：DA_IOS_SPLIT_RULES="1,3,5;2-4" 免手点直接跑，方便回归。
            let env = ProcessInfo.processInfo.environment
            if let rules = env["DA_IOS_SPLIT_RULES"], !rules.isEmpty {
                segments = rules
                    .split(whereSeparator: { $0 == ";" || $0 == "；" })
                    .map { SplitSegment(text: String($0)) }
                split()
            }
            // 调试钩子：DA_IOS_FILL=odd|even 验证快捷按钮写进最后一段。
            if let which = env["DA_IOS_FILL"], !which.isEmpty {
                segments.append(SplitSegment(text: ""))
                fill(set: which == "odd" ? .odd : .even)
            }
            #endif
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: - 拆分

    private func split() {
        guard let pdf = workingPDF else { return }
        let specs = preparedSpecs
        guard !specs.isEmpty else { return }
        // 免费版两段以内随便拆；三段起算专业版能力，每天给几次试用。
        if specs.count > 2, !ProStore.shared.isPro, !TrialQuota.shared.consume(.multiSplit) {
            showPaywall = true
            return
        }
        splitting = true
        note = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result = try DocumentTools.splitPDF(at: pdf, rules: specs)
                DispatchQueue.main.async {
                    splitting = false
                    // 拆分产物单独一个目录，别跟转换的临时目录混在一起。
                    DocumentTools.removeTempDir(tempDir)
                    tempDir = result.dir
                    outputs = result.files
                    note = result.invalid.isEmpty
                        ? "已按 \(result.files.count) 段生成 \(result.files.count) 个文档。"
                        : "这些页码超出范围，已跳过：\(result.invalid.joined(separator: "、"))"
                }
            } catch {
                let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    splitting = false
                    errorMessage = text
                }
            }
        }
    }
}

/// 拆分 / 解压结果的一行：点名字预览，右侧菜单是常见后续动作。
struct ToolResultRow: View {
    let file: URL
    var onPreview: () -> Void
    var onAction: (FileActionSheet) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onPreview) {
                HStack(spacing: 10) {
                    Image(systemName: "doc.text")
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.lastPathComponent)
                            .font(.subheadline)
                            .lineLimit(1)
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)

            Menu {
                Button(action: onPreview) { Label("打开", systemImage: "eye") }
                Button { onAction(.export(file)) } label: {
                    Label("另存为…", systemImage: "folder.badge.plus")
                }
                Button { onAction(.share(DocumentDelivery.share(items: [file]))) } label: {
                    Label("分享给微信", systemImage: "square.and.arrow.up")
                }
                if DocumentTools.isDocument(DocumentTools.ext(file.lastPathComponent)) {
                    Button {
                        PrintEntry.systemPrint(url: file, failure: { _ in })
                    } label: {
                        Label("打印…", systemImage: "printer")
                    }
                }
                if DocumentTools.ext(file.lastPathComponent) == "pdf" {
                    Button {
                        onAction(.split(file))
                    } label: {
                        Label("继续拆分…", systemImage: "scissors")
                    }
                    Button {
                        Task {
                            if let prepared = try? await PrintEntry.prepareSimplePrint(url: file) {
                                onAction(.simplePrint(url: prepared.pdf, tempDir: prepared.tempDir))
                            }
                        }
                    } label: {
                        Label("简单打印…", systemImage: "printer.dotmatrix")
                    }
                }
                Button {
                    onAction(.forward(ForwardRequest(fileURL: file, text: nil, title: "转发文件")))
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

    private var detail: String {
        let pages = DocumentTools.pageCount(file)
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        return pages > 0 ? "\(pages) 页 · \(sizeText)" : sizeText
    }
}