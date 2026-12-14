import SwiftUI
import UIKit

/// 方向锁：只有斗地主牌桌点开横屏按钮时才允许横屏，别的页面一律竖屏。
/// 之前只改了 Info.plist，退出牌桌后系统还跟着手机姿态转，回不来。
enum AppOrientation {
    static var landscape = false
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        AppOrientation.landscape ? .landscapeRight : .portrait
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