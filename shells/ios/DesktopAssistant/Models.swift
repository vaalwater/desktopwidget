import Foundation

/// 与 Rust `da-types` 的 `TransferSnapshot` 同构。
/// 字段名用 snake_case 解码，UI 层保持 Swift 习惯的 camelCase。

struct Peer: Decodable, Identifiable, Hashable {
    var id: String = ""
    var name: String = ""
    var platform: String = ""
    var status: String = ""
    var trusted: Bool = false
    var group: String = ""
    /// 本机给这台设备写的备注。
    var note: String = ""
    var lastSeen: Int64 = 0
    var address: String?
    var caps: [String] = []
    /// 对端聚会（房间）端口；0 = 对端没开房。
    var gamePort: UInt16 = 0

    enum CodingKeys: String, CodingKey {
        case id, name, platform, status, trusted, address, caps, group, note
        case lastSeen = "last_seen"
        case gamePort = "game_port"
    }

    var isOnline: Bool { status == "online" || status == "busy" }
    var displayGroup: String {
        let g = group.trimmingCharacters(in: .whitespacesAndNewlines)
        return g.isEmpty ? "未分组" : g
    }
    var platformLabel: String {
        switch platform {
        case "macos": return "Mac"
        case "ios": return "iPhone"
        case "windows": return "Windows"
        case "android": return "Android"
        case "local": return "本机"
        default: return "设备"
        }
    }
}

struct TransferJob: Decodable, Identifiable {
    var id: String = ""
    var peerID: String = ""
    var peerName: String = ""
    var direction: String = "send"
    var state: String = ""
    var fileName: String = ""
    var size: UInt64 = 0
    var transferred: UInt64 = 0
    var sha256OK: Bool?
    var error: String?
    var note: String?
    var savePath: String?
    /// 发出去那份文件在自己这边的绝对路径（发送成功后也保留，用来查看/转发/重发）。
    var sourcePath: String?
    var kind: String = "file"
    var text: String?
    var createdAt: Int64 = 0
    var updatedAt: Int64 = 0
    /// 收藏：收藏的消息不会被保留期清理，收藏的文件也不会被物理删除。
    var favorite: Bool = false
    /// 离线排队、对方上线后自动补发的那条：提醒列表靠它筛选。
    var autoSent: Bool = false
    /// 已从文件页清空：只在文件列表隐藏，聊天记录仍保留到过期。
    var filesCleared: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, direction, state, size, transferred, error, note, kind, text, favorite
        case autoSent = "auto_sent"
        case filesCleared = "files_cleared"
        case peerID = "peer_id"
        case peerName = "peer_name"
        case fileName = "file_name"
        case sha256OK = "sha256_ok"
        case savePath = "save_path"
        case sourcePath = "source_path"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    var isOutgoing: Bool { direction == "send" }
    var isText: Bool { kind == "text" }
    var isDone: Bool { state == "received" }
    var isActive: Bool { state == "sending" || state == "receiving" }
    var isFailed: Bool { state == "failed" || state == "canceled" }
    var isPending: Bool { state == "queued" || state == "waiting_connection" }

    var isImage: Bool {
        ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp"]
            .contains((fileName as NSString).pathExtension.lowercased())
    }

    /// 与 macOS 壳一致的四态：灰 / 橙 / 绿 / 红。
    var statusColorName: String {
        switch state {
        case "received": return "green"
        case "sending", "receiving": return "orange"
        case "failed": return "red"
        default: return "gray"
        }
    }

    var statusLabel: String {
        switch state {
        case "waiting_connection": return "等待"
        case "queued": return "待发送"
        case "sending": return "发送中"
        case "receiving": return "接收中"
        case "received": return "已送达"
        case "failed": return "失败"
        case "canceled": return "已取消"
        default: return state
        }
    }

    var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    var timeLabel: String {
        let date = Date(timeIntervalSince1970: TimeInterval(createdAt))
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}

struct Notice: Decodable, Identifiable {
    var seq: UInt64 = 0
    var kind: String = ""
    var title: String = ""
    var body: String = ""
    var at: Int64 = 0
    var id: UInt64 { seq }
}

struct TransferSnapshot: Decodable {
    var selfID: String = ""
    var selfName: String = ""
    var code: String = ""
    var running: Bool = false
    var receiveDir: String = ""
    var peers: [Peer] = []
    var jobs: [TransferJob] = []
    var notifications: [Notice] = []
    var eventSeq: UInt64 = 0
    var error: String?
    /// 消息保留天数（0 = 永久），默认 90。
    var retentionDays: UInt32 = 90

    enum CodingKeys: String, CodingKey {
        case selfID = "self_id"
        case selfName = "self_name"
        case code, running, peers, jobs, notifications, error
        case receiveDir = "receive_dir"
        case eventSeq = "event_seq"
        case retentionDays = "retention_days"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        selfID = try c.decodeIfPresent(String.self, forKey: .selfID) ?? ""
        selfName = try c.decodeIfPresent(String.self, forKey: .selfName) ?? ""
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? ""
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        receiveDir = try c.decodeIfPresent(String.self, forKey: .receiveDir) ?? ""
        peers = try c.decodeIfPresent([Peer].self, forKey: .peers) ?? []
        jobs = try c.decodeIfPresent([TransferJob].self, forKey: .jobs) ?? []
        notifications = try c.decodeIfPresent([Notice].self, forKey: .notifications) ?? []
        eventSeq = try c.decodeIfPresent(UInt64.self, forKey: .eventSeq) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error)
        retentionDays = try c.decodeIfPresent(UInt32.self, forKey: .retentionDays) ?? 90
    }

    func jobs(for peerID: String) -> [TransferJob] {
        jobs.filter { $0.peerID == peerID }.sorted { $0.createdAt < $1.createdAt }
    }

    func pendingSendCount(for peerID: String) -> Int {
        jobs.filter {
            $0.peerID == peerID && $0.isOutgoing && ($0.isPending || $0.state == "sending")
        }.count
    }

    func pendingReceiveCount(for peerID: String) -> Int {
        jobs.filter { $0.peerID == peerID && !$0.isOutgoing && $0.state == "receiving" }.count
    }

    func todaySummary(for peerID: String) -> (sent: Int, received: Int, bytes: UInt64) {
        let calendar = Calendar.current
        let today = jobs.filter {
            $0.peerID == peerID &&
            $0.isDone &&
            calendar.isDateInToday(Date(timeIntervalSince1970: TimeInterval($0.createdAt)))
        }
        return (
            today.filter(\.isOutgoing).count,
            today.filter { !$0.isOutgoing }.count,
            today.reduce(0) { $0 + $1.size }
        )
    }

    var inbox: [TransferJob] {
        jobs.filter { !$0.isOutgoing && $0.isDone && !$0.isText }.sorted { $0.createdAt > $1.createdAt }
    }
}