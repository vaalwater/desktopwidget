// 共享备忘窗口（macOS）。
//
// 和 iOS 那套是同一份数据、同一套规则，只是换了个皮：左边一本一本备忘
// （底下是回收站），右边是一张真表格：行头 + 内容 + 最近修改。
// 点哪个单元格就改哪一格，所有状态都来自 Rust 返回的 JSON，这里不许自己算。

import AppKit
import CryptoKit

extension Notification.Name {
    /// 备忘收件箱里有了新东西（主循环每秒跑几次 tick，发现变化就发这条）。
    static let daLedgerDidChange = Notification.Name("da.ledger.didChange")
}

// MARK: - JSON 模型

private struct LedgerSummary: Decodable, Equatable {
    let id: String
    let title: String
    let rows: Int
    let conflicts: Int
    let shares: Int
    let sync: String
    let updatedAt: Int64
    /// 对端送来的改动还没看过：侧栏和菜单上点红点。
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

// MARK: - 本机提醒（不随备忘同步）

/// 「提醒」列只活在这一台机器上：`~/Library/Application Support/DesktopAssistant/ledger_memos.json`
/// 结构 `{备忘 id: {行 id: {at: 2001 起的秒数, done: bool}}}`，和 iOS 那份一模一样。
struct LedgerMemo: Codable {
    var at: Double
    var done: Bool
    /// 上次「响过」的时刻。同一条提醒只响一次；改时间会把它清空。
    /// 老文件里没有这个字段，解出来就是 nil，正好当「还没响过」。
    var fired: Double?

    var date: Date { Date(timeIntervalSinceReferenceDate: at) }
}

/// 到点该响的一条提醒。带上备忘/行 id，通知点开时能定位回去。
struct DueMemo {
    let ledger: String
    let row: String
    let at: Date
}

final class LedgerMemoStore {
    static let shared = LedgerMemoStore()

    private var data: [String: [String: LedgerMemo]] = [:]
    private let url: URL?

    private init() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("DesktopAssistant", isDirectory: true)
        if let base, !fm.fileExists(atPath: base.path) {
            try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        }
        url = base?.appendingPathComponent("ledger_memos.json")
        if let url, let raw = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: [String: LedgerMemo]].self, from: raw) {
            data = decoded
        }
    }

    func memo(ledger: String, row: String) -> LedgerMemo? {
        data[ledger]?[row]
    }

    func set(ledger: String, row: String, at date: Date, done: Bool) {
        var rows = data[ledger] ?? [:]
        let stamp = date.timeIntervalSinceReferenceDate
        // 时间没变就保留「响过」的记录：只勾一下完成不该让提醒再响一遍。
        let keepFired = rows[row].flatMap { $0.at == stamp ? $0.fired : nil }
        rows[row] = LedgerMemo(at: stamp, done: done, fired: keepFired)
        data[ledger] = rows
        save()
    }

    /// 到点还没响过、也没勾完成的那些。
    func dueMemos(now: Date = Date()) -> [DueMemo] {
        var out: [DueMemo] = []
        for (ledger, rows) in data {
            for (row, memo) in rows where !memo.done {
                guard memo.date <= now else { continue }
                if let firedAt = memo.fired,
                   firedAt >= memo.at { continue }   // 这个时间点已经响过
                out.append(DueMemo(ledger: ledger, row: row, at: memo.date))
            }
        }
        return out.sorted { $0.at < $1.at }
    }

    func markFired(ledger: String, row: String) {
        guard var rows = data[ledger], var memo = rows[row] else { return }
        memo.fired = Date().timeIntervalSinceReferenceDate
        rows[row] = memo
        data[ledger] = rows
        save()
    }

    /// 整本备忘被删：它的提醒也一并作废，不然到点还会弹「提醒」，
    /// 点开却找不到这本备忘了。
    func clearAll(ledger: String) {
        guard data[ledger] != nil else { return }
        data[ledger] = nil
        save()
    }

    /// 对端把某几行删了、或者本机删了行：把落到空处的提醒收拾掉，
    /// 不然到点会弹一条指向已经不存在的行的提醒。
    func prune(ledger: String, rows: Set<String>) {
        guard let book = data[ledger] else { return }
        let orphans = book.keys.filter { !rows.contains($0) }
        guard !orphans.isEmpty else { return }
        var kept = book
        orphans.forEach { kept.removeValue(forKey: $0) }
        if kept.isEmpty { data[ledger] = nil } else { data[ledger] = kept }
        save()
    }

    func clear(ledger: String, row: String) {
        guard var rows = data[ledger] else { return }
        rows.removeValue(forKey: row)
        if rows.isEmpty { data.removeValue(forKey: ledger) } else { data[ledger] = rows }
        save()
    }

    private func save() {
        guard let url, let raw = try? JSONEncoder().encode(data) else { return }
        try? raw.write(to: url, options: .atomic)
    }
}

private struct LedgerListPayload: Decodable {
    let ok: Bool
    let items: [LedgerSummary]
    let trash: [LedgerSummary]
}

private struct LastEdit: Decodable, Equatable {
    let by: String
    let at: Int64
    let field: String
}

private struct LedgerRow: Decodable, Equatable {
    let id: String
    let seq: UInt64
    let text: String
    let color: String?
    let updatedAt: Int64
    let updatedBy: String
    let lastEdit: LastEdit?

    enum CodingKeys: String, CodingKey {
        case id, seq, text, color
        case updatedAt = "updated_at"
        case updatedBy = "updated_by"
        case lastEdit = "last_edit"
    }
}

private struct LedgerConflict: Decodable, Equatable {
    let id: String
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
        case mineDeleted = "mine_deleted"
        case theirsDeleted = "theirs_deleted"
        case mineBy = "mine_by"
        case mineAt = "mine_at"
        case theirsBy = "theirs_by"
        case theirsAt = "theirs_at"
    }

    var theirsText: String { theirsDeleted ? "（对端删除了这一行）" : (theirs ?? "") }
    var mineText: String { mineDeleted ? "（本机删除了这一行）" : (mine ?? "") }
}

private struct LedgerShare: Decodable, Equatable {
    let id: String
    let name: String
    let online: Bool
    let sync: String

    enum CodingKeys: String, CodingKey {
        case id, name, online, sync
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        // 老构建的 JSON 里没有这个字段，缺了就当离线。
        online = (try? c.decode(Bool.self, forKey: .online)) ?? false
        sync = try c.decode(String.self, forKey: .sync)
    }
}

private struct LedgerDetail: Decodable, Equatable {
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

private struct LedgerPeer: Decodable, Equatable {
    let id: String
    let name: String
    let online: Bool
    let shared: Bool
}

private struct SyncAck: Decodable {
    let ok: Bool
    let peers: Int
}

private struct LedgerPeersPayload: Decodable {
    let ok: Bool
    let items: [LedgerPeer]
}

// MARK: - 颜色 / 小工具

private let ledgerColors: [(id: String, name: String, color: NSColor)] = [
    ("yellow", "黄", .systemYellow),
    ("green", "绿", .systemGreen),
    ("blue", "蓝", .systemBlue),
    ("red", "红", .systemRed),
    ("purple", "紫", .systemPurple),
]

private func ledgerColor(_ id: String?) -> NSColor {
    guard let id, let hit = ledgerColors.first(where: { $0.id == id }) else {
        return NSColor.separatorColor
    }
    return hit.color
}

/// 「已同步 · 26 分钟前」→「26 分钟前」；从没对过表就说「还没对过」。
private func syncPhrase(_ label: String) -> String {
    if label == "未同步" { return "还没对过表" }
    if let r = label.range(of: " · ") { return String(label[r.upperBound...]) }
    return label
}

private func stampText(_ ts: Int64) -> String {
    guard ts > 0 else { return "" }
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"
    return f.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
}

/// 从下往上排布局里用：把子视图一个个按顺序堆下去。
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 表格里的内容格：平时只是块文字，**点击由表格接管**（表格负责选中 + 进编辑）。
///
/// 早先让 `NSTextField` 自己抢焦点：点下去要先经过表格、再回到输入框，
/// 结果焦点经常没落到格子上，「点一下改内容」时灵时不灵。
/// 备忘里可以粘一条「文件引用」：内容只有链接时，点一下就能打开那个文件
/// ——图片直接预览，其它类型跳到文件页。
///
/// 链接里带的是**绝对路径**：文件只在收到它的那台设备上，换个设备就点不开，
/// 所以打开时先看本地有没有，没有就直说。
enum LedgerFileRef {
    static let prefix = "docklet-file://open"

    struct Ref {
        /// 内容 SHA-256（小写十六进制）。这是主键：同一份文件在哪台设备上都是这个 key，
        /// 内容相同就该相同，不用区分是哪一份。
        let key: String
        let name: String
        /// 内容字节数。只用来少算几次哈希：大小不一样内容必然不一样，老链接没有这个参数照常能用。
        let size: Int?

        var isImage: Bool {
            Self.imageExts.contains((name as NSString).pathExtension.lowercased())
        }
        private static let imageExts: Set<String> = [
            "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tiff", "tif", "bmp", "avif",
        ]
    }

