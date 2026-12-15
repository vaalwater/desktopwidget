import Foundation
import Network
import CryptoKit
import Security
import os.log

/// 直连数据面的细粒度追踪：闭包里调不了变参 NSLog，这里统一走 Logger。
private let dlTrace = Logger(subsystem: "com.rongweiwei.docklet", category: "direct-trace")

/// 无路由器直连（AWDL / Network framework）。
///
/// 数据面和 Rust 的约定见 `da_ffi.h`：Rust 只认「一条能读写的通道」。
/// 通道由这里的 TCP 连接承载：一条连接上按 4 字节通道号多路复用，
/// 每帧在线路上是 `4 字节长度 + 4 字节通道号 + 1 字节类型 + 负载`。
///
/// 发现走 Bonjour（`_ziwoo-da._tcp`），参数打开 `includePeerToPeer`
/// 才会走 Apple 点对点 Wi-Fi（AWDL），否则只走普通 Wi-Fi / 以太网。
///
/// 只在用户打开开关时才起 listener/browser，退出或关掉立刻全部停掉。

private let dlServiceType = "_ziwoo-da._tcp"
private let dlKindData: UInt8 = 0
private let dlKindOpen: UInt8 = 1
private let dlKindClose: UInt8 = 2
/// 握手帧：告诉对端「我是谁」，不进通道表。
private let dlKindHello: UInt8 = 3
private let dlKindPing: UInt8 = 4
/// 主动下线：让对端立刻判离线，不必等读超时。
private let dlKindBye: UInt8 = 5

/// OPEN 帧的用途标记：空 = 文件传输，`"game"` = 聚会游戏。
/// 两条线共用同一条链路，靠它把新通道分给对应的服务，免得两边抢着读同一条流。
private let dlUseGame = "game"

/// 开通道时用的上下文：同一个服务，但要记住这条通道是给谁的。
private final class DLConnectorCtx {
    let service: DirectLinkService
    let game: Bool

    init(_ service: DirectLinkService, game: Bool) {
        self.service = service
        self.game = game
    }
}

/// 无负载控制帧：4 字节长度 = 5（通道号 4 + 类型 1），通道号 0。
private func dlControlFrame(_ kind: UInt8) -> Data {
    var frame = Data()
    let len: UInt32 = 5
    frame.append(UInt8((len >> 24) & 0xFF))
    frame.append(UInt8((len >> 16) & 0xFF))
    frame.append(UInt8((len >> 8) & 0xFF))
    frame.append(UInt8(len & 0xFF))
    frame.append(contentsOf: [0, 0, 0, 0, kind] as [UInt8])
    return frame
}
private let dlMaxFrame = 64 * 1024
/// 握手后每个帧的负载都走 ChaChaPoly：12 字节 nonce + 密文 + 16 字节 tag。
private let dlProtoVersion = "ziwoo-da-v1"
/// 通道读一次最多阻塞这么久就交还控制权（返回 -1 当 WouldBlock），
/// 让 Rust 侧的 deadline 说了算。以前这里用 20 秒一次性阻塞，把上层的
/// 900ms / 10s 超时全吞掉了。
private let dlReadPoll: TimeInterval = 0.2
/// 数据帧日志限流（只报前 40 条，够看清握手就够了）。
private var dlRxDataLogged = 0
/// 这么久没收到任何字节就当连接死了。
private let dlIdleTimeout: TimeInterval = 30
private let dlHeartbeat: TimeInterval = 8

/// 一条逻辑通道。Rust 的线程在 `read` 上阻塞等数据，所以队列要带条件变量。
final class DirectChannel {
    let id: UInt32
    let peerID: String
    weak var link: DirectLinkService?

    private let cond = NSCondition()
    private var inbox = Data()
    private var closed = false

    init(id: UInt32, peerID: String, link: DirectLinkService?) {
        self.id = id
        self.peerID = peerID
        self.link = link
    }

    func push(_ data: Data) {
        cond.lock()
        if !closed { inbox.append(data) }
        cond.broadcast()
        cond.unlock()
    }

    func markClosed() {
        cond.lock()
        closed = true
        cond.broadcast()
        cond.unlock()
    }

    /// >0 读到的字节数，0 = 对端关闭，-1 = 超时（交给 Rust 当 WouldBlock）。
    func read(into buf: UnsafeMutablePointer<UInt8>, cap: Int) -> Int32 {
        cond.lock()
        defer { cond.unlock() }
        // 一轮最多等一小片就交还 -1：Rust 侧靠 WouldBlock 自己算 deadline。
        let deadline = Date().addingTimeInterval(dlReadPoll)
        while inbox.isEmpty && !closed {
            if !cond.wait(until: deadline) && inbox.isEmpty {
                return -1
            }
        }
        if inbox.isEmpty { return 0 }
        let n = min(cap, inbox.count)
        inbox.copyBytes(to: buf, count: n)
        inbox.removeFirst(n)
        return Int32(n)
    }
}

/// 一条到某个 peer 的 TCP 连接。
final class DirectPeerLink {
    let connection: NWConnection
    /// nil 表示还没收到 hello。
    var peerID: String?
    /// 谁发起的：本地 id 表示我们 dial 出去，对端 id 表示对端连进来。重复连接靠它去重。
    var initiator: String
    var lastSeen = Date()
    /// 收包缓冲，按连接挂；只在 service 的锁里读写。
    var buffer = Data()
    /// 本次连接的随机盐，hello 里互换，给 HKDF 加随机性。
    let salt = DLCrypto.randomSalt()
    /// 握手算出的双向密钥；nil 表示还没握手完。
    var sendKey: SymmetricKey?
    var recvKey: SymmetricKey?

