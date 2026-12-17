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
    /// 头像上挂的小标签（斗地主的「地主」）。
    var tag: String?
    /// 出牌类玩法里手上还剩几张；nil 表示这个玩法不显示张数。
    var count: Int?
    /// 房间分数；nil 表示这局不计分。
    var credits: Int?
    /// 出牌类玩法剩最后一张：座位上挂个蹦跶的 UNO 标。
    var uno: Bool = false
    /// 暂时离桌（暂停），头像上挂个暂停标。
    var paused: Bool = false
    var id: Int { seat }
}

/// 一次积分转移：从输家座位飞到赢家座位。
struct CreditTransfer: Identifiable, Equatable {
    var from: Int
    var to: Int
    var amount: Int
    var id: String { "\(from)-\(to)-\(amount)" }
}

/// 棋盘上的一个格子（点选/瞄准都用它）。
struct BoardCell: Hashable {
    var r: Int
    var c: Int
}

/// 环形桌：自己在正下方，其余按座位号顺时针铺开。房主恒用金色。
struct SeatRing<Center: View>: View {
    var seats: [SeatDot]
    var mySeat: Int
    var speaking: Int?
    /// 点座位；房主用它点名发言人，其余场景不传。
    var onTap: ((SeatDot) -> Void)?
    /// 刚揭晓的票，画成带箭头的弧线，并顶住头像避免压字。
    var ballots: [Vote] = []
    /// 结算时飞的分：金额小牌从输家飘到赢家。
    var transfers: [CreditTransfer] = []
    /// 刚更新完余额的座位，积分闪一下。
    var flashSeats: Set<Int> = []
    /// 是否公开票数（投票揭晓后、结算页为 true）。
    var showTally: Bool = false
    @ViewBuilder var center: () -> Center

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let r = min(max(size * 0.34, 76), 168)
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

                if !ballots.isEmpty {
                    VoteArrows(
                        ballots: ballots,
                        seats: seats,
                        mySeat: mySeat,
                        center: CGPoint(x: geo.size.width / 2, y: geo.size.height / 2),
                        radius: r,
                        dotSize: dot
                    )
                    .allowsHitTesting(false)
                }

                center()
                    .frame(width: size * 0.56)

                // 结算动画：金额小牌从输家座位飘向赢家座位。
                ForEach(transfers) { t in
                    if let p1 = seatPoint(t.from, geo: geo, radius: r),
                       let p2 = seatPoint(t.to, geo: geo, radius: r) {
                        FlyingCoin(amount: t.amount, from: p1, to: p2)
                            .allowsHitTesting(false)
                    }
                }

                ForEach(Array(seats.enumerated()), id: \.element.id) { _, item in
                    let idx = ((item.seat - mySeat) % max(seats.count, 1) + max(seats.count, 1)) % max(seats.count, 1)
                    let angle = (90.0 + 360.0 * Double(idx) / Double(max(seats.count, 1))) * .pi / 180
                    SeatBadge(
                        dot: item,
                        isSelf: item.seat == mySeat,
                        isSpeaking: speaking == item.seat,
                        size: dot,
                        flash: flashSeats.contains(item.seat),
                        showTally: showTally
                    )
                    .position(
                        x: geo.size.width / 2 + r * CGFloat(cos(angle)),
                        y: geo.size.height / 2 + r * CGFloat(sin(angle))
                    )
                    .onTapGesture { onTap?(item) }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// 座位在环形桌里的坐标（与头像摆放公式一致）。
    private func seatPoint(_ seat: Int, geo: GeometryProxy, radius: CGFloat) -> CGPoint? {
        guard let item = seats.first(where: { $0.seat == seat }) else { return nil }
        let n = max(seats.count, 1)
        let idx = ((item.seat - mySeat) % n + n) % n
        let angle = (90.0 + 360.0 * Double(idx) / Double(n)) * .pi / 180
        return CGPoint(
            x: geo.size.width / 2 + radius * CGFloat(cos(angle)),
            y: geo.size.height / 2 + radius * CGFloat(sin(angle))
        )
    }
}

/// 飞出去的一笔分：小金色胶囊沿弧线飘到对方座位。
struct FlyingCoin: View {
    var amount: Int
    var from: CGPoint
    var to: CGPoint

    @State private var p: CGFloat = 0
    @State private var visible = true

    var body: some View {
        Text(amount > 0 ? "+\(amount)" : "\(amount)")
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(Color(hex: 0x0E141B))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color(hex: 0xE8B34B), in: Capsule())
            .shadow(color: Color(hex: 0xE8B34B).opacity(0.45), radius: 4)
            .position(
                x: from.x + (to.x - from.x) * p,
                y: from.y + (to.y - from.y) * p - sin(p * .pi) * 22
            )
            .opacity(visible ? 1 : 0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.72)) { p = 1 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.76) {
                    withAnimation(.easeOut(duration: 0.12)) { visible = false }
                }
            }
    }
}

/// 桌面上的投票箭头：从投票人弧向被投人，箭头贴着头像外侧。
struct VoteArrows: View {
    var ballots: [Vote]
    var seats: [SeatDot]
    var mySeat: Int
    var center: CGPoint
    var radius: CGFloat
    var dotSize: CGFloat

    var body: some View {
        Canvas { ctx, _ in
            for b in ballots where b.from != b.to {
                guard let p1 = point(b.from), let p2 = point(b.to) else { continue }
                let dx = p2.x - p1.x
                let dy = p2.y - p1.y
                let len = max((dx * dx + dy * dy).squareRoot(), 1)
                let ux = dx / len
                let uy = dy / len

                let start = CGPoint(x: p1.x + ux * dotSize * 0.52, y: p1.y + uy * dotSize * 0.52)
                let tip = CGPoint(x: p2.x - ux * dotSize * 0.58, y: p2.y - uy * dotSize * 0.58)

                // 往桌心方向弯一下，避免多条线在头像旁糊成一团。
                let mid = CGPoint(x: (start.x + tip.x) / 2, y: (start.y + tip.y) / 2)
                let ctrl = CGPoint(
                    x: mid.x + (center.x - mid.x) * 0.26,
                    y: mid.y + (center.y - mid.y) * 0.26
                )

                var path = Path()
                path.move(to: start)
                path.addQuadCurve(to: tip, control: ctrl)
                ctx.stroke(
                    path,
                    with: .color(Color(hex: 0xFF8A8A).opacity(0.75)),
                    style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
                )

                // 箭头方向取终点切线
                var tx = tip.x - ctrl.x
                var ty = tip.y - ctrl.y
                let tl = max((tx * tx + ty * ty).squareRoot(), 1)
                tx /= tl
                ty /= tl
                let wing: CGFloat = 8
                let spread = CGFloat(24 * Double.pi / 180)
                for sign in [CGFloat(1), CGFloat(-1)] {
                    let c = cos(spread * sign)
                    let s = sin(spread * sign)
                    let wx = tip.x - (tx * c - ty * s) * wing
                    let wy = tip.y - (tx * s + ty * c) * wing
                    var head = Path()
                    head.move(to: tip)
                    head.addLine(to: CGPoint(x: wx, y: wy))
                    ctx.stroke(
                        head,
                        with: .color(Color(hex: 0xFF8A8A).opacity(0.9)),
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
                    )
                }
            }
        }
    }

    private func point(_ seat: Int) -> CGPoint? {
        guard let item = seats.first(where: { $0.seat == seat }) else { return nil }
        let n = max(seats.count, 1)
        let idx = ((item.seat - mySeat) % n + n) % n
        let angle = (90.0 + 360.0 * Double(idx) / Double(n)) * .pi / 180
        return CGPoint(
            x: center.x + radius * CGFloat(cos(angle)),
            y: center.y + radius * CGFloat(sin(angle))
        )
    }
}

/// 剩最后一张牌时座位上方那枚会呼吸的 UNO 标。
struct UnoBadge: View {
    @State private var pulse = false

    var body: some View {
        Text("UNO!")
            .font(.system(size: 9, weight: .heavy, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color(hex: 0xE15454)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.4), lineWidth: 1))
            .scaleEffect(pulse ? 1.10 : 0.94)
            .shadow(color: Color(hex: 0xE15454).opacity(pulse ? 0.75 : 0.2), radius: pulse ? 9 : 2)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.62).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}

struct SeatBadge: View {
    var dot: SeatDot
    var isSelf: Bool
    var isSpeaking: Bool
    var size: CGFloat
    /// 刚结算完余额：数字弹一下。
    var flash: Bool = false
    /// 本阶段是否公开票数（投票揭晓后、结算页为 true）。
    var showTally: Bool = false

