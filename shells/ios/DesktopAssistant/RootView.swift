import SwiftUI
import UIKit

struct RootView: View {
    @EnvironmentObject private var store: TransferStore
    @ObservedObject private var env = EnvEngine.shared
    @State private var tab: MainTab = .environment
    @ObservedObject private var ledgerUnread = LedgerUnreadStore.shared
    @State private var showNameSetup = false
    @State private var showAudioSettings = false
    @State private var showMusicSettings = false
    // 外部 App 交进来的文件：入库后直接进「助手」会话，失败才提示。
    @State private var externalNotice: ExternalNotice?
    /// 会话页统一由根视图弹出：外部文件入库、转发成功都走这里。
    @State private var chatPeer: Peer?
    @ObservedObject private var chatRouter = ChatRouter.shared
    @State private var externalAction: FileActionSheet?

    /// 外部打开统一入口：入库 → 切到文件页 → 弹提示。
    /// 冷启动时 URL 会在视图挂载前到达，@State 这时改了会被初始值覆盖，
    /// 所以入库照常同步做，跳转和提示放到下一轮 runloop。
    private func handleExternal(_ urls: [URL]) {
        let result = ExternalFileIntake.accept(urls, store: store)
        DispatchQueue.main.async {
            if result.first != nil {
                // 分享进来的文件直接进「助手」对话，不再绕到文件页。
                chatPeer = ExternalFileIntake.assistantPeer(in: store)
            } else if let error = result.error {
                externalNotice = .failed(error)
            }
        }
    }

    private var totalPending: Int {
        store.snapshot.peers.reduce(0) { $0 + store.snapshot.pendingSendCount(for: $1.id) }
    }

    var body: some View {
        ZStack {
            SceneShellView()
                .ignoresSafeArea()
                // 不要对活着的 CAMetalLayer 做全屏 blur：冻结后仍会每帧参与合成，
                // 是切 tab 卡顿的主因之一。非环境页只压暗，不再做滤镜。
                .opacity(tab == .environment ? 1 : 0.72)
                .allowsHitTesting(tab == .environment)

            // 压一层暗色，保证玻璃卡片和文字在亮场景上也读得清。
            LinearGradient(
                colors: [.black.opacity(tab == .environment ? 0.10 : 0.46),
                         .black.opacity(tab == .environment ? 0.30 : 0.62)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            Group {
                switch tab {
                case .environment:
                    EnvironmentView(
                        showAudioSettings: $showAudioSettings,
                        showMusicSettings: $showMusicSettings,
                        onOpenSettings: { tab = .settings }
                    )
                case .network:
                    NearbyView()
                case .files:
                    FilesView()
                case .ledger:
                    LedgerListView()
                case .settings:
                    SettingsView(onDone: { tab = .environment })
                }
            }
            .padding(.bottom, 70)

            VStack {
                Spacer()
                MainTabBar(
                    selection: $tab,
                    networkBadge: store.unreadFiles + store.totalUnreadChat,
                    fileBadge: 0,
                    ledgerBadge: ledgerUnread.count
                )
            }
        }
        // 点提醒通知：先切到「备忘」标签，具体落到哪一本由列表页去取。
        .onReceive(NotificationCenter.default.publisher(for: .ledgerOpenRequested)) { _ in
            tab = .ledger
        }
        .onReceive(ExternalOpenBus.shared.$urls) { urls in
            guard !urls.isEmpty else { return }
            ExternalOpenBus.shared.consume()
            handleExternal(urls)
        }
        .fileActionSheets($externalAction)
        .alert(item: $externalNotice) { notice in
            switch notice {
            case .saved(let url):
                return Alert(
                    title: Text("已收到外部文件"),
                    message: Text("已保存为「\(url.lastPathComponent)」，在文件页可以拆分、解压、打印或转发。"),
                    primaryButton: .default(Text("去文件页")) {
                        tab = .files
                    },
                    secondaryButton: .cancel(Text("好"))
                )
            case .failed(let reason):
                return Alert(
                    title: Text("无法打开文件"),
                    message: Text(reason),
                    dismissButton: .cancel(Text("好"))
                )
            }
        }
        .fullScreenCover(item: $chatPeer) { peer in
            NavigationStack {
                ChatView(peer: peer)
            }
        }
        // 转发成功后跳会话：切到「网邻」再弹会话页，关掉会话就落在设备列表。
        .onReceive(chatRouter.$peer) { peer in
            guard let peer else { return }
            tab = .network
            chatPeer = peer
            chatRouter.consume()
        }
        .onReceive(chatRouter.$dismissToken) { _ in
            chatPeer = nil
        }
        // 备忘里点了非图片引用：跳到「文件」页去找它。
        .onReceive(LedgerFileOpenBus.shared.$path) { path in
            guard path != nil else { return }
            tab = .files
            LedgerFileOpenBus.shared.path = nil
        }
        .sheet(isPresented: $showAudioSettings) { AudioSettingsView().environmentObject(store) }
        .sheet(isPresented: $showMusicSettings) { MusicSettingsView() }
        .fullScreenCover(isPresented: $showNameSetup) {
            NavigationStack {
                DeviceNameView(firstLaunch: true, initialName: store.deviceName)
            }
            .environmentObject(store)
        }
        .onAppear {
            // 早一步把玩法配置目录告诉内核：聚会页读列表时根目录必须已经设好。
            _ = ConfigUpdater.shared
            env.setTabActive(tab == .environment)
            LedgerUnreadStore.shared.bind(store)
            // 备忘「提醒」到点：授权 + 补发关着机错过的那些。
            LedgerReminders.start()
            // 冷启动时 openURL 可能早于 .onReceive 订阅，补取一次。
            if let urls = ExternalOpenBus.shared.take() {
                handleExternal(urls)
            }
            #if DEBUG
            let skipName = ProcessInfo.processInfo.environment["DA_IOS_SKIP_NAME_SETUP"] == "1"
            #else
            let skipName = false
            #endif
            if !skipName && store.needsNameSetup {
                showNameSetup = true
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DA_IOS_OPEN_ASSISTANT"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    chatPeer = ExternalFileIntake.assistantPeer(in: store)
                }
            }
            if let raw = ProcessInfo.processInfo.environment["DA_IOS_TAB"],
               let wanted = MainTab(rawValue: raw) {
                tab = wanted
            }
            // 调试钩子：DA_IOS_OPEN_EXTERNAL_FILE=/path 模拟「用其它方式打开」。
            if let path = ProcessInfo.processInfo.environment["DA_IOS_OPEN_EXTERNAL_FILE"], !path.isEmpty {
                let src = URL(fileURLWithPath: path)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    handleExternal([src])
                }
            }
            if ProcessInfo.processInfo.environment["DA_IOS_AUDIO_SETTINGS"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { showAudioSettings = true }
            }
            #endif
        }
        .onChange(of: tab) {
            env.setTabActive(tab == .environment)
            // 省电档关了自动同步，进消息/文件页时补刷一次，免得看到的是旧数据。
            if tab != .environment { store.refresh() }
        }
        .onChange(of: showAudioSettings) { _, open in
            env.setOverlay("audio-settings", active: open)
        }
        .onChange(of: showMusicSettings) { _, open in
            env.setOverlay("music-settings", active: open)
        }
        .alert(env.musicAlert?.contains("试用") == true ? "Jamendo 试用已结束" : "Jamendo 播放失败",
               isPresented: Binding(get: { env.musicAlert != nil },
                                    set: { if !$0 { env.musicAlert = nil } })) {
            if env.musicAlert?.contains("试用") == true {
                Button("去设置") { env.musicAlert = nil; tab = .settings }
            }
            Button("好", role: .cancel) { env.musicAlert = nil }
        } message: {
            Text(env.musicAlert ?? "")
        }
        .tint(Color(red: 0.16, green: 0.58, blue: 0.40))
        .preferredColorScheme(.dark)
    }
}