    private let sendQueue = DispatchQueue(label: "docklet.direct.send")
    private var closing = false

    /// 这条链路是不是我们自己拨出去的：通道号按奇偶分给两端，靠它定自己用哪一边。
    let outbound: Bool

    init(connection: NWConnection, initiator: String, outbound: Bool) {
        self.connection = connection
        self.initiator = initiator
        self.outbound = outbound
    }

    func send(_ frame: Data) {
        sendQueue.async { [weak self] in
            guard let self, !self.closing else {
                dlTrace.notice("发帧被丢弃：链路已关")
                return
            }
            self.connection.send(content: frame, completion: .contentProcessed { err in
                if let err {
                    dlTrace.notice("NWConnection 发送失败 err=\(String(describing: err), privacy: .public)")
                }
            })
        }
    }

    /// 只读一眼关闭标记（send 的 debug 用）。
    var isClosing: Bool {
        sendQueue.sync { closing }
    }

    func close() {
        sendQueue.async { [weak self] in
            guard let self, !self.closing else { return }
            self.closing = true
            self.connection.cancel()
        }
    }

    /// 发一个 bye 再断开：让对端立刻判离线，而不是干等读超时。
    /// bye 必须等写完成再 cancel，否则会跟着队列一起被丢掉。
    func byeAndClose() {
        sendQueue.async { [weak self] in
            guard let self, !self.closing else { return }
            self.closing = true
            self.connection.send(
                content: dlControlFrame(dlKindBye),
                completion: .contentProcessed { [weak self] _ in
                    self?.connection.cancel()
                }
            )
        }
    }
}

final class DirectLinkService: NSObject {
    static let shared = DirectLinkService()

    /// 有没有在跑（开关 + 已启动）。
    private(set) var running = false

    private var core: OpaquePointer?
    /// macOS 壳用 `da_shell_*`，iOS 用 `da_transfer_session_*`。
    private var isShell = false
    private var localID = ""
    private var localName = ""
    private var platform = "macos"
    /// 聚会游戏的房主句柄。有它时，带 game 标记的入站通道交给游戏，而不是文件传输。
    private var gameHost: OpaquePointer?
    /// 传给 Rust 的连接器上下文必须活着：Rust 只存裸指针。
    private var transferCtx: DLConnectorCtx?
    private var gameCtx: DLConnectorCtx?

    private var listener: NWListener?
    private var browser: NWBrowser?
    private lazy var parameters: NWParameters = {
        let p = NWParameters.tcp
        // 开关一开就允许走 Apple 点对点 Wi-Fi（AWDL）。
        p.includePeerToPeer = true
        return p
    }()

    private let lock = NSRecursiveLock()
    /// 已握手的连接，按设备 id 索引。
    private var links: [String: DirectPeerLink] = [:]
    /// 还没握手的连接，按对象身份索引，hello 到了再挂到 links 上。
    private var unbound: [ObjectIdentifier: DirectPeerLink] = [:]
    /// 通道的键。通道号是每台设备自己分配的，只拿通道号当 key 会串台：
    /// 两台设备都用 2 号，或者同一条链路上两边各自开的第一条都是 2 号，
    /// 后来的会把先来的覆盖掉，数据就投喂给错的通道了。
    private struct ChannelKey: Hashable {
        let peer: String
        let id: UInt32
        let inbound: Bool
    }
    private var channels: [ChannelKey: DirectChannel] = [:]
    /// 发现到但还没连上的设备，心跳时拿来重连。
    /// 网络路径变化（拔网线 / 断 Wi-Fi / 连上路由）时要整层重建。
    private var pathMonitor: NWPathMonitor?
    /// 防抖：切网时接口连跳好几次，攒一次重建。
    private var rebuildWork: DispatchWorkItem?
    /// 上一次浏览结果的条数，仅用于日志降噪。
    private var lastSeenCount = -1
    private var pathKey = ""
    /// 正在拨号的端点 + 起始时间，防重复拨号。
    private var dialing: [String: Date] = [:]
    private var discovered: [String: Seen] = [:]

    /// 发现到的一台设备。`backoff` / `lastTry` 只给「发现却没连上」的重拨用，
    /// 不这样就会每 8 秒全量重拨一次，攒出一堆 NWConnection。
    private struct Seen {
        var name: String
        var plat: String
        /// 最后一次被浏览到的时间。
        var at: Date
        var endpoint: NWEndpoint?
        var lastTry: Date
        var backoff: TimeInterval
    }
    private var nextChannel: UInt32 = 1
    private var heartbeat: Timer?

    private static let log = Logger(subsystem: "com.rongweiwei.docklet", category: "direct")

    /// 长期身份密钥：只生成一次，用来做 ECDH 与指纹固定。
    private static let identityKey = DLCrypto.identity

    // MARK: - 起停

    /// 核心会话就绪后调用；开关打开才真正起 listener/browser。
    func attach(core: OpaquePointer?, localID: String, name: String, platform: String, shell: Bool) {
        self.core = core
        self.localID = localID
        self.localName = name
        self.platform = platform
        self.isShell = shell
    }

