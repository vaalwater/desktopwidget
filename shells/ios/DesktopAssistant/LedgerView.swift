import SwiftUI
import CryptoKit
import UserNotifications

// MARK: - 本地提醒（不同步）

/// 一行的提醒：什么时候、做没做完。只属于这台设备。
struct LedgerMemo: Codable, Equatable {
    var at: Date
    var done: Bool
    /// 上次「响过」的时刻。一条提醒只响一次，改时间会清空它。
    /// 老文件没有这个字段，解出来是 nil，正好当「还没响过」。
    var fired: Date?
    /// 这条是否已经交给系统排过队（排过、现在却不在队列里 = 系统已经响过了）。
    /// 老文件没有，解出来是 nil，按「没排过」处理。
    var scheduled: Bool?

    init(at: Date, done: Bool, fired: Date? = nil) {
        self.at = at
        self.done = done
        self.fired = fired
    }
}

/// 到点该响的一条：带备忘/行 id，通知点开能定位。
struct DueMemo {
    let ledger: String
    let row: String
    let at: Date
}

/// 提醒存在本机 JSON 里，跟备忘数据完全分开——不参与合并、不进增量、不上网。
final class LedgerMemoStore: ObservableObject {
    static let shared = LedgerMemoStore()

    @Published private(set) var all: [String: [String: LedgerMemo]] = [:]
    private let url: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopAssistant", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("ledger_memos.json")
        if let data = try? Data(contentsOf: url),
           let book = try? JSONDecoder().decode([String: [String: LedgerMemo]].self, from: data) {
            all = book
        }
    }

    func memo(_ ledger: String, _ row: String) -> LedgerMemo? { all[ledger]?[row] }

    func set(_ ledger: String, _ row: String, _ memo: LedgerMemo?) {
        var book = all[ledger] ?? [:]
        if var memo {
            if let old = book[row], old.at == memo.at {
                // 时间没变：只是勾了完成或者重开面板，别把「响过 / 已排期」抹掉，
                // 否则下次进 App 会把响过的提醒再补一遍。
                if memo.fired == nil { memo.fired = old.fired }
                if memo.scheduled == nil { memo.scheduled = old.scheduled }
            } else {
                // 换了时间就当新提醒：作废「响过」，到点再响一次。
                memo.fired = nil
                memo.scheduled = nil
            }
            book[row] = memo
        } else {
            book.removeValue(forKey: row)
        }
        if book.isEmpty { all[ledger] = nil } else { all[ledger] = book }
        persist()
    }

    /// 到点、没勾完成、这个时间点还没响过的那些。
    func dueMemos(now: Date = Date()) -> [DueMemo] {
        var out: [DueMemo] = []
        for (ledger, rows) in all {
            for (row, memo) in rows where !memo.done {
                guard memo.at <= now else { continue }
                if let fired = memo.fired, fired >= memo.at { continue }
                out.append(DueMemo(ledger: ledger, row: row, at: memo.at))
            }
        }
        return out.sorted { $0.at < $1.at }
    }

    /// 整本备忘被删：把它的提醒和系统里排队的通知一起撤掉。
    func clearAll(_ ledger: String) {
        guard let rows = all[ledger] else { return }
        for row in rows.keys { LedgerReminders.cancel(ledger: ledger, row: row) }
        all[ledger] = nil
        persist()
    }

    /// 行没了（本机删的或对端删的）：提醒和排队中的通知一起撤掉。
    func prune(_ ledger: String, rows: Set<String>) {
        guard let book = all[ledger] else { return }
        let orphans = book.keys.filter { !rows.contains($0) }
        guard !orphans.isEmpty else { return }
        for row in orphans { LedgerReminders.cancel(ledger: ledger, row: row) }
        var kept = book
        orphans.forEach { kept.removeValue(forKey: $0) }
        all[ledger] = kept.isEmpty ? nil : kept
        persist()
    }

    /// 记下「这条已经交给系统排队了」。系统到点自己响，本地收不到回调，
    /// 只能靠这个标记 + 队列里没有它，倒推它已经响过。
    func markScheduled(_ ledger: String, _ row: String) {
        guard var book = all[ledger], var memo = book[row] else { return }
        memo.scheduled = true
        memo.fired = nil
        book[row] = memo
        all[ledger] = book
        persist()
    }

    func markFired(_ ledger: String, _ row: String) {
        guard var book = all[ledger], var memo = book[row] else { return }
        memo.fired = Date()
        book[row] = memo
        all[ledger] = book
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - 提醒到点

/// 到点了得响一声。iOS 走系统通知：设提醒时就把一条日历通知交给系统排队，
/// 锁屏、切出去、App 被系统清掉都照响；改时间/勾完成/清掉时把排着的撤掉。
///
/// 另外开机兜一次：关着机错过了的提醒，回到 App 时补一条，不重复轰炸。
enum LedgerReminders {
    private static func id(_ ledger: String, _ row: String) -> String {
        "ledger-memo-\(ledger)-\(row)"
    }

    static func start() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            DispatchQueue.main.async { catchUp() }
        }
        catchUp()
    }

    static func schedule(ledger: String, row: String, text: String, at date: Date) {
        guard date > Date() else { return }
        let content = UNMutableNotificationContent()
        content.title = "备忘提醒"
        content.body = text.isEmpty ? "有一条提醒到点了" : text
        content.sound = .default
        content.userInfo = ["ledger": ledger, "row": row]
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let request = UNNotificationRequest(
            identifier: id(ledger, row),
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
        )
        UNUserNotificationCenter.current().add(request) { error in
            guard error == nil else { return }
            DispatchQueue.main.async {
                LedgerMemoStore.shared.markScheduled(ledger, row)
            }
        }
    }

    static func cancel(ledger: String, row: String) {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [id(ledger, row)])
    }

    /// 进 App 时对一次账：
    /// - 到点了、也早就交给系统排过队、但现在不在队列里 → 系统已经响过了，只补记「响过」；
    /// - 到点了、从没排上队（当时关着机 / 没给通知权限）→ 现在补一条。
    static func catchUp() {
        let store = LedgerMemoStore.shared
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let queued = Set(pending.map(\.identifier))
            DispatchQueue.main.async {
                for memo in store.dueMemos() {
                    let ident = id(memo.ledger, memo.row)
                    if queued.contains(ident) { continue }   // 还在队列里，等系统自己响
                    let rec = store.memo(memo.ledger, memo.row)
                    if rec?.scheduled == true {
                        // 排过队、现在队里没它：系统已经响过了，别再来一遍。
                        store.markFired(memo.ledger, memo.row)
                        continue
                    }
                    let content = UNMutableNotificationContent()
                    content.title = "备忘提醒"
                    content.body = "有一条提醒到点了（\(memoStamp(memo.at))）"
                    content.sound = .default
                    content.userInfo = ["ledger": memo.ledger, "row": memo.row]
                    center.add(
                        UNNotificationRequest(identifier: "ledger-memo-now-\(memo.ledger)-\(memo.row)",
                                             content: content, trigger: nil)
                    )
                    store.markFired(memo.ledger, memo.row)
                }
            }
        }
    }

    private static func memoStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M-d HH:mm"
        return f.string(from: date)
    }
}

