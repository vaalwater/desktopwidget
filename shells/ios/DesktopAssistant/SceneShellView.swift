import SwiftUI
import UIKit
import QuartzCore

/// 承载 Rust wgpu 渲染的 CAMetalLayer。场景铺满全屏，宠物由 core 叠在场景上。
final class SceneMetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var onLayout: ((CGSize, CGFloat) -> Void)?
    /// 点到场景时上报逻辑坐标（SwiftUI 坐标系，左上原点），由 core 判定是否命中宠物。
    var onTapScene: ((CGPoint) -> Void)?
    /// 按住宠物拖动：阶段 + 逻辑坐标。
    var onPanScene: ((CGPoint, UIPanGestureRecognizer.State) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        isUserInteractionEnabled = true
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = UIScreen.main.scale
        metalLayer.presentsWithTransaction = false
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.cancelsTouchesInView = false
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        onTapScene?(gesture.location(in: self))
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        onPanScene?(gesture.location(in: self), gesture.state)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }
        metalLayer.contentsScale = contentScaleFactor
        onLayout?(bounds.size, contentScaleFactor)
    }
}

/// 全屏环境场景：wgpu Metal + CADisplayLink。
struct SceneShellView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SceneMetalView {
        let view = SceneMetalView(frame: UIScreen.main.bounds)
        context.coordinator.bind(view)
        return view
    }

    func updateUIView(_ uiView: SceneMetalView, context: Context) {}

    static func dismantleUIView(_ uiView: SceneMetalView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        private weak var view: SceneMetalView?
        private var shell: OpaquePointer?
        private var link: CADisplayLink?
        private var lastTimestamp: CFTimeInterval = 0
        /// 期望帧率：平时 30，点/拖宠物时短暂 60，静止一会儿落到 20。
        private var desiredFps: Float = 30
        /// 静止档：云层/宠物待机动作在 20fps 下看不出来，但省一大截。
        private let idleFps: Float = 20
        private var lastInteraction = Date()
        /// 热节流或低电量：整机已经在省电，场景也要跟着降。
        private var constrained = false
        /// 省电档是否生效（省电档恒真；自动档跟随系统低电量模式）。
        private var saverMode = PowerMode.saverActive
        /// 严重热节流（.critical）：压到 20fps，普通节流 24。
        private var critical = false
        private var powerObservers: [NSObjectProtocol] = []
        private var stageBottom: CGFloat = 0
        private var draggingPet = false

        func bind(_ view: SceneMetalView) {
            self.view = view
            view.onLayout = { [weak self] size, scale in
                self?.resize(size, scale: scale)
            }
            view.onTapScene = { [weak self, weak view] point in
                guard let self, let shell = self.shell, let view, EnvEngine.shared.sceneActive else { return }
                let (x, y) = self.petPoint(point, in: view)
                guard y >= 0, da_pet_hit(shell, x, y) != 0 else { return }
                da_pet_poke(shell)
                self.lastInteraction = Date()
                // 点击后的随机动作需要看清，短暂升到 60fps，落回时再降。
                self.setFps(60)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    guard let self, !self.draggingPet else { return }
                    self.setFps(30)
                }
            }
            view.onPanScene = { [weak self, weak view] point, state in
                guard let self, let shell = self.shell, let view, EnvEngine.shared.sceneActive else { return }
                let (x, y) = self.petPoint(point, in: view)
                switch state {
                case .began:
                    self.lastInteraction = Date()
                    self.draggingPet = da_pet_begin_drag(shell, x, y) != 0
                    if self.draggingPet { self.setFps(60) }
                case .changed:
                    self.lastInteraction = Date()
                    if self.draggingPet { da_pet_drag(shell, x, y) }
                case .ended:
                    if self.draggingPet { da_pet_end_drag(shell, x, y, 0) }
                    self.draggingPet = false
                    self.setFps(30)
                case .cancelled, .failed:
                    if self.draggingPet { da_pet_end_drag(shell, x, y, 1) }
                    self.draggingPet = false
                    self.setFps(30)
                default:
                    break
                }
            }

            let scale = view.contentScaleFactor
            let size = view.bounds.size == .zero ? UIScreen.main.bounds.size : view.bounds.size
            let width = max(1, UInt32(size.width * scale))
            let height = max(1, UInt32(size.height * scale))
            let raw = Unmanaged.passUnretained(view.metalLayer).toOpaque()
            guard let shell = da_ios_shell_new(raw, width, height) else {
                NSLog("DAIOS da_ios_shell_new 返回空指针")
                return
            }
            self.shell = shell
            da_shell_set_stage_size(shell, Float(size.width), Float(size.height))
            stageBottom = max(view.safeAreaInsets.bottom, 20) + 88
            da_shell_set_stage_bottom(shell, Float(stageBottom))
            EnvEngine.shared.attach(shell)
            NSLog("DAIOS shell ready %ux%u", width, height)

            let link = CADisplayLink(target: self, selector: #selector(step(_:)))
            // 云层/宠物都是慢动作，环境页默认 30fps；拖动/点击动作短暂升 60。
            // 下限给到 15：热节流时系统可以继续往下压，而不是硬撑 30。
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 60, preferred: 30)
            link.add(to: .main, forMode: .common)
            link.isPaused = !EnvEngine.shared.sceneActive
            self.link = link
            EnvEngine.shared.onSceneActiveChange = { [weak self] active in
                guard let self else { return }
                self.link?.isPaused = !active
                if active { self.lastTimestamp = 0 }
            }
            watchPowerState()
            powerObservers.append(
                NotificationCenter.default.addObserver(
                    forName: PowerMode.didChange, object: nil, queue: .main
                ) { [weak self] _ in self?.applyPowerMode() }
            )
            if saverMode { applyPowerModeToCore() }
        }

        /// 切换档位：立即改帧率、shader 档位和宠物，不用重启 App。
        private func applyPowerMode() {
            let before = saverMode
            saverMode = PowerMode.saverActive
            applyPowerModeToCore()
            refreshPowerState()
            if before != saverMode {
                NSLog("DAIOS 省电档 %@（档位=%d）", saverMode ? "开" : "关", PowerMode.current.rawValue)
            }
        }

        private func applyPowerModeToCore() {
            guard let shell else { return }
            // 宠物藏在 core 里画，只有 da_pet_hide/show 能真正让它停渲染。
            if saverMode { da_pet_hide(shell) } else { da_pet_show(shell) }
        }

        /// 热节流 / 低电量联动：系统已经在省电时，场景降帧 + 让 shader 走省电档
        /// （云层少两个 octave、粒子减到六成）。不做这件事的话，手机烫起来只能靠
        /// 系统强杀帧率，视觉上就是突然一顿一顿。
        private func watchPowerState() {
            let center = NotificationCenter.default
            powerObservers.append(
                center.addObserver(
                    forName: ProcessInfo.thermalStateDidChangeNotification,
                    object: nil, queue: .main
                ) { [weak self] _ in self?.refreshPowerState() }
            )
            powerObservers.append(
                center.addObserver(
                    forName: .NSProcessInfoPowerStateDidChange,
                    object: nil, queue: .main
                ) { [weak self] _ in self?.refreshPowerState() }
            )
            refreshPowerState()
        }

        private func refreshPowerState() {
            // 自动档：系统低电量模式变了，省电档要不要跟着变，在这里统一重算。
            saverMode = PowerMode.saverActive
            let info = ProcessInfo.processInfo
            let nowCritical = info.thermalState == .critical
            // 流畅档下不跟随系统低电量模式；自动档靠 saverMode 已经把低电量折进去了。
            let followsSystem = PowerMode.current != .smooth
            var nowConstrained = saverMode
                || (followsSystem && info.isLowPowerModeEnabled)
                || info.thermalState == .serious
                || nowCritical
            #if DEBUG
            // 模拟器上没法真的让手机发烫，留个强制开关做视觉回归（对应 macOS 的 DA_LOWPOWER）。
            if let forced = ProcessInfo.processInfo.environment["DA_IOS_LOWPOWER"] {
                nowConstrained = forced == "1"
            }
            #endif
            critical = nowCritical
            if nowConstrained != constrained {
                constrained = nowConstrained
                if let shell { da_shell_set_low_power(shell, nowConstrained) }
                NSLog("DAIOS 省电档 %@（thermal=%d lowPower=%d）",
                      nowConstrained ? "开" : "关",
                      info.thermalState.rawValue,
                      info.isLowPowerModeEnabled ? 1 : 0)
            }
            applyFrameRate()
        }

        /// 真正改 CADisplayLink 的档位：期望值受省电档上限压制。
        private func applyFrameRate() {
            // 性能优先：压到 15fps；热节流继续叠加（取更严的那一档）。
            let perfCap: Float = 15
            let cap: Float = saverMode ? perfCap : (constrained ? (critical ? 20 : 24) : 60)
            let preferred = min(desiredFps, cap)
            link?.preferredFrameRateRange = CAFrameRateRange(
                minimum: 15, maximum: 60, preferred: min(max(preferred, 15), 60)
            )
        }

        private func setFps(_ fps: Float) {
            desiredFps = fps
            applyFrameRate()
        }

        /// SwiftUI 左上原点 → core 舞台坐标（左下原点，减去底栏高度），并限制在可拖范围内。
        private func petPoint(_ point: CGPoint, in view: SceneMetalView) -> (Float, Float) {
            let maxX = max(24, view.bounds.width - 24)
            let stageH = max(80, view.bounds.height - stageBottom - 12)
            let x = min(max(24, point.x), maxX)
            let y = min(max(8, view.bounds.height - point.y - stageBottom), stageH)
            return (Float(x), Float(y))
        }

        private func resize(_ size: CGSize, scale: CGFloat) {
            guard let shell else { return }
            let width = max(1, UInt32(size.width * scale))
            let height = max(1, UInt32(size.height * scale))
            da_shell_resize(shell, width, height)
            da_shell_set_stage_size(shell, Float(size.width), Float(size.height))
            stageBottom = max(view?.safeAreaInsets.bottom ?? 0, 20) + 88
            da_shell_set_stage_bottom(shell, Float(stageBottom))
        }

        @objc private func step(_ link: CADisplayLink) {
            guard let shell else { return }
            // 非环境页把场景冻结在最后一帧（外面盖着毛玻璃），省掉整屏模糊每帧重算。
            guard EnvEngine.shared.sceneActive else {
                lastTimestamp = 0
                return
            }
            // 4 秒没碰过场景就落回静止档；一动（tap/拖）马上回 30。
            if !draggingPet, desiredFps > idleFps, Date().timeIntervalSince(lastInteraction) > 4,
               !saverMode {
                setFps(idleFps)
            }
            let dt: Double
            if lastTimestamp == 0 {
                dt = 1.0 / 60.0
            } else {
                dt = min(0.1, max(0.001, link.timestamp - lastTimestamp))
            }
            lastTimestamp = link.timestamp
            da_shell_tick(shell, UInt32(dt * 1000))
            _ = da_shell_render(shell)
        }

        func stop() {
            link?.invalidate()
            link = nil
            powerObservers.forEach { NotificationCenter.default.removeObserver($0) }
            powerObservers.removeAll()
            EnvEngine.shared.onSceneActiveChange = nil
        }
    }
}

