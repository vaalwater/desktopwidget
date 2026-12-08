import SwiftUI
import UIKit
import CoreLocation

struct SettingsView: View {
    @EnvironmentObject private var store: TransferStore
    @ObservedObject private var env = EnvEngine.shared
    var onDone: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var locationStatus = CLLocationManager.authorizationStatus()
    @State private var serviceState = WeatherService.shared.locationState
    @State private var showLocationAlert = false
    @State private var jamendoKey = ""
    @State private var copiedCode = false

    private let sceneNames = ["山地湖", "沙漠", "海洋", "小岛", "乡村", "城市"]
    private let sceneIcons = ["mountain.2.fill", "sun.max.fill", "water.waves", "leaf.fill", "house.fill", "building.2.fill"]

    var body: some View {
        NavigationStack {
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
                } header: {
                    Text("音乐")
                } footer: {
                    if env.usingTrialKey {
                        Text("已内置桌面版试听 Key，安装后可直接使用，共 10 次播放/切歌调用，已用 \(env.jamendoTrialCalls)/10。用完后填写自己的 Client ID 可继续使用。")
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
                    Button {
                        store.clearFinished()
                    } label: {
                        Label("清空已完成记录", systemImage: "trash")
                    }
                    .disabled(store.snapshot.jobs.allSatisfy { !$0.isDone })
                }

                Section {
                    LabeledContent("传输状态", value: store.snapshot.running ? "运行中" : "未启动")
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
        }
        .navigationTitle(firstLaunch ? "先给手机起个名字" : "设备名")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !firstLaunch {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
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
