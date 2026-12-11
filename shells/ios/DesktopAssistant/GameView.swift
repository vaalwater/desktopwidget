import SwiftUI
import UIKit

// MARK: - 环形座位

/// 座位上要画的一切（大厅和牌桌共用一份）。
struct SeatDot: Identifiable {
    var seat: Int
    var name: String
    var host: Bool
    var online: Bool
    var alive: Bool = true
    var ready: Bool = false
    var tally: Int = 0
    var revealedRole: String?
    var isAuto: Bool = false
    /// 房间分数；nil 表示这局不计分。
    var credits: Int?
    var id: Int { seat }
}

/// 环形桌：自己在正下方，其余按座位号顺时针铺开。房主恒用金色。
struct SeatRing<Center: View>: View {
    var seats: [SeatDot]
    var mySeat: Int
    var speaking: Int?
    @ViewBuilder var center: () -> Center

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let r = min(max(size * 0.34, 118), 168)
            let dot: CGFloat = size > 380 ? 74 : 62

            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color(hex: 0x243141).opacity(0.92), Color(hex: 0x1B2430).opacity(0.96)],
                            center: .center,
                            startRadius: 8,
                            endRadius: size * 0.42
                        )
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
                    )
                    .frame(width: size * 0.66, height: size * 0.66)

                center()
                    .frame(width: size * 0.56)

                ForEach(Array(seats.enumerated()), id: \.element.id) { _, item in
                    let idx = ((item.seat - mySeat) % max(seats.count, 1) + max(seats.count, 1)) % max(seats.count, 1)
                    let angle = (90.0 + 360.0 * Double(idx) / Double(max(seats.count, 1))) * .pi / 180
                    SeatBadge(
                        dot: item,
                        isSelf: item.seat == mySeat,
                        isSpeaking: speaking == item.seat,
                        size: dot
                    )
                    .position(
                        x: geo.size.width / 2 + r * CGFloat(cos(angle)),
                        y: geo.size.height / 2 + r * CGFloat(sin(angle))
                    )
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

struct SeatBadge: View {
    var dot: SeatDot
    var isSelf: Bool
    var isSpeaking: Bool
    var size: CGFloat

    private var ringColor: Color {
        if dot.host { return Color(hex: 0xE8B34B) }
        if isSelf { return Color(hex: 0x58A6FF) }
        return Color(hex: 0x7C8AA0)
    }

    private var fill: Color {
        if dot.host { return Color(hex: 0xE8B34B).opacity(0.18) }
        if isSelf { return Color(hex: 0x58A6FF).opacity(0.16) }
        return Color.white.opacity(0.07)
    }

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .fill(fill)
                    .overlay(
                        Circle().strokeBorder(ringColor.opacity(dot.alive ? 0.85 : 0.25),
                                              lineWidth: dot.host || isSelf || isSpeaking ? 2 : 1)
                    )
                if !dot.alive {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white.opacity(0.32))
                } else {
                    Text(initial)
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(ringColor)
                }
                if dot.tally > 0 {
                    Text("\(dot.tally)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: 0xFF5C5C), in: Capsule())
                        .offset(x: size * 0.32, y: -size * 0.30)
                }
                if dot.isAuto {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(hex: 0xB98CFF))
                        .offset(x: -size * 0.32, y: -size * 0.30)
                }
            }
            .frame(width: size, height: size)
            .overlay(
                Circle()
                    .strokeBorder(ringColor, lineWidth: isSpeaking ? 3 : 0)
                    .frame(width: size + 8, height: size + 8)
            )

            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(dot.alive ? 0.9 : 0.45))
                .lineLimit(1)
                .frame(maxWidth: size + 26)

            if let credits = dot.credits {
                Text("\(credits)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color(hex: 0xE8B34B))
                    .monospacedDigit()
            }
        }
        .opacity(dot.online ? 1 : 0.55)
    }

    private var initial: String {
        String(dot.name.prefix(1))
    }

    private var label: String {
        var parts: [String] = []
        if dot.host { parts.append("房主") }
        if isSelf { parts.append("我") }
        if dot.revealedRole == "Undercover" { parts.append("卧底") }
        if !parts.isEmpty { return dot.name + "·" + parts.joined(separator: "/") }
        return dot.name
    }
}