    func start() {
        NSLog("direct: start 被调用 core=%@ id=%@ running=%@",
              core == nil ? "nil" : "ok", localID, running ? "yes" : "no")
        guard let core, !localID.isEmpty, !running else {
            NSLog("direct: start 跳过（core/本地 id 未就绪，或已在跑）")
            return
        }
        _ = core

        startDiscovery()

        running = true
        NSLog("direct: listener/browser 已启动, 名字=%@ id=%@", localName, localID)
        attachConnector(core)
        installGameConnector()

        // 设备靠心跳续期；顺手把断掉的连接重连上。
        heartbeat?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: dlHeartbeat, repeats: true) { [weak self] _ in
            self?.tick()
        }
        t.tolerance = 2
        heartbeat = t
        watchPath()
    }

    /// 起「发现层」：listener + browser。路径变化时只重建这两样。
    private func startDiscovery() {
        do {
            let l = try NWListener(using: parameters)
            l.service = NWListener.Service(
                name: localName.isEmpty ? "仔坞" : localName,
                type: dlServiceType,
                txtRecord: Self.txtRecord(from: ["i": localID, "n": localName, "p": platform])
            )
            l.newConnectionHandler = { [weak self] connection in
                self?.adopt(connection, initiator: nil)
            }
            l.stateUpdateHandler = { state in
                NSLog("direct: listener 状态 %@", String(describing: state))
                if case .failed(let err) = state {
                    Self.log.error("listener failed: \(err.localizedDescription, privacy: .public)")
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            Self.log.error("listener start failed: \(error.localizedDescription, privacy: .public)")
        }

        let b = NWBrowser(for: .bonjourWithTXTRecord(type: dlServiceType, domain: nil), using: parameters)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            self?.handle(results)
        }
        b.stateUpdateHandler = { state in
            if case .failed(let err) = state {
                Self.log.error("browser failed: \(err.localizedDescription, privacy: .public)")
            }
        }
        b.start(queue: .main)
        browser = b
    }

    private func watchPath() {
        guard pathMonitor == nil else { return }
        let pm = NWPathMonitor()
        pm.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let ifaces = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let key = "\(path.status)|\(ifaces)"
            if self.pathKey.isEmpty {
                self.pathKey = key
                return
            }
            guard key != self.pathKey else { return }
            self.pathKey = key
            NSLog("direct: 网络路径变化 (%@)", key)
            self.scheduleDiscoveryRebuild()
        }
        pm.start(queue: .main)
        pathMonitor = pm
    }

    /// 网络路径变了：listener/browser 绑的是旧接口，必须重建才能重新发现。
    /// 但已有链路不能碰 —— 整层 stop+start 会把正在进行的传输、正在打的游戏
    /// 一起断掉（对端还显示在线，数据却发不出去）。真挂掉的连接自己会走
    /// .failed / .cancelled，由 drop(link:) 收尾。
    private func rebuildDiscovery() {
        guard running else { return }
        NSLog("direct: 网络路径变化 → 重建发现层（已有链路保留）")
        listener?.cancel()
        browser?.cancel()
        listener = nil
        browser = nil
        startDiscovery()
    }

    /// 切网时接口会连跳好几次（Wi-Fi 掉 → awdl0 起来 → 再变化），
    /// 攒 1.5 秒再重建一次，别跟着跳几次建几次。
    private func scheduleDiscoveryRebuild() {
        rebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rebuildDiscovery() }
        rebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func stop() {
        NSLog("direct: stop 被调用 running=%@", running ? "yes" : "no")
        guard running else { return }
        running = false
        heartbeat?.invalidate()
        heartbeat = nil

        pathMonitor?.cancel()
        pathMonitor = nil
        listener?.cancel()
        browser?.cancel()
        listener = nil
        browser = nil

        lock.lock()
        let live = Array(links.values) + Array(unbound.values)
        let half = channels.values
        channels.removeAll()
        links.removeAll()
        unbound.removeAll()
        discovered.removeAll()
        lock.unlock()
        // 先告诉对端「我下线了」，再关连接；否则对端要等读超时才判离线，界面上会一直显示在线。
        // 注意必须等写完的回调里再 cancel：直接 cancel 会把还在排队的 bye 丢掉。
        live.forEach { $0.byeAndClose() }
        half.forEach { $0.markClosed() }
    }

    private func attachConnector(_ core: OpaquePointer) {
        let box = DLConnectorCtx(self, game: false)
        transferCtx = box
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        let rc: Int32
        if isShell {
            rc = da_shell_set_direct_connector(core, ctx, dlOpen, dlRead, dlWrite, dlClose, dlFree)
        } else {
            rc = da_transfer_set_direct_connector(core, ctx, dlOpen, dlRead, dlWrite, dlClose, dlFree)
        }
        if rc != 0 {
            Self.log.error("direct connector attach failed: \(rc, privacy: .public)")
        }
    }

    /// 游戏那条出站通道。必须和「我是不是房主」解耦：
    /// 进别人房间的设备没有房主句柄，但它照样要按设备 id 往外拨号。
    private func installGameConnector() {
        guard gameCtx == nil else { return }
        let box = DLConnectorCtx(self, game: true)
        gameCtx = box
        let raw = Unmanaged.passUnretained(box).toOpaque()
        let rc = da_game_set_direct_connector(raw, dlOpen, dlRead, dlWrite, dlClose, dlFree)
        if rc != 0 {
            Self.log.error("game connector attach failed: \(rc, privacy: .public)")
        }
    }

    /// 把游戏房主交给直连服务：带 game 标记的入站通道分给它。
    /// 传 nil 表示房间散了，之后带 game 标记的通道直接丢弃。
    func attachGameHost(_ host: OpaquePointer?) {
        NSLog("[GAME] attachGameHost %@", host == nil ? "nil" : "ok")
        lock.lock()
        gameHost = host
        lock.unlock()
        guard host != nil else { return }
        installGameConnector()
    }

    private func tick() {
        guard running else { return }
        lock.lock()
        let stale = links.values.filter { Date().timeIntervalSince($0.lastSeen) > dlIdleTimeout }
        let live = Array(links.values)
        let alive = Set(links.keys)
        // 只有链路真挂着的设备才续期在线状态；断网后还一直喂 last_seen 的话，
        // 核心会永远认为对方在线，消息就发进黑洞。
        let confirmed = discovered.filter { alive.contains($0.key) }
        let now = Date()
        let retry = discovered.filter {
            // 只有「最近还看得见（45s 内）」且「退避时间到了」的才重拨。
            !alive.contains($0.key)
                && now.timeIntervalSince($0.value.at) < 45
                && now.timeIntervalSince($0.value.lastTry) >= $0.value.backoff
        }
        lock.unlock()

        stale.forEach { drop(link: $0) }

        // 安静 30 秒就判死，所以必须主动说话：每 8 秒给每条链路发一个空心跳。
        let ping = dlControlFrame(dlKindPing)
        for link in live { link.send(ping) }
        for (id, item) in confirmed {
            register(coreID: id, name: item.name, plat: item.plat)
        }
        for (id, item) in retry {
            guard let endpoint = item.endpoint else { continue }
            // 拨一次就把退避翻倍（上限 32s），连上之后由 bind 重置回心跳间隔。
            lock.lock()
            if var fresh = discovered[id] {
                fresh.lastTry = now
                fresh.backoff = min(32, fresh.backoff * 2)
                discovered[id] = fresh
            }
            lock.unlock()
            dial(pid: id, endpoint: endpoint)
        }
    }

    // MARK: - 发现与连接

    private func handle(_ results: Set<NWBrowser.Result>) {
        // Bonjour 结果集变动很勤，只在条数真变了的时候记一行，别刷日志。
        if results.count != lastSeenCount {
            lastSeenCount = results.count
            dlTrace.debug("浏览结果 \(results.count, privacy: .public) 条")
        }
        guard running else { return }
        for result in results {
            let pid = Self.peerID(of: result)
            if !pid.isEmpty, pid == localID { continue }
            let name = Self.txtValue(of: result, key: "n")
            let plat = Self.txtValue(of: result, key: "p")
            let key = String(describing: result.endpoint)

            lock.lock()
            // 12 秒没连上的拨号记录作废，避免一条僵死的端点把重连一直挡住。
            for (k, at) in dialing where Date().timeIntervalSince(at) > 12 {
                dialing.removeValue(forKey: k)
            }
            let busy = dialing[key] != nil || (!pid.isEmpty && links[pid] != nil)
            if !busy { dialing[key] = Date() }
            if !pid.isEmpty {
                let old = discovered[pid]
                discovered[pid] = Seen(
                    name: name.isEmpty ? pid : name,
                    plat: plat.isEmpty ? "ios" : plat,
                    at: Date(),
                    endpoint: result.endpoint,
                    lastTry: old?.lastTry ?? .distantPast,
                    backoff: old?.backoff ?? dlHeartbeat
                )
            }
            lock.unlock()

            // TXT 里没带 id 也要连：真正身份由 hello 报，连上再认人。
            guard !busy else { continue }
            dial(pid: pid, endpoint: result.endpoint)
        }
    }

    private static func txtValue(of result: NWBrowser.Result, key: String) -> String {
        guard case let .bonjour(txt) = result.metadata else { return "" }
        if case let .string(v)? = txt.getEntry(for: key) { return v }
        return ""
    }

    private static func peerID(of result: NWBrowser.Result) -> String {
        txtValue(of: result, key: "i")
    }

    /// 发现即连；两边同时连会产生两条连接，由 hello 里的设备 id 去重。
    private func dial(pid: String, endpoint: NWEndpoint) {
        let conn = NWConnection(to: endpoint, using: parameters)
        adopt(conn, initiator: localID)
    }

    private func adopt(_ connection: NWConnection, initiator: String?) {
        guard running else {
            connection.cancel()
            return
        }
        // initiator 为空表示对端连进来的，握手前还不知道它是谁。
        // 有 initiator 说明是我们拨出去的；nil 是对端连进来。
        let link = DirectPeerLink(connection: connection, initiator: initiator ?? "", outbound: initiator != nil)
        lock.lock()
        unbound[ObjectIdentifier(link)] = link
        lock.unlock()

        connection.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link else { return }
            switch state {
            case .ready:
                self.sendHello(link)
                self.read(link)
            case .failed(let err):
                NSLog("direct: 连接失败 %@", String(describing: err))
                self.drop(link: link)
            case .cancelled:
                NSLog("direct: 连接被取消")
                self.drop(link: link)
            default:
                break
            }
        }
        connection.start(queue: .main)
    }

    private func sendHello(_ link: DirectPeerLink) {
        let pub = Self.identityKey.publicKey.rawRepresentation.base64EncodedString()
        let payload = Data("\(localID)\u{1f}\(localName)\u{1f}\(platform)\u{1f}\(pub)\u{1f}\(link.salt.base64EncodedString())".utf8)
        var frame = Data()
        appendFrame(kind: dlKindHello, channel: 0, payload: payload, to: &frame)
        link.send(frame)
    }

    /// 认领一条连接：去重、登记、通知 Rust。
    private func bind(_ link: DirectPeerLink, peerID pid: String, name: String, plat: String) {
        NSLog("direct: 链路就绪 peer=%@ name=%@", pid, name)
        var replaced: DirectPeerLink?
        var victims: [DirectChannel] = []

        lock.lock()
        unbound.removeValue(forKey: ObjectIdentifier(link))
        let existing = links[pid]
        // 两条连接都能用时，留「发起方 id 更小」的那条，两端算出来结果一致。
        if let existing, existing !== link, existing.initiator <= link.initiator {
            lock.unlock()
            Self.log.info("direct duplicate dropped: \(pid, privacy: .public)")
            link.close()
            return
        }
        if let existing, existing !== link {
            replaced = existing
            victims = takeChannels(pid)
        }
        links[pid] = link
        link.peerID = pid
        link.lastSeen = Date()
        if var item = discovered[pid] {
            item.name = name.isEmpty ? pid : name
            item.plat = plat.isEmpty ? "ios" : plat
            item.at = Date()
            item.lastTry = Date()
            item.backoff = dlHeartbeat
            discovered[pid] = item
        } else {
            // 对端主动连进来的：路径里没有它的端点，靠链路本身维持在线。
            discovered[pid] = Seen(
                name: name.isEmpty ? pid : name,
                plat: plat.isEmpty ? "ios" : plat,
                at: Date(),
                endpoint: nil,
                lastTry: Date(),
                backoff: dlHeartbeat
            )
        }
        lock.unlock()

        if let replaced {
            replaced.close()
            victims.forEach { $0.markClosed() }
        }
        Self.log.info("direct connected: \(pid, privacy: .public)")
        register(coreID: pid, name: name.isEmpty ? pid : name, plat: plat.isEmpty ? "ios" : plat)
    }

    private func drop(link: DirectPeerLink) {
        NSLog("direct: 链路断开 peer=%@", link.peerID ?? "(未绑定)")
        var victims: [DirectChannel] = []
        lock.lock()
        unbound.removeValue(forKey: ObjectIdentifier(link))
        if let pid = link.peerID, links[pid] === link {
            links.removeValue(forKey: pid)
            victims = takeChannels(pid)
        }
        lock.unlock()
        link.close()
        victims.forEach { $0.markClosed() }
    }

    private func link(for peer: String) -> DirectPeerLink? {
        lock.lock()
        defer { lock.unlock() }
        return links[peer]
    }

    /// 数据帧只带通道号，得先判断它属于「对端开的」还是「本端开的」。
    /// 通道号按奇偶分开：拨号方用奇数、被连方用偶数，看这一位就够。
    /// （以前是先试对端、再试本端，两边号一旦撞上就会把数据投给错的通道。）
    private func channel(for link: DirectPeerLink, id: UInt32) -> DirectChannel? {
        guard id != 0, let pid = link.peerID else { return nil }
        // link.outbound = 这条连接是本端拨出去的 → 本端用奇数、对端用偶数。
        let peerUsesOdd = !link.outbound
        let inbound = (id % 2 == 1) == peerUsesOdd
        lock.lock()
        var ch = channels[ChannelKey(peer: pid, id: id, inbound: inbound)]
        if ch == nil {
            // 奇偶没对上：说明对端的号不按约定分配（旧版本对端、或者号被手工塞过）。
            // 退回两边都试一次，宁可这条数据投得慢，也别直接丢掉——
            // 同时留一条 notice，联调时一眼能看出「这里本来不该发生」。
            let other = !inbound
            ch = channels[ChannelKey(peer: pid, id: id, inbound: other)]
            if ch != nil {
                dlTrace.notice("通道号奇偶不符 pid=\(pid, privacy: .public) chan=\(id, privacy: .public) 按另一侧命中")
            }
        }
        lock.unlock()
        return ch
    }

    /// 通道用完就摘掉。Rust 侧 close 之后如果这里还留着引用，
    /// 通道表会随着一局一局游戏线性变大。
    fileprivate func forget(_ ch: DirectChannel) {
        lock.lock()
        let keys = channels.filter { $0.value === ch }.map(\.key)
        keys.forEach { channels.removeValue(forKey: $0) }
        lock.unlock()
    }

    /// 取走某个设备名下所有通道（调用方持锁）。
    private func takeChannels(_ pid: String) -> [DirectChannel] {
        let mine = channels.filter { $0.value.peerID == pid }
        for (id, _) in mine { channels.removeValue(forKey: id) }
        return Array(mine.values)
    }

    // MARK: - 收

    private func read(_ link: DirectPeerLink) {
        link.connection.receive(minimumIncompleteLength: 1, maximumLength: dlMaxFrame + 64) { [weak self, weak link] data, _, isComplete, error in
            guard let self, let link else { return }
            if let data, !data.isEmpty {
                link.lastSeen = Date()
                self.consume(data, from: link)
            }
            if isComplete || error != nil {
                self.drop(link: link)
                return
            }
            self.read(link)
        }
    }

    private func consume(_ data: Data, from link: DirectPeerLink) {
        var frames: [Data] = []
        lock.lock()
        link.buffer.append(data)
        while link.buffer.count >= 4 {
            let len = link.buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard len > 0, len <= dlMaxFrame + 64 else {
                link.buffer.removeAll()
                break
            }
            guard link.buffer.count >= 4 + len else { break }
            frames.append(link.buffer.subdata(in: 4..<(4 + len)))
            link.buffer.removeSubrange(0..<(4 + len))
        }
        lock.unlock()

        for frame in frames { dispatch(frame, from: link) }
    }

    private func dispatch(_ frame: Data, from link: DirectPeerLink) {
        guard frame.count >= 5 else { return }
        let chanID = frame.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let kind = frame[4]
        if kind != dlKindData || dlRxDataLogged < 40 {
            if kind == dlKindData { dlRxDataLogged += 1 }
            NSLog("[GAME] 收到帧 kind=%u chan=%u len=%d from=%@",
                  kind, chanID, frame.count, link.peerID ?? "未绑定")
        }
        var payload = frame.count > 5 ? frame.subdata(in: 5..<frame.count) : Data()

        // 心跳是空的，只用来刷新 lastSeen，别拿去解密。
        if kind == dlKindPing { return }
        // 对端主动下线：立刻断链并让它从在线列表里掉下去，别等读超时。
        if kind == dlKindBye {
            drop(link: link)
            return
        }
        // hello 是明文（要靠它才能算出密钥），其余一律先解密；解不开说明有人动手脚。
        if kind != dlKindHello {
            guard let key = link.recvKey, let clear = DLCrypto.open(payload, key: key) else {
                Self.log.error("direct decrypt failed, link dropped")
                drop(link: link)
                return
            }
            payload = clear
        }

        switch kind {
        case dlKindHello:
            let parts = String(decoding: payload, as: UTF8.self)
                .split(separator: "\u{1f}", omittingEmptySubsequences: false)
            guard let pid = parts.first.map(String.init), !pid.isEmpty, pid != localID else {
                drop(link: link)
                return
            }
            guard parts.count >= 5,
                  let peerKeyData = Data(base64Encoded: String(parts[3])),
                  let peerKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerKeyData),
                  let peerSalt = Data(base64Encoded: String(parts[4])),
                  let shared = try? Self.identityKey.sharedSecretFromKeyAgreement(with: peerKey)
            else {
                Self.log.error("direct hello without key, link dropped")
                drop(link: link)
                return
            }
            // 报的 id 必须由它自己的公钥算出来，否则是冒用别人的设备 id。
            guard pid == DLCrypto.deviceIDHex(for: peerKey) else {
                Self.log.error("direct id/key mismatch, link dropped: \(pid, privacy: .public)")
                drop(link: link)
                return
            }
            guard DLCrypto.pin(peerID: pid, peerKey: peerKey) else {
                Self.log.error("direct identity changed, refused: \(pid, privacy: .public)")
                drop(link: link)
                return
            }
            // 盐按设备 id 排序拼起来，两端算出的材料一致。
            let salt = localID < pid ? link.salt + peerSalt : peerSalt + link.salt
            link.sendKey = DLCrypto.derive(shared: shared, salt: salt, from: localID, to: pid)
            link.recvKey = DLCrypto.derive(shared: shared, salt: salt, from: pid, to: localID)

            let name = parts.count > 1 ? String(parts[1]) : pid
            let plat = parts.count > 2 ? String(parts[2]) : "ios"
            // 对端连进来的连接，发起人是对端；我们 dial 出去的，发起人是我们自己。
            if link.initiator.isEmpty { link.initiator = pid }
            bind(link, peerID: pid, name: name, plat: plat)

        case dlKindOpen:
            guard let pid = link.peerID, chanID != 0 else { return }
            let key = ChannelKey(peer: pid, id: chanID, inbound: true)
            let ch = DirectChannel(id: chanID, peerID: pid, link: self)
            lock.lock()
            let replaced = channels.updateValue(ch, forKey: key)
            lock.unlock()
            replaced?.markClosed()
            // 对端开了一条通道：按 OPEN 帧的用途交给对应的服务。
            let wantGame = !payload.isEmpty && String(data: payload, encoding: .utf8) == dlUseGame
            lock.lock()
            let host = gameHost
            lock.unlock()
            let rc: Int32
            NSLog("[GAME] inbound open chan=%u wantGame=%@ host=%@ 替换了旧通道=%@",
                  chanID, wantGame ? "yes" : "no", host == nil ? "nil" : "ok",
                  replaced == nil ? "no" : "yes")
            if wantGame {
                if let host {
                    rc = da_game_host_serve_direct(host, Unmanaged.passRetained(ch).toOpaque(), dlRead, dlWrite, dlClose, dlFree)
                } else {
                    Self.log.error("game channel but no room, dropped")
                    rc = -1
                }
            } else if isShell, let core {
                rc = da_shell_serve_direct(core, Unmanaged.passRetained(ch).toOpaque(), dlRead, dlWrite, dlClose, dlFree)
            } else if let core {
                rc = da_transfer_serve_direct(core, Unmanaged.passRetained(ch).toOpaque(), dlRead, dlWrite, dlClose, dlFree)
            } else {
                rc = -1
            }
            if rc != 0 {
                NSLog("[GAME] serve direct failed rc=%d wantGame=%@", rc, wantGame ? "yes" : "no")
                lock.lock()
                channels.removeValue(forKey: key)
                lock.unlock()
                ch.markClosed()
                // rc<0 表示 Rust 没接管这条通道（它只在接管成功后才负责 free），
                // 上面 passRetained 的那次引用得自己还回去，否则每失败一次漏一个对象。
                Unmanaged.passUnretained(ch).release()
            }
            // 不要把 open 帧的 payload 塞进通道：那只是用途标记（"game"），
            // 不是数据。塞进去会让通道字节流多出 4 个字节，Rust 侧按帧长度解析
            // 时得到天文数字，直接判成坏帧把连接关掉。

        case dlKindData:
            if let ch = channel(for: link, id: chanID) {
                ch.push(payload)
                dlTrace.debug("data 帧已投递 pid=\(ch.peerID, privacy: .public) chan=\(ch.id, privacy: .public) len=\(payload.count, privacy: .public)")
            } else {
                NSLog("[GAME] data 帧没找到通道 peer=%@ chan=%u len=%d",
                      link.peerID ?? "nil", chanID, payload.count)
            }

        case dlKindClose:
            // 以前这里用 `link.peerID ?? ""` 直接查表，未握手的链路上进来一条
            // close 会静默匹配不到；统一走 channel(for:)，顺带校验 chanID。
            if let ch = channel(for: link, id: chanID) {
                forget(ch)
                ch.markClosed()
            }

        default:
            break
        }
    }

    // MARK: - 发

    private func appendFrame(kind: UInt8, channel: UInt32, payload: Data, to out: inout Data) {
        let total = 5 + payload.count
        var len = UInt32(total).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        var chan = channel.bigEndian
        withUnsafeBytes(of: &chan) { out.append(contentsOf: $0) }
        out.append(kind)
        out.append(payload)
    }

    fileprivate func send(kind: UInt8, channel: UInt32, to pid: String, payload: Data) -> Bool {
        lock.lock()
        let link = links[pid]
        lock.unlock()
        guard let link else {
            NSLog("[GAME] send 失败: 没有到 %@ 的链路 kind=%u", pid, kind)
            return false
        }
        var body = payload
        if kind != dlKindHello {
            guard let key = link.sendKey, let sealed = DLCrypto.seal(payload, key: key) else {
                Self.log.error("direct encrypt failed: \(pid, privacy: .public)")
                return false
            }
            body = sealed
        }
        var frame = Data()
        appendFrame(kind: kind, channel: channel, payload: body, to: &frame)
        dlTrace.debug("发帧 kind=\(kind, privacy: .public) chan=\(channel, privacy: .public) len=\(frame.count, privacy: .public) link=\(Int(bitPattern: Unmanaged.passUnretained(link).toOpaque()), privacy: .public) closing=\(link.isClosing ? "yes" : "no", privacy: .public)")
        link.send(frame)
        return true
    }

    fileprivate func send(channel ch: DirectChannel, payload: Data) -> Bool {
        // 整段交给连接排队，TCP 自己按序切分，不再手写分片。
        var offset = 0
        while offset < payload.count {
            let end = min(offset + dlMaxFrame - 8, payload.count)
            let slice = payload.subdata(in: offset..<end)
            if !send(kind: dlKindData, channel: ch.id, to: ch.peerID, payload: slice) {
                return false
            }
            offset = end
        }
        return true
    }

    /// 发给某个设备时由 Rust 调用：在当前连接上开一条新通道。
    fileprivate func openOutbound(coreID: String, game: Bool) -> UnsafeMutableRawPointer? {
        guard running else {
            NSLog("[GAME] openOutbound: 直连没在跑")
            return nil
        }
        lock.lock()
        let connected = links[coreID] != nil
        lock.unlock()
        guard connected else {
            NSLog("[GAME] openOutbound: 没有到 %@ 的链路", coreID)
            return nil
        }

        // 通道号两端一起用，靠奇偶分开：拨号方用奇数，被连方用偶数。
        // 两边的计数器各走各的，但奇偶互斥，同一条链路上就不会撞号。
        let initiator = link(for: coreID)?.outbound ?? true
        var id = nextChannel
        nextChannel &+= 1
        if nextChannel == 0 { nextChannel = 1 }
        id = (id << 1) | (initiator ? 1 : 0)
        if id == 0 { id = 1 }

        let key = ChannelKey(peer: coreID, id: id, inbound: false)
        let ch = DirectChannel(id: id, peerID: coreID, link: self)
        lock.lock()
        // 和入站那边一样：同键覆盖时把旧通道关掉，别留一个没人管的对象。
        let replaced = channels.updateValue(ch, forKey: key)
        lock.unlock()
        replaced?.markClosed()
        let mark = game ? Data(dlUseGame.utf8) : Data()
        NSLog("[GAME] openOutbound core=%@ game=%@ chan=%u", coreID, game ? "yes" : "no", id)
        guard send(kind: dlKindOpen, channel: id, to: coreID, payload: mark) else {
            lock.lock()
            channels.removeValue(forKey: key)
            lock.unlock()
            ch.markClosed()
            return nil
        }
        return Unmanaged.passRetained(ch).toOpaque()
    }

    // MARK: - 登记给 Rust

    private func register(coreID: String, name: String, plat: String) {
        guard let core else { return }
        let rc: Int32
        if isShell {
            rc = coreID.withCString { id in
                name.withCString { n in
                    plat.withCString { p in
                        da_shell_register_direct_peer(core, id, n, p)
                    }
                }
            }
        } else {
            rc = coreID.withCString { id in
                name.withCString { n in
                    plat.withCString { p in
                        da_transfer_register_direct_peer(core, id, n, p)
                    }
                }
            }
        }
        if rc != 0 {
            Self.log.error("register direct peer failed: \(rc, privacy: .public)")
        }
    }

    // MARK: - TXT

    /// Bonjour TXT 是「1 字节长度 + key=value」串起来的，自己拼比转 NetService 干净。
    private static func txtRecord(from dict: [String: String]) -> Data {
        var out = Data()
        for (k, v) in dict {
            let entry = Array("\(k)=\(v)".utf8)
            guard entry.count <= 255 else { continue }
            out.append(UInt8(entry.count))
            out.append(contentsOf: entry)
        }
        return out
    }
}

