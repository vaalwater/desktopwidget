import Foundation
import Combine

/// 玩法配置的远端更新：拉清单 → 校验 ABI → 下载正文 → 交给 Rust 校验并落盘。
///
/// 这里只做网络和界面，不判断配置对不对；哈希、静态校验、回滚全在内核里，
/// 装不上时会保留上一份，不会因为一次坏更新让房间开不了局。
@MainActor
final class ConfigUpdater: ObservableObject {
    static let shared = ConfigUpdater()

    /// 服务端地址：固定在代码里，界面不显示、也不落 UserDefaults——免得被翻出来当公共 API 用。
    static let defaultManifestURL = "https://drizzlee.cn/playcards/index.json"
    private let baseURL = ConfigUpdater.defaultManifestURL

    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var lastCheck: Date?
    /// 卧底这份配置现在用的是缓存还是没装。
    @Published private(set) var source = "none"
    @Published private(set) var sha8 = ""

    private static let lastCheckKey = "daConfigLastCheck"
    private static let showKey = "daConfigShownIDs"
    /// 上次装的时候清单把它摆没摆出来。只和哈希一起判断"要不要重新装"。
    private static let shaKey = "daConfigInstalledSha"
    /// 每个玩法上次装的是哪份正文（完整 sha256，按 id 记）。
    private var knownSha: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: Self.shaKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.shaKey) }
    }

    private var knownShow: [String: Bool] {
        get { UserDefaults.standard.dictionary(forKey: Self.showKey) as? [String: Bool] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.showKey) }
    }
    private let tracked = "undercover"

    private var root: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("GameConfigs", isDirectory: true).path
    }

    private init() {
        if let t = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date {
            lastCheck = t
        }
        _ = root.withCString { da_game_config_set_root($0) }
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        refreshStatus()
    }

    func refreshStatus() {
        var buf = [CChar](repeating: 0, count: 32)
        _ = tracked.withCString { da_game_config_source($0, &buf, buf.count) }
        source = String(cString: buf)
        var hash = [CChar](repeating: 0, count: 16)
        _ = tracked.withCString { da_game_config_sha8($0, &hash, hash.count) }
        sha8 = String(cString: hash)
    }

    /// 本机还没装到任何玩法时，进聚会页自动拉一次（每次启动最多试一次）。
    private var autoTried = false

    /// 进聚会页时调：手上没有任何玩法就悄悄拉一遍。返回是否真的跑了网络请求。
    @discardableResult
    func autoCheckIfNeeded() async -> Bool {
        guard !autoTried, source != "cache" else { return false }
        autoTried = true
        await check()
        if source != "cache" {
            // 没拉到（离线/地址不通）：清掉时间戳，别把这次失败当成"已更新过"。
            lastCheck = nil
            UserDefaults.standard.removeObject(forKey: Self.lastCheckKey)
        }
        return true
    }

    /// 检查并安装。返回一句给界面看的结果。
    func check() async {
        let raw = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let base = URL(string: raw) else {
            message = "服务端地址配错了"
            return
        }
        busy = true
        message = ""
        defer {
            busy = false
            lastCheck = Date()
            UserDefaults.standard.set(lastCheck, forKey: Self.lastCheckKey)
            refreshStatus()
        }

        do {
            let indexURL = base.hasDirectoryPath ? base.appendingPathComponent("index.json") : base
            let (data, _) = try await URLSession.shared.data(from: indexURL)
            let manifest = try JSONDecoder().decode(Manifest.self, from: data)
            guard manifest.schema == 1 else {
                message = "清单格式版本 \(manifest.schema) 不认识"
                return
            }
            let abi = UInt32(da_abi_version())
            let usable = manifest.items.filter { item in
                (item.revoked ?? false) == false && UInt32(item.minAbi ?? 0) <= abi
            }
            // 空清单 / 一个都用不上时绝不动本地缓存：网络被劫持、服务端配置写错、
            // JSON 被截断成空数组，都不能变成「把用户手上的玩法清光」。
            guard !manifest.items.isEmpty else {
                message = "清单是空的，本次不动本地配置"
                return
            }
            if usable.isEmpty {
                message = "清单里没有这个版本能用的配置"
                return
            }
            // 清单里已经没有的 id：本地缓存整个删掉。放在下载之前，
            // 免得"下架了但一直躺在设备上"；清单里还留着的（哪怕 revoked）不动。
            let pruned = purgeMissing(manifest.items.map(\.id))

            var installed = 0
            var skipped = 0
            var failed: [String] = []
            for item in usable {
                // 正文没变、可见性也没变：真的不用动了。
                let desiredShow = item.show
                if let sha = item.sha256, !sha.isEmpty,
                   knownSha[item.id]?.caseInsensitiveCompare(sha) == .orderedSame,
                   desiredShow == nil || desiredShow == knownShow[item.id] {
                    skipped += 1
                    continue
                }
                guard let rel = item.url, let url = URL(string: rel, relativeTo: indexURL) else {
                    failed.append("\(item.id)：没给下载地址")
                    continue
                }
                let (body, _) = try await URLSession.shared.data(from: url)
                let code = body.withUnsafeBytes { buf -> Int32 in
                    item.id.withCString { id in
                        (item.sha256 ?? "").withCString { sha in
                            (item.name ?? "").withCString { name in
                                da_game_config_install(
                                    id, sha, name, UInt16(item.minAbi ?? 0),
                                    item.show.map { $0 ? 1 : 0 } ?? -1,
                                    buf.bindMemory(to: UInt8.self).baseAddress, buf.count
                                )
                            }
                        }
                    }
                }
                if code == 0 {
                    if let sha = item.sha256 { knownSha[item.id] = sha }
                    if let s = item.show { knownShow[item.id] = s }
                }
                switch code {
                case 0: installed += 1
                case -2: skipped += 1
                case -3: skipped += 1
                case -4: failed.append("\(item.id)：内容哈希不符")
                case -5: failed.append("\(item.id)：配置校验不过")
                case -6: failed.append("\(item.id)：写不进缓存")
                case -7: failed.append("\(item.id)：缓存目录没设好")
                default: failed.append("\(item.id)：未知错误 \(code)")
                }
            }
            if failed.isEmpty {
                message = installed == 0 ? "已是最新（跳过 \(skipped) 项）" : "更新了 \(installed) 项"
            } else {
                message = "更新了 \(installed) 项，\(failed.count) 项没装上：" + failed.joined(separator: "；")
            }
            if pruned > 0 {
                message += "，清掉 \(pruned) 份已下架配置"
            }
        } catch {
            message = "检查失败：\(error.localizedDescription)"
        }
    }

    /// 清单里没有的 id：缓存目录整个删掉。返回删掉的个数（失败算 0）。
    private func purgeMissing(_ ids: [String]) -> Int {
        guard let data = try? JSONEncoder().encode(ids),
              let text = String(data: data, encoding: .utf8) else { return 0 }
        let n = text.withCString { da_game_config_prune($0) }
        return n > 0 ? Int(n) : 0
    }

    /// 退回到上一份；没有上一份就提示一下。
    func rollback() {
        let code = tracked.withCString { da_game_config_rollback($0) }
        refreshStatus()
        switch code {
        case 1: message = "已退回上一份配置"
        case 0: message = "没有上一份可退回"
        default: message = "退回失败"
        }
    }

    /// 版本：配置正文的内容哈希前 8 位，没装过就是空。
    var versionLine: String {
        source == "cache" && !sha8.isEmpty ? sha8 : "—"
    }

    /// 最近一次检查更新的时间；从没点过就是"从未更新"。
    var lastCheckLine: String {
        guard let lastCheck else { return "从未更新" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = Calendar.current.isDateInToday(lastCheck) ? "今天 HH:mm" : "MM月dd日 HH:mm"
        return f.string(from: lastCheck)
    }

    // MARK: 清单

    private struct Manifest: Decodable {
        var schema: Int
        var rev: Int?
        var items: [Item]
    }

    private struct Item: Decodable {
        var id: String
        var name: String?
        var sha256: String?
        var url: String?
        var minAbi: Int?
        var revoked: Bool?
        var show: Bool?

        enum CodingKeys: String, CodingKey {
            case id, name, sha256, url, revoked, show
            case minAbi = "min_abi"
        }
    }
}