// MARK: - 数据

/// 备忘摘要（列表、回收站共用）。
struct LedgerSummary: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let rows: Int
    let conflicts: Int
    let shares: Int
    let sync: String
    let updatedAt: Int64
    /// 对端送来的改动还没看过：列表里点红点，底部「备忘」上挂数字。
    let unread: Int

    enum CodingKeys: String, CodingKey {
        case id, title, rows, conflicts, shares, sync, unread
        case updatedAt = "updated_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        rows = try c.decode(Int.self, forKey: .rows)
        conflicts = try c.decode(Int.self, forKey: .conflicts)
        shares = try c.decode(Int.self, forKey: .shares)
        sync = try c.decode(String.self, forKey: .sync)
        updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
        unread = (try? c.decode(Int.self, forKey: .unread)) ?? 0
    }
}

/// 底部导航「备忘」的红点：只数「有几本备忘有没看过的对端改动」。
///
/// 列表页自己有 `LedgerStore`，但那个对象只在备忘页活着；底栏要一直显示，
/// 所以单独开一个轻量轮询，只读一次列表 JSON。
@MainActor
final class LedgerUnreadStore: ObservableObject {
    static let shared = LedgerUnreadStore()

    @Published private(set) var count = 0

    private weak var transfer: TransferStore?
    private var timer: Timer?
    private var nudge: NSObjectProtocol?

    private init() {}

    func bind(_ transfer: TransferStore) {
        guard self.transfer !== transfer else { return }
        self.transfer = transfer
        // 换绑时先把旧观察者摘掉：否则每绑一次就多一个，之后同一条通知会跑几次 refresh。
        if let nudge {
            NotificationCenter.default.removeObserver(nudge)
        }
        nudge = NotificationCenter.default.addObserver(
            forName: TransferStore.ledgerNudge, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        refresh()
    }

    /// 读一坨台账 JSON：缓冲不够时 FFI 回「需要多少字节」，扩了再要一次。
    nonisolated static func readJSON(
        _ initial: Int,
        _ body: (UnsafeMutablePointer<CChar>, Int) -> Int32
    ) -> String? {
        var cap = initial
        while cap <= 32 * 1024 * 1024 {
            var buffer = [CChar](repeating: 0, count: cap)
            let rc = buffer.withUnsafeMutableBufferPointer { body($0.baseAddress!, $0.count) }
            if rc == 0 { return String(cString: buffer) }
            if rc < 0 { return nil }
            cap = max(Int(rc), cap * 2)
        }
        return nil
    }

    func refresh() {
        guard let session = transfer?.rawSession else { return }
        guard let json = Self.readJSON(256 * 1024, { (buf, cap) in
            da_ledger_list(session, buf, cap)
        }) else { return }
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["items"] as? [[String: Any]] else { return }
        let fresh = items.filter { (($0["unread"] as? Int) ?? 0) > 0 }.count
        if fresh != count { count = fresh }
    }
}

struct LedgerListPayload: Decodable {
    let ok: Bool
    let items: [LedgerSummary]
    let trash: [LedgerSummary]
}

struct LedgerLastEdit: Decodable, Equatable {
    let by: String
    let at: Int64
    let field: String
    let old: String?
    let new: String?
}

struct LedgerRow: Decodable, Identifiable, Equatable {
    let id: String
    let seq: UInt64
    let text: String
    let color: String?
    let updatedAt: Int64
    let updatedBy: String
    let lastEdit: LedgerLastEdit?

    enum CodingKeys: String, CodingKey {
        case id, seq, text, color
        case updatedAt = "updated_at"
        case updatedBy = "updated_by"
        case lastEdit = "last_edit"
    }
}

struct LedgerConflict: Decodable, Identifiable, Equatable {
    let id: String
    let rowID: String
    let field: String
    let mine: String?
    let theirs: String?
    let mineDeleted: Bool
    let theirsDeleted: Bool
    let mineBy: String
    let mineAt: Int64
    let theirsBy: String
    let theirsAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, field, mine, theirs
        case rowID = "row_id"
        case mineDeleted = "mine_deleted"
        case theirsDeleted = "theirs_deleted"
        case mineBy = "mine_by"
        case mineAt = "mine_at"
        case theirsBy = "theirs_by"
        case theirsAt = "theirs_at"
    }

    /// 上下两行：先对端（上），再本机（下）——和产品稿一致。
    var theirsText: String { theirsDeleted ? "（对端删除了这一行）" : (theirs ?? "") }
    var mineText: String { mineDeleted ? "（本机删除了这一行）" : (mine ?? "") }
}

struct LedgerShare: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let sync: String
}

struct LedgerDetail: Decodable, Equatable {
    let ok: Bool
    let id: String
    let title: String
    let sync: String
    let conflictLabel: String?
    let rows: [LedgerRow]
    let conflicts: [LedgerConflict]
    let shares: [LedgerShare]

    enum CodingKeys: String, CodingKey {
        case ok, id, title, sync, rows, conflicts, shares
        case conflictLabel = "conflict_label"
    }
}

struct LedgerPeer: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let online: Bool
    let platform: String
    let shared: Bool
}

struct LedgerPeersPayload: Decodable {
    let ok: Bool
    let items: [LedgerPeer]
}

// MARK: - 桥

