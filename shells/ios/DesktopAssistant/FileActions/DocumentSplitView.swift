// 「文档拆分」独立功能页。
// 输入是任意文档：PDF 直接用，docx / doc / rtf / txt 先导出成临时 PDF。
// 「分段拆分」按段输入页码规则；「试卷拆分」自动定位答案页，拆成试卷 + 答案两份。

import SwiftUI

/// 一段拆分规则。
struct SplitSegment: Identifiable {
    let id = UUID()
    var text: String
}

struct DocumentSplitView: View {
    let url: URL

    private enum SplitMode: Hashable {
        case pages
        case exam
    }

    @Environment(\.dismiss) private var dismiss

    @State private var mode: SplitMode = .pages
    @State private var segments: [SplitSegment] = []
    @State private var cut: ExamCut?
    @State private var detectNote = ""
    @State private var showCutPreview = false
    @State private var detectingAnswer = false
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
    /// 免费版免费拆两段；多段拆分和试卷拆分共用一份试用额度，每天给几次。说清楚，别让人点完才知道。
    private var trialNote: String {
        guard !ProStore.shared.isPro else { return "" }
        let left = TrialQuota.shared.remaining(.multiSplit)
        return left > 0
            ? "免费版支持两段拆分；多段拆分和试卷拆分共用每天 \(trial.limit(.multiSplit)) 次试用，今天还剩 \(left) 次。"
            : "免费版支持两段拆分；今天的拆分试用已用完，解锁专业版可无限使用。"
    }

    /// 多段试用用完时弹付费页。
    @State private var showPaywall = false
    /// 本次拆分是否扣过试用额度：失败了要退回去。
    @State private var chargedTrial = false
    @ObservedObject private var trial = TrialQuota.shared

    private var canSplit: Bool {
        splitting || detectingAnswer
            ? false
            : (mode == .pages ? !preparedSpecs.isEmpty : cut != nil)
    }

    /// 试卷 / 答案各取哪几页，给用户看的一句话。
    /// 和 splitExamPDF 用同一个贴边判断：红线压在页边时整页只归一边，
    /// 这时候还写「第 8 页上半」就跟产物对不上了。
    private func describe(_ cut: ExamCut) -> String {
        let page = cut.page
        var examPart: String?
        var answerPart: String?

        switch DocumentTools.cutEdge(pageHeight: cut.pageHeight, cutFromTop: cut.cutFromTop) {
        case .top:
            if page > 1 { examPart = "第 1-\(page - 1) 页" }
            answerPart = "第 \(page)-\(totalPages) 页"
        case .bottom:
            examPart = "第 1-\(page) 页"
            if page < totalPages { answerPart = "第 \(page + 1)-\(totalPages) 页" }
        case .middle:
            examPart = (page > 1 ? "第 1-\(page - 1) 页 + " : "") + "第 \(page) 页上半"
            answerPart = "第 \(page) 页下半"
                + (page < totalPages ? " + 第 \(page + 1)-\(totalPages) 页" : "")
        }

        var parts: [String] = []
        if let examPart { parts.append("试卷 = \(examPart)") }
        if let answerPart { parts.append("答案 = \(answerPart)") }
        return parts.joined(separator: "；") + "。"
    }

