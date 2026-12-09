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
    @Published private(set) var needsNameSetup = false

    private static let deviceNameKey = "daDeviceName"

    private var session: OpaquePointer?
    private var timer: Timer?
    private var powerObserver: NSObjectProtocol?
    private var lastEventSeq: UInt64 = 0
    private var peerCodes: [String: String] = [:]

    var isRunning: Bool { session != nil }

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
        guard let s = da_transfer_session_new() else {
            lastError = "传输会话初始化失败"
            return
        }
        session = s
        _ = deviceName.withCString { da_transfer_session_set_name(s, $0) }
        _ = da_transfer_session_start(s)
        _ = da_transfer_session_announce(s)
        refresh()
        // 0.6s→1s：收文件/消息对 1 秒的延迟无感，少掉四成唤醒。
        // 省电档下整个自动轮询停掉（"关闭同步"），切回档位/回前台/进文件页时再补一次。
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard !PowerMode.saverActive else { return }
                self?.refresh()
            }
        }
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
    }

    deinit {
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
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
        // 后台/锁屏不轮询：回到前台由 scenePhase 主动刷一次。
        guard UIApplication.shared.applicationState == .active else { return }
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
        } catch {
            lastError = "状态解析失败：\(error.localizedDescription)"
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
        return nil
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
        if ok != 0 { lastError = "文本发送失败，请确认对方在线且口令正确" }
        return ok == 0
    }

    @discardableResult
    func sendFile(at url: URL, note: String?, to peer: Peer, code: String) -> Bool {
        guard let session else { return false }
        let before = Set(snapshot.jobs.map(\.id))
        let ok = peer.id.withCString { p in
            url.path.withCString { path in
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
                $0.fileName == url.lastPathComponent &&
                $0.isOutgoing
            }) {
                localPaths[job.id] = url
            }
        } else {
            lastError = "文件发送失败，请确认对方在线且口令正确"
        }
        return ok == 0
    }

    func localURL(for job: TransferJob) -> URL? {
        if let path = job.savePath, !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: path) { return url }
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
}