    private var ringColor: Color {
        // 正在说话的人统一用红色，比"我是谁/谁是房主"更醒目。
        if isSpeaking { return Color(hex: 0xFF5C5C) }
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
                if dot.paused || !dot.online {
                    Circle().fill(Color(hex: 0x0E141B).opacity(0.45))
                }
                if !dot.alive {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white.opacity(0.32))
                } else {
                    Text(avatar)
                        .font(.system(size: 26))
                }
                if showsTally {
                    Text("\(dot.tally)")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .frame(minWidth: 20, minHeight: 20)
                        .background(
                            Circle().fill(dot.tally > 0 ? Color(hex: 0xFF5C5C) : Color(hex: 0x3A4757))
                        )
                        .overlay(Circle().strokeBorder(Color(hex: 0x0E141B), lineWidth: 1.5))
                        .offset(x: size * 0.34, y: size * 0.28)
                }
                if dot.paused {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Color(hex: 0xE8B34B))
                        .background(Circle().fill(Color(hex: 0x0E141B)))
                        .offset(x: -size * 0.32, y: -size * 0.30)
                } else if dot.isAuto {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(hex: 0xB98CFF))
                        .offset(x: -size * 0.32, y: -size * 0.30)
                }
                if let tag = dot.tag, dot.alive {
                    Text(tag)
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(Color(hex: 0x0E141B))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: 0xE8B34B), in: Capsule())
                        .offset(y: size * 0.36)
                        .allowsHitTesting(false)
                }
                if dot.uno && dot.alive {
                    UnoBadge()
                        .offset(y: -size * 0.56)
                        .allowsHitTesting(false)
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

            if let count = dot.count {
                Text("🂠 \(count)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
            }

            if let credits = dot.credits {
                Text("\(credits)")
                    .font(.system(size: flash ? 15 : 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(flash ? Color.white : Color(hex: 0xE8B34B))
                    .monospacedDigit()
                    .padding(.horizontal, flash ? 6 : 0)
                    .background(
                        Capsule().fill(flash ? Color(hex: 0xE8B34B).opacity(0.85) : .clear)
                    )
                    .scaleEffect(flash ? 1.12 : 1)
                    .animation(.spring(response: 0.28, dampingFraction: 0.55), value: flash)
            }
        }
        .opacity(dot.online ? 1 : 0.55)
    }

    /// 有没有公开的票：由上层通过 `dot.tally` 之外的信息决定，
    /// 这里用 `showTally` 这个显式开关，避免常态显示一排 0。
    private var showsTally: Bool { showTally }

    /// 按座位取头像：座位唯一，所以一桌人不会撞脸，各端看到的同一个人也一致。
    private var avatar: String {
        let pool = ["🦊", "🐼", "🐨", "🐯", "🦁", "🐸", "🐙", "🦉", "🐷", "🐵", "🐰", "🐻"]
        return pool[dot.seat % pool.count]
    }

    private var label: String {
        var parts: [String] = []
        if dot.host { parts.append("房主") }
        if isSelf { parts.append("我") }
        switch dot.revealedRole?.lowercased() {
        case "undercover": parts.append("卧底")
        case "blank": parts.append("白板")
        default: break
        }
        if !parts.isEmpty { return dot.name + "·" + parts.joined(separator: "/") }
        return dot.name
    }
}

// MARK: - 主界面

struct GameRoomView: View {
    @EnvironmentObject private var store: TransferStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var game = GameStore.shared
    @ObservedObject private var net = NetworkStatus.shared
    @ObservedObject private var direct = DirectLink.shared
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
    /// 房主点名：点了谁的头像。
    @State private var pickedSpeaker: SeatDot?
    @State private var showQuit = false
    /// 两个数字输入框各自一个焦点，共用 Bool 会让键盘在两者间切换时收不起来。
    private enum CreditField: Hashable { case purse, stake }
    @FocusState private var creditFocus: CreditField?
    /// 结算动画：余额是否已切到新值、小费牌在飞、哪些座位在闪。
    @State private var settleBalanceNew = false
    @State private var settleFlying = false
    @State private var settleFlash: Set<Int> = []
    /// 棋盘类：正在看哪块盘（开炮期可以在对手海域/我的海域之间切）。
    @State private var boardOwn = false
    /// 棋盘类布阵：选中的船、方向、待确认的落点。
    @State private var boardShip: String?
    @State private var boardRot = 0
    @State private var boardAim: BoardCell?
    /// 结算时余额闪一下。
    @State private var boardFlash = false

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

                // 键盘弹出时垫一层透明感应区：点任何空白处都能收键盘，
                // 而输入框、按钮仍先拿到自己的点击。
                if creditFocus != nil {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { creditFocus = nil }
                }

                content
                    .padding(.horizontal, 18)
                    .overlay(alignment: .top) {
                        if game.isPaused {
                            HStack(spacing: 6) {
                                Image(systemName: "pause.circle.fill")
                                Text(pausedText)
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color(hex: 0x2A3646), in: Capsule())
                            .padding(.top, 4)
                        }
                    }
                    .overlay(alignment: .top) {
                        if let notice = game.notice {
                            Text(notice)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color(hex: 0x8C3A3A), in: Capsule())
                                .padding(.top, 4)
                                .transition(.move(edge: .top).combined(with: .opacity))
                                .task(id: notice) {
                                    try? await Task.sleep(nanoseconds: 2_400_000_000)
                                    game.clearNotice()
                                }
                        }
                    }
                    .animation(.easeOut(duration: 0.18), value: game.notice)
            }
            // 房间没了这种事得看得见：顶部弹出、深红底、自己会走。
            .overlay(alignment: .top) {
                if let err = game.errors {
                    HStack(spacing: 9) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 15, weight: .semibold))
                        Text(err)
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 13)
                    .background(Color(hex: 0xB3261E), in: Capsule())
                    .shadow(color: .black.opacity(0.45), radius: 16, y: 8)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: err) {
                        try? await Task.sleep(nanoseconds: 2_800_000_000)
                        game.clearErrors()
                    }
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.82), value: game.errors)
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Button("上一个") { creditFocus = .purse }
                        .disabled(creditFocus == .purse)
                    Button("下一个") { creditFocus = .stake }
                        .disabled(creditFocus == .stake)
                    Spacer()
                    Button("完成") { creditFocus = nil }
                        .fontWeight(.semibold)
                }
                ToolbarItem(placement: .topBarLeading) {
                    if game.inRoom {
                        // 暂时离开牌桌：界面收起来、计时一起停，从网邻那条「牌桌」回来。
                        Button("暂停") { pauseAway() }
                            .foregroundStyle(.white)
                    } else {
                        Button("关闭") { dismiss() }
                            .foregroundStyle(.white)
                    }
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
            // 房间里一直常亮：等人、看牌桌都别熄屏。
            KeepAwake.setInGame(true)
            // 从「牌桌」条回来的：把自己从暂停里摘出来，计时接着走。
            if game.inRoom, game.iPaused || game.pausedSeats.contains(game.mySeat) {
                game.setPaused(false)
            }
            game.loadGames(force: true)
            game.refreshResumable()
            // 从聊天里的邀请消息点进来的：直接按房间码/地址加入。
            if let pending = PartyRouter.shared.takePendingJoin() {
                if let addr = pending.address, !addr.isEmpty {
                    game.join(address: addr, code: pending.code, name: store.deviceName, peerIDs: scanPeerIDs)
                } else {
                    game.join(code: pending.code, name: store.deviceName, candidates: scanCandidates, peerIDs: scanPeerIDs)
                }
            }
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
        .confirmationDialog(
            pickedSpeaker.map { "\($0.name)" } ?? "发言人",
            isPresented: Binding(
                get: { pickedSpeaker != nil },
                set: { if !$0 { pickedSpeaker = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let dot = pickedSpeaker {
                Button("让 \(dot.name) 接着说") {
                    game.setSpeaker(dot.seat)
                    pickedSpeaker = nil
                }
            }
            if let sp = game.view?.phase.speaker, sp != game.mySeat {
                Button("结束当前发言") {
                    game.endSpeaker()
                    pickedSpeaker = nil
                }
            }
            Button("取消", role: .cancel) { pickedSpeaker = nil }
        }
        .sheet(isPresented: $showInvite) {
            inviteSheet
                .presentationDetents([.medium, .large])
                .presentationBackground(Color(hex: 0x1B2430))
        }
        .overlay(alignment: .bottom) {
            if let inviteNotice {
                Text(inviteNotice)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(hex: 0x2A3646), in: Capsule())
                    .padding(.bottom, 90)
                    .transition(.opacity)
            }
        }
        .onDisappear {
            // 只关界面，不动房间：房间活在 GameStore.shared 里，回来接着看。
            KeepAwake.setInGame(false)
        }
    }

    /// 暂停提示文案：谁挂着说清楚，别让人以为卡了。
    private var pausedText: String {
        let names = game.pausedSeats.compactMap { seat in
            game.seats.first(where: { $0.seat == seat })?.name
        }
        let who = names.isEmpty ? "有人" : names.joined(separator: "、")
        return "\(who) 暂停了 · 计时已停"
    }

    /// 暂停并收起界面：告诉房里其他人我挂了，计时停住，人还能去看消息。
    private func pauseAway() {
        if game.inRoom { game.setPaused(true) }
        dismiss()
    }

    private var navTitle: String {
        switch game.mode {
        case .idle: return "局域网聚会"
        case .hosting: return game.playing ? (game.game?.name ?? "聚会") : "我的房间"
        case .joined: return game.playing ? (game.game?.name ?? "聚会") : "房间 \(game.code)"
        }
    }

    @ViewBuilder
    private var content: some View {
        if game.mode == .idle {
            entry
        } else if let c = game.chain {
            chainTable(c)
        } else if let h = game.holdem {
            holdemTable(h)
        } else if let b = game.board {
            boardTable(b)
        } else if let d = game.ddz {
            ddzTable(d)
        } else if let shed = game.shed {
            unoTable(shed)
        } else if let outcome = game.outcome {
            if game.view != nil {
                settlement(outcome)
            } else {
                resultView(outcome)
            }
        } else if game.playing, let view = game.view {
            table(view)
        } else {
            lobby
        }
    }

    // MARK: 入口
    @State private var creditsText = ""
    @State private var showInvite = false
    @State private var inviteNotice: String?
    @State private var purseText = ""

    private var entry: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("同一个 Wi-Fi 下，一台设备开房，其他人输房间码进房。")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)

                Button {
                    game.startHosting(name: store.deviceName, directOnly: directOnlyNow)
                } label: {
                    entryCard(
                        icon: "person.badge.plus",
                        title: "开一间房",
                        subtitle: "我来洗牌、发词、判输赢"
                    )
                }
                .buttonStyle(.plain)

                if !game.resumableCode.isEmpty {
                    resumeCard
                }

                joinCard

                Spacer(minLength: 0)
            }
        }
    }

    // MARK: 继续上一局（可左滑删除）
    @State private var resumeDrag: CGFloat = 0
    @State private var resumeWidth: CGFloat = 320
    @State private var resumeOpen = false
    @State private var resumeDragStart: CGFloat?

    private let resumeReveal: CGFloat = 96

    private var resumeCard: some View {
        ZStack(alignment: .trailing) {
            // 滑开后露出的删除按钮：要再点一下才真的删
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    resumeDrag = -resumeWidth
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    game.discardResumable()
                    resumeDrag = 0
                    resumeOpen = false
                }
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "trash").font(.system(size: 17, weight: .semibold))
                    Text("删除").font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(width: resumeReveal - 6, height: 78)
                .background(Color(hex: 0xFF5C5C))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .opacity(resumeDrag < -4 ? 1 : 0)
            .allowsHitTesting(resumeDrag < -4)

            entryCard(
                icon: "arrow.clockwise.circle",
                title: "继续上一局 · \(game.resumableCode)",
                subtitle: "接着打上次那局；左滑可以删除"
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .onTapGesture {
                if resumeOpen {
                    snapResume(open: false)
                } else {
                    game.resumeRoom(name: store.deviceName)
                }
            }
            .background {
                GeometryReader { geo in
                    Color.clear.onAppear { resumeWidth = geo.size.width }
                }
            }
            .offset(x: resumeDrag)
            .highPriorityGesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { v in
                        // 只认横向手势，竖着划交给外层滚动
                        guard abs(v.translation.width) > abs(v.translation.height) else { return }
                        if resumeDragStart == nil {
                            resumeDragStart = resumeOpen ? -resumeReveal : 0
                        }
                        let start = resumeDragStart ?? 0
                        resumeDrag = min(0, max(-resumeWidth, start + v.translation.width))
                    }
                    .onEnded { v in
                        let start = resumeDragStart ?? 0
                        resumeDragStart = nil
                        let moved = start + v.translation.width
                        let open = moved < -resumeReveal * 0.5
                            || (v.translation.width < -30 && v.predictedEndTranslation.width < -resumeReveal)
                        snapResume(open: open)
                    }
            )
        }
        .frame(height: 88)
        .clipped()
    }

    private func snapResume(open: Bool) {
        resumeOpen = open
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            resumeDrag = open ? -resumeReveal : 0
        }
    }

    // MARK: 邀请
    private var invitablePeers: [Peer] {
        store.snapshot.peers
            .filter { $0.trusted && $0.isOnline && $0.id != "external-local" }
            .sorted { $0.name < $1.name }
    }

    private var inviteSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if invitablePeers.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "wifi.slash")
                            .font(.system(size: 26))
                            .foregroundStyle(.white.opacity(0.4))
                        Text("现在没有在线的邻居")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                        Text("让对方打开这个 App、连上同一个 Wi-Fi 再来")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.45))
                        if !net.wifiConnected && !direct.enabled {
                            Text("手机现在没有 Wi-Fi：开个热点，或到设置里打开「无路由器直连」。")
                                .font(.system(size: 12))
                                .foregroundStyle(.orange.opacity(0.9))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 40)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(invitablePeers) { peer in
                        let hasCode = (store.code(for: peer.id) != nil)
                        HStack(spacing: 12) {
                            Text(String(peer.name.prefix(1)))
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color(hex: 0x58A6FF).opacity(0.35), in: Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(peer.name)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(.white)
                                Text(hasCode ? "在线" : "还没交换过口令，先在聊天里聊一句")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            Spacer()
                            Button {
                                sendInvite(to: peer)
                            } label: {
                                Text("邀请")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(hasCode ? Color(hex: 0x58A6FF) : .white.opacity(0.35))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background((hasCode ? Color(hex: 0x58A6FF) : Color.white.opacity(0.12)).opacity(0.16),
                                                in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(!hasCode)
                        }
                        .listRowBackground(Color.white.opacity(0.06))
                        .listRowSeparator(.hidden)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Color(hex: 0x1B2430))
            .navigationTitle("邀请谁")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color(hex: 0x1B2430), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showInvite = false }
                        .foregroundStyle(.white)
                }
            }
        }
    }

    private func sendInvite(to peer: Peer) {
        guard let code = store.code(for: peer.id), !code.isEmpty else { return }
        let text = PartyInvite.make(code: game.code, address: game.connectAddress, from: store.deviceName)
        let ok = store.sendText(text, to: peer, code: code)
        showInvite = false
        inviteNotice = ok ? "已邀请 \(peer.name)" : "邀请没发出去，检查一下口令"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if inviteNotice == (ok ? "已邀请 \(peer.name)" : "邀请没发出去，检查一下口令") {
                inviteNotice = nil
            }
        }
    }

    /// 没有 Wi-Fi 时只能靠直连：房主就别去绑 TCP 了。
    private var directOnlyNow: Bool {
        direct.enabled && !net.wifiConnected
    }

    /// 在线设备的 id：无网时进房只能按设备 id 开通道，没有 IP 可用。
    private var scanPeerIDs: [String] {
        store.snapshot.peers
            .filter { $0.trusted && $0.isOnline }
            .map(\.id)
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
        // 老版本可能把「直连房间」这类展示文案存成了地址，here 只认 ip:port。
        if GameStore.isConnectAddress(game.lastHostAddress) { list.insert(game.lastHostAddress, at: 0) }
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
                game.join(code: joinCode, name: store.deviceName, candidates: scanCandidates, peerIDs: scanPeerIDs)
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
                    game.join(address: manualAddress, code: joinCode, name: store.deviceName, peerIDs: scanPeerIDs)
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
    /// 不用 Menu：菜单项在自定义背景的房间里偶尔点了不触发 action，换成自绘底部弹层。
    private var gamePicker: some View {
        let current = game.game
        return Button {
            showPicker = true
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
        .buttonStyle(.plain)
        .sheet(isPresented: $showPicker) { pickerSheet }
    }

    /// 玩法底部弹层：一项一行，点了立刻切，切换结果直接反映在房间里。
    private var pickerSheet: some View {
        VStack(spacing: 0) {
            HStack {
                Text("选个玩法")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button("关闭") { showPicker = false }
                    .font(.system(size: 14))
                    .foregroundStyle(Color(hex: 0x58A6FF))
            }
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .padding(.bottom, 10)

            ScrollView {
                VStack(spacing: 10) {
                    ForEach(game.games) { item in
                        let chosen = game.game?.id == item.id
                        Button {
                            showPicker = false
                            game.selectGame(item.id)
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(.white)
                                    Text(item.subtitle.isEmpty ? "\(item.min)–\(item.max) 人" : "\(item.subtitle) · \(item.min)–\(item.max) 人")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.white.opacity(0.5))
                                }
                                Spacer()
                                if chosen {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 16))
                                        .foregroundStyle(Color(hex: 0x3DDC97))
                                } else if !item.playable {
                                    Text("开发中")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.white.opacity(0.35))
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 14)
                                    .fill(Color.white.opacity(chosen ? 0.13 : 0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14)
                                    .strokeBorder(Color(hex: 0x3DDC97).opacity(chosen ? 0.5 : 0), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color(hex: 0x1B2430))
        .presentationDetents([.height(340)])
        .presentationDragIndicator(.hidden)
    }

    /// 牌桌左上角「?」：随时能翻玩法说明，不用退出这一局。
    private var rulesSheet: some View {
        let info = game.game
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(info?.name ?? "玩法")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                if let one = info?.oneLine, !one.isEmpty {
                    Text(one)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.75))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let steps = info?.steps, !steps.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(Array(steps.enumerated()), id: \.offset) { idx, step in
                            HStack(alignment: .top, spacing: 9) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .foregroundStyle(Color(hex: 0xE8B34B))
                                    .frame(width: 16, alignment: .leading)
                                Text(step)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                if let ranks = info?.ranks, !ranks.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("牌型从大到小")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.4))
                        ForEach(Array(ranks.enumerated()), id: \.offset) { idx, rank in
                            HStack(alignment: .top, spacing: 9) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .foregroundStyle(Color(hex: 0xE8B34B))
                                    .frame(width: 16, alignment: .leading)
                                Text(rank)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
                if let tips = info?.tips, !tips.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("小提示")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.4))
                        ForEach(Array(tips.enumerated()), id: \.offset) { _, tip in
                            Text("· \(tip)")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.6))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .background(Color(hex: 0x1B2430))
        .presentationDetents([.medium, .large])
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

    /// 计分设置：每人初始积分 + 每局底分。底分留空 = 这局不计分。
    /// 积分在房间里累计，散桌清零。
    private func creditsField(players: Int) -> some View {
        let stake = game.roomTotal
        let purse = game.startCredits
        let isOff = stake <= 0
        return VStack(spacing: 8) {
            if game.isHost {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("每人初始积分")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                        TextField("0", text: $purseText)
                            .keyboardType(.numberPad)
                            .focused($creditFocus, equals: .purse)
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(hex: 0x3DDC97))
                            .onAppear { purseText = purse > 0 ? String(purse) : "" }
                            .onChange(of: purseText) { _, text in
                                let n = Int(text.trimmingCharacters(in: .whitespaces)) ?? 0
                                game.setStartCredits(n)
                            }
                    }
                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 1, height: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("每局底分")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                        TextField("0", text: $creditsText)
                            .keyboardType(.numberPad)
                            .focused($creditFocus, equals: .stake)
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(hex: 0xE8B34B))
                            .onAppear { creditsText = stake > 0 ? String(stake) : "" }
                            .onChange(of: creditsText) { _, text in
                                let n = Int(text.trimmingCharacters(in: .whitespaces)) ?? 0
                                game.setStake(n)
                            }
                    }
                    Spacer()
                    Image(systemName: isOff ? "minus.circle" : "circle.hexagongrid.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isOff ? Color.white.opacity(0.4) : Color(hex: 0xE8B34B))
                }
                Text(isOff ? "底分填 0 = 这局不计分" : "开局每人 \(purse) 分，输家每局付 \(stake) 分给赢家")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(isOff
                     ? "这局不计分"
                     : "每人 \(purse) 分起 · 每局底分 \(stake)")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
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

                Button { showInvite = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "person.crop.circle.badge.plus")
                            .font(.system(size: 14, weight: .semibold))
                        Text("邀请网上邻居")
                            .font(.system(size: 14, weight: .semibold))
                        Spacer()
                        Text("发条消息，点开就能进房")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .foregroundStyle(Color(hex: 0x58A6FF))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(Color(hex: 0x58A6FF).opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
            }

            SeatRing(seats: dots, mySeat: game.mySeat, speaking: nil) {
                VStack(spacing: 6) {
                    Text(game.isHost ? "等人进来" : "已进房")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                    Text("\(dots.count)/\(seatCap)")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text(dots.count >= seatNeed ? "人数够了，可以开局" : "至少 \(seatNeed) 人开局")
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
        guard game.game?.playable ?? true else { return false }
        // 面对面局不设"准备"这一步：够这个玩法的最低人数就能开（海战棋是 2 人）。
        return game.seats.count >= seatNeed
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

            ZStack {
                SeatRing(seats: dots, mySeat: view.seat, speaking: view.phase.speaker, onTap: { dot in
                    // 房主在描述阶段点人头：让他接着说 / 替他收尾。
                    guard game.isHost, view.phase.kind == "speak", dot.seat != 0 else { return }
                    pickedSpeaker = dot
                }, ballots: view.phase.kind == "vote" ? [] : view.ballots,
                   showTally: !view.tally.isEmpty) {
                    centerPanel(view)
                }

                if showVoteBoard(view) {
                    voteBoard(view)
                }
            }
            .frame(maxHeight: .infinity)

            bottomBar(view, votable: votable, myTurn: myTurn)
        }
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func showVoteBoard(_ view: GameView) -> Bool {
        view.phase.kind == "vote" && !view.me.voted && view.alive.contains(view.seat)
    }

    /// 投票名单放在屏幕正中：环上的座位离得太远，指头够不着。
    private func voteBoard(_ view: GameView) -> some View {
        let targets = view.seats.filter { $0.alive && $0.seat != view.seat }
        return VStack(spacing: 10) {
            Text(view.phase.revote ? "平票，重投一次" : "投票给谁")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                      spacing: 8) {
                ForEach(targets) { s in
                    Button {
                        pickedSeat = SeatDot(seat: s.seat, name: s.name, host: s.host, online: s.online)
                    } label: {
                        Text(s.name)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color(hex: 0x58A6FF).opacity(0.26), in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(Color(hex: 0x58A6FF).opacity(0.5), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("一票定生死，投出去就改不了")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.45))
        }
        .padding(16)
        .frame(maxWidth: 250)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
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
                    Text("在中间的名单里点一个人")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.55))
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

    // MARK: 出牌类（UNO）

    @State private var showPicker = false
    @State private var showRules = false
    /// 憋七：哪几门刚接完（收牌动画中）与已经收起来的。
    @State private var chainCollapsing: Set<String> = []
    @State private var chainDone: Set<String> = []
    @State private var unoFlying = false
    @State private var unoFlash: Set<Int> = []
    @State private var unoBalanceNew = false
    @State private var pickedCard: String?
    @State private var ddzPicked: Set<String> = []
    @State private var ddzFlying = false
    @State private var ddzFlash: Set<Int> = []
    @State private var ddzBalanceNew = false
    @State private var ddzHintMiss = false
    @State private var holdemFlying = false
    @State private var holdemFlash: Set<Int> = []
    @State private var holdemBalanceNew = false
    @State private var wildPick: ShedCard?

    private func unoColor(_ name: String) -> Color {
        switch name {
        case "red": return Color(hex: 0xE15454)
        case "yellow": return Color(hex: 0xE8B34B)
        case "green": return Color(hex: 0x3DDC97)
        case "blue": return Color(hex: 0x58A6FF)
        case "wild": return Color(hex: 0x8A8F98)
        default: return Color.white.opacity(0.18)
        }
    }

    private func unoName(_ seat: Int, in s: ShedView) -> String {
        if seat == s.seat { return "我" }
        return game.seats.first { $0.seat == seat }?.name ?? "座位\(seat)"
    }

    private func unoTable(_ s: ShedView) -> some View {
        let names = Dictionary(uniqueKeysWithValues: game.seats.map { ($0.seat, $0) })
        let seats = ([s.seat] + s.others.keys.sorted())
        let deltas = game.lastDeltas
        let moves = creditTransfers(deltas)
        let dots = seats.map { seat -> SeatDot in
            let info = names[seat]
            let count = seat == s.seat ? s.hand.count : (s.others[seat] ?? 0)
            // 结算时余额按老值显示，飞完再跳新值（和卧底那套一致）。
            let fresh = s.credits.indices.contains(seat) ? s.credits[seat] : nil
            let shown = unoBalanceNew ? fresh : fresh.map { $0 - (deltas[seat] ?? 0) }
            return SeatDot(
                seat: seat,
                name: info?.name ?? "座位\(seat)",
                host: info?.host ?? (seat == 0),
                online: info?.online ?? true,
                count: count,
                credits: shown,
                uno: s.outcome == nil && count == 1
            )
        }

        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button { showRules = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "questionmark.circle")
                            .font(.system(size: 14, weight: .semibold))
                        Text(s.outcome == nil ? "UNO" : "本局结束")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.07), in: Capsule())
                }
                .buttonStyle(.plain)
                Spacer()
                Text("牌堆 \(s.deck)")
                    .font(.system(size: 11, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.5))
                Text(s.dir > 0 ? "顺时针" : "逆时针")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(hex: 0x58A6FF).opacity(0.85))
            }
            .padding(.horizontal, 6)

            if let o = s.outcome {
                unoBanner(o, s)
            }

            SeatRing(
                seats: dots,
                mySeat: s.seat,
                speaking: s.outcome == nil ? s.turn : nil,
                transfers: unoFlying ? moves : [],
                flashSeats: unoFlash
            ) {
                unoCenter(s)
            }
            .frame(maxHeight: .infinity)

            if let o = s.outcome {
                unoResult(o, s)
            } else {
                unoHand(s)
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 8)
        .task(id: "uno-\(s.outcome?.winner ?? -1)-\(s.credits)") {
            guard s.outcome != nil else {
                unoFlying = false
                unoFlash = []
                unoBalanceNew = false
                return
            }
            // 和卧底结算同一套节奏：先飞分，余额再跳，最后闪一下。
            unoBalanceNew = false
            unoFlash = []
            unoFlying = !moves.isEmpty
            guard unoFlying else {
                unoBalanceNew = true
                return
            }
            try? await Task.sleep(nanoseconds: 820_000_000)
            withAnimation(.easeOut(duration: 0.26)) {
                unoBalanceNew = true
                unoFlying = false
            }
            try? await Task.sleep(nanoseconds: 170_000_000)
            unoFlash = Set(deltas.filter { $0.value != 0 }.keys)
            try? await Task.sleep(nanoseconds: 620_000_000)
            withAnimation(.easeOut(duration: 0.3)) { unoFlash = [] }
        }
        .sheet(isPresented: $showRules) { rulesSheet }
        .confirmationDialog(
            "这张牌要什么颜色",
            isPresented: Binding(get: { wildPick != nil }, set: { if !$0 { wildPick = nil } }),
            presenting: wildPick
        ) { card in
            ForEach(["red", "yellow", "green", "blue"], id: \.self) { color in
                Button(color == "red" ? "红" : color == "yellow" ? "黄" : color == "green" ? "绿" : "蓝") {
                    game.playCard(card.id, suit: color)
                    wildPick = nil
                    pickedCard = nil
                }
            }
            Button("取消", role: .cancel) { wildPick = nil }
        }
        .onChange(of: s.turn) { _, _ in pickedCard = nil }
    }

    private func unoCenter(_ s: ShedView) -> some View {
        VStack(spacing: 7) {
            if let top = s.top {
                VStack(spacing: 2) {
                    Text(top.label)
                        .font(.system(size: 30, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                }
                .frame(width: 78, height: 108)
                .background(unoColor(top.isWild ? "wild" : top.color), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.25), lineWidth: 1))
                .rotationEffect(.degrees(Double.random(in: -4...4)))
            }
            HStack(spacing: 5) {
                Circle().fill(unoColor(s.suit)).frame(width: 10, height: 10)
                Text("要跟 \(s.suit == "red" ? "红" : s.suit == "yellow" ? "黄" : s.suit == "green" ? "绿" : "蓝")")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
            if s.outcome == nil {
                Text(s.myTurn ? "轮到你" : "等 \(unoName(s.turn, in: s)) 出牌")
                    .font(.system(size: 11))
                    .foregroundStyle(s.myTurn ? Color(hex: 0x3DDC97) : .white.opacity(0.45))
            }
        }
    }

    private func unoHand(_ s: ShedView) -> some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(s.hand) { card in
                        let ok = s.myTurn && s.legal.contains(card.id)
                        Button {
                            guard s.myTurn, ok else { return }
                            pickedCard = pickedCard == card.id ? nil : card.id
                        } label: {
                            unoCardFace(card, dim: !ok, picked: pickedCard == card.id)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
            }
            .frame(height: 118)

            HStack(spacing: 10) {
                if s.myTurn {
                    primaryButton(title: "摸一张", enabled: s.canDraw, tint: Color(hex: 0x7C8AA0)) {
                        game.drawCard()
                        pickedCard = nil
                    }
                    .frame(width: 110)
                    if let id = pickedCard, let card = s.hand.first(where: { $0.id == id }), s.legal.contains(id) {
                        primaryButton(title: card.isWild ? "选色出牌" : "出这张", enabled: true,
                                      tint: unoColor(card.isWild ? "wild" : card.color)) {
                            if card.isWild {
                                wildPick = card
                            } else {
                                game.playCard(card.id)
                                pickedCard = nil
                            }
                        }
                    } else {
                        Text("选一张能出的牌")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.4))
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    Text("等 \(unoName(s.turn, in: s)) 出牌…")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private func unoCardFace(_ card: ShedCard, dim: Bool, picked: Bool) -> some View {
        Text(card.label)
            .font(.system(size: 24, weight: .heavy, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: 58, height: 84)
            .background(unoColor(card.isWild ? "wild" : card.color), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(picked ? Color.white : Color.white.opacity(0.2),
                                  lineWidth: picked ? 2.5 : 1)
            )
            .offset(y: picked ? -8 : 0)
            .opacity(dim ? 0.45 : 1)
            .animation(.easeOut(duration: 0.15), value: picked)
    }

    /// 结算横幅：谁先出完、底分、分数增减一行。
    private func unoBanner(_ o: ShedOutcome, _ s: ShedView) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                Text("\(unoName(o.winner, in: s)) 先出完牌")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color(hex: 0xE8B34B))
                if game.roomTotal > 0 {
                    Text("底分 \(game.roomTotal)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(hex: 0xE8B34B))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color(hex: 0xE8B34B).opacity(0.15), in: Capsule())
                }
            }
            if !game.lastDeltas.isEmpty {
                Text(unoDeltaLine(s))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
            } else if game.roomTotal > 0 {
                Text("这局没有产生分数变化")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            } else {
                Text("纯玩局 · 不计分")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 6)
    }

    private func unoDeltaLine(_ s: ShedView) -> String {
        game.lastDeltas
            .filter { $0.value != 0 }
            .sorted { $0.key < $1.key }
            .map { "\(unoName($0.key, in: s)) \($0.value > 0 ? "+" : "") \($0.value)" }
            .joined(separator: " · ")
    }

    private func unoResult(_ o: ShedOutcome, _ s: ShedView) -> some View {
        VStack(spacing: 6) {
            Text(seatBalances)
                .font(.system(size: 11, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.6))
            if game.isHost {
                primaryButton(title: "再来一局", enabled: true) { game.restart() }
                    .padding(.top, 4)
            } else {
                Text("等房主再开一局")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(.horizontal, 6)
    }

    // MARK: 斗地主

    private func ddzName(_ seat: Int) -> String {
        if seat == game.ddz?.seat { return "我" }
        return game.seats.first { $0.seat == seat }?.name ?? "座位\(seat)"
    }

    private func ddzPatternName(_ key: String) -> String {
        switch key {
        case "single": return "单张"
        case "pair": return "对子"
        case "triple": return "三张"
        case "triple_one": return "三带一"
        case "triple_two": return "三带二"
        case "straight": return "顺子"
        case "pairs_run": return "连对"
        case "plane": return "飞机"
        case "plane_single": return "飞机带单"
        case "plane_pair": return "飞机带对"
        case "four_two": return "四带二"
        case "four_two_pairs": return "四带两对"
        case "bomb": return "炸弹"
        case "rocket": return "王炸"
        default: return key
        }
    }

    private func ddzSuitGlyph(_ suit: String) -> String {
        switch suit {
        case "spade": return "♠"
        case "heart": return "♥"
        case "club": return "♣"
        case "diamond": return "♦"
        default: return ""
        }
    }

    private func ddzTable(_ d: DdzView) -> some View {
        let names = Dictionary(uniqueKeysWithValues: game.seats.map { ($0.seat, $0) })
        let seats = [d.seat] + d.counts.keys.filter { $0 != d.seat }.sorted()
        let deltas = game.lastDeltas
        let moves = creditTransfers(deltas)
        let dots = seats.map { seat -> SeatDot in
            let info = names[seat]
            let fresh = d.credits.indices.contains(seat) ? d.credits[seat] : nil
            // 结算时先按老余额显示，飞完再跳到新值。
            let shown = ddzBalanceNew ? fresh : fresh.map { $0 - (deltas[seat] ?? 0) }
            return SeatDot(
                seat: seat,
                name: info?.name ?? "座位\(seat)",
                host: info?.host ?? (seat == 0),
                online: info?.online ?? true,
                tag: seat == d.landlord ? "地主" : nil,
                count: d.counts[seat],
                credits: game.roomTotal > 0 ? shown : nil
            )
        }

        return GeometryReader { geo in
            // 横屏：牌桌在上面，手牌铺满底部整屏宽度，按钮竖排在右侧。
            let wide = geo.size.width > geo.size.height
            Group {
                if wide {
                    VStack(spacing: 4) {
                        ddzTopBar(d, wide: true) { toggleLandscape(false) }
                        if d.over { ddzBanner(d) }
                        ddzRing(d, dots: dots, moves: moves)
                            .frame(maxHeight: .infinity)
                        if d.over {
                            ddzResult(d)
                        } else {
                            // 横屏把手牌铺满整屏宽度，牌能开大一档。
                            ddzHand(d, wide: true)
                        }
                    }
                    .padding(.horizontal, 2)
                } else {
                    VStack(spacing: 8) {
                        ddzTopBar(d, wide: false) { toggleLandscape(true) }
                        if d.over { ddzBanner(d) }
                        ddzRing(d, dots: dots, moves: moves)
                            .frame(maxHeight: .infinity)
                        if d.over { ddzResult(d) } else { ddzHand(d, wide: false) }
                    }
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 4)
            .padding(.horizontal, wide ? 2 : 0)
        }
        .task(id: "ddz-\(d.winner ?? -1)-\(d.credits)") {
            guard d.winner != nil else {
                ddzFlying = false
                ddzFlash = []
                ddzBalanceNew = false
                return
            }
            ddzBalanceNew = false
            ddzFlash = []
            ddzFlying = !moves.isEmpty
            guard ddzFlying else {
                ddzBalanceNew = true
                return
            }
            try? await Task.sleep(nanoseconds: 820_000_000)
            withAnimation(.easeOut(duration: 0.26)) {
                ddzBalanceNew = true
                ddzFlying = false
            }
            try? await Task.sleep(nanoseconds: 170_000_000)
            ddzFlash = Set(deltas.filter { $0.value != 0 }.keys)
            try? await Task.sleep(nanoseconds: 620_000_000)
            withAnimation(.easeOut(duration: 0.3)) { ddzFlash = [] }
        }
        .sheet(isPresented: $showRules) { rulesSheet }
        .onChange(of: d.turn) { _, _ in ddzPicked = [] }
        .onChange(of: d.phase) { _, _ in ddzPicked = [] }
        .onDisappear { restorePortrait() }
    }

    /// 顶栏：玩法说明、倍数、底牌，右边一个横竖屏切换。
    private func ddzTopBar(_ d: DdzView, wide: Bool, rotate: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Button { showRules = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 14, weight: .semibold))
                    Text(d.over ? "本局结束" : "斗地主")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.07), in: Capsule())
            }
            .buttonStyle(.plain)

            if let landlord = d.landlord {
                let meLandlord = landlord == d.seat
                Text(meLandlord ? "我是地主" : "我是农民")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(meLandlord ? Color(hex: 0xE8B34B) : Color(hex: 0x3DDC97))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        (meLandlord ? Color(hex: 0xE8B34B) : Color(hex: 0x3DDC97)).opacity(0.15),
                        in: Capsule()
                    )
            }
            if d.multiplier > 1 {
                Text("倍数 ×\(d.multiplier)")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(Color(hex: 0xE8B34B))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color(hex: 0xE8B34B).opacity(0.15), in: Capsule())
            }
            Spacer()
            if !d.kitty.isEmpty {
                HStack(spacing: 3) {
                    Text("底")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.4))
                    ForEach(d.kitty) { c in ddzMiniCard(c) }
                }
            }
            Button(action: rotate) {
                Image(systemName: wide ? "rectangle.portrait" : "rectangle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(6)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 6)
    }

    /// 座位环（含桌面中央）。
    private func ddzRing(_ d: DdzView, dots: [SeatDot], moves: [CreditTransfer]) -> some View {
        SeatRing(
            seats: dots,
            mySeat: d.seat,
            speaking: d.over ? nil : d.turn,
            transfers: ddzFlying ? moves : [],
            flashSeats: ddzFlash
        ) {
            ddzCenter(d)
        }
    }

    private func toggleLandscape(_ toLandscape: Bool) {
        // 先把允许的方向改掉，再请求旋转，否则系统会把请求顶回来。
        AppOrientation.landscape = toLandscape
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first
        else { return }
        let prefs = UIWindowScene.GeometryPreferences.iOS(
            interfaceOrientations: toLandscape ? .landscapeRight : .portrait
        )
        scene.requestGeometryUpdate(prefs) { err in
            NSLog("rotate failed: \(err)")
        }
        UIViewController.attemptRotationToDeviceOrientation()
    }

    /// 离开牌桌时把方向放回竖屏——不然退出去还横着，别的页面也没法转回来。
    private func restorePortrait() {
        guard AppOrientation.landscape else { return }
        toggleLandscape(false)
    }

    /// 桌面中央：上一手牌是什么，谁出的，等谁出。
    private func ddzCenter(_ d: DdzView) -> some View {
        VStack(spacing: 8) {
            if let last = d.last, !last.cards.isEmpty {
                HStack(spacing: 3) {
                    ForEach(last.cards, id: \.self) { id in
                        if let c = d.hand.first(where: { $0.id == id }) {
                            ddzMiniCard(c)
                        } else {
                            // 别人出的牌本地没有实体，按 id 反推个样子出来。
                            ddzGhostCard(id)
                        }
                    }
                }
                HStack(spacing: 6) {
                    Text(ddzPatternName(last.pattern))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(hex: 0xE8B34B))
                    if let seat = last.seat {
                        Text("\(ddzName(seat)) 出的")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
            } else if d.playing {
                Text("新一轮，随便出")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.45))
            } else if d.bidding {
                VStack(spacing: 4) {
                    Text("叫分")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                    Text("最高 \(d.bids.max() ?? 0) 分")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            if !d.over {
                Text(d.myTurn ? "轮到你" : "等 \(ddzName(d.turn)) \(d.bidding ? "叫分" : "出牌")")
                    .font(.system(size: 11))
                    .foregroundStyle(d.myTurn ? Color(hex: 0x3DDC97) : .white.opacity(0.45))
            }
        }
    }

    /// 自己的手牌：可多选，选中的抬起来。
    private func ddzHand(_ d: DdzView, wide: Bool) -> some View {
        Group {
            if wide {
                HStack(alignment: .bottom, spacing: 6) {
                    ddzHandStrip(d, wide: true)
                    ddzHandButtons(d, wide: true)
                        .frame(width: 94)
                }
            } else {
                VStack(spacing: 8) {
                    ddzHandStrip(d, wide: false)
                    ddzHandButtons(d, wide: false)
                }
            }
        }
        .onChange(of: ddzHintMiss) { _, miss in
            guard miss else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                ddzHintMiss = false
            }
        }
    }

    /// 手牌条：17~20 张叠着排，每张只露左侧一条，选中的抬起来盖住右边。
    private func ddzHandStrip(_ d: DdzView, wide: Bool) -> some View {
        GeometryReader { geo in
            let cards = d.ddzSortedHand
            let cardW: CGFloat = wide ? 64 : 52
            let width = max(geo.size.width - 16, 120)
            let step = cards.count > 1
                ? max(15, min(cardW, (width - cardW) / CGFloat(cards.count - 1)))
                : cardW
            ZStack(alignment: .topLeading) {
                ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                    let picked = ddzPicked.contains(card.id)
                    Button {
                        guard d.myTurn, d.playing else { return }
                        if picked {
                            ddzPicked.remove(card.id)
                        } else {
                            ddzPicked.insert(card.id)
                        }
                    } label: {
                        ddzCardFace(card, picked: picked, dim: false, big: wide)
                    }
                    .buttonStyle(.plain)
                    .offset(x: CGFloat(index) * step + 8, y: picked ? 0 : 10)
                    .zIndex(picked ? 100 : Double(index))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: wide ? 118 : 102)
    }

    private func ddzHandButtons(_ d: DdzView, wide: Bool) -> some View {
        let pickedCards = d.hand.filter { ddzPicked.contains($0.id) }
        let group = DdzRules.classify(pickedCards)
        let blocked = DdzRules.blocked(group, by: d.last)
        let top = d.bids.max() ?? 0

        return VStack(spacing: 5) {
            if !d.myTurn {
                Text("等 \(ddzName(d.turn)) \(d.bidding ? "叫分" : "出牌")…")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity)
            } else if d.bidding {
                if wide {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)],
                        spacing: 4
                    ) {
                        ddzBidButtons(d, top: top)
                    }
                } else {
                    HStack(spacing: 10) { ddzBidButtons(d, top: top) }
                }
            } else {
                if wide {
                    VStack(spacing: 4) { ddzPlayButtons(d, blocked: blocked) }
                } else {
                    HStack(spacing: 10) { ddzPlayButtons(d, blocked: blocked) }
                }
            }

            if ddzHintMiss {
                Text("没有能压过的牌")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(hex: 0xFF8A8A))
            }
            if d.myTurn, d.playing, !ddzPicked.isEmpty {
                Text(ddzSelectionNote(d))
                    .font(.system(size: wide ? 10 : 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, wide ? 0 : 8)
    }

    @ViewBuilder
    private func ddzBidButtons(_ d: DdzView, top: Int) -> some View {
        Button {
            game.bidDdz(0)
        } label: {
            ddzActionLabel("不叫", tint: Color(hex: 0x7C8AA0))
        }
        .buttonStyle(.plain)
        ForEach(1...3, id: \.self) { score in
            if score > top {
                Button {
                    game.bidDdz(score)
                } label: {
                    ddzActionLabel("\(score) 分", tint: Color(hex: 0x3DDC97))
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func ddzPlayButtons(_ d: DdzView, blocked: String?) -> some View {
        if d.last != nil {
            Button {
                game.passDdz()
                ddzPicked = []
            } label: {
                ddzActionLabel("不要", tint: Color(hex: 0x7C8AA0))
            }
            .buttonStyle(.plain)
        }
        if ddzPicked.isEmpty || blocked == nil {
            Button {
                game.playDdz(Array(ddzPicked))
                ddzPicked = []
            } label: {
                ddzActionLabel(ddzPicked.isEmpty ? "选牌" : "出 \(ddzPicked.count) 张",
                               tint: Color(hex: 0x3DDC97), enabled: !ddzPicked.isEmpty)
            }
            .buttonStyle(.plain)
            .disabled(ddzPicked.isEmpty)
        } else {
            ddzActionLabel(blocked!, tint: Color(hex: 0x3DDC97), enabled: false)
        }
        Button {
            if let ids = DdzRules.hint(hand: d.hand, last: d.last) {
                ddzPicked = Set(ids)
            } else {
                ddzPicked = []
                ddzHintMiss = true
            }
        } label: {
            ddzActionLabel("提示", tint: Color(hex: 0x58A6FF))
        }
        .buttonStyle(.plain)
    }

    private func ddzSelectionNote(_ d: DdzView) -> String {
        let picked = d.hand.filter { ddzPicked.contains($0.id) }
        guard let group = DdzRules.classify(picked) else {
            return "\(picked.count) 张 · 交给房主判定"
        }
        if let blocked = DdzRules.blocked(group, by: d.last) {
            return "\(DdzRules.patternName(group.pattern)) · \(blocked)"
        }
        return DdzRules.patternName(group.pattern)
    }

    private func ddzActionLabel(_ title: String, tint: Color, enabled: Bool = true) -> some View {
        Text(title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(enabled ? Color(hex: 0x0E1116) : .white.opacity(0.35))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .background(enabled ? tint : Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    private func ddzCardFace(_ card: DdzCard, picked: Bool, dim: Bool, big: Bool = false) -> some View {
        let red = card.suit == "heart" || card.suit == "diamond" || card.rank == 17
        // 叠牌只露左侧一条，所以点数花色全挤在左上角。
        return ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 0) {
                Text(card.label)
                    .font(.system(size: big ? (card.rank > 15 ? 15 : 19) : (card.rank > 15 ? 13 : 16),
                                  weight: .heavy, design: .rounded))
                if card.suit == "joker" {
                    Text(card.rank == 17 ? "JOKER" : "joker")
                        .font(.system(size: big ? 7 : 6, weight: .semibold))
                } else {
                    Text(ddzSuitGlyph(card.suit))
                        .font(.system(size: big ? 18 : 15))
                }
            }
            .padding(.leading, 4)
            .padding(.top, 3)

            if card.suit == "joker" {
                Image(systemName: "theatermasks.fill")
                    .font(.system(size: big ? 30 : 24))
                    .foregroundStyle(
                        card.rank == 17
                            ? AnyShapeStyle(LinearGradient(
                                colors: [Color(hex: 0xE8B34B), Color(hex: 0xD6403C)],
                                startPoint: .topLeading, endPoint: .bottomTrailing))
                            : AnyShapeStyle(Color(hex: 0x1B1D22))
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.trailing, 4)
                    .padding(.bottom, 5)
                    .opacity(dim ? 0.5 : 0.9)
            }
        }
        .foregroundStyle(red ? Color(hex: 0xD6403C) : Color(hex: 0x1B1D22))
        .frame(width: big ? 64 : 52, height: big ? 94 : 76, alignment: .topLeading)
        .background(Color(hex: 0xF4F1E8), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(picked ? Color(hex: 0x3DDC97) : Color.black.opacity(0.12),
                              lineWidth: picked ? 2 : 0.5)
        )
        .offset(y: picked ? -8 : 0)
        .opacity(dim ? 0.5 : 1)
        .animation(.easeOut(duration: 0.14), value: picked)
    }

    private func ddzMiniCard(_ card: DdzCard) -> some View {
        let red = card.suit == "heart" || card.suit == "diamond" || card.rank == 17
        return VStack(spacing: 0) {
            Text(card.label)
                .font(.system(size: 11, weight: .bold, design: .rounded))
            if card.suit != "joker" {
                Text(ddzSuitGlyph(card.suit)).font(.system(size: 9))
            } else {
                Image(systemName: "theatermasks.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(
                        card.rank == 17
                            ? AnyShapeStyle(LinearGradient(
                                colors: [Color(hex: 0xE8B34B), Color(hex: 0xD6403C)],
                                startPoint: .top, endPoint: .bottom))
                            : AnyShapeStyle(Color(hex: 0x1B1D22))
                    )
            }
        }
        .foregroundStyle(red ? Color(hex: 0xD6403C) : Color(hex: 0x1B1D22))
        .frame(width: 30, height: 42)
        .background(Color(hex: 0xF4F1E8), in: RoundedRectangle(cornerRadius: 5))
    }

    private func ddzGhostCard(_ id: String) -> some View {
        let suits = ["S": "spade", "H": "heart", "C": "club", "D": "diamond"]
        if id.hasPrefix("joker") {
            let rank = id.contains("big") ? 17 : 16
            return ddzMiniCard(DdzCard(id: id, suit: "joker", rank: rank,
                                       label: DdzView.rankLabel(rank)))
        }
        let head = String(id.prefix(1))
        let rank = Int(id.dropFirst()) ?? 0
        return ddzMiniCard(DdzCard(id: id, suit: suits[head] ?? "spade", rank: rank,
                                   label: DdzView.rankLabel(rank)))
    }

    /// 结算横幅：地主赢还是农民赢、底分、一行增减。
    private func ddzBanner(_ d: DdzView) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                Text(d.winnerTitle)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(d.side == "farmer" ? Color(hex: 0x3DDC97) : Color(hex: 0xE8B34B))
                if d.multiplier > 1 {
                    Text("×\(d.multiplier)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(hex: 0xE8B34B))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color(hex: 0xE8B34B).opacity(0.15), in: Capsule())
                }
            }
            if !game.lastDeltas.isEmpty {
                Text(game.lastDeltas.filter { $0.value != 0 }.sorted { $0.key < $1.key }
                    .map { "\(ddzName($0.key)) \($0.value > 0 ? "+" : "") \($0.value)" }
                    .joined(separator: " · "))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
            } else if game.roomTotal > 0 {
                Text("这局没有产生分数变化")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            } else {
                Text("纯玩局 · 不计分")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 6)
    }

    private func ddzResult(_ d: DdzView) -> some View {
        VStack(spacing: 6) {
            if game.roomTotal > 0 {
                Text(seatBalances)
                    .font(.system(size: 11, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.6))
            }
            if game.isHost {
                primaryButton(title: "再来一局", enabled: true) { game.restart() }
                    .padding(.top, 4)
            } else {
                Text("等房主再开一局")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(.horizontal, 6)
    }

    // MARK: 棋盘类（海战棋）

    /// 棋盘桌面：配置给几块盘就画几块，客户端不认棋种。
    /// 布阵期只看自己的海域；开炮期可以在「对手海域 / 我的海域」之间切换。
    private func boardTable(_ b: BoardView) -> some View {
        let showingOwn = b.deploying || boardOwn
        let grid = (showingOwn ? b.own : b.target) ?? b.own
        return VStack(spacing: 8) {
            boardTopBar(b)
            boardSeats(b)
            if let w = b.winner { boardBanner(b, winner: w) }
            if b.over, let mine = b.own, let foe = b.foe {
                // 结算沿用棋盘：两边各摊一块，谁的飞机摆在哪一眼看清。
                HStack(spacing: 10) {
                    VStack(spacing: 4) {
                        Text("我的摆法")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                        boardGrid(b, grid: mine, interactive: false)
                    }
                    VStack(spacing: 4) {
                        Text("对手的摆法")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                        boardGrid(b, grid: foe, interactive: false)
                    }
                }
                .frame(maxHeight: .infinity)
            } else if let grid {
                boardGrid(b, grid: grid, interactive: b.myTurn && !b.over)
                    .frame(maxHeight: .infinity)
            }
            if !b.over { boardFooter(b, showingOwn: showingOwn) }
        }
        .task(id: "board-\(b.winner ?? -1)") {
            guard b.winner != nil else { return }
            try? await Task.sleep(nanoseconds: 120_000_000)
            withAnimation(.easeInOut(duration: 0.28)) { boardFlash = true }
        }
        .sheet(isPresented: $showRules) { rulesSheet }
        .onChange(of: b.phase) { _, _ in
            boardOwn = b.phase == "fire"
            boardShip = nil
            boardAim = nil
        }
        .onChange(of: b.turn) { _, _ in boardAim = nil }
    }

    /// 棋盘类的人头：棋种不同也都有对手，暂停/掉线/轮到谁一眼能看出来。
    private func boardSeats(_ b: BoardView) -> some View {
        HStack(spacing: 16) {
            // 棋类都是两人对局：只显示对面那个人，自己不用重复一遍。
            ForEach(game.seats.filter { $0.seat != game.mySeat }) { s in
                VStack(spacing: 3) {
                    SeatBadge(
                        dot: SeatDot(
                            seat: s.seat,
                            name: s.name,
                            host: s.host,
                            online: s.online,
                            isAuto: s.auto,
                            paused: s.paused || game.pausedSeats.contains(s.seat)
                        ),
                        isSelf: s.seat == game.mySeat,
                        // 轮到谁就亮红圈，和卧底那边的「发言人」是同一套视觉。
                        isSpeaking: !b.over && b.turn == s.seat,
                        size: 34
                    )
                    Text(s.name)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                        .frame(maxWidth: 54)
                    if s.paused || game.pausedSeats.contains(s.seat) {
                        Text("离桌")
                            .font(.system(size: 9))
                            .foregroundStyle(Color(hex: 0xE8B34B))
                    } else if !s.online {
                        Text("离线")
                            .font(.system(size: 9))
                            .foregroundStyle(.white.opacity(0.4))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
    }

    private func boardTopBar(_ b: BoardView) -> some View {
        HStack(spacing: 8) {
            Button { showRules = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 14, weight: .semibold))
                    Text(b.over ? "本局结束" : (game.game?.name ?? "棋盘"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.07), in: Capsule())
            }
            .buttonStyle(.plain)

            Text(b.phaseLabel)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color(hex: 0x3FA9F5))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(hex: 0x3FA9F5).opacity(0.15), in: Capsule())

            if !b.over {
                Text(boardTurnHint(b))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            if game.roomTotal > 0, b.credits.indices.contains(b.seat) {
                Text("\(b.credits[b.seat])")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color(hex: 0xE8B34B))
            }
        }
    }

    private func boardTurnHint(_ b: BoardView) -> String {
        if b.deploying {
            if b.submitted { return "已布好，等对手" }
            if b.waitingForMe { return "对手已经摆好了，就等你了" }
            return "点格子选中落点（点的是机头），再按「摆这里」"
        }
        if b.sharedBoard {
            return b.myTurn ? "轮到你落子" : "等对手落子"
        }
        return b.myTurn ? "轮到你开炮" : "等对手开炮"
    }

    /// 棋盘结算用的「甲 +10 · 乙 −10」一行。
    private func deltaLine(_ deltas: [Int: Int]) -> String {
        deltas
            .filter { $0.value != 0 }
            .sorted { $0.key < $1.key }
            .map { seat, delta in
                let name = seat == game.mySeat ? "我" : (game.seats.first { $0.seat == seat }?.name ?? "座位\(seat)")
                return "\(name) \(delta > 0 ? "+" : "")\(delta)"
            }
            .joined(separator: " · ")
    }

    /// 座位环中的人数上限 / 开局门槛：跟着当前玩法走，配置没读到时退回 8 / 3。
    private var seatCap: Int {
        guard let m = game.game?.max, m > 0 else { return 8 }
        return m
    }

    private var seatNeed: Int {
        guard let m = game.game?.min, m > 0 else { return 3 }
        return m
    }

    /// 形状兵种的小样：摆在盘子上之前先看清它长什么样、转到哪个方向。
    private func shapePreview(_ ship: BoardShip, rot: Int) -> some View {
        let cells = ship.shapeCells(rot: rot)
        let rs = (cells.map(\.r).max() ?? 0) + 1
        let cs = (cells.map(\.c).max() ?? 0) + 1
        let set = Set(cells)
        return VStack(spacing: 2) {
            ForEach(0..<rs, id: \.self) { r in
                HStack(spacing: 2) {
                    ForEach(0..<cs, id: \.self) { c in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(set.contains(BoardCell(r: r, c: c))
                                  ? Color(hex: 0x3FA9F5)
                                  : Color.white.opacity(0.07))
                            .frame(width: 6, height: 6)
                    }
                }
            }
        }
        .padding(5)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }

    /// 旋转键的文案：直线兵种就说横/竖，形状兵种四档转。
    private func rotLabel(_ b: BoardView) -> String {
        let isShape = b.fleet.contains(where: { $0.isShape })
        if isShape {
            return "旋转 ↻ \(boardRot * 90)°"
        }
        return boardRot % 2 == 0 ? "横向 ⇄" : "纵向 ⇅"
    }

    /// 结果横幅：两盘棋保留在下面，结算只盖一条，跟卧底/斗地主一个口径。
    private func boardBanner(_ b: BoardView, winner: Int) -> some View {
        let name = game.seats.first { $0.seat == winner }?.name ?? "座位\(winner)"
        let mineWin = winner == b.seat
        let deltas = game.lastDeltas
        return VStack(spacing: 4) {
            Text(mineWin ? "我赢了" : "\(name) 获胜")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(mineWin ? Color(hex: 0x3DDC97) : Color(hex: 0xE8B34B))
            if !b.reason.isEmpty {
                Text(b.reason)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
            }
            if game.roomTotal > 0, !deltas.isEmpty {
                Text(deltaLine(deltas))
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(boardFlash ? 1 : 0.35))
            }
            if game.roomTotal > 0 {
                Text(seatBalances)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.5))
            }
            if game.isHost {
                primaryButton(title: "再来一局", enabled: true) { game.restart() }
                    .padding(.top, 4)
            } else {
                Text("等房主再开一局")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
    }

    /// 一块盘。尺寸按 10×10 的格数算，格子是正方形。
    private func boardGrid(_ b: BoardView, grid: BoardGrid, interactive: Bool) -> some View {
        GeometryReader { geo in
            let gap: CGFloat = 3
            let side = min(
                (geo.size.width - gap * CGFloat(b.cols - 1)) / CGFloat(b.cols),
                (geo.size.height - gap * CGFloat(b.rows - 1)) / CGFloat(b.rows)
            )
            let preview = previewCells(b)
            VStack(spacing: gap) {
                ForEach(0..<b.rows, id: \.self) { r in
                    HStack(spacing: gap) {
                        ForEach(0..<b.cols, id: \.self) { c in
                            boardCell(
                                b,
                                grid: grid,
                                tok: grid.at(r, c, cols: b.cols),
                                owner: grid.ownerAt(r, c, cols: b.cols),
                                side: side,
                                isLast: b.lastAt == [r, c],
                                isAim: boardAim == BoardCell(r: r, c: c),
                                isPreview: preview.contains(BoardCell(r: r, c: c)),
                                interactive: interactive
                            )
                            .frame(width: side, height: side)
                            .onTapGesture { boardTap(b, grid: grid, r: r, c: c) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    /// 布阵期当前选的兵器按当前旋转，锚在 boardAim 上会占哪些格（用于落点预览）。
    private func previewCells(_ b: BoardView) -> Set<BoardCell> {
        guard b.deploying, let aim = boardAim,
              let ship = b.fleet.first(where: { $0.id == boardShip }) else { return [] }
        // 形状兵种点的是机头：预览按"机头落在这里"来画。
        let head = ship.headCell(rot: boardRot)
        let shape = ship.shapeCells(rot: boardRot)
        // 和服务端一样：点边缘时整机往里推，预览就画在推完的位置。
        let h = (shape.map(\.r).max() ?? 0)
        let w = (shape.map(\.c).max() ?? 0)
        let r0 = min(max(aim.r - head.r, 0), max(b.rows - 1 - h, 0))
        let c0 = min(max(aim.c - head.c, 0), max(b.cols - 1 - w, 0))
        var out = Set<BoardCell>()
        for rel in shape {
            let r = r0 + rel.r
            let c = c0 + rel.c
            guard r >= 0, c >= 0, r < b.rows, c < b.cols else { continue }
            out.insert(BoardCell(r: r, c: c))
        }
        return out
    }

    private func boardCell(_ b: BoardView, grid: BoardGrid, tok: String?, owner: Int, side: CGFloat,
                           isLast: Bool, isAim: Bool, isPreview: Bool, interactive: Bool) -> some View {
        let radius = max(3, side * 0.16)
        let isShip = (tok ?? "").hasPrefix("ship")
        let stone = owner >= 0 && b.style == "cross"
        return ZStack {
            RoundedRectangle(cornerRadius: radius)
                .fill(isPreview ? Color(hex: 0x3FA9F5).opacity(0.45)
                      : (b.style == "cross" ? Color(hex: 0xE3CFA3).opacity(0.26)
                         : cellFill(tok, isShip: isShip)))
            if stone {
                // 公共盘：黑先白后按座位定色，不能按「我/对手」——那样每端都把自己当黑棋。
                let isBlack = owner == 0
                Circle()
                    .fill(isBlack ? Color(hex: 0x0B0F14) : Color(hex: 0xFBF7EE))
                    .overlay(
                        Circle().strokeBorder(isBlack ? Color.white.opacity(0.65) : Color.black.opacity(0.45),
                                              lineWidth: 1.2)
                    )
                    .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                    .frame(width: side * 0.78, height: side * 0.78)
            } else if let tok, !isShip {
                Text(grid.glyph(tok))
                    .font(.system(size: side * 0.62, weight: .bold))
                    .foregroundStyle(tok == "hit" ? .white : .white.opacity(0.45))
            }
            if isAim {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(Color(hex: 0xE8B34B), lineWidth: 2)
            } else if isLast {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(Color.white.opacity(0.55), lineWidth: 1.2)
            }
        }
        .opacity(interactive ? 1 : 0.92)
    }

    private func cellFill(_ tok: String?, isShip: Bool) -> Color {
        guard let tok else { return Color.white.opacity(0.055) }
        if isShip { return Color(hex: 0x2F6E8E) }
        switch tok {
        case "hit": return Color(hex: 0xD6403C).opacity(0.85)
        case "miss": return Color.white.opacity(0.10)
        default: return Color.white.opacity(0.14)
        }
    }

    private func boardTap(_ b: BoardView, grid: BoardGrid, r: Int, c: Int) {
        guard b.myTurn, !b.over else { return }
        if b.deploying {
            // 点格子只是选落点，看清预览再按「摆这里」确认，别一点就飞过去。
            if boardShip == nil {
                boardShip = b.fleet.first(where: { !$0.placed })?.id
            }
            guard boardShip != nil else {
                game.hint("点一下自己的飞机，再点格子就能挪位置")
                return
            }
            boardAim = BoardCell(r: r, c: c)
            return
        }
        // 追击阶段：已经打过的格子不能再选
        guard grid.at(r, c, cols: b.cols) == nil else { return }
        boardAim = BoardCell(r: r, c: c)
    }

    /// 底部第二行的固定高度：要 ≥ 胶囊按钮（13pt 字 + 上下各 8）的实际高度。
    private static let boardFooterRow: CGFloat = 36

    @ViewBuilder
    private func boardFooter(_ b: BoardView, showingOwn: Bool) -> some View {
        if b.deploying {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(b.fleet) { ship in
                        Button {
                            // 已摆好的也能选：选它就是准备挪位置；旋转保持住，别一点就归零。
                            boardShip = ship.id
                            boardAim = nil
                        } label: {
                            HStack(spacing: 4) {
                                Text(ship.label)
                                    .font(.system(size: 12, weight: .semibold))
                                Text("\(ship.len) 格")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.5))
                                if ship.placed {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                }
                            }
                            .foregroundStyle(ship.placed ? Color.white.opacity(0.35) : .white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                (boardShip == ship.id ? Color(hex: 0x3FA9F5) : Color.white.opacity(0.08)),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(b.submitted)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    if let ship = b.fleet.first(where: { $0.isShape }) {
                        shapePreview(ship, rot: boardRot)
                    }
                    Button {
                        boardRot = (boardRot + 1) % 4
                    } label: {
                        Text(rotLabel(b))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    if let aim = boardAim, let shipId = boardShip,
                       let ship = b.fleet.first(where: { $0.id == shipId }) {
                        Button {
                            game.deployShip(ship.id, at: aim.r, aim.c, rot: boardRot, byHead: ship.isShape)
                            boardShip = nil
                            boardAim = nil
                        } label: {
                            Text("确定")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Color(hex: 0x3FA9F5), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button { game.autoDeploy() } label: {
                        Text("一键布阵")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color(hex: 0x3FA9F5).opacity(0.5), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button { game.resetDeploy() } label: {
                        Text("重摆")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Text(b.submitted ? "已布好，等对手" : "还剩 \(b.unplaced.count) 艘")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
        } else {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    if !b.sharedBoard {
                        boardTab("对手海域", active: !showingOwn) {
                            boardOwn = false
                            boardAim = nil
                        }
                        boardTab("我的海域", active: showingOwn) {
                            boardOwn = true
                            boardAim = nil
                        }
                    }
                    Spacer()
                    if b.sharedBoard {
                        Text(b.myTurn ? "轮到你" : "等对手")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(b.myTurn ? Color(hex: 0x3DDC97) : .white.opacity(0.5))
                    } else {
                        Text("命中 \(b.hitCount)/\(b.shotCount) · 我剩 \(b.ownShipCellsLeft) 格")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                            .monospacedDigit()
                    }
                }
                boardActionRow(b, showingOwn: showingOwn)
            }
        }
    }


    /// 棋盘底部第二行：选中格子就出「取消 / 落子」，没选就一行提示。
    /// 两种状态**必须同高**：棋盘是 maxHeight: .infinity 的 GeometryReader，
    /// 这一行一长高就会把棋盘挤上去，看着像整盘抖了一下。
    private func boardActionRow(_ b: BoardView, showingOwn: Bool) -> some View {
        Group {
            if b.sharedBoard {
                if let aim = boardAim {
                    HStack(spacing: 10) {
                        Text("第 \(aim.r + 1) 行 · 第 \(aim.c + 1) 列")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                        Spacer()
                        Button { boardAim = nil } label: {
                            Text("取消")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.6))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.08), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        Button {
                            game.boardAct(b.actionId, at: aim.r, aim.c)
                            boardAim = nil
                        } label: {
                            Text(b.actionLabel)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                                .background(Color(hex: 0xD6403C).opacity(0.9), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    Text(b.myTurn ? "点一个空格选中，再点「\(b.actionLabel)」" : "等对手落子")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.4))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if showingOwn {
                Text("被打中的格子会红起来，对手看不到这里")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let aim = boardAim {
                HStack(spacing: 10) {
                    Text("第 \(aim.r + 1) 行 · 第 \(aim.c + 1) 列")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                    Button { boardAim = nil } label: {
                        Text("取消")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.6))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Button {
                        game.boardAct(b.actionId, at: aim.r, aim.c)
                        boardAim = nil
                    } label: {
                        Text(b.actionLabel)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(Color(hex: 0xD6403C).opacity(0.9), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text(b.myTurn ? "点一格选中，再点「\(b.actionLabel)」" : "等对手应付这一手")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(height: Self.boardFooterRow, alignment: .leading)
    }

    private func boardTab(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(active ? .white : .white.opacity(0.45))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(active ? Color.white.opacity(0.14) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }


    // MARK: 憋七（链接龙）

    private func chainTable(_ c: ChainView) -> some View {
        let names = Dictionary(uniqueKeysWithValues: game.seats.map { ($0.seat, $0) })
        return GeometryReader { geo in
            // 竖屏把空间给纵向：四门并成四列，每列从上往下接；横屏反过来一行一行铺开。
            let wide = geo.size.width > geo.size.height
            VStack(spacing: wide ? 6 : 10) {
                chainTopBar(c, wide: wide, names: names)
                if wide {
                    // 横屏够宽：四门花色一行一行往下摞，每行从左往右接。
                    VStack(spacing: 6) {
                        ForEach(c.chains) { slot in
                            chainRow(slot, start: c.start)
                        }
                    }
                } else {
                    // 竖屏够高：四门花色并成四列，每列从上往下接。
                    HStack(alignment: .top, spacing: 6) {
                        ForEach(c.chains) { slot in
                            chainColumn(slot, start: c.start)
                        }
                    }
                    .frame(maxHeight: .infinity)
                }
                chainBottom(c, names: names, wide: wide)
            }
            .padding(.top, 6)
            .padding(.bottom, 8)
        }
        .overlay {
            if let o = c.over {
                chainSettlement(o, c, names: names)
            }
        }
        .sheet(isPresented: $showRules) { rulesSheet }
        .onChange(of: c.chains.map { "\($0.suit)-\($0.done)" }) { _, _ in
            for slot in c.chains where slot.done {
                guard !chainDone.contains(slot.suit) else { continue }
                chainDone.insert(slot.suit)
                chainCollapsing.insert(slot.suit)
                Task { @MainActor in
                    // 先把这一门的牌收拢，再把整条通道折成一张完成牌。
                    try? await Task.sleep(nanoseconds: 520_000_000)
                    withAnimation(.easeOut(duration: 0.22)) { _ = chainCollapsing.remove(slot.suit) }
                }
            }
        }
        .onChange(of: c.chains.contains(where: { $0.done })) { _, any in
            if !any { chainDone = []; chainCollapsing = [] }
        }
        .onDisappear { restorePortrait() }
    }

    private func chainTopBar(_ c: ChainView, wide: Bool, names: [Int: GameSeat]) -> some View {
        HStack(spacing: 8) {
            Button { showRules = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "questionmark.circle")
                    Text("憋七")
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.07), in: Capsule())
            }
            .buttonStyle(.plain)

            Text("牌堆 \(c.pile)")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(c.pile > 0 ? .white.opacity(0.65) : Color(hex: 0xE8B34B))
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.05), in: Capsule())

            Spacer()

            Text(c.over == nil ? (c.myTurn ? "轮到你了" : "等 \(names[c.turn]?.name ?? "对方")") : "本局结束")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(c.myTurn && c.over == nil ? Color(hex: 0xFF6B6B) : .white.opacity(0.55))

            if game.roomTotal > 0 {
                Text("底分 \(game.roomTotal)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color(hex: 0xE8B34B))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color(hex: 0xE8B34B).opacity(0.12), in: Capsule())
            }

            Button { toggleLandscape(!wide) } label: {
                Image(systemName: wide ? "rectangle.portrait.arrowtriangle.2.inward" : "rectangle.landscape.rotate")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(6)
                    .background(Color.white.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .overlay(alignment: .bottomLeading) {
            // 积分条：谁还剩多少分，一眼能看到；轮到谁就用红线框一下。
            if !c.credits.isEmpty {
                HStack(spacing: 6) {
                    ForEach(Array(c.credits.enumerated()), id: \.offset) { seat, credit in
                        HStack(spacing: 3) {
                            Text(names[seat]?.name ?? "座位\(seat)")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.6))
                            Text("\(credit)")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(Color(hex: 0xE8B34B))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.05), in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(
                                seat == c.turn && c.over == nil ? Color(hex: 0xFF6B6B) : Color.clear,
                                lineWidth: 1
                            )
                        )
                    }
                }
                .padding(.top, 4)
                .offset(y: 24)
            }
        }
        .padding(.bottom, c.credits.isEmpty ? 0 : 26)
    }

    @ViewBuilder
    private func chainBottom(_ c: ChainView, names: [Int: GameSeat], wide: Bool) -> some View {
        if c.over != nil {
            Color.clear.frame(height: wide ? 8 : 40)
        } else {
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(c.hand) { card in
                            chainCardFace(card, big: wide)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(c.legal.contains(card.id) && c.myTurn ? Color(hex: 0x58D68D) : .white.opacity(0.08), lineWidth: 2)
                                )
                                .opacity(c.myTurn && !c.legal.contains(card.id) ? 0.55 : 1)
                                .onTapGesture {
                                    if c.myTurn, c.legal.contains(card.id) { game.chainPlay(card.id) }
                                }
                        }
                        // 横屏高度紧，摸牌/憋牌做成一张牌大小，贴在手牌最右边，别单独占一行。
                        if wide, c.myTurn, c.legal.isEmpty {
                            chainActionCard(c, big: true)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                }
                if !wide || !(c.myTurn && c.legal.isEmpty) {
                    chainActionButton(c)
                        .padding(.horizontal, 10)
                }
            }
        }
    }

    /// 没牌可接先摸；牌堆空了才允许憋。
    private func chainActionButton(_ c: ChainView) -> some View {
        let title: String
        let enabled: Bool
        if !c.myTurn {
            title = "等对方行动"
            enabled = false
        } else if !c.legal.isEmpty {
            title = "选一张能接的牌"
            enabled = false
        } else if c.canDraw {
            title = "摸一张（牌堆还剩 \(c.pile)）"
            enabled = true
        } else {
            title = c.blockedCost > 0 ? "憋一手（-\(c.blockedCost) 分）" : "憋一手（过牌）"
            enabled = true
        }
        return Button {
            guard c.myTurn, c.legal.isEmpty else { return }
            if c.canDraw { game.chainDraw() } else { game.chainPass() }
        } label: {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(enabled ? .white : .white.opacity(0.45))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    enabled ? Color(hex: c.canDraw ? 0x2F5A8C : 0x8C3A3A) : Color.white.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 12)
                )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    /// 摸一张 / 憋一手：横屏时做成一张牌，跟手牌并排。
    private func chainActionCard(_ c: ChainView, big: Bool) -> some View {
        let draw = c.canDraw
        return VStack(spacing: 3) {
            Image(systemName: draw ? "square.and.arrow.down" : "hand.raised")
                .font(.system(size: big ? 20 : 15, weight: .semibold))
            Text(draw ? "摸一张" : (c.blockedCost > 0 ? "憋一手 \(c.blockedCost)分" : "憋一手"))
                .font(.system(size: big ? 11 : 9, weight: .semibold))
            if draw {
                Text("剩 \(c.pile)")
                    .font(.system(size: 9, design: .rounded))
                    .opacity(0.75)
            }
        }
        .foregroundStyle(.white)
        .frame(width: big ? 54 : 44, height: big ? 76 : 62)
        .background(Color(hex: draw ? 0x2F5A8C : 0x8C3A3A), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.white.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        )
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onTapGesture {
            if draw { game.chainDraw() } else { game.chainPass() }
        }
    }

    /// 横屏的一列：花色头在上，已接的牌从上往下排。
    private func chainColumn(_ slot: ChainSlot, start: Int) -> some View {
        let red = slot.suit == "heart" || slot.suit == "diamond"
        return VStack(spacing: 4) {
            Text("\(slot.sym) \(slot.label)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(red ? Color(hex: 0xFF8A8A) : .white.opacity(0.85))
            if slot.started && (!slot.done || chainCollapsing.contains(slot.suit)) {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 3) {
                        ForEach(Array(slot.cards.sorted().enumerated()), id: \.offset) { _, r in
                            Text(chainRankLabel(r))
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                                .frame(minWidth: 26)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scaleEffect(chainCollapsing.contains(slot.suit) ? 0.04 : 1, anchor: spinningAnchor(slot.suit, portrait: false))
                .opacity(chainCollapsing.contains(slot.suit) ? 0 : 1)
                .animation(.easeInOut(duration: 0.46), value: chainCollapsing.contains(slot.suit))
            } else if slot.done {
                chainDoneBadge(slot, portrait: false)
                Spacer(minLength: 0)
            } else {
                Text("未开链")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.3))
                Text(chainRankLabel(start))
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.45))
                    .frame(minWidth: 26)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private func chainRow(_ slot: ChainSlot, start: Int) -> some View {
        let collapsing = chainCollapsing.contains(slot.suit)
        return HStack(spacing: 8) {
            Text("\(slot.sym) \(slot.label)")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(slot.suit == "heart" || slot.suit == "diamond" ? Color(hex: 0xFF8A8A) : .white.opacity(0.85))
                .frame(width: 54, alignment: .leading)
            if slot.started && (!slot.done || collapsing) {
                let ranks = slot.cards.sorted()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(ranks.enumerated()), id: \.offset) { _, r in
                            Text(chainRankLabel(r))
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                                .frame(minWidth: 24)
                                .padding(.vertical, 5)
                                .padding(.horizontal, 3)
                                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .scaleEffect(collapsing ? 0.04 : 1, anchor: spinningAnchor(slot.suit, portrait: true))
                .opacity(collapsing ? 0 : 1)
                .animation(.easeInOut(duration: 0.46), value: collapsing)
            } else if slot.done {
                chainDoneBadge(slot, portrait: true)
                Spacer()
            } else {
                Text("还没开链 · 出 \(chainRankLabel(start)) 起头")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.35))
                Spacer()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 6)
    }

    /// 收牌时朝自己那一侧缩进去：竖屏往左，横屏往上。
    private func spinningAnchor(_ suit: String, portrait: Bool) -> UnitPoint {
        portrait ? .leading : .top
    }

    /// 一门接完（A→K 全在）后的完成牌：牌面收成一张，点一下还能展开看。
    private func chainDoneBadge(_ slot: ChainSlot, portrait: Bool) -> some View {
        let red = slot.suit == "heart" || slot.suit == "diamond"
        return HStack(spacing: 5) {
            Text(slot.sym)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(red ? Color(hex: 0xFF8A8A) : .white.opacity(0.9))
            Text(portrait ? "\(slot.label) · A→K 已完成" : "A→K")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(hex: 0x58D68D))
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color(hex: 0x58D68D))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            LinearGradient(
                colors: [Color(hex: 0x58D68D).opacity(0.22), Color(hex: 0x58D68D).opacity(0.06)],
                startPoint: .leading, endPoint: .trailing
            ),
            in: Capsule()
        )
        .overlay(Capsule().strokeBorder(Color(hex: 0x58D68D).opacity(0.4), lineWidth: 1))
        .transition(.scale(scale: 0.7).combined(with: .opacity))
    }

    private func chainRankLabel(_ r: Int) -> String {
        switch r {
        case 1: return "A"
        case 11: return "J"
        case 12: return "Q"
        case 13: return "K"
        default: return "\(r)"
        }
    }

    private func chainCardFace(_ card: ChainCard, big: Bool = false) -> some View {
        let red = card.suit == "heart" || card.suit == "diamond"
        return VStack(spacing: 2) {
            Text(card.label)
                .font(.system(size: big ? 20 : 16, weight: .bold, design: .rounded))
            Text(card.sym)
                .font(.system(size: big ? 15 : 12))
        }
        .foregroundStyle(red ? Color(hex: 0xE04B4B) : Color(hex: 0x1B2430))
        .frame(width: big ? 54 : 44, height: big ? 76 : 62)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
    }

    /// 收局后的结算卡：谁剩几张、憋了几手、这局进出多少、最后还剩多少，房主能直接再开一局。
    private func chainSettlement(_ o: ChainOver, _ c: ChainView, names: [Int: GameSeat]) -> some View {
        let deltas = game.lastDeltas
        let seatCount = o.remaining.count
        let rows = (0..<seatCount).map { seat -> (Int, Int, Int, Int?, Int?) in
            let stuck = c.blockedAll.indices.contains(seat) ? c.blockedAll[seat] : 0
            let delta = deltas[seat]
            let credit = c.credits.indices.contains(seat) ? c.credits[seat] : nil
            return (seat, o.remaining[seat], stuck, delta, credit)
        }.sorted { ($0.3 ?? 0) > ($1.3 ?? 0) }
        let winNames = o.winners.map { names[$0]?.name ?? "座位\($0)" }.joined(separator: "、")
        return ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 10) {
                VStack(spacing: 3) {
                    Text("本局结束")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(Color(hex: 0xE8B34B))
                    Text(winNames.isEmpty ? "这局没人走通" : "\(winNames) 剩得最少，收走这一池")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                }
                VStack(spacing: 5) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        let (seat, left, stuck, delta, credit) = row
                        HStack(spacing: 8) {
                            Text(names[seat]?.name ?? "座位\(seat)")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 76, alignment: .leading)
                            Text("剩 \(left) 张")
                                .font(.system(size: 12, design: .rounded))
                                .foregroundStyle(.white.opacity(0.65))
                            if stuck > 0 {
                                Text("憋 \(stuck) 手")
                                    .font(.system(size: 11, design: .rounded))
                                    .foregroundStyle(Color(hex: 0xFFB86B))
                            }
                            Spacer()
                            if let d = delta, d != 0 {
                                Text(d > 0 ? "+\(d)" : "\(d)")
                                    .font(.system(size: 14, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(d > 0 ? Color(hex: 0x58D68D) : Color(hex: 0xFF6B6B))
                            } else if game.roomTotal > 0 {
                                Text("±0")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            if let credit, game.roomTotal > 0 {
                                Text("余 \(credit)")
                                    .font(.system(size: 11, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.white.opacity(0.5))
                                    .frame(width: 58, alignment: .trailing)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                    }
                }
                if game.roomTotal > 0 && deltas.isEmpty {
                    Text("这局没有产生分数变化")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }
                if game.isHost {
                    primaryButton(title: "再来一局", enabled: true) { game.restart() }
                        .padding(.top, 2)
                } else {
                    Text("等房主再开一局")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
            .padding(16)
            .frame(maxWidth: 360)
            .background(Color(hex: 0x1B2430), in: RoundedRectangle(cornerRadius: 18))
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
            .padding(.horizontal, 18)
        }
        .transition(.opacity)
    }

    // MARK: 德州


    private func holdemTable(_ h: HoldemView) -> some View {
        let names = Dictionary(uniqueKeysWithValues: game.seats.map { ($0.seat, $0) })
        let deltas = game.lastDeltas
        let moves = creditTransfers(deltas)
        let dots = h.seats.map { row -> SeatDot in
            let info = names[row.seat]
            let mine = row.seat == h.seat
            // 结算时先按老余额显示，飞完再跳到新值。
            let fresh = h.credits.indices.contains(row.seat) ? h.credits[row.seat] : nil
            let shown = holdemBalanceNew ? fresh : fresh.map { $0 - (deltas[row.seat] ?? 0) }
            return SeatDot(
                seat: row.seat,
                name: info?.name ?? (mine ? "我" : "座位\(row.seat)"),
                host: info?.host ?? (row.seat == 0),
                online: info?.online ?? true,
                alive: !row.folded,
                tag: row.folded ? "弃牌" : nil,
                count: nil,
                credits: game.roomTotal > 0 && !h.credits.isEmpty ? shown : nil,
                paused: game.pausedSeats.contains(row.seat)
            )
        }
        return GeometryReader { geo in
            // 横屏：牌桌铺开、手牌大一档，操作按钮竖在右侧。
            let wide = geo.size.width > geo.size.height
            VStack(spacing: wide ? 4 : 8) {
                holdemTopBar(h, wide: wide, names: names) { toggleLandscape(!wide) }
                if h.over != nil { holdemBanner(h, names: names) }
                SeatRing(
                    seats: dots,
                    mySeat: h.seat,
                    speaking: h.over == nil ? h.turn : nil,
                    transfers: holdemFlying ? moves : [],
                    flashSeats: holdemFlash
                ) {
                    holdemCenter(h, wide: wide)
                }
                .frame(maxHeight: .infinity)
                if h.over != nil {
                    holdemResult(names: names)
                } else {
                    holdemHand(h, wide: wide)
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 6)
        }
        .task(id: "holdem-\(h.over?.pot ?? -1)-\(h.credits)") {
            guard h.over != nil else {
                holdemFlying = false
                holdemFlash = []
                holdemBalanceNew = false
                return
            }
            holdemBalanceNew = false
            holdemFlash = []
            holdemFlying = !moves.isEmpty
            guard holdemFlying else {
                holdemBalanceNew = true
                return
            }
            // 输家的分先飞到赢家，落袋后余额跳到新值，最后闪一下。
            try? await Task.sleep(nanoseconds: 820_000_000)
            withAnimation(.easeOut(duration: 0.26)) {
                holdemBalanceNew = true
                holdemFlying = false
            }
            try? await Task.sleep(nanoseconds: 170_000_000)
            holdemFlash = Set(deltas.filter { $0.value != 0 }.keys)
            try? await Task.sleep(nanoseconds: 620_000_000)
            withAnimation(.easeOut(duration: 0.3)) { holdemFlash = [] }
        }
        .sheet(isPresented: $showRules) { rulesSheet }
        .onDisappear { restorePortrait() }
    }

    /// 顶栏：玩法说明、第几条街、底池，右边一个横竖屏切换。
    private func holdemTopBar(_ h: HoldemView, wide: Bool, names: [Int: GameSeat], rotate: @escaping () -> Void) -> some View {
        let rounds = ["翻牌前", "翻牌", "转牌", "河牌"]
        return HStack(spacing: 8) {
            Button { showRules = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 14, weight: .semibold))
                    Text(h.over == nil ? "德州" : "本局结束")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.07), in: Capsule())
            }
            .buttonStyle(.plain)

            Text(rounds[min(h.round, 3)])
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color(hex: 0x58A6FF))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(hex: 0x58A6FF).opacity(0.15), in: Capsule())

            Text("底池 \(h.pot)")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(Color(hex: 0xE8B34B))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(hex: 0xE8B34B).opacity(0.15), in: Capsule())

            Spacer()

            Button(action: rotate) {
                Image(systemName: wide ? "rectangle.portrait" : "rectangle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(6)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 6)
    }

    /// 桌面中央：公共牌 + 底池 + 等谁行动。
    private func holdemCenter(_ h: HoldemView, wide: Bool) -> some View {
        VStack(spacing: wide ? 5 : 7) {
            HStack(spacing: 4) {
                ForEach(0..<5, id: \.self) { i in
                    if i < h.community.count {
                        chainCardFace(h.community[i], big: wide)
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [3]))
                            .frame(width: wide ? 50 : 40, height: wide ? 70 : 56)
                    }
                }
            }
            if h.over == nil {
                Text(h.myTurn ? "轮到你" : "等 \(holdemName(h.turn))")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(h.myTurn ? Color(hex: 0x3DDC97) : .white.opacity(0.45))
                if h.toCall > 0 {
                    Text("要跟 \(h.toCall)")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
        }
    }

    private func holdemName(_ seat: Int) -> String {
        if seat == game.mySeat { return "我" }
        return game.seats.first(where: { $0.seat == seat })?.name ?? "座位\(seat)"
    }

    /// 结算横幅：谁赢、什么牌、赢多少，外加每家这一局的增减。
    private func holdemBanner(_ h: HoldemView, names: [Int: GameSeat]) -> some View {
        let o = h.over
        let winNames = (o?.winners ?? []).map { names[$0]?.name ?? holdemName($0) }.joined(separator: "、")
        return VStack(spacing: 3) {
            HStack(spacing: 8) {
                Text(winNames.isEmpty ? "本局结束" : "\(winNames) 赢")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color(hex: 0xE8B34B))
                if let o, !o.hand.isEmpty {
                    Text(o.hand)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            if let o, o.won > 0 {
                Text("赢得 \(o.won)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
            }
            if !game.lastDeltas.isEmpty {
                Text(game.lastDeltas.filter { $0.value != 0 }.sorted { $0.key < $1.key }
                    .map { "\(holdemName($0.key)) \($0.value > 0 ? "+" : "") \($0.value)" }
                    .joined(separator: " · "))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
            } else if game.roomTotal > 0 {
                Text("这局没有产生分数变化")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            } else {
                Text("纯玩局 · 不计分")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 6)
    }

    private func holdemResult(names: [Int: GameSeat]) -> some View {
        VStack(spacing: 6) {
            if game.roomTotal > 0 {
                Text(seatBalances)
                    .font(.system(size: 11, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.6))
            }
            if game.isHost {
                primaryButton(title: "再来一局", enabled: true) { game.restart() }
                    .padding(.top, 4)
            } else {
                Text("等房主再开一局")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(.horizontal, 6)
    }

    /// 自己的底牌 + 操作按钮（跟注/过牌/加注/弃牌）。
    private func holdemHand(_ h: HoldemView, wide: Bool) -> some View {
        let cards = HStack(spacing: 8) {
            ForEach(h.hand) { card in chainCardFace(card, big: wide) }
            if h.hand.isEmpty {
                Text("本局结束")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.4))
            }
        }
        let buttons = Group {
            if h.myTurn {
                if wide {
                    VStack(spacing: 4) {
                        holdemButton("弃牌", tint: 0x8C3A3A) { game.holdem("fold") }
                        if h.toCall > 0 {
                            holdemButton("跟注 \(h.toCall)", tint: 0x2F6F4F) { game.holdem("call") }
                        } else {
                            holdemButton("过牌", tint: 0x2F4F6F) { game.holdem("check") }
                        }
                        holdemButton("加注 \(h.minRaise)", tint: 0x6F5A2F) { game.holdem("raise", amount: h.minRaise) }
                    }
                    .frame(width: 104)
                } else {
                    HStack(spacing: 8) {
                        holdemButton("弃牌", tint: 0x8C3A3A) { game.holdem("fold") }
                        if h.toCall > 0 {
                            holdemButton("跟注 \(h.toCall)", tint: 0x2F6F4F) { game.holdem("call") }
                        } else {
                            holdemButton("过牌", tint: 0x2F4F6F) { game.holdem("check") }
                        }
                        holdemButton("加注 \(h.minRaise)", tint: 0x6F5A2F) { game.holdem("raise", amount: h.minRaise) }
                    }
                }
            } else {
                Text("等 \(holdemName(h.turn)) 行动…")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
        }
        return Group {
            if wide {
                HStack(alignment: .center, spacing: 8) { cards; buttons }
            } else {
                VStack(spacing: 8) { cards; buttons }
            }
        }
        .padding(.horizontal, 6)
    }

    private func holdemButton(_ title: String, tint: UInt32, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(Color(hex: tint), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    // MARK: 结算（仍是一张牌桌）

    /// 结算页：牌桌不动，顶上盖一条结果横幅，分从输家飞到赢家，最后余额闪一下。
    private func settlement(_ outcome: GameOutcome) -> some View {
        let v = game.view
        let balances = (v?.credits.isEmpty == false) ? v!.credits : game.credits
        let transfers = creditTransfers(outcome.deltas)
        let moneyMoves = outcome.stake > 0 && !transfers.isEmpty

        let dots: [SeatDot] = (v?.seats ?? []).map { s in
            let fresh = balances.indices.contains(s.seat) ? balances[s.seat] : nil
            let shown = settleBalanceNew ? fresh : fresh.map { $0 - (outcome.deltas[s.seat] ?? 0) }
            return SeatDot(seat: s.seat, name: s.name, host: s.host, online: s.online, alive: s.alive,
                           tally: v?.tally[s.seat] ?? 0,
                           revealedRole: v?.revealed[s.seat],
                           credits: shown)
        }

        return VStack(spacing: 8) {
            settlementBanner(outcome)

            SeatRing(
                seats: dots,
                mySeat: v?.seat ?? game.mySeat,
                speaking: nil,
                ballots: v?.ballots ?? [],
                transfers: settleFlying ? transfers : [],
                flashSeats: settleFlash,
                showTally: !(v?.tally.isEmpty ?? true)
            ) {
                settlementCenter(outcome)
            }
            .frame(maxHeight: .infinity)

            if game.isHost {
                primaryButton(title: "再来一局", enabled: true) {
                    game.restart()
                }
            } else {
                Text("等房主再开一局")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 6)
        .task(id: "\(outcome.pairA)|\(outcome.pairB)|\(outcome.rounds)|\(outcome.deltaLine)") {
            settleBalanceNew = false
            settleFlying = moneyMoves
            settleFlash = []
            guard moneyMoves else {
                settleBalanceNew = true
                return
            }
            try? await Task.sleep(nanoseconds: 820_000_000)
            withAnimation(.easeOut(duration: 0.26)) {
                settleBalanceNew = true
                settleFlying = false
            }
            try? await Task.sleep(nanoseconds: 170_000_000)
            settleFlash = Set(outcome.deltas.filter { $0.value != 0 }.keys)
            try? await Task.sleep(nanoseconds: 620_000_000)
            withAnimation(.easeOut(duration: 0.3)) { settleFlash = [] }
        }
    }

    private func settlementBanner(_ o: GameOutcome) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                Text(o.title)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(o.isUndercoverWin ? Color(hex: 0xB98CFF) : Color(hex: 0x3DDC97))
                if o.stake > 0 {
                    Text("底分 \(o.stake)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(hex: 0xE8B34B))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color(hex: 0xE8B34B).opacity(0.15), in: Capsule())
                }
            }
            Text("平民词「\(o.pairA)」 · 卧底词「\(o.pairB)」")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.72))
            Text("共 \(o.rounds) 轮 · 平民 \(o.civilians) 人 · 卧底 \(o.undercovers) 人")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, 9)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
    }

    private func settlementCenter(_ outcome: GameOutcome) -> some View {
        VStack(spacing: 5) {
            if outcome.stake > 0, !outcome.deltas.isEmpty {
                Text(outcome.isUndercoverWin ? "卧底阵营收分" : "平民阵营收分")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                Text(outcome.deltaLine)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color(hex: 0xE8B34B))
                    .multilineTextAlignment(.center)
            } else if outcome.stake > 0 {
                Text("这局没有产生分数变化")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            } else {
                Text("纯玩局 · 不计分")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .padding(.horizontal, 8)
    }

    /// 把"每个座位的增减"拆成"谁付给谁多少"，用来画飞的金额牌。
    /// 与内核一致：输家按座位顺序出钱，赢家按顺序收满自己的额度。
    private func creditTransfers(_ deltas: [Int: Int]) -> [CreditTransfer] {
        let losers = deltas.filter { $0.value < 0 }.sorted { $0.key < $1.key }
        let winners = deltas.filter { $0.value > 0 }.sorted { $0.key < $1.key }
        guard !losers.isEmpty, !winners.isEmpty else { return [] }
        var remaining = winners.map { $0.value }
        var out: [CreditTransfer] = []
        var wi = 0
        for (seat, d) in losers {
            var pay = -d
            while pay > 0 && wi < winners.count {
                let take = min(pay, remaining[wi])
                if take > 0 {
                    out.append(CreditTransfer(from: seat, to: winners[wi].key, amount: take))
                    remaining[wi] -= take
                    pay -= take
                }
                if remaining[wi] == 0 { wi += 1 }
            }
        }
        return out
    }

    private func resultView(_ outcome: GameOutcome) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Text(outcome.title)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(outcome.isUndercoverWin ? Color(hex: 0xB98CFF) : Color(hex: 0x3DDC97))
            Text("平民词「\(outcome.pairA)」· 卧底词「\(outcome.pairB)」")
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            Text("共 \(outcome.rounds) 轮 · 平民 \(outcome.civilians) 人 · 卧底 \(outcome.undercovers) 人")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.5))

            if outcome.stake > 0 {
                Text("每局底分 \(outcome.stake)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(hex: 0xE8B34B).opacity(0.85))
            }

            if !game.credits.isEmpty {
                // 剩余积分：每人还剩多少，一眼看出谁快输光了。
                Text(seatBalances)
                    .font(.system(size: 12, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
            }

            if !outcome.deltas.isEmpty {
                Text(outcome.deltaLine)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
            } else if outcome.stake > 0 {
                Text("这局没有产生分数变化")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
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

    /// "房主 120 · 小明 80 · 小红 100" 这种余额行。
    private var seatBalances: String {
        let list = game.seats.map { seat in
            let name = seat.seat == game.mySeat ? "我" : seat.name
            let value = game.credits.indices.contains(seat.seat) ? game.credits[seat.seat] : 0
            return "\(name) \(value)"
        }
        return "剩余 · " + list.joined(separator: " · ")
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

// MARK: - 斗地主牌型（仅用于选中反馈与提示）

/// 内核那边有权威判定，这里只负责两件事：选中时立刻告诉玩家能不能出，
/// 以及「提示」挑一手能压的牌。判不出来就当没意见，照常发出去由房主裁定。
enum DdzRules {
    struct Group: Equatable {
        var pattern: String
        var key: Int
        var len: Int
    }

    static func patternName(_ key: String) -> String {
        switch key {
        case "single": return "单张"
        case "pair": return "对子"
        case "triple": return "三张"
        case "triple_one": return "三带一"
        case "triple_two": return "三带二"
        case "straight": return "顺子"
        case "pairs_run": return "连对"
        case "plane": return "飞机"
        case "plane_single": return "飞机带单"
        case "plane_pair": return "飞机带对"
        case "four_two": return "四带二"
        case "four_two_pairs": return "四带两对"
        case "bomb": return "炸弹"
        case "rocket": return "王炸"
        default: return key
        }
    }

    static func classify(_ cards: [DdzCard]) -> Group? {
        let n = cards.count
        guard n > 0 else { return nil }
        var count: [Int: Int] = [:]
        for c in cards { count[c.rank, default: 0] += 1 }
        let ranks = count.keys.sorted()

        if n == 2, count[16] == 1, count[17] == 1 {
            return Group(pattern: "rocket", key: 17, len: 2)
        }
        if n == 4, ranks.count == 1 {
            return Group(pattern: "bomb", key: ranks[0], len: 4)
        }
        if n == 1 { return Group(pattern: "single", key: ranks[0], len: 1) }
        if n == 2, ranks.count == 1 { return Group(pattern: "pair", key: ranks[0], len: 2) }
        if n == 3, ranks.count == 1 { return Group(pattern: "triple", key: ranks[0], len: 3) }

        if let trio = ranks.first(where: { count[$0] == 3 }) {
            if n == 4, count.values.sorted() == [1, 3] {
                return Group(pattern: "triple_one", key: trio, len: 4)
            }
            if n == 5, count.values.sorted() == [2, 3] {
                return Group(pattern: "triple_two", key: trio, len: 5)
            }
        }

        // 顺子：五张起、全是单张、连续、不含 2 和王。
        if n >= 5, ranks.count == n, ranks.last! < 15, isRun(ranks) {
            return Group(pattern: "straight", key: ranks.last!, len: n)
        }
        // 连对：三对起、都成对、连续、不含 2 和王。
        if n >= 6, n % 2 == 0, count.values.allSatisfy({ $0 == 2 }),
           ranks.last! < 15, isRun(ranks) {
            return Group(pattern: "pairs_run", key: ranks.last!, len: n)
        }
        return nil
    }

    private static func isRun(_ ranks: [Int]) -> Bool {
        guard ranks.count > 1 else { return false }
        for i in 1..<ranks.count where ranks[i] != ranks[i - 1] + 1 {
            return false
        }
        return true
    }

    /// 判得出来且明确压不过时给一句原因；返回 nil 表示可以出。
    static func blocked(_ mine: Group?, by last: DdzPlay?) -> String? {
        guard let mine, let last else { return nil }
        let lastLen = last.cards.count
        if mine.pattern == "rocket" { return nil }
        if last.pattern == "bomb" {
            if mine.pattern == "bomb", mine.len == lastLen, mine.key > last.key { return nil }
            return "压不过炸弹"
        }
        if mine.pattern == "bomb" { return nil }
        if mine.pattern != last.pattern || mine.len != lastLen { return "牌型不对" }
        if mine.key <= last.key { return "点数不够大" }
        return nil
    }

    /// 挑一手能出的牌：跟牌找同型最小能压的，压不过再炸弹、王炸；领出给最小单张。
    static func hint(hand: [DdzCard], last: DdzPlay?) -> [String]? {
        var byRank: [Int: [DdzCard]] = [:]
        for c in hand { byRank[c.rank, default: []].append(c) }
        let ranks = byRank.keys.sorted()

        func take(_ rank: Int, _ n: Int) -> [String]? {
            guard let list = byRank[rank], list.count >= n else { return nil }
            return list.prefix(n).map { $0.id }
        }

        guard let last else {
            guard let low = ranks.first else { return nil }
            return take(low, 1)
        }

        let pattern = last.pattern
        switch pattern {
        case "single", "pair", "triple":
            let n = pattern == "single" ? 1 : (pattern == "pair" ? 2 : 3)
            if let r = ranks.first(where: { $0 > last.key && (byRank[$0]?.count ?? 0) >= n }),
               let ids = take(r, n) {
                return ids
            }
        case "triple_one":
            if let r = ranks.first(where: { $0 > last.key && (byRank[$0]?.count ?? 0) >= 3 }),
               let trio = take(r, 3),
               let kick = ranks.first(where: { $0 != r && (byRank[$0]?.count ?? 0) >= 1 }),
               let one = take(kick, 1) {
                return trio + one
            }
        case "triple_two":
            if let r = ranks.first(where: { $0 > last.key && (byRank[$0]?.count ?? 0) >= 3 }),
               let trio = take(r, 3),
               let pair = ranks.first(where: { $0 != r && (byRank[$0]?.count ?? 0) >= 2 }),
               let two = take(pair, 2) {
                return trio + two
            }
        case "bomb":
            if let r = ranks.first(where: { $0 > last.key && (byRank[$0]?.count ?? 0) == 4 }),
               let ids = take(r, 4) {
                return ids
            }
        case "straight", "pairs_run":
            break
        default:
            break
        }

        // 炸弹（对手不是炸弹时随便一个；是炸弹时要更大的，上面试过了）
        if pattern != "bomb",
           let r = ranks.first(where: { (byRank[$0]?.count ?? 0) == 4 }),
           let ids = take(r, 4) {
            return ids
        }
        if let small = byRank[16]?.first, let big = byRank[17]?.first {
            return [small.id, big.id]
        }
        return nil
    }
}