// MARK: - 加密

/// 握手用长期 X25519 身份 + 每次连接的随机盐，HKDF 出双向密钥；
/// 之后每帧负载用 ChaChaPoly 封装。身份首次见到记指纹，之后变了就拒绝。
enum DLCrypto {
    /// 本机身份，进程内只加载一次。
    static let identity: Curve25519.KeyAgreement.PrivateKey = loadIdentity()

    private static let identityService = "com.rongweiwei.docklet.direct"
    private static let identityAccount = "identity-x25519"
    private static let pinPrefix = "daDirectPeerKey."

    static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    /// 身份密钥和数据目录里的 device.json 放一起：同生共死，不会出现
    /// 「设备 id 还在、密钥没了」这种把对端指纹对崩的组合。
    /// macOS 每次 build.sh 都会重新签名，Keychain 的 ACL 会随之失效，所以这里不用 Keychain。
    static func identityURL() -> URL? {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("direct", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        }
        return dir.appendingPathComponent("identity.bin")
    }

    static func loadIdentity() -> Curve25519.KeyAgreement.PrivateKey {
        if let url = identityURL(),
           let data = try? Data(contentsOf: url),
           data.count == 32,
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) {
            return key
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        if let url = identityURL() {
            try? key.rawRepresentation.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        return key
    }

    /// 设备 id = sha256(公钥) 前 16 字节的十六进制，和 da-net 的 device.json 同格式（32 位）。
    /// 对端能据此验证「你报的 id 确实属于你手里的这把钥匙」。
    static func deviceIDHex(for pub: Curve25519.KeyAgreement.PublicKey) -> String {
        SHA256.hash(data: pub.rawRepresentation)
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func deviceIDHex() -> String {
        deviceIDHex(for: identity.publicKey)
    }

    static func derive(shared: SharedSecret, salt: Data, from: String, to: String) -> SymmetricKey {
        let ikm = SymmetricKey(data: shared.withUnsafeBytes { Data($0) })
        let info = Data("\(dlProtoVersion)|\(from)|\(to)".utf8)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: info, outputByteCount: 32)
    }

    static func seal(_ plain: Data, key: SymmetricKey) -> Data? {
        guard let box = try? ChaChaPoly.seal(plain, using: key) else { return nil }
        return box.combined
    }

    static func open(_ sealed: Data, key: SymmetricKey) -> Data? {
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed) else { return nil }
        return try? ChaChaPoly.open(box, using: key)
    }

