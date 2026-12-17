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
    let paused: Bool
    var id: Int { seat }

    init?(json: [String: Any]) {
        guard let seat = json["seat"] as? Int else { return nil }
        self.seat = seat
        name = json["name"] as? String ?? "?"
        host = json["host"] as? Bool ?? false
        ready = json["ready"] as? Bool ?? false
        online = json["online"] as? Bool ?? false
        auto = json["auto"] as? Bool ?? false
        paused = json["paused"] as? Bool ?? false
    }

    init(public json: [String: Any]) {
        seat = json["seat"] as? Int ?? 0
        name = json["name"] as? String ?? "?"
        host = json["host"] as? Bool ?? false
        ready = true
        online = json["online"] as? Bool ?? true
        auto = false
        paused = false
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


/// 憋七（链接龙）里的一张牌。
struct ChainCard: Identifiable, Equatable {
    var id: String
    var suit: String
    var rank: Int
    var label: String
    var sym: String
}

/// 一条花色链：还没开链时 started=false，开了以后两头是 low/high。
struct ChainSlot: Identifiable, Equatable {
    var suit: String
    var label: String
    var sym: String
    var started: Bool
    var low: Int?
    var high: Int?
    var cards: [Int]
    var done: Bool
    var id: String { suit }
}

struct ChainOver: Equatable {
    var remaining: [Int]
    var winners: [Int]
}

struct ChainView: Equatable {
    var seat: Int
    var turn: Int
    var myTurn: Bool
    var start: Int
    var perCard: Int
    var hand: [ChainCard]
    var legal: Set<String>
    var chains: [ChainSlot]
    var others: [Int: Int]
    var passes: Int
    var pile: Int
    var canDraw: Bool
    /// 被憋了几手，和每手罚几分（配置里 points.blocked）。
    var blocked: Int
    var blockedAll: [Int]
    var blockedCost: Int
    var over: ChainOver?
    var credits: [Int]
}


/// 德州的一个座位。
struct HoldemSeat: Identifiable, Equatable {
    var seat: Int
    var stack: Int
    var bet: Int
    var folded: Bool
    var count: Int
    var id: Int { seat }
}

struct HoldemOver: Equatable {
    var winners: [Int]
    var hand: String
    var pot: Int
    var won: Int
}

struct HoldemView: Equatable {
    var seat: Int
    var turn: Int
    var myTurn: Bool
    var round: Int
    var pot: Int
    var toCall: Int
    var minRaise: Int
    var hand: [ChainCard]
    var community: [ChainCard]
    var seats: [HoldemSeat]
    var over: HoldemOver?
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

// MARK: - 棋盘类（海战棋…）的视图

/// 一块棋盘。`role` 由配置给：`own` 是自家的（舰队），`target` 是自己动过手的（射击记录）。
struct BoardGrid: Equatable, Identifiable {
    var id: String
    var label: String
    var role: String
    /// 行优先的一维格子，`nil` 是空。
    var cells: [String?]
    var glyphs: [String: String]
    /// 公共盘：每格是哪个座位的子（-1 空）。
    var owners: [Int] = []

    func ownerAt(_ r: Int, _ c: Int, cols: Int) -> Int {
        let i = r * cols + c
        guard i >= 0, i < owners.count else { return -1 }
        return owners[i]
    }

    func at(_ r: Int, _ c: Int, cols: Int) -> String? {
        let i = r * cols + c
        guard i >= 0, i < cells.count else { return nil }
        return cells[i]
    }

    /// 这个 token 怎么画：配置里有就照配置，没有就按 token 前缀兜底。
    func glyph(_ token: String) -> String {
        if let g = glyphs[token] { return g }
        if token.hasPrefix("ship") { return "▮" }
        if token == "hit" { return "✕" }
        if token == "miss" { return "·" }
        return "•"
    }
}

struct BoardShip: Equatable, Identifiable {
    var id: String
    var label: String
    var len: Int
    var placed: Bool
    /// 规范化的形状模板（相对锚点，最小行/列都是 0）。直线兵种是空数组。
    var cells: [BoardCell] = []
    var head: [BoardCell] = []
    var sink: String = "all"

    /// 按 90°×rot 顺时针转出来的形状。直线兵种靠 rot 的奇偶当横/竖。
    func shapeCells(rot: Int) -> [BoardCell] {
        guard !cells.isEmpty else {
            let n = max(len, 1)
            return (0..<n).map { BoardCell(r: rot % 2 == 1 ? $0 : 0, c: rot % 2 == 1 ? 0 : $0) }
        }
        var cur = cells
        for _ in 0..<(rot % 4 + 4) % 4 {
            let maxR = cur.map(\.r).max() ?? 0
            cur = cur.map { BoardCell(r: $0.c, c: maxR - $0.r) }
            let minR = cur.map(\.r).min() ?? 0
            let minC = cur.map(\.c).min() ?? 0
            cur = cur.map { BoardCell(r: $0.r - minR, c: $0.c - minC) }
        }
        return cur
    }

    var isShape: Bool { !cells.isEmpty }

    /// 旋转后机头落在形状里的哪一格（相对锚点）；没声明机头就是锚点本身。
    func headCell(rot: Int) -> BoardCell {
        guard let h = head.first, isShape else { return BoardCell(r: 0, c: 0) }
        // 和 shapeCells 用同一套旋转，保证机头跟着形状一起转。
        var cur = cells
        var target = h
        for _ in 0..<(rot % 4 + 4) % 4 {
            let maxR = cur.map(\.r).max() ?? 0
            cur = cur.map { BoardCell(r: $0.c, c: maxR - $0.r) }
            target = BoardCell(r: target.c, c: maxR - target.r)
            let minR = cur.map(\.r).min() ?? 0
            let minC = cur.map(\.c).min() ?? 0
            cur = cur.map { BoardCell(r: $0.r - minR, c: $0.c - minC) }
            target = BoardCell(r: target.r - minR, c: target.c - minC)
        }
        return target
    }
}

struct BoardView: Equatable {
    var seat: Int
    var phase: String
    var phaseLabel: String
    var parallel: Bool
    var turn: Int
    var myTurn: Bool
    var submitted: Bool
    var rows: Int
    var cols: Int
    var style: String
    var grids: [BoardGrid]
    var fleet: [BoardShip]
    var lastSeat: Int?
    var lastAt: [Int]?
    var lastHit: Bool
    var winner: Int?
    var reason: String
    var credits: [Int]
    /// 开战之后动过几手；为 0 表示还能退回重摆。
    var acted: Int = 0
    /// 其他人是不是都已交（布阵期用来提示"对手已摆好"）。
    var othersSubmitted: [Bool] = []

    var own: BoardGrid? { grids.first { $0.role == "own" } }
    var target: BoardGrid? { grids.first { $0.role == "target" } }
    /// 公共盘（五子棋这种）：没有"对手海域"这张射击记录盘。
    var sharedBoard: Bool { target == nil }
    /// 当前阶段可用的动作，界面按它决定按钮文案。
    var actions: [String] = []
    var actionId: String { actions.first ?? "fire" }
    var actionLabel: String {
        switch actionId {
        case "place": return "落子"
        case "fire": return "开炮"
        case "deploy": return "确定"
        default: return "确定"
        }
    }

    /// 结算时公开出来的对手摆法。
    var foe: BoardGrid? { grids.first { $0.role == "foe" } }
    /// 别人都摆完了、就等我。
    var waitingForMe: Bool { !othersSubmitted.isEmpty && othersSubmitted.allSatisfy { $0 } }
    var deploying: Bool { phase == "deploy" }
    var over: Bool { winner != nil }

    /// 还剩几艘没摆。
    var unplaced: [BoardShip] { fleet.filter { !$0.placed } }

    /// 自己还剩几格船没有被击中（被打中的格子会变成 hit）。
    var ownShipCellsLeft: Int {
        (own?.cells ?? []).filter { ($0 ?? "").hasPrefix("ship") }.count
    }

    /// 自己打中了对方几次。
    var hitCount: Int {
        (target?.cells ?? []).filter { $0 == "hit" }.count
    }

    var shotCount: Int {
        (target?.cells ?? []).filter { $0 != nil }.count
    }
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
    /// 牌型大小说明（德扑这类需要单独讲牌型的玩法）。
    var ranks: [String] = []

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
        ranks = intro["ranks"] as? [String] ?? []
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
    /// 单例：房间要能活过「暂停退出这页」。页面关掉只是把界面收起来，
    /// 房间和计时都还在，从网邻的「牌桌」条回来接着看。
    static let shared = GameStore()

    enum Mode { case idle, hosting, joined }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var seats: [GameSeat] = []
    @Published private(set) var tableSeats: [GameSeatPublic] = []
    /// 出牌类玩法的桌面（UNO）；有它的时候界面走另一套布局。
    @Published private(set) var shed: ShedView?
    /// 斗地主牌桌（trick 引擎）。
    @Published private(set) var ddz: DdzView?
    /// 棋盘类玩法的桌面（海战棋等）。
    @Published private(set) var board: BoardView?
    @Published private(set) var chain: ChainView?
    @Published private(set) var holdem: HoldemView?
    @Published private(set) var view: GameView?
    @Published private(set) var outcome: GameOutcome?
    /// 现在挂着的人（座位号）：空 = 没有暂停。
    @Published private(set) var pausedSeats: [Int] = []
    /// 我自己点过「暂停」还没回来。回来时据此摘暂停，不依赖服务端回声。
    private(set) var iPaused = false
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
        // 缓冲区不够时内核返回 -(len+1)，不是正数。
        var need = da_game_games(&buf, cap)
        if need < 0 {
            cap = Int(-need)
            buf = [CChar](repeating: 0, count: cap)
            need = da_game_games(&buf, cap)
            if need < 0 { return }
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
    /// 真正能连的地址（`ip:port`）。直连模式没有 TCP 端口，这里是空串——
    /// 邀请文本、上次成功地址都只能用它，别把「直连房间」这种展示文案当地址发出去。
    var connectAddress: String {
        guard port > 0, let ip = GameStore.localIPv4() else { return "" }
        return "\(ip):\(port)"
    }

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

    /// `directOnly`：无路由器直连模式。没有 IP 可绑，就不开 TCP，客人全从直连通道推进来。
    func startHosting(name: String, total: Int = -1, directOnly: Bool = false) {
        setRoomTotal(total)
        leave()
        var host = directOnly
            ? name.withCString { da_game_host_new_direct($0) }
            : name.withCString { da_game_host_new($0, GameStore.preferredPort) }
        if host == nil && !directOnly {
            // 默认端口被占（比如上一局还没散），交给系统分配。
            host = name.withCString { da_game_host_new($0, 0) }
        }
        guard let host else {
            errors = directOnly ? "开房失败：直连服务没起来" : "开房失败：端口被占用或网络不可用"
            return
        }
        self.host = host
        da_game_host_set_credits(host, Int64(roomTotal))
        da_game_host_set_start_credits(host, Int64(startCredits))
        mode = .hosting
        mySeat = 0
        port = da_game_host_port(host)
        code = readString { ptr, cap in da_game_host_code(host, ptr, cap) }
        hostAddress = directOnly
            ? "直连房间"
            : "\(GameStore.localIPv4() ?? "本机IP"):\(port)"
        playing = false
        outcome = nil
        notice = nil
        // 直连链路收到的游戏通道要交给这个房主。
        DirectLinkService.shared.attachGameHost(host)
        startTimer()
        refreshHost()
        restoreLastGame()
    }

    static let lastGameKey = "lastPlaycardId"

    /// 开房后把上次玩的那款接上，省得每局都要重选一次。
    /// 有没打完的房间快照时，入口页显示「继续上一局」用的房间码。
    @Published private(set) var resumableCode: String = ""

    /// 每次刷新顺手把房间落盘（限流 2 秒一次，别把闪存写坏）。
    private var lastSaveAt = Date.distantPast
    private func persistRoom() {
        guard let host else { return }
        guard Date().timeIntervalSince(lastSaveAt) > 2 else { return }
        lastSaveAt = Date()
        UserDefaults.standard.set(code, forKey: GameStore.roomCodeKey)
        UserDefaults.standard.set(Int(port), forKey: GameStore.roomPortKey)
        GameStore.roomSnapPath.withCString { path in
            _ = da_game_host_save(host, path)
        }
    }

    /// 启动时看有没有能接回来的房间。
    func refreshResumable() {
        let saved = UserDefaults.standard.string(forKey: GameStore.roomCodeKey) ?? ""
        let port = UserDefaults.standard.integer(forKey: GameStore.roomPortKey)
        guard !saved.isEmpty, port > 0,
              FileManager.default.fileExists(atPath: GameStore.roomSnapPath) else {
            resumableCode = ""
            return
        }
        resumableCode = saved
    }

    /// 把上次那间房接着开：同一房间码、同一端口、连正在打的那一局一起还原。
    func resumeRoom(name: String) {
        leave(keepSnapshot: true)
        let port = UInt16(UserDefaults.standard.integer(forKey: GameStore.roomPortKey))
        // 直连开出来的房间没有 TCP 端口（存的 0），恢复时也别去绑端口。
        let direct = port == 0
        guard port > 0 || !(UserDefaults.standard.string(forKey: GameStore.roomCodeKey) ?? "").isEmpty else {
            errors = "没有可恢复的房间"
            return
        }
        let host = name.withCString { n in
            GameStore.roomSnapPath.withCString { p in
                direct ? da_game_host_restore_direct(n, p) : da_game_host_restore(n, port, p)
            }
        }
        guard let host else {
            errors = direct ? "接不回上一局（直连服务没起来）" : "接不回上一局（端口可能被占）"
            return
        }
        self.host = host
        mode = .hosting
        mySeat = 0
        self.port = da_game_host_port(host)
        code = readString { ptr, cap in da_game_host_code(host, ptr, cap) }
        hostAddress = direct
            ? "直连房间"
            : "\(GameStore.localIPv4() ?? "本机IP"):\(self.port)"
        outcome = nil
        notice = nil
        errors = nil
        DirectLinkService.shared.attachGameHost(host)
        loadGames(force: true)
        startTimer()
        refreshHost()
    }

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
    /// 无路由器直连时没有地址，改按设备 id 开通道试。
    func join(code: String, name: String, candidates: [String], peerIDs: [String] = []) {
        leave()
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        guard trimmed.count == 6 else {
            errors = "房间码是 6 位数字"
            return
        }
        errors = nil
        joining = true
        let pool = Array(NSOrderedSet(array: candidates)) as? [String] ?? candidates
        let peers = peerIDs.filter { !$0.isEmpty }
        guard !pool.isEmpty || !peers.isEmpty else {
            joining = false
            errors = "没有可试的设备，改用「手动填地址」"
            return
        }
        pollQueue.async { [weak self] in
            var found: OpaquePointer?
            var used = ""
            NSLog("[GAME] join code=%@ direct=%@ peers=%d cands=%d",
                  trimmed, DirectLink.shared.enabled ? "on" : "off", peers.count, pool.count)
            // 先按设备 id 走直连通道：这条路不依赖 IP，无网时也能进房。
            for peer in peers {
                let c = peer.withCString { pid in
                    trimmed.withCString { cc in
                        name.withCString { n in
                            da_game_client_join_peer(pid, cc, n, 900)
                        }
                    }
                }
                NSLog("[GAME] join_peer %@ -> %@", peer, c == nil ? "fail" : "ok")
                if let c {
                    found = c
                    used = peer
                    break
                }
            }
            if found != nil {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.joining = false
                    self.adopt(client: found!, code: trimmed, from: used)
                }
                return
            }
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
                    self.errors = DirectLink.shared.enabled
                        ? self.directErrorText()
                        : "没找到这个房间码，确认在同一 Wi-Fi；也可以手动填房主显示的地址"
                    return
                }
                self.adopt(client: c, code: trimmed, from: used)
            }
        }
    }

    /// 已知地址直连（手填 IP:端口 或上次成功过的地址）。
    /// 无路由器直连时没有 IP，所以先按设备 id 试，再退回地址。
    func join(address: String, code: String, name: String, peerIDs: [String] = []) {
        leave()
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        let addr = address.trimmingCharacters(in: .whitespaces)
        let peers = peerIDs.filter { !$0.isEmpty }
        guard trimmed.count == 6, !addr.isEmpty || !peers.isEmpty else {
            errors = "房间码或地址不完整"
            return
        }
        errors = nil
        joining = true
        pollQueue.async { [weak self] in
            for peer in peers {
                let c = peer.withCString { pid in
                    trimmed.withCString { cc in
                        name.withCString { n in
                            da_game_client_join_peer(pid, cc, n, 900)
                        }
                    }
                }
                if let c {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.joining = false
                        self.adopt(client: c, code: trimmed, from: peer)
                    }
                    return
                }
            }
            guard GameStore.isConnectAddress(addr) else {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.joining = false
                    self.errors = self.directErrorText()
                }
                return
            }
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
                    self.errors = DirectLink.shared.enabled
                        ? self.directErrorText()
                        : "连不上 \(addr)，检查地址和是否同一 Wi-Fi"
                    return
                }
                self.adopt(client: c, code: trimmed, from: addr)
            }
        }
    }

    /// 直连模式下的失败提示：这时候本来就没有 Wi-Fi，别再劝人「检查是否同一 Wi-Fi」。
    private func directErrorText() -> String {
        "没连上房主。确认双方都开着「无路由器直连」，房间码没错"
    }

    /// 形如 `192.168.1.7:47901` 才算能连的地址；设备 id、「直连房间」这类都不算。
    static func isConnectAddress(_ text: String) -> Bool {
        let parts = text.split(separator: ":")
        guard parts.count == 2, let port = Int(parts[1]), port > 0, port < 65536 else { return false }
        return !parts[0].isEmpty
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
        if GameStore.isConnectAddress(address) {
            lastHostAddress = address
            UserDefaults.standard.set(address, forKey: Self.lastHostKey)
        }
        startTimer()
        pollClient()
    }


    func leave() { leave(keepSnapshot: false) }

    /// 入口页把「继续上一局」滑掉：等于进房再离开，快照、房间码、端口一起清掉。
    func discardResumable() {
        leave(keepSnapshot: false)
        resumableCode = ""
    }

    /// 只是界面消失（切后台、被系统收掉）：房间要留个快照，别把没打完的局删了。
    func pauseRoom() { leave(keepSnapshot: true) }

    /// `keepSnapshot` 为真时不清落盘文件（接回房间途中会先 leave 一次）。
    private func leave(keepSnapshot: Bool) {
        if !keepSnapshot {
            UserDefaults.standard.removeObject(forKey: GameStore.roomCodeKey)
            UserDefaults.standard.removeObject(forKey: GameStore.roomPortKey)
            try? FileManager.default.removeItem(atPath: GameStore.roomSnapPath)
            resumableCode = ""
        }
        timer?.invalidate()
        timer = nil
        // 先摘掉直连服务手上的房主句柄，再释放：否则直连线程会把通道推进已经释放的房主里。
        if host != nil { DirectLinkService.shared.attachGameHost(nil) }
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
        shed = nil
        ddz = nil
        board = nil
        chain = nil
        holdem = nil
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

    var isPaused: Bool { !pausedSeats.isEmpty }

    /// 个人暂停：切出去看消息时把牌桌收起来，计时器跟着停。
    func setPaused(_ on: Bool) {
        // 本地记一笔：房主的暂停状态没走网络回环，光等服务端回声可能永远等不到。
        iPaused = on
        send(["act": "pause", "paused": on])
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

    /// 本地提示（比如"先选一艘船"）：走和房主驳回同一条 toast，不额外造界面。
    func hint(_ text: String) {
        lastNoticeSeen = text
        notice = text
    }

    // MARK: 轮询

    private static let preferredPort: UInt16 = 47901
    private static let lastHostKey = "daGameLastHost"
    /// 房主房间快照：app 被杀后靠它把那一局接回来。
    static var roomSnapPath: String {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopAssistant", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("room.json").path
    }
    private static let roomCodeKey = "daGameRoomCode"
    private static let roomPortKey = "daGameRoomPort"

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
        persistRoom()
    }

    private func pollClient() {
        #if DEBUG
        NSLog("DAGAME poll tick host=%@ client=%d", String(describing: host.debugDescription), client == nil ? 0 : 1)
        #endif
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
                    guard let self else { return }
                    self.polling = false
                    self.connected = false
                    // 连接没了就是房间没了：光把 connected 置假，界面还停在牌桌/结算上，
                    // 看起来像什么都没发生。直接退回入口，并把话说明白。
                    if self.client != nil {
                        let wasPlaying = self.playing
                        self.errors = wasPlaying ? "房间已关闭" : "与房主的连接断了"
                        self.leave()
                    } else {
                        self.errors = "与房主的连接断了"
                    }
                }
                return
            }
            let text = String(cString: buf)
            #if DEBUG
            NSLog("DAGAME poll json len=%d head=%@", text.count, String(text.prefix(160)))
            #endif
            DispatchQueue.main.async {
                guard let self else { return }
                self.polling = false
                self.connected = true
                guard let json = self.decode(text) else { return }
                #if DEBUG
                // 调试用：把每帧的 kind/phase/game 记一行，排查"客人看到别人的牌桌"这类问题。
                let kind = json["kind"] as? String ?? "-"
                let phase = json["phase"] as? String ?? "-"
                let gid = (json["game"] as? [String: Any])?["id"] as? String ?? "-"
                let hasView = json["view"] != nil
                GameStore.frameLog("c guest kind=\(kind) phase=\(phase) game=\(gid) view=\(hasView)")
                #endif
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
        // 房主关房要先处理：这种帧没有 seat，走下面的视图分流会被当成废帧丢掉，
        // 客人就一直停在结算/牌桌上，以为对方还在。
        if let bye = snapshot["bye"] as? String {
            errors = bye
            leave()
            return
        }
        // 客人这边内核直接把「视图」当一帧发回来，外面没有 view 字段；房主那边是
        // 整份房间快照、视图在 snapshot["view"] 里。先分流，别拿房主的形状去套客人。
        if !isHost, snapshot["view"] == nil, snapshot["role"] as? String == "player" {
            // 牌桌帧和"带座位表的大厅帧"都可能有 seats：德州的视图里本来就有一排座位筹码。
            // 所以先看它有没有视图特征（kind / self / others / chains），有的一律按牌桌处理。
            let looksLikeTable = snapshot["kind"] != nil
                || snapshot["self"] != nil
                || snapshot["others"] != nil
                || snapshot["chains"] != nil
            let isLobbyFrame = !looksLikeTable
                && (snapshot["game"] != nil || snapshot["seats"] != nil)
            if isLobbyFrame {
                let phase = snapshot["phase"] as? String ?? ""
                let gid = (snapshot["game"] as? [String: Any])?["id"] as? String ?? ""
                if !gid.isEmpty, gid != lobbyGameId {
                    // 换了玩法：上一局的桌子立刻收掉，别留着让人以为这局就是这个。
                    lobbyGameId = gid
                    playing = false
                    board = nil
                    shed = nil
                    ddz = nil
                    chain = nil
                    holdem = nil
                    view = nil
                }
                if phase == "lobby" {
                    // 回到大厅：下一局还没开，牌桌收起来。
                    playing = false
                    board = nil
                    shed = nil
                    ddz = nil
                    chain = nil
                    holdem = nil
                    view = nil
                }
            } else if looksLikeTable {
                apply(viewJSON: snapshot)
                return
            } else {
                // 握手、提示、暂停这类小帧：只有 role/seat/notice，既不是牌桌也不是大厅，
                // 落到下面会被卧底那套解析器套上，屏幕上就冒出一副空卧底桌。
                // 但这类帧里的提示（"小明暂时离桌"之类）要照常弹。
                if let notice = snapshot["notice"] as? String, !notice.isEmpty,
                   notice != lastNoticeSeen {
                    lastNoticeSeen = notice
                    self.notice = notice
                }
                return
            }
        }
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
        if let p = snapshot["paused"] as? [Int] {
            if p != pausedSeats { pausedSeats = p }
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

        #if DEBUG
        NSLog("DAGAME apply keys=%@ view=%@ playing=%d", snapshot.keys.sorted().joined(separator: ","),
              snapshot["view"] == nil ? "nil" : "has", playing ? 1 : 0)
        #endif
        guard let v = snapshot["view"] as? [String: Any], !(v is NSNull) else { return }
        apply(viewJSON: v)
    }

    /// 这套程序认识的牌桌种类；谁是卧底/UNO 的视图没有 kind，走下面的老分支。
    /// 牌桌长什么样由视图里的 `layout` 决定（配置声明），不由玩法名决定。
    static let tableKinds: Set<String> = ["ladder", "poker", "board", "trick"]

    #if DEBUG
    private static let frameLogURL = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("frames.log")
    /// 调试日志：一行一帧，追加写。
    static func frameLog(_ line: String) {
        let text = line + "\n"
        guard let data = text.data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: frameLogURL) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: frameLogURL)
        }
    }
    #endif

    /// 大厅帧里房主选的玩法 id，用来识别"换了玩法"。
    private var lobbyGameId = ""

    private func apply(viewJSON v: [String: Any]) {
        guard let seat = v["seat"] as? Int else { return }
        // 牌桌视图里带的座位表：局中有人暂停/回来/掉线时，头像状态靠它刷新，
        // 不能等下一次大厅帧（对手暂停期间根本不会有大厅帧）。
        if let raw = v["members"] as? [[String: Any]] {
            let list = raw.compactMap(GameSeat.init(json:))
            if !list.isEmpty {
                seats = list
                let p = list.filter(\.paused).map(\.seat)
                if p != pausedSeats { pausedSeats = p }
            }
        }
        // 不认识的牌桌：宁可停在"等人/同步中"，也别落到下面那套卧底解析器里——
        // 新房主换了玩法、这台还没更新时，套错解析器看起来就像"在玩我是卧底"。
        if let k = v["kind"] as? String, !Self.tableKinds.contains(k) {
            chain = nil
            holdem = nil
            board = nil
            ddz = nil
            shed = nil
            view = nil
            playing = false
            hint("这局的牌桌这台设备还不认识（\(k)），更新一下聚会玩法再进")
            return
        }
        // 结算帧带回来的最终余额与每家增减：客人端靠它画飞分和余额。
        if let c = v["credits"] as? [Int], !c.isEmpty { credits = c }
        if let raw = v["deltas"] as? [[String: Any]] {
            lastDeltas = Dictionary(uniqueKeysWithValues: raw.compactMap { row in
                guard let s = row["seat"] as? Int, let d = row["delta"] as? Int else { return nil }
                return (s, d)
            })
        }
        // 牌桌按视图里的 layout 选渲染器：runs=四门链，ring=环形座位。
        // 老版本配置没有 layout 字段时，退回按 kind 认。
        let layout = (v["layout"] as? String) ?? ((v["kind"] as? String) == "chain" ? "runs"
            : ((v["kind"] as? String) == "holdem" ? "ring" : ""))
        if layout == "runs" {
            applyChain(v, seat: seat)
            return
        }
        if layout == "ring" {
            applyHoldem(v, seat: seat)
            return
        }
        // 棋盘引擎的视图自带 grids/layers，形状和牌桌都不是一回事，先按 kind 摘出去。
        if v["kind"] as? String == "board" {
            applyBoard(v, seat: seat)
            return
        }
        board = nil
        // 斗地主是 trick 引擎，牌桌形状和 UNO 也不同，先按 kind 摘出去。
        if v["kind"] as? String == "trick" {
            applyDdz(v, seat: seat)
            shed = nil
            return
        }
        // 出牌类的视图带 `others`（别人只剩几张），和卧底那套不是一种形状。
        if v["others"] != nil {
            ddz = nil
            applyShed(v, seat: seat)
            return
        }
        #if DEBUG
        GameStore.frameLog("c applyUndercover seat=\(seat)")
        #endif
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
        // 换玩法时把别的桌面清掉：单例里 GameStore 会跨房间活着，
        // 不清就会拿上一局（或别的玩法）的界面继续画。
        board = nil
        shed = nil
        ddz = nil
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

    /// 棋盘类：配置给几块盘就画几块，客户端不认棋种。
    private func applyBoard(_ v: [String: Any], seat: Int) {
        func cells(_ any: Any?) -> [String?] {
            (any as? [Any] ?? []).map { $0 is NSNull ? nil : ($0 as? String) }
        }
        let grids: [BoardGrid] = (v["grids"] as? [[String: Any]] ?? []).map { g in
            BoardGrid(
                id: g["id"] as? String ?? "",
                label: g["label"] as? String ?? "",
                role: g["role"] as? String ?? "",
                cells: cells(g["cells"]),
                glyphs: g["glyphs"] as? [String: String] ?? [:],
                owners: g["owners"] as? [Int] ?? []
            )
        }
        let fleet: [BoardShip] = (v["fleet"] as? [[String: Any]] ?? []).compactMap { s in
            guard let id = s["id"] as? String else { return nil }
            return BoardShip(
                id: id,
                label: s["label"] as? String ?? id,
                len: s["len"] as? Int ?? 0,
                placed: s["placed"] as? Bool ?? false,
                cells: (s["cells"] as? [[Int]] ?? []).compactMap {
                    $0.count >= 2 ? BoardCell(r: $0[0], c: $0[1]) : nil
                },
                head: (s["head"] as? [[Int]] ?? []).compactMap {
                    $0.count >= 2 ? BoardCell(r: $0[0], c: $0[1]) : nil
                },
                sink: s["sink"] as? String ?? "all"
            )
        }
        let last = v["last"] as? [String: Any]
        var winner: Int?
        var reason = ""
        if let o = v["over"] as? [String: Any] {
            winner = o["winner"] as? Int
            reason = o["reason"] as? String ?? ""
        }
        board = BoardView(
            seat: seat,
            phase: v["phase"] as? String ?? "",
            phaseLabel: v["phase_label"] as? String ?? "",
            parallel: v["parallel"] as? Bool ?? false,
            turn: v["turn"] as? Int ?? 0,
            myTurn: v["my_turn"] as? Bool ?? false,
            submitted: v["submitted"] as? Bool ?? false,
            rows: v["rows"] as? Int ?? 10,
            cols: v["cols"] as? Int ?? 10,
            style: v["style"] as? String ?? "grid",
            grids: grids,
            fleet: fleet,
            lastSeat: last?["seat"] as? Int,
            lastAt: last?["at"] as? [Int],
            lastHit: last?["hit"] as? Bool ?? false,
            winner: winner,
            reason: reason,
            credits: v["credits"] as? [Int] ?? [],
            acted: v["acted"] as? Int ?? 0,
            othersSubmitted: v["others_submitted"] as? [Bool] ?? [],
            actions: v["actions"] as? [String] ?? []
        )
        ddz = nil
        shed = nil
        view = nil
        mySeat = seat
        playing = true
    }

    /// 棋盘类：布一艘船（锚点 + 横竖）。位置合不合法由房主判，驳回会走 notice。
    /// 棋盘类：把一件兵器摆在 (row,col)，rot 是 90° 的旋转次数（直线兵种 0 横 1 竖）。
    /// 点的那一格直接当机头（形状兵种）；锚点由服务端反推。
    private func applyChain(_ v: [String: Any], seat: Int) {
        func card(_ d: [String: Any]) -> ChainCard? {
            guard let id = d["id"] as? String else { return nil }
            return ChainCard(
                id: id,
                suit: d["suit"] as? String ?? "",
                rank: d["rank"] as? Int ?? 0,
                label: d["label"] as? String ?? "",
                sym: d["sym"] as? String ?? ""
            )
        }
        let hand = (v["hand"] as? [[String: Any]] ?? []).compactMap(card)
        let chains: [ChainSlot] = (v["chains"] as? [[String: Any]] ?? []).map { row in
            ChainSlot(
                suit: row["suit"] as? String ?? "",
                label: row["label"] as? String ?? "",
                sym: row["sym"] as? String ?? "",
                started: row["started"] as? Bool ?? false,
                low: row["low"] as? Int,
                high: row["high"] as? Int,
                cards: row["cards"] as? [Int] ?? [],
                done: row["done"] as? Bool ?? false
            )
        }
        var others: [Int: Int] = [:]
        for row in v["others"] as? [[String: Any]] ?? [] {
            if let s = row["seat"] as? Int, let c = row["count"] as? Int { others[s] = c }
        }
        var over: ChainOver?
        if let o = v["over"] as? [String: Any] {
            over = ChainOver(
                remaining: o["remaining"] as? [Int] ?? [],
                winners: o["winners"] as? [Int] ?? []
            )
        }
        chain = ChainView(
            seat: seat,
            turn: v["turn"] as? Int ?? 0,
            myTurn: v["my_turn"] as? Bool ?? false,
            start: v["start"] as? Int ?? 7,
            perCard: v["per_card"] as? Int ?? 1,
            hand: hand,
            legal: Set(v["legal"] as? [String] ?? []),
            chains: chains,
            others: others,
            passes: v["passes"] as? Int ?? 0,
            pile: v["pile"] as? Int ?? 0,
            canDraw: v["can_draw"] as? Bool ?? false,
            blocked: ((v["blocked"] as? [Int]) ?? []).indices.contains(seat)
                ? (v["blocked"] as? [Int])?[seat] ?? 0 : 0,
            blockedAll: v["blocked"] as? [Int] ?? [],
            blockedCost: v["blocked_cost"] as? Int ?? 0,
            over: over,
            credits: v["credits"] as? [Int] ?? []
        )
        board = nil
        shed = nil
        ddz = nil
        view = nil
        mySeat = seat
        playing = true
    }


    private func applyHoldem(_ v: [String: Any], seat: Int) {
        func card(_ d: [String: Any]) -> ChainCard? {
            guard let id = d["id"] as? String else { return nil }
            return ChainCard(
                id: id,
                suit: d["suit"] as? String ?? "",
                rank: d["rank"] as? Int ?? 0,
                label: d["label"] as? String ?? "",
                sym: ""
            )
        }
        let hand = (v["hand"] as? [[String: Any]] ?? []).compactMap(card)
        let community = (v["community"] as? [[String: Any]] ?? []).compactMap(card)
        let seats: [HoldemSeat] = (v["seats"] as? [[String: Any]] ?? []).map { row in
            HoldemSeat(
                seat: row["seat"] as? Int ?? 0,
                stack: row["stack"] as? Int ?? 0,
                bet: row["bet"] as? Int ?? 0,
                folded: row["folded"] as? Bool ?? false,
                count: row["count"] as? Int ?? 0
            )
        }
        var over: HoldemOver?
        if let o = v["over"] as? [String: Any] {
            over = HoldemOver(
                winners: o["winners"] as? [Int] ?? [],
                hand: o["hand"] as? String ?? "",
                pot: o["pot"] as? Int ?? 0,
                won: o["won"] as? Int ?? 0
            )
        }
        holdem = HoldemView(
            seat: seat,
            turn: v["turn"] as? Int ?? 0,
            myTurn: v["my_turn"] as? Bool ?? false,
            round: v["round"] as? Int ?? 0,
            pot: v["pot"] as? Int ?? 0,
            toCall: v["to_call"] as? Int ?? 0,
            minRaise: v["min_raise"] as? Int ?? 0,
            hand: hand,
            community: community,
            seats: seats,
            over: over,
            credits: v["credits"] as? [Int] ?? []
        )
        board = nil
        shed = nil
        ddz = nil
        view = nil
        chain = nil
        mySeat = seat
        playing = true
    }

    func deployShip(_ ship: String, at row: Int, _ col: Int, rot: Int, byHead: Bool = false) {
        var act: [String: Any] = ["act": "deploy", "ship": ship, "rot": rot]
        if byHead {
            act["head_at"] = [row, col]
        } else {
            act["at"] = [row, col]
        }
        send(act)
    }

    /// 棋盘类：打对面一格。
    func fireBoard(at row: Int, _ col: Int) {
        send(["act": "fire", "at": [row, col]])
    }

    /// 棋盘上的通用落子/开炮：动作 id 由配置给，客户端不认棋种。
    func boardAct(_ id: String, at row: Int, _ col: Int) {
        send(["act": id, "at": [row, col]])
    }

    /// 布阵摆歪了：清空自己已摆的船，重来（只在自己还没交的时候有效）。
    func resetDeploy() { send(["act": "reset_deploy"]) }

    /// 一键布阵（房主和客人都能用，走的是房主那套超时代打逻辑）。
    func autoDeploy() { send(["act": "auto_deploy"]) }

    /// 憋七：出一张牌 / 摸一张 / 憋一手。
    func chainPlay(_ id: String) { send(["act": "play", "card": id]) }
    func chainDraw() { send(["act": "draw"]) }
    func chainPass() { send(["act": "pass"]) }

    /// 德州：弃牌、过牌、跟注、加注（加注传"加到多少"）。
    func holdem(_ act: String, amount: Int = 0) {
        var d: [String: Any] = ["act": act]
        if act == "raise" { d["amount"] = amount }
        send(d)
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
        board = nil
        ddz = nil
        view = nil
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

// MARK: - 聚会邀请

/// 邀请消息的载荷：一条普通文本，前缀固定，点开就能进房。
enum PartyInvite {
    static let scheme = "docklet-party://join"

    static func make(code: String, address: String, from: String) -> String {
        var comps = URLComponents()
        comps.scheme = "docklet-party"
        comps.host = "join"
        comps.queryItems = [
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "addr", value: address),
            URLQueryItem(name: "from", value: from)
        ]
        let text = comps.string ?? "\(scheme)?code=\(code)&addr=\(address)&from=\(from)"
        // 给聊天窗口里一眼能读的说明行，解析时只看第一行。
        return "【聚会邀请】\(from) 开了个房间，点这里加入\n" + text
    }

    struct Payload {
        let code: String
        let address: String?
        let from: String
    }

    static func parse(_ text: String?) -> Payload? {
        guard let text, text.contains("docklet-party://join") else { return nil }
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("docklet-party://") }),
              let comps = URLComponents(string: String(line)) else { return nil }
        let items = comps.queryItems ?? []
        guard let code = items.first(where: { $0.name == "code" })?.value, code.count == 6 else { return nil }
        let addr = items.first(where: { $0.name == "addr" })?.value
        let from = items.first(where: { $0.name == "from" })?.value ?? "网上邻居"
        return Payload(code: code, address: addr, from: from)
    }
}

/// 聚会房的全局入口：网邻页的按钮、聊天里的邀请消息都从这里打开，
/// 这样不会有多个 fullScreenCover 抢同一个视图。
@MainActor
final class PartyRouter: ObservableObject {
    static let shared = PartyRouter()

    @Published var showGame = false
    private var pendingCode: String?
    private var pendingAddress: String?
    private var pendingAutoOpen = false

    func open() { showGame = true }

    /// 点邀请消息：记下房间信息，等聊天页收起后再开房。
    func acceptInvite(code: String, address: String?) {
        pendingCode = code
        pendingAddress = address
        pendingAutoOpen = true
    }

    /// 聊天页收起时调用；有邀请就打开聚会页。
    func openIfPending() {
        guard pendingAutoOpen else { return }
        pendingAutoOpen = false
        showGame = true
    }

    /// 聚会页起来后取走预填的房间码。
    func takePendingJoin() -> (code: String, address: String?)? {
        guard let code = pendingCode else { return nil }
        let addr = pendingAddress
        pendingCode = nil
        pendingAddress = nil
        return (code, addr)
    }
}
