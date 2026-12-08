import SwiftUI

@main
struct DesktopAssistantApp: App {
    @StateObject private var store = TransferStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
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
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                store.announce()
                store.refresh()
            }
        }
    }
}