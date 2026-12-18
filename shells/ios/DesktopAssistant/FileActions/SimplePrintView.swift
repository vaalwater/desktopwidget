// 简单打印：自建设置 + 手动双面分批次，交互与桌面端（macOS SimplePrintPanel）一致。
//
// 口径：
// - 打印机、彩色（默认黑白）、打印范围（默认 1-总页数）
// - 手动双面默认关闭；打开后在下方列出「打印批次」卡片
// - 选中页码重新排序后两两配成一张纸：先打背面 → 翻面等待 → 再打正面；
//   页数为奇数时最后剩下的一页没有背面，单独放到最后一批单面打
// - 拆分始终基于「打印范围」里解析出来的页码，而不是整份文档

import SwiftUI
import UIKit

struct SimplePrintSheet: View {
    let pdfURL: URL
    let documentName: String
    /// 传入的临时 PDF 目录，关闭面板时一并清理。
    var tempDir: URL?

    @Environment(\.dismiss) private var dismiss

    @State private var printer: UIPrinter?
    /// 当前 Wi-Fi 名称，作为打印机记忆的地点标识；拿不到时为 nil。
    @State private var placeName: String?
    @State private var printerHint = ""
    /// 记住的打印机显示名：重建的 UIPrinter 自带 displayName 可能为空。
    @State private var savedPrinterName = ""
    /// 记住的打印机现在还能不能连上：nil = 还在探测。
    @State private var printerReachable: Bool?
    @State private var colorPrint = false
    @State private var rangeText = ""
    @State private var duplex = false

    @State private var pageCount = 0
    @State private var selectedPages: [Int] = []
    @State private var batches: [[Int]] = []
    @State private var activeIndex = 0
    @State private var finished = false
    @State private var busy = false
    @State private var status = ""
    @State private var errorMessage: String?
    @State private var queueDir: URL?
    @State private var queueEntries: [PrintQueueEntry] = []
    @State private var showQueue = false
    /// 点双面时还没解锁：挡一下并弹付费页，开关回退到关。
    @State private var showPaywall = false
    @ObservedObject private var trial = TrialQuota.shared
    /// 本次双面流程是否已经扣过试用额度：整段流程算一次，不按批次扣。
    @State private var trialUsed = false
    /// 关闭面板时还有任务在发：先记下来，等提交结束再删临时目录。
    @State private var deferredQueueCleanup = false
    /// 提交途中用户点了「取消剩余批次」：等这一批发完就停，不再继续后面的批次。
    /// 直接改 activeIndex 会把正在提交的这一批的完成回调打乱。
    @State private var cancelRequested = false

    /// 单面时由底部按钮一次性提交；双面时按钮在每张批次卡片上。
    private var showsSinglePassButton: Bool { !duplex || finished }

    /// 双面开关下面的说明。没解锁就把试用额度写在明面上，
    /// 别让人一路点到底才被告知要付费。
    private var duplexFooter: String {
        let base = "手动双面关闭时单面打印；打开后先打每张纸的背面，翻面后再打正面。"
        guard !ProStore.shared.isPro else { return base }
        let left = trial.remaining(.duplex)
        return base + (left > 0
            ? "免费版每天可试用 \(trial.limit(.duplex)) 次，今天还剩 \(left) 次。"
            : "今天的免费试用已用完，解锁专业版可无限使用。")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        PrintService.pickPrinter(current: printer) { picked in
                            if let picked {
                                printer = picked
                                savedPrinterName = picked.displayName
                                PrintService.remember(picked, place: placeName)
                                printerHint = placeName.map { "已记住：Wi-Fi「\($0)」用这台" }
                                    ?? "已记住这台打印机，下次自动选它"
                                probe(picked)
                            }
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("打印机")
                                    .foregroundStyle(.primary)
                                if !printerHintText.isEmpty {
                                    Text(printerHintText)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                            }
                            Spacer()
                            Text(printerTitle)
                                .foregroundStyle(printerReachable == false ? Color(.tertiaryLabel) : (printerReachable == true ? Color.primary : Color.secondary))
                        }
                    }
                    .disabled(busy)

                    Toggle("彩色打印（关闭为黑白）", isOn: $colorPrint)
                        .disabled(busy || pageCount <= 0)