enum MainTab: String, CaseIterable, Identifiable {
    case environment, network, files, ledger, settings
    var id: String { rawValue }

    var title: String {
        switch self {
        case .environment: return "环境"
        case .network: return "网邻"
        case .files: return "文件"
        case .ledger: return "备忘"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .environment: return "leaf.fill"
        case .network: return "dot.radiowaves.left.and.right"
        case .files: return "folder.fill"
        case .ledger: return "tablecells"
        case .settings: return "gearshape.fill"
        }
    }
}

struct MainTabBar: View {
    @Binding var selection: MainTab
    var networkBadge: Int = 0
    var fileBadge: Int = 0
    var ledgerBadge: Int = 0

    var body: some View {
        HStack(spacing: 0) {
            ForEach(MainTab.allCases) { tab in
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { selection = tab }
                } label: {
                    VStack(spacing: 4) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 19, weight: .semibold))
                                .frame(width: 30, height: 22)
                            if let badge = badge(for: tab), badge > 0 {
                                Text(badge > 99 ? "99+" : "\(badge)")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(.red, in: Capsule())
                                    .offset(x: 10, y: -6)
                            }
                        }
                        Text(tab.title)
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(selection == tab ? Color.white : Color.white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 6)
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
        )
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }

    private func badge(for tab: MainTab) -> Int? {
        switch tab {
        case .network: return networkBadge
        case .files: return fileBadge
        case .ledger: return ledgerBadge
        default: return nil
        }
    }
}

// MARK: - 环境页

struct EnvironmentView: View {
    @EnvironmentObject private var store: TransferStore
    @ObservedObject private var env = EnvEngine.shared
    @Binding var showAudioSettings: Bool
    @Binding var showMusicSettings: Bool
    var onOpenSettings: () -> Void

