import Foundation
import UIKit

/// 首次启动默认名：机型 + 随机水果，例如「iPhone13-小橘子」。
enum DeviceNaming {
    static let fruits = [
        "小橘子", "小柚子", "小苹果", "小草莓", "小桃子", "小葡萄",
        "小荔枝", "小西瓜", "小柠檬", "小芒果", "小樱桃", "小菠萝",
        "小蓝莓", "小石榴", "小椰子", "小杏子", "小梨子", "小柿子"
    ]

    static var modelName: String {
        var info = utsname()
        uname(&info)
        let identifier = withUnsafeBytes(of: &info.machine) { raw -> String in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        let map: [String: String] = [
            "iPhone14,5": "iPhone13", "iPhone14,2": "iPhone13",
            "iPhone14,3": "iPhone13", "iPhone14,4": "iPhone13",
            "iPhone14,7": "iPhone14", "iPhone14,8": "iPhone14",
            "iPhone15,2": "iPhone15", "iPhone15,3": "iPhone15",
            "iPhone15,4": "iPhone15", "iPhone15,5": "iPhone15",
            "iPhone16,1": "iPhone15", "iPhone16,2": "iPhone15",
            "iPhone17,1": "iPhone16", "iPhone17,2": "iPhone16",
            "iPhone17,3": "iPhone16", "iPhone17,4": "iPhone16",
            "iPhone17,5": "iPhone16e",
            "iPhone18,1": "iPhone17", "iPhone18,2": "iPhone17",
            "iPhone18,3": "iPhone17", "iPhone18,4": "iPhone17",
            "iPhone18,5": "iPhone17"
        ]
        return map[identifier] ?? "iPhone"
    }

    static func randomName(excluding old: String? = nil) -> String {
        var candidate = "\(modelName)-\(fruits.randomElement() ?? "小橘子")"
        for _ in 0..<4 where candidate == old {
            candidate = "\(modelName)-\(fruits.randomElement() ?? "小橘子")"
        }
        return candidate
    }
}

/// 只负责「SwiftUI ↔ Rust 传输会话」的桥接与轮询。
/// 所有 UI 状态都从同一份 JSON 快照派生，和 macOS 壳保持同一条数据源。
@MainActor
final class TransferStore: ObservableObject {
    @Published private(set) var snapshot = TransferSnapshot()
    @Published private(set) var lastError: String?
    @Published private(set) var localPaths: [String: URL] = [:]
    @Published private(set) var deviceName = ""
    /// 「文件」角标：上次看过文件页之后新进来的文件数。
    @Published private(set) var unreadFiles = 0
    private static let filesSeenAtKey = "daFilesSeenAt"
    @Published private(set) var needsNameSetup = false

    private static let deviceNameKey = "daDeviceName"
    /// 「已发送」提醒：看过的最后一条时间（秒级时间戳）。
    private static let sentSeenAtKey = "daSentSeenAt"

    /// 每台设备还没读的来信条数（只算对方发来、已经收到的消息）。
    @Published private(set) var unreadChat: [String: Int] = [:]
    private static let chatSeenKey = "daChatSeenAt"

    var totalUnreadChat: Int { unreadChat.values.reduce(0, +) }

    private var chatSeenMap: [String: Int64] {
        let raw = UserDefaults.standard.dictionary(forKey: Self.chatSeenKey) as? [String: Double] ?? [:]
        return raw.mapValues { Int64($0) }
    }

    /// 打开某个会话 / 会话里来了新消息都算已读，只推进这台设备的水位。
    func markChatSeen(_ peerID: String) {
        guard !peerID.isEmpty, peerID != "external-local" else { return }
        var raw = UserDefaults.standard.dictionary(forKey: Self.chatSeenKey) as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        if let old = raw[peerID], old >= now - 1 { return }
        raw[peerID] = now
        UserDefaults.standard.set(raw, forKey: Self.chatSeenKey)
        if unreadChat[peerID] != nil {
            unreadChat.removeValue(forKey: peerID)
        }
    }

    /// 离线排队、对方上线后自动补发成功的消息（core 打 auto_sent 标记）。
    var autoSentJobs: [TransferJob] {
        snapshot.jobs
            .filter { $0.autoSent }
            .sorted { $0.updatedAt < $1.updatedAt }
    }

    var sentUnread: Int {
        let seen = Int64(UserDefaults.standard.integer(forKey: Self.sentSeenAtKey))
        return autoSentJobs.filter { $0.updatedAt > seen }.count
    }

