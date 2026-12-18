import Foundation

/// 免费试用额度：专业版功能每天给几次体验，用完再弹付费页。
///
/// 为什么要有：让人一次都用不了，他不知道好在哪，只会卸载。
/// 为什么按天而不是累计：聚会/打印都是低频场景，累计次数会被"攒着不用"耗死，
/// 按天重置才符合"今天要用，试一下"的真实心理。
///
/// 次数不写死在代码里：服务端 `limits.json` 的 `trial` 字段说了算，
/// 拉不到就退回上次成功拉到的值，再退回内置默认值——改额度不用发版。
@MainActor
final class TrialQuota: ObservableObject {
    static let shared = TrialQuota()

    enum Feature: String, CaseIterable {
        /// 手动双面打印：默认一天 1 次（整个双面流程算一次，不是按批次扣）。
        case duplex
        /// 多段拆分（3 段及以上）：默认一天 2 次。
        case multiSplit

        /// 服务端没给这个功能的值时用这个数。
        var fallbackLimit: Int {
            switch self {
            case .duplex: return 1
            case .multiSplit: return 2
            }
        }
    }

    /// 今天每个功能用掉的次数。
    @Published private(set) var used: [String: Int] = [:]

    /// 每个功能每天给几次；0 表示关掉试用，直接走付费页。
    @Published private(set) var limits: [String: Int] = [:]

    private static let storeKey = "da.trial.usage"
    private static let limitsKey = "da.trial.limits"

    private init() {
        rolloverIfNeeded()
        let raw = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: Any] ?? [:]
        for f in Feature.allCases {
            used[f.rawValue] = raw[f.rawValue] as? Int ?? 0
        }
        limits = Self.sanitize(
            UserDefaults.standard.dictionary(forKey: Self.limitsKey) as? [String: Any] ?? [:]
        )
    }

    func limit(_ f: Feature) -> Int {
        limits[f.rawValue] ?? f.fallbackLimit
    }

    func remaining(_ f: Feature) -> Int {
        rolloverIfNeeded()
        return max(0, limit(f) - (used[f.rawValue] ?? 0))
    }

    /// 扣一次。返回 false 表示今天的试用已经用完，调用方应当弹付费页。
    /// 已购买用户直接放行，不计数。
    @discardableResult
    func consume(_ f: Feature) -> Bool {
        if ProStore.shared.isPro { return true }
        rolloverIfNeeded()
        let done = used[f.rawValue] ?? 0
        guard done < limit(f) else { return false }
        used[f.rawValue] = done + 1
        save()
        return true
    }

    /// 退回一次：扣了但活没干成（打印失败、拆分出错）时用，别让用户白耗额度。
    func refund(_ f: Feature) {
        if ProStore.shared.isPro { return }
        rolloverIfNeeded()
        let done = used[f.rawValue] ?? 0
        guard done > 0 else { return }
        used[f.rawValue] = done - 1
        save()
    }

    /// 给界面显示的一句话，例如「今天还能试用 1 次」。
    func hint(_ f: Feature) -> String {
        if ProStore.shared.isPro { return "" }
        let left = remaining(f)
        return left > 0 ? "免费试用：今天还剩 \(left) 次" : "今天的免费试用已用完"
    }

    // MARK: - 远端额度

    /// 服务端下发的额度由 `ProStore.refreshRemoteConfig()` 拉下来后交给这里，
    /// 只认自己的字段，值取 0…99 的整数（0 = 关掉试用）。
    /// 拉不到时调用方不会来，现有额度保持不动——离线不能把试用清零。
    func applyLimits(_ raw: [String: Any]) {
        let next = Self.sanitize(raw)
        guard !next.isEmpty, next != limits else { return }
        limits = next
        UserDefaults.standard.set(next, forKey: Self.limitsKey)
    }

    /// 只认自己的字段，值取 0…99 的整数（0 = 关掉试用）。
    private static func sanitize(_ raw: [String: Any]) -> [String: Int] {
        var out: [String: Int] = [:]
        for f in Feature.allCases {
            guard let n = raw[f.rawValue] as? NSNumber else { continue }
            let v = n.intValue
            guard v >= 0, v <= 99 else { continue }
            out[f.rawValue] = v
        }
        return out
    }

    // MARK: - 存储

    private func rolloverIfNeeded() {
        let raw = UserDefaults.standard.dictionary(forKey: Self.storeKey) as? [String: Any] ?? [:]
        guard (raw["day"] as? String) != Self.today else { return }
        used = [:]
        Self.Feature.allCases.forEach { used[$0.rawValue] = 0 }
        save()
    }

    private func save() {
        var raw: [String: Any] = ["day": Self.today]
        for (k, v) in used { raw[k] = v }
        UserDefaults.standard.set(raw, forKey: Self.storeKey)
    }

    private static var today: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
}