    @State private var audioExpanded = false
    @State private var showCloudMap = false
    @State private var showLocationAlert = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    // 未授权：这一下只负责弹系统定位授权，不叠加 sheet，避免授权框被盖住。
                    // 已拒绝：iOS 不会再弹，直接引导到系统设置。
                    switch WeatherService.shared.gate {
                    case .prompt:
                        WeatherService.shared.requestPreciseLocation()
                    case .settings:
                        showLocationAlert = true
                    case .ready:
                        if env.showCloudMap {
                            showCloudMap = true
                        } else {
                            WeatherService.shared.refresh(force: true)
                        }
                    }
                } label: {
                    weatherCard
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看云图")

                Spacer(minLength: 6)

                Button {
                    env.toggleMuted()
                } label: {
                    Image(systemName: env.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(env.isMuted ? Color.white.opacity(0.5) : .white)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)

            // 天气下面：默认缩成左侧两颗小圆钮，点一下展开音效 / 音乐面板。
            HStack(spacing: 8) {
                if audioExpanded {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { audioExpanded = false }
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { audioExpanded = true }
                    } label: {
                        HStack(spacing: 0) {
                            Group {
                                if env.musicBusy {
                                    ProgressView().scaleEffect(0.68)
                                } else {
                                    Image(systemName: env.musicPlaying ? "pause.fill" : "music.note")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                            }
                            .frame(width: 34, height: 34)
                            Rectangle()
                                .fill(Color.white.opacity(0.18))
                                .frame(width: 0.5, height: 16)
                            Image(systemName: env.isMuted ? "speaker.slash.fill" : "water.waves")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 34, height: 34)
                        }
                        .foregroundStyle(.white.opacity(0.9))
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(
                            Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                        )
                    }
                    .accessibilityLabel("展开音效和音乐")
                }

                if audioExpanded {
                    Text("音效与音乐")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                }

                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)

            if audioExpanded {
                VStack(spacing: 10) {
                    if env.musicAvailable {
                        musicCard
                    } else {
                        Button(action: onOpenSettings) {
                            HStack(spacing: 10) {
                                Image(systemName: "music.note.list")
                                    .font(.system(size: 16, weight: .semibold))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("音乐组件未启用")
                                        .font(.system(size: 13, weight: .semibold))
                                    Text("到设置里填写 Jamendo Key 并启用")
                                        .font(.system(size: 11))
                                        .opacity(0.65)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .opacity(0.5)
                            }
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    audioCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Spacer()
        }
        .sheet(isPresented: $showCloudMap) {
            CloudMapSheet()
        }
        .onChange(of: showCloudMap) { _, open in
            env.setOverlay("cloud-map", active: open)
        }
        .onDisappear {
            env.setOverlay("cloud-map", active: false)
        }
        .alert("定位不可用", isPresented: $showLocationAlert) {
            Button("去设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("系统定位服务未开启，或「仔坞」的定位权限已关闭。请到 设置 → 隐私与安全性 → 定位服务 中允许使用位置。")
        }
        .onAppear {
            #if DEBUG
            let env = ProcessInfo.processInfo.environment
            if env["DA_IOS_AUDIO_OPEN"] == "1" { audioExpanded = true }
            if env["DA_IOS_CLOUD_OPEN"] == "1" { showCloudMap = true }
            #endif
        }
    }

    private var weatherCard: some View {
        HStack(spacing: 10) {
            Image(systemName: env.weatherIcon)
                .font(.system(size: 22, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(env.placeName.isEmpty ? env.weatherText : "\(env.placeName) · \(env.weatherText)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1)
                Text(env.temperature)
                    .font(.system(size: 30, weight: .light, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
            }

            if !env.weatherDetail.isEmpty && env.weatherDetail != env.placeName {
                Text(env.weatherDetail)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(2)
                    .frame(width: 54, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
        )
    }

    private var musicCard: some View {
        HStack(spacing: 12) {
            Button {
                env.toggleMusic()
            } label: {
                ZStack {
                    Circle()
                        .fill(.white)
                        .frame(width: 42, height: 42)
                    if env.musicBusy {
                        // 加载中：转圈替代图标，明确“已经收到点击，正在取歌”。
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.black)
                    } else {
                        Image(systemName: env.musicPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(.black)
                    }
                }
            }
            .disabled(env.musicBusy)

            VStack(alignment: .leading, spacing: 2) {
                Text(env.musicBusy
                     ? (env.trackTitle.isEmpty ? "正在加载…" : "正在切换…")
                     : (env.trackTitle.isEmpty ? "听点什么" : env.trackTitle))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(env.trackArtist.isEmpty ? (env.musicError.isEmpty ? "Jamendo 环境音乐" : env.musicError) : env.trackArtist)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button { env.prevTrack() } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(env.musicBusy ? 0.35 : 0.9))
                    .frame(width: 28, height: 28)
            }
            .disabled(env.musicBusy)
            Button { env.nextTrack() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(env.musicBusy ? 0.35 : 0.9))
                    .frame(width: 28, height: 28)
            }
            .disabled(env.musicBusy)
            Button { showMusicSettings = true } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 28, height: 28)
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
        )
    }

    private var audioCard: some View {
        HStack(spacing: 12) {
            Button {
                showAudioSettings = true
            } label: {
                Image(systemName: "water.waves")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 30)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("环境音效")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Text("\(Int(env.ambienceVolume * 100))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.55))
                }
                Slider(value: Binding(
                    get: { env.ambienceVolume },
                    set: { env.setAmbienceVolume($0) }
                ), in: 0...1)
                .tint(.white)
                .disabled(env.isMuted)
                .opacity(env.isMuted ? 0.4 : 1)
            }

            VStack(spacing: 6) {
                Button {
                    env.toggleMuted()
                } label: {
                    Text(env.isMuted ? "已静音" : "静音")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.white.opacity(env.isMuted ? 0.24 : 0.12), in: Capsule())
                }
                Button {
                    showAudioSettings = true
                } label: {
                    Text("自定义")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.white.opacity(0.10), in: Capsule())
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
        )
    }
}

struct AudioSettingsView: View {
    @EnvironmentObject private var store: TransferStore
    @ObservedObject private var env = EnvEngine.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("静音", isOn: Binding(
                        get: { env.isMuted },
                        set: { env.setMuted($0) }
                    ))
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("环境音效")
                            Spacer()
                            Text("\(Int(env.ambienceVolume * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: Binding(
                            get: { env.ambienceVolume },
                            set: { env.setAmbienceVolume($0) }
                        ), in: 0...1)
                    }
                } header: {
                    Text("环境音效")
                } footer: {
                    Text("湖、海、沙漠、小岛、乡村、城市各有自己的背景声，会随天气叠加雨声、雷声和风声。")
                }

                Section {
                    Toggle("启用", isOn: Binding(
                        get: { env.customAudioEnabled },
                        set: { env.setCustomAudioEnabled($0) }
                    ))
                    if env.customAudioEnabled {
                        ForEach(0..<EnvEngine.weatherSoundNames.count, id: \.self) { index in
                            weatherSoundRow(index)
                        }
                    }
                } header: {
                    Text("自定义音效")
                } footer: {
                    Text(env.customAudioEnabled
                         ? "和桌面版一致：弱 / 中 / 强分别对应 35% / 65% / 100%；间隔为 0 时无缝循环。"
                         : "打开后按天气叠加雨声、风声、雷声等分层音效；关闭时只保留当前景色的环境底噪。")
                }
            }
            .navigationTitle("环境音效")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .environmentObject(store)
    }

    private func weatherSoundRow(_ index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(EnvEngine.weatherSoundNames[index])
                Spacer()
                Picker("档位", selection: Binding(
                    get: { env.weatherLevels[index] },
                    set: { env.setWeatherLevel(index: index, level: $0) }
                )) {
                    ForEach(0..<4, id: \.self) { level in
                        Text(EnvEngine.weatherLevelNames[level]).tag(level)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 168)
                .labelsHidden()
            }

            HStack(spacing: 4) {
                Text("间隔")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .leading)
                ForEach(EnvEngine.weatherIntervalOptions, id: \.self) { seconds in
                    intervalBlock(index: index, seconds: seconds)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func intervalBlock(index: Int, seconds: Int) -> some View {
        let selected = env.weatherIntervals[index] == seconds
        return Button {
            env.setWeatherInterval(index: index, seconds: seconds)
        } label: {
            Text(seconds == 0 ? "循环" : "\(seconds)")
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.black : Color.primary.opacity(0.72))
                .frame(width: seconds == 0 ? 38 : 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? Color.green.opacity(0.85) : Color.primary.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
    }
}

struct MusicSettingsView: View {
    @ObservedObject private var env = EnvEngine.shared
    @Environment(\.dismiss) private var dismiss

    private let moods = ["随机", "安静", "明亮", "夜晚", "专注"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("音量")
                            Spacer()
                            Text("\(Int(env.musicVolume * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: Binding(
                            get: { env.musicVolume },
                            set: { env.setMusicVolume($0) }
                        ), in: 0...1)
                    }
                    Toggle("单曲循环", isOn: Binding(
                        get: { env.repeatOne },
                        set: { env.setRepeatOne($0) }
                    ))
                    Toggle(isOn: Binding(
                        get: { env.musicHiFi },
                        set: { env.setMusicHiFi($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("高清音质")
                            Text("192kbps。关闭时 96kbps，更省流量、加载更快；切换在下一首生效。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("播放")
                }

                Section {
                    Picker("氛围", selection: Binding(
                        get: { env.musicMood },
                        set: { env.setMood($0) }
                    )) {
                        ForEach(Array(moods.enumerated()), id: \.offset) { index, name in
                            Text(name).tag(index)
                        }
                    }
                } header: {
                    Text("氛围")
                } footer: {
                    Text("Jamendo 曲库会按当前天气和氛围挑选环境音乐。")
                }
            }
            .navigationTitle("音乐")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 网邻

struct NearbyView: View {
    @EnvironmentObject private var store: TransferStore
    @ObservedObject private var partyGame = GameStore.shared

    @State private var selectedPeer: Peer?
    @State private var showScanner = false
    @ObservedObject private var party = PartyRouter.shared
    @State private var isProbing = false
    /// 侧滑删除设备前的确认：会连这台设备的消息一起删，得说清楚。
    @State private var deletingPeer: Peer?
    /// 侧滑「分组」：弹一个小的分组选择面板。
    @State private var groupingPeer: Peer?
    /// 侧滑「备注」：直接键盘输入。
    @State private var notingPeer: Peer?
    @State private var noteDraft = ""
    /// 改分组/备注失败时的短提示（比如设备还没配对）。
    @State private var hint: String?
    @ObservedObject private var net = NetworkStatus.shared
    @ObservedObject private var direct = DirectLink.shared

    /// 没 Wi-Fi、又没开直连：页面只说「无 Wi-Fi」，不铺设备列表也不放扫描。
    private var noWiFi: Bool { !net.wifiConnected && !direct.enabled }

    /// 顶上一闪而过的短提示，2 秒后自己消失。
    private func showHint(_ text: String) {
        hint = text
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if hint == text { hint = nil }
        }
    }

    /// 分组面板里列出来的候选：常驻的三档 + 实际用过的其它分组。
    private var knownGroups: [String] {
        let fixed = ["家", "单位", "学校"]
        let used = Set(store.snapshot.peers.map(\.displayGroup))
            .subtracting(["未分组"])
            .subtracting(fixed)
            .sorted { $0.localizedCompare($1) == .orderedAscending }
        return fixed + used
    }

    /// 手工探活：给记得地址的设备各发一个发现包，等一秒再拉快照。
    private func probePeers() {
        guard !isProbing, !noWiFi else { return }
        isProbing = true
        store.announce()
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            store.announce()
            try? await Task.sleep(nanoseconds: 800_000_000)
            await MainActor.run {
                store.refresh()
                isProbing = false
            }
        }
    }


    @ViewBuilder
    private var headerButtons: some View {
        Button(action: probePeers) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .rotationEffect(.degrees(isProbing ? 360 : 0))
                .animation(isProbing ? .linear(duration: 0.7).repeatForever(autoreverses: false) : .default,
                           value: isProbing)
        }
        .accessibilityLabel("刷新在线状态")
        .padding(.trailing, 8)
        Button { PartyRouter.shared.open() } label: {
            Image(systemName: "person.3.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("局域网聚会")
        .disabled(noWiFi)
        .opacity(noWiFi ? 0.5 : 1)
        .padding(.trailing, 8)
        Button { showScanner = true } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("添加设备")
        .disabled(noWiFi)
        .opacity(noWiFi ? 0.5 : 1)
    }

    private var tableSubtitle: String {
        var parts: [String] = []
        if let g = partyGame.game?.name { parts.append(g) }
        if !partyGame.code.isEmpty { parts.append("房间 \(partyGame.code)") }
        if partyGame.isPaused {
            let names = partyGame.pausedSeats.compactMap { seat in
                partyGame.seats.first(where: { $0.seat == seat })?.name
            }
            parts.append(names.isEmpty ? "已暂停" : "\(names.joined(separator: "、")) 暂停中")
        } else if partyGame.playing {
            parts.append("聚会中")
        } else {
            parts.append("在等人")
        }
        return parts.joined(separator: " · ")
    }

    private var addedPeers: [Peer] {
        store.snapshot.peers.filter(\.trusted)
    }

    private var groupedPeers: [(String, [Peer])] {
        let groups = Dictionary(grouping: addedPeers, by: \.displayGroup)
        let preferred = ["家", "单位", "学校", "未分组"]
        return groups.keys.sorted { a, b in
            let ia = preferred.firstIndex(of: a) ?? preferred.count
            let ib = preferred.firstIndex(of: b) ?? preferred.count
            if ia != ib { return ia < ib }
            return a.localizedCompare(b) == .orderedAscending
        }.map { ($0, groups[$0] ?? []) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                Text("网邻")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                headerButtons
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 8)

            // 人还在房间里（比如刚按了暂停去看消息）：一条横幅点回去接着玩。
            if partyGame.inRoom {
                Button { PartyRouter.shared.showGame = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "table.furniture.fill")
                            .font(.system(size: 16, weight: .semibold))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("回到房间")
                                .font(.system(size: 15, weight: .semibold))
                            Text(tableSubtitle)
                                .font(.system(size: 11))
                                .opacity(0.75)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .opacity(0.6)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(hex: 0x2F6E8E).opacity(0.35), in: RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            // 无 Wi-Fi 时不再整页替换：开关做成横幅挂在列表上方，设备列表照常显示。
            if !net.wifiConnected {
                noWiFiBanner
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
            }
            Group {
                if addedPeers.isEmpty {
                    emptyState
                } else {
                    List {
                        ForEach(groupedPeers, id: \.0) { group, peers in
                            Section {
                                ForEach(peers) { peer in
                                    peerRow(peer)
                                        .listRowBackground(Color.white.opacity(0.10))
                                }
                            } header: {
                                Text(group)
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .sheet(item: $groupingPeer) { peer in
                        GroupPickerSheet(peer: peer, groups: knownGroups) { group in
                            let ok = store.setGroup(group, for: peer)
                            groupingPeer = nil
                            if !ok { showHint("这台设备还没配对，改不了分组") }
                        }
                        .presentationDetents([.medium, .large])
                    }
                    .alert("备注", isPresented: Binding(
                        get: { notingPeer != nil },
                        set: { if !$0 { notingPeer = nil } }
                    ), presenting: notingPeer) { peer in
                        TextField("比如：客厅那台", text: $noteDraft)
                        Button("保存") {
                            let ok = store.setNote(noteDraft, for: peer)
                            notingPeer = nil
                            if !ok { showHint("这台设备还没配对，改不了备注") }
                        }
                        Button("取消", role: .cancel) { notingPeer = nil }
                    } message: { peer in
                        Text("只在本机显示，不会发给「\(peer.name)」。留空即清除。")
                    }
                }
            }
        }
        .background(Color.clear)
        .overlay(alignment: .top) {
            if let hint {
                Text(hint)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: hint)
        .fullScreenCover(item: $selectedPeer) { peer in
            NavigationStack {
                ChatView(peer: peer)
            }
        }
        .fullScreenCover(isPresented: $party.showGame) {
            GameRoomView().environmentObject(store)
        }
        // 聊天里点了邀请：等聊天页收起再开聚会页，不然两个 cover 会互相顶掉。
        .onChange(of: selectedPeer) { _, peer in
            if peer == nil { PartyRouter.shared.openIfPending() }
        }
        // 转发成功后要换会话：先把这里自己弹的聊天页收起，再交给根视图开新的。
        .onReceive(ChatRouter.shared.$dismissToken) { _ in
            if selectedPeer != nil { selectedPeer = nil }
        }
        .sheet(isPresented: $showScanner) {
            ScanNearbyView { added in
                showScanner = false
                if added.isOnline {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                        selectedPeer = added
                    }
                }
            }
            .environmentObject(store)
        }
        .onChange(of: store.snapshot.peers) {
            maybeOpenDebug()
        }
        .alert("删除设备？", isPresented: Binding(
            get: { deletingPeer != nil },
            set: { if !$0 { deletingPeer = nil } }
        )) {
            Button("删除", role: .destructive) {
                if let peer = deletingPeer {
                    store.forget(peer)
                    if selectedPeer?.id == peer.id { selectedPeer = nil }
                }
                deletingPeer = nil
            }
            Button("取消", role: .cancel) { deletingPeer = nil }
        } message: {
            Text("「\(deletingPeer?.name ?? "")」的消息记录会一起删除，已收藏的不受影响；原件在接收目录里的也会删掉。")
        }
        .onAppear { maybeOpenDebug() }
    }

    private func maybeOpenDebug() {
        #if DEBUG
        if selectedPeer == nil,
           let name = ProcessInfo.processInfo.environment["DA_IOS_OPEN_PEER"],
           let peer = store.snapshot.peers.first(where: { $0.name == name }) {
            selectedPeer = peer
        }
        if !showScanner,
           ProcessInfo.processInfo.environment["DA_IOS_OPEN_SCAN"] == "1" {
            showScanner = true
        }
        #endif
    }

    @ViewBuilder
    private func peerRow(_ peer: Peer) -> some View {
        Button {
            selectedPeer = peer
        } label: {
            PeerRow(
                peer: peer,
                pendingSend: store.snapshot.pendingSendCount(for: peer.id),
                pendingReceive: store.snapshot.pendingReceiveCount(for: peer.id),
                unread: store.unreadChat[peer.id] ?? 0
            )
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deletingPeer = peer
            } label: {
                Label("删除", systemImage: "trash")
            }
            // 侧滑从右往左排：最先是「删除」，再往里才是分组和备注。
            Button {
                noteDraft = peer.note
                notingPeer = peer
            } label: {
                Label("备注", systemImage: "text.bubble")
            }
            .tint(.orange)

            Button {
                groupingPeer = peer
            } label: {
                Label("分组", systemImage: "square.grid.2x2")
            }
            .tint(.indigo)
        }
    }

    private var noWiFiBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: direct.enabled ? "dot.radiowaves.left.and.right" : "wifi.slash")
                    .font(.footnote)
                Text(direct.enabled ? "无 Wi-Fi · 直连模式" : "无 Wi-Fi")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white.opacity(0.85))

            Text(direct.enabled
                 ? "正在靠无路由器直连找附近的设备，只支持苹果设备之间互连。"
                 : "扫描不到附近的设备。两台苹果设备可以不经过路由器直连（AWDL / Network framework），只支持苹果设备之间。")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.5))
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: Binding(
                get: { direct.enabled },
                set: { direct.setEnabled($0) }
            )) {
                Text("无路由器直连")
                    .font(.footnote.weight(.medium))
            }
            .toggleStyle(.switch)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "iphone.radiowaves.left.and.right")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.white.opacity(0.7))
            VStack(spacing: 6) {
                Text("还没有添加设备")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("点右上角 +，扫描同一 Wi-Fi 下的 Mac 或 iPhone；没有 Wi-Fi 时先打开「无路由器直连」。")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
            }
            Button {
                showScanner = true
            } label: {
                Label("扫描附近设备", systemImage: "plus.magnifyingglass")
            }
            .buttonStyle(.borderedProminent)

            if let error = store.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            Text("首次使用需要允许「本地网络」权限；若已拒绝，请到 设置 → 隐私与安全性 → 本地网络 重新打开。")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.4))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 只有用户点「+」时才进入这里；附近设备不会默认铺在设备页上。
