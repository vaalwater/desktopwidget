// 全局「打开某台设备的会话」路由。
// 转发页可能挂在任意 Tab 的 sheet 里，成功后统一交给根视图去收口：
// 根视图切到「网邻」并把会话页弹出来，各调用点不用各写一遍 cover。

import SwiftUI

@MainActor
final class ChatRouter: ObservableObject {
    static let shared = ChatRouter()

    /// 待打开的会话设备。根视图消费后会置空。
    @Published private(set) var peer: Peer?

    /// 让当前打开的会话页先收起（可能是根视图弹的，也可能是「网邻」自己弹的）。
    /// 换目标设备时先关再开，避免两个 cover 互相顶掉。
    @Published private(set) var dismissToken = 0

    func open(_ peer: Peer) {
        self.peer = peer
    }

    func consume() {
        peer = nil
    }

    func dismissChats() {
        dismissToken &+= 1
    }
}
