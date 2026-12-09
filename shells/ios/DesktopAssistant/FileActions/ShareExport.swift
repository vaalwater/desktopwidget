// 系统分享与「另存为」：iOS 没有 NSSavePanel，对应能力是分享面板与文件导出选择器。

import SwiftUI
import UIKit

struct ShareRequest: Identifiable {
    let id = UUID()
    let items: [Any]
}

struct ExportRequest: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var onFinish: (() -> Void)?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onFinish?()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 「存储到文件」：把副本写到用户选择的位置，不动原文件。
struct ExportPicker: UIViewControllerRepresentable {
    let url: URL
    var onFinish: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onFinish: (() -> Void)?

        init(onFinish: (() -> Void)?) {
            self.onFinish = onFinish
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinish?()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onFinish?()
        }
    }
}

@MainActor
enum DocumentDelivery {
    /// 打开系统分享面板；微信装了就出现在分享目标里。
    static func share(items: [Any]) -> ShareRequest {
        ShareRequest(items: items)
    }
}