struct ScanNearbyView: View {
    @EnvironmentObject private var store: TransferStore
    @Environment(\.dismiss) private var dismiss
    var onAdded: (Peer) -> Void

    @State private var debugTarget: Peer?
    @ObservedObject private var net = NetworkStatus.shared
    @ObservedObject private var direct = DirectLink.shared

    /// 没 Wi-Fi 又没开直连：扫描页只说「无 Wi-Fi」，不发发现包。
    private var noWiFi: Bool { !net.wifiConnected && !direct.enabled }

    private var candidates: [Peer] {
        store.snapshot.peers.filter { !$0.trusted }
    }

    var body: some View {
        NavigationStack {
            Group {
                if noWiFi {
                    noWiFiState
                } else if candidates.isEmpty {
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("正在扫描附近设备…")
                            .font(.headline)
                        Text("请确认对方设备已打开「仔坞」，并和手机连在同一个 Wi-Fi。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(candidates) { peer in
                                NavigationLink {
                                    AddPeerView(peer: peer, store: store) { added in
                                        onAdded(added)
                                    }
                                } label: {
                                    PeerRow(peer: peer)
                                }
                            }
                        } header: {
                            Text("附近发现")
                        } footer: {
                            Text("点击设备后输入对方屏幕上的 4 位口令，验证通过才会加入「我的设备」。已添加的设备不会出现在这里。")
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("扫描附近设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        store.announce()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("重新扫描")
                    .disabled(noWiFi)
                }
            }
            .navigationDestination(item: $debugTarget) { peer in
                AddPeerView(peer: peer, store: store) { added in
                    onAdded(added)
                }
            }
            .onChange(of: candidates) { maybeOpenDebugTarget() }
            .onChange(of: noWiFi) { _, blocked in
                // 刚连上 Wi-Fi（或刚打开直连）就补一次发现，不用手点刷新。
                if !blocked { store.announce() }
            }
            .onAppear {
                if !noWiFi { store.announce() }
                maybeOpenDebugTarget()
            }
        }
    }

    private var noWiFiState: some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("无 Wi-Fi")
                .font(.headline)
            Text("没有连接到 Wi-Fi，扫描不到附近设备。连上同一 Wi-Fi 后再试；两台苹果设备也可以打开「无路由器直连」面对面互传。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("打开无路由器直连") {
                direct.setEnabled(true)
                store.announce()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func maybeOpenDebugTarget() {
        #if DEBUG
        guard debugTarget == nil,
              let name = ProcessInfo.processInfo.environment["DA_IOS_ADD_TARGET"],
              let peer = candidates.first(where: { $0.name == name }) else { return }
        debugTarget = peer
        #endif
    }
}

/// 「已发送」提醒：对方离线时排队的消息，等它上线自动补发之后在这里留一条。
struct SentNoticesSheet: View {
    @EnvironmentObject private var store: TransferStore
    @Environment(\.dismiss) private var dismiss

    private var items: [TransferJob] {
        Array(store.autoSentJobs.reversed())
    }

    var body: some View {
        NavigationStack {
            Group {
                if items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "tray")
                            .font(.system(size: 34, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("还没有补发成功的消息")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("对方离线时发的内容会先排队，等它上线自动发出后记在这里。")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(items) { job in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(Self.line(job))
                                .font(.subheadline)
                            Text(Self.time(job.updatedAt))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("已发送")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .onAppear { store.markSentSeen() }
    }

    private static func line(_ job: TransferJob) -> String {
        let what = job.isText ? (job.text ?? "文本消息") : job.fileName
        return "给 \(job.peerName)：\(what)"
    }

    private static func time(_ at: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(at)))
    }
}

/// 侧滑「分组」弹出来的小面板：点现成分组立刻生效，也能现场建一个新的。
struct GroupPickerSheet: View {
    let peer: Peer
    let groups: [String]
    let onPick: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { onPick("") } label: {
                        row("未分组", active: peer.displayGroup == "未分组")
                    }
                    ForEach(groups, id: \.self) { g in
                        Button { onPick(g) } label: {
                            row(g, active: peer.displayGroup == g)
                        }
                    }
                } header: {
                    Text("把「\(peer.name)」移到")
                }

                Section("新建分组") {
                    HStack(spacing: 8) {
                        TextField("分组名", text: $newName)
                            .focused($typing)
                            .submitLabel(.done)
                            .autocorrectionDisabled()
                            .onSubmit(create)
                        Button("添加", action: create)
                            .disabled(trimmed.isEmpty)
                    }
                }
            }
            .navigationTitle("分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear { typing = true }
        }
    }

    private var trimmed: String {
        newName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func create() {
        guard !trimmed.isEmpty else { return }
        onPick(trimmed)
    }

    private func row(_ title: String, active: Bool) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.primary)
            Spacer()
            if active {
                Image(systemName: "checkmark")
                    .foregroundStyle(Color.accentColor)
            }
        }
    }
}

