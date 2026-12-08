import SwiftUI

struct AddPeerView: View {
    let peer: Peer
    /// 普通引用而不是 @EnvironmentObject：避免 0.6s 一次的全局快照刷新让添加页反复重绘。
    let store: TransferStore
    var onAdded: (Peer) -> Void

    @State private var code = ""
    @State private var group = "家"
    @State private var customGroup = ""
    @State private var isVerifying = false
    @State private var errorText: String?
    @FocusState private var codeFocused: Bool

    private let presets = ["家", "单位", "学校"]
    private let customTag = "自定义…"

    private var finalGroup: String {
        if group == customTag {
            let text = customGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "未分组" : text
        }
        return group
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("设备", value: peer.name)
                LabeledContent("类型", value: peer.platformLabel)
            } header: {
                Text("要添加的设备")
            } footer: {
                Text("在对方设备的「文件传输」或「通用设置」里查看 4 位连接口令。验证通过后才会加入「我的设备」。")
            }

            Section("连接口令") {
                TextField("4 位数字", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                    .tracking(6)
                    .focused($codeFocused)
                    .onChange(of: code) { _, newValue in
                        code = String(newValue.filter(\.isNumber).prefix(4))
                    }
            }

            Section("分组") {
                ForEach(presets, id: \.self) { name in
                    groupRow(name)
                }
                groupRow(customTag)
                if group == customTag {
                    TextField("输入分组名称", text: $customGroup)
                }
            }

            if let errorText {
                Section {
                    Label(errorText, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("添加设备")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isVerifying {
                    ProgressView()
                } else {
                    Button("验证并添加") { add() }
                        .disabled(code.count != 4)
                }
            }
        }
        .interactiveDismissDisabled(isVerifying)
    }

    private func groupRow(_ name: String) -> some View {
        Button {
            group = name
        } label: {
            HStack {
                Text(name)
                    .foregroundStyle(.primary)
                Spacer()
                if group == name {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func add() {
        guard code.count == 4 else { return }
        isVerifying = true
        errorText = nil
        let group = finalGroup
        Task {
            let rc = await store.verifyAndAdd(peer, code: code, group: group)
            isVerifying = false
            switch rc {
            case 0:
                if let updated = store.snapshot.peers.first(where: { $0.id == peer.id }) {
                    onAdded(updated)
                } else {
                    var p = peer
                    p.trusted = true
                    p.group = group
                    onAdded(p)
                }
            case 1:
                errorText = "口令不正确，请核对对方屏幕上的 4 位数字。"
            case 2:
                errorText = "连接失败，请确认两台设备在同一 Wi-Fi、对方 App 在前台。"
            default:
                errorText = "添加失败，请稍后重试。"
            }
        }
    }
}