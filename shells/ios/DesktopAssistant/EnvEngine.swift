import Foundation
import UIKit

/// 环境页的「大脑」：持有 C 侧 DaShell，把天气、环境音效和 Jamendo 音乐接到 SwiftUI。
/// 场景本身由 SceneShellView 渲染，这里只做状态与控制，不碰 Metal。
@MainActor
final class EnvEngine: ObservableObject {
    static let shared = EnvEngine()

    @Published private(set) var attached = false
    @Published private(set) var weatherText = "天气 —"
    @Published private(set) var weatherDetail = ""
    @Published private(set) var weatherIcon = "cloud"
    @Published private(set) var temperature = "--"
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
    static let jamendoTrialLimit = 10
    var musicAvailable: Bool { musicEnabled && musicConfigured }
    var jamendoTrialRemaining: Int { max(0, Self.jamendoTrialLimit - jamendoTrialCalls) }
    var jamendoTrialExhausted: Bool { usingTrialKey && jamendoTrialCalls >= Self.jamendoTrialLimit }
    @Published var ambienceVolume: Double = 0.35
    @Published private(set) var musicPlaying = false
    @Published private(set) var musicBusy = false
    @Published private(set) var trackTitle = ""
    @Published private(set) var trackArtist = ""
    @Published private(set) var musicError = ""
    @Published var musicVolume: Double = 0.6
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
    var onSceneActiveChange: ((Bool) -> Void)?
    var sceneActive: Bool { tabActive && overlays.isEmpty }

    func setTabActive(_ active: Bool) {
        guard tabActive != active else { return }
        tabActive = active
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
        let savedKey = (defaults.string(forKey: "daJamendoClientID") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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

        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        if let pollTimer { RunLoop.main.add(pollTimer, forMode: .common) }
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
            weatherIcon = "location"
            temperature = "--"
        case .denied, .unauthorized:
            weatherText = "天气 —"
            weatherDetail = "允许定位后显示实时天气"
            weatherIcon = "cloud"
            temperature = "--"
        case .ready:
            guard let now = service.now else {
                weatherText = "天气 —"
                weatherDetail = service.lastError ?? "暂时取不到天气"
                weatherIcon = "cloud"
                temperature = "--"
                return
            }
            let text = weatherConditionText(code: now.code, windKmh: now.wind)
            weatherText = text
            weatherIcon = weatherIconName(code: now.code, windKmh: now.wind)
            temperature = "\(Int(now.temp.rounded()))°"
            weatherDetail = placeName.isEmpty ? "实时天气" : placeName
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

    /// 设置页保存 Jamendo Client ID：写 UserDefaults + 环境变量，并热更新 C 侧客户端。
    /// 留空则回到内置试听 Key；填自己的 Key 后不再计试用次数。
    func setJamendoClientID(_ raw: String) {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let builtInKey = Self.builtInJamendoKey()
        let activeKey = key.isEmpty ? builtInKey : key
        UserDefaults.standard.set(key, forKey: "daJamendoClientID")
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
        }
        if musicEnabled { musicError = "" }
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

    func toggleMusic() {
        guard let shell, musicAvailable else { return }
        if !musicPlaying && !beginJamendoCall() { return }
        if !musicPlaying && !isMuted && ambienceVolume > 0 {
            // 和桌面版一致：音乐开始后背景音效让位。
            ambienceVolume = 0
            UserDefaults.standard.set(0.0, forKey: "daAmbienceVolume")
            da_shell_set_ambience_volume(shell, 0)
        }
        da_music_play_pause(shell)
        poll()
    }

    func nextTrack() {
        guard let shell, beginJamendoCall() else { return }
        da_music_next(shell)
        poll()
    }

    func prevTrack() {
        guard let shell, beginJamendoCall() else { return }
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
        guard let shell else { return }
        let state = da_music_state(shell)
        let playing = da_music_playing(shell)
        // @Published 即使赋同值也会触发整棵 SwiftUI 树重算；轮询先比较再写。
        if musicPlaying != playing { musicPlaying = playing }
        let busy = state == 1
        if musicBusy != busy { musicBusy = busy }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DA_IOS_MUSIC_LOG"] == "1" {
            NSLog("DAIOS music state=%u playing=%d title=%@", state, playing ? 1 : 0, trackTitle)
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