    /// 一行文字是不是「就一条引用」。夹在别的话里不算，避免正文里出现链接就点不开编辑。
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

    static func make(path: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=?+#")
        let name = (path as NSString).lastPathComponent
        let n = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        guard let key = digest(path) else { return "" }
        RefIndex.remember(key: key, path: path)
        let size = fileSize(path).map { "&size=\($0)" } ?? ""
        return "\(prefix)?name=\(n)&key=\(key)\(size)"
    }

    /// 文件字节数；拿不到就返回 nil（此时只能老老实实算哈希）。
    static func fileSize(_ path: String) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return (attrs[.size] as? NSNumber)?.intValue
    }

    /// 这个引用在本机能不能打开，能的话打开哪一份。
    ///
    /// 顺序：索引里记着路径且文件还在就直接用；否则扫收件目录——先看同名（含「xx (1)」变体），
    /// 再整目录比内容。
    ///
    /// 比内容前先比大小：链接里带了 `size` 时，大小不一样的文件直接跳过，不用读盘算 SHA-256。
    /// 大小相同内容必然相同、大小不同内容必然不同，所以这一步不会漏判。
    /// 老链接没有 `size`，就退化成对候选文件逐个算哈希。
    static func resolve(_ ref: Ref) -> URL? {
        if let path = RefIndex.path(for: ref.key), FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        let target = baseName(ref.name)
        for dir in searchDirs() {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            let named = items.filter { baseName($0.lastPathComponent) == target }
            for item in named where matches(item, ref) {
                RefIndex.remember(key: ref.key, path: item.path)
                return item
            }
            for item in items where !named.contains(item) {
                guard matches(item, ref) else { continue }
                RefIndex.remember(key: ref.key, path: item.path)
                return item
            }
        }
        return nil
    }

    /// 先看大小（便宜），再算哈希（贵）；大小对不上就没必要读文件了。
    private static func matches(_ url: URL, _ ref: Ref) -> Bool {
        if let want = ref.size, fileSize(url.path) != want { return false }
        return digest(url.path) == ref.key
    }

    /// 分块算 SHA-256，别把整个文件读进内存。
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

    /// 「设计稿-v3 (1).pdf」和「设计稿-v3.pdf」算同一份。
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
        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            dirs.append(support.appendingPathComponent("DesktopAssistant/Received"))
        }
        if let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            dirs.append(downloads.appendingPathComponent("仔坞"))
        }
        return dirs
    }
}

/// hash → 本机路径的小索引：文件挪过位置、换过名字，靠内容还是认得出。
enum RefIndex {
    private static let lock = NSLock()
    private static var map: [String: String]?
    private static var saveWork: DispatchWorkItem?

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
        let changed = current[key] != path
        if changed { current[key] = path }
        map = current
        lock.unlock()
        guard changed else { return }
        scheduleSave(current)
    }

    /// 文件被物理删除后，把指向它的索引项清掉。
    static func forget(path: String) {
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        forget { URL(fileURLWithPath: $0).standardizedFileURL.path == target }
    }

    /// 清理所有指向不存在文件的索引项（消息过期清理等物理删文件之后调用）。
    static func pruneMissing() {
        forget { !FileManager.default.fileExists(atPath: $0) }
    }

    private static func forget(_ shouldRemove: (String) -> Bool) {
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
        scheduleSave(current)
    }

    private static func scheduleSave(_ current: [String: String]) {
        saveWork?.cancel()
        let work = DispatchWorkItem {
            guard let url = fileURL,
                  let data = try? JSONEncoder().encode(current) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }
        saveWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: work)
    }
}

/// 图片引用的预览窗：一个能缩放看的图，标题是文件名。
/// 一行内容可能混排：一句话后面跟着一条或几条引用。文字照排、引用画成胶囊按钮，
/// 点胶囊打开文件、点文字进编辑，所以这里自己排版，而不是只放一个 NSTextField。
enum LedgerRichText {
    static let font = NSFont.systemFont(ofSize: 13)
    private static let chipFont = NSFont.systemFont(ofSize: 11.5)
    private static let maxChipName: CGFloat = 170

    enum Segment {
        case text(String)
        case ref(LedgerFileRef.Ref)
    }

    struct Built {
        let attributed: NSAttributedString
        /// 附件所在字符位置（UTF-16）→ 引用。
        let refs: [Int: LedgerFileRef.Ref]
        let height: CGFloat
    }

    /// 把一行切成「文字」和「引用」。链接是单个百分号编码过的 token，不含空白，按空白断开即可。
    static func segments(_ text: String) -> [Segment] {
        var out: [Segment] = []
        var buffer = ""
        let chars = Array(text)
        let key = Array(LedgerFileRef.prefix)
        var i = 0
        while i < chars.count {
            if chars[i...].starts(with: key) {
                var j = i
                while j < chars.count, !chars[j].isWhitespace { j += 1 }
                if let ref = LedgerFileRef.parse(String(chars[i..<j])) {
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
        segments(text).contains { if case .ref = $0 { return true } else { return false } }
    }

    static func build(_ text: String, width: CGFloat) -> Built {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2
        para.lineBreakMode = .byWordWrapping
        let base: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: para,
        ]
        let result = NSMutableAttributedString()
        var refs: [Int: LedgerFileRef.Ref] = [:]
        for seg in segments(text) {
            switch seg {
            case .text(let s):
                result.append(NSAttributedString(string: s, attributes: base))
            case .ref(let ref):
                let image = chipImage(ref)
                let attachment = NSTextAttachment()
                attachment.image = image
                attachment.bounds = NSRect(x: 0, y: -4, width: image.size.width, height: image.size.height)
                let piece = NSMutableAttributedString(attachment: attachment)
                piece.addAttribute(
                    .paragraphStyle, value: para,
                    range: NSRange(location: 0, length: piece.length)
                )
                refs[result.length] = ref
                result.append(piece)
            }
        }

        let w = max(60, width)
        let storage = NSTextStorage(attributedString: result)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: w, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        // 30 是单行高度；最长放宽到 5 行，再长就裁掉，别让一行撑满整个窗口。
        let h = min(max(30, ceil(used.height) + 13), 96)
        return Built(attributed: result, refs: refs, height: h)
    }

    /// 胶囊按钮：圆角底 + 图标 + 文件名 + 「预览 / 文件」小字。
    private static func chipImage(_ ref: LedgerFileRef.Ref) -> NSImage {
        let nameWidth = min(
            maxChipName,
            ceil((ref.name as NSString).size(withAttributes: [.font: chipFont]).width) + 2
        )
        let hint = ref.isImage ? "预览" : "文件"
        let hintFont = NSFont.systemFont(ofSize: 9.5)
        let hintWidth = ceil((hint as NSString).size(withAttributes: [.font: hintFont]).width) + 2
        let w = 7 + 11 + 5 + max(24, nameWidth) + 6 + hintWidth + 7
        let h: CGFloat = 19

        return NSImage(size: NSSize(width: w, height: h), flipped: false) { rect in
            let body = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            body.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.26).setStroke()
            body.lineWidth = 1
            body.stroke()

            let iconRect = NSRect(x: 7, y: (h - 11) / 2, width: 11, height: 11)
            if let symbol = NSImage(
                systemSymbolName: ref.isImage ? "photo" : "paperclip",
                accessibilityDescription: nil
            )?.withSymbolConfiguration(.init(pointSize: 9.5, weight: .medium)) {
                symbol.isTemplate = true
                symbol.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
                NSGraphicsContext.saveGraphicsState()
                iconRect.clip()
                NSColor.controlAccentColor.setFill()
                iconRect.fill(using: .sourceAtop)
                NSGraphicsContext.restoreGraphicsState()
            }

            let namePara = NSMutableParagraphStyle()
            namePara.lineBreakMode = .byTruncatingMiddle
            (ref.name as NSString).draw(
                in: NSRect(x: 23, y: (h - 15) / 2, width: max(24, nameWidth), height: 15),
                withAttributes: [
                    .font: chipFont,
                    // 文件名用普通文字色：行被选中时底色整条变蓝，再叠一层强调色就看不清了。
                    .foregroundColor: NSColor.labelColor.withAlphaComponent(0.85),
                    .paragraphStyle: namePara,
                ]
            )
            let hintPara = NSMutableParagraphStyle()
            hintPara.alignment = .right
            (hint as NSString).draw(
                in: NSRect(x: w - hintWidth - 7, y: (h - 13) / 2, width: hintWidth, height: 13),
                withAttributes: [
                    .font: hintFont,
                    .foregroundColor: NSColor.tertiaryLabelColor,
                    .paragraphStyle: hintPara,
                ]
            )
            return true
        }
    }
}

/// 内容格：自己排版一行混排文字（文字 + 引用胶囊）。点胶囊打开文件，点文字进编辑。
final class LedgerRichCell: NSTableCellView {
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer(size: NSSize(width: 100, height: 0))
    private var refs: [Int: LedgerFileRef.Ref] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        textContainer.lineFragmentPadding = 0
        textContainer.lineBreakMode = .byWordWrapping
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 排版引擎按「从上往下」排，视图得跟着翻过来，否则多行会倒着叠。
    override var isFlipped: Bool { true }

