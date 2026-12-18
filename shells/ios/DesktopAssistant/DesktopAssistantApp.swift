import SwiftUI
import UIKit
import UserNotifications

/// 方向锁：只有斗地主牌桌点开横屏按钮时才允许横屏，别的页面一律竖屏。
/// 之前只改了 Info.plist，退出牌桌后系统还跟着手机姿态转，回不来。
enum AppOrientation {
    static var landscape = false
}

extension Notification.Name {
    /// 点了「备忘提醒」通知：object 是要打开的备忘 id。
    static let ledgerOpenRequested = Notification.Name("da.ledger.openRequested")
}

/// 「点通知要落到那本备忘」的传递箱。
///
/// 通知点击可能发生在冷启动（窗口还没建）、也可能发生在别的标签页上，
/// 所以不直接调用视图：先把 id 放这儿，谁准备好了谁取。
///
/// 注意这里**不能用 @Published**：视图渲染过程中取走 id 会再触发一次
/// 发布，渲染又回头取，主线程就死在渲染循环里（点「备忘」整页白屏）。
/// 用一次性通知广播，取走时不再产生任何状态变化。
final class LedgerOpenBus {
    static let shared = LedgerOpenBus()

    private var pending: String?

    func request(_ id: String) {
        pending = id
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .ledgerOpenRequested, object: id)
        }
    }

    func consume() -> String? {
        let id = pending
        pending = nil
        return id
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        AppOrientation.landscape ? .landscapeRight : .portrait
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    /// App 在前台也把横幅显示出来，不然提醒等于没提醒。
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    /// 点通知：带着备忘 id 回到那一本。
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let ledger = response.notification.request.content.userInfo["ledger"] as? String,
           !ledger.isEmpty {
            LedgerOpenBus.shared.request(ledger)
        }
        completionHandler()
    }
}

@main
struct DesktopAssistantApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = TransferStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 锁屏播放需要 .playback 会话；只设类别，首次播放时才激活。
        NowPlayingBridge.shared.prepare()
        // Jamendo 的 client id 由 Info.plist 注入，Rust 侧从环境变量读取。
        if let id = Bundle.main.object(forInfoDictionaryKey: "DAJamendoClientID") as? String, !id.isEmpty {
            setenv("DA_JAMENDO_CLIENT_ID", id, 1)
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .tint(Color(red: 0.16, green: 0.58, blue: 0.40))
                // 挂在 Scene 上比挂在内层 View 稳：冷启动被「用其它方式打开」拉起时也不会丢。
                .onOpenURL { url in
                    ExternalOpenBus.shared.deliver(url)
                }
                // 冷启动时 scenePhase 未必会发一次 active，这里兜一手。
                .onAppear {
                    KeepAwake.refresh()
                }
                // 专业版：开始监听交易，并顺手对一次权益（离线也不会降级）。
                .task {
                    ProStore.shared.start()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // 后台/锁屏：场景停刷、轮询停摆；回来再恢复。
            EnvEngine.shared.setAppActive(phase == .active)
            // 前台常亮：传文件、等对端连接时锁屏会断掉会话；设置里可以关。
            KeepAwake.refresh()
            if phase == .active {
                store.appDidBecomeActive()
                store.announce()
                store.refresh()
            } else if phase == .background {
                // 正在传文件时申请几十秒收尾时间，让当前文件尽量落盘。
                store.appDidEnterBackground()
            }
        }
    }
}