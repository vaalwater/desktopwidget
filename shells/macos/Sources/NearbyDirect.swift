import Foundation
import Network
import CryptoKit
import Security
import os.log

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
private let dlReadTimeout: TimeInterval = 20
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
        let deadline = Date().addingTimeInterval(dlReadTimeout)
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
            guard let self, !self.closing else { return }
            self.connection.send(content: frame, completion: .contentProcessed { _ in })
        }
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
    private var pathKey = ""
    /// 正在拨号的端点 + 起始时间，防重复拨号。
    private var dialing: [String: Date] = [:]
    private var discovered: [String: (name: String, plat: String, at: Date, endpoint: NWEndpoint?)] = [:]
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

        running = true
        NSLog("direct: listener/browser 已启动, 名字=%@ id=%@", localName, localID)
        attachConnector(core)

        // 设备靠心跳续期；顺手把断掉的连接重连上。
        heartbeat?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: dlHeartbeat, repeats: true) { [weak self] _ in
            self?.tick()
        }
        t.tolerance = 2
        heartbeat = t
        watchPath()
    }

    /// 网络一换，旧链路和旧端点全是废的：整个直连层重建一次，逼浏览器重新发现。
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
            NSLog("direct: 网络路径变化 → 重建直连层 (%@)", key)
            self.restart()
        }
        pm.start(queue: .main)
        pathMonitor = pm
    }

    private func restart() {
        guard running else { return }
        stop()
        start()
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
        let ctx = Unmanaged.passUnretained(self).toOpaque()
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

    private func tick() {
        guard running else { return }
        lock.lock()
        let stale = links.values.filter { Date().timeIntervalSince($0.lastSeen) > dlIdleTimeout }
        let live = Array(links.values)
        let alive = Set(links.keys)
        // 只有链路真挂着的设备才续期在线状态；断网后还一直喂 last_seen 的话，
        // 核心会永远认为对方在线，消息就发进黑洞。
        let confirmed = discovered.filter { alive.contains($0.key) }
        let retry = discovered.filter {
            !alive.contains($0.key) && Date().timeIntervalSince($0.value.at) < 45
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
            if let endpoint = item.endpoint { dial(pid: id, endpoint: endpoint) }
        }
    }

    // MARK: - 发现与连接

    private func handle(_ results: Set<NWBrowser.Result>) {
        NSLog("direct: 浏览结果 %d 条", results.count)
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
                discovered[pid] = (name.isEmpty ? pid : name, plat.isEmpty ? "ios" : plat, Date(), result.endpoint)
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
            discovered[pid] = item
        } else {
            // 对端主动连进来的：路径里没有它的端点，靠链路本身维持在线。
            discovered[pid] = (name.isEmpty ? pid : name, plat.isEmpty ? "ios" : plat, Date(), nil)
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

    /// 数据帧只带通道号，不知道是哪边开的：先按对端开的找，再按自己开的找。
    private func channel(for link: DirectPeerLink, id: UInt32) -> DirectChannel? {
        guard let pid = link.peerID else { return nil }
        lock.lock()
        let ch = channels[ChannelKey(peer: pid, id: id, inbound: true)]
            ?? channels[ChannelKey(peer: pid, id: id, inbound: false)]
        lock.unlock()
        return ch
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
            // 对端开了一条通道：建队列交给 Rust 服务。
            let rc: Int32
            if isShell, let core {
                rc = da_shell_serve_direct(core, Unmanaged.passRetained(ch).toOpaque(), dlRead, dlWrite, dlClose, dlFree)
            } else if let core {
                rc = da_transfer_serve_direct(core, Unmanaged.passRetained(ch).toOpaque(), dlRead, dlWrite, dlClose, dlFree)
            } else {
                rc = -1
            }
            if rc != 0 {
                Self.log.error("serve direct failed: \(rc, privacy: .public)")
                lock.lock()
                channels.removeValue(forKey: key)
                lock.unlock()
                ch.markClosed()
            }
            if !payload.isEmpty { ch.push(payload) }

        case dlKindData:
            channel(for: link, id: chanID)?.push(payload)

        case dlKindClose:
            lock.lock()
            var ch = channels.removeValue(forKey: ChannelKey(peer: link.peerID ?? "", id: chanID, inbound: true))
            if ch == nil {
                ch = channels.removeValue(forKey: ChannelKey(peer: link.peerID ?? "", id: chanID, inbound: false))
            }
            lock.unlock()
            ch?.markClosed()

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
        guard let link else { return false }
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
    fileprivate func openOutbound(coreID: String) -> UnsafeMutableRawPointer? {
        guard running else { return nil }
        lock.lock()
        let connected = links[coreID] != nil
        lock.unlock()
        guard connected else { return nil }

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
        channels[key] = ch
        lock.unlock()
        guard send(kind: dlKindOpen, channel: id, to: coreID, payload: Data()) else {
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
    return ch.read(into: buf, cap: Int(cap))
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
    ch.link?.send(kind: dlKindClose, channel: ch.id, to: ch.peerID, payload: Data())
}

private func dlFree(_ stream: UnsafeMutableRawPointer?) {
    guard let stream else { return }
    Unmanaged<DirectChannel>.fromOpaque(stream).release()
}

private func dlOpen(_ ctx: UnsafeMutableRawPointer?, _ peerID: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard let ctx, let peerID else { return nil }
    let link = Unmanaged<DirectLinkService>.fromOpaque(ctx).takeUnretainedValue()
    return link.openOutbound(coreID: String(cString: peerID))
}