struct PeerRow: View {
    let peer: Peer
    var pendingSend: Int = 0
    var pendingReceive: Int = 0
    var unread: Int = 0

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color(.secondarySystemBackground))
                    .frame(width: 42, height: 42)
                Image(systemName: peer.platform == "macos" ? "desktopcomputer" : "iphone")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(peer.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !peer.note.isEmpty {
                    Text(peer.note)
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                HStack(spacing: 5) {
                    Circle()
                        .fill(peer.isOnline ? Color.green : Color.gray.opacity(0.5))
                        .frame(width: 7, height: 7)
                    Text(peer.isOnline ? "在线 · \(peer.platformLabel)" : "离线 · \(peer.platformLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                if !peer.trusted {
                    Text("未验证")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }

                if unread > 0 {
                    Text(unread > 99 ? "99+" : "\(unread)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.red, in: Capsule())
                }

                if pendingSend > 0 || pendingReceive > 0 {
                    HStack(spacing: 6) {
                        if pendingSend > 0 {
                            Text("待发 \(pendingSend)")
                                .foregroundStyle(.orange)
                        }
                        if pendingReceive > 0 {
                            Text("待收 \(pendingReceive)")
                                .foregroundStyle(.blue)
                        }
                    }
                    .font(.caption2)
                }
            }
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

enum FileSortKind: String, CaseIterable, Identifiable {
    case time = "时间"
    case type = "类型"
    case peer = "接收人"
    var id: String { rawValue }
}

struct InboxView: View {
    @EnvironmentObject private var store: TransferStore
    @State private var preview: URL?
    @State private var fileAction: FileActionSheet?
    @State private var actionError: String?
    @State private var sort: FileSortKind = .time
    @State private var actionJob: TransferJob?
    @State private var showActions = false
    @State private var deleteJob: TransferJob?
    @State private var confirmClearAll = false
    @State private var filter = ""
    @State private var sparkShowInfo = false
    @State private var editSpark = false

    private var jobs: [TransferJob] {
        let list = store.snapshot.jobs
            .filter { ($0.isDone || ($0.isOutgoing && $0.isFailed)) && !$0.isText && !$0.filesCleared }
        switch sort {
        case .time:
            return list.sorted { $0.createdAt > $1.createdAt }
        case .type:
            return list.sorted {
                let a = ($0.fileName as NSString).pathExtension.lowercased()
                let b = ($1.fileName as NSString).pathExtension.lowercased()
                if a != b { return a < b }
                return $0.createdAt > $1.createdAt
            }
        case .peer:
            return list.sorted {
                if $0.peerName != $1.peerName {
                    return $0.peerName.localizedStandardCompare($1.peerName) == .orderedAscending
                }
                return $0.createdAt > $1.createdAt
            }
        }
    }

    /// 只按文件名过滤；多敲几个词用空格隔开就是「都要包含」。
    private var filteredJobs: [TransferJob] {
        let key = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return jobs }
        let tokens = key.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        return jobs.filter { job in
            tokens.allSatisfy { job.fileName.localizedCaseInsensitiveContains($0) }
        }
    }

    /// 常驻的「闪念之间」文档：固定在最上面，不可删除；左滑只给「操作」和「说明」。
    private var sparkRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 19))
                .foregroundStyle(.yellow)
                .frame(width: 38, height: 38)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text("闪念之间")
                        .foregroundStyle(.white)
                    Text("常驻")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                Text("本机文档 · 记下闪过的词句")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            editSpark = true
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                sparkShowInfo = true
            } label: {
                Label("说明", systemImage: "info.circle")
            }
            .tint(.gray)
            Button {
                actionJob = sparkJob
                showActions = true
            } label: {
                Label("操作", systemImage: "ellipsis.circle")
            }
            .tint(.blue)
        }
        .contextMenu {
            MessageActionMenu(
                job: sparkJob,
                store: store,
                sheet: $fileAction,
                onFailure: { actionError = $0 }
            )
        }
        .listRowBackground(Color.white.opacity(0.10))
    }

    /// 给「闪念之间」伪装成一条普通本机文件，好复用其他文件的「操作」菜单。
    private var sparkJob: TransferJob {
        let url = SparkDoc.ensureFile()
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
        var job = TransferJob()
        job.id = "spark-local"
        job.peerName = "本机"
        job.direction = "send"
        job.state = "received"
        job.fileName = "\(SparkDoc.displayName).txt"
        job.size = size
        job.savePath = url.path
        job.kind = "file"
        job.favorite = true
        job.createdAt = Int64(Date().timeIntervalSince1970)
        return job
    }

    private func fileNameField() -> some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
            TextField("按文件名筛选", text: $filter)
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !filter.isEmpty {
                Button {
                    filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空筛选")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                Text("文件")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Menu {
                    Picker("排序", selection: $sort) {
                        ForEach(FileSortKind.allCases) { kind in
                            Text("按\(kind.rawValue)").tag(kind)
                        }
                    }
                } label: {
                    Label("按\(sort.rawValue)", systemImage: "arrow.up.arrow.down")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .padding(.trailing, 8)
                Button("全部删除") { confirmClearAll = true }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
                    .disabled(jobs.allSatisfy { !$0.isDone })
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 8)

            fileNameField()
                .padding(.horizontal, 20)
                .padding(.bottom, 10)

            if filteredJobs.isEmpty && !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: filter.isEmpty ? "tray" : "magnifyingglass")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(filter.isEmpty ? "还没有文件" : "没有匹配的文件")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(filter.isEmpty
                         ? "别人通过局域网发来的文件会出现在这里，并保存到「文件 → 我的 iPhone → 仔坞」。"
                         : "换个关键词试试，或者点右边的叉清空。")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                List {
                    if filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        sparkRow
                    }
                    ForEach(filteredJobs) { job in
                    // 交互统一走滑动：右滑出删除，左滑出收藏 / 操作。
                    // 行内只留内容区手势（点开预览），不再嵌按钮，避免点击被吞。
                    HStack(spacing: 10) {
                        HStack(spacing: 12) {
                            Image(systemName: job.isImage ? "photo.fill" : "doc.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 4) {
                                    Text(job.fileName)
                                        .lineLimit(1)
                                        .foregroundStyle(.white)
                                    // 收藏过的文件在列表里就直接带星标，不用左滑才看得到。
                                    if job.favorite {
                                        Image(systemName: "star.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.yellow)
                                            .accessibilityLabel("已收藏")
                                    }
                                }
                                Text("\(job.peerName) · \(job.sizeLabel) · \(job.timeLabel)")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.55))
                                // 发送时随手写的那句留言，在文件列表里也要能看见。
                                if let note = job.note, !note.isEmpty {
                                    Text(note)
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.8))
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let url = store.localURL(for: job) {
                                preview = url
                            } else {
                                actionError = "文件不在本机，可能已被清理"
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteJob = job
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteJob = job
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            store.setFavorite(job, !job.favorite)
                        } label: {
                            Label(job.favorite ? "取消收藏" : "收藏",
                                  systemImage: job.favorite ? "star.slash" : "star")
                        }
                        .tint(.orange)
                        Button {
                            actionJob = job
                            showActions = true
                        } label: {
                            Label("操作", systemImage: "ellipsis.circle")
                        }
                        .tint(.blue)
                    }
                    .contextMenu {
                        MessageActionMenu(
                            job: job,
                            store: store,
                            sheet: $fileAction,
                            onFailure: { actionError = $0 }
                        )
                    }
                    .listRowBackground(Color.white.opacity(0.10))
                    .id(job.id)
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                // 停在这一页时进来的新文件也算已读，角标不该留着。
                .onChange(of: jobs.count) { store.markFilesSeen() }
                // 新文件进来（局域网 / 外部打开）后自动回到顶部，保证一眼看到。
                .onChange(of: jobs.first?.id) { _, new in
                    guard let new else { return }
                    withAnimation(.easeOut(duration: 0.25)) {
                        proxy.scrollTo(new, anchor: .top)
                    }
                }
                }
            }
        }
        .background(Color.clear)
        .sheet(item: $preview) { url in
            if ["jpg", "jpeg", "png", "heic", "gif"].contains(url.pathExtension.lowercased()) {
                ImagePreviewView(url: url)
            } else {
                QuickLookView(url: url)
                    .ignoresSafeArea()
            }
        }
        .fileActionSheets($fileAction)
        .messageActionDialog(
            job: actionJob,
            store: store,
            sheet: $fileAction,
            onFailure: { actionError = $0 },
            isPresented: $showActions
        )
        .confirmationDialog(
            "删除这份文件？",
            isPresented: Binding(get: { deleteJob != nil }, set: { if !$0 { deleteJob = nil } }),
            titleVisibility: .visible,
            presenting: deleteJob
        ) { job in
            Button("删除文件", role: .destructive) {
                if !store.clearFile(job) { actionError = "删除失败，可能已被清理" }
                deleteJob = nil
            }
            Button("取消", role: .cancel) { deleteJob = nil }
        } message: { job in
            Text("「\(job.fileName)」会从本机和文件页删掉；聊天里的那条消息保留，显示为「文件已删除」。")
        }
        // 用 alert 而不是 confirmationDialog：确认框挂在长列表底部时会跟着从屏幕下沿弹出来，
        // 按钮在半屏下方，手感很别扭。alert 固定居中，点得到。
        .alert("全部删除收到的文件？", isPresented: $confirmClearAll) {
            Button("全部删除", role: .destructive) { store.clearFinished() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("文件会从本机和文件页删掉（收藏的除外），聊天记录保留，显示为「文件已删除」。")
        }
        .sheet(isPresented: $editSpark) {
            SparkDocEditorView()
        }
        .alert("关于「闪念之间」", isPresented: $sparkShowInfo) {
            Button("好", role: .cancel) {}
        } message: {
            Text("「闪念之间」是常驻在文件列表顶部的本机文档，不能删除。\n\n在网邻聊天里长按一条文字消息，点「闪一下」，把打动你的词挑出来，确认后会拼成一段话，追加到这篇文档的新段落里。")
        }
        .alert("操作失败", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("好", role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
        .onAppear {
            store.markFilesSeen()
            #if DEBUG
            // 调试钩子：DA_IOS_FILE_TOOLS=/path/to/file 直接打开对应工具页，
            // zip 进「解压查看」，其余进「文档拆分」，用来回归拆分 / 解压。
            if let path = ProcessInfo.processInfo.environment["DA_IOS_FILE_TOOLS"], !path.isEmpty {
                let url = URL(fileURLWithPath: path)
                if DocumentTools.ext(url.lastPathComponent) == "zip" {
                    fileAction = .unzip(url)
                } else {
                    fileAction = .split(url)
                }
            }
            #endif
        }
    }
}

struct FilesView: View {
    var body: some View { InboxView() }
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}

/// 外部文件入库的提示。
enum ExternalNotice: Identifiable {
    case saved(URL)
    case failed(String)

    var id: String {
        switch self {
        case .saved(let url): return "saved-\(url.path)"
        case .failed(let reason): return "failed-\(reason)"
        }
    }
}
