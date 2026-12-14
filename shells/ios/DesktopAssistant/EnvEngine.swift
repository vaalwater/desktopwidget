import AVFoundation
import Foundation
import MediaPlayer
import Security
import UIKit

/// 环境页的「大脑」：持有 C 侧 DaShell，把天气、环境音效和 Jamendo 音乐接到 SwiftUI。
/// 场景本身由 SceneShellView 渲染，这里只做状态与控制，不碰 Metal。
@MainActor
final class EnvEngine: ObservableObject {
    static let shared = EnvEngine()

    @Published private(set) var attached = false
    @Published private(set) var weatherText = "天气 —"
    @Published private(set) var weatherDetail = ""
    @Published private(set) var weatherIcon = "cloud.fill"
    @Published private(set) var temperature = "--"
    /// 实时风速（km/h）与风向（度的来向），用于云图上的风力/风向标注。
    @Published private(set) var windSpeedKmh: Double = 0
    @Published private(set) var windDirectionDeg: Double = 0
    @Published private(set) var windSummary = ""
    @Published private(set) var placeName = ""
    @Published private(set) var isMuted = false
    /// 天气卡片点开后的云图开关；关闭后卡片只刷新天气，不打开云图。
    @Published private(set) var showCloudMap = UserDefaults.standard.object(forKey: "daShowCloudMap") as? Bool ?? true
    /// 是否已有可用的 Jamendo Client ID（内置试用 Key 也算）。
    @Published private(set) var musicConfigured = false
    /// 设置页里的音乐组件总开关。
    @Published private(set) var musicEnabled = false
    /// 当前是否在用内置试用 Key；填了自己的 Key 后为 false。
    @Published private(set) var usingTrialKey = true
    /// 内置 Key 已经调用 Jamendo 的次数。
    @Published private(set) var jamendoTrialCalls = 0
    /// 试用次数用尽时弹窗。
    @Published var musicAlert: String?
    /// 刚发起一次播放，等待首个状态回包；用于把 Key 无效等启动失败报给用户。
    private var awaitingPlayback = false
    static let jamendoTrialLimit = 30
    var musicAvailable: Bool { musicEnabled && musicConfigured }
    var jamendoTrialRemaining: Int { max(0, Self.jamendoTrialLimit - jamendoTrialCalls) }
    var jamendoTrialExhausted: Bool { usingTrialKey && jamendoTrialCalls >= Self.jamendoTrialLimit }
    @Published var ambienceVolume: Double = 0.35
    @Published private(set) var musicPlaying = false
    @Published private(set) var musicBusy = false
    /// 上一次播放类操作的时刻，用来吞掉连点：连点会重复消费试用次数并重复下发 FFI。
    private var lastMusicActionAt = Date.distantPast
    /// 播放/切歌的连点冷却；短于一次加载，但足够挡掉手指的双击三击。
    private static let musicActionCooldown: TimeInterval = 0.6
    /// 加载态最短保持到此刻：核心 state 回包里外有几十毫秒空档，不设下限会出现转圈闪一下又消失。
    private var busyHoldUntil = Date.distantPast
    @Published private(set) var trackTitle = ""
    @Published private(set) var trackArtist = ""
    @Published private(set) var musicError = ""
    @Published var musicVolume: Double = 0.6
    /// 高清音质：关（默认）走 96kbps，省流量、首播更快；开走 192kbps。
    @Published private(set) var musicHiFi = UserDefaults.standard.bool(forKey: "daMusicHiFi")
    /// 已下载曲目占用的字节数，设置页展示用。
    @Published private(set) var musicCacheBytes: UInt64 = 0
    @Published var musicMood: Int = 0
    @Published var repeatOne = false
    /// 当前景色（0…5），和桌面版共用 `daSceneIndex` 语义。
    @Published private(set) var sceneIndex = 0
    /// 自定义音效总开关：关闭时 7 路分层音效全部归零，只保留景色底噪。
    @Published private(set) var customAudioEnabled = UserDefaults.standard.bool(forKey: "daCustomWeatherAudio")
    /// 桌面版同款自定义音效：雨/风/水/雷/虫鸣/波浪/鸟鸣 的档位与间隔。
    @Published private(set) var weatherLevels = [Int](repeating: 0, count: 7)
    @Published private(set) var weatherIntervals = [Int](repeating: 0, count: 7)