    /// TOFU：首次见到记下，之后指纹变了就拒绝（重装丢 Keychain 也会触发，删掉对应 key 即可）。
    static func pin(peerID: String, peerKey: Curve25519.KeyAgreement.PublicKey) -> Bool {
        let defaults = UserDefaults.standard
        let key = pinPrefix + peerID
        let fingerprint = peerKey.rawRepresentation.base64EncodedString()
        if let saved = defaults.string(forKey: key) { return saved == fingerprint }
        defaults.set(fingerprint, forKey: key)
        return true
    }
}

// MARK: - C 回调

private func dlRead(_ stream: UnsafeMutableRawPointer?, _ buf: UnsafeMutablePointer<UInt8>?, _ cap: Int32) -> Int32 {
    guard let stream, let buf, cap > 0 else { return -2 }
    let ch = Unmanaged<DirectChannel>.fromOpaque(stream).takeUnretainedValue()
    let n = ch.read(into: buf, cap: Int(cap))
    if n > 0 {
        dlTrace.debug("读回调 pid=\(ch.peerID, privacy: .public) chan=\(ch.id, privacy: .public) n=\(n, privacy: .public)")
    }
    return n
}

private func dlWrite(_ stream: UnsafeMutableRawPointer?, _ buf: UnsafePointer<UInt8>?, _ len: Int32) -> Int32 {
    guard let stream, let buf, len >= 0 else { return -1 }
    let ch = Unmanaged<DirectChannel>.fromOpaque(stream).takeUnretainedValue()
    let data = Data(bytes: buf, count: Int(len))
    guard let link = ch.link else { return -1 }
    return link.send(channel: ch, payload: data) ? len : -1
}

private func dlClose(_ stream: UnsafeMutableRawPointer?) {
    guard let stream else { return }
    let ch = Unmanaged<DirectChannel>.fromOpaque(stream).takeUnretainedValue()
    ch.markClosed()
    // 关掉就从通道表里摘掉，否则一局一局下来表只会变长。
    ch.link?.forget(ch)
    ch.link?.send(kind: dlKindClose, channel: ch.id, to: ch.peerID, payload: Data())
}

private func dlFree(_ stream: UnsafeMutableRawPointer?) {
    guard let stream else { return }
    Unmanaged<DirectChannel>.fromOpaque(stream).release()
}

private func dlOpen(_ ctx: UnsafeMutableRawPointer?, _ peerID: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard let ctx, let peerID else { return nil }
    let box = Unmanaged<DLConnectorCtx>.fromOpaque(ctx).takeUnretainedValue()
    return box.service.openOutbound(coreID: String(cString: peerID), game: box.game)
}