/// 只做「调 FFI、解 JSON」。所有规则都在 Rust 里，这里不许有业务判断。
@MainActor
final class LedgerStore: ObservableObject {
    @Published private(set) var items: [LedgerSummary] = []
    @Published private(set) var trash: [LedgerSummary] = []
    @Published private(set) var detail: LedgerDetail?
    @Published private(set) var peers: [LedgerPeer] = []
    @Published private(set) var errorText: String?

    private weak var transfer: TransferStore?
    private var nudgeObserver: NSObjectProtocol?

    init() {
        // 传输层一有动静（尤其「收到一帧备忘」）就立刻对表：
        // 以前只有详情页开着时每 8 秒轮一次，对方删了行要盯着等。
        nudgeObserver = NotificationCenter.default.addObserver(
            forName: TransferStore.ledgerNudge, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncTick() }
        }
    }

    deinit {
        if let nudgeObserver { NotificationCenter.default.removeObserver(nudgeObserver) }
    }

    func bind(_ transfer: TransferStore) {
        self.transfer = transfer
    }

    /// 吞掉收件箱里的帧，有变化就刷新当前页面。
    private func syncTick() {
        guard transfer != nil else { return }
        let touched = tick()
        guard !touched.isEmpty else { return }
        refreshList()
        if let id = detail?.id, touched.contains(id) { refreshDetail(id) }
    }

    private func call(
        _ body: (UnsafeMutableRawPointer, UnsafeMutablePointer<CChar>, Int) -> Int32
    ) -> String? {
        guard let session = transfer?.rawSession else { return nil }
        // 缓冲不够时 FFI 回「需要多少字节」（>0），扩了再要一次；
        // 早先固定 512KB 且截断也算成功，大备忘会直接解不出来。
        var cap = 128 * 1024
        while cap <= 32 * 1024 * 1024 {
            var buffer = [CChar](repeating: 0, count: cap)
            let rc = buffer.withUnsafeMutableBufferPointer {
                body(session, $0.baseAddress!, $0.count)
            }
            if rc == 0 { return String(cString: buffer) }
            if rc < 0 { return nil }
            cap = max(Int(rc), cap * 2)
        }
        return nil
    }

    private func decode<T: Decodable>(_ type: T.Type, from json: String?) -> T? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            errorText = "解析失败：\(error.localizedDescription)"
            return nil
        }
    }

    func refreshList() {
        let json = call { da_ledger_list($0, $1, $2) }
        guard let payload = decode(LedgerListPayload.self, from: json) else { return }
        items = payload.items
        trash = payload.trash
        if !payload.ok { errorText = "备忘列表读取失败" }
    }

    func refreshDetail(_ id: String) {
        let json = call { da_ledger_detail($0, id, $1, $2) }
        guard let payload = decode(LedgerDetail.self, from: json) else { return }
        if payload.ok {
            detail = payload
            LedgerMemoStore.shared.prune(id, rows: Set(payload.rows.map(\.id)))
        } else {
            errorText = "备忘读取失败"
        }
    }

    /// 对一次表：吞掉收件箱里的帧，再问一遍在线设备。返回**内容真的变了**的备忘 id。
    @discardableResult
    func tick() -> [String] {
        let json = call { da_ledger_tick($0, $1, $2) }
        return decode([String].self, from: json) ?? []
    }

    func create(_ title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        _ = call { da_ledger_create($0, clean, $1, $2) }
        refreshList()
    }

    func addRow(_ ledger: String, text: String) {
        let json = call { da_ledger_add_row($0, ledger, text, $1, $2) }
        if let payload = decode(LedgerDetail.self, from: json), payload.ok { detail = payload }
        refreshList()
    }

    func setRow(_ ledger: String, row: String, text: String) {
        let json = call { da_ledger_set_row($0, ledger, row, text, $1, $2) }
        if let payload = decode(LedgerDetail.self, from: json), payload.ok { detail = payload }
    }

    func setColor(_ ledger: String, row: String, color: String?) {
        let json = call { da_ledger_set_row_color($0, ledger, row, color ?? "", $1, $2) }
        if let payload = decode(LedgerDetail.self, from: json), payload.ok { detail = payload }
    }

    func removeRow(_ ledger: String, row: String) {
        let json = call { da_ledger_remove_row($0, ledger, row, $1, $2) }
        if let payload = decode(LedgerDetail.self, from: json), payload.ok { detail = payload }
        refreshList()
    }

    func restoreRow(_ ledger: String, row: String) {
        let json = call { da_ledger_restore_row($0, ledger, row, $1, $2) }
        if let payload = decode(LedgerDetail.self, from: json), payload.ok { detail = payload }
    }

    func loadPeers(_ ledger: String) {
        let json = call { da_ledger_peers($0, ledger, $1, $2) }
        if let payload = decode(LedgerPeersPayload.self, from: json) {
            peers = payload.items
        }
    }

    func share(_ ledger: String, add: [String], remove: [String]) {
        if !add.isEmpty {
            let csv = add.joined(separator: ",")
            if let payload = decode(LedgerDetail.self, from: call { da_ledger_share($0, ledger, csv, $1, $2) }),
               payload.ok {
                detail = payload
            }
        }
        for peer in remove {
            if let payload = decode(LedgerDetail.self, from: call { da_ledger_unshare($0, ledger, peer, $1, $2) }),
               payload.ok {
                detail = payload
            }
        }
        if !add.isEmpty || !remove.isEmpty {
            loadPeers(ledger)
            refreshList()
        }
    }

    func delete(_ ledger: String) {
        _ = call { da_ledger_delete($0, ledger, $1, $2) }
        LedgerMemoStore.shared.clearAll(ledger)
        detail = nil
        refreshList()
    }

    /// 从回收站捞回来（对端早删了，捞回也只在本机）。
    func restoreLedger(_ ledger: String) {
        _ = call { da_ledger_restore_ledger($0, ledger, $1, $2) }
        refreshList()
    }

    func resolve(_ ledger: String, conflict: String, choice: String) {
        let json = call { da_ledger_resolve($0, ledger, conflict, choice, $1, $2) }
        if let payload = decode(LedgerDetail.self, from: json), payload.ok { detail = payload }
    }
}

// MARK: - 颜色 / 时间

enum LedgerColor {
    static let all: [(id: String, name: String, color: Color)] = [
        ("yellow", "黄", .yellow),
        ("green", "绿", .green),
        ("blue", "蓝", .blue),
        ("red", "红", .red),
        ("purple", "紫", .purple),
    ]

