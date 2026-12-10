// 消息右键菜单（iOS 用长按 contextMenu）与动作分发。
// 菜单矩阵与桌面端一致：文本 / 任意文件 / 文档 / PDF / DOCX / ZIP 各追加对应动作。

import SwiftUI

enum FileActionSheet: Identifiable {
    case split(URL)
    case unzip(URL)
    case share(ShareRequest)
    case export(URL)
    case simplePrint(url: URL, tempDir: URL?)
    case forward(ForwardRequest)

    var id: String {
        switch self {
        case .split(let url): return "split-\(url.path)"
        case .unzip(let url): return "unzip-\(url.path)"
        case .share(let request): return "share-\(request.id)"
        case .export(let url): return "export-\(url.path)"
        case .simplePrint(let url, _): return "simple-\(url.path)"
        case .forward(let request): return "forward-\(request.id)"
        }
    }
}

@MainActor
enum PrintEntry {
    /// 常规打印：非 PDF 先转临时 PDF，交给系统打印面板。
    static func systemPrint(url: URL, failure: @escaping (String) -> Void) {
        Task {
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    try DocumentTools.pdfForPrinting(at: url)
                }.value
                PrintService.presentSystemPanel(
                    pdfURL: prepared.url,
                    jobName: url.deletingPathExtension().lastPathComponent,
                    grayscale: false,
                    onFinish: { DocumentTools.removeTempDir(prepared.dir) }
                )
            } catch {
                failure((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// 简单打印前的准备：docx / doc 等先转 PDF。
    static func prepareSimplePrint(url: URL) async throws -> (pdf: URL, tempDir: URL?) {
        try await Task.detached(priority: .userInitiated) {
            try DocumentTools.pdfForPrinting(at: url)
        }.value
    }
}

/// 一条可执行动作（菜单与「操作」弹层共用同一份）。
@MainActor
struct MessageActionItem: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    let run: () -> Void
}

/// 菜单矩阵与桌面端一致：文本 / 任意文件 / 文档 / PDF / DOCX / ZIP 各追加对应动作。
@MainActor
enum MessageActionCatalog {
    static func items(
        job: TransferJob,
        store: TransferStore,
        sheet: Binding<FileActionSheet?>,
        onFailure: @escaping (String) -> Void
    ) -> [MessageActionItem] {
        if job.isText {
            return [
                MessageActionItem(id: "forward", title: "转发…", systemImage: "arrowshape.turn.up.right") {
                    sheet.wrappedValue = .forward(ForwardRequest(
                        fileURL: nil, text: job.text ?? "", title: "转发文本"
                    ))
                },
                MessageActionItem(id: "share", title: "分享给微信", systemImage: "square.and.arrow.up") {
                    sheet.wrappedValue = .share(DocumentDelivery.share(items: [job.text ?? ""]))
                },
            ]
        }

        guard let url = store.localURL(for: job) else { return [] }
        var items: [MessageActionItem] = [
            MessageActionItem(id: "forward", title: "转发…", systemImage: "arrowshape.turn.up.right") {
                sheet.wrappedValue = .forward(ForwardRequest(fileURL: url, text: nil, title: "转发文件"))
            },
            MessageActionItem(id: "share", title: "分享给微信", systemImage: "square.and.arrow.up") {
                sheet.wrappedValue = .share(DocumentDelivery.share(items: [url]))
            },
            MessageActionItem(id: "export", title: "另存为…", systemImage: "folder.badge.plus") {
                sheet.wrappedValue = .export(url)
            },
        ]

        let ext = DocumentTools.ext(url.lastPathComponent)
        if DocumentTools.isDocument(ext) {
            items.append(MessageActionItem(id: "print", title: "打印…", systemImage: "printer") {
                PrintEntry.systemPrint(url: url, failure: onFailure)
            })
        }
        // 「文档拆分」是独立功能页，PDF 直接拆，docx / txt 等先导出临时 PDF。
        if DocumentSplitView.supports(url) {
            items.append(MessageActionItem(id: "split", title: "文档拆分…", systemImage: "scissors") {
                sheet.wrappedValue = .split(url)
            })
        }
        if ext == "pdf" || ext == "docx" {
            items.append(MessageActionItem(id: "simple-print", title: "简单打印…", systemImage: "printer.dotmatrix") {
                Task {
                    do {
                        let prepared = try await PrintEntry.prepareSimplePrint(url: url)
                        sheet.wrappedValue = .simplePrint(url: prepared.pdf, tempDir: prepared.tempDir)
                    } catch {
                        onFailure((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                    }
                }
            })
        }
        if ext == "zip" {
            items.append(MessageActionItem(id: "unzip", title: "解压查看…", systemImage: "archivebox") {
                sheet.wrappedValue = .unzip(url)
            })
        }
        return items
    }
}

/// 消息长按菜单。放在 `.contextMenu { … }` 里使用。
struct MessageActionMenu: View {
    let job: TransferJob
    let store: TransferStore
    @Binding var sheet: FileActionSheet?
    var onFailure: (String) -> Void

    var body: some View {
        ForEach(MessageActionCatalog.items(job: job, store: store, sheet: $sheet, onFailure: onFailure)) { item in
            Button {
                item.run()
            } label: {
                Label(item.title, systemImage: item.systemImage)
            }
        }
    }
}

/// 点「操作」弹出的动作列表（confirmationDialog 版，条目与长按菜单一致）。
private struct MessageActionDialog: ViewModifier {
    let job: TransferJob?
    let store: TransferStore
    @Binding var sheet: FileActionSheet?
    var onFailure: (String) -> Void
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog("操作", isPresented: $isPresented, titleVisibility: .visible) {
            if let job {
                ForEach(MessageActionCatalog.items(job: job, store: store, sheet: $sheet, onFailure: onFailure)) { item in
                    Button(item.title) { item.run() }
                }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

extension View {
    func messageActionDialog(
        job: TransferJob?,
        store: TransferStore,
        sheet: Binding<FileActionSheet?>,
        onFailure: @escaping (String) -> Void,
        isPresented: Binding<Bool>
    ) -> some View {
        modifier(MessageActionDialog(
            job: job, store: store, sheet: sheet, onFailure: onFailure, isPresented: isPresented
        ))
    }
}

/// 统一的 sheet 分发，ChatView 与 InboxView 共用，避免两处各写一遍。
struct FileActionSheetHost: ViewModifier {
    @Binding var sheet: FileActionSheet?

    func body(content: Content) -> some View {
        content
            .sheet(item: $sheet) { action in
                switch action {
                case .split(let url):
                    DocumentSplitView(url: url)
                case .unzip(let url):
                    UnzipView(url: url)
                case .share(let request):
                    ShareSheet(items: request.items) { sheet = nil }
                        .presentationDetents([.medium, .large])
                case .export(let url):
                    ExportPicker(url: url) { sheet = nil }
                case .simplePrint(let url, let tempDir):
                    SimplePrintSheet(
                        pdfURL: url,
                        documentName: url.deletingPathExtension().lastPathComponent,
                        tempDir: tempDir
                    )
                case .forward(let request):
                    ForwardSheet(request: request)
                }
            }
    }
}

extension View {
    /// 挂上消息动作 sheet 分发。
    func fileActionSheets(_ sheet: Binding<FileActionSheet?>) -> some View {
        modifier(FileActionSheetHost(sheet: sheet))
    }
}