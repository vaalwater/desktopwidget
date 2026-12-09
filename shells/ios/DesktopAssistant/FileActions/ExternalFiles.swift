// 外部文件入口：微信「用其它方式打开」、文件 App 分享、AirDrop 存到仔坞。
// 统一走 TransferStore.ingestExternalFile，把文件落进接收目录并登记成一条消息，
// 之后就能在「文件」页用同一套长按菜单处理（拆分、解压、打印、分享、转发）。

import Foundation
import SwiftUI

/// 外部打开 URL 的中转站。
/// 冷启动时 SwiftUI 可能在我们订阅之前就把 URL 送过来，直接挂在某个 View 上会丢；
/// 统一先进总线，RootView 起来后再取走。
@MainActor
final class ExternalOpenBus: ObservableObject {
    static let shared = ExternalOpenBus()

    @Published private(set) var urls: [URL] = []
    private var lastAccepted: [String: Date] = [:]

    /// App / Scene 收到 openURL 就调这里。2 秒内同一路径重复投递直接忽略。
    func deliver(_ url: URL) {
        guard url.isFileURL else { return }
        let key = url.path
        if let at = lastAccepted[key], Date().timeIntervalSince(at) < 2 { return }
        lastAccepted[key] = Date()
        urls = [url]
    }

    func consume() { urls = [] }

    /// 取走并清空；没有待处理 URL 时返回 nil。
    func take() -> [URL]? {
        guard !urls.isEmpty else { return nil }
        let pending = urls
        urls = []
        return pending
    }
}

enum ExternalFileIntake {
    /// 「助手」这一档会话的 peer：优先用快照里的，没有就造一个占位。
    @MainActor
    static func assistantPeer(in store: TransferStore) -> Peer {
        if let peer = store.snapshot.peers.first(where: { $0.id == peerID }) {
            return peer
        }
        var peer = Peer()
        peer.id = peerID
        peer.name = "助手"
        peer.platform = "local"
        peer.status = "online"
        peer.trusted = true
        peer.group = "本机"
        return peer
    }

    static let peerID = "external-local"

    struct Result {
        /// 第一个成功落盘的文件，用来直接弹出「文件工具」。
        var first: URL?
        /// 成功的文件数。
        var accepted = 0
        /// 失败原因（仅在没有一个成功时给出）。
        var error: String?
    }

    /// 一次外部打开可能带多个 URL（多选分享），逐个入库。
    @MainActor
    static func accept(_ urls: [URL], store: TransferStore) -> Result {
        var result = Result()
        for url in urls where url.isFileURL {
            if let saved = store.ingestExternalFile(url) {
                result.accepted += 1
                if result.first == nil { result.first = saved }
            } else if result.error == nil {
                result.error = store.lastError ?? "无法读取这个文件"
            }
        }
        if result.accepted == 0, result.error == nil, urls.isEmpty {
            result.error = "没有收到可打开的文件"
        }
        return result
    }
}