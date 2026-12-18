import SwiftUI
import UIKit
import CoreLocation

struct SettingsView: View {
    @EnvironmentObject private var store: TransferStore
    @ObservedObject private var env = EnvEngine.shared
    @ObservedObject private var configUpdater = ConfigUpdater.shared
    var onDone: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var locationStatus = CLLocationManager.authorizationStatus()
    @State private var serviceState = WeatherService.shared.locationState
    @State private var showLocationAlert = false
    @State private var jamendoKey = ""
    @State private var copiedCode = false
    @State private var cacheHint = ""
    @State private var pruneHint = ""
    @State private var pruneConfirmDays: Int?
    @State private var confirmDeleteFiles = false
    @State private var powerMode = PowerMode.current
    @State private var keepAwake = KeepAwake.enabled
    @ObservedObject private var net = NetworkStatus.shared
    @ObservedObject private var direct = DirectLink.shared
    @ObservedObject private var pro = ProStore.shared
    @State private var showPaywall = false

    /// 三档各自的说明，切档时正文跟着变。
    private var powerModeHint: String {
        switch powerMode {
        case .smooth:
            return "当前：高画质。动画 30fps，宠物出场，云层与粒子完整；本机发热时仍会自动降档。"
        case .auto:
            let on = ProcessInfo.processInfo.isLowPowerModeEnabled
            return on
                ? "当前：手机已开低电量模式，仔坞也跟着省电（关宠物、15fps、暂停后台同步）。"
                : "当前：跟随系统。手机开低电量模式时自动省电，关掉后恢复高画质。"
        case .saver:
            return "当前：省电。关宠物、15fps、暂停后台同步；退出该档位后恢复。"
        }
    }