    func configure(text: String, width: CGFloat) {
        let built = LedgerRichText.build(text, width: width)
        refs = built.refs
        textContainer.size = NSSize(width: max(60, width), height: .greatestFiniteMagnitude)
        storage.setAttributedString(built.attributed)
        layoutManager.ensureLayout(for: textContainer)
        needsDisplay = true
    }

    private var textOrigin: NSPoint {
        let used = layoutManager.usedRect(for: textContainer)
        return NSPoint(x: 2, y: max(2, (bounds.height - used.height) / 2))
    }

    /// 这一点落在哪个胶囊上。落在文字上返回 nil（交给表格去进编辑）。
    func ref(at point: NSPoint) -> LedgerFileRef.Ref? {
        guard !refs.isEmpty else { return nil }
        let p = NSPoint(x: point.x - textOrigin.x, y: point.y - textOrigin.y)
        guard p.x >= 0, p.y >= 0 else { return nil }
        let index = layoutManager.characterIndex(
            for: p, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil
        )
        return refs[index]
    }

    override func draw(_ dirtyRect: NSRect) {
        guard layoutManager.numberOfGlyphs > 0 else { return }
        let range = NSRange(location: 0, length: layoutManager.numberOfGlyphs)
        let origin = textOrigin
        layoutManager.drawBackground(forGlyphRange: range, at: origin)
        layoutManager.drawGlyphs(forGlyphRange: range, at: origin)
    }
}

final class FilePreviewWindow: NSWindowController, NSWindowDelegate {
    private static var live: [FilePreviewWindow] = []