    func markSentSeen() {
        guard let last = autoSentJobs.last else { return }
        let seen = max(Int64(UserDefaults.standard.integer(forKey: Self.sentSeenAtKey)), last.updatedAt)
        UserDefaults.standard.set(Int(seen), forKey: Self.sentSeenAtKey)
        objectWillChange.send()
    }

    private var session: OpaquePointer?
    private var timer: Timer?
    private var ledgerTimer: Timer?
    private var refreshQueued = false
    private static let coreEventCallback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { ctx in
        guard let ctx else { return }
        let store = Unmanaged<TransferStore>.fromOpaque(ctx).takeUnretainedValue()
        DispatchQueue.main.async { store.coreStateChanged() }
    }
    private var powerObserver: NSObjectProtocol?
    private var directObserver: NSObjectProtocol?
    private var lastEventSeq: UInt64 = 0
    private var peerCodes: [String: String] = [:]

    var isRunning: Bool { session != nil }

    /// 给备忘桥用的裸句柄。备忘和传输共用同一个 Core。
    var rawSession: UnsafeMutableRawPointer? {
        session.map { UnsafeMutableRawPointer($0) }
    }

    init() {
        let savedName = UserDefaults.standard.string(forKey: Self.deviceNameKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let generatedName = DeviceNaming.randomName()
        if let savedName, !savedName.isEmpty {
            // 旧版本默认名是系统名「iPhone」/「iPhone13」，迁移成「机型-水果」；自定义名不动。
            let placeholder = savedName.range(
                of: #"^iPhone\s*\d*$"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
            if placeholder {
                deviceName = generatedName
                UserDefaults.standard.set(generatedName, forKey: Self.deviceNameKey)
            } else {
                deviceName = savedName
            }
        } else {
            deviceName = generatedName
            needsNameSetup = true
        }
        // 核心日志落盘：真机上 stderr 不进系统日志，出问题时把这个文件拷出来看。
        // 先告诉核心本地时区，否则日志里是 UTC，对着手机时间查一直差 8 小时。
        _ = da_log_set_timezone_offset(Int32(TimeZone.current.secondsFromGMT()))
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let logPath = caches.appendingPathComponent("da-core.log").path
            _ = logPath.withCString { da_log_set_file($0) }
        }
        guard let s = da_transfer_session_new() else {
            lastError = "传输会话初始化失败"
            return
        }
        session = s
        _ = deviceName.withCString { da_transfer_session_set_name(s, $0) }
        // 设备 id 由本机身份公钥派生：重装/删数据后 id 会跟着身份一起变，不会出现
        // 「id 还是旧的、钥匙是新的」这种把对端配对搞崩的组合。必须在 start 之前设置。
        _ = DLCrypto.deviceIDHex().withCString { da_transfer_session_set_device_id(s, $0) }
        // 游戏也用同一个 id：房主靠它认出「同一台设备又连了一条」，不去占两个座位。
        _ = DLCrypto.deviceIDHex().withCString { da_game_set_self_id($0) }
        _ = da_transfer_session_start(s)
        _ = da_transfer_session_announce(s)
        // 事件驱动：core 一有变化就叫我们，不用再每秒钟拉一次快照。
        _ = da_transfer_session_set_event_callback(
            s, Unmanaged.passUnretained(self).toOpaque(), Self.coreEventCallback
        )
        refresh()
        loadLocalPaths()
        // 主路径是 core 的事件回调；这个 10 秒心跳只是兜底（万一漏了事件，
        // 界面最多旧 10 秒），省电档下仍然停掉。
        timer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard !PowerMode.saverActive else { return }
                self?.refresh()
            }
        }
        // 备忘收件箱必须由「App 级」的定时器来吞：以前只有备忘页活着时才 drain，
        // 用户停在聊天页时对端发来的行就一直躺在队列里，看起来像「半天才同步」。
        // 0.4 秒一轮，比人的反应快，又不至于费电。
        ledgerTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard !PowerMode.saverActive else { return }
                self?.pumpLedgerInbox()
            }
        }
        ledgerTimer?.tolerance = 0.1
        if let ledgerTimer { RunLoop.main.add(ledgerTimer, forMode: .common) }

        powerObserver = NotificationCenter.default.addObserver(
            forName: PowerMode.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard !PowerMode.saverActive else { return }
                self?.refresh()
            }
        }
        timer?.tolerance = 0.2
        RunLoop.main.add(timer!, forMode: .common)

        // 无路由器直连（AWDL）：开关一变就起停，别等下次启动。
        directObserver = NotificationCenter.default.addObserver(
            forName: .daDirectLinkChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncDirectLink() }
        }
        syncDirectLink()
    }

    /// 把会话交给直连层：本机 id + 设备名一起带过去，开关开着才真起广播。
    func syncDirectLink() {
        guard let session else { return }
        var buf = [CChar](repeating: 0, count: 64)
        guard da_transfer_session_self_id(session, &buf, buf.count) == 0 else { return }
        let ownID = String(cString: buf)
        DirectLinkService.shared.attach(
            core: session,
            localID: ownID,
            name: deviceName,
            platform: "ios",
            shell: false
        )
        if DirectLink.shared.enabled {
            DirectLinkService.shared.start()
        } else {
            DirectLinkService.shared.stop()
        }
    }

    deinit {
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
        if let directObserver { NotificationCenter.default.removeObserver(directObserver) }
        timer?.invalidate()
        if let session { da_transfer_session_free(session) }
    }

    #if DEBUG
    /// 布局回归用的假数据，只在 DA_IOS_DEMO=1 时注入。
    static var demoJobs: [TransferJob] {
        let now = Int64(Date().timeIntervalSince1970)
        var a = TransferJob()
        a.id = "demo-1"; a.peerID = "p1"; a.peerName = "书房的 Mac mini"
        a.direction = "receive"; a.state = "received"; a.kind = "file"
        a.fileName = "会议记录.pdf"; a.size = 2_400_000; a.transferred = 2_400_000
        a.createdAt = now - 3600 * 5; a.updatedAt = a.createdAt; a.favorite = true
        var b = TransferJob()
        b.id = "demo-2"; b.peerID = "p2"; b.peerName = "阿伟的手机"
        b.direction = "send"; b.state = "received"; b.kind = "text"
        b.text = "文件收到了，谢谢！"; b.createdAt = now - 3600 * 2; b.updatedAt = b.createdAt
        var c = TransferJob()
        c.id = "demo-3"; c.peerID = "p2"; c.peerName = "阿伟的手机"
        c.direction = "receive"; c.state = "received"; c.kind = "file"
        c.fileName = "海边日落.png"; c.size = 5_100_000; c.transferred = 5_100_000
        c.createdAt = now - 600; c.updatedAt = c.createdAt
        var d = TransferJob()
        d.id = "demo-4"; d.peerID = "p1"; d.peerName = "书房的 Mac mini"
        d.direction = "receive"; d.state = "received"; d.kind = "file"
        d.fileName = "assets.zip"; d.size = 88_000_000; d.transferred = 88_000_000
        d.createdAt = now - 86400 * 3; d.updatedAt = d.createdAt
        return [a, b, c, d]
    }
    #endif

    func refresh() {
        // 只挡后台；不能挡 .inactive——冷启动时 Scene 变 active 比 UIApplication
        // 状态早一步，低电量模式下自动轮询又停摆，会被卡成「永远空列表」。
        // 例外：攥着后台收尾时间时要照常刷新，否则任务传完也发现不了，白白耗到过期。
        guard backgroundTask != .invalid || UIApplication.shared.applicationState != .background
        else { return }
        guard let session else { return }
        var buffer = [CChar](repeating: 0, count: 256 * 1024)
        let rc = buffer.withUnsafeMutableBufferPointer {
            da_transfer_session_snapshot(session, $0.baseAddress, $0.count)
        }
        guard rc == 0 else {
            lastError = "读取传输状态失败"
            return
        }
        let json = String(cString: buffer)
        do {
            let decoded = try JSONDecoder().decode(TransferSnapshot.self, from: Data(json.utf8))
            snapshot = decoded
            lastError = decoded.error
            // 第一次装（没有记录）就把「现在」当已读时间，不把历史文件算成未读。
            let seenKey = Self.filesSeenAtKey
            if UserDefaults.standard.object(forKey: seenKey) == nil {
                UserDefaults.standard.set(Double(Date().timeIntervalSince1970), forKey: seenKey)
            }
            let seenAt = Int64(UserDefaults.standard.double(forKey: seenKey))
            unreadFiles = decoded.jobs.filter {
                !$0.isOutgoing && $0.isDone && !$0.isText && $0.createdAt > seenAt
            }.count

            // 第一次装（没有记录）就把现有设备全部标成已读，别把历史聊天算成未读。
            if UserDefaults.standard.object(forKey: Self.chatSeenKey) == nil {
                let now = Date().timeIntervalSince1970
                var raw = Dictionary(uniqueKeysWithValues: decoded.peers.map { ($0.id, now) })
                raw["__init__"] = now
                UserDefaults.standard.set(raw, forKey: Self.chatSeenKey)
            }
            let chatSeen = chatSeenMap
            var unread: [String: Int] = [:]
            for job in decoded.jobs
            where !job.isOutgoing && job.isDone && job.isText
                && !job.peerID.isEmpty && job.peerID != "external-local" {
                if job.createdAt > (chatSeen[job.peerID] ?? 0) {
                    unread[job.peerID, default: 0] += 1
                }
            }
            if unread != unreadChat { unreadChat = unread }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DA_IOS_DEMO"] == "1" {
                snapshot.jobs = Self.demoJobs + decoded.jobs
            }
            if ProcessInfo.processInfo.environment["DA_IOS_LOG_CODE"] == "1" {
                NSLog("DAIOS code=%@ port_running=%d", decoded.code, decoded.running ? 1 : 0)
            }
            #endif
            if decoded.eventSeq != lastEventSeq {
                lastEventSeq = decoded.eventSeq
            }
            syncBackgroundGrace()
        } catch {
            lastError = "状态解析失败：\(error.localizedDescription)"
        }
    }

    /// 看过文件页 / 助手会话就把角标清掉。
    func markFilesSeen() {
        UserDefaults.standard.set(Double(Date().timeIntervalSince1970), forKey: Self.filesSeenAtKey)
        if unreadFiles != 0 { unreadFiles = 0 }
    }

    // MARK: - 后台收尾

    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// 已经用掉这段后台时间：挂起前不要反复申请，否则会被系统判滥用。
    private var backgroundGraceUsed = false

    private var inFlightCount: Int {
        snapshot.jobs.filter { $0.isActive }.count
    }

    /// 切到后台：还有文件在传就申请一小段额外时间，让它尽量落盘。
    func appDidEnterBackground() {
        guard !backgroundGraceUsed, backgroundTask == .invalid, inFlightCount > 0 else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "da-transfer-finish") { [weak self] in
            // 时间到：系统马上要挂起进程，先把在传的标成中断，别让界面卡在「传输中」。
            Task { @MainActor in self?.handleBackgroundExpiry() }
        }
    }

    /// 回到前台：没用完的后台时间立刻还回去。
    func appDidBecomeActive() {
        backgroundGraceUsed = false
        endBackgroundTask()
    }

    /// 每次刷新后对齐一次：任务都结束了就把后台时间还掉。
    private func syncBackgroundGrace() {
        if inFlightCount == 0 {
            endBackgroundTask()
        } else if UIApplication.shared.applicationState == .background {
            appDidEnterBackground()
        }
    }

    private func handleBackgroundExpiry() {
        backgroundGraceUsed = true
        if let session {
            for job in snapshot.jobs where job.isActive {
                _ = job.id.withCString { da_transfer_session_cancel(session, $0) }
            }
        }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// core 说「有变化了」。网络线程上可能一秒叫很多次，合并成 80ms 一次快照。
    /// core 有任何变化（包括「收到一帧备忘」）就叫一声，备忘那边据此立刻对表。
    static let ledgerNudge = Notification.Name("da.transfer.ledgerNudge")

    /// 吞掉备忘收件箱：不管用户现在停在哪一页，帧到了就落盘。
    private func pumpLedgerInbox() {
        guard let session = rawSession else { return }
        // 注意：这里的 handle 是「传输会话」，跟备忘那套 `da_ledger_*` 同一把钥匙；
        // `da_shell_ledger_tick` 要的是 macOS 壳的指针，拿这个会话指针去喂会直接崩。
        guard let json = LedgerUnreadStore.readJSON(64 * 1024, { (buf, cap) in
            da_ledger_tick(session, buf, cap)
        }) else { return }
        // `[]` 表示这一轮没有任何备忘真的变了，就不用惊动界面。
        guard json != "[]", !json.isEmpty else { return }
        NotificationCenter.default.post(name: Self.ledgerNudge, object: nil)
    }

    private func coreStateChanged() {
        // 先叫一声再节流：备忘帧到了就该马上处理，不能等 refresh 攒到 80ms 之后。
        NotificationCenter.default.post(name: Self.ledgerNudge, object: nil)
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.refreshQueued = false
            self.refresh()
        }
    }

    /// 修改本机在局域网里显示的名字；首次启动引导和设置页共用。
    func setDeviceName(_ raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        deviceName = name
        UserDefaults.standard.set(name, forKey: Self.deviceNameKey)
        needsNameSetup = false
        guard let session else { return }
        _ = name.withCString { da_transfer_session_set_name(session, $0) }
        _ = da_transfer_session_announce(session)
    }

    /// 开房/散房时把聚会端口写进广播包，客人就不用再猜 47901。0 = 没开房。
    func setGamePort(_ port: UInt16) {
        guard let session else { return }
        _ = da_transfer_session_set_game_port(session, port)
    }

    /// 回到前台时立即广播，别等下一个 3 秒心跳。
    func announce() {
        guard let session else { return }
        _ = da_transfer_session_announce(session)
    }

    // MARK: - 设备口令

    func code(for peerID: String) -> String? {
        if let cached = peerCodes[peerID], !cached.isEmpty { return cached }
        if let saved = PeerCodeStore.code(for: peerID) {
            peerCodes[peerID] = saved
            return saved
        }
        // 对方加我时会把它的口令一起带过来，内核里存着，直接拿来用。
        if let core = corePeerCode(peerID) {
            peerCodes[peerID] = core
            return core
        }
        return nil
    }

    /// 读内核里配对时存下的对方口令（双向配对后由 Rust 侧持有）。
    private func corePeerCode(_ peerID: String) -> String? {
        guard let session else { return nil }
        var buf = [CChar](repeating: 0, count: 16)
        let rc = peerID.withCString { p in
            da_transfer_session_peer_code(session, p, &buf, buf.count)
        }
        guard rc == 0 else { return nil }
        let code = String(cString: buf)
        return code.isEmpty ? nil : code
    }

    func setCode(_ code: String, for peerID: String) {
        peerCodes[peerID] = code
        PeerCodeStore.set(code, for: peerID)
    }

    /// 口令验证通过才加入「我的设备」，同时记住口令和分组。
    func verifyAndAdd(_ peer: Peer, code: String, group: String) async -> Int32 {
        guard let session else { return -1 }
        let peerID = peer.id
        let group = group.trimmingCharacters(in: .whitespacesAndNewlines)
        let rc: Int32 = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = peerID.withCString { p in
                    code.withCString { c in
                        group.withCString { g in
                            da_transfer_session_verify_peer(session, p, c, g)
                        }
                    }
                }
                continuation.resume(returning: result)
            }
        }
        if rc == 0 {
            setCode(code, for: peerID)
            refresh()
        }
        return rc
    }

    func forget(_ peer: Peer) {
        guard let session else { return }
        _ = peer.id.withCString { da_transfer_session_forget_peer(session, $0) }
        peerCodes.removeValue(forKey: peer.id)
        PeerCodeStore.remove(for: peer.id)
        refresh()
    }

    /// 改设备分组；空字符串 = 移回「未分组」。设备没配对会返回失败。
    @discardableResult
    func setGroup(_ group: String, for peer: Peer) -> Bool {
        guard let session else { return false }
        let rc = peer.id.withCString { id in
            group.withCString { da_transfer_session_set_peer_group(session, id, $0) }
        }
        refresh()
        return rc == 0
    }

    /// 改设备备注；空字符串 = 清掉。
    @discardableResult
    func setNote(_ note: String, for peer: Peer) -> Bool {
        guard let session else { return false }
        let rc = peer.id.withCString { id in
            note.withCString { da_transfer_session_set_peer_note(session, id, $0) }
        }
        refresh()
        return rc == 0
    }

    // MARK: - 发送

    @discardableResult
    func sendText(_ text: String, to peer: Peer, code: String) -> Bool {
        guard let session else { return false }
        let ok = peer.id.withCString { p in
            text.withCString { t in
                code.withCString { c in
                    da_transfer_session_send_text(session, p, t, c, nil)
                }
            }
        }
        refresh()
        if ok != 0 { lastError = "文本发送失败，请确认口令正确" }
        return ok == 0
    }

    @discardableResult
    func sendFile(at url: URL, note: String?, to peer: Peer, code: String) -> Bool {
        guard let session else { return false }
        // 先在本机留一份长期副本，临时目录里的原件过几天就没了。
        let stable = (try? stageOutgoingFile(url)) ?? url
        let before = Set(snapshot.jobs.map(\.id))
        let ok = peer.id.withCString { p in
            stable.path.withCString { path in
                code.withCString { c in
                    if let note, !note.isEmpty {
                        return note.withCString { n in
                            da_transfer_session_send(session, p, path, c, n)
                        }
                    }
                    return da_transfer_session_send(session, p, path, c, nil)
                }
            }
        }
        refresh()
        if ok == 0 {
            if let job = snapshot.jobs.first(where: {
                !before.contains($0.id) &&
                $0.peerID == peer.id &&
                $0.fileName == stable.lastPathComponent &&
                $0.isOutgoing
            }) {
                rememberLocalPath(stable, for: job.id)
            }
        } else {
            lastError = "文件发送失败，请确认口令正确"
        }
        return ok == 0
    }

    /// 后台发文件：core 里要先 stat、建 job、起线程，主线程上直接调会把整页冻住。
    /// 返回 nil 表示调用还没回来（超时由调用方判断）。
    func sendFileDetached(at url: URL, note: String?, to peer: Peer, code: String) async -> Bool {
        guard let session else {
            lastError = "传输会话未就绪"
            return false
        }
        let before = Set(snapshot.jobs.map(\.id))
        let peerID = peer.id
        // 大文件复制放到后台，别卡住聊天页。
        let stable: URL = await Task.detached(priority: .userInitiated) { [url] in
            (try? self.stageOutgoingFile(url)) ?? url
        }.value
        let path = stable.path
        let rc: Int32 = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let r = peerID.withCString { p in
                    path.withCString { pa in
                        code.withCString { c in
                            if let note, !note.isEmpty {
                                return note.withCString { n in
                                    da_transfer_session_send(session, p, pa, c, n)
                                }
                            }
                            return da_transfer_session_send(session, p, pa, c, nil)
                        }
                    }
                }
                continuation.resume(returning: r)
            }
        }
        NSLog("DAIOS forward file rc=%d path=%@ peer=%@", rc, stable.path, peer.id)
        refresh()
        if rc == 0 {
            if let job = snapshot.jobs.first(where: {
                !before.contains($0.id) &&
                $0.peerID == peer.id &&
                $0.fileName == stable.lastPathComponent &&
                $0.isOutgoing
            }) {
                rememberLocalPath(stable, for: job.id)
            }
            return true
        }
        lastError = "文件发送失败，请确认对方在线、口令正确"
        return false
    }

    /// 后台发文本，理由同上。
    func sendTextDetached(_ text: String, to peer: Peer, code: String) async -> Bool {
        guard let session else {
            lastError = "传输会话未就绪"
            return false
        }
        let peerID = peer.id
        let rc: Int32 = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let r = peerID.withCString { p in
                    text.withCString { t in
                        code.withCString { c in
                            da_transfer_session_send_text(session, p, t, c, nil)
                        }
                    }
                }
                continuation.resume(returning: r)
            }
        }
        NSLog("DAIOS forward text rc=%d peer=%@", rc, peer.id)
        refresh()
        if rc == 0 { return true }
        lastError = "文本发送失败，请确认对方在线、口令正确"
        return false
    }

    /// 外部 App（微信「用其它方式打开」、文件 App）交过来的文件：
    /// 先复制进沙盒临时目录（源 URL 的授权是临时的），再交给 core 登记成一条已收到的消息。
    /// 返回落盘后的位置，失败返回 nil 并把原因写进 lastError。
    func ingestExternalFile(_ url: URL, note: String? = nil) -> URL? {
        guard let session else { return nil }
        let before = Set(snapshot.jobs.map(\.id))
        let staged: URL
        do {
            staged = try stagePickedFile(url)
        } catch {
            lastError = "外部文件读取失败：\(error.localizedDescription)"
            return nil
        }
        let rc = staged.path.withCString { p in
            if let note, !note.isEmpty {
                return note.withCString { n in da_transfer_session_ingest_file(session, p, n) }
            }
            return da_transfer_session_ingest_file(session, p, nil)
        }
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
        refresh()
        guard rc == 0 else {
            lastError = "文件登记失败，可能是文件不可读或已损坏"
            return nil
        }
        if let job = snapshot.jobs.first(where: {
            !before.contains($0.id) && !$0.isOutgoing && $0.fileName == url.lastPathComponent
        }), let saved = localURL(for: job) {
            return saved
        }
        return nil
    }

    /// 重发一条失败的消息：沿用原记录（不新增一条），重新入队等对方。
    /// 返回 false 时 `lastError` 里是原因。
    @discardableResult
    func retry(_ job: TransferJob) -> Bool {
        guard let session else {
            lastError = "传输会话未就绪"
            return false
        }
        let rc = job.id.withCString { da_transfer_session_retry(session, $0) }
        guard rc == 0 else {
            var buf = [CChar](repeating: 0, count: 1024)
            // 这个接口成功时返回 0，不返回长度：只能按 C 字符串读到结尾。
            _ = da_transfer_last_error(&buf, buf.count)
            let reason = String(cString: buf)
            lastError = reason.isEmpty ? "重新发送失败" : reason
            return false
        }
        lastError = nil
        return true
    }

    func localURL(for job: TransferJob) -> URL? {
        if let path = job.savePath, !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: path) { return url }
        }
        // 重装 / 迁移后旧的绝对路径会失效，按文件名回落到当前接收目录。
        let rebased = receiveDirectory.appendingPathComponent(job.fileName)
        if FileManager.default.fileExists(atPath: rebased.path) { return rebased }
        // 自己发出去的文件：原件的绝对路径最靠得住（发送成功后也保留着）。
        if job.isOutgoing, let src = job.sourcePath, !src.isEmpty,
           FileManager.default.fileExists(atPath: src) {
            return URL(fileURLWithPath: src)
        }
        // 再看内存里的登记，再按文件名去 Sent 里找（重启后也找得回来）。
        if let known = localPaths[job.id], FileManager.default.fileExists(atPath: known.path) {
            return known
        }
        if job.isOutgoing && !job.isText {
            let sent = sentDirectory.appendingPathComponent(job.fileName)
            if FileManager.default.fileExists(atPath: sent.path) { return sent }
        }
        return localPaths[job.id]
    }

    // MARK: - 设置

    func refreshCode() {
        guard let session else { return }
        _ = da_transfer_session_refresh_code(session)
        refresh()
    }

    func clearFinished() {
        guard let session else { return }
        // 发出的文件另存在 Documents/Sent 里，核心只删接收目录，这里顺手把 Sent 里的也删掉。
        let sentPath = sentDirectory.standardizedFileURL.path + "/"
        let recvPath = receiveDirectory.standardizedFileURL.path + "/"
        for job in snapshot.jobs where job.isDone && !job.favorite && !job.isText && !job.filesCleared {
            guard let url = localURL(for: job) else { continue }
            let path = url.standardizedFileURL.path
            if path.hasPrefix(sentPath) || path.hasPrefix(recvPath) {
                try? FileManager.default.removeItem(at: url)
            }
            LedgerRefIndex.forget(path: path)
            localPaths.removeValue(forKey: job.id)
        }
        saveLocalPaths()
        _ = da_transfer_session_clear_finished(session)
        refresh()
    }

    // MARK: - 收藏与保留期

    /// 收藏 / 取消收藏单条消息。收藏的文件不会被保留期清理。
    func setFavorite(_ job: TransferJob, _ on: Bool) {
        guard let session else { return }
        _ = job.id.withCString { da_transfer_session_set_favorite(session, $0, on ? 1 : 0) }
        refresh()
    }

    /// 删除一条消息；接收目录里的文件一起删。返回是否删掉。
    @discardableResult
    func delete(_ job: TransferJob) -> Bool {
        guard let session else { return false }
        // 记下将被删掉的本机文件路径，删完顺手清掉备忘里的 hash 索引项。
        let doomedPath = localURL(for: job)?.path
        let rc = job.id.withCString { da_transfer_session_delete_job(session, $0) }
        if let doomedPath { LedgerRefIndex.forget(path: doomedPath) }
        // 自己发出去的那份本地副本也一起清掉，否则 Sent 里会攒一堆没人认领的文件。
        if rc == 0, let local = localPaths[job.id] {
            if local.path.hasPrefix(sentDirectory.path + "/") {
                try? FileManager.default.removeItem(at: local)
            }
            LedgerRefIndex.forget(path: local.path)
            localPaths.removeValue(forKey: job.id)
            saveLocalPaths()
        }
        refresh()
        return rc == 0
    }

    /// 删除单个文件：磁盘上的文件删掉、从文件页移除，聊天里的那条消息保留，
    /// 只是显示成「文件已删除」。返回是否删掉。
    @discardableResult
    func clearFile(_ job: TransferJob) -> Bool {
        guard let session else { return false }
        let rc = job.id.withCString { da_transfer_session_clear_job_file(session, $0) }
        guard rc == 0 else { return false }
        // 核心只管接收目录；自己发出去的那份 Sent 副本在这里补删。
        if let local = localURL(for: job) {
            let path = local.standardizedFileURL.path
            if path.hasPrefix(sentDirectory.standardizedFileURL.path + "/") {
                try? FileManager.default.removeItem(at: local)
                localPaths.removeValue(forKey: job.id)
                saveLocalPaths()
            }
            LedgerRefIndex.forget(path: path)
        }
        refresh()
        return true
    }

    /// 消息保留天数，0 = 永久。
    func setRetention(days: UInt32) {
        guard let session else { return }
        _ = da_transfer_session_set_retention(session, days)
        refresh()
    }

    /// 清理 N 天前的消息；返回 (消息条数, 物理删除的文件数)。
    @discardableResult
    func prune(days: UInt32) -> (Int, Int) {
        guard let session else { return (0, 0) }
        var files: UInt32 = 0
        let msgs = da_transfer_session_prune(session, days, &files)
        // 过期清理会物理删文件，把指向已删文件的 hash 索引项一起清掉。
        LedgerRefIndex.pruneMissing()
        refresh()
        return (Int(max(0, msgs)), Int(files))
    }

    func cancel(_ job: TransferJob) {
        guard let session else { return }
        _ = job.id.withCString { da_transfer_session_cancel(session, $0) }
        refresh()
    }

    /// 把用户的文件复制进沙盒临时目录，避免 security-scoped URL 在异步发送时失效。
    func stagePickedFile(_ url: URL) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("outbox/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: dest)
        return dest
    }

    var receiveDirectory: URL {
        URL(fileURLWithPath: snapshot.receiveDir)
    }

    // MARK: - 发出的文件：本地留一份

    /// 发出去的文件不能只留在系统临时目录里：iOS 会定期清空 tmp，
    /// 照片这种大文件往往更快被清掉，于是过一阵点消息就提示「文件不在本机」。
    /// 这里统一放进 Application Support/Sent，和「收件」一样长期保存。
    nonisolated var sentDirectory: URL {
        // 和「收件」放在同一个 Documents 下，文件 App 里也能看到，用户要另存也方便。
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sent", isDirectory: true)
        if !FileManager.default.fileExists(atPath: base.path) {
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
        return base
    }

    /// 把要发的文件复制进 Sent（已在接收目录 / Sent 里的直接复用），返回可长期使用的地址。
    nonisolated func stageOutgoingFile(_ url: URL) throws -> URL {
        let path = url.standardizedFileURL.path
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        // 已经在 Documents（收件箱或 Sent）里的文件不用再复制一份。
        if path.hasPrefix(documents + "/") {
            return url
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let dir = sentDirectory
        var dest = dir.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: dest.path) {
            let base = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            var i = 1
            repeat {
                let name = ext.isEmpty ? "\(base)-\(i)" : "\(base)-\(i).\(ext)"
                dest = dir.appendingPathComponent(name)
                i += 1
            } while FileManager.default.fileExists(atPath: dest.path)
        }
        try FileManager.default.copyItem(at: url, to: dest)
        return dest
    }

    /// 记住某条消息对应的本地文件，并落盘——否则重启后发出的文件就找不回来了。
    func rememberLocalPath(_ url: URL, for jobID: String) {
        localPaths[jobID] = url
        saveLocalPaths()
    }

    private static var localPathsFile: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopAssistant", isDirectory: true)
        if !FileManager.default.fileExists(atPath: base.path) {
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }
        return base.appendingPathComponent("sent_paths.json")
    }

    private func saveLocalPaths() {
        let map = localPaths.mapValues { $0.path }
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: Self.localPathsFile, options: .atomic)
    }

    private func loadLocalPaths() {
        guard let data = try? Data(contentsOf: Self.localPathsFile),
              let raw = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        var live: [String: URL] = [:]
        for (id, path) in raw where FileManager.default.fileExists(atPath: path) {
            live[id] = URL(fileURLWithPath: path)
        }
        if live.count != raw.count { localPaths = live; saveLocalPaths() } else { localPaths = live }
    }
}