    static func swatch(_ id: String?) -> Color {
        guard let id, let hit = all.first(where: { $0.id == id }) else {
            return Color.secondary.opacity(0.15)
        }
        return hit.color
    }

    static func name(_ id: String) -> String {
        all.first(where: { $0.id == id })?.name ?? id
    }
}

private func timeText(_ ts: Int64) -> String {
    guard ts > 0 else { return "" }
    let date = Date(timeIntervalSince1970: TimeInterval(ts))
    let formatter = DateFormatter()
    formatter.dateFormat = "MM-dd HH:mm"
    return formatter.string(from: date)
}

/// 单元格里那行小字：谁在什么时候改的。
private func stampLine(_ row: LedgerRow) -> String {
    guard let last = row.lastEdit else { return "" }
    return "\(last.by) · \(shortTime(last.at))"
}

private func shortTime(_ ts: Int64) -> String {
    guard ts > 0 else { return "" }
    let date = Date(timeIntervalSince1970: TimeInterval(ts))
    let formatter = DateFormatter()
    formatter.dateFormat = "MM-dd HH:mm"
    return formatter.string(from: date)
}

// MARK: - 共享邀请

/// 对方把备忘共享给你时，会通过网上邻居发一条消息。
/// 第一行给人看，第二行是壳子认的链接——发消息的是核心（core/da-app 的 ledger_share），
/// 这里只负责认出它并在聊天里做成一个可点的卡片。
enum LedgerInvite {
    static let scheme = "docklet-ledger://open"

    struct Payload {
        let ledger: String
        /// 从「」里抠出来的标题，只用于显示；真标题以本地这本为准。
        let title: String?
        let from: String?
    }

    static func parse(_ text: String?) -> Payload? {
        guard let text, text.contains(scheme) else { return nil }
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("docklet-ledger://") }),
              let comps = URLComponents(string: String(line)),
              let ledger = (comps.queryItems ?? []).first(where: { $0.name == "id" })?.value,
              !ledger.isEmpty
        else { return nil }
        let first = text.split(separator: "\n").first.map(String.init) ?? ""
        var title: String?
        if let l = first.firstIndex(of: "「"), let r = first[l...].firstIndex(of: "」"), l < r {
            title = String(first[first.index(after: l)..<r])
        }
        var from: String?
        if first.contains("把备忘") {
            let head = first.replacingOccurrences(of: "【备忘邀请】", with: "")
            if let range = head.range(of: " 把备忘") {
                from = String(head[head.startIndex..<range.lowerBound])
            }
        }
        return Payload(ledger: ledger, title: title, from: from)
    }
}

// MARK: - 列表页

struct LedgerListView: View {
    @EnvironmentObject private var store: TransferStore
    @StateObject private var ledger = LedgerStore()
    @State private var creating = false
    @State private var newTitle = ""
    @State private var pendingDelete: LedgerSummary?
    /// 点进去的备忘 id（用路径数组，DEBUG 里可以直接把某一本顶进来截图）。
    @State private var path: [String] = []
    /// 底部一闪而过的提示（删除备忘后用它代替「页面中间转圈」）。
    @State private var toast: String?
    /// 正在等对端送过来的那一本（通知/邀请点进来时用）。
    @State private var pendingOpenID: String?

    var body: some View {
        NavigationStack(path: $path) {
            // 标题和「+」放同一行：系统的大标题在导航栏下面一层，跟右上角的按钮
            // 永远差一截，索性自己画一条顶栏，让两者齐平。
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 12) {
                    Text("备忘")
                        .font(.system(size: 34, weight: .bold))
                    Spacer(minLength: 8)
                    Button {
                        newTitle = ""
                        creating = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 38, height: 38)
                            .background(Color.accentColor.opacity(0.18), in: Circle())
                            .overlay(Circle().strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 6)

                List {
                if ledger.items.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("还没有备忘").font(.headline)
                            Text("备忘是一张只有行的清单：早饭 15、打车 30……\n两台设备各装一份，碰面时自动对表。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                }
                Section {
                    ForEach(ledger.items) { item in
                        NavigationLink(value: item.id) {
                            LedgerRowCell(item: item)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                pendingDelete = item
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                // 回收站是个入口，不是一堆塞在列表里的条目。
                Section {
                    NavigationLink {
                        LedgerTrashView(store: ledger)
                    } label: {
                        HStack {
                            Label("回收站", systemImage: "trash")
                            Spacer()
                            Text(ledger.trash.isEmpty ? "" : "\(ledger.trash.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: String.self) { id in
                LedgerDetailView(
                    ledgerID: id,
                    title: ledger.items.first(where: { $0.id == id })?.title ?? "备忘",
                    store: ledger,
                    onDeleted: { toast = "已删除，7 天内还能从回收站捞回来" }
                )
            }
            .overlay(alignment: .bottom) {
                if let toast {
                    Text(toast)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.78), in: Capsule())
                        .padding(.bottom, 40)
                        .transition(.opacity)
                        .task {
                            try? await Task.sleep(nanoseconds: 2_200_000_000)
                            withAnimation { self.toast = nil }
                        }
                }
            }
            .alert("新建备忘", isPresented: $creating) {
                TextField("名字，比如「这个月花销」", text: $newTitle)
                Button("取消", role: .cancel) {}
                Button("新建") { ledger.create(newTitle) }
            }
            // 用居中弹窗，不用底部的 action sheet：从底部滑出来的那一张
            // 离手指太远，确认删除这种要紧的事不该放在屏幕最下沿。
            .alert("删除这份备忘？", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            )) {
                Button("删除", role: .destructive) {
                    if let item = pendingDelete { ledger.delete(item.id) }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("本机进回收站保留 7 天，对端直接删除，不能撤销。")
            }
            .onReceive(NotificationCenter.default.publisher(for: .ledgerOpenRequested)) { _ in
                openRequestedLedger()
            }
            .onAppear {
                ledger.bind(store)
                ledger.tick()
                ledger.refreshList()
                openRequestedLedger()
                #if DEBUG
                // 调试钩子：直接落到某一本备忘，方便截图与联调。
                if let id = ProcessInfo.processInfo.environment["DA_IOS_LEDGER"], !id.isEmpty,
                   ledger.items.contains(where: { $0.id == id }) {
                    path = [id]
                }
                #endif
            }
        }
    }

    /// 通知/邀请点进来时要落到那一本。
    /// 冷启动时列表可能还没加载完；共享刚发出去时对端的帧也可能还在路上，所以多等几拍。
    private func openRequestedLedger(attempt: Int = 0) {
        if attempt == 0 {
            guard let id = LedgerOpenBus.shared.consume() else { return }
            pendingOpenID = id
        }
        guard let id = pendingOpenID else { return }
        if ledger.items.contains(where: { $0.id == id }) {
            pendingOpenID = nil
            path = [id]
            return
        }
        ledger.refreshList()
        if attempt < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                openRequestedLedger(attempt: attempt + 1)
            }
        } else {
            pendingOpenID = nil
            toast = "这本备忘还没同步过来，稍后再试"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                if toast == "这本备忘还没同步过来，稍后再试" { toast = nil }
            }
        }
    }
}

private struct LedgerRowCell: View {
    let item: LedgerSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(item.title).font(.body.weight(.medium))
                if item.unread > 0 {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                }
                if item.conflicts > 0 {
                    Text("\(item.conflicts)")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.red.opacity(0.15), in: Capsule())
                        .foregroundStyle(.red)
                }
                Spacer()
            }
            Text("\(item.rows) 行 · \(item.sync)" + (item.shares > 0 ? " · \(item.shares) 台设备" : ""))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 回收站

struct LedgerTrashView: View {
    @ObservedObject var store: LedgerStore

    var body: some View {
        List {
            if store.trash.isEmpty {
                Text("回收站是空的。")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            ForEach(store.trash) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.title)
                    Text("\(item.rows) 行 · 已删除")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("捞回来") {
                        store.restoreLedger(item.id)
                    }
                    .font(.footnote)
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 4)
            }
        }
        .navigationTitle("回收站")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Text("只在本机保留 7 天。对端在删除那一刻就已经删掉了。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(8)
        }
        .onAppear {
            store.refreshList()
        }
    }
}

