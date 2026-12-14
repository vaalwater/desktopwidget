// 转发：从当前消息复制出文件或文本，发到另一台在线设备。
// 口令沿用 TransferStore 里已保存的口令；没有就当场问一次。
//
// 交互：先选接收设备（只选中，不发送），再点底部的「发送」。
// 发送成功后先在页内给一条绿色确认，约 0.9 秒再关页并跳到该设备的会话。
// 关闭走 onClose 闭包而不是只靠 dismiss()：从长按菜单 / 操作弹层弹出来时，
// 宿主视图可能已经消失，dismiss() 会失效，留下一个点不动也关不掉的浮层。

import SwiftUI

struct ForwardRequest: Identifiable {
    let id = UUID()
    var fileURL: URL?
    var text: String?
    var title: String
}

struct ForwardSheet: View {
    let request: ForwardRequest
    /// 由宿主把 sheet 状态置空，保证任何情况下都能关掉。
    var onClose: (() -> Void)?
    /// 发送成功：宿主负责关页并打开目标会话。
    var onSent: ((Peer) -> Void)?

    @EnvironmentObject private var store: TransferStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPeerID: String?
    @State private var pendingPeer: Peer?
    @State private var codeInput = ""
    @State private var showCodePrompt = false
    @State private var errorMessage: String?
    @State private var isSending = false
    @State private var sentPeerName: String?

    private var candidates: [Peer] {
        // 不给自己转发，也不给本机的「助手」入口转发。
        let selfID = store.snapshot.selfID
        return store.snapshot.peers.filter {
            $0.isOnline && $0.id != selfID && $0.id != ExternalFileIntake.peerID
        }
    }

    private var selectedPeer: Peer? {
        guard let selectedPeerID else { return nil }
        return candidates.first { $0.id == selectedPeerID }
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
                                select(peer)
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
                                    if selectedPeerID == peer.id {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.tint)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text("接收设备")
                } footer: {
                    Text(request.fileURL != nil
                         ? "文件会以新消息发出，原文件不受影响。"
                         : "文本会加上「转发：」前缀。")
                }

                if let sentPeerName {
                    Section {
                        Label("已发送给「\(sentPeerName)」", systemImage: "checkmark.circle.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        beginSend()
                    } label: {
                        HStack {
                            Spacer()
                            if isSending {
                                ProgressView()
                                    .padding(.trailing, 6)
                            }
                            Text(isSending ? "正在发送…" : "发送")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    // 不做 disabled：按钮按下去必须有反馈，选了没选都给出提示，
                    // 否则用户只会看到「点了没反应」。
                }
            }
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { close() }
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
        .interactiveDismissDisabled(false)
    }

    private func close() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func select(_ peer: Peer) {
        errorMessage = nil
        // 同一台再点一次就取消选择，方便反悔。
        selectedPeerID = (selectedPeerID == peer.id) ? nil : peer.id
    }

    private func beginSend() {
        guard !isSending else {
            errorMessage = "正在发送，等这一条有结果再试。"
            return
        }
        guard let peer = selectedPeer else {
            errorMessage = "先选一台接收设备。"
            return
        }
        NSLog("DAIOS forward begin peer=%@ file=%@ text=%d",
              peer.id, request.fileURL?.path ?? "-", request.text == nil ? 0 : 1)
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
        guard !isSending else { return }
        guard request.fileURL != nil || request.text != nil else {
            errorMessage = "这条消息没有可转发的内容。"
            return
        }
        isSending = true
        errorMessage = nil

        sentPeerName = nil
        Task {
            let ok = await withTimeout(seconds: 15) {
                if let url = request.fileURL {
                    return await store.sendFileDetached(at: url, note: "转发", to: peer, code: code)
                }
                return await store.sendTextDetached("转发：" + (request.text ?? ""), to: peer, code: code)
            }

            isSending = false
            guard let ok else {
                errorMessage = "发送没有响应（15 秒超时）。对方可能不在线，稍后重试。"
                return
            }
            guard ok else {
                errorMessage = store.lastError ?? "转发失败，请确认对方在线、口令正确。"
                return
            }

            // 先让用户看到「已发送」，再关页跳会话，避免两个转场叠在一起。
            sentPeerName = peer.name
            NSLog("DAIOS forward done peer=%@ name=%@", peer.id, peer.name)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                if let onSent {
                    onSent(peer)
                } else {
                    close()
                }
            }
        }
    }

    /// 超时保护：core 那边的调用万一挂住，也不能让「正在发送」一直转下去。
    private func withTimeout(
        seconds: Double,
        _ work: @escaping () async -> Bool
    ) async -> Bool? {
        await withTaskGroup(of: Bool?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
