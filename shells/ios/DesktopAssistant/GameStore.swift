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

    /// 内核下发的是小写 `undercover` / `blank`，这里不区分大小写比较。
    var isUndercover: Bool {
        let r = role.lowercased()
        return r == "undercover" || r == "blank"
    }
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

/// UNO 这类"跟色跟数"玩法的一张牌。
struct ShedCard: Equatable, Identifiable {
    var id: String
    var color: String
    var value: String

    var isWild: Bool { value == "wild" || value == "draw4" }

    /// 牌面显示：数字照抄，功能牌用符号，省得每种牌都配图。
    var label: String {
        switch value {
        case "skip": return "⊘"
        case "reverse": return "⇄"
        case "draw2": return "+2"
        case "draw4": return "+4"
        case "wild": return "W"
        default: return value
        }
    }
}

/// 出牌类玩法的桌面视图：自己的手牌全给，别人只给张数。
struct ShedView: Equatable {
    var seat: Int
    var turn: Int
    var myTurn: Bool
    var canDraw: Bool
    var hand: [ShedCard]
    /// 规则层判定"这张现在能出"的牌 id；客户端只做高亮，不自己判。
    var legal: Set<String>
    var top: ShedCard?
    var suit: String
    var dir: Int
    var deck: Int
    /// 其他座位 → 手上还剩几张。
    var others: [Int: Int]
    var outcome: ShedOutcome?
    var credits: [Int]
}

/// 斗地主（trick 引擎）里的一张牌。
struct DdzCard: Identifiable, Equatable {
    var id: String
    var suit: String
    var rank: Int
    var label: String
}

/// 桌面上正等着被压的那一手。
struct DdzPlay: Equatable {
    var pattern: String
    var key: Int
    var seat: Int?
    var cards: [String]
}

/// 出牌类里 trick 引擎（斗地主）的视图。
struct DdzView: Equatable {
    var seat: Int
    var phase: String
    var turn: Int
    var myTurn: Bool
    var hand: [DdzCard]
    var counts: [Int: Int]
    var landlord: Int?
    var kitty: [DdzCard]
    var bids: [Int]
    var last: DdzPlay?
    var multiplier: Int
    var winner: Int?
    var side: String?
    var credits: [Int]

    /// 手牌按点数、花色排好——叠着显示时右边那张会盖住左边的，顺序乱了会看不清。
    var ddzSortedHand: [DdzCard] {
        let suitOrder = ["spade": 0, "heart": 1, "club": 2, "diamond": 3, "joker": 4]
        return hand.sorted {
            $0.rank == $1.rank
                ? (suitOrder[$0.suit] ?? 9) < (suitOrder[$1.suit] ?? 9)
                : $0.rank < $1.rank
        }
    }

    var playing: Bool { phase == "play" }
    var bidding: Bool { phase == "bid" }
    var over: Bool { winner != nil }

    static func rankLabel(_ r: Int) -> String {
        switch r {
        case 11: return "J"
        case 12: return "Q"
        case 13: return "K"
        case 14: return "A"
        case 15: return "2"
        case 16: return "小"
        case 17: return "大"
        default: return String(r)
        }
    }

    /// 这一手是地主赢还是农民赢。
    var winnerTitle: String {
        switch side {
        case "landlord": return "地主获胜"
        case "farmer": return "农民获胜"
        default: return "本局结束"
        }
    }
}

struct ShedOutcome: Equatable {
    var winner: Int
    var reason: String
}

/// 一张公开的票：谁投给了谁。
struct Vote: Equatable {
    var from: Int
    var to: Int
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
    /// 刚揭晓的票，用来在桌面上画箭头；下一轮开始投票时清空。
    var ballots: [Vote]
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
    /// 内核给的是小写 `undercover` / `civilian`。
    var winner: String
    var pairA: String
    var pairB: String
    var rounds: Int
    var civilians: Int
    var undercovers: Int
    /// 本局每个座位的分数增减。
    var deltas: [Int: Int]
    /// 本局底分（0 表示这局不计分）。
    var stake: Int = 0
    /// 座位 → 名字，结算行里显示人名而不是座位号。
    var names: [Int: String] = [:]