    private var outputBaseName: String {
        url.deletingPathExtension().lastPathComponent
    }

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
                        Picker("拆分方式", selection: $mode) {
                            Text("分段拆分").tag(SplitMode.pages)
                            Text("试卷拆分").tag(SplitMode.exam)
                        }
                        .pickerStyle(.segmented)
                        .disabled(splitting)
                    } footer: {
                        Text("分段拆分按指定页码生成多份文档；试卷拆分自动定位答案位置，按红线切成试卷和答案两份。")
                    }
                }

                if totalPages > 0, mode == .pages {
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
                        Text("1,3,5 是提取第 1、3、5 页，1-5 是第 1 到第 5 页。每一段会生成一个新文档。" + trialNote)
                    }
                }

                if totalPages > 0, mode == .exam {
                    Section {
                        if detectingAnswer {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("正在识别答案开始的位置…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } else if let cut {
                            LabeledContent(
                                "切分位置",
                                value: "第 \(cut.page) 页 · 距顶部 \(Int((cut.fraction * 100).rounded()))%"
                            )
                            Text(describe(cut))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(detectNote.isEmpty
                                 ? "没识别到答案位置，进预览自己滚到答案开始处。"
                                 : detectNote)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }

                        Button {
                            showCutPreview = true
                        } label: {
                            Label(
                                cut == nil ? "选择切分位置…" : "调整切分位置…",
                                systemImage: "scissors"
                            )
                        }
                        .disabled(splitting || workingPDF == nil)
                    } header: {
                        Text("试卷拆分")
                    } footer: {
                        Text("自动识别到的位置就是红线的初始位置；扫描件识别不出来时，进预览自己滚到答案开始处。切分页保持原页高，切走的那一半留白。" + (trialNote.isEmpty ? "" : "\n" + trialNote))
                    }
                }

                if totalPages > 0 {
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
                        .disabled(!canSplit)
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
                        Text("点文件名预览；右侧菜单可以发送给其它设备、分享、打印或继续拆分。离开本页后临时文件会清理。")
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
            .sheet(isPresented: $showCutPreview) {
                if let pdf = workingPDF {
                    ExamCutPreview(url: pdf, initial: cut) { chosen in
                        cut = chosen
                        detectNote = "已选：第 \(chosen.page) 页距顶部 \(Int((chosen.fraction * 100).rounded()))% 处。"
                        outputs = []
                        note = nil
                    }
                }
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
            .onChange(of: mode) { _, _ in
                outputs = []
                note = nil
            }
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

    /// 拆分结果的范围说明。用产物的真实页数判断这一刀是「贴边」还是「切一半」：
    /// 试卷页数 == 切点页 → 整页都归了试卷；== 切点页 - 1 → 整页都归了答案；
    /// 其他情况才是真的把这一页切成了上下两半。这样说明永远不会和产物对不上。
    static func splitNote(page: Int, total: Int, examPages: Int, answerPages: Int) -> String {
        var examPart: String?
        var answerPart: String?

        if examPages == page {
            // 切点所在页整页在试卷里，答案是下一页开始。
            examPart = "第 1-\(page) 页"
            if page < total { answerPart = "第 \(page + 1)-\(total) 页" }
        } else if examPages == page - 1 {
            // 切点所在页整页在答案里。
            if page > 1 { examPart = "第 1-\(page - 1) 页" }
            answerPart = "第 \(page)-\(total) 页"
        } else {
            examPart = (page > 1 ? "第 1-\(page - 1) 页 + " : "") + "第 \(page) 页上半"
            answerPart = "第 \(page) 页下半" + (page < total ? " + 第 \(page + 1)-\(total) 页" : "")
        }

        // 某一份根本没生成（页数为 0）时，别在说明里列它。
        if examPages == 0 { examPart = nil }
        if answerPages == 0 { answerPart = nil }

        switch (examPart, answerPart) {
        case let (exam?, answer?): return "已生成试卷（\(exam)）和答案（\(answer)）。"
        case let (exam?, nil): return "切点之后没有内容，只生成了试卷（\(exam)）。"
        case let (nil, answer?): return "切点之前没有内容，只生成了答案（\(answer)）。"
        default: return "已生成拆分结果。"
        }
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

    /// 识别结果直接落成切点：有结果红线就停在那儿，没有就等用户自己定位。
    @MainActor
    private func applyAnswerDetection(_ detection: DocumentTools.AnswerDetection?) {
        detectingAnswer = false
        if let detection {
            cut = ExamCut(
                page: detection.page,
                cutFromTop: detection.cutFromTop,
                pageHeight: detection.pageHeight
            )
            detectNote = "已识别：第 \(detection.page) 页的“\(detection.marker)”，红线就停在这儿，可以进预览微调。"
        } else {
            cut = nil
            detectNote = "没识别到答案位置（扫描件或没有统一标记），进预览自己滚到答案开始处。"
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
            detectingAnswer = true
            let detection = await Task.detached(priority: .utility) {
                DocumentTools.detectAnswerStartPage(in: pdf)
            }.value
            await applyAnswerDetection(detection)
            #if DEBUG
            let env = ProcessInfo.processInfo.environment
            // 调试钩子：DA_IOS_EXAM_ANSWER_PAGE=8 直接跑试卷拆分。
            if let value = env["DA_IOS_EXAM_ANSWER_PAGE"],
               let page = Int(value),
               (2...count).contains(page) {
                mode = .exam
                cut = ExamCut(page: page, cutFromTop: 0, pageHeight: 0)
                detectNote = "调试：答案从第 \(page) 页开头起。"
                split()
            } else if let rules = env["DA_IOS_SPLIT_RULES"], !rules.isEmpty {
                // 调试钩子：DA_IOS_SPLIT_RULES="1,3,5;2-4" 免手点直接跑，方便回归。
                mode = .pages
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

        // 试卷拆分：第 cut.page 页在红线处切一刀，上半归试卷、下半归答案。
        // 和多段拆分共用同一份额度：这一刀比按页码拆实用得多，不能白送。
        if mode == .exam {
            guard let cut else { return }
            chargedTrial = false
            if !ProStore.shared.isPro {
                guard TrialQuota.shared.consume(.multiSplit) else {
                    showPaywall = true
                    return
                }
                chargedTrial = true
            }
            runExamSplit(pdf: pdf, cut: cut)
            return
        }

        let specs = preparedSpecs
        guard !specs.isEmpty else { return }
        // 先看规则里到底有没有落在文档内的页码：全是无效页码就不该扣额度。
        let usable = specs.filter {
            !DocumentTools.parsePages($0, maxPage: totalPages).pages.isEmpty
        }
        guard !usable.isEmpty else {
            note = nil
            errorMessage = "这些页码都不在文档范围内（共 \(totalPages) 页），没有可以拆的内容。"
            return
        }
        // 免费版两段以内随便拆；三段起算专业版能力，每天给几次试用。
        chargedTrial = false
        if specs.count > 2, !ProStore.shared.isPro {
            guard TrialQuota.shared.consume(.multiSplit) else {
                showPaywall = true
                return
            }
            chargedTrial = true
        }
        runSplit(pdf: pdf, specs: specs)
    }

    private func runExamSplit(pdf: URL, cut: ExamCut) {
        splitting = true
        note = nil
        let base = outputBaseName
        let total = totalPages
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result = try DocumentTools.splitExamPDF(
                    at: pdf,
                    page: cut.page,
                    cutFromTop: cut.cutFromTop,
                    names: ["\(base)-试卷", "\(base)-答案"]
                )
                // 说明按产物真实页数反推，而不是在 UI 侧再算一遍阈值：
                // 只要拆分逻辑改了口径（比如贴边阈值），这里跟着自动对。
                let examFile = result.files.first { $0.lastPathComponent.contains("-试卷") }
                let answerFile = result.files.first { $0.lastPathComponent.contains("-答案") }
                let examPages = examFile.map { DocumentTools.pageCount($0) } ?? 0
                let answerPages = answerFile.map { DocumentTools.pageCount($0) } ?? 0
                let text = Self.splitNote(
                    page: cut.page, total: total,
                    examPages: examPages, answerPages: answerPages
                )
                DispatchQueue.main.async {
                    splitting = false
                    chargedTrial = false
                    DocumentTools.removeTempDir(tempDir)
                    tempDir = result.dir
                    outputs = result.files
                    note = text
                }
            } catch {
                let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    splitting = false
                    refundTrialIfNeeded()
                    errorMessage = text
                }
            }
        }
    }

    private func runSplit(
        pdf: URL,
        specs: [String],
        names: [String]? = nil,
        successNote: String? = nil
    ) {
        splitting = true
        note = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result = try DocumentTools.splitPDF(at: pdf, rules: specs, names: names)
                DispatchQueue.main.async {
                    splitting = false
                    chargedTrial = false
                    // 拆分产物单独一个目录，别跟转换的临时目录混在一起。
                    DocumentTools.removeTempDir(tempDir)
                    tempDir = result.dir
                    outputs = result.files
                    if let successNote = successNote {
                        note = successNote
                    } else {
                        note = result.invalid.isEmpty
                            ? "已按 \(result.files.count) 段生成 \(result.files.count) 个文档。"
                            : "这些页码超出范围，已跳过：\(result.invalid.joined(separator: "、"))"
                    }
                }
            } catch {
                let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    splitting = false
                    refundTrialIfNeeded()
                    errorMessage = text
                }
            }
        }
    }

    /// 拆分没做成：把这一刀扣掉的试用额度还回去。
    private func refundTrialIfNeeded() {
        guard chargedTrial else { return }
        chargedTrial = false
        if !ProStore.shared.isPro { TrialQuota.shared.refund(.multiSplit) }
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

            // 用一次性弹层而不是 Menu：Menu 挂在行里，宿主视图一刷新就跟着重建，
            // 列表里看着就是「每隔几秒闪一下」。弹层只在点开时出现，不受刷新影响。
            Button {
                showActions = true
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .confirmationDialog("\(file.lastPathComponent)", isPresented: $showActions, titleVisibility: .visible) {
                Button("打开预览") { onPreview() }
                Button("发送给…") {
                    onAction(.forward(ForwardRequest(fileURL: file, text: nil, title: "发送文件")))
                }
                Button("分享给微信") {
                    onAction(.share(DocumentDelivery.share(items: [file])))
                }
                if DocumentTools.isDocument(DocumentTools.ext(file.lastPathComponent)) {
                    Button("打印…") {
                        PrintEntry.systemPrint(url: file, failure: { _ in })
                    }
                }
                if isPDF {
                    Button("继续拆分…") { onAction(.split(file)) }
                    Button("简单打印…") {
                        Task {
                            if let prepared = try? await PrintEntry.prepareSimplePrint(url: file) {
                                onAction(.simplePrint(url: prepared.pdf, tempDir: prepared.tempDir))
                            }
                        }
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    @State private var showActions = false

    private var isPDF: Bool { DocumentTools.ext(file.lastPathComponent) == "pdf" }

    private var detail: String {
        let pages = DocumentTools.pageCount(file)
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        return pages > 0 ? "\(pages) 页 · \(sizeText)" : sizeText
    }
}