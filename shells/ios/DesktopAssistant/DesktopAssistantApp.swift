import SwiftUI

@main
struct DesktopAssistantApp: App {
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
        }
        .onChange(of: scenePhase) { _, phase in
            // 后台/锁屏：场景停刷、轮询停摆；回来再恢复。
            EnvEngine.shared.setAppActive(phase == .active)
            if phase == .active {
                store.announce()
                store.refresh()
            }
        }
    }
}