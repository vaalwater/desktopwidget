// 简单打印：自建设置 + 手动双面分队列，口径按 docs/消息操作与文档处理-方案.md §6。
// 偶数页 → 提示翻纸 → 奇数页 → 页数为奇数时再补第 1 页；每队是独立打印任务。

import SwiftUI
import UIKit

struct SimplePrintSheet: View {
    private enum Phase {
        case setup
        case waitFlip
        case waitFirst
        case done
    }

    let pdfURL: URL
    let documentName: String
    /// 传入的临时 PDF 目录，关闭面板时一并清理。
    var tempDir: URL?

    @Environment(\.dismiss) private var dismiss

    @State private var printer: UIPrinter?
    @State private var grayscale = false
    @State private var rangeText = ""
    @State private var duplex = true
    @State private var phase: Phase = .setup
    @State private var status = ""
    @State private var queueDir: URL?
    @State private var selectedPages: [Int] = []
    @State private var pageCount = 0
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        PrintService.pickPrinter(current: printer) { picked in
                            if let picked { printer = picked }
                        }
                    } label: {
                        HStack {
                            Text("打印机")
                            Spacer()
                            Text(printer?.displayName ?? "系统默认")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle("黑白打印", isOn: $grayscale)
                        .disabled(phase != .setup)
                    HStack {
                        Text("打印范围")
                        Spacer()
                        TextField("留空为全部页，如 1-5,8", text: $rangeText)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .disabled(phase != .setup)
                    }
                    Toggle("手动双面", isOn: $duplex)
                        .disabled(phase != .setup)
                } header: {
                    Text("共 \(pageCount) 页")
                } footer: {
                    Text("手动双面开启时先打印偶数页，翻面放回纸盒后再打印奇数页；页数为奇数时再单独补第 1 页。")
                }

                if !status.isEmpty {
                    Section {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("简单打印")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle) { advance() }
                        .disabled(busy || phase == .done)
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
            }
            .onDisappear {
                DocumentTools.removeTempDir(queueDir)
                queueDir = nil
                DocumentTools.removeTempDir(tempDir)
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private var actionTitle: String {
        switch phase {
        case .setup: return duplex ? "打印偶数页" : "打印"
        case .waitFlip: return "继续打印奇数页"
        case .waitFirst: return "打印第 1 页"
        case .done: return "完成"
        }
    }

    private func advance() {
        switch phase {
        case .setup:
            guard prepare() else { return }
            guard duplex else {
                submit(pages: selectedPages) { finish() }
                return
            }
            let evens = selectedPages.filter { $0 % 2 == 0 }
            if evens.isEmpty {
                // 范围内没有偶数页时不必翻纸，直接进奇数页。
                submit(pages: selectedPages.filter { $0 % 2 == 1 }) { afterOddQueue() }
            } else {
                submit(pages: evens) {
                    phase = .waitFlip
                    status = "偶数页已提交。请把纸张翻面放回纸盒，再点「继续打印奇数页」。"
                }
            }
        case .waitFlip:
            submit(pages: selectedPages.filter { $0 % 2 == 1 }) { afterOddQueue() }
        case .waitFirst:
            submit(pages: [1]) { finish() }
        case .done:
            dismiss()
        }
    }

    /// 与桌面端一致：按所选页数的奇偶判断是否补第 1 页。
    private func afterOddQueue() {
        if selectedPages.count % 2 == 1 {
            phase = .waitFirst
            status = "奇数页已提交。页数为奇数，还需要单独打印第 1 页。"
        } else {
            finish()
        }
    }

    private func prepare() -> Bool {
        guard pageCount > 0 else {
            errorMessage = "这个 PDF 没有可打印的页面。"
            return false
        }
        let spec = rangeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if spec.isEmpty {
            selectedPages = Array(1...pageCount)
        } else {
            let parsed = DocumentTools.parsePages(spec, maxPage: pageCount)
            guard !parsed.pages.isEmpty else {
                errorMessage = "打印范围里没有有效页码，请用 1-5,8 这样的写法。"
                return false
            }
            selectedPages = parsed.pages
            if !parsed.invalid.isEmpty {
                status = "以下页码超出范围或格式有误，已忽略：\(parsed.invalid.joined(separator: "、"))"
            }
        }
        do {
            queueDir = try DocumentTools.makeTempDir("print")
        } catch {
            errorMessage = "无法创建临时目录：\(error.localizedDescription)"
            return false
        }
        return true
    }

    private func submit(pages: [Int], completion: @escaping () -> Void = {}) {
        guard !pages.isEmpty, let queueDir else {
            completion()
            return
        }
        busy = true
        do {
            let subset = try DocumentTools.subsetPDF(
                pdfURL, pages: pages, in: queueDir, name: "queue-\(UUID().uuidString).pdf"
            )
            PrintService.submit(
                pdfURL: subset,
                jobName: documentName,
                printer: printer,
                grayscale: grayscale
            ) { completed, error in
                Task { @MainActor in
                    busy = false
                    if let error {
                        errorMessage = "打印失败：\(error.localizedDescription)"
                    } else if !completed {
                        errorMessage = "打印已取消，这一队没有提交。"
                        return
                    }
                    completion()
                }
            }
        } catch {
            busy = false
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func finish() {
        phase = .done
        status = "已提交全部打印任务。"
        busy = false
    }
}