                    HStack {
                        Text("打印范围")
                        Spacer()
                        TextField("例如 1-5,8；留空为全部页", text: $rangeText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .disabled(busy || pageCount <= 0)
                    }

                    Toggle("手动双面（先打背面，翻面后再打正面）", isOn: $duplex)
                        .disabled(busy || pageCount <= 0)
                } header: {
                    Text("共 \(pageCount) 页")
                } footer: {
                    Text(duplexFooter)
                }

                if duplex, !batches.isEmpty {
                    Section {
                        ForEach(Array(batches.enumerated()), id: \.offset) { index, pages in
                            batchCard(index: index, pages: pages)
                        }
                    } header: {
                        Text("打印批次")
                    } footer: {
                        Text("每张纸先打背面，翻面后自动对上正面；页数为奇数时最后一页单独单面打。")
                    }
                }

                if showsSinglePassButton {
                    Section {
                        Button {
                            singlePass()
                        } label: {
                            HStack {
                                Spacer()
                                Text(finished ? "关闭" : "打印")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                        }
                        .disabled(busy || pageCount <= 0 || selectedPages.isEmpty)
                    }
                }

                if !status.isEmpty {
                    Section {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button {
                        showQueue = true
                    } label: {
                        HStack {
                            Text("查看打印队列")
                                .foregroundStyle(.primary)
                            Spacer()
                            if !queueEntries.isEmpty {
                                Text("\(queueEntries.count) 项")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(queueEntries.isEmpty && batches.isEmpty)
                }
            }
            .navigationTitle("简单打印 · \(documentName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(finished ? "关闭" : "取消") { dismiss() }
                }
            }
            .alert("简单打印", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear {
                pageCount = DocumentTools.pageCount(pdfURL)
                rangeText = pageCount > 0 ? "1-\(pageCount)" : ""
                if pageCount <= 0 {
                    status = "这个 PDF 没有可打印的页面。"
                }
                refreshBatches()
                Task { await restorePrinter() }
            }
            .sheet(isPresented: $showQueue) {
                PrintQueueSheet(entries: queueEntries, canCancel: canCancelRemaining) {
                    cancelRemaining()
                }
            }
            .sheet(isPresented: $showPaywall) {
                PaywallView()
            }
            .onChange(of: rangeText) { _, _ in refreshBatches() }
            .onChange(of: duplex) { _, _ in
                refreshBatches()
            }
            .onDisappear {
                cleanupQueueDir()
                // queueDir 还在等最后一批发完时，输入用的临时 PDF 也先留着。
                if queueDir == nil { DocumentTools.removeTempDir(tempDir) }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    /// 离线提示优先于普通说明，不依赖回调改字的先后顺序。
    private var printerHintText: String {
        if printerReachable == false { return "打印机当前离线，点这里换一台" }
        return printerHint
    }

    private var printerTitle: String {
        if let live = printer?.displayName, !live.isEmpty { return live }
        if !savedPrinterName.isEmpty { return savedPrinterName }
        return "系统默认"
    }

    /// 探测记住的打印机是否在线；离线时把名字灰掉并提示换一台。
    private func probe(_ target: UIPrinter) {
        printerReachable = nil
        PrintService.checkReachable(target, displayName: printerTitle) { ok in
            printerReachable = ok
        }
    }

    /// 进面板时先拿当前 Wi-Fi 名当地点，再按地点恢复上次用的打印机。
    @MainActor
    private func restorePrinter() async {
        let wifi = await PrintService.currentWiFiName()
        placeName = wifi
        guard printer == nil else { return }
        if let restored = PrintService.recalledPrinter(forPlace: wifi) {
            printer = restored.printer
            savedPrinterName = restored.name
            printerHint = wifi.map { "已按 Wi-Fi「\($0)」自动选好" } ?? "已自动选好上次用的打印机"
            probe(restored.printer)
        } else if let wifi {
            printerHint = "Wi-Fi「\(wifi)」还没有用过的打印机"
        } else {
            printerHint = "会记住上次用的打印机"
        }
    }

    // MARK: - 批次卡片

    @ViewBuilder
    private func batchCard(index: Int, pages: [Int]) -> some View {
        let printed = index < activeIndex
        let active = index == activeIndex && !finished

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("第 \(index + 1) 批 · \(batchDescription(pages, index: index))")
                    .font(.subheadline.weight(.semibold))
                Text(pages.map(String.init).joined(separator: "、"))
                    .font(.caption)
                    .foregroundStyle(printed || active ? Color.secondary : Color(.tertiaryLabel))
                Text(batchNote(index: index, printed: printed, active: active))
                    .font(.caption2)
                    .foregroundStyle(printed ? Color.green : (active ? Color.secondary : Color(.tertiaryLabel)))
            }
            Spacer(minLength: 8)
            if active {
                Button(index == 0 ? "开始打印" : "继续打印") {
                    printBatch(index)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busy)
            } else if printed {
                // 卡纸、没吐纸、放错面这类情况常有，给个补救入口，别逼用户重开整个流程。
                Button {
                    reprint(index)
                } label: {
                    Text("重新打印")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .tint(.gray)
                .disabled(busy)
            }
        }
        .padding(.vertical, 2)
        .listRowBackground(
            printed
                ? Color.green.opacity(0.16)
                : (active ? Color.accentColor.opacity(0.10) : Color(.secondarySystemGroupedBackground))
        )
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

    private func batchNote(index: Int, printed: Bool, active: Bool) -> String {
        if printed {
            return index == batches.count - 1
                ? "已打印完成 · 全部批次结束"
                : "已打印完成 · 请手工翻面并等待"
        }
        if active {
            return index == 0
                ? "点右侧「开始打印」提交这一批"
                : "上一批完成后点右侧「继续打印」"
        }
        return "等待上一批完成"
    }

    // MARK: - 批次拆分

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

    private func parsedRange() -> (pages: [Int], invalid: [String])? {
        let spec = rangeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if spec.isEmpty { return (Array(1...max(pageCount, 1)), []) }
        guard pageCount > 0 else { return nil }
        return DocumentTools.parsePages(spec, maxPage: pageCount)
    }

    /// 重建批次、复位进度；打印进行中不重建，避免状态错位。
    private func refreshBatches() {
        guard !busy else { return }
        activeIndex = 0
        finished = false
        cancelRequested = false
        selectedPages = []
        queueEntries.removeAll()
        // 换了打印范围就是新一轮双面流程，试用额度重新按一次算。
        trialUsed = false

        guard pageCount > 0 else {
            batches = []
            status = "这个 PDF 没有可打印的页面。"
            return
        }
        guard let parsed = parsedRange(), !parsed.pages.isEmpty else {
            batches = []
            status = "打印范围里没有有效页码，请用 1-5,8 这样的写法。"
            return
        }

        selectedPages = parsed.pages
        var note = "共 \(pageCount) 页，本次打印 \(parsed.pages.count) 页。"
        if !parsed.invalid.isEmpty {
            note += "已忽略无效页码：\(parsed.invalid.joined(separator: "、"))。"
        }
        status = note
        batches = duplex ? computeBatches(parsed.pages) : []
    }

    // MARK: - 打印动作

    /// 单面：一次性提交所选页。
    private func singlePass() {
        if finished {
            dismiss()
            return
        }
        guard !busy, !selectedPages.isEmpty else { return }
        submit(pages: selectedPages) {
            finished = true
            status = "已按单面提交 \(selectedPages.count) 页。"
        }
    }

    private func printBatch(_ index: Int) {
        guard !busy, !finished, index == activeIndex, index < batches.count else { return }
        // 双面是专业版功能：整段流程在第一次提交时扣一次试用额度，用完弹付费页。
        if duplex, !ProStore.shared.isPro, !trialUsed {
            guard trial.consume(.duplex) else {
                showPaywall = true
                return
            }
            trialUsed = true
        }
        let pages = batches[index]
        submit(pages: pages) {
            if cancelRequested {
                cancelRequested = false
                activeIndex = batches.count
                finished = true
                status = "已取消剩余批次，已发送的页面仍会打印。"
                return
            }
            activeIndex = index + 1
            if activeIndex >= batches.count {
                finished = true
                status = "全部批次已提交，双面打印流程结束。"
            } else {
                status = index == 0
                    ? "第 1 批已提交。请把纸张翻面放回纸盒，再点下一批的「继续打印」。"
                    : "第 \(index + 1) 批已提交。请按提示准备纸张，再点下一批的「继续打印」。"
            }
        }
    }

    /// 重打某一批：不改动进度，只是把这批页再提交一次，用来补救卡纸 / 漏打 / 放错面。
    private func reprint(_ index: Int) {
        guard !busy, index >= 0, index < batches.count else { return }
        let pages = batches[index]
        submit(pages: pages, title: "第 \(index + 1) 批重打") {
            status = "第 \(index + 1) 批已重新提交（第 \(pages.map(String.init).joined(separator: "、")) 页）。"
        }
    }

    private func submit(pages: [Int], title: String? = nil, completion: @escaping () -> Void) {
        guard !pages.isEmpty else {
            errorMessage = "这一批没有可打印的页，已跳过。"
            return
        }
        if queueDir == nil {
            do {
                queueDir = try DocumentTools.makeTempDir("print")
            } catch {
                errorMessage = "无法创建临时目录：\(error.localizedDescription)"
                return
            }
        }
        guard let queueDir else { return }

        busy = true
        let entryID = UUID()
        let batchNo = queueEntries.count + 1
        queueEntries.append(PrintQueueEntry(
            id: entryID,
            title: title ?? (queueEntries.isEmpty ? "第 1 批" : "第 \(batchNo) 批"),
            pages: pages,
            state: .sending
        ))
        let subset: URL
        do {
            subset = try DocumentTools.subsetPDF(
                pdfURL, pages: pages, in: queueDir, name: "queue-\(UUID().uuidString).pdf"
            )
        } catch {
            busy = false
            updateEntry(entryID) { $0.state = .failed }
            refundDuplexIfNeeded()
            errorMessage = "打印文件生成失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            runDeferredCleanup()
            return
        }

        PrintService.submit(
            pdfURL: subset,
            jobName: documentName,
            printer: printer,
            grayscale: !colorPrint
        ) { completed, error in
            Task { @MainActor in
                busy = false
                if let error {
                    // 这一队没真的发出去，就不能提示用户翻纸，否则后面的页会打在空纸盒上。
                    updateEntry(entryID) { $0.state = .failed }
                    refundDuplexIfNeeded()
                    errorMessage = "打印失败：\(error.localizedDescription)"
                    runDeferredCleanup()
                    return
                }
                guard completed else {
                    updateEntry(entryID) { $0.state = .failed }
                    refundDuplexIfNeeded()
                    errorMessage = "这一批没有发送成功，请检查打印机后重试。"
                    runDeferredCleanup()
                    return
                }
                updateEntry(entryID) { $0.state = .sent }
                if let printer {
                    PrintService.remember(printer, place: placeName)
                }
                completion()
                runDeferredCleanup()
            }
        }
    }
    // MARK: - 打印队列

    private func updateEntry(_ id: UUID, _ mutate: (inout PrintQueueEntry) -> Void) {
        guard let idx = queueEntries.firstIndex(where: { $0.id == id }) else { return }
        mutate(&queueEntries[idx])
    }

    /// 取消还没发送的批次：停在当前进度，不再继续后续批次。
    /// 正在提交某一批时也允许点——只把「后面几批」标记作废，当前这批照常发完，
    /// 不会去动已经在打印队列里的文件和正在使用的临时目录。
    var canCancelRemaining: Bool {
        duplex && !finished && activeIndex < batches.count
    }

    private func cancelRemaining() {
        guard !finished, activeIndex < batches.count else { return }
        for idx in queueEntries.indices where queueEntries[idx].state == .pending {
            queueEntries[idx].state = .cancelled
        }
        if busy {
            // 这一批正在提交：等它的完成回调里再收尾。
            cancelRequested = true
            status = "本批提交完成后就不再继续后续批次。"
            return
        }
        activeIndex = batches.count
        finished = true
        status = "已取消剩余批次，已发送的页面仍会打印。"
    }

    /// 双面流程没发成就把试用额度退回去。
    private func refundDuplexIfNeeded() {
        guard duplex, !ProStore.shared.isPro, trialUsed else { return }
        trial.refund(.duplex)
        trialUsed = false
    }

    /// 面板关掉时还有任务在发：等这一批结束再删临时文件，别把正在打印的 PDF 抽走。
    private func cleanupQueueDir() {
        if busy {
            deferredQueueCleanup = true
            return
        }
        DocumentTools.removeTempDir(queueDir)
        queueDir = nil
    }

    private func runDeferredCleanup() {
        guard deferredQueueCleanup, !busy else { return }
        deferredQueueCleanup = false
        DocumentTools.removeTempDir(queueDir)
        queueDir = nil
    }

}