// MARK: - 详情页（表格）

/// 备忘里可以粘一条「文件引用」：点一下就打开那个文件——图片直接预览，其它类型跳到「文件」页。
/// 一行里可能混排（一段话后面跟着一条或几条引用），所以按片段切开来渲染。
enum LedgerFileRef {
    static let prefix = "docklet-file://open"
    /// 换台设备就没有这个文件，跳文件页前得先看看在不在。
    static let missingHint = "这台设备上没有这个文件，引用指向的是收到文件的那台设备。"

    struct Ref: Identifiable, Hashable {
        /// 内容 SHA-256（小写十六进制）。这是主键：同一份文件在哪台设备上都是这个 key。
        let key: String
        let name: String
        /// 内容字节数。只用来少算几次哈希：大小不同内容必然不同，老链接没有这个参数照常能用。
        let size: Int?

        var id: String { key }
        var isImage: Bool {
            Self.imageExts.contains((name as NSString).pathExtension.lowercased())
        }
        private static let imageExts: Set<String> = [
            "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tiff", "tif", "bmp", "avif",
        ]
    }

    enum Run: Identifiable {
        case text(String)
        case ref(Ref)

        var id: String {
            switch self {
            case .text(let t): return "t:" + t
            case .ref(let r): return "r:" + r.key
            }
        }
    }

    static func parse(_ token: String) -> Ref? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix), let comps = URLComponents(string: trimmed) else { return nil }
        let items = comps.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let key = value("key"), let name = value("name") else { return nil }
        return Ref(key: key, name: name, size: value("size").flatMap { Int($0) })
    }

    /// 链接是单个百分号编码过的 token，不含空白，按空白断开就行。
    static func runs(_ text: String) -> [Run] {
        var out: [Run] = []
        var buffer = ""
        let chars = Array(text)
        let key = Array(prefix)
        var i = 0
        while i < chars.count {
            if chars[i...].starts(with: key) {
                var j = i
                while j < chars.count, !chars[j].isWhitespace { j += 1 }
                if let ref = parse(String(chars[i..<j])) {
                    if !buffer.isEmpty {
                        out.append(.text(buffer))
                        buffer = ""
                    }
                    out.append(.ref(ref))
                    i = j
                    continue
                }
            }
            buffer.append(chars[i])
            i += 1
        }
        if !buffer.isEmpty { out.append(.text(buffer)) }
        if out.isEmpty { out.append(.text("")) }
        return out
    }

    static func hasReference(_ text: String) -> Bool {
        runs(text).contains { if case .ref = $0 { return true } else { return false } }
    }

    static func make(path: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=?+#")
        let name = (path as NSString).lastPathComponent
        let n = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        guard let key = digest(path) else { return "" }
        LedgerRefIndex.remember(key: key, path: path)
        let size = fileSize(path).map { "&size=\($0)" } ?? ""
        return "\(prefix)?name=\(n)&key=\(key)\(size)"
    }

    static func fileSize(_ path: String) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return (attrs[.size] as? NSNumber)?.intValue
    }

    /// 这个引用在本机能不能打开：索引里记着路径且文件还在 → 同名候选 → 整目录。
    /// 比内容之前先比大小，大小不同就没必要读盘算哈希。
    static func resolve(_ ref: Ref) -> URL? {
        if let path = LedgerRefIndex.path(for: ref.key), FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        let target = baseName(ref.name)
        for dir in searchDirs() {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            let named = items.filter { baseName($0.lastPathComponent) == target }
            for item in named where matches(item, ref) {
                LedgerRefIndex.remember(key: ref.key, path: item.path)
                return item
            }
            for item in items where !named.contains(item) {
                guard matches(item, ref) else { continue }
                LedgerRefIndex.remember(key: ref.key, path: item.path)
                return item
            }
        }
        return nil
    }

    private static func matches(_ url: URL, _ ref: Ref) -> Bool {
        if let want = ref.size, fileSize(url.path) != want { return false }
        return digest(url.path) == ref.key
    }

    static func digest(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func baseName(_ name: String) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        var stem = ns.deletingPathExtension
        while stem.hasSuffix(")"), let open = stem.lastIndex(of: "(") {
            let inner = stem[stem.index(after: open)..<stem.index(before: stem.endIndex)]
            guard !inner.isEmpty, inner.allSatisfy({ $0.isNumber }) else { break }
            stem = String(stem[..<open]).trimmingCharacters(in: .whitespaces)
        }
        return ext.isEmpty ? stem : stem + "." + ext
    }

    private static func searchDirs() -> [URL] {
        let fm = FileManager.default
        var dirs: [URL] = []
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            dirs.append(docs.appendingPathComponent("Received"))
        }
        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            dirs.append(support.appendingPathComponent("DesktopAssistant/Received"))
        }
        return dirs
    }
}

