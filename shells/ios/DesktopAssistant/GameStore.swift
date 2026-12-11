import Foundation
import SwiftUI
import UIKit

// MARK: - 数据模型（全部从 Rust 的 JSON 视图派生）

struct GameSeat: Identifiable, Equatable {
    let seat: Int
    let name: String
    let host: Bool
    let ready: Bool
    let online: Bool
    let auto: Bool
    var id: Int { seat }

    init?(json: [String: Any]) {
        guard let seat = json["seat"] as? Int else { return nil }
        self.seat = seat
        name = json["name"] as? String ?? "?"
        host = json["host"] as? Bool ?? false
        ready = json["ready"] as? Bool ?? false
        online = json["online"] as? Bool ?? false
        auto = json["auto"] as? Bool ?? false
    }

    init(public json: [String: Any]) {
        seat = json["seat"] as? Int ?? 0
        name = json["name"] as? String ?? "?"
        host = json["host"] as? Bool ?? false
        ready = true
        online = json["online"] as? Bool ?? true
        auto = false
    }
}

struct GameSelf: Equatable {
    var word: String?
    var role: String
    var seen: Bool
    var voted: Bool

    var isUndercover: Bool { role == "Undercover" || role == "Blank" }
}

struct GamePhaseInfo: Equatable {
    var kind: String        // reveal / speak / vote / settle
    var speaker: Int?
    var votesIn: Int
    var aliveCount: Int
    var revote: Bool
    var winner: String?
    var order: [Int]
}

struct GameSeatPublic: Identifiable, Equatable {
    var seat: Int
    var name: String
    var host: Bool
    var online: Bool
    var alive: Bool
    var id: Int { seat }
}

extension GameSeatPublic {
    init(public json: [String: Any]) {
        seat = json["seat"] as? Int ?? 0
        name = json["name"] as? String ?? "?"
        host = json["host"] as? Bool ?? false
        online = json["online"] as? Bool ?? true
        alive = json["alive"] as? Bool ?? true
    }
}

struct GameView: Equatable {
    var seat: Int
    var round: Int
    var me: GameSelf
    var phase: GamePhaseInfo
    var seats: [GameSeatPublic]
    var alive: [Int]
    var spoken: [Int]
    var tally: [Int: Int]
    var eliminated: [Int]
    var revealed: [Int: String]
    /// 每个座位的房间分数；空数组表示这一局不计分。
    var credits: [Int]
}

/// 玩法说明：配置里带的，房主选完会下发给所有人，保证大家看到同一份规则。
struct GameInfo: Equatable, Identifiable {
    var id: String
    var name: String
    var subtitle: String = ""
    var min: Int = 0
    var max: Int = 0
    var playable: Bool = false
    var oneLine: String = ""
    var steps: [String] = []
    var tips: [String] = []

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, let name = json["name"] as? String else { return nil }
        self.id = id
        self.name = name
        subtitle = json["subtitle"] as? String ?? ""
        min = json["min"] as? Int ?? 0
        max = json["max"] as? Int ?? 0
        playable = json["playable"] as? Bool ?? false
        let intro = json["intro"] as? [String: Any] ?? [:]
        oneLine = intro["one_line"] as? String ?? ""
        steps = intro["steps"] as? [String] ?? []
        tips = intro["tips"] as? [String] ?? []
    }
}

struct GameOutcome: Equatable {
    var winner: String
    var pairA: String
    var pairB: String
    var rounds: Int
    var civilians: Int
    var undercovers: Int
    /// 本局每个座位的分数增减。
    var deltas: [Int: Int]

    var title: String { winner == "Undercover" ? "卧底获胜" : "平民获胜" }

    /// "我 +40 · 甲 -10 …" 这种一行摘要，只显示有变化的人。
    var deltaLine: String {
        deltas
            .filter { $0.value != 0 }
            .sorted { $0.key < $1.key }
            .map { "\(seatName($0.key)) \($0.value > 0 ? "+" : "") \($0.value)" }
            .joined(separator: " · ")
    }

    private func seatName(_ seat: Int) -> String {
        seat == 0 ? "房主" : "座位\(seat)"
    }
}

// MARK: - Store

/// 聚会面板的全部状态：一个 haptic 风格的单例桥，所有 UI 从这份状态派生。
/// 房主跑 `da_game_host_*`，参与者跑 `da_game_client_*`，两边的视图 JSON 形状一致。
@MainActor
final class GameStore: ObservableObject {
    enum Mode { case idle, hosting, joined }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var seats: [GameSeat] = []
    @Published private(set) var tableSeats: [GameSeatPublic] = []
    @Published private(set) var view: GameView?
    @Published private(set) var outcome: GameOutcome?
    @Published private(set) var code = ""
    @Published private(set) var port: UInt16 = 0
    @Published private(set) var mySeat = 0
    @Published private(set) var playing = false
    @Published private(set) var errors: String?
    @Published private(set) var notice: String?
    @Published private(set) var connected = false
    @Published private(set) var joining = false
    /// 上次连成功的房主地址，进房页给个「上次的房间」快捷入口。
    @Published private(set) var lastHostAddress = ""