    var isUndercoverWin: Bool { winner.lowercased() == "undercover" }
    var title: String { isUndercoverWin ? "卧底获胜" : "平民获胜" }

    /// "我 +40 · 甲 -10 …" 这种一行摘要，只显示有变化的人。
    var deltaLine: String {
        deltas
            .filter { $0.value != 0 }
            .sorted { $0.key < $1.key }
            .map { "\(seatName($0.key)) \($0.value > 0 ? "+" : "") \($0.value)" }
            .joined(separator: " · ")
    }

    private func seatName(_ seat: Int) -> String {
        if seat == 0 { return "房主" }
        return names[seat] ?? "座位\(seat)"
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
    /// 出牌类玩法的桌面（UNO）；有它的时候界面走另一套布局。
    @Published private(set) var shed: ShedView?
    /// 斗地主牌桌（trick 引擎）。
    @Published private(set) var ddz: DdzView?
    @Published private(set) var view: GameView?
    @Published private(set) var outcome: GameOutcome?
    @Published private(set) var code = ""
    @Published private(set) var port: UInt16 = 0
    @Published private(set) var mySeat = 0
    @Published private(set) var playing = false
    @Published private(set) var errors: String?
    @Published private(set) var notice: String?
    /// 已经弹过的那条提示，避免快照轮询把它反复塞回来。
    private var lastNoticeSeen: String?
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

    /// 每局底分：输家每人付这么多给赢家。-1 = 不计分。
    @Published private(set) var roomTotal = -1
    /// 每人初始积分：开局按这个发，之后按底分流动。
    @Published private(set) var startCredits = 100
    /// 房间内的积分余额（与座位同下标）；空 = 不计分。
    @Published private(set) var credits: [Int] = []
    /// 上一局每个座位的分数增减。卧底和出牌类共用同一份，结算动效都读它。
    @Published private(set) var lastDeltas: [Int: Int] = [:]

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
        guard isHost, let host else {
            errors = "只有房主能换玩法"
            return
        }
        // 正常情况房间表里已经有这款：一次投递就够，别再主线程重解析配置。
        _ = id.withCString { da_game_host_select_game(host, $0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            if self.game?.id == id {
                // 成了就记下来，下次开房直接用它。
                UserDefaults.standard.set(id, forKey: GameStore.lastGameKey)
                return
            }
            // 房间是"拉配置之前"建的：玩法表还是旧的，重灌一次再试。
            _ = da_game_host_load_games(host)
            _ = id.withCString { da_game_host_select_game(host, $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.game?.id != id else { return }
                if self.errors == nil {
                    self.errors = "房间没换成「\(id)」（现在还是 \(self.game?.id ?? "空")）"
                }
            }
        }
    }

    /// 开房前或大厅里设置总分；负数 = 这局不计分。开局后按当时的设置锁定分池。
    /// 每局底分：输家每人付这么多给赢家，0 或空 = 这局不计分。
    func setStake(_ stake: Int) {
        roomTotal = stake <= 0 ? -1 : stake
        if let host {
            da_game_host_set_credits(host, Int64(roomTotal))
        }
    }

    /// 兼容旧调用点。
    func setRoomTotal(_ total: Int) { setStake(total) }

    /// 每人初始积分。
    func setStartCredits(_ credits: Int) {
        startCredits = max(0, credits)
        if let host {
            da_game_host_set_start_credits(host, Int64(startCredits))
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
        da_game_host_set_credits(host, Int64(roomTotal))
        da_game_host_set_start_credits(host, Int64(startCredits))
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
        restoreLastGame()
    }

    static let lastGameKey = "lastPlaycardId"

    /// 开房后把上次玩的那款接上，省得每局都要重选一次。
    private func restoreLastGame() {
        guard isHost else { return }
        let id = UserDefaults.standard.string(forKey: GameStore.lastGameKey) ?? ""
        guard !id.isEmpty else { return }
        // 房间是刚建的，玩法表还是开房那一刻的：先按当前配置目录重灌一次。
        loadGames(force: true)
        guard games.contains(where: { $0.id == id }) else { return }
        selectGame(id)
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
    /// 房主点名让某人接着描述（面对面局里有人走神/抢话时用）。
    func setSpeaker(_ seat: Int) { send(["act": "set_speaker", "target": seat]) }
    /// 房主替当前发言人收尾。
    func endSpeaker() { send(["act": "end_speak"]) }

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
        // 同一条提示只弹一次：快照每 300ms 都会带回来，不去重就会一直显示。
        if let notice = snapshot["notice"] as? String {
            if notice != lastNoticeSeen {
                lastNoticeSeen = notice
                self.notice = notice
            }
        } else {
            lastNoticeSeen = nil
            self.notice = nil
        }
        if let reseat = snapshot["reseat"] as? Bool, reseat, let s = snapshot["seat"] as? Int {
            mySeat = s
        }
        if let c = snapshot["code"] as? String { code = c }
        // 底分与初始积分由房主设，客人只跟着显示。
        if let st = snapshot["stake"] as? Int { roomTotal = st <= 0 ? -1 : st }
        if let sc = snapshot["start_credits"] as? Int { startCredits = max(0, sc) }
        if let raw = snapshot["credits"] as? [Int], !raw.isEmpty { credits = raw }
        lastDeltas = Dictionary(uniqueKeysWithValues: (snapshot["last_deltas"] as? [[String: Any]] ?? []).compactMap { row in
            guard let seat = row["seat"] as? Int, let delta = row["delta"] as? Int else { return nil }
            return (seat, delta)
        })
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

        // 出牌类的 outcome 是 {"winner":座位号,...}，别当成卧底那份胜负结果。
        if let out = snapshot["outcome"] as? [String: Any], out["winner"] is String {
            let pair = out["pair"] as? [String: Any] ?? [:]
            // 人数优先读内核单列的计数；老版本只有座位数组，退回去数数组。
            let civ = out["civilian_count"] as? Int
                ?? (out["civilians"] as? [Int])?.count ?? 0
            let uc = out["undercover_count"] as? Int
                ?? (out["undercovers"] as? [Int])?.count ?? 0
            outcome = GameOutcome(
                winner: out["winner"] as? String ?? "civilian",
                pairA: pair["a"] as? String ?? "",
                pairB: pair["b"] as? String ?? "",
                rounds: out["rounds"] as? Int ?? 0,
                civilians: civ,
                undercovers: uc,
                deltas: Dictionary(uniqueKeysWithValues: (snapshot["last_deltas"] as? [[String: Any]] ?? []).compactMap { row in
                    guard let seat = row["seat"] as? Int, let delta = row["delta"] as? Int else { return nil }
                    return (seat, delta)
                }),
                stake: snapshot["stake"] as? Int ?? 0,
                names: Dictionary(uniqueKeysWithValues: ((snapshot["seats"] as? [[String: Any]]) ?? []).compactMap { row in
                    guard let seat = row["seat"] as? Int, let name = row["name"] as? String else { return nil }
                    return (seat, name)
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
        // 斗地主是 trick 引擎，牌桌形状和 UNO 也不同，先按 kind 摘出去。
        if v["kind"] as? String == "trick" {
            applyDdz(v, seat: seat)
            return
        }
        // 出牌类的视图带 `others`（别人只剩几张），和卧底那套不是一种形状。
        if v["others"] != nil {
            applyShed(v, seat: seat)
            return
        }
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
        let ballots: [Vote] = (tableJSON["ballots"] as? [[Any]] ?? []).compactMap { p in
            guard p.count == 2, let from = p[0] as? Int, let to = p[1] as? Int else { return nil }
            return Vote(from: from, to: to)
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
            ballots: ballots,
            eliminated: tableJSON["eliminated"] as? [Int] ?? [],
            revealed: revealed,
            credits: v["credits"] as? [Int] ?? []
        )
        tableSeats = publicSeats
        mySeat = seat
        playing = true
    }

    private func parseCard(_ any: Any?) -> ShedCard? {
        guard let d = any as? [String: Any], let id = d["id"] as? String else { return nil }
        let value: String
        if let str = d["value"] as? String {
            value = str
        } else if let n = d["value"] as? Int {
            value = String(n)
        } else {
            value = ""
        }
        return ShedCard(id: id, color: d["color"] as? String ?? "", value: value)
    }

    /// 斗地主：手牌可多选，别人只给张数，桌面留着上一手和底牌。
    private func applyDdz(_ v: [String: Any], seat: Int) {
        func card(_ d: [String: Any]) -> DdzCard? {
            guard let id = d["id"] as? String else { return nil }
            let rank = d["rank"] as? Int ?? 0
            return DdzCard(id: id, suit: d["suit"] as? String ?? "", rank: rank, label: DdzView.rankLabel(rank))
        }
        let hand = (v["hand"] as? [[String: Any]] ?? []).compactMap(card)
        var counts: [Int: Int] = [:]
        for row in v["seats"] as? [[String: Any]] ?? [] {
            if let s = row["seat"] as? Int, let c = row["count"] as? Int { counts[s] = c }
        }
        counts[seat] = hand.count

        var last: DdzPlay?
        if let l = v["last"] as? [String: Any], let pattern = l["pattern"] as? String {
            last = DdzPlay(pattern: pattern, key: l["key"] as? Int ?? 0,
                           seat: l["seat"] as? Int, cards: l["cards"] as? [String] ?? [])
        }
        var winner: Int?
        var side: String?
        if let o = v["over"] as? [String: Any] {
            winner = o["winner"] as? Int
            side = o["side"] as? String
        }

        ddz = DdzView(
            seat: seat,
            phase: v["phase"] as? String ?? "",
            turn: v["turn"] as? Int ?? 0,
            myTurn: v["my_turn"] as? Bool ?? false,
            hand: hand,
            counts: counts,
            landlord: v["landlord"] as? Int,
            kitty: (v["kitty"] as? [[String: Any]] ?? []).compactMap(card),
            bids: v["bids"] as? [Int] ?? [],
            last: last,
            multiplier: max(1, v["multiplier"] as? Int ?? 1),
            winner: winner,
            side: side,
            credits: v["credits"] as? [Int] ?? []
        )
    }

    private func applyShed(_ v: [String: Any], seat: Int) {
        let phase = v["phase"] as? [String: Any] ?? [:]
        let table = v["table"] as? [String: Any] ?? [:]
        var others: [Int: Int] = [:]
        for row in v["others"] as? [[String: Any]] ?? [] {
            if let s = row["seat"] as? Int, let c = row["count"] as? Int { others[s] = c }
        }
        var out: ShedOutcome?
        if let o = v["outcome"] as? [String: Any], let w = o["winner"] as? Int {
            out = ShedOutcome(winner: w, reason: o["reason"] as? String ?? "")
        }
        shed = ShedView(
            seat: seat,
            turn: phase["turn"] as? Int ?? 0,
            myTurn: phase["my_turn"] as? Bool ?? false,
            canDraw: phase["can_draw"] as? Bool ?? false,
            hand: (v["hand"] as? [Any] ?? []).compactMap(parseCard),
            legal: Set((v["legal"] as? [String]) ?? []),
            top: parseCard(table["top"]),
            suit: table["suit"] as? String ?? "red",
            dir: table["dir"] as? Int ?? 1,
            deck: table["deck"] as? Int ?? 0,
            others: others,
            outcome: out,
            credits: v["credits"] as? [Int] ?? []
        )
        mySeat = seat
        playing = true
    }

    /// 出一张牌；wild / +4 要带上指定的颜色。
    func playCard(_ id: String, suit: String? = nil) {
        var act: [String: Any] = ["act": "play_card", "cards": [id]]
        if let suit { act["suit"] = suit }
        send(act)
    }

    func drawCard() { send(["act": "draw_one"]) }

    /// 斗地主：出选中的这几张，过牌，或叫分。
    func playDdz(_ ids: [String]) { send(["act": "play_cards", "cards": ids]) }
    func passDdz() { send(["act": "pass_turn"]) }
    func bidDdz(_ score: Int) { send(["act": "bid", "score": score]) }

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
