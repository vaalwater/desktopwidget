// 打印通道：常规打印（系统打印面板）与简单打印（自建面板 + 手动双面队列）。
// 打印面板必须在 UIKit 层呈现，所以统一在这里找顶层 ViewController。

import UIKit
import NetworkExtension
import Network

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

    // MARK: - 最近使用的打印机

    private static let lastPrinterKey = "da.print.lastPrinter"
    private static let printersByPlaceKey = "da.print.printersByPlace"

    /// 当前连接的 Wi-Fi 名称，当作「地点」标识。
    /// 需要 Access WiFi Information 能力（entitlements）和定位权限；任一不满足时返回 nil，
    /// 此时打印记忆退回到「上次使用的那台」，不影响功能。
    static func currentWiFiName() async -> String? {
        do {
            if let net = try await NEHotspotNetwork.fetchCurrent(), !net.ssid.isEmpty {
                return net.ssid
            }
        } catch {
            NSLog("DAPRINT wifi name unavailable: \(error.localizedDescription)")
        }
        return nil
    }

    private static func printerRecord(_ printer: UIPrinter) -> [String: String] {
        ["url": printer.url.absoluteString, "name": printer.displayName]
    }

    private static func printer(from record: [String: String]) -> UIPrinter? {
        guard let raw = record["url"], let url = URL(string: raw) else { return nil }
        let p = UIPrinter(url: url)
        return p
    }

    /// 取回这台打印机上次用的机器和名字：先按当前 Wi-Fi 找，找不到再退回上次用的。
    /// 名字要单独带回来——`UIPrinter(url:)` 重建出来的对象 `displayName` 可能是空的。
    static func recalledPrinter(forPlace place: String?) -> (printer: UIPrinter, name: String)? {
        let defaults = UserDefaults.standard
        if let place, !place.isEmpty,
           let map = defaults.dictionary(forKey: printersByPlaceKey) as? [String: [String: String]],
           let record = map[place], let p = printer(from: record) {
            let n = record["name"] ?? ""
            return (p, n.isEmpty ? p.displayName : n)
        }
        if let record = defaults.dictionary(forKey: lastPrinterKey) as? [String: String],
           let p = printer(from: record) {
            let n = record["name"] ?? ""
            return (p, n.isEmpty ? p.displayName : n)
        }
        return nil
    }

    /// 打印成功后调用：记住这台打印机，并按 Wi-Fi 地点归档。
    static func remember(_ printer: UIPrinter, place: String?) {
        let defaults = UserDefaults.standard
        let record = printerRecord(printer)
        defaults.set(record, forKey: lastPrinterKey)
        guard let place, !place.isEmpty else { return }
        var map = defaults.dictionary(forKey: printersByPlaceKey) as? [String: [String: String]] ?? [:]
        map[place] = record
        defaults.set(map, forKey: printersByPlaceKey)
    }

    // MARK: - 打印机在线探测

    private static var probes: [PrinterProbe] = []

    /// 判断打印机现在能不能在局域网里看到：Bonjour 找服务 + contactPrinter 兜底，谁先有结论用谁。
    static func checkReachable(
        _ printer: UIPrinter,
        displayName: String,
        completion: @escaping (Bool) -> Void
    ) {
        let id = UUID()
        let probe = PrinterProbe(id: id, printer: printer, displayName: displayName) { ok in
            probes.removeAll { $0.id == id }
            completion(ok)
        }
        probes.append(probe)
        probe.start()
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




/// 打印机在线探测：Bonjour + contactPrinter 双路，谁先有结论用谁。
@MainActor
final class PrinterProbe {
    let id: UUID
    private let printer: UIPrinter
    private let displayName: String
    private let completion: (Bool) -> Void
    private var browsers: [NWBrowser] = []
    private var timeoutItem: DispatchWorkItem?
    private var finished = false

    init(id: UUID, printer: UIPrinter, displayName: String, completion: @escaping (Bool) -> Void) {
        self.id = id
        self.printer = printer
        self.displayName = displayName
        self.completion = completion
    }

    func start() {
        let url = printer.url
        let rawHost = (url.host ?? "").removingPercentEncoding ?? ""
        var lowered = rawHost.lowercased()
        if lowered.hasSuffix(".") { lowered.removeLast() }
        if lowered.hasSuffix(".local") {
            // 局域网 AirPrint：以 Bonjour 能否搜到为准（contactPrinter 离线时会误报 true）
            startBonjour()
        } else {
            probeWithContact()
        }
    }

    private func probeWithContact() {
        printer.contactPrinter { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                self.finish(ok)
            }
        }
        scheduleTimeout(4.0)
    }

    private func scheduleTimeout(_ seconds: Double) {
        guard !finished else { return }
        timeoutItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.finished else { return }
                self.finish(false)
            }
        }
        timeoutItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func startBonjour() {
        let rawHost = (printer.url.host ?? "").removingPercentEncoding ?? ""
        let trimmed = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        let firstDot = trimmed.firstIndex(of: ".")
        let serviceName = firstDot.map { String(trimmed[..<$0]) } ?? trimmed
        let names = Set([serviceName, displayName].map { $0.lowercased() }.filter { !$0.isEmpty })

        for type in ["_ipp._tcp", "_ipps._tcp"] {
            let b = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
            b.stateUpdateHandler = { state in
            }
            b.browseResultsChangedHandler = { [weak self] results, _ in
                var found = false
                for result in results {
                    if case let .service(name, _, _, _) = result.endpoint {
                        if names.contains(name.lowercased()) { found = true }
                    }
                }
                if found {
                    DispatchQueue.main.async {
                        guard let self, !self.finished else { return }
                        self.finish(true)
                    }
                }
            }
            browsers.append(b)
            b.start(queue: .global(qos: .userInitiated))
        }
        scheduleTimeout(2.5)
    }

    private func finish(_ online: Bool) {
        guard !finished else { return }
        finished = true
        timeoutItem?.cancel()
        browsers.forEach { $0.cancel() }
        browsers.removeAll()
        completion(online)
    }
}


