// 打印通道：常规打印（系统打印面板）与简单打印（自建面板 + 手动双面队列）。
// 打印面板必须在 UIKit 层呈现，所以统一在这里找顶层 ViewController。

import UIKit

@MainActor
enum PrintService {
    /// 当前最上层 ViewController，用于呈现打印面板与打印机选择器。
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    /// 系统打印面板：PDF 直接打印。非 PDF 由调用方先转成 PDF。
    static func presentSystemPanel(
        pdfURL: URL,
        jobName: String,
        grayscale: Bool,
        onFinish: (() -> Void)? = nil
    ) {
        guard topViewController() != nil else { return }
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = jobName
        info.outputType = grayscale ? .grayscale : .general
        controller.printInfo = info
        controller.printingItem = pdfURL
        controller.showsPageRange = true
        controller.present(animated: true) { _, _, error in
            if let error {
                NSLog("DAPRINT system panel failed: \(error.localizedDescription)")
            }
            onFinish?()
        }
    }

    /// 提交一队打印任务；`completion` 在任务交给打印队列之后回调。
    static func submit(
        pdfURL: URL,
        jobName: String,
        printer: UIPrinter?,
        grayscale: Bool,
        completion: @escaping (Bool, Error?) -> Void
    ) {
        guard topViewController() != nil else {
            completion(false, NSError(
                domain: "Docklet.Print", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "当前没有可用的界面承接打印任务。"]
            ))
            return
        }
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = jobName
        info.outputType = grayscale ? .grayscale : .general
        controller.printInfo = info
        controller.printingItem = pdfURL
        controller.showsPageRange = false

        let handler: UIPrintInteractionController.CompletionHandler = { _, completed, error in
            completion(completed, error)
        }
        if let printer {
            controller.print(to: printer, completionHandler: handler)
        } else {
            controller.present(animated: true, completionHandler: handler)
        }
    }

    /// 系统打印机选择器；取消时回调 nil。
    static func pickPrinter(current: UIPrinter?, completion: @escaping (UIPrinter?) -> Void) {
        guard topViewController() != nil else {
            completion(nil)
            return
        }
        let picker = UIPrinterPickerController(initiallySelectedPrinter: current)
        // UIPrinterPickerController 只有「从 bar button / rect 弹出」和「居中弹出」两种入口，
        // 这里用居中弹出，避免为了一个按钮再去找宿主视图。
        picker.present(animated: true) { picker, didSelect, error in
            if let error {
                NSLog("DAPRINT picker failed: \(error.localizedDescription)")
            }
            completion(didSelect ? picker.selectedPrinter : nil)
        }
    }
}