/// hash → 本机路径的小索引（和 mac 端同构）。可能从后台线程问，所以自己加锁。
enum LedgerRefIndex {
    private static let lock = NSLock()
    private static var map: [String: String]?

    private static var fileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("DesktopAssistant/ref_index.json")
    }

    private static func load() -> [String: String] {
        if let map { return map }
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            map = [:]
            return [:]
        }
        map = decoded
        return decoded
    }

    static func path(for key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return load()[key]
    }

    static func remember(key: String, path: String) {
        lock.lock()
        var current = load()
        guard current[key] != path else {
            lock.unlock()
            return
        }
        current[key] = path
        map = current
        lock.unlock()
        persist(current)
    }

    /// 文件被物理删除时，把指向它的索引项一起清掉，避免备忘引用还认着一条死路径。
    static func forget(path: String) {
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        forget(matching: { URL(fileURLWithPath: $0).standardizedFileURL.path == target })
    }

    /// 清理所有指向已不存在文件的索引项（消息过期清理 / 外部删文件后调用）。
    static func pruneMissing() {
        forget(matching: { !FileManager.default.fileExists(atPath: $0) })
    }

    private static func forget(matching shouldRemove: (String) -> Bool) {
        lock.lock()
        var current = load()
        let before = current.count
        current = current.filter { !shouldRemove($0.value) }
        guard current.count != before else {
            lock.unlock()
            return
        }
        map = current
        lock.unlock()
        persist(current)
    }

    private static func persist(_ current: [String: String]) {
        guard let url = fileURL, let data = try? JSONEncoder().encode(current) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }
}

/// 文字和引用胶囊混排时用的自动折行布局：排满一行就换行，胶囊整体不会被切断。
struct LedgerRefFlow: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var widest: CGFloat = 0
        for view in subviews {
            var size = view.sizeThatFits(.unspecified)
            if size.width > maxWidth { size.width = maxWidth }
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(widest, maxWidth), height: y + lineHeight)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void
    ) {
        let maxWidth = bounds.width
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for view in subviews {
            var size = view.sizeThatFits(.unspecified)
            if size.width > maxWidth { size.width = maxWidth }
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            view.place(
                at: CGPoint(x: bounds.minX + x, y: bounds.minY + y),
                proposal: ProposedViewSize(size)
            )
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

/// 引用胶囊：纸夹/图片图标 + 文件名。
struct LedgerRefChip: View {
    let ref: LedgerFileRef.Ref

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: ref.isImage ? "photo" : "paperclip")
                .font(.system(size: 10, weight: .semibold))
            Text(ref.name)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.accentColor.opacity(0.12)))
        .foregroundStyle(Color.accentColor)
    }
}

/// 预览用的一张小票：解析出来的本机地址 + 显示名。
struct LedgerPreviewItem: Identifiable {
    let url: URL
    let name: String
    var id: String { url.path }
}

/// 图片引用的预览：整屏黑底，双指捏合之外还支持点一下关掉。
struct LedgerRefPreview: View {
    let item: LedgerPreviewItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image = UIImage(contentsOfFile: item.url.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(12)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 34))
                    Text("这张图打不开").font(.headline)
                }
                .foregroundStyle(.white)
            }
            VStack {
                HStack {
                    Text(item.name)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                Spacer()
            }
        }
        .statusBarHidden()
    }
}

/// 备忘里点了非图片引用：切到「文件」页去找它。RootView 监听这个（跨标签页只能这么通知）。
@MainActor
final class LedgerFileOpenBus: ObservableObject {
    static let shared = LedgerFileOpenBus()
    @Published var path: String?
    private var token = 0

    func request(_ path: String) {
        token += 1
        self.path = path
    }
}

struct LedgerDetailView: View {
    let ledgerID: String
    let title: String
    @ObservedObject var store: LedgerStore
    /// 删掉这本之后要回列表，并给一句提示。
    var onDeleted: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var memos = LedgerMemoStore.shared

    @State private var editing: LedgerRow?
    @State private var editText = ""
    /// 正在改的是刚点「新加一行」建出来的空格子：取消就该把它清掉。
    @State private var editingIsNew = false
    @State private var showShare = false
    @State private var showDelete = false
    @State private var timer: Timer?
    /// 正在看哪张图片引用。
    @State private var refPreview: LedgerPreviewItem?
    @State private var showRefMissing = false
    /// 正在给哪一行设提醒。
    @State private var memoRow: LedgerRow?
    @State private var memoDate = Date()
    @State private var memoDone = false

