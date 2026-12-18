import Foundation
import StoreKit
import Security

/// 专业版：一次买断（非消耗型内购），解锁手动双面打印、多段拆分这些高级能力。
///
/// 两条硬约束：
/// 1. **离线优先**。局域网传文件、聚会这些场景经常没有外网，权益判定必须靠本地缓存，
///    联网只是顺手刷新；绝不能因为拉不到商品或校验失败，把已经买了的用户踢回免费。
/// 2. 退款 / 撤销靠 `Transaction.updates` 兜底，不主动轮询。
@MainActor
final class ProStore: ObservableObject {
    static let shared = ProStore()

    /// App Store Connect 里建好的非消耗型商品 id，建完不可改。
    static let productID = "com.rongweiwei.docklet.pro"

    /// 真实购买权益。启动时先从 Keychain 读缓存，联网后再对齐。
    @Published private(set) var entitled: Bool = ProStore.readCache()

    /// 本机设备 id 在服务端白名单里：内测机不用真买一次就能当专业版用。
    @Published private(set) var whitelisted: Bool = ProStore.cachedWhitelisted()
    /// 商品信息（价格、本地化名称）。拉不到时为 nil，付费页要能降级显示。
    @Published private(set) var product: Product?
    /// 正在购买 / 恢复。
    @Published private(set) var busy = false
    /// 给付费页显示的一句话（失败原因、待批准等）。
    @Published private(set) var message: String?

    private var updates: Task<Void, Never>?
    private static let cacheKey = "pro.entitlement"
    private static let cacheService = "com.rongweiwei.docklet"

    private init() {}

    /// 界面和门禁统一看这一个：是否当作已解锁。
    ///
    /// 三个来源取或：真买过、服务端白名单命中、Debug/Staging 后门。
    /// Release 构建里 `#if DEBUG` 整段被编译剔除，后门不存在，也不读那个 UserDefaults 键。
    var isPro: Bool {
        #if DEBUG
        return debugPro || entitled || whitelisted
        #else
        return entitled || whitelisted
        #endif
    }

    // MARK: - 调试后门（不进 Release）

    #if DEBUG
    private static let debugKey = "da.debug.pro"

    /// 后门开关。也可以用 scheme 的启动参数 `-da.debug.pro YES` 直接进 Pro 态。
    @Published private(set) var debugPro = UserDefaults.standard.bool(forKey: ProStore.debugKey)

    func debugTogglePro() {
        debugPro.toggle()
        UserDefaults.standard.set(debugPro, forKey: Self.debugKey)
    }

    /// 关掉后门，回到真实权益状态。
    func debugClearPro() {
        debugPro = false
        UserDefaults.standard.removeObject(forKey: Self.debugKey)
    }
    #endif