    static func show(url: URL) {
        guard let image = NSImage(contentsOf: url) else {
            let alert = NSAlert()
            alert.messageText = "这张图打不开"
            alert.informativeText = url.lastPathComponent
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        let controller = FilePreviewWindow(image: image, url: url)
        live.append(controller)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    init(image: NSImage, url: URL) {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = screen.width * 0.8
        let maxH = screen.height * 0.8
        let ratio = min(1, min(maxW / max(1, image.size.width), maxH / max(1, image.size.height)))
        let w = max(240, image.size.width * ratio)
        let h = max(180, image.size.height * ratio)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = url.lastPathComponent
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.center()

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        let view = NSImageView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        view.image = image
        view.imageScaling = .scaleProportionallyUpOrDown
        view.autoresizingMask = [.width, .height]
        scroll.documentView = view
        window.contentView = scroll

        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func windowWillClose(_ notification: Notification) {
        Self.live.removeAll { $0 === self }
    }
}

extension Notification.Name {
    /// 备忘里点了非图片引用：请把「文件」页翻出来，并选上这个文件。
    static let daOpenFilesRequested = Notification.Name("da.openFilesRequested")
}

/// 行内容的编辑框。手机那边是整块能换行的输入区，Mac 上原来只有一个
/// 单行 `NSTextField`——一行字打长了就看不见，回车还直接收工，远不如手机。
/// 所以点开编辑时盖一个多行 `NSTextView`：回车换行、⌘↩ 或点到别处收工、Esc 放弃。
private final class LedgerTextEditor: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        // Esc：放弃这一轮的改动（多行输入里没有「回车即收工」，得留个退路）。
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        // ⌘↩：收工。单独回车留给换行。
        if event.keyCode == 36 && event.modifierFlags.contains(.command) {
            onCommit?()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

private final class CellLabel: NSTextField {
    /// 命中测试让位给表格：这样单击一定先到 `RowsTable`，不会卡在输入框里。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 行表格：单击「内容」列就进编辑，其余列照常选中行。
private final class RowsTable: NSTableView {
    /// 第三个参数是点击位置（窗口坐标）：内容格里可能有好几种东西，
    /// 点在引用胶囊上要打开文件、点在文字上才进编辑。
    var onClickCell: ((Int, Int, NSPoint) -> Void)?

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        let column = self.column(at: point)
        guard row >= 0, column >= 0 else {
            return super.mouseDown(with: event)
        }
        onClickCell?(row, column, event.locationInWindow)
    }
}

/// 行头：颜色块 + 序号，点一下开菜单（改色 / 看最近修改 / 删这行）。
private final class RowHeadView: NSView {
    var onClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

/// 侧栏底部的「回收站」：一行小图标 + 名字 + 条数，整行可点，选中时铺一层圆角底。
private final class TrashFooter: NSView {
    var onClick: (() -> Void)?
    var selected = false { didSet { needsDisplay = true } }
    var badge = 0 { didSet { count.stringValue = badge > 0 ? "\(badge)" : "" } }

    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "回收站")
    private let count = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        icon.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        icon.frame = NSRect(x: 8, y: 6, width: 16, height: 16)
        addSubview(icon)

        title.font = NSFont.systemFont(ofSize: 12)
        title.textColor = .secondaryLabelColor
        title.frame = NSRect(x: 30, y: 6, width: 110, height: 16)
        addSubview(title)

        count.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        count.textColor = .tertiaryLabelColor
        count.alignment = .right
        count.frame = NSRect(x: frame.width - 34, y: 6, width: 26, height: 16)
        count.autoresizingMask = [.minXMargin]
        addSubview(count)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        if selected {
            NSColor.selectedContentBackgroundColor.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
}

/// 侧栏里的一本备忘：标题 + 未读红点 + 「几行 · 同步状态」。
///
/// 自己画而不是 NSTableView 的 cell：几十行的列表用系统蓝底选中在这条窄栏里
/// 显得又重又土，换成圆角淡色更像 macOS 原生侧栏。
private final class LedgerListRow: NSView {
    var onClick: (() -> Void)?
    private(set) var ledgerID = ""
    var selected = false { didSet { needsDisplay = true } }

    private let title = NSTextField(labelWithString: "")
    private let sub = NSTextField(labelWithString: "")
    private let dot = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        title.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        title.frame = NSRect(x: 10, y: 24, width: frame.width - 34, height: 17)
        title.autoresizingMask = [.width]
        addSubview(title)

        sub.font = NSFont.systemFont(ofSize: 10.5)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        sub.frame = NSRect(x: 10, y: 7, width: frame.width - 20, height: 14)
        sub.autoresizingMask = [.width]
        addSubview(sub)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        dot.frame = NSRect(x: frame.width - 18, y: 29, width: 7, height: 7)
        dot.autoresizingMask = [.minXMargin]
        addSubview(dot)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ item: LedgerSummary) {
        ledgerID = item.id
        title.stringValue = item.title
        var text = "\(item.rows) 行 · \(item.sync)"
        if item.conflicts > 0 { text += " · \(item.conflicts) 处冲突" }
        sub.stringValue = text
        sub.textColor = item.conflicts > 0 ? .systemRed : .secondaryLabelColor
        dot.isHidden = item.unread <= 0
    }

    override func draw(_ dirtyRect: NSRect) {
        if selected {
            NSColor.selectedContentBackgroundColor.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
}

// MARK: - 窗口

/// 备忘面板。系统会把 Esc 当成「取消操作」并顺手关掉浮动面板，用户按 Esc
/// 想撤掉单元格编辑时整扇窗就没了。这里把 Esc 吞掉：正在编辑时交给输入框自己
/// 处理（它本来就会回滚），没在编辑就什么都不做。
final class LedgerPanel: NSPanel {
    override func cancelOperation(_ sender: Any?) {
        // 编辑态：把焦点还给表格，输入框自己回滚；（不再往下传，免得窗被关掉）
        if let editor = firstResponder as? NSTextView, editor.isFieldEditor {
            editor.window?.makeFirstResponder(nil)
            return
        }
        makeFirstResponder(nil)
    }
}

extension Notification.Name {
    /// 聊天里点了「备忘邀请」：object 是要打开的备忘 id。
    static let daOpenLedgerRequested = Notification.Name("da.openLedgerRequested")
}

/// 共享邀请消息的识别：第一行给人看，最后一行是 `docklet-ledger://open?id=…`。
/// 发消息的是核心（`ledger_share` 里顺手发一条文本），壳子只负责认出来。
enum LedgerInviteLink {
    static func ledgerID(in text: String) -> String? {
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("docklet-ledger://") })
        else { return nil }
        let id = URLComponents(string: String(line))?
            .queryItems?.first(where: { $0.name == "id" })?.value
        guard let id, !id.isEmpty else { return nil }
        return id
    }
}

final class LedgerWindowController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    private let shellProvider: () -> OpaquePointer?
    private var panel: NSPanel?
    private var timer: Timer?

    private var items: [LedgerSummary] = []
    private var trash: [LedgerSummary] = []
    private var detail: LedgerDetail?
    private var peers: [LedgerPeer] = []
    /// 正在编辑哪个单元格：刷新时别把用户手里的输入冲掉。
    private var editingRowID: String?
    /// 正在用的多行编辑层（点开某一格时才存在）。
    private var rowEditor: NSScrollView?
    private var rowEditorTextView: LedgerTextEditor?
    private var rowEditorRowID: String?
    private var rowEditorIndex: Int?
    /// 外面点进来要看的那一本（聊天里的邀请、提醒通知）：下次刷新直接选中它。
    private var wantedID: String?
    /// 引用格靠它记下「这一格指向哪个文件」。
    private let row_IdentifierPrefix = "ref:"
    private var ledgerObserver: NSObjectProtocol?

    private final class ChromeView: NSView {
        var onLayout: (() -> Void)?
        override func layout() {
            super.layout()
            onLayout?()
        }
    }

    private let content = ChromeView()
    private let sidebar = NSVisualEffectView()
    private let listStack = FlippedView()
    private let listEmpty = NSTextField(labelWithString: "还没有备忘")
    private let listScroll = NSScrollView()
    private let trashFooter = TrashFooter()
    private let titleLabel = NSTextField(labelWithString: "备忘")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let addRowButton = NSButton(title: "＋ 行", target: nil, action: nil)
    private let shareButton = NSButton(title: "共享…", target: nil, action: nil)
    private let syncButton = NSButton(title: "同步", target: self, action: nil)
    private let deleteButton = NSButton(title: "", target: nil, action: nil)
    private let conflictsBox = FlippedView()
    private let rowsTable = RowsTable()
    private let rowsScroll = NSScrollView()
    private let trashTable = NSTableView()
    private let trashScroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")

    /// 侧栏选中「回收站」时看的是回收站，不是备忘。
    private var showingTrash = false

    static let sidebarWidth: CGFloat = 224

    private enum Column {
        static let head = NSUserInterfaceItemIdentifier("head")
        static let text = NSUserInterfaceItemIdentifier("text")
        static let remind = NSUserInterfaceItemIdentifier("remind")
    }

    init(shellProvider: @escaping () -> OpaquePointer?) {
        self.shellProvider = shellProvider
        super.init()
    }

    var isShowing: Bool { panel?.isVisible ?? false }

    /// 从别处落到某一本备忘；传 nil 就是普通打开。
    func show(ledger: String? = nil) {
        if let ledger { wantedID = ledger }
        if panel == nil { build() }
        refreshList()
        if let vf = (panel?.screen ?? NSScreen.main)?.visibleFrame, let panel {
            var f = panel.frame
            f.origin.x = vf.midX - f.width / 2
            f.origin.y = vf.midY - f.height / 2
            panel.setFrame(f, display: false)
        }
        panel?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startTimer()
    }

    // MARK: 布局

    private func build() {
        let panel = LedgerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "仔坞Docklet · 备忘"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 720, height: 420)
        panel.contentView = content
        content.onLayout = { [weak self] in self?.layoutChrome() }
        self.panel = panel
        // 主循环那边一收到备忘帧就会发这条通知，这里跟着重画，不用等自己的 8 秒表。
        ledgerObserver = NotificationCenter.default.addObserver(
            forName: .daLedgerDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isShowing else { return }
            self.refreshList()
            if let id = self.currentID { self.refreshDetail(id) }
        }

        // ---- 左：备忘列表 + 回收站
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.frame = NSRect(x: 0, y: 0, width: Self.sidebarWidth, height: 640)
        sidebar.autoresizingMask = [.height]
        content.addSubview(sidebar)

        let sidebarTitle = NSTextField(labelWithString: "备忘")
        sidebarTitle.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        sidebarTitle.textColor = .secondaryLabelColor
        sidebarTitle.frame = NSRect(x: 16, y: 606, width: 120, height: 16)
        sidebarTitle.autoresizingMask = [.minYMargin]
        sidebar.addSubview(sidebarTitle)

        // 新建：标题右侧一个小圆角「＋」，比一整条按钮更不像网页后台。
        let newButton = NSButton()
        newButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "新建备忘")
        newButton.bezelStyle = .recessed
        newButton.isBordered = false
        newButton.contentTintColor = .secondaryLabelColor
        newButton.target = self
        newButton.action = #selector(newLedger)
        newButton.toolTip = "新建备忘"
        newButton.frame = NSRect(x: Self.sidebarWidth - 16 - 22, y: 601, width: 22, height: 22)
        newButton.autoresizingMask = [.minXMargin, .minYMargin]
        sidebar.addSubview(newButton)

        // 条目不多（一个人也就几本），自己排更省事：整条蓝底选中是 NSTableView 的
        // 默认样子，放在这种窄侧栏里非常难看。
        listStack.frame = NSRect(x: 0, y: 0, width: Self.sidebarWidth - 8, height: 10)
        listScroll.frame = NSRect(x: 4, y: 44, width: Self.sidebarWidth - 8, height: 640 - 44 - 44)
        listScroll.documentView = listStack
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        if #available(macOS 10.7, *) { listScroll.scrollerStyle = .overlay }
        listScroll.drawsBackground = false
        listScroll.backgroundColor = .clear
        listScroll.wantsLayer = true
        listScroll.layer?.backgroundColor = NSColor.clear.cgColor
        // 真正铺白底的是中间那层 NSClipView，不是 scrollView 本身。
        listScroll.contentView.drawsBackground = false
        listScroll.contentView.backgroundColor = .clear
        listScroll.autoresizingMask = [.height]
        sidebar.addSubview(listScroll)

        listEmpty.font = NSFont.systemFont(ofSize: 11)
        listEmpty.textColor = .tertiaryLabelColor
        listEmpty.alignment = .center
        listEmpty.frame = NSRect(x: 8, y: 200, width: Self.sidebarWidth - 24, height: 16)
        listEmpty.autoresizingMask = [.minYMargin]
        sidebar.addSubview(listEmpty)

        let divider = NSView(frame: NSRect(x: 12, y: 44, width: Self.sidebarWidth - 24, height: 1))
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        divider.autoresizingMask = [.maxYMargin]
        sidebar.addSubview(divider)

        // 底部回收站：一行小图标 + 名字 + 数量，整行可点。
        trashFooter.frame = NSRect(x: 8, y: 10, width: Self.sidebarWidth - 16, height: 28)
        trashFooter.autoresizingMask = [.maxYMargin, .width]
        trashFooter.onClick = { [weak self] in self?.showTrash() }
        sidebar.addSubview(trashFooter)

        // ---- 右上角操作
        addRowButton.target = self
        addRowButton.action = #selector(addRow)
        addRowButton.bezelStyle = .rounded
        shareButton.target = self
        shareButton.action = #selector(shareTapped)
        shareButton.bezelStyle = .rounded
        syncButton.target = self
        syncButton.action = #selector(syncNowTapped)
        syncButton.bezelStyle = .rounded
        syncButton.toolTip = "共同所有人在线时，点一下立刻对一次表"
        deleteButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "删除备忘")
        deleteButton.bezelStyle = .rounded
        deleteButton.target = self
        deleteButton.action = #selector(deleteLedger)
        for b in [addRowButton, shareButton, syncButton, deleteButton] {
            content.addSubview(b)
        }

        titleLabel.font = NSFont.systemFont(ofSize: 17, weight: .semibold)
        content.addSubview(titleLabel)

        subtitleLabel.font = NSFont.systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        content.addSubview(subtitleLabel)

        // ---- 冲突区（有冲突才出现）
        conflictsBox.frame = .zero
        content.addSubview(conflictsBox)

        // ---- 行表格
        buildRowsTable()
        content.addSubview(rowsScroll)

        // ---- 回收站表格
        buildTrashTable()
        content.addSubview(trashScroll)
        trashScroll.isHidden = true

        emptyLabel.font = NSFont.systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        content.addSubview(emptyLabel)

        layoutChrome()
    }

    private func buildRowsTable() {
        let head = NSTableColumn(identifier: Column.head)
        head.title = "行"
        head.width = 54
        head.minWidth = 54
        head.maxWidth = 54
        rowsTable.addTableColumn(head)

        let text = NSTableColumn(identifier: Column.text)
        text.title = "内容"
        text.width = 420
        text.minWidth = 180
        text.resizingMask = .autoresizingMask
        rowsTable.addTableColumn(text)

        // 第三列：本机提醒。跟「最近修改」这种元信息比，这一列能动手，
        // 所以占同样的位置，但内容和同步无关。
        let remind = NSTableColumn(identifier: Column.remind)
        remind.title = "提醒"
        remind.width = 150
        remind.minWidth = 130
        remind.maxWidth = 190
        rowsTable.addTableColumn(remind)

        rowsTable.rowHeight = 30
        rowsTable.usesAlternatingRowBackgroundColors = false
        rowsTable.backgroundColor = .textBackgroundColor
        rowsTable.gridStyleMask = [.solidHorizontalGridLineMask]
        rowsTable.allowsMultipleSelection = false
        rowsTable.allowsColumnReordering = false
        rowsTable.style = .plain
        rowsTable.dataSource = self
        rowsTable.delegate = self
        rowsTable.target = self
        rowsTable.doubleAction = nil

        rowsTable.onClickCell = { [weak self] row, column, windowPoint in
            guard let self else { return }
            self.rowsTable.selectRowIndexes([row], byExtendingSelection: false)
            // 行头：开行菜单（改色 / 最近修改 / 删掉这一行）。表格抢了 mouseDown，
            // 行头视图自己收不到点击，只能由这里代转。
            if column == 0 { self.openRowMenu(index: row) }
            // 「内容」列：点在引用胶囊上就打开那个文件，点在别处（文字、空白）进编辑。
            // 「提醒」列点开时间选择。
            if column == 1 {
                if let ref = self.referenceHit(row: row, windowPoint: windowPoint) {
                    self.openReference(ref)
                } else {
                    self.beginEditing(index: row)
                }
            }
            if column == 2 { self.beginMemoEdit(index: row) }
        }

        rowsScroll.documentView = rowsTable
        rowsScroll.hasVerticalScroller = true
        rowsScroll.autohidesScrollers = true
        rowsScroll.borderType = .noBorder
    }