    static let weatherSoundNames = ["雨声", "风声", "水声", "雷声", "虫鸣", "波浪", "鸟鸣"]
    static let weatherLevelNames = ["关", "弱", "中", "强"]
    static let weatherIntervalOptions = [0, 3, 5, 7, 11, 13, 15, 29, 60]

    /// 环境页在前台、且没有弹层时才驱动渲染；切 tab / 开 sheet 都冻结场景。
    private var tabActive = true
    private var overlays = Set<String>()
    /// App 是否在前台。锁屏/切到别的 App 时即使还活着（比如在放音乐），
    /// 场景也没必要继续刷帧。
    private var appActive = true
    var onSceneActiveChange: ((Bool) -> Void)?
    var sceneActive: Bool { tabActive && overlays.isEmpty && appActive }

    func setTabActive(_ active: Bool) {
        guard tabActive != active else { return }
        tabActive = active
        notifySceneActive()
    }

    /// 前台/后台切换：后台就冻结场景 + 停掉音乐状态轮询。
    func setAppActive(_ active: Bool) {
        guard appActive != active else { return }
        appActive = active
        notifySceneActive()
    }

    /// sheet 可能叠加：用 id 集合而不是单个 bool，避免关一个弹层把另一个也恢复渲染。
    func setOverlay(_ id: String, active: Bool) {
        let changed = active ? overlays.insert(id).inserted : overlays.remove(id) != nil
        if changed { notifySceneActive() }
    }

    private func notifySceneActive() {
        onSceneActiveChange?(sceneActive)
    }

    private(set) var shell: OpaquePointer?
    private var pollTimer: Timer?
    private var lastPlaying = false
    private var lastWeatherCode: Int?
    private var weatherStarted = false