    private let headWidth: CGFloat = 40
    private let remindWidth: CGFloat = 110

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if let detail = store.detail {
                    if !detail.conflicts.isEmpty {
                        conflictSection(detail)
                    }
                    table(detail)
                } else {
                    ProgressView().padding(.top, 40)
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if let detail = store.detail {
                        Section("同步") {
                            Text(detail.sync)
                            if let label = detail.conflictLabel {
                                Text(label)
                            }
                        }
                        Section("共享给") {
                            if detail.shares.isEmpty {
                                Text("还没有共享。选「共享给…」挑设备。")
                            }
                            ForEach(detail.shares) { share in
                                Text("\(share.name) · \(share.sync)")
                            }
                        }
                    }
                    Button {
                        store.loadPeers(ledgerID)
                        showShare = true
                    } label: {
                        Label("共享给…", systemImage: "person.2")
                    }
                    Divider()
                    Button(role: .destructive) {
                        showDelete = true
                    } label: {
                        Label("删除这份备忘", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showShare) {
            LedgerShareSheet(ledgerID: ledgerID, store: store)
        }
        .sheet(item: $refPreview) { item in
            LedgerRefPreview(item: item)
        }
        .alert("打不开这个引用", isPresented: $showRefMissing) {
            Button("好", role: .cancel) {}
        } message: {
            Text(LedgerFileRef.missingHint)
        }
        .sheet(item: $memoRow) { row in
            LedgerMemoSheet(date: $memoDate, done: $memoDone) {
                memos.set(ledgerID, row.id, LedgerMemo(at: memoDate, done: memoDone))
                if memoDone {
                    LedgerReminders.cancel(ledger: ledgerID, row: row.id)
                } else {
                    LedgerReminders.schedule(ledger: ledgerID, row: row.id,
                                             text: row.text, at: memoDate)
                }
                memoRow = nil
            } onClear: {
                memos.set(ledgerID, row.id, nil)
                LedgerReminders.cancel(ledger: ledgerID, row: row.id)
                memoRow = nil
            } onCancel: {
                memoRow = nil
            }
        }
        .sheet(item: $editing) { row in
            EditCellSheet(text: $editText) { text in
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.isEmpty {
                    // 空格子就是删掉这一行
                    store.removeRow(ledgerID, row: row.id)
                } else {
                    store.setRow(ledgerID, row: row.id, text: clean)
                }
                editing = nil
                editingIsNew = false
            } onCancel: {
                if editingIsNew { store.removeRow(ledgerID, row: row.id) }
                editing = nil
                editingIsNew = false
            }
        }
        .alert("删除这份备忘？", isPresented: $showDelete) {
            Button("删除", role: .destructive) {
                store.delete(ledgerID)
                dismiss()
                onDeleted()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本机进回收站保留 7 天，对端直接删除，不能撤销。")
        }
        .onAppear {
            store.refreshDetail(ledgerID)
            store.tick()
            startTimer()
        }
        // 从回收站或别处回来时顺手刷一次，免得看到过期内容。
        .refreshable { store.refreshDetail(ledgerID) }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
    }

    // MARK: 表格

    private func table(_ detail: LedgerDetail) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("内容")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10)
                Text("提醒")
                    .frame(width: remindWidth, alignment: .leading)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.vertical, 7)
            .padding(.horizontal, 8)
            .background(Color(.secondarySystemGroupedBackground))

            ForEach(Array(detail.rows.enumerated()), id: \.element.id) { index, row in
                HStack(spacing: 0) {
                    rowHead(row, index: index, ledger: detail.id)
                    cell(row, ledger: detail.id)
                    memoCell(row, ledger: detail.id)
                }
                .background(row.color == nil ? Color(.secondarySystemGroupedBackground) : LedgerColor.swatch(row.color).opacity(0.16))
                Divider().padding(.leading, headWidth)
            }