/// 通用设置里的「性能优先」：关宠物、帧率降到 15fps、shader 走省电档。
/// 和 macOS 用同一个 UserDefaults 键，默认关闭。
enum PowerMode: Int, CaseIterable {
    case smooth = 0   // 流畅：不看系统低电量模式，始终高画质
    case auto = 1     // 自动：跟随系统低电量模式（开则省电，关则流畅）
    case saver = 2    // 省电：不管手机状态，一律省电

    static let key = "da.powerMode"
    static let didChange = Notification.Name("da.powerModeChanged")

    static var current: PowerMode {
        #if DEBUG
        // 模拟器上没法点开关：`DA_IOS_POWER=0|1|2`（旧的 `DA_IOS_PERF=1` 仍当省电档）。
        if let forced = ProcessInfo.processInfo.environment["DA_IOS_POWER"],
           let value = Int(forced), let mode = PowerMode(rawValue: value) {
            return mode
        }
        if let forced = ProcessInfo.processInfo.environment["DA_IOS_PERF"] {
            return forced == "1" ? .saver : .smooth
        }
        #endif
        // 老版本只有一个开关：没设过新键就按老值迁移（开→省电，关→自动）。
        if UserDefaults.standard.object(forKey: key) == nil {
            let old = UserDefaults.standard.bool(forKey: "da.perfMode")
            return old ? .saver : .auto
        }
        return PowerMode(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .auto
    }

    static func set(_ mode: PowerMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// 此刻是不是真的在省电档：省电档永远算，自动档看系统低电量模式，流畅档不算。
    static var saverActive: Bool {
        switch current {
        case .saver: return true
        case .smooth: return false
        case .auto: return ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}