    /// App 启动时调一次：开始监听交易，并顺手对一次当前权益。
    func start() {
        guard updates == nil else { return }
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                await self.settle(result)
            }
        }
        Task { await refresh() }
        Task { await refreshRemoteConfig() }
    }

    // MARK: - 服务端开关

    /// 和玩法清单放一起的静态文件：试用次数 + 专业版白名单，一个文件管两件事。
    static let remoteConfigURL = "https://drizzlee.cn/playcards/limits.json"
    private static let remoteCacheKey = "da.remote.config"

    /// 本机 id：和对端报的是同一个（sha256(公钥) 前 16 字节），装一次就固定。
    static var deviceID: String { DLCrypto.deviceIDHex() }

    /// 拉一次远端开关。失败就沿用上次成功拉到的缓存，不清额度也不收回白名单。
    func refreshRemoteConfig() async {
        guard let url = URL(string: Self.remoteConfigURL) else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            UserDefaults.standard.set(root, forKey: Self.remoteCacheKey)
            applyRemote(root)
        } catch {
            // 静默失败：网络问题不该冒到界面上，也不该改动现有权益。
        }
    }

    private func applyRemote(_ root: [String: Any]) {
        if let ids = root["pro"] as? [String] {
            let mine = Self.deviceID.lowercased()
            whitelisted = ids.contains { $0.lowercased() == mine }
        }
        if let trial = root["trial"] as? [String: Any] {
            TrialQuota.shared.applyLimits(trial)
        }
    }

    private static func cachedWhitelisted() -> Bool {
        guard let root = UserDefaults.standard.dictionary(forKey: remoteCacheKey),
              let ids = root["pro"] as? [String] else { return false }
        let mine = deviceID.lowercased()
        return ids.contains { $0.lowercased() == mine }
    }

    /// 进付费页时调：把商品信息拉下来，拿价格用。
    func loadProduct() async {
        guard product == nil else { return }
        do {
            product = try await Product.products(for: [Self.productID]).first
        } catch {
            message = "商品信息拉不到，检查网络后再试。"
        }
    }

    /// 购买。返回当前是否已解锁。
    @discardableResult
    func purchase() async -> Bool {
        busy = true
        message = nil
        defer { busy = false }

        if product == nil { await loadProduct() }
        guard let product else {
            message = "商品暂时拉不到，稍后重试或检查网络。"
            return isPro
        }
        do {
            switch try await product.purchase() {
            case .success(let verification):
                await settle(verification)
            case .pending:
                message = "已提交，等家长控制或商店确认；批准后会自动解锁。"
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch {
            message = error.localizedDescription
        }
        return isPro
    }

    /// 恢复购买：换设备、重装之后把买过的解锁找回来。
    func restore() async {
        busy = true
        message = nil
        defer { busy = false }

        do {
            try await AppStore.sync()
        } catch {
            message = "同步失败：\(error.localizedDescription)"
        }
        await refresh()
        if isPro {
            message = "已恢复专业版。"
        } else if message == nil {
            message = "这个 Apple ID 下没有找到购买记录。"
        }
    }

    /// 对齐权益。只有拿到有效交易才升级；拿不到（离线、冷启动）就保持现状，
    /// 但如果是「能查到历史交易、且那笔已经退款/撤销」，就要真的降级——
    /// 否则退过款的账号在 Keychain 里留着 entitled=true，会一直白嫖。
    func refresh() async {
        for await result in Transaction.currentEntitlements {
            guard let t = try? result.payloadValue, t.productID == Self.productID else { continue }
            setPro(t.revocationDate == nil)
            return
        }
        // 当前没有任何有效权益：翻一遍历史交易，确认是本商品被撤销（退款），才算「在线确无权益」。
        // 历史也拿不到（离线）时什么都不做，保持现状。
        var revoked = false
        var sawAny = false
        var sawFamilyShared = false
        for await result in Transaction.all {
            guard let t = try? result.payloadValue, t.productID == Self.productID else { continue }
            sawAny = true
            if t.revocationDate != nil { revoked = true }
            // 家人共享来的权益：自己没买过，是家里那份共享出来的。
            if t.ownershipType == .familyShared { sawFamilyShared = true }
        }
        // 退款/撤销要降级；家人退出共享群组后这笔权益也不在 currentEntitlements 里了，
        // 同样要降级，否则会一直显示已解锁。
        if sawAny, revoked || sawFamilyShared {
            setPro(false)
        }
    }

    private func settle(_ result: VerificationResult<Transaction>) async {
        guard let t = try? result.payloadValue, t.productID == Self.productID else { return }
        setPro(t.revocationDate == nil)
        await t.finish()
    }

    private func setPro(_ on: Bool) {
        guard on != entitled else { return }
        entitled = on
        ProStore.writeCache(on)
    }

    // MARK: - 本地缓存

    private static func readCache() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cacheService,
            kSecAttrAccount as String: cacheKey,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let text = String(data: data, encoding: .utf8) else { return false }
        return text == "1"
    }

    private static func writeCache(_ on: Bool) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cacheService,
            kSecAttrAccount as String: cacheKey,
        ]
        SecItemDelete(base as CFDictionary)
        guard on else { return }
        var add = base
        add[kSecValueData as String] = Data("1".utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}