    private static func builtInJamendoKey() -> String {
        ((Bundle.main.object(forInfoDictionaryKey: "DAJamendoClientID") as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private init() {
        let defaults = UserDefaults.standard
        // 首次安装默认静音；这次版本升级也应用一次，之后尊重用户手动开关。
        if defaults.integer(forKey: "daMuteDefaultVersion") < 1 {
            isMuted = true
            defaults.set(true, forKey: "daMuted")
            defaults.set(1, forKey: "daMuteDefaultVersion")
        } else if defaults.object(forKey: "daMuted") == nil {
            isMuted = true
            defaults.set(true, forKey: "daMuted")
        } else {
            isMuted = defaults.bool(forKey: "daMuted")
        }
        // 旧版本把 Jamendo Key 存在 UserDefaults 明文里，迁移到 Keychain 后清掉。
        if let legacy = defaults.string(forKey: "daJamendoClientID"), !legacy.isEmpty {
            JamendoKeyStore.set(legacy)
            defaults.removeObject(forKey: "daJamendoClientID")
        }
        let savedKey = (JamendoKeyStore.read() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let builtInKey = Self.builtInJamendoKey()
        let activeKey = savedKey.isEmpty ? builtInKey : savedKey
        // 只要实际用的是桌面版内置 Key，就计入 10 次试用；填了不同 Key 才解除限制。
        usingTrialKey = !builtInKey.isEmpty && savedKey.isEmpty
        jamendoTrialCalls = max(0, defaults.integer(forKey: "daJamendoTrialCalls"))
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["DA_JAMENDO_TRIAL_CALLS"],
           let forced = Int(raw) {
            jamendoTrialCalls = max(0, forced)
        }
        #endif
        musicConfigured = !activeKey.isEmpty
        #if DEBUG
        if ProcessInfo.processInfo.environment["DA_IOS_MUSIC_LOG"] == "1" {
            NSLog("DAIOS jamendo trial used=%d usingTrial=%d configured=%d builtinLen=%d savedLen=%d",
                  jamendoTrialCalls, usingTrialKey ? 1 : 0, musicConfigured ? 1 : 0,
                  builtInKey.count, savedKey.count)
        }
        #endif
        if defaults.object(forKey: "daMusicEnabled") == nil {
            musicEnabled = musicConfigured
        } else {
            musicEnabled = defaults.bool(forKey: "daMusicEnabled") && musicConfigured
        }
        if activeKey.isEmpty {
            unsetenv("DA_JAMENDO_CLIENT_ID")
        } else {
            setenv("DA_JAMENDO_CLIENT_ID", activeKey, 1)
        }
        let amb = UserDefaults.standard.object(forKey: "daAmbienceVolume") as? Double
        ambienceVolume = amb ?? 0.35
        let mv = UserDefaults.standard.object(forKey: "daMusicVolume") as? Double
        musicVolume = mv ?? 0.6
        musicMood = UserDefaults.standard.integer(forKey: "daMusicMood")
        repeatOne = UserDefaults.standard.bool(forKey: "daRepeatOne")
        sceneIndex = max(0, UserDefaults.standard.integer(forKey: "daSceneIndex"))
        let savedLevels = defaults.array(forKey: "daWeatherLevels") as? [Int] ?? []
        let savedIntervals = defaults.array(forKey: "daWeatherIntervals") as? [Int] ?? []
        weatherLevels = (0..<7).map { i in
            min(max(i < savedLevels.count ? savedLevels[i] : 0, 0), 3)
        }
        weatherIntervals = (0..<7).map { i in
            let v = i < savedIntervals.count ? savedIntervals[i] : 0
            return Self.weatherIntervalOptions.contains(v) ? v : 0
        }
    }

    // MARK: - 生命周期

    func attach(_ shell: OpaquePointer) {
        guard self.shell == nil else { return }
        self.shell = shell
        attached = true
        configureNowPlaying()

        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["DA_IOS_SCENE"], let scene = Int(raw) {
            sceneIndex = scene
        }
        #endif
        applyScene()
        applyWeatherAudio()
        da_shell_set_ambience_volume(shell, Float(isMuted ? 0 : ambienceVolume))
        da_music_set_volume(shell, Float(musicVolume))
        da_music_set_mood(shell, UInt32(musicMood))
        da_music_set_repeat_one(shell, repeatOne)

        startWeather()

        #if DEBUG
        if ProcessInfo.processInfo.environment["DA_IOS_CLEAR"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                da_shell_set_weather_code(shell, 0, 0)
            }
        }
        if ProcessInfo.processInfo.environment["DA_IOS_REQUEST_LOCATION"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                WeatherService.shared.requestPreciseLocation()
            }
        }
        if ProcessInfo.processInfo.environment["DA_IOS_AUTOPLAY"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.toggleMusic()
            }
        }
        #endif

        schedulePoll(interval: 0.8)
    }

    /// 轮询节奏随加载态变化：加载中 0.2s 抢首帧，空闲 0.8s 省电。
    /// 只重建真正需要换挡时的 timer，避免每次 poll 都新建对象。
    private func schedulePoll(interval: TimeInterval) {
        if let pollTimer, abs(pollTimer.timeInterval - interval) < 0.01 { return }
        pollTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        // 音乐状态轮询对几十毫秒的抖动不敏感，给合并窗口省唤醒。
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func startWeather() {
        guard !weatherStarted else { return }
        weatherStarted = true
        let service = WeatherService.shared
        service.onChange = { [weak self] in
            Task { @MainActor in self?.applyWeather() }
        }
        service.start()
        applyWeather()
    }

    // MARK: - 天气

    private func applyWeather() {
        let service = WeatherService.shared
        placeName = service.place?.name ?? ""

        switch service.locationState {
        case .locating:
            weatherText = "定位中"
            weatherDetail = "正在获取天气"
            weatherIcon = "location.fill"
            temperature = "--"
            windSpeedKmh = 0
            windDirectionDeg = 0
            windSummary = ""
        case .denied, .unauthorized:
            weatherText = "天气 —"
            weatherDetail = "允许定位后显示实时天气"
            weatherIcon = "cloud.fill"
            temperature = "--"
            windSpeedKmh = 0
            windDirectionDeg = 0
            windSummary = ""
        case .ready:
            guard let now = service.now else {
                weatherText = "天气 —"
                weatherDetail = service.lastError ?? "暂时取不到天气"
                weatherIcon = "cloud.fill"
                temperature = "--"
                windSpeedKmh = 0
                windDirectionDeg = 0
                windSummary = ""
                return
            }
            let text = weatherConditionText(code: now.code, windKmh: now.wind)
            weatherText = text
            weatherIcon = weatherIconName(code: now.code, windKmh: now.wind)
            temperature = "\(Int(now.temp.rounded()))°"
            weatherDetail = placeName.isEmpty ? "实时天气" : placeName
            windSpeedKmh = now.wind
            windDirectionDeg = now.windDir
            windSummary = "\(windDirectionText(now.windDir)) \(beaufortLevel(kmh: now.wind))级 · \(Int(now.wind.rounded())) km/h"
            if let shell, lastWeatherCode != now.code {
                lastWeatherCode = now.code
                da_shell_set_weather_code(shell, UInt32(now.code), Float(now.wind))
                da_music_set_weather_code(shell, UInt32(now.code))
            }
        }

        if let place = service.place, let shell {
            da_shell_set_geo(shell, Float(place.lat), Float(place.lon))
        }
    }

    // MARK: - 场景

    func setScene(_ index: Int) {
        let count = max(1, Int(da_scene_count()))
        sceneIndex = ((index % count) + count) % count
        UserDefaults.standard.set(sceneIndex, forKey: "daSceneIndex")
        applyScene()
    }

    private func applyScene() {
        guard let shell else { return }
        let count = max(1, Int(da_scene_count()))
        da_shell_set_scene(shell, UInt32(sceneIndex % count))
    }

    // MARK: - 音效

    func setMuted(_ muted: Bool) {
        isMuted = muted
        UserDefaults.standard.set(muted, forKey: "daMuted")
        guard let shell else { return }
        da_shell_set_ambience_volume(shell, Float(muted ? 0 : ambienceVolume))
        if muted && musicPlaying {
            da_music_play_pause(shell)
            musicPlaying = false
        }
    }

    func toggleMuted() { setMuted(!isMuted) }

    func setCustomAudioEnabled(_ on: Bool) {
        customAudioEnabled = on
        UserDefaults.standard.set(on, forKey: "daCustomWeatherAudio")
        applyWeatherAudio()
    }

    func setWeatherLevel(index: Int, level: Int) {
        guard weatherLevels.indices.contains(index) else { return }
        weatherLevels[index] = min(max(level, 0), 3)
        UserDefaults.standard.set(weatherLevels, forKey: "daWeatherLevels")
        applyWeatherAudio()
    }

    func setWeatherInterval(index: Int, seconds: Int) {
        guard weatherIntervals.indices.contains(index) else { return }
        weatherIntervals[index] = Self.weatherIntervalOptions.contains(seconds) ? seconds : 0
        UserDefaults.standard.set(weatherIntervals, forKey: "daWeatherIntervals")
        applyWeatherAudio()
    }

    /// 弱/中/强 = 0.35 / 0.65 / 1.0，和桌面版菜单一致。
    private func applyWeatherAudio() {
        guard let shell else { return }
        let source = customAudioEnabled ? weatherLevels : [Int](repeating: 0, count: 7)
        var levels = source.map { Float([0.0, 0.35, 0.65, 1.0][$0]) }
        var intervals = weatherIntervals.map { UInt32($0) }
        da_shell_set_weather_levels(shell, &levels, &intervals)
    }

    func setAmbienceVolume(_ value: Double) {
        ambienceVolume = value
        UserDefaults.standard.set(value, forKey: "daAmbienceVolume")
        if isMuted && value > 0 {
            isMuted = false
            UserDefaults.standard.set(false, forKey: "daMuted")
        }
        guard let shell else { return }
        da_shell_set_ambience_volume(shell, Float(isMuted ? 0 : value))
    }

    // MARK: - 云图

    func setShowCloudMap(_ on: Bool) {
        showCloudMap = on
        UserDefaults.standard.set(on, forKey: "daShowCloudMap")
    }

    // MARK: - 音乐组件

    /// 设置页保存 Jamendo Client ID：写 Keychain + 环境变量，并热更新 C 侧客户端。
    /// 留空则回到内置试听 Key；填自己的 Key 后不再计试用次数。
    func setJamendoClientID(_ raw: String) {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let builtInKey = Self.builtInJamendoKey()
        let activeKey = key.isEmpty ? builtInKey : key
        if key.isEmpty {
            JamendoKeyStore.remove()
        } else {
            JamendoKeyStore.set(key)
        }
        UserDefaults.standard.removeObject(forKey: "daJamendoClientID")
        // 只要配置项非空，就当作自带 Key：不再计试用次数，即使填的是内置 Key。
        usingTrialKey = !builtInKey.isEmpty && key.isEmpty
        musicConfigured = !activeKey.isEmpty
        musicError = ""
        musicAlert = nil
        awaitingPlayback = false
        if activeKey.isEmpty {
            unsetenv("DA_JAMENDO_CLIENT_ID")
            setMusicEnabled(false)
            return
        }
        setenv("DA_JAMENDO_CLIENT_ID", activeKey, 1)
        if let shell {
            activeKey.withCString { da_music_set_client_id(shell, $0) }
            da_music_set_hifi(shell, musicHiFi ? 1 : 0)
        }
        if musicEnabled { musicError = "" }
    }

    /// 重新统计曲目缓存占用。
    func refreshMusicCacheSize() {
        guard let shell else {
            musicCacheBytes = 0
            return
        }
        musicCacheBytes = da_music_cache_bytes(shell)
    }

    /// 清空曲目缓存，返回释放的字节数。正在播放的那首不影响。
    @discardableResult
    func clearMusicCache() -> UInt64 {
        guard let shell else { return 0 }
        let freed = da_music_clear_cache(shell)
        refreshMusicCacheSize()
        return freed
    }

    /// 切换音质档位：写盘并下发给核心，下一首曲目生效。
    func setMusicHiFi(_ on: Bool) {
        musicHiFi = on
        UserDefaults.standard.set(on, forKey: "daMusicHiFi")
        guard let shell else { return }
        da_music_set_hifi(shell, on ? 1 : 0)
    }

    /// 只有有可用 Key（内置试用或自己的）才能打开；关闭时停止当前音乐并清空曲目文案。
    func setMusicEnabled(_ on: Bool) {
        let allowed = on && musicConfigured
        musicEnabled = allowed
        UserDefaults.standard.set(allowed, forKey: "daMusicEnabled")
        guard let shell else { return }
        if !allowed {
            if musicPlaying || musicBusy { da_music_play_pause(shell) }
            musicPlaying = false
            musicBusy = false
            trackTitle = ""
            trackArtist = ""
            musicError = musicConfigured ? "" : "未配置 Jamendo Key"
        }
    }

    /// 每次真正调用 Jamendo 前记一次；内置 Key 用满 10 次后拦住并弹提示。
    @discardableResult
    private func beginJamendoCall() -> Bool {
        guard musicConfigured else {
            musicError = "未配置 Jamendo Key"
            return false
        }
        if jamendoTrialExhausted {
            musicError = "Jamendo 试用已结束，请在设置里填写自己的 Client ID"
            musicAlert = musicError
            #if DEBUG
            if ProcessInfo.processInfo.environment["DA_IOS_MUSIC_LOG"] == "1" {
                NSLog("DAIOS jamendo trial blocked used=%d usingTrial=%d", jamendoTrialCalls, usingTrialKey ? 1 : 0)
            }
            #endif
            return false
        }
        if usingTrialKey {
            jamendoTrialCalls += 1
            UserDefaults.standard.set(jamendoTrialCalls, forKey: "daJamendoTrialCalls")
        }
        awaitingPlayback = true
        return true
    }

    /// 连点防抖 + 加载中拒收。加载期间再点不会重复请求 Jamendo，只在本地被吞掉。
    private func canStartMusicAction() -> Bool {
        if musicBusy { return false }
        let now = Date()
        guard now.timeIntervalSince(lastMusicActionAt) >= Self.musicActionCooldown else { return false }
        lastMusicActionAt = now
        return true
    }

    /// 点击后先本地置忙 + 切快轮询，UI 立刻进“正在加载”，不必等下一次 0.8s 轮询。
    private func enterMusicLoading() {
        busyHoldUntil = Date().addingTimeInterval(0.5)
        if !musicBusy { musicBusy = true }
        schedulePoll(interval: 0.2)
    }

    func toggleMusic() {
        guard let shell, musicAvailable else { return }
        if musicPlaying {
            // 暂停不吃防抖：随时可停，也不消费试用次数。
            musicLog("pause by toggle")
            da_music_play_pause(shell)
            poll()
            return
        }
        guard !musicBusy else { return }
        // 暂停态的“继续”同样可能触发网络，按一次播放计；连点只算第一次。
        guard canStartMusicAction() else { return }
        if !isMuted && ambienceVolume > 0 {
            // 和桌面版一致：音乐开始后背景音效让位。
            ambienceVolume = 0
            UserDefaults.standard.set(0.0, forKey: "daAmbienceVolume")
            da_shell_set_ambience_volume(shell, 0)
        }
        // 先置忙再下发：即使核心要联网换曲，按钮也会立刻变加载态。
        enterMusicLoading()
        guard beginJamendoCall() else {
            musicBusy = false
            schedulePoll(interval: 0.8)
            return
        }
        da_music_play_pause(shell)
        poll()
    }

    func nextTrack() {
        guard let shell, canStartMusicAction() else { return }
        enterMusicLoading()
        guard beginJamendoCall() else {
            musicBusy = false
            schedulePoll(interval: 0.8)
            return
        }
        da_music_next(shell)
        poll()
    }

    func prevTrack() {
        guard let shell, canStartMusicAction() else { return }
        enterMusicLoading()
        guard beginJamendoCall() else {
            musicBusy = false
            schedulePoll(interval: 0.8)
            return
        }
        da_music_prev(shell)
        poll()
    }

    func setMusicVolume(_ value: Double) {
        musicVolume = value
        UserDefaults.standard.set(value, forKey: "daMusicVolume")
        guard let shell else { return }
        da_music_set_volume(shell, Float(value))
    }

    func setMood(_ mood: Int) {
        musicMood = mood
        UserDefaults.standard.set(mood, forKey: "daMusicMood")
        guard let shell else { return }
        da_music_set_mood(shell, UInt32(mood))
        if musicPlaying && beginJamendoCall() { da_music_reload(shell) }
    }

    func setRepeatOne(_ on: Bool) {
        repeatOne = on
        UserDefaults.standard.set(on, forKey: "daRepeatOne")
        guard let shell else { return }
        da_music_set_repeat_one(shell, on)
    }

    private func poll() {
        // 后台/锁屏期间不查音乐状态（轮询 timer 仍在，直接返回省 CPU）。
        guard appActive, let shell else { return }
        let state = da_music_state(shell)
        let playing = da_music_playing(shell)
        // @Published 即使赋同值也会触发整棵 SwiftUI 树重算；轮询先比较再写。
        if musicPlaying != playing { musicPlaying = playing }
        // 核心还没回包时也保持加载态，避免转圈闪断。
        let busy = state == 1 || Date() < busyHoldUntil
        if musicBusy != busy { musicBusy = busy }
        schedulePoll(interval: busy ? 0.2 : 0.8)
        #if DEBUG
        if ProcessInfo.processInfo.environment["DA_IOS_MUSIC_LOG"] == "1" {
            NSLog("DAIOS music state=%u playing=%d error=%u title=%@", state, playing ? 1 : 0, da_music_error(shell), trackTitle)
        }
        #endif

        if playing && !lastPlaying && !isMuted && ambienceVolume > 0 {
            ambienceVolume = 0
            UserDefaults.standard.set(0.0, forKey: "daAmbienceVolume")
            da_shell_set_ambience_volume(shell, 0)
        }
        lastPlaying = playing

        let title = musicString(shell, 1)
        let artist = musicString(shell, 2)
        if trackTitle != title { trackTitle = title }
        if trackArtist != artist { trackArtist = artist }
        syncNowPlaying(shell, title: title, artist: artist, playing: playing)
        let coreError = musicMessage(da_music_error(shell))
        let error = jamendoTrialExhausted
            ? "Jamendo 试用已结束，请在设置里填写自己的 Client ID"
            : ((!playing && !busy && title.isEmpty) ? coreError : "")
        if musicError != error { musicError = error }
        // 播放启动后 C 侧报错（典型是 Key 无效）时弹一次，避免错误只埋在卡片小字里。
        if awaitingPlayback {
            if !coreError.isEmpty && !busy && !playing {
                awaitingPlayback = false
                musicAlert = coreError
            } else if playing || !title.isEmpty {
                awaitingPlayback = false
            }
        }
    }

    // MARK: - 锁屏 / 控制中心

    /// 把 Rust 核心的音乐状态接到系统「正在播放」：锁屏卡片 + 远程控制。
    private func configureNowPlaying() {
        let bridge = NowPlayingBridge.shared
        // 先把会话类别设成 .playback（默认 soloAmbient 会在静音键/锁屏时被静音），
        // 真正的激活推迟到第一次播放，避免打断用户正在听的其它 App。
        bridge.prepare()
        bridge.onPlay = { [weak self] in self?.systemResume() }
        bridge.onPause = { [weak self] in self?.systemPause() }
        bridge.onToggle = { [weak self] in self?.toggleMusic() }
        bridge.onNext = { [weak self] in self?.nextTrack() }
        bridge.onPrevious = { [weak self] in self?.prevTrack() }
    }

    private func syncNowPlaying(_ shell: OpaquePointer, title: String, artist: String, playing: Bool) {
        guard !title.isEmpty else {
            NowPlayingBridge.shared.clear()
            return
        }
        NowPlayingBridge.shared.update(
            trackID: musicString(shell, 0),
            title: title,
            artist: artist,
            album: musicString(shell, 3),
            imageURL: musicString(shell, 8),
            duration: Double(da_music_track_duration(shell)),
            position: Double(da_music_position(shell)),
            isPlaying: playing
        )
    }

    /// 锁屏点播放：只恢复已加载的曲目，不计入试用次数。
    private func systemResume() {
        guard let shell, !musicPlaying, musicAvailable, !isMuted else { return }
        da_music_play_pause(shell)
        poll()
    }

    private func systemPause() {
        guard let shell, musicPlaying else { return }
        musicLog("pause by system")
        da_music_play_pause(shell)
        poll()
    }



    private func musicString(_ shell: OpaquePointer, _ field: UInt32) -> String {
        var buffer = [CChar](repeating: 0, count: 512)
        let rc = da_music_track_string(shell, field, &buffer, buffer.count)
        return rc == 0 ? String(cString: buffer) : ""
    }

    private func musicMessage(_ code: UInt32) -> String {
        switch code {
        case 1: return "未配置音乐源"
        case 2: return "曲库暂不可用"
        case 3: return "网络不可用"
        case 4: return "请求过于频繁，稍后再试"
        case 5: return "音频解码失败"
        case 6: return "Jamendo Key 无效，请在设置里检查 Client ID"
        default: return ""
        }
    }
}
// MARK: - 系统「正在播放」

/// 把 Rust 核心播放的音乐暴露给系统：锁屏/控制中心卡片与远程控制。
/// 核心用 miniaudio 直接输出，Swift 这边只负责会话、元数据和命令转发。
@MainActor
final class NowPlayingBridge: NSObject {
    static let shared = NowPlayingBridge()

    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onToggle: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?

    private var sessionConfigured = false
    private var trackID = ""
    private var title = ""
    private var artist = ""
    private var album = ""
    private var imageURL = ""
    private var duration: Double = 0
    private var position: Double = 0
    private var playing = false
    private var wasPlayingBeforeInterruption = false

    private let artworkCache = NSCache<NSString, UIImage>()
    private var artworkTask: URLSessionDataTask?
    private var artworkRequestKey = ""

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleMediaServicesReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleDidEnterBackground(_:)),
            name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleDidBecomeActive(_:)),
            name: UIApplication.didBecomeActiveNotification, object: nil
        )
        setupRemoteCommands()
    }

    // MARK: 会话

    /// 启动时只声明类别，不激活，避免一开 App 就抢占别人的音乐。
    func prepare() {
        guard !sessionConfigured else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            sessionConfigured = true
        } catch {
            NSLog("DAIOS audio session category failed: %@", error.localizedDescription)
        }
    }

    func configureSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // 不用 .mixWithOthers：否则系统不会把本 App 当成 Now Playing，锁屏没有卡片，
            // 且默认 soloAmbient 会在熄屏/静音键时直接静音。
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
            sessionConfigured = true
        } catch {
            NSLog("DAIOS audio session configure failed: %@", error.localizedDescription)
        }
    }

    private func activateSession() {
        guard sessionConfigured else {
            configureSession()
            return
        }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            NSLog("DAIOS audio session activate failed: %@", error.localizedDescription)
        }
    }

    // MARK: 元数据

    func update(
        trackID: String,
        title: String,
        artist: String,
        album: String,
        imageURL: String,
        duration: Double,
        position: Double,
        isPlaying: Bool
    ) {
        if trackID != self.trackID {
            self.trackID = trackID
            artworkRequestKey = ""
        }
        self.title = title
        self.artist = artist
        self.album = album
        self.imageURL = imageURL
        self.duration = duration
        self.position = position.isFinite ? max(0, position) : 0
        if isPlaying && !playing {
            activateSession()
        }
        self.playing = isPlaying
        publish()
    }

    func clear() {
        trackID = ""
        title = ""
        artist = ""
        album = ""
        imageURL = ""
        duration = 0
        position = 0
        playing = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func publish() {
        guard !title.isEmpty else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            MPMediaItemPropertyPlaybackDuration: NSNumber(value: max(0, duration)),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: NSNumber(value: position),
            MPNowPlayingInfoPropertyPlaybackRate: NSNumber(value: playing ? 1.0 : 0.0),
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyExternalContentIdentifier: "jamendo:\(trackID)",
        ]
        if let artwork = artwork() {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        logPublishIfNeeded()
        loadArtworkIfNeeded()
    }

    private var lastLoggedState = ""

    private func logPublishIfNeeded() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["DA_IOS_MUSIC_LOG"] == "1" else { return }
        let signature = "\(trackID)|\(playing)|\(Int(position))"
        guard signature != lastLoggedState else { return }
        lastLoggedState = signature
        let session = AVAudioSession.sharedInstance()
        NSLog(
            "DAIOS nowplaying title=%@ playing=%d category=%@ opts=%lu info=%d rate=%.2f pos=%.1f",
            title, playing ? 1 : 0, session.category.rawValue, session.categoryOptions.rawValue,
            MPNowPlayingInfoCenter.default().nowPlayingInfo == nil ? 0 : 1,
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? -1,
            position
        )
        #endif
    }

    private func artwork() -> MPMediaItemArtwork? {
        guard let image = artworkCache.object(forKey: trackID as NSString) else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func loadArtworkIfNeeded() {
        guard artworkCache.object(forKey: trackID as NSString) == nil,
              artworkRequestKey != trackID,
              let url = URL(string: imageURL) else { return }
        artworkRequestKey = trackID
        artworkTask?.cancel()
        artworkTask = URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let image = UIImage(data: data) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.artworkCache.setObject(image, forKey: self.trackID as NSString)
                self.publish()
            }
        }
        artworkTask?.resume()
    }

    // MARK: 远程控制

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget(self, action: #selector(remotePlay(_:)))
        center.pauseCommand.addTarget(self, action: #selector(remotePause(_:)))
        center.togglePlayPauseCommand.addTarget(self, action: #selector(remoteToggle(_:)))
        center.nextTrackCommand.addTarget(self, action: #selector(remoteNext(_:)))
        center.previousTrackCommand.addTarget(self, action: #selector(remotePrevious(_:)))
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true
        // 核心暂不支持拖动定位，禁用进度拖动，避免锁屏上拖了没反应。
        center.changePlaybackPositionCommand.isEnabled = false
        UIApplication.shared.beginReceivingRemoteControlEvents()
    }

    @objc private func remotePlay(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        onPlay?()
        return .success
    }

    @objc private func remotePause(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        onPause?()
        return .success
    }

    @objc private func remoteToggle(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        onToggle?()
        return .success
    }

    @objc private func remoteNext(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        onNext?()
        return .success
    }

    @objc private func remotePrevious(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        onPrevious?()
        return .success
    }

    // MARK: 系统事件

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            musicLog("interruption began while playing=\(playing ? 1 : 0)")
            wasPlayingBeforeInterruption = playing
            if playing {
                playing = false
                onPause?()
                publish()
            }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(
                rawValue: info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            )
            if wasPlayingBeforeInterruption, options.contains(.shouldResume) {
                wasPlayingBeforeInterruption = false
                activateSession()
                onPlay?()
            } else {
                wasPlayingBeforeInterruption = false
                publish()
            }
        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        // 拔耳机自动暂停，和系统音乐 App 一致。
        if reason == .oldDeviceUnavailable, playing {
            musicLog("route change oldDeviceUnavailable, pausing")
            playing = false
            onPause?()
            publish()
        }
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        sessionConfigured = false
        configureSession()
        publish()
    }

    @objc private func handleDidEnterBackground(_ notification: Notification) {
        if playing { activateSession() }
        publish()
    }

    @objc private func handleDidBecomeActive(_ notification: Notification) {
        UIApplication.shared.beginReceivingRemoteControlEvents()
        publish()
    }
}


/// 只在 DA_IOS_MUSIC_LOG=1 时打印，用来追“谁把音乐停了”。
/// 放在文件级：EnvEngine 和 NowPlayingBridge 都要用。
func musicLog(_ message: String) {
    #if DEBUG
    guard ProcessInfo.processInfo.environment["DA_IOS_MUSIC_LOG"] == "1" else { return }
    NSLog("DAIOS %@", message)
    #endif
}

/// Jamendo Client ID 存 Keychain（与 PeerCodeStore 同一套写法），不落 UserDefaults 明文。
enum JamendoKeyStore {
    private static let service = "com.rongweiwei.docklet.jamendo"
    private static let account = "client-id"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return nil }
        return text
    }

    static func set(_ value: String) {
        let data = Data(value.utf8)
        let status = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            _ = SecItemAdd(q as CFDictionary, nil)
        }
    }

    static func remove() {
        _ = SecItemDelete(query as CFDictionary)
    }
}