    /// 字节数转成人看的单位，缓存大小用。
    private static func byteText(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private let sceneNames = ["山地湖", "沙漠", "海洋", "小岛", "乡村", "城市"]
    private let sceneIcons = ["mountain.2.fill", "sun.max.fill", "water.waves", "leaf.fill", "house.fill", "building.2.fill"]

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                Section {
                    HStack {
                        Button {
                            copyCode()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("本机连接口令")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    Text(store.snapshot.code.isEmpty ? "----" : store.snapshot.code)
                                        .font(.system(size: 34, weight: .semibold, design: .monospaced))
                                        .tracking(4)
                                    Image(systemName: copiedCode ? "checkmark.circle.fill" : "doc.on.doc")
                                        .font(.caption)
                                        .foregroundStyle(copiedCode ? Color.accentColor : Color.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.snapshot.code.isEmpty)
                        .accessibilityLabel(copiedCode ? "口令已复制" : "复制本机连接口令")
                        Spacer()
                        Button {
                            store.refreshCode()
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                                .font(.subheadline)
                        }
                    }
                    .padding(.vertical, 4)

                    NavigationLink {
                        DeviceNameView(firstLaunch: false, initialName: store.deviceName)
                    } label: {
                        LabeledContent("设备名", value: store.deviceName)
                    }
                } header: {
                    Text("本机")
                } footer: {
                    Text("点击口令即可复制。添加设备时需要输入这 4 位数字，验证通过后会记住口令，之后发送不再重复输入；点右侧刷新后旧口令立即失效。")
                }

                Section {
                    Picker("保留时长", selection: Binding(
                        get: { Int(store.snapshot.retentionDays) },
                        set: { store.setRetention(days: UInt32($0)) }
                    )) {
                        Text("30 天").tag(30)
                        Text("90 天（默认）").tag(90)
                        Text("180 天").tag(180)
                        Text("365 天").tag(365)
                        Text("永久保留").tag(0)
                    }

                    Menu {
                        ForEach([30, 60, 90, 180, 365], id: \.self) { days in
                            Button("删除 \(days) 天前的消息") { pruneConfirmDays = days }
                        }
                    } label: {
                        HStack {
                            Label("立即清理旧消息", systemImage: "clock.arrow.circlepath")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !pruneHint.isEmpty {
                        Text(pruneHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        confirmDeleteFiles = true
                    } label: {
                        Label("删除文件", systemImage: "trash")
                    }
                    .disabled(store.snapshot.jobs.allSatisfy { !$0.isDone })
                } header: {
                    Text("消息保留")
                } footer: {
                    Text("消息会保存在本机，重启 App 后仍在。超过保留期的消息会被自动清理，对应的接收文件一并从磁盘删除；收藏的消息和文件不会被删除。「删除文件」会把这些文件从本机磁盘和文件页一起删掉，聊天记录保留，显示为「文件已删除」。清理只处理接收目录内的文件，不会动你其它文件。")
                }

                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(0..<sceneNames.count, id: \.self) { index in
                                sceneChip(index)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    Toggle("天气卡片显示云图", isOn: Binding(
                        get: { env.showCloudMap },
                        set: { env.setShowCloudMap($0) }
                    ))
                } header: {
                    Text("环境")
                } footer: {
                    Text("左右滑动选择场景，切换后环境页的景色会立即变化；选择会被记住。关闭云图后，点天气卡片只刷新天气。")
                }

                Section {
                    HStack(spacing: 8) {
                        SecureField("Jamendo Client ID", text: $jamendoKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("保存") {
                            env.setJamendoClientID(jamendoKey)
                            jamendoKey = UserDefaults.standard.string(forKey: "daJamendoClientID") ?? ""
                        }
                        .disabled(jamendoKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Toggle("启用音乐组件", isOn: Binding(
                        get: { env.musicEnabled },
                        set: { on in env.setMusicEnabled(on) }
                    ))
                    .disabled(!env.musicConfigured)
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
                    Button {
                        let freed = env.clearMusicCache()
                        cacheHint = freed > 0 ? "已清理 \(Self.byteText(freed))" : "没有可清理的缓存"
                    } label: {
                        HStack {
                            Text("清理音乐缓存")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(env.musicCacheBytes > 0 ? Self.byteText(env.musicCacheBytes) : "无缓存")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(env.musicCacheBytes == 0)
                    if !cacheHint.isEmpty {
                        Text(cacheHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("音乐")
                } footer: {
                    if env.usingTrialKey {
                        Text("已内置桌面版试听 Key，安装后可直接使用，共 30 次播放/切歌调用，已用 \(env.jamendoTrialCalls)/30。用完后填写自己的 Client ID 可继续使用。")
                    } else {
                        Text("正在使用你自己的 Jamendo Client ID，不再限制调用次数。")
                    }
                }

                Section {
                    LabeledContent("定位", value: serviceState == .locating ? "定位中…" : locationStatusText)
                    switch locationStatus {
                    case .notDetermined:
                        Button {
                            beginLocationRequest()
                        } label: {
                            Label("请求定位权限", systemImage: "location")
                        }
                    case .denied, .restricted:
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("前往系统设置开启定位", systemImage: "gearshape")
                        }
                    default:
                        Button {
                            beginLocationRequest()
                        } label: {
                            Label("重新定位", systemImage: "location.circle")
                        }
                    }
                } header: {
                    Text("权限")
                } footer: {
                    Text("实时天气与云图需要「使用 App 期间」的定位权限；iOS 不允许 App 内直接开关，拒绝后需到系统设置里修改。")
                }

                Section {
                    LabeledContent("接收目录", value: "我的 iPhone › 仔坞 › Received")
                    Button {
                        if let url = URL(string: "shareddocuments://") {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("在「文件」中查看", systemImage: "folder")
                    }
                } header: {
                    Text("接收")
                } footer: {
                    Text("收到的文件保存在「文件 → 我的 iPhone → 仔坞 → Received」。iOS 在后台会暂停局域网接收，回到前台自动恢复。")
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { direct.enabled },
                        set: { direct.setEnabled($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("无路由器直连")
                            Text("AWDL · 仅苹果设备")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("当前网络", value: net.wifiConnected ? "Wi-Fi 已连接" : "无 Wi-Fi")
                } header: {
                    Text("无路由器直连（实验）")
                } footer: {
                    Text("默认关闭。没有 Wi-Fi、也不方便开热点时，两台苹果设备打开这个开关就能直接互连；传送文件和局域网聚会都需要它。只支持苹果设备之间，Windows 和安卓设备接不进来。开启后无线网卡会持续唤醒、比较耗电，用完记得关。")
                }

                Section {
                    Picker("省电档位", selection: Binding(
                        get: { powerMode },
                        set: { mode in
                            powerMode = mode
                            PowerMode.set(mode)
                        }
                    )) {
                        Text("流畅").tag(PowerMode.smooth)
                        Text("自动").tag(PowerMode.auto)
                        Text("省电").tag(PowerMode.saver)
                    }
                    .pickerStyle(.segmented)
                    Text(powerModeHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("前台保持常亮", isOn: Binding(
                        get: { keepAwake },
                        set: { on in
                            keepAwake = on
                            KeepAwake.set(on)
                        }
                    ))
                    Text("关闭后按系统时间自动熄屏；网上邻居收发文件需要应用保持在前台。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("省电设置")
                } footer: {
                    Text("流畅：始终高画质；自动：手机上开低电量模式就跟着省电，关掉自动恢复；省电：不管手机状态一律省电（关宠物、15fps、暂停后台同步）。")
                }
                .id("power")

                Section {
                    LabeledContent("最近更新", value: configUpdater.lastCheckLine)
                    LabeledContent("版本", value: configUpdater.versionLine)
                    Button {
                        Task { await configUpdater.check() }
                    } label: {
                        HStack {
                            Label(configUpdater.busy ? "正在更新…" : "检查更新", systemImage: "arrow.down.circle")
                            Spacer()
                            if configUpdater.busy { ProgressView() }
                        }
                    }
                    .disabled(configUpdater.busy)
                    if !configUpdater.message.isEmpty {
                        Text(configUpdater.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("聚会配置")
                }

                Section {
                    if pro.isPro {
                        Label("专业版已解锁", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.tint)
                    } else {
                        Button {
                            showPaywall = true
                        } label: {
                            HStack {
                                Label("升级到专业版", systemImage: "seal")
                                Spacer()
                                if let price = pro.product?.displayPrice {
                                    Text(price).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button("恢复购买") {
                            Task { await pro.restore() }
                        }
                        .disabled(pro.busy)
                    }
                    if let message = pro.message, !message.isEmpty {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    #if DEBUG
                    // 测试后门：只在 Debug 构建里出现，用来在免费/付费两套路径之间来回切。
                    Toggle("模拟专业版（调试）", isOn: Binding(
                        get: { pro.debugPro },
                        set: { _ in pro.debugTogglePro() }
                    ))
                    .font(.caption)
                    #endif
                } header: {
                    Text("专业版")
                } footer: {
                    Text("一次买断，解锁手动双面打印和多段拆分。局域网传文件、聚会玩法始终免费。")
                }
                .task { await pro.loadProduct() }
                .sheet(isPresented: $showPaywall) {
                    PaywallView()
                }

                Section {
                    LabeledContent("传输状态", value: store.snapshot.running ? "运行中" : "未启动")
                        .id("diag")
                    if let error = store.lastError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("诊断")
                } footer: {
                    Text("发现使用 UDP 47200 广播；文件走局域网 TCP。两端需在同一 Wi-Fi，且路由器未开启 AP 隔离。")
                }

                // 页脚再放一个入口：分区藏在中间，翻到底的人多半是想找它。
                if !pro.isPro {
                    Section {
                        Button {
                            showPaywall = true
                        } label: {
                            HStack {
                                Spacer()
                                Image(systemName: "seal.fill")
                                Text("升级为专业版")
                                    .fontWeight(.semibold)
                                if let price = pro.product?.displayPrice {
                                    Text(price)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    } footer: {
                        Text("一次买断，永久有效。")
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
            }
            .confirmationDialog(
                "删除所有已收到的文件？",
                isPresented: Binding(
                    get: { confirmDeleteFiles },
                    set: { if !$0 { confirmDeleteFiles = false } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除文件", role: .destructive) {
                    store.clearFinished()
                    confirmDeleteFiles = false
                }
                Button("取消", role: .cancel) { confirmDeleteFiles = false }
            } message: {
                Text("已收到的文件会从本机和文件页删掉（收藏的除外），聊天记录保留，显示为「文件已删除」。")
            }
            .alert("删除旧消息？", isPresented: Binding(
                get: { pruneConfirmDays != nil },
                set: { if !$0 { pruneConfirmDays = nil } }
            )) {
                Button("删除", role: .destructive) {
                    if let days = pruneConfirmDays {
                        let result = store.prune(days: UInt32(days))
                        pruneHint = result.0 == 0
                            ? "没有超过 \(days) 天的消息"
                            : "已删除 \(result.0) 条消息，并物理删除 \(result.1) 个文件"
                    }
                    pruneConfirmDays = nil
                }
                Button("取消", role: .cancel) { pruneConfirmDays = nil }
            } message: {
                Text("将永久删除 \(pruneConfirmDays ?? 90) 天前的消息，以及它们对应的接收文件（收藏的除外），此操作不可恢复。")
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
                #if DEBUG || STAGING
                // 布局回归：`DA_IOS_SETTINGS_SCROLL=power|diag` 把设置页滚到对应分区。
                if let target = ProcessInfo.processInfo.environment["DA_IOS_SETTINGS_SCROLL"],
                   target == "power" || target == "diag" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        withAnimation { proxy.scrollTo(target, anchor: .bottom) }
                    }
                }
                #endif
                env.refreshMusicCacheSize()
                refreshLocationStatus()
                let savedKey = UserDefaults.standard.string(forKey: "daJamendoClientID") ?? ""
                // 内置试用 Key 不显示成“用户已填写”，留空让用户直接输入自己的。
                jamendoKey = env.usingTrialKey ? "" : savedKey
            }
            .onReceive(NotificationCenter.default.publisher(for: WeatherService.locationStateDidChange)) { _ in
                serviceState = WeatherService.shared.locationState
                refreshLocationStatus()
            }
            .navigationTitle("通用设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                        onDone()
                    }
                }
            }
            }
        }
    }
}

private extension SettingsView {
    func sceneChip(_ index: Int) -> some View {
        let selected = env.sceneIndex == index
        return Button {
            env.setScene(index)
        } label: {
            VStack(spacing: 6) {
                Image(systemName: sceneIcons[index])
                    .font(.system(size: 18, weight: .semibold))
                Text(sceneNames[index])
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(selected ? Color.black : Color.primary.opacity(0.8))
            .frame(width: 66, height: 62)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.green.opacity(0.85) : Color.primary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? Color.clear : Color.primary.opacity(0.08), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    var locationStatusText: String {
        switch locationStatus {
        case .notDetermined: return "未授权"
        case .authorizedWhenInUse: return "使用期间"
        case .authorizedAlways: return "始终"
        case .denied: return "已拒绝"
        case .restricted: return "受限"
        @unknown default: return "未知"
        }
    }

    func copyCode() {
        let code = store.snapshot.code
        guard !code.isEmpty else { return }
        UIPasteboard.general.string = code
        copiedCode = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.4))
            copiedCode = false
        }
    }

    func refreshLocationStatus() {
        locationStatus = CLLocationManager.authorizationStatus()
        serviceState = WeatherService.shared.locationState
    }

    func beginLocationRequest() {
        if WeatherService.shared.gate == .settings {
            showLocationAlert = true
            return
        }
        WeatherService.shared.requestPreciseLocation()
        serviceState = WeatherService.shared.locationState
    }
}

/// 首次启动引导与设置页共用的设备名编辑页。
/// 名字只影响局域网里其他设备看到的本机名称，不改系统「关于本机」。
struct DeviceNameView: View {
    @EnvironmentObject private var store: TransferStore
    @Environment(\.dismiss) private var dismiss

    let firstLaunch: Bool

    @State private var name: String
    @FocusState private var focused: Bool

    init(firstLaunch: Bool, initialName: String) {
        self.firstLaunch = firstLaunch
        _name = State(initialValue: initialName)
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Form {
            Section {
                TextField("例如：iPhone13-小橘子", text: $name)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(save)
                Button {
                    name = DeviceNaming.randomName(excluding: name)
                    focused = true
                } label: {
                    Label("随机水果名", systemImage: "shuffle")
                        .font(.subheadline)
                }
            } header: {
                Text("这台设备的名字")
            } footer: {
                Text("同一 Wi-Fi 下的 Mac 会在设备列表里看到这个名字。之后也可以在「通用设置 → 设备名」里修改。")
            }

            Section {
            } footer: {
                Text("设备 ID：\(DLCrypto.deviceIDHex())")
                    .font(.caption2)
                    .textSelection(.enabled)
            }
        }
        .navigationTitle(firstLaunch ? "先给手机起个名字" : "设备名")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // 从设置页进来是 push 出来的，系统那个「返回」已经在左上角了，
            // 再放一个「取消」就是两个按钮干同一件事，所以这里只留右上角的保存。
            ToolbarItem(placement: .confirmationAction) {
                Button(firstLaunch ? "开始使用" : "保存", action: save)
                    .disabled(trimmed.isEmpty)
            }
        }
        .interactiveDismissDisabled(firstLaunch)
        .onAppear { focused = true }
    }

    private func save() {
        guard !trimmed.isEmpty else { return }
        store.setDeviceName(trimmed)
        dismiss()
    }
}