    var isHost: Bool { mode == .hosting }
    var inRoom: Bool { mode != .idle }

    /// 当前玩法（含说明）。房主切换后会随 lobby/snapshot 同步给所有人。
    @Published private(set) var game: GameInfo?
    /// 可选玩法列表，进大厅时拉一次。
    @Published private(set) var games: [GameInfo] = []

    /// 房间总分：开局平分给每个座位，散桌清空。默认 -1 = 不计分（开房时没设就没有分数池）。
    @Published private(set) var roomTotal = -1

    /// 拉一次可选玩法（内置 + 将来从缓存读的那份）。
    func loadGames(force: Bool = false) {
        if !force && !games.isEmpty { return }
        // 先让房主按配置目录重建玩法表，再拉列表——两边来源必须是同一份。
        if isHost, let host { _ = da_game_host_load_games(host) }
        var cap = 64 * 1024
        var buf = [CChar](repeating: 0, count: cap)
        let need = da_game_games(&buf, cap)
        if need > 0 {
            cap = Int(need)
            buf = [CChar](repeating: 0, count: cap)
            _ = da_game_games(&buf, cap)
        }
        guard let data = String(cString: buf).data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return }
        games = list.compactMap(GameInfo.init(json:))
        if game == nil { game = games.first }
        if games.isEmpty { game = nil }
    }

    /// 房主换玩法；局中会被内核拒绝，错误会走 errors 显示出来。
    func selectGame(_ id: String) {
        guard isHost, let host else { return }
        _ = id.withCString { da_game_host_select_game(host, $0) }
    }

    /// 开房前或大厅里设置总分；负数 = 这局不计分。开局后按当时的设置锁定分池。
    func setRoomTotal(_ total: Int) {
        roomTotal = total < 0 ? -1 : max(0, total)
        if let host {
            da_game_host_set_credits(host, Int64(roomTotal))
        }
    }

    /// 房主自己的地址，界面要展示给客人手输（发现包里暂没带聚会端口）。
    private(set) var hostAddress = ""

    private var host: OpaquePointer?
    private var client: OpaquePointer?
    private var timer: Timer?
    private var polling = false
    private let pollQueue = DispatchQueue(label: "da.game.poll", qos: .userInitiated)
    private static let bufSize = 128 * 1024

    deinit {
        // deinit 不在主 actor 上，直接用裸指针释放。
        if let host { da_game_host_free(host) }
        if let client { da_game_client_free(client) }
    }

    // MARK: 开房 / 加入

    func startHosting(name: String, total: Int = -1) {
        setRoomTotal(total)
        leave()
        var host = name.withCString { da_game_host_new($0, GameStore.preferredPort) }
        if host == nil {
            // 默认端口被占（比如上一局还没散），交给系统分配。
            host = name.withCString { da_game_host_new($0, 0) }
        }
        guard let host else {
            errors = "开房失败：端口被占用或网络不可用"
            return
        }
        self.host = host
        if roomTotal != 0 {
            da_game_host_set_credits(host, Int64(roomTotal))
        }
        mode = .hosting
        mySeat = 0
        port = da_game_host_port(host)
        code = readString { ptr, cap in da_game_host_code(host, ptr, cap) }
        hostAddress = "\(GameStore.localIPv4() ?? "本机IP"):\(port)"
        playing = false
        outcome = nil
        notice = nil
        startTimer()
        refreshHost()
    }

    /// 只填房间码：按候选地址（同网段的在线设备）挨个试，谁认这个码就是房主。
    func join(code: String, name: String, candidates: [String]) {
        leave()
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        guard trimmed.count == 6 else {
            errors = "房间码是 6 位数字"
            return
        }
        errors = nil
        joining = true
        let pool = Array(NSOrderedSet(array: candidates)) as? [String] ?? candidates
        guard !pool.isEmpty else {
            joining = false
            errors = "没有可试的设备，改用「手动填地址」"
            return
        }
        pollQueue.async { [weak self] in
            var found: OpaquePointer?
            var used = ""
            for addr in pool {
                let c = addr.withCString { a in
                    trimmed.withCString { cc in
                        name.withCString { n in
                            da_game_client_join_timeout(a, cc, n, 600)
                        }
                    }
                }
                if let c {
                    found = c
                    used = addr
                    break
                }
            }
            DispatchQueue.main.async {
                guard let self else {
                    if let found { self?.pollQueue.async { da_game_client_free(found) } }
                    return
                }
                self.joining = false
                guard let c = found else {
                    self.errors = "没找到这个房间码，确认在同一 Wi-Fi；也可以手动填房主显示的地址"
                    return
                }
                self.adopt(client: c, code: trimmed, from: used)
            }
        }
    }

    /// 已知地址直连（手填 IP:端口 或上次成功过的地址）。
    func join(address: String, code: String, name: String) {
        leave()
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        let addr = address.trimmingCharacters(in: .whitespaces)
        guard trimmed.count == 6, !addr.isEmpty else {
            errors = "房间码或地址不完整"
            return
        }
        errors = nil
        joining = true
        pollQueue.async { [weak self] in
            let c = addr.withCString { a in
                trimmed.withCString { cc in
                    name.withCString { n in
                        da_game_client_join_timeout(a, cc, n, 3000)
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self else {
                    if let c { self?.pollQueue.async { da_game_client_free(c) } }
                    return
                }
                self.joining = false
                guard let c else {
                    self.errors = "连不上 \(addr)，检查地址和是否同一 Wi-Fi"
                    return
                }
                self.adopt(client: c, code: trimmed, from: addr)
            }
        }
    }

    private func adopt(client c: OpaquePointer, code trimmed: String, from address: String) {
        client = c
        mode = .joined
        self.code = trimmed
        mySeat = Int(da_game_client_seat(c))
        connected = true
        playing = false
        outcome = nil
        notice = nil
        if !address.isEmpty {
            lastHostAddress = address
            UserDefaults.standard.set(address, forKey: Self.lastHostKey)
        }
        startTimer()
        pollClient()
    }


    func leave() {
        timer?.invalidate()
        timer = nil
        if let host { da_game_host_free(host) }
        // 客户端可能正在 pollQueue 上阻塞读，释放排到同一个串行队列后面，避免用到已释放的指针。
        if let client {
            pollQueue.async { da_game_client_free(client) }
        }
        host = nil
        client = nil
        mode = .idle
        seats = []
        tableSeats = []
        view = nil
        outcome = nil
        playing = false
        connected = false
        code = ""
        port = 0
        mySeat = 0
        hostAddress = ""
    }

    // MARK: 动作

    func setReady(_ ready: Bool) {
        if let host {
            _ = da_game_host_ready(host, ready)
            return
        }
        send(["act": "ready", "ready": ready])
    }

    func startGame() {
        guard let host else { return }
        _ = da_game_host_start(host)
    }

    func send(_ act: [String: Any]) {
        guard
            let data = try? JSONSerialization.data(withJSONObject: act),
            let text = String(data: data, encoding: .utf8)
        else { return }
        if let host {
            text.withCString { _ = da_game_host_action(host, $0) }
            return
        }
        guard let client else { return }
        text.withCString { _ = da_game_client_send(client, $0) }
    }

    /// 结算后房主重开：先回大厅，再开局（准备状态保留，不用大家再点一遍）。
    func restart() {
        guard let host else { return }
        _ = da_game_host_reset(host)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, let h = self.host else { return }
            _ = da_game_host_start(h)
        }
    }

    func markSeen() { send(["act": "seen"]) }
    func finishSpeaking() { send(["act": "speak_done"]) }
    func vote(_ target: Int) { send(["act": "vote", "target": target]) }

    func clearErrors() { errors = nil }
    func clearNotice() { notice = nil }

    // MARK: 轮询

    private static let preferredPort: UInt16 = 47901
    private static let lastHostKey = "daGameLastHost"

    private func startTimer() {
        timer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.host != nil { self.refreshHost() } else { self.pollClient() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func refreshHost() {
        guard let host else { return }
        let text = readString { ptr, cap in da_game_host_snapshot(host, ptr, cap) }
        guard let json = decode(text) else { return }
        apply(snapshot: json, isHost: true)
    }

    private func pollClient() {
        guard let client, !polling else { return }
        polling = true
        pollQueue.async { [weak self] in
            var buf = [CChar](repeating: 0, count: GameStore.bufSize)
            let rc = buf.withUnsafeMutableBufferPointer { p in
                da_game_client_poll(client, p.baseAddress, GameStore.bufSize)
            }
            if rc == 1 {
                DispatchQueue.main.async {
                    self?.polling = false
                    self?.connected = true
                }
                return
            }
            if rc == 2 || rc == -1 {
                DispatchQueue.main.async {
                    self?.polling = false
                    self?.connected = false
                    self?.errors = "与房主的连接断了"
                }
                return
            }
            let text = String(cString: buf)
            DispatchQueue.main.async {
                guard let self else { return }
                self.polling = false
                self.connected = true
                guard let json = self.decode(text) else { return }
                self.apply(snapshot: json, isHost: false)
            }
        }
    }

    // MARK: 解析

    private func decode(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }

    private func apply(snapshot: [String: Any], isHost: Bool) {
        if let errs = snapshot["errors"] as? [String], let first = errs.first {
            errors = first
        }
        if let bye = snapshot["bye"] as? String {
            errors = "房主关掉了房间（\(bye)）"
            leave()
            return
        }
        if let notice = snapshot["notice"] as? String {
            self.notice = notice
        }
        if let reseat = snapshot["reseat"] as? Bool, reseat, let s = snapshot["seat"] as? Int {
            mySeat = s
        }
        if let c = snapshot["code"] as? String { code = c }
        if snapshot["game"] is NSNull {
            game = nil
        } else if let g = snapshot["game"] as? [String: Any], let info = GameInfo(json: g) {
            game = info
        }
        if let s = snapshot["seat"] as? Int, !isHost { mySeat = s }

        if let raw = snapshot["seats"] as? [[String: Any]] {
            let list = raw.compactMap(GameSeat.init(json:))
            if !list.isEmpty { seats = list }
        }

        if let out = snapshot["outcome"] as? [String: Any] {
            let pair = out["pair"] as? [String: Any] ?? [:]
            outcome = GameOutcome(
                winner: out["winner"] as? String ?? "Civilian",
                pairA: pair["a"] as? String ?? "",
                pairB: pair["b"] as? String ?? "",
                rounds: out["rounds"] as? Int ?? 0,
                civilians: out["civilians"] as? Int ?? 0,
                undercovers: out["undercovers"] as? Int ?? 0,
                deltas: Dictionary(uniqueKeysWithValues: (snapshot["last_deltas"] as? [[String: Any]] ?? []).compactMap { row in
                    guard let seat = row["seat"] as? Int, let delta = row["delta"] as? Int else { return nil }
                    return (seat, delta)
                })
            )
        } else {
            outcome = nil
        }

        guard let v = snapshot["view"] as? [String: Any], !(v is NSNull) else { return }
        apply(viewJSON: v)
    }

    private func apply(viewJSON v: [String: Any]) {
        guard let seat = v["seat"] as? Int else { return }
        let me = v["self"] as? [String: Any] ?? [:]
        let phaseJSON = v["phase"] as? [String: Any] ?? [:]
        let tableJSON = v["table"] as? [String: Any] ?? [:]

        let meView = GameSelf(
            word: (me["word"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            role: me["role"] as? String ?? "Civilian",
            seen: me["seen"] as? Bool ?? false,
            voted: me["voted"] as? Bool ?? false
        )
        let phase = GamePhaseInfo(
            kind: phaseJSON["kind"] as? String ?? "reveal",
            speaker: phaseJSON["speaker"] as? Int,
            votesIn: phaseJSON["votes_in"] as? Int ?? 0,
            aliveCount: phaseJSON["alive_count"] as? Int ?? 0,
            revote: phaseJSON["revote"] as? Bool ?? false,
            winner: phaseJSON["winner"] as? String,
            order: phaseJSON["order"] as? [Int] ?? []
        )
        let publicSeats = (tableJSON["seats"] as? [[String: Any]] ?? []).map(GameSeatPublic.init(public:))
        var tally: [Int: Int] = [:]
        if let pairs = tableJSON["tally"] as? [[Int]] {
            for p in pairs where p.count == 2 { tally[p[0]] = p[1] }
        }
        var revealed: [Int: String] = [:]
        if let pairs = tableJSON["revealed"] as? [[Any]] {
            for p in pairs where p.count == 2 {
                if let s = p[0] as? Int, let r = p[1] as? String { revealed[s] = r }
            }
        }

        view = GameView(
            seat: seat,
            round: v["round"] as? Int ?? 1,
            me: meView,
            phase: phase,
            seats: publicSeats,
            alive: tableJSON["alive"] as? [Int] ?? [],
            spoken: tableJSON["spoken"] as? [Int] ?? [],
            tally: tally,
            eliminated: tableJSON["eliminated"] as? [Int] ?? [],
            revealed: revealed,
            credits: v["credits"] as? [Int] ?? []
        )
        tableSeats = publicSeats
        mySeat = seat
        playing = true
    }

    private func readString(_ body: (UnsafeMutablePointer<CChar>, Int) -> Int32) -> String {
        var buf = [CChar](repeating: 0, count: GameStore.bufSize)
        let rc = buf.withUnsafeMutableBufferPointer { body($0.baseAddress!, GameStore.bufSize) }
        guard rc == 0 else { return "" }
        return String(cString: buf)
    }

    // MARK: 本机 IP（给房主显示地址用）

    static func localIPv4() -> String? {
        var addr: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            if let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
               (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 {
                let name = String(cString: ptr.pointee.ifa_name)
                if name == "en0" || name == "en1" {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count),
                                   nil, 0, NI_NUMERICHOST) == 0 {
                        addr = String(cString: host)
                    }
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return addr
    }
}
