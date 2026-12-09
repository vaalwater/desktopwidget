// 转发：从当前消息复制出文件或文本，发到另一台在线设备。
// 口令沿用 TransferStore 里已保存的口令；没有就当场问一次。

import SwiftUI

struct ForwardRequest: Identifiable {
    let id = UUID()
    var fileURL: URL?
    var text: String?
    var title: String
}

struct ForwardSheet: View {
    let request: ForwardRequest

    @EnvironmentObject private var store: TransferStore
    @Environment(\.dismiss) private var dismiss

    @State private var pendingPeer: Peer?
    @State private var codeInput = ""
    @State private var showCodePrompt = false
    @State private var errorMessage: String?
    @State private var finishedPeer: String?

    private var candidates: [Peer] {
        // 不给自己转发，也不给本机的「助手」入口转发。
        let selfID = store.snapshot.selfID
        return store.snapshot.peers.filter {
            $0.isOnline && $0.id != selfID && $0.id != ExternalFileIntake.peerID
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if candidates.isEmpty {
                        Text("现在没有在线设备，等对方出现再试。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(candidates) { peer in
                            Button {
                                pick(peer)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: peer.platform == "ios" ? "iphone" : "laptopcomputer")
                                        .foregroundStyle(.tint)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.name)
                                            .foregroundStyle(.primary)
                                        Text("\(peer.platformLabel) · \(peer.displayGroup)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if finishedPeer == peer.name {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("转发到")
                } footer: {
                    Text(request.fileURL != nil
                         ? "文件会以新消息发出，原文件不受影响。"
                         : "文本会加上「转发：」前缀。")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert("输入对方口令", isPresented: $showCodePrompt) {
                SecureField("4 位口令", text: $codeInput)
                    .keyboardType(.numberPad)
                Button("取消", role: .cancel) { pendingPeer = nil }
                Button("发送") { confirmCode() }
            } message: {
                Text("第一次给这台设备发送时需要口令，之后会记住。")
            }
        }
    }

    private func pick(_ peer: Peer) {
        errorMessage = nil
        if let code = store.code(for: peer.id), !code.isEmpty {
            send(to: peer, code: code)
        } else {
            pendingPeer = peer
            codeInput = ""
            showCodePrompt = true
        }
    }

    private func confirmCode() {
        guard let peer = pendingPeer else { return }
        let code = codeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        store.setCode(code, for: peer.id)
        pendingPeer = nil
        send(to: peer, code: code)
    }

    private func send(to peer: Peer, code: String) {
        if let url = request.fileURL {
            guard store.sendFile(at: url, note: "转发", to: peer, code: code) else {
                errorMessage = "转发失败，请确认对方在线且口令正确。"
                return
            }
        } else if let text = request.text {
            guard store.sendText("转发：" + text, to: peer, code: code) else {
                errorMessage = "转发失败，请确认对方在线或口令正确。"
                return
            }
        } else {
            errorMessage = "这条消息没有可转发的内容。"
            return
        }
        finishedPeer = peer.name
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { dismiss() }
    }
}