    private func buildTrashTable() {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("trash"))
        col.width = 560
        col.resizingMask = .autoresizingMask
        trashTable.addTableColumn(col)
        trashTable.headerView = nil
        trashTable.rowHeight = 56
        trashTable.backgroundColor = .clear
        trashTable.style = .plain
        trashTable.dataSource = self
        trashTable.delegate = self
        trashScroll.documentView = trashTable
        trashScroll.hasVerticalScroller = true
        trashScroll.autohidesScrollers = true
        trashScroll.drawsBackground = false
        trashScroll.backgroundColor = .clear
        trashScroll.contentView.drawsBackground = false
        trashScroll.contentView.backgroundColor = .clear
    }

    /// 顶栏和区域位置：窗口缩放时不用 Auto Layout，直接把框算出来。
    private func layoutChrome() {
        let w = content.bounds.width
        let h = content.bounds.height
        let left = Self.sidebarWidth
        let pad: CGFloat = 16
        let detailW = w - left

        let buttons: [(NSButton, CGFloat)] = [
            (deleteButton, 30), (syncButton, 66), (shareButton, 76), (addRowButton, 66),
        ]
        var x = w - pad
        for (button, width) in buttons {
            x -= width
            button.frame = NSRect(x: x, y: h - 40, width: width, height: 26)
            button.autoresizingMask = [.minXMargin, .minYMargin]
            x -= 8
        }

        titleLabel.frame = NSRect(x: left + pad, y: h - 36, width: max(detailW - 300, 200), height: 22)
        titleLabel.autoresizingMask = [.width, .minYMargin]
        subtitleLabel.frame = NSRect(x: left + pad, y: h - 56, width: max(detailW - 300, 200), height: 16)
        subtitleLabel.autoresizingMask = [.width, .minYMargin]

        let conflictH = conflictsBox.isHidden ? 0 : conflictsBox.frame.height
        conflictsBox.frame = NSRect(
            x: left + pad,
            y: h - 64 - conflictH,
            width: detailW - pad * 2,
            height: conflictH
        )
        conflictsBox.autoresizingMask = [.width, .minYMargin]

        let tableTop = h - 66 - conflictH
        rowsScroll.frame = NSRect(x: left, y: 0, width: detailW, height: max(tableTop, 0))
        rowsScroll.autoresizingMask = [.width, .height]
        trashScroll.frame = NSRect(x: left + pad, y: pad, width: detailW - pad * 2, height: max(tableTop - pad, 0))
        trashScroll.autoresizingMask = [.width, .height]
        emptyLabel.frame = NSRect(x: left, y: h / 2 - 22, width: detailW, height: 44)
        emptyLabel.autoresizingMask = [.width, .minYMargin, .maxYMargin]
    }

    // MARK: 拉数据

    private func call<T: Decodable>(_ type: T.Type, _ body: (UnsafeMutableRawPointer, UnsafeMutablePointer<CChar>, Int) -> Int32) -> T? {
        guard let shell = shellProvider() else { return nil }
        let handle = UnsafeMutableRawPointer(shell)
        // FFI 缓冲不够时会回「需要多少字节」：扩容重来，绝不拿半截 JSON 去解。
        var cap = 128 * 1024
        while cap <= 32 * 1024 * 1024 {
            var buffer = [CChar](repeating: 0, count: cap)
            let rc = buffer.withUnsafeMutableBufferPointer { body(handle, $0.baseAddress!, $0.count) }
            if rc == 0 {
                guard let data = String(cString: buffer).data(using: .utf8) else { return nil }
                return try? JSONDecoder().decode(type, from: data)
            }
            if rc < 0 { return nil }
            cap = max(Int(rc), cap * 2)
        }
        return nil
    }

    private var currentID: String? {
        guard !showingTrash else { return nil }
        return detail?.id
    }

    func refreshList() {
        guard let payload = call(LedgerListPayload.self, { da_shell_ledger_list($0, $1, $2) }) else { return }
        items = payload.items
        trash = payload.trash
        trashFooter.badge = trash.count
        trashFooter.selected = showingTrash
        renderSidebar()
        // 「从聊天/通知点进来要看某一本」优先于当前停在哪一页：人在回收站里
        // 点邀请，也得把回收站收起来、切到那一本，而不是什么都不动。
        if let want = wantedID, items.contains(where: { $0.id == want }) {
            wantedID = nil
            if showingTrash {
                showingTrash = false
                trashScroll.isHidden = true
                trashFooter.selected = false
                renderSidebar()
            }
            detail = nil
            selectListRow(want)
            refreshDetail(want, force: true)
            layoutChrome()
            renderChrome()
            return
        }
        if showingTrash {
            trashTable.reloadData()
            layoutChrome()
            renderChrome()
            return
        }
        let keep = detail?.id
        let force = editingRowID == nil
        if let id = keep, items.contains(where: { $0.id == id }) {
            refreshDetail(id, force: force)
        } else if let first = items.first {
            detail = nil
            selectListRow(first.id)
            refreshDetail(first.id, force: force)
        } else {
            detail = nil
            renderDetail()
            renderChrome()
        }
    }

    private func selectListRow(_ id: String) {
        for case let row as LedgerListRow in listStack.subviews {
            row.selected = (row.ledgerID == id)
        }
    }

    /// 侧栏那几条：标题、红点、一行灰字，选中的铺一层圆角淡色。
    private func renderSidebar() {
        listStack.subviews.forEach { $0.removeFromSuperview() }
        listEmpty.isHidden = !items.isEmpty
        let width = Self.sidebarWidth - 8
        var y: CGFloat = 4
        for item in items {
            let row = LedgerListRow(frame: NSRect(x: 4, y: y, width: width - 8, height: 46))
            row.configure(item)
            row.selected = (detail?.id == item.id && !showingTrash)
            row.onClick = { [weak self] in
                guard let self else { return }
                self.showingTrash = false
                self.trashFooter.selected = false
                self.trashScroll.isHidden = true
                self.rowsScroll.isHidden = false
                self.editingRowID = nil
                self.selectListRow(item.id)
                self.refreshDetail(item.id, force: true)
            }
            listStack.addSubview(row)
            y += 48
        }
        listStack.frame.size.height = max(y + 4, 10)
    }

    func refreshDetail(_ id: String, force: Bool = false) {
        guard let payload = call(LedgerDetail.self, { da_shell_ledger_detail($0, id, $1, $2) }), payload.ok else {
            detail = nil
            renderDetail()
            return
        }
        // 用户正在格子里打字：别拿磁盘上的旧文字盖掉他手里的输入。
        if !force, editingRowID != nil { return }
        guard force || detail != payload else { return }
        let switched = detail?.id != payload.id
        // 换本之前先把上一本正在写的那一格提交掉——提交要用旧 detail，
        // 所以必须在 `detail = payload` 之前做。
        if switched {
            endRowEditor(commit: true)
            editingRowID = nil
        }
        detail = payload
        LedgerMemoStore.shared.prune(ledger: payload.id, rows: Set(payload.rows.map(\.id)))
        renderDetail()
    }

    // MARK: 渲染

    private func renderDetail() {
        guard !showingTrash else { return }
        rowsScroll.isHidden = false
        emptyLabel.isHidden = true
        renderConflicts()
        rowsTable.reloadData()
        if let detail {
            // 行数变了就滚到新加的那一行，省得用户自己找。
            rowsTable.scrollRowToVisible(max(detail.rows.count - 1, 0))
        }
        layoutChrome()
        renderChrome()
    }

    private func renderChrome() {
        addRowButton.isHidden = showingTrash
        shareButton.isHidden = showingTrash
        syncButton.isHidden = showingTrash
        deleteButton.isHidden = showingTrash

        if showingTrash {
            titleLabel.stringValue = "回收站"
            subtitleLabel.stringValue = "本机删掉的留 7 天；对端当时就删了。捞回来只在本机，要共享得重新邀请。"
            emptyLabel.stringValue = trash.isEmpty
                ? "回收站是空的\n在这里的备忘留 7 天，7 天后自己消失"
                : ""
            emptyLabel.isHidden = !trash.isEmpty
            return
        }
        guard let detail else {
            titleLabel.stringValue = "备忘"
            subtitleLabel.stringValue = items.isEmpty
                ? "还没有备忘。点左边「＋ 新建备忘」起一本。"
                : "选一本备忘"
            emptyLabel.stringValue = items.isEmpty
                ? "备忘是一张只有行的清单：早饭 15、打车 30……\n两台设备各碰面时自动对表。"
                : ""
            emptyLabel.isHidden = !items.isEmpty
            return
        }
        titleLabel.stringValue = detail.title
        // 一行说清「跟谁共享、他在不在旁边、上次什么时候对上的」。
        // 在线/离线不再写字，用一个小色块：绿=在线，灰=离线。
        var bits: [String] = []
        if detail.shares.isEmpty {
            bits.append("只有本机")
        }
        // Rust 给的标签形如「已同步 · 26 分钟前」，这里只留时间部分。
        bits.append("最近同步 " + syncPhrase(detail.sync))
        bits.append("\(detail.rows.count) 行")
        if let label = detail.conflictLabel { bits.append(label) }
        let base = bits.joined(separator: " · ")

        let line = NSMutableAttributedString()
        let plainAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: detail.conflicts.isEmpty ? NSColor.secondaryLabelColor : NSColor.systemRed,
        ]
        if !detail.shares.isEmpty {
            for (index, share) in detail.shares.enumerated() {
                if index > 0 {
                    line.append(NSAttributedString(string: "、", attributes: plainAttrs))
                }
                line.append(NSAttributedString(string: "■ ", attributes: [
                    .font: NSFont.systemFont(ofSize: 9),
                    .foregroundColor: share.online ? NSColor.systemGreen : NSColor.tertiaryLabelColor,
                    .baselineOffset: 1.5,
                ]))
                line.append(NSAttributedString(string: share.name, attributes: plainAttrs))
            }
            line.append(NSAttributedString(string: " · ", attributes: plainAttrs))
        }
        line.append(NSAttributedString(string: base, attributes: plainAttrs))
        subtitleLabel.attributedStringValue = line

        // 有人在旁边才让点；没共享、全离线就灰掉。
        let anyOnline = detail.shares.contains(where: \.online)
        syncButton.isEnabled = anyOnline && !showingTrash
        syncButton.toolTip = anyOnline
            ? "共同所有人已经在线：点一下立刻对一次表"
            : "共同所有人都不在线，等它们上线会自动对表"