// MARK: - 主界面

struct GameRoomView: View {
    @EnvironmentObject private var store: TransferStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var game = GameStore()
    /// 开房后把端口写进发现广播；散房写回 0。
    private var gamePortBinding: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: game.port) { _, port in
                store.setGamePort(port)
            }
            .onChange(of: game.isHost) { _, hosting in
                if !hosting { store.setGamePort(0) }
            }
    }

    @State private var joinCode = ""
    @State private var manualAddress = ""
    @State private var showManual = false
    @State private var pickedSeat: SeatDot?
    @State private var showQuit = false

    private var anim: Animation? {
        PowerMode.saverActive ? nil : .easeInOut(duration: 0.22)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Color(hex: 0x1B2430), Color(hex: 0x0E141B)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                content
                    .padding(.horizontal, 18)
            }
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") {
                        if game.inRoom { showQuit = true } else { dismiss() }
                    }
                    .foregroundStyle(.white)
                }
                if game.inRoom {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("离开") { showQuit = true }
                            .foregroundStyle(Color(hex: 0xFF5C5C))
                    }
                }
            }
            .toolbarBackground(Color(hex: 0x1B2430), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .onAppear {
            game.loadGames(force: true)
            // 第一次进聚会页：还没更新过玩法就自动拉一次，拉完再看有没有新玩法可选。
            Task {
                if await ConfigUpdater.shared.autoCheckIfNeeded() {
                    game.loadGames(force: true)
                }
            }
        }
        .background(gamePortBinding)
        .interactiveDismissDisabled(game.inRoom)
        .alert("离开房间？", isPresented: $showQuit) {
            Button("留下", role: .cancel) {}
            Button("离开", role: .destructive) {
                game.leave()
                dismiss()
            }
        } message: {
            Text(game.isHost ? "房主离开会关掉整间房。" : "局中离开会被托管，直到这局结束。")
        }
        .alert("确认投他？", isPresented: Binding(
            get: { pickedSeat != nil },
            set: { if !$0 { pickedSeat = nil } }
        )) {
            Button("再想想", role: .cancel) { pickedSeat = nil }
            Button("投 \(pickedSeat?.name ?? "")") {
                if let s = pickedSeat { game.vote(s.seat) }
                pickedSeat = nil
            }
        } message: {
            Text("一票定生死，投出去就改不了。")
        }
        .onDisappear { game.leave() }
    }

    private var navTitle: String {
        switch game.mode {
        case .idle: return "局域网聚会"
        case .hosting: return game.playing ? "谁是卧底" : "我的房间"
        case .joined: return game.playing ? "谁是卧底" : "房间 \(game.code)"
        }
    }

    @ViewBuilder
    private var content: some View {
        if game.mode == .idle {
            entry
        } else if let outcome = game.outcome {
            resultView(outcome)
        } else if game.playing, let view = game.view {
            table(view)
        } else {
            lobby
        }
    }

    // MARK: 入口
    @State private var creditsText = ""

    private var entry: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("同一个 Wi-Fi 下，一台设备开房，其他人输房间码进房。")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)

                Button {
                    game.startHosting(name: store.deviceName)
                } label: {
                    entryCard(
                        icon: "person.badge.plus",
                        title: "开一间房",
                        subtitle: "我来洗牌、发词、判输赢"
                    )
                }
                .buttonStyle(.plain)

                joinCard

                if let errors = game.errors {
                    Text(errors)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(hex: 0xFF5C5C))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var scanCandidates: [String] {
        // 优先用对端广播里带的真实端口（房主可能因为 47901 被占换了端口），
        // 老版本没这个字段就当 47901。
        var list = store.snapshot.peers
            .filter { $0.trusted && $0.isOnline }
            .compactMap { peer -> String? in
                guard let ip = peer.address?.split(separator: ":").first else { return nil }
                let port = peer.gamePort > 0 ? peer.gamePort : 47901
                return "\(ip):\(port)"
            }
        if !game.lastHostAddress.isEmpty { list.insert(game.lastHostAddress, at: 0) }
        return list
    }

    private var joinCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.right.circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x58A6FF))
                Text("加入房间")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
            }

            TextField("6 位房间码", text: $joinCode)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .multilineTextAlignment(.center)
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .tracking(6)
                .padding(.vertical, 14)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                .foregroundStyle(.white)
                .onChange(of: joinCode) { _, value in
                    let digits = value.filter(\.isNumber).prefix(6)
                    if digits != value { joinCode = String(digits) }
                }

            Button {
                game.join(code: joinCode, name: store.deviceName, candidates: scanCandidates)
            } label: {
                HStack(spacing: 8) {
                    if game.joining {
                        ProgressView().tint(.white).scaleEffect(0.8)
                        Text("正在找房间…")
                    } else {
                        Text("加入")
                    }
                }
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    Color(hex: 0x58A6FF).opacity(joinCode.count == 6 && !game.joining ? 0.92 : 0.3),
                    in: RoundedRectangle(cornerRadius: 14)
                )
            }
            .buttonStyle(.plain)
            .disabled(joinCode.count != 6 || game.joining)

            Text(showManual ? "填房主屏幕上显示的地址" : "同一 Wi-Fi 下自动找开着这个房间的设备，不用选设备")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))

            if showManual {
                TextField("房主地址，如 192.168.1.7:47901", text: $manualAddress)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(12)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.white)
                Button("用地址连接") {
                    game.join(address: manualAddress, code: joinCode, name: store.deviceName)
                }
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Color(hex: 0x58A6FF).opacity(0.85), in: Capsule())
                .foregroundStyle(.white)
                .disabled(joinCode.count != 6 || manualAddress.isEmpty)
            }

            HStack {
                Button(showManual ? "收起手动地址" : "手动填地址") {
                    withAnimation(anim) { showManual.toggle() }
                }
                .font(.system(size: 12))
                .foregroundStyle(Color(hex: 0x58A6FF))
                Spacer()
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    /// 房主换玩法。列表来自内核内置表，切换后整房同步（客户端只读）。
    private var gamePicker: some View {
        let current = game.game
        return Menu {
            ForEach(game.games) { item in
                Button {
                    game.selectGame(item.id)
                } label: {
                    Text(item.playable ? item.name : "\(item.name)（开发中）")
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.stack.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(hex: 0xE8B34B))
                VStack(alignment: .leading, spacing: 2) {
                    Text(current?.name ?? "选个玩法")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(current?.subtitle ?? "")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.5))
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.4))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    /// 一款玩法都还没下载：别让人对着一个点不动的开始按钮猜。
    private var emptyGamesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("还没有下载任何玩法")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
            Text("玩法从服务端下发，不随 App 一起安装。到「通用设置 → 玩法配置」检查更新后再开。")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    /// 玩法说明：一句话 + 步骤 + 提醒。折叠起来只占一行，展开才铺开。
    @ViewBuilder
    private var gameIntro: some View {
        if let info = game.game, !info.oneLine.isEmpty {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(info.steps.enumerated()), id: \.offset) { idx, step in
                        HStack(alignment: .top, spacing: 8) {
                            Text("\(idx + 1).")
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .foregroundStyle(Color(hex: 0xE8B34B))
                                .frame(width: 16, alignment: .leading)
                            Text(step)
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.8))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if !info.tips.isEmpty {
                        Divider().overlay(Color.white.opacity(0.1))
                        ForEach(Array(info.tips.enumerated()), id: \.offset) { _, tip in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.circle")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.45))
                                Text(tip)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(.top, 6)
            } label: {
                HStack(spacing: 6) {
                    Text(info.oneLine)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .tint(.white.opacity(0.6))
        }
    }

    /// 分数池：0 表示按玩法默认（卧底是每人 30 分）。开局后平分，散桌清零。
    /// 分数池：房主直接在房里填，留空=不计分。客人只读。
    private func creditsField(players: Int) -> some View {
        let total = game.roomTotal
        let isOff = total < 0
        return HStack(spacing: 8) {
            Image(systemName: isOff ? "minus.circle" : "circle.hexagongrid.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isOff ? Color.white.opacity(0.4) : Color(hex: 0xE8B34B))
            if game.isHost {
                TextField("总分数，留空=不计分", text: $creditsText)
                    .keyboardType(.numberPad)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .onAppear { creditsText = total > 0 ? String(total) : "" }
                    .onChange(of: creditsText) { _, text in
                        let n = Int(text.trimmingCharacters(in: .whitespaces)) ?? 0
                        game.setRoomTotal(n > 0 ? n : -1)
                    }
                if !isOff {
                    Text("每人约 \(total / max(players, 1))")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }
            } else {
                Text(isOff ? "这局不计分" : "分数池 · 共 \(total)（每人约 \(total / max(players, 1))）")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
    }

    private func entryCard(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color(hex: 0xE8B34B))
                .frame(width: 44, height: 44)
                .background(Color(hex: 0xE8B34B).opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.35))
        }
        .padding(16)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    // MARK: 大厅

    private var lobby: some View {
        let dots = game.seats.isEmpty
            ? (game.isHost ? [SeatDot(seat: 0, name: store.deviceName, host: true, online: true, ready: true)] : [])
            : game.seats.map {
                SeatDot(seat: $0.seat, name: $0.name, host: $0.host, online: $0.online,
                        ready: $0.ready, isAuto: $0.auto)
            }

        return VStack(spacing: 14) {
            if game.isHost {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("房间码")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                        Text(game.code)
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .foregroundStyle(Color(hex: 0xE8B34B))
                            .monospacedDigit()
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("地址")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                        Text(game.hostAddress)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding(14)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
            }

            SeatRing(seats: dots, mySeat: game.mySeat, speaking: nil) {
                VStack(spacing: 6) {
                    Text(game.isHost ? "等人进来" : "已进房")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                    Text("\(dots.count)/8")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("至少 3 人开局")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .frame(maxHeight: .infinity)

            gameIntro

            if game.isHost, game.games.isEmpty {
                emptyGamesCard
            }

            if game.isHost, !game.games.isEmpty {
                gamePicker
                creditsField(players: dots.count)
                if let info = game.game, !info.playable {
                    Text("\(info.name)还在开发中，先玩能开的那一款")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(hex: 0xE8B34B))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                primaryButton(title: "开始聚会", enabled: canStart) {
                    game.startGame()
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "hourglass")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.4))
                    Text("已进房 · 等人到齐，房主点开始")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.6))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
            }

            if let errors = game.errors {
                Text(errors)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(hex: 0xFF5C5C))
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 12)
        .onChange(of: game.errors) { _, _ in
            Task {
                try? await Task.sleep(nanoseconds: 2_600_000_000)
                game.clearErrors()
            }
        }
    }

    private var canStart: Bool {
        let n = game.seats.count
        guard game.game?.playable ?? true else { return false }
        // 面对面局不设"准备"这一步：人够了就能开。
        return n >= 3
    }

    // MARK: 牌桌

    private func table(_ view: GameView) -> some View {
        let dots = view.seats.map { s in
            SeatDot(seat: s.seat, name: s.name, host: s.host, online: s.online, alive: s.alive,
                    tally: view.tally[s.seat] ?? 0,
                    revealedRole: view.revealed[s.seat],
                    credits: view.credits.indices.contains(s.seat) ? view.credits[s.seat] : nil)
        }
        let myTurn = view.phase.speaker == view.seat
        let votable = view.phase.kind == "vote" && !view.me.voted && view.alive.contains(view.seat)

        return VStack(spacing: 10) {
            HStack {
                Text("第 \(view.round) 轮")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                Spacer()
                Text(phaseTitle(view))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(phaseColor(view))
            }
            .padding(.horizontal, 4)

            SeatRing(seats: dots, mySeat: view.seat, speaking: view.phase.speaker) {
                centerPanel(view)
            }
            .frame(maxHeight: .infinity)

            bottomBar(view, votable: votable, myTurn: myTurn)
        }
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func centerPanel(_ view: GameView) -> some View {
        VStack(spacing: 8) {
            switch view.phase.kind {
            case "reveal":
                Text(view.me.seen ? "词已记住" : "你的词")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                Text(view.me.word ?? "—")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                if view.me.seen {
                    Text("等其他人看词")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }
            case "vote":
                Text("投票中")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                Text("\(view.phase.votesIn)/\(view.phase.aliveCount)")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                if view.phase.revote {
                    Text("平票重投")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(hex: 0xFF5C5C))
                } else {
                    Text(view.me.voted ? "已投出" : "点座位投票")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }
            default:
                Text("描述")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                if let sp = view.phase.speaker {
                    let name = view.seats.first { $0.seat == sp }?.name ?? "?"
                    Text(sp == view.seat ? "轮到你" : name)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(sp == view.seat ? Color(hex: 0x58A6FF) : .white)
                }
                Text("\(view.phase.aliveCount) 人存活")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
    }

    private func bottomBar(_ view: GameView, votable: Bool, myTurn: Bool) -> some View {
        VStack(spacing: 8) {
            switch view.phase.kind {
            case "reveal":
                primaryButton(title: view.me.seen ? "已看词" : "我记住了",
                              enabled: !view.me.seen) {
                    game.markSeen()
                }
            case "speak":
                if myTurn {
                    primaryButton(title: "说完了", enabled: true) {
                        game.finishSpeaking()
                    }
                    Text("说完点一下，下一位接着描述")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                } else {
                    Text("听 \(view.seats.first { $0.seat == view.phase.speaker }?.name ?? "别人") 描述")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.7))
                }
            case "vote":
                if view.me.voted {
                    Text("已投票，等其他人")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.7))
                } else if !view.alive.contains(view.seat) {
                    Text("你已出局，看戏")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.5))
                } else {
                    // 手动列出可投对象，避免点小了打不中。
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(view.seats.filter { $0.alive && $0.seat != view.seat }) { s in
                                Button {
                                    pickedSeat = SeatDot(seat: s.seat, name: s.name, host: s.host,
                                                         online: s.online)
                                } label: {
                                    Text(s.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 9)
                                        .background(Color(hex: 0x58A6FF).opacity(0.22), in: Capsule())
                                        .overlay(Capsule().strokeBorder(Color(hex: 0x58A6FF).opacity(0.5), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                    .frame(height: 40)
                }
            default:
                EmptyView()
            }

            if let notice = game.notice {
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func phaseTitle(_ v: GameView) -> String {
        switch v.phase.kind {
        case "reveal": return "看词"
        case "speak": return "轮流描述"
        case "vote": return v.phase.revote ? "平票重投" : "投票"
        default: return "结算"
        }
    }

    private func phaseColor(_ v: GameView) -> Color {
        switch v.phase.kind {
        case "vote": return Color(hex: 0xFF5C5C)
        case "speak": return Color(hex: 0x3DDC97)
        default: return Color(hex: 0x58A6FF)
        }
    }

    // MARK: 结算

    private func resultView(_ outcome: GameOutcome) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Text(outcome.title)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(outcome.winner == "Undercover" ? Color(hex: 0xB98CFF) : Color(hex: 0x3DDC97))
            Text("平民词「\(outcome.pairA)」· 卧底词「\(outcome.pairB)」")
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            Text("共 \(outcome.rounds) 轮 · 平民 \(outcome.civilians) 人 · 卧底 \(outcome.undercovers) 人")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.5))

            if !outcome.deltas.isEmpty {
                Text(outcome.deltaLine)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
            }

            if game.isHost {
                primaryButton(title: "再来一局", enabled: true) {
                    game.restart()
                }
            } else {
                Text("等房主再开一局")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
        }
        .padding(20)
    }

    // MARK: 小件

    private func primaryButton(title: String, enabled: Bool, tint: Color = Color(hex: 0x58A6FF),
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(tint.opacity(enabled ? 0.92 : 0.28), in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

extension Color {
    /// 0xRRGGBB 十六进制，和设计稿里的色值一一对应。
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}