            Button {
                store.addRow(ledgerID, text: "")
                if let last = store.detail?.rows.last {
                    editText = ""
                    editingIsNew = true
                    editing = last
                }
            } label: {
                Label("新加一行", systemImage: "plus")
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 14)
                    .padding(.horizontal, 12)
            }
            .background(Color(.secondarySystemGroupedBackground))

            Text("点单元格改内容，点左边粗色条换高亮。提醒只存在这台设备上，不参与同步。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.top, 10)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(.separator), lineWidth: 0.5)
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 24)
    }

    /// 行头：颜色条 + 序号，点开是颜色与「最近一次修改」。
    private func rowHead(_ row: LedgerRow, index: Int, ledger: String) -> some View {
        Menu {
            Section("高亮") {
                Button("无高亮") { store.setColor(ledger, row: row.id, color: nil) }
                ForEach(LedgerColor.all, id: \.id) { item in
                    Button(item.name) { store.setColor(ledger, row: row.id, color: item.id) }
                }
            }
            Section("最近一次修改") {
                if let last = row.lastEdit {
                    Text("\(last.by) · \(timeText(last.at))")
                } else {
                    Text("还没有修改记录")
                }
            }
            Button(role: .destructive) {
                store.removeRow(ledger, row: row.id)
            } label: {
                Label("删掉这一行", systemImage: "trash")
            }
        } label: {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(row.color == nil ? Color.clear : LedgerColor.swatch(row.color))
                    .frame(width: 9, height: 24)
                Text("\(index + 1)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .frame(width: headWidth, alignment: .leading)
            .padding(.leading, 8)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 内容格：整格可点，点了就改；粘了引用的那一段画成胶囊，点胶囊直接打开文件。
    private func cell(_ row: LedgerRow, ledger: String) -> some View {
        Group {
            if LedgerFileRef.hasReference(row.text) {
                // 文字一段，引用另起一行排成胶囊：混在一起的自动折行在手机上很容易
                // 把句子挤成「…」，分开排更好读。
                let chunks = LedgerFileRef.runs(row.text)
                let plain = chunks.compactMap { chunk -> String? in
                    if case .text(let text) = chunk { return text } else { return nil }
                }.joined()
                let refs = chunks.compactMap { chunk -> LedgerFileRef.Ref? in
                    if case .ref(let ref) = chunk { return ref } else { return nil }
                }
                VStack(alignment: .leading, spacing: 6) {
                    if !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(plain.trimmingCharacters(in: CharacterSet(charactersIn: " \n")))
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    LedgerRefFlow(spacing: 6, lineSpacing: 4) {
                        ForEach(refs) { ref in
                            Button {
                                openReference(ref)
                            } label: {
                                LedgerRefChip(ref: ref)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(row.text.isEmpty ? " " : row.text)
                    .font(.body)
                    .foregroundStyle(row.text.isEmpty ? .tertiary : .primary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
                    .padding(.leading, 10)
            }
        }
        .frame(minHeight: 40)
        .contentShape(Rectangle())
        .onTapGesture {
            editText = row.text
            editing = row
        }
        .contextMenu {
            Button("改这行") {
                editText = row.text
                editing = row
            }
            Button("删这行", role: .destructive) {
                store.removeRow(ledger, row: row.id)
            }
        }
    }

    /// 点引用：图片在本机就直接预览，其它类型切到「文件」页去找；文件不在这台设备就直说。
    private func openReference(_ ref: LedgerFileRef.Ref) {
        guard let url = LedgerFileRef.resolve(ref) else {
            showRefMissing = true
            return
        }
        if ref.isImage {
            refPreview = LedgerPreviewItem(url: url, name: ref.name)
        } else {
            LedgerFileOpenBus.shared.request(url.path)
        }
    }

    /// 提醒格：勾选框 + 时间，整格可点。内容只在本机，不进同步。
    private func memoCell(_ row: LedgerRow, ledger: String) -> some View {
        let memo = memos.memo(ledger, row.id)
        return Button {
            memoDate = memo?.at ?? Date().addingTimeInterval(3600)
            memoDone = memo?.done ?? false
            memoRow = row
        } label: {
            HStack(spacing: 4) {
                if let memo {
                    Image(systemName: memo.done ? "checkmark.square.fill" : "square")
                        .font(.system(size: 13))
                        .foregroundStyle(memo.done ? Color.green : Color.secondary)
                    Text(memoStamp(memo.at))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(memo.done ? Color.secondary.opacity(0.6) : Color.secondary)
                        .strikethrough(memo.done)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                } else {
                    Text("设提醒")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(.quaternaryLabel))
                }
                Spacer(minLength: 0)
            }
            .frame(width: remindWidth, alignment: .leading)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if memo != nil {
                Button("标记完成") { toggleMemoDone(memo, row: row, ledger: ledger) }
                Button("清除提醒", role: .destructive) {
                    memos.set(ledger, row.id, nil)
                    LedgerReminders.cancel(ledger: ledger, row: row.id)
                }
            }
        }
    }

    private func toggleMemoDone(_ memo: LedgerMemo?, row: LedgerRow, ledger: String) {
        guard let memo else { return }
        let done = !memo.done
        memos.set(ledger, row.id, LedgerMemo(at: memo.at, done: done))
        // 勾掉完成就别再响了；改回未完成就重新排队。
        if done {
            LedgerReminders.cancel(ledger: ledger, row: row.id)
        } else {
            LedgerReminders.schedule(ledger: ledger, row: row.id, text: row.text, at: memo.at)
        }
    }

    private func conflictSection(_ detail: LedgerDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(detail.conflictLabel ?? "有冲突要处理")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.red)
            Text("两台设备改了同一行。挑一条用，或者两条都留着。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            ForEach(detail.conflicts) { conflict in
                ConflictCard(conflict: conflict) { choice in
                    store.resolve(detail.id, conflict: conflict.id, choice: choice)
                }
                .padding(10)
                .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    /// 前台时每 8 秒对一次表：够快到「打开就同步」，又不会把电池当柴烧。
    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { _ in
            Task { @MainActor in
                let touched = store.tick()
                if touched.contains(ledgerID) {
                    store.refreshDetail(ledgerID)
                }
            }
        }
    }
}

/// 冲突：上下两行 + 修改人/时间 + 二选一（外加「都留着」）。
private struct ConflictCard: View {
    let conflict: LedgerConflict
    let onPick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            side(title: conflict.theirsBy, at: conflict.theirsAt, text: conflict.theirsText, tinted: false)
            Divider()
            side(title: conflict.mineBy, at: conflict.mineAt, text: conflict.mineText, tinted: true)
            HStack(spacing: 8) {
                Button("用上面") { onPick("theirs") }
                    .buttonStyle(.bordered)
                Button("用下面") { onPick("mine") }
                    .buttonStyle(.borderedProminent)
                Button("都留着") { onPick("both") }
                    .buttonStyle(.bordered)
            }
            .font(.footnote)
        }
    }

    private func side(title: String, at: Int64, text: String, tinted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) · \(timeText(at))")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.body)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    (tinted ? Color.accentColor.opacity(0.12) : Color.red.opacity(0.10)),
                    in: RoundedRectangle(cornerRadius: 6)
                )
        }
    }
}

// MARK: - 共享弹层

/// 只列「连接过的设备」，在不在线都列，灰点表示离线。
private struct LedgerShareSheet: View {
    let ledgerID: String
    @ObservedObject var store: LedgerStore
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                if store.peers.isEmpty {
                    Text("还没有连接过的设备。先去「网邻」加一台。")
                        .foregroundStyle(.secondary)
                }
                ForEach(store.peers) { peer in
                    Button {
                        if picked.contains(peer.id) {
                            picked.remove(peer.id)
                        } else {
                            picked.insert(peer.id)
                        }
                    } label: {
                        HStack {
                            Circle()
                                .fill(peer.online ? Color.green : Color.secondary.opacity(0.35))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(peer.name).foregroundStyle(.primary)
                                Text(peer.shared ? "已在共享" : (peer.online ? "在线" : "离线，下次上线自动同步"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if picked.contains(peer.id) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                            }
                        }
                    }
                }
            }
            .navigationTitle("共享这份备忘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("共享") {
                        let add = picked.filter { id in
                            store.peers.first(where: { $0.id == id })?.shared == false
                        }
                        store.share(ledgerID, add: Array(add), remove: [])
                        dismiss()
                    }
                    .disabled(picked.isEmpty)
                }
            }
            .onAppear {
                store.loadPeers(ledgerID)
                picked = Set(store.peers.filter { $0.shared }.map(\.id))
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// 改一个单元格：多行输入，回车不结束。
private func memoStamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "MM-dd HH:mm"
    return formatter.string(from: date)
}

/// 设提醒：选时间 + 勾「已完成」。
private struct LedgerMemoSheet: View {
    @Binding var date: Date
    @Binding var done: Bool
    let onSave: () -> Void
    let onClear: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("提醒时间") {
                    DatePicker("", selection: $date, displayedComponents: [.date, .hourAndMinute])
                        .datePickerStyle(.compact)
                        .labelsHidden()
                }
                Section {
                    Toggle("已完成", isOn: $done)
                } footer: {
                    Text("提醒只记在这台设备上，不会同步给共同所有人。")
                }
                if done {
                    Section {
                        Button("清除提醒", role: .destructive) { onClear() }
                    }
                }
            }
            .navigationTitle("这一行的提醒")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onCancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { onSave() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private struct EditCellSheet: View {
    @Binding var text: String
    let onSave: (String) -> Void
    let onCancel: () -> Void
    @State private var draft = ""

    var body: some View {
        NavigationStack {
            TextEditor(text: $draft)
                .padding(8)
                .navigationTitle("改这一格")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { onCancel() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") { onSave(draft) }
                    }
                }
                .onAppear { draft = text }
        }
        .presentationDetents([.medium])
    }
}