        if detail.rows.isEmpty {
            emptyLabel.stringValue = "这本还是空的。右上角「＋ 行」加第一行。"
            emptyLabel.isHidden = false
        } else {
            emptyLabel.isHidden = true
        }
    }

    /// 冲突：上=对端，下=本机，附修改人与时间，二选一（外加「都留」）。
    private func renderConflicts() {
        conflictsBox.subviews.forEach { $0.removeFromSuperview() }
        guard let detail, !detail.conflicts.isEmpty else {
            conflictsBox.isHidden = true
            conflictsBox.frame.size.height = 0
            return
        }
        let rowH: CGFloat = 78
        let width = max(content.bounds.width - Self.sidebarWidth - 32, 400)
        for (index, conflict) in detail.conflicts.enumerated() {
            let box = NSView(frame: NSRect(x: 0, y: CGFloat(index) * (rowH + 6), width: width, height: rowH))
            box.wantsLayer = true
            box.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.06).cgColor
            box.layer?.cornerRadius = 6

            let theirs = NSTextField(labelWithString: "\(conflict.theirsBy) · \(stampText(conflict.theirsAt))   \(conflict.theirsText)")
            theirs.font = NSFont.systemFont(ofSize: 11)
            theirs.lineBreakMode = .byTruncatingTail
            theirs.frame = NSRect(x: 10, y: rowH - 28, width: width - 220, height: 18)
            box.addSubview(theirs)

            let mine = NSTextField(labelWithString: "\(conflict.mineBy) · \(stampText(conflict.mineAt))   \(conflict.mineText)")
            mine.font = NSFont.systemFont(ofSize: 11)
            mine.lineBreakMode = .byTruncatingTail
            mine.textColor = .labelColor
            mine.frame = NSRect(x: 10, y: rowH - 50, width: width - 220, height: 18)
            box.addSubview(mine)

            let useTheirs = NSButton(title: "用上面", target: self, action: #selector(resolve(_:)))
            useTheirs.bezelStyle = .rounded
            useTheirs.frame = NSRect(x: width - 200, y: rowH - 34, width: 64, height: 22)
            useTheirs.identifier = NSUserInterfaceItemIdentifier("\(conflict.id)|theirs")
            box.addSubview(useTheirs)

            let useMine = NSButton(title: "用下面", target: self, action: #selector(resolve(_:)))
            useMine.bezelStyle = .rounded
            useMine.frame = NSRect(x: width - 132, y: rowH - 34, width: 64, height: 22)
            useMine.identifier = NSUserInterfaceItemIdentifier("\(conflict.id)|mine")
            box.addSubview(useMine)

            let both = NSButton(title: "都留", target: self, action: #selector(resolve(_:)))
            both.bezelStyle = .rounded
            both.frame = NSRect(x: width - 64, y: rowH - 34, width: 54, height: 22)
            both.identifier = NSUserInterfaceItemIdentifier("\(conflict.id)|both")
            box.addSubview(both)

            conflictsBox.addSubview(box)
        }
        conflictsBox.isHidden = false
        conflictsBox.frame.size.height = CGFloat(detail.conflicts.count) * (rowH + 6)
    }

    // MARK: 动作

    @objc private func newLedger() {
        let alert = NSAlert()
        alert.messageText = "新建备忘"
        alert.informativeText = "一张只有行的清单。两台设备各装一份，碰面时自动对表。"
        alert.addButton(withTitle: "新建")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "名字，比如「这个月花销」"
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let title = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        showingTrash = false
        trashScroll.isHidden = true
        _ = call(LedgerListPayload.self, { da_shell_ledger_create($0, title, $1, $2) })
        detail = nil
        refreshList()
    }

    /// 「＋ 行」：末尾追加一个空格子，光标直接落在里面——不用先弹框问写什么。
    @objc private func addRow() {
        guard let id = currentID else { return }
        guard let payload = call(LedgerDetail.self, { da_shell_ledger_add_row($0, id, "", $1, $2) }),
              payload.ok else { return }
        editingRowID = nil
        detail = payload
        renderDetail()
        if let count = detail?.rows.count, count > 0 {
            rowsTable.scrollRowToVisible(count - 1)
            beginEditing(index: count - 1)
        }
        refreshList()
    }

    /// 把行头的菜单弹出来：行头视图被表格挡着，点击由表格代转到这里。
    private func openRowMenu(index: Int) {
        guard let fresh = detail, index >= 0, index < fresh.rows.count else { return }
        guard let view = rowsTable.view(atColumn: 0, row: index, makeIfNecessary: true) else { return }
        showRowMenu(fresh.rows[index], from: view)
    }

    /// 让某一行的内容格立刻进入编辑状态。
    private func beginEditing(index: Int) {
        guard let detail, index >= 0, index < detail.rows.count else { return }
        let row = detail.rows[index]
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // 这一下是异步的，排队期间表格可能已经重画过（比如空行被回收、
            // 或者刚提交完行数变少），此时这个 index 已经不合法——直接问
            // `view(atColumn:row:)` 会抛 NSException 把 App 打崩。
            guard index >= 0, index < self.rowsTable.numberOfRows,
                  let fresh = self.detail, index < fresh.rows.count,
                  fresh.rows[index].id == row.id
            else { return }
            self.startRowEditor(row: fresh.rows[index], index: index)
        }
    }

    /// 在内容格上盖一块多行输入区：回车换行，⌘↩ 或点别处收工，Esc 放弃。
    private func startRowEditor(row: LedgerRow, index: Int) {
        endRowEditor(commit: true)
        editingRowID = row.id
        rowEditorRowID = row.id
        rowEditorIndex = index
        // 先把这一行拔高，再取 cell，否则拿到的是 30pt 的旧壳。
        rowsTable.noteHeightOfRows(withIndexesChanged: [index])
        rowsTable.layoutSubtreeIfNeeded()
        guard let cell = rowsTable.view(atColumn: 1, row: index, makeIfNecessary: true) as? NSTableCellView else {
            editingRowID = nil
            rowEditorRowID = nil
            return
        }

        let scroll = NSScrollView(frame: cell.bounds.insetBy(dx: 2, dy: 3))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 5
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.cgColor

        let editor = LedgerTextEditor(frame: scroll.bounds)
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 4, height: 5)
        editor.font = NSFont.systemFont(ofSize: 12)
        editor.isRichText = false
        editor.drawsBackground = false
        editor.string = row.text
        editor.delegate = self
        editor.onCommit = { [weak self] in self?.endRowEditor(commit: true) }
        editor.onCancel = { [weak self] in self?.endRowEditor(commit: false) }
        scroll.documentView = editor
        cell.addSubview(scroll)
        rowEditor = scroll
        rowEditorTextView = editor
        // 光标放末尾，接着往下写最自然。
        rowsTable.window?.makeFirstResponder(editor)
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
    }

    /// 收掉多行输入区：`commit = true` 落盘，`false` 丢弃。
    private func endRowEditor(commit shouldCommit: Bool) {
        guard let scroll = rowEditor, let editor = rowEditorTextView, let rowID = rowEditorRowID else { return }
        let text = editor.string
        let index = rowEditorIndex
        rowEditor = nil
        rowEditorTextView = nil
        rowEditorRowID = nil
        editingRowID = nil
        rowEditorIndex = nil
        if rowsTable.window?.firstResponder === editor {
            rowsTable.window?.makeFirstResponder(rowsTable)
        }
        scroll.removeFromSuperview()
        if let index, index >= 0, index < rowsTable.numberOfRows {
            rowsTable.noteHeightOfRows(withIndexesChanged: [index])
        }
        if shouldCommit { commitRow(rowID, text: text) }
    }

    @objc private func deleteLedger() {
        guard let id = currentID else { return }
        let alert = NSAlert()
        alert.messageText = "删除这份备忘？"
        alert.informativeText = "本机进回收站保留 7 天，对端直接删掉，撤不回来。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        _ = call(LedgerListPayload.self, { da_shell_ledger_delete($0, id, $1, $2) })
        LedgerMemoStore.shared.clearAll(ledger: id)
        detail = nil
        refreshList()
    }

    @objc private func editRowText(_ sender: NSMenuItem) {
        let index = sender.tag
        // 先把引用行的展示格换成输入区：内容同样是那串链接，提交后照原样存回。
        beginEditing(index: index)
    }

    @objc private func showTrash() {
        showingTrash = true
        detail = nil
        trashFooter.selected = true
        for case let row as LedgerListRow in listStack.subviews { row.selected = false }
        trashScroll.isHidden = false
        rowsScroll.isHidden = true
        emptyLabel.stringValue = trash.isEmpty
            ? "回收站是空的\n在这里的备忘留 7 天，7 天后自己消失"
            : ""
        emptyLabel.isHidden = !trash.isEmpty
        trashTable.reloadData()
        layoutChrome()
        renderChrome()
    }

    @objc private func pickColor(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2,
              let id = currentID else { return }
        _ = call(LedgerDetail.self, { da_shell_ledger_set_row_color($0, id, pair[0], pair[1], $1, $2) })
        refreshDetail(id, force: true)
    }

    @objc private func deleteRow(_ sender: NSMenuItem) {
        guard let rowID = sender.representedObject as? String, let id = currentID else { return }
        _ = call(LedgerDetail.self, { da_shell_ledger_remove_row($0, id, rowID, $1, $2) })
        refreshDetail(id, force: true)
        refreshList()
    }

    @objc private func resolve(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue else { return }
        let parts = raw.split(separator: "|").map(String.init)
        guard parts.count == 2, let id = currentID else { return }
        _ = call(LedgerDetail.self, { da_shell_ledger_resolve($0, id, parts[0], parts[1], $1, $2) })
        refreshDetail(id, force: true)
        refreshList()
    }

    /// 共享弹层：只列连接过的设备，灰点表示离线。
    @objc private func shareTapped() {
        guard let id = currentID else { return }
        guard let payload = call(LedgerPeersPayload.self, { da_shell_ledger_peers($0, id, $1, $2) }) else { return }
        peers = payload.items
        let alert = NSAlert()
        alert.messageText = "共享给谁"
        alert.informativeText = "只列连接过的设备。离线的等它上线时自动同步。"
        let box = NSStackView(frame: NSRect(x: 0, y: 0, width: 260, height: CGFloat(max(peers.count, 1)) * 26))
        box.orientation = .vertical
        box.alignment = .leading
        var toggles: [(NSButton, LedgerPeer)] = []
        for peer in peers {
            let button = NSButton(checkboxWithTitle: peer.online ? peer.name : "\(peer.name)（离线）", target: nil, action: nil)
            button.state = peer.shared ? .on : .off
            box.addArrangedSubview(button)
            toggles.append((button, peer))
        }
        alert.accessoryView = box
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var add: [String] = []
        var remove: [String] = []
        for (button, peer) in toggles {
            let want = button.state == .on
            if want && !peer.shared { add.append(peer.id) }
            if !want && peer.shared { remove.append(peer.id) }
        }
        if !add.isEmpty {
            let csv = add.joined(separator: ",")
            _ = call(LedgerDetail.self, { da_shell_ledger_share($0, id, csv, $1, $2) })
        }
        for peer in remove {
            _ = call(LedgerDetail.self, { da_shell_ledger_unshare($0, id, peer, $1, $2) })
        }
        refreshDetail(id, force: true)
        refreshList()
    }

    /// 右上角「同步」：共同所有人有人在线，点一下立刻对一次表；没人就灰着。
    ///
    /// 不再弹清单——同步时间、谁在线这些信息已经写在标题下面那行了，
    /// 再弹一层只是让人多点一次。
    @objc private func syncNowTapped() {
        guard let id = currentID else { return }
        guard (detail?.shares.contains(where: \.online) ?? false) else { return }
        syncButton.isEnabled = false
        _ = call(SyncAck.self, { da_shell_ledger_sync_now($0, id, $1, $2) })
        refreshDetail(id, force: true)
    }

    @objc private func restoreLedger(_ sender: NSButton) {
        let id = sender.identifier?.rawValue ?? ""
        guard !id.isEmpty else { return }
        _ = call(LedgerListPayload.self, { da_shell_ledger_restore_ledger($0, id, $1, $2) })
        refreshList()
        showTrash()
    }

    // MARK: 定时对表

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    private func tick() {
        guard isShowing else { return }
        let touched = call([String].self, { da_shell_ledger_tick($0, $1, $2) }) ?? []
        // 只有内容真的变了才重画：早先连「打了个招呼」都算变化，界面每 8 秒抖一次。
        guard !touched.isEmpty else { return }
        refreshList()
        if let id = currentID, touched.contains(id) {
            refreshDetail(id)
        }
    }

    // MARK: 表格数据源

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === trashTable { return trash.count }
        return detail?.rows.count ?? 0
    }

    /// 编辑中的那一行拔高成一块能写几行的区域，其余仍是紧凑的单行高度。
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        // 回收站是另一张表：卡片 48 高、行高 56。别把行表的 30 套上去，
        // 否则卡片被切掉一截，第一条看起来就是「显示不全」。
        if tableView === trashTable { return 56 }
        guard tableView === rowsTable, let detail, row < detail.rows.count else { return 30 }
        if editingRowID != nil, detail.rows[row].id == editingRowID { return 104 }
        return LedgerRichText.build(detail.rows[row].text, width: contentWidth()).height
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === trashTable {
            guard row < trash.count else { return nil }
            return trashCell(trash[row])
        }
        guard let detail, row < detail.rows.count, let column = tableColumn else { return nil }
        let item = detail.rows[row]
        switch column.identifier {
        case Column.head: return headCell(item, index: row)
        case Column.text: return textCell(item, width: contentWidth())
        default: return memoCell(item, index: row)
        }
    }

    private func headCell(_ row: LedgerRow, index: Int) -> NSView {
        let head = RowHeadView(frame: NSRect(x: 0, y: 0, width: 54, height: 30))
        head.onClick = { [weak self] in self?.showRowMenu(row, from: head) }

        let chip = NSView(frame: NSRect(x: 7, y: 7, width: 9, height: 16))
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 2
        chip.layer?.backgroundColor = ledgerColor(row.color).cgColor
        head.addSubview(chip)

        let label = NSTextField(labelWithString: "\(index + 1)")
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .tertiaryLabelColor
        label.frame = NSRect(x: 21, y: 7, width: 30, height: 16)
        head.addSubview(label)
        return head
    }

    private func contentWidth() -> CGFloat {
        (rowsTable.tableColumn(withIdentifier: Column.text)?.width ?? 600) - 8
    }

    /// 内容格：文字和引用胶囊混排，点胶囊打开、点文字由表格开编辑。
    private func textCell(_ row: LedgerRow, width: CGFloat) -> NSView {
        let cell = LedgerRichCell(frame: NSRect(x: 0, y: 0, width: width, height: 30))
        cell.configure(text: row.text, width: width)
        cell.identifier = NSUserInterfaceItemIdentifier(row.id)
        cell.autoresizingMask = [.width]
        return cell
    }

    private func memoCell(_ row: LedgerRow, index: Int) -> NSView {
        let cell = NSTableCellView()
        let memo = LedgerMemoStore.shared.memo(ledger: detail?.id ?? "", row: row.id)
        let text: String
        if let memo {
            text = "\(memo.done ? "☑" : "☐") \(memoText(memo.date))"
        } else {
            text = "设提醒"
        }
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = memo == nil ? .tertiaryLabelColor : (memo?.done == true ? .tertiaryLabelColor : .secondaryLabelColor)
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 2, y: 7, width: 140, height: 15)
        label.autoresizingMask = [.width]
        cell.addSubview(label)
        cell.textField = label
        return cell
    }

    /// 提醒的时间：今天/明天只写时分，别的日子带上月日。
    private func memoText(_ date: Date) -> String {
        let f = DateFormatter()
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            f.dateFormat = "HH:mm"
            return "今天 " + f.string(from: date)
        }
        if cal.isDateInTomorrow(date) {
            f.dateFormat = "HH:mm"
            return "明天 " + f.string(from: date)
        }
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    /// 点「提醒」格：选时间、勾完成、或清掉。只写本机 json，不碰备忘数据。
    private func beginMemoEdit(index: Int) {
        guard let detail, index >= 0, index < detail.rows.count else { return }
        let row = detail.rows[index]
        let ledgerID = detail.id
        let existing = LedgerMemoStore.shared.memo(ledger: ledgerID, row: row.id)

        let alert = NSAlert()
        alert.messageText = "提醒"
        alert.informativeText = "只记在这台 Mac 上，不会同步给共同所有人。"
        let picker = NSDatePicker(frame: NSRect(x: 0, y: 24, width: 240, height: 24))
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.dateValue = existing?.date ?? Date().addingTimeInterval(3600)
        let done = NSButton(checkboxWithTitle: "已完成", target: nil, action: nil)
        done.frame = NSRect(x: 0, y: 0, width: 120, height: 20)
        done.state = (existing?.done ?? false) ? .on : .off
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 54))
        box.addSubview(picker)
        box.addSubview(done)
        alert.accessoryView = box
        alert.addButton(withTitle: "保存")
        if existing != nil { alert.addButton(withTitle: "清除提醒") }
        alert.addButton(withTitle: "取消")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            LedgerMemoStore.shared.set(ledger: ledgerID, row: row.id, at: picker.dateValue, done: done.state == .on)
            reloadRow(index)
        } else if existing != nil && response == .alertSecondButtonReturn {
            LedgerMemoStore.shared.clear(ledger: ledgerID, row: row.id)
            reloadRow(index)
        }
    }

    /// 只重画一行的提醒格：整表重画会把正在编辑的格子一起拆掉。
    private func reloadRow(_ index: Int) {
        guard index >= 0, index < rowsTable.numberOfRows else { return }
        rowsTable.reloadData(forRowIndexes: [index], columnIndexes: [2])
    }

    /// 回收站一条：圆角卡片，左边一个灰掉的备忘图标，右边「捞回来」。
    private func trashCell(_ item: LedgerSummary) -> NSView {
        let width = max(trashTable.bounds.width - 8, 420)
        let card = NSView(frame: NSRect(x: 0, y: 4, width: width, height: 48))
        card.wantsLayer = true
        card.layer?.cornerRadius = 8
        card.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.04).cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        card.autoresizingMask = [.width]

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        icon.contentTintColor = .tertiaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        icon.frame = NSRect(x: 14, y: 14, width: 20, height: 20)
        card.addSubview(icon)

        let title = NSTextField(labelWithString: item.title)
        title.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        title.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        title.frame = NSRect(x: 44, y: 22, width: width - 190, height: 17)
        title.autoresizingMask = [.width]
        card.addSubview(title)

        let sub = NSTextField(labelWithString: "\(item.rows) 行 · 删除于 \(stampText(item.updatedAt))")
        sub.font = NSFont.systemFont(ofSize: 10.5)
        sub.textColor = .tertiaryLabelColor
        sub.frame = NSRect(x: 44, y: 6, width: width - 190, height: 14)
        sub.autoresizingMask = [.width]
        card.addSubview(sub)

        let restore = NSButton(title: "捞回来", target: self, action: #selector(restoreLedger(_:)))
        restore.bezelStyle = .rounded
        restore.controlSize = .small
        restore.identifier = NSUserInterfaceItemIdentifier(item.id)
        restore.frame = NSRect(x: width - 90, y: 12, width: 74, height: 24)
        restore.autoresizingMask = [.minXMargin]
        card.addSubview(restore)
        return card
    }

    // MARK: 编辑提交

    /// 多行编辑区失去焦点（点走、切窗口）也算收工，不然用户以为保存了。
    func textDidEndEditing(_ notification: Notification) {
        guard let editor = notification.object as? LedgerTextEditor, editor === rowEditorTextView else { return }
        endRowEditor(commit: true)
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        editingRowID = field.identifier?.rawValue
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        editingRowID = nil
        commit(field)
        // 提交完就退回「只是块文字」，下一次点击重新由表格打开。
        field.isEditable = false
    }

    @objc private func rowEdited(_ sender: NSTextField) {
        commit(sender)
    }

    /// 回车 = 收工：把焦点交回表格，顺带触发一次提交。
    /// 不回这一句的话，回车只是往格子里塞了个换行，用户以为没保存。
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard sel == #selector(NSResponder.insertNewline(_:)) else { return false }
        guard let field = control as? NSTextField else { return false }
        // 直接收工：先落盘，再让窗口把这支字段编辑器放掉。
        // 只调 makeFirstResponder(表格) 有时不放人，格子会一直亮着，
        // 用户以为没提交。
        editingRowID = nil
        commit(field)
        field.isEditable = false
        if let editor = control.currentEditor() {
            control.window?.endEditing(for: editor)
        }
        control.window?.makeFirstResponder(rowsTable)
        return true
    }

    private func commit(_ field: NSTextField) {
        guard let rowID = field.identifier?.rawValue else { return }
        commitRow(rowID, text: field.stringValue)
    }

    private func commitRow(_ rowID: String, text: String) {
        guard let id = currentID, !rowID.isEmpty else { return }
        guard let snapshot = detail,
              let index = snapshot.rows.firstIndex(where: { $0.id == rowID })
        else { return }
        let current = snapshot.rows[index]

        // 空格子等于把这一行删掉：刚加的空行取消，不留残渣；老行也算明确删除。
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = call(LedgerDetail.self, { da_shell_ledger_remove_row($0, id, rowID, $1, $2) })
            editingRowID = nil
            // 行没了只能整表重画，但要等这一轮回调走完——在回调里拆表格，
            // 紧接着那一下点击会打到已经销毁的格子上。
            DispatchQueue.main.async { [weak self] in
                self?.refreshDetail(id, force: true)
                self?.refreshList()
            }
            return
        }
        guard current.text != text else { return }

        guard let fresh = call(LedgerDetail.self, { da_shell_ledger_set_row($0, id, rowID, text, $1, $2) }),
              fresh.ok
        else { return }
        detail = fresh
        // **只重画这一行的行头和「最近修改」**，内容格保持原样。
        // 以前这里是整表 reload：正在编辑的输入框会被销毁，接着那一下点击就丢了，
        // 用户的感受就是「自己刚加的行改不动」。
        if fresh.rows.count == rowsTable.numberOfRows {
            rowsTable.reloadData(forRowIndexes: [index], columnIndexes: [0, 1, 2])
        } else {
            rowsTable.reloadData()
        }
        refreshList()
    }

    /// 这一下点在哪个胶囊上（没有就返回 nil）。
    private func referenceHit(row: Int, windowPoint: NSPoint) -> LedgerFileRef.Ref? {
        guard row >= 0, row < rowsTable.numberOfRows,
              let cell = rowsTable.view(atColumn: 1, row: row, makeIfNecessary: false) as? LedgerRichCell
        else { return nil }
        return cell.ref(at: cell.convert(windowPoint, from: nil))
    }

    private func openReference(_ ref: LedgerFileRef.Ref) {
        guard let url = LedgerFileRef.resolve(ref) else {
            let alert = NSAlert()
            alert.messageText = "这台设备上没有这个文件"
            alert.informativeText = "引用按内容认文件：本机收件目录里没找到同一份。把文件传过来一次，之后就能直接点开。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        if ref.isImage {
            FilePreviewWindow.show(url: url)
        } else {
            NotificationCenter.default.post(name: .daOpenFilesRequested, object: url.path)
        }
    }

    private func showRowMenu(_ row: LedgerRow, from view: NSView) {
        let menu = NSMenu()
        if let last = row.lastEdit {
            let item = NSMenuItem(title: "最近：\(last.by) · \(stampText(last.at))", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            let item = NSMenuItem(title: "还没有修改记录", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for color in ledgerColors {
            let item = NSMenuItem(title: "高亮：\(color.name)", action: #selector(pickColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [row.id, color.id]
            menu.addItem(item)
        }
        let clear = NSMenuItem(title: "取消高亮", action: #selector(pickColor(_:)), keyEquivalent: "")
        clear.target = self
        clear.representedObject = [row.id, ""]
        menu.addItem(clear)
        menu.addItem(.separator())
        if LedgerRichText.hasReference(row.text),
           let index = detail?.rows.firstIndex(where: { $0.id == row.id }) {
            let edit = NSMenuItem(title: "修改这一行的文字…", action: #selector(editRowText(_:)), keyEquivalent: "")
            edit.target = self
            edit.tag = index
            menu.addItem(edit)
            menu.addItem(.separator())
        }
        let del = NSMenuItem(title: "删掉这一行", action: #selector(deleteRow(_:)), keyEquivalent: "")
        del.target = self
        del.representedObject = row.id
        menu.addItem(del)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height), in: view)
    }
}
