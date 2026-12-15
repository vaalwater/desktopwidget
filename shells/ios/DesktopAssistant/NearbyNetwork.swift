import Combine
import Foundation
import Network

/// 网上邻居只看 Wi-Fi：蜂窝、本机热点都不算「连着 Wi-Fi」，因为发现走的是局域网广播。
@MainActor
final class NetworkStatus: ObservableObject {
    static let shared = NetworkStatus()

    @Published private(set) var wifiConnected = true
    /// 第一次网络状态回来之前不当成「无 Wi-Fi」，避免进页面闪一下红字。
    @Published private(set) var checked = false

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.ziwoo.docklet.network")

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let onWifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            Task { @MainActor in
                guard let self else { return }
                self.checked = true
                if self.wifiConnected != onWifi { self.wifiConnected = onWifi }
            }
        }
        monitor.start(queue: queue)
    }
}

/// 无路由器直连（AWDL / Network framework）的总开关：默认关闭，只影响本机 UI 是否放行。
@MainActor
final class DirectLink: ObservableObject {
    static let shared = DirectLink()

    private static let enabledKey = "daDirectLinkEnabled"

    @Published private(set) var enabled: Bool

    private var wifiWatch: AnyCancellable?

    private init() {
        // 启动一律关闭：直连是「临时无网」的手动开关，不跨启动沿用。
        enabled = false
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        // 连回 Wi-Fi 就自动关掉直连：下次断网仍然由用户手动打开，不会自己进入直连模式。
        wifiWatch = NetworkStatus.shared.$wifiConnected
            .removeDuplicates()
            .sink { [weak self] onWifi in
                guard let self, onWifi, self.enabled else { return }
                self.setEnabled(false)
            }
    }

    func setEnabled(_ on: Bool) {
        guard enabled != on else { return }
        enabled = on
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        NotificationCenter.default.post(name: .daDirectLinkChanged, object: nil)
    }
}


extension Notification.Name {
    /// 无路由器直连开关变化：传输层据此起停 NWListener/NWBrowser。
    static let daDirectLinkChanged = Notification.Name("daDirectLinkChanged")
}
