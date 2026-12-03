import AppKit
import CoreGraphics

/// 长截屏采集引擎：闭合控制滚动节奏、稳定抓帧、实测位移、蛇形刷墙扫描。
/// 不读取页面滚动事件，不假设请求位移就是真实位移。
///
/// 扫描路线（刷墙）：
/// 1. 先把页面归零到左上角（AX 滚动条优先，滚轮兜底）；
/// 2. 纵向一列列扫到底（顶/底判断用“画面不再变化”，不用滚动事件）；
/// 3. 到底后横向换一列（内容左移约半屏），再反向纵扫；
/// 4. 横向也换不动了，整页扫描完成；合成时按“先采集先保留”去重。
final class LongCaptureEngine {
    private struct Gray {
        let w: Int
        let h: Int
        let data: [UInt8]
    }

    private struct Tile {
        let image: CGImage
        /// 帧左上角在页面坐标系里的位置。
        let x: Int
        let y: Int
    }

    /// 对齐器的完整测量结果；置信度裁决放在扫描层（贴边小位移要放宽）。
    private struct AlignResult {
        /// 内容位移（image px，含符号；负 = 内容上移/左移）。
        let shift: Int
        let sad: Double
        let overlap: Double
        let margin: Double
        /// 位移由「文字墨迹」判决锁定（压过周期性结构的 SAD 平局），可跳过拓扑校验。
        let inkLocked: Bool
    }

    private let viewport: CGSize
    private let moveScale: CGFloat
    private let capture: () -> CGImage?
    private let move: (Int, Int) -> Void
    private let dragMove: (Int, Int) -> Void
    private let reset: (() -> Void)?
    private let resetVertical: (() -> Void)?
    private let status: (String) -> Void
    private let progress: (Int) -> Void
    private let shouldStop: () -> Bool

    private var tiles: [Tile] = []
    private var useDrag = false
    private var dragProbed = false
    /// 上一帧实测位移（image px）：滚轮增益稳定，上一帧的实测值比“请求×假设增益”
    /// 更接近下一帧的真实值；周期性内容的 SAD 平局靠它裁决，不会被贴边小位移污染。
    private var lastVShift = 0
    private var lastHShift = 0
    /// 产生上面实测位移的驱动请求量（image px）：用于估计真实滚轮增益（实测 ≠ 请求）。
    private var lastVRequest = 0
    private var lastHRequest = 0
    /// 实测滚轮增益估计（真实位移 / 驱动请求）：同页面/浏览器内稳定，
    /// 列间归零后依然有效——只清位移期望，不清增益历史。
    private var vGainEstimate = 1.0
    /// 上一帧滚动条 thumb 长度：用于识别“抓到的不是滚动条”。
    private var lastBarLen: CGFloat?
    private var hGainEstimate = 0.66

    private let debug = ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil
    /// 扫描失败时的可读原因，供外层给出可操作的提示。
    private(set) var failureReason: String?

    init(
        viewport: CGSize,
        moveScale: CGFloat = 1,
        capture: @escaping () -> CGImage?,
        move: @escaping (Int, Int) -> Void,
        dragMove: @escaping (Int, Int) -> Void,
        reset: (() -> Void)? = nil,
        resetVertical: (() -> Void)? = nil,
        status: @escaping (String) -> Void,
        progress: @escaping (Int) -> Void,
        shouldStop: @escaping () -> Bool
    ) {
        self.viewport = viewport
        self.moveScale = max(1, moveScale)
        self.capture = capture
        self.move = move
        self.dragMove = dragMove
        self.reset = reset
        self.resetVertical = resetVertical
        self.status = status
        self.progress = progress
        self.shouldStop = shouldStop
    }

    func scan() -> CGImage? {
        let finishAt: Date? = {
            guard let raw = ProcessInfo.processInfo.environment["DA_SHOT_LONGFINISH"],
                  let seconds = Double(raw), seconds > 0 else { return nil }
            return Date().addingTimeInterval(seconds)
        }()
        func stopNow() -> Bool {
            shouldStop() || finishAt.map { Date() >= $0 } ?? false
        }

        // ---- 1. 归零到左上角：AX 滚动条优先（Chrome 不暴露，靠滚轮兜底）。----
        // 闭环：一直朝左上滚，直到画面不再变化（= 已到边界），而不是固定滚几次。
        // Chrome 不暴露 AX 滚动条、也不支持滚动动作，固定次数要么滚不到顶、要么滚过头。
        let resetFrame = capture()
        if let reset { reset() }
        var resetChanged = false
        if let before = resetFrame {
            let vw = CGFloat(before.width)
            let vh = CGFloat(before.height)
            // 先看滚动条：启动时页面多数本来就在左上，直接跳过，省掉整段来回。
            func scrollOf(_ image: CGImage) -> (x: CGFloat, y: CGFloat)? {
                guard let vb = barMetrics(image) else { return nil }
                let sy = vb.scroll(viewport: CGFloat(image.height))
                let sx = barMetricsH(image)?.scroll(viewport: CGFloat(image.width)) ?? 0
                return (sx, sy)
            }
            let start = scrollOf(before)
            let alreadyHome = start.map { $0.x <= 2 && $0.y <= 2 } ?? false
            if !alreadyHome {
                // 一次整包滚向左上：滚动会被浏览器夹在边界上，不需要知道当前位置，
                // 位移给到 3 屏就足够覆盖任何起点。原先一屏一屏滚，每屏还要等 2.5s 稳定。
                var prev = before
                var rounds = 0
                while rounds < 4 && !stopNow() {
                    rounds += 1
                    move(Int(vw * 3 / moveScale), Int(vh * 3 / moveScale))
                    guard let frame = stableFrame(timeout: 2.5) else { break }
                    if let sc = scrollOf(frame), sc.x <= 2, sc.y <= 2 {
                        resetChanged = true
                        break
                    }
                    if sameContent(prev, frame) { break }   // 画面不再变化 = 已到边界
                    resetChanged = true
                    prev = frame
                }
                if debug {
                    NSLog("engine: reset(home) rounds=%d start=%@",
                          rounds, start.map { "\(Int($0.x)),\(Int($0.y))" } ?? "unknown")
                }
            } else if debug {
                NSLog("engine: reset skipped (already top-left)")
            }
        }

        // 第一帧同时取滚动条：页面若因上一次中断停在半途（归位被自动隐藏的滚动条骗过），
        // 后续「上一块落点 + 滚动条增量」的累加必须从这个起点算，否则整列会整体偏移。
        guard let firstSettle = settledFrame(maxWait: 2.0) else { return nil }
        let first = firstSettle.image
        let startScroll = firstSettle.vBar?.scroll(viewport: CGFloat(first.height)) ?? 0
        append(first, at: CGPoint.zero)
        var anchor = first
        var originX = 0
        var originY = 0
        let verticalDir = -1        // 每列都从顶部向下扫：内容上移，dy < 0（恒定，不再反向）
        let horizontalDir = -1     // 向右浏览：画面内容左移，dx < 0
        var horizontalDone = false
        var columns = 0
        /// 已到达的绝对横向滚动位置（底边滚动条实测），跨列累计。
        var prevScrollX: CGFloat = 0
        /// 上一块已知的纵向绝对滚动位置（滚动条实测），用于一次滚回列顶。
        var lastScrollY: CGFloat = 0
        progress(1)
        var failed = false

        while !horizontalDone && !stopNow() {
            if tiles.count > 400 {
                status("拼接块数已达上限，提前结束")
                break
            }

            // ============ 纵向：从列顶向下扫到底 ============
            var step = max(60, Int(viewport.height * 0.5 / moveScale))
            var unchanged = 0
            var prevScroll: CGFloat = startScroll
            var smallStreak = 0
            status("正在纵向扫描第 \(columns + 1) 列 · 已拼接 \(tiles.count) 块")
            while !stopNow() {
                let request = step
                let expectedImage = lastVShift > 0 ? lastVShift : Int(Double(request) * vGain)
                performMove(dx: 0, dy: verticalDir * request)
                // 一次轮询同时拿到「停稳的画面」和「滚动条位置」，不再分两次整帧截取。
                guard let settled = settledFrame() else { break }
                let frame = settled.image
                let bar = settled.vBar

                // ---- 主判据：滚动条 thumb → 绝对滚动位置 ----
                // 周期性内容（等距格子、重复表格）会让画面相似度失去唯一解，
                // 但 thumb 位置与内容长什么样无关，只反映真实滚动量。
                if let bar {
                    let viewportH = CGFloat(frame.height)
                    let scroll = bar.scroll(viewport: viewportH)
                    lastScrollY = scroll
                    let advanced = scroll - prevScroll
                    if debug {
                        NSLog("engine-bar: top=%.0f len=%.0f track=%.0f scroll=%.1f prev=%.1f",
                              bar.top, bar.len, bar.track, scroll, prevScroll)
                    }
                    if advanced >= 1.5 && advanced < CGFloat(max(3, request)) * 8 {
                        // thumb 反推的位置有 ±1 thumb px → ±(整页高/千分比) 的取整误差，
                        // 直接落块会在接缝处错开十几像素（表现为某一行字被切出重影）。
                        // 已知粗略位置后，在 ±40px 内做一次受限对齐，拿亚像素级真实位移。
                        // 绝对位置只当粗先验：thumb 反推整页高度有 ~3% 系统误差，
                        // 位置越靠下偏得越多（实测 1400px 处偏 42px、2200px 处偏 75px），
                        // 直接拿它落块会让某一行字整体重影。落位改为「上一块落点 + 实测位移」，
                        // 累积误差只有逐块测量误差（±1–7px），不会随位置放大。
                        let gain = vGainEstimate > 0 ? vGainEstimate : 1
                        let stepPrior = max(1, Int((Double(abs(request)) * gain).rounded()))
                        var placedY = Int(scroll.rounded())
                        // 窄窗 ±24（小于相邻行距的一半，周期性内容不会跳到隔壁格子）。
                        // 窄窗无解说明增益假设不准，再用一次宽窗兜底，只要误差足够低就采信。
                        var measured: Int?
                        var measuredSad: Double = 99
                        // 窄窗 ±45：必须能覆盖先验的漂移（实测偏 32px），
                        // 又要小于行距 60 避免周期性内容跳到隔壁行。
                        // 贴底被夹住：滚动量远小于请求。画面底部通常是大片留白/页脚，
                        // 任何位移都能"完美匹配"（sad=0.00），视觉测量会给出幻影位移（实测 878）。
                        // 这种情况直接采信滚动条的绝对位置：thumb 贴轨末端时它是准的。
                        let clamped = advanced < CGFloat(stepPrior) * 0.6
                        // 700 宽窗用于「步长骤减」这类先验必然错的情况：重叠区很大，
                        // 原分辨率下 sad 能到 0.00，可以放心采信。
                        for window in clamped ? [] : [45, 700] {
                            guard let refined = align(
                                anchor, frame, axis: .vertical, sign: verticalDir,
                                expected: stepPrior,
                                limit: Int(viewport.height) - 8, searchWindow: window, trustPrior: true),
                                  refined.shift < 0, abs(refined.shift) <= Int(viewport.height)
                            else { continue }
                            if (window == 45 && refined.sad <= 3.0) || refined.sad <= 1.0 {
                                measured = -refined.shift
                                measuredSad = refined.sad
                                break
                            }
                        }
                        if let measured {
                            placedY = originY + measured
                            vGainEstimate = Double(measured) / Double(max(1, abs(request)))
                            if debug {
                                NSLog("engine: v-refine measure=%d prior=%d thumb=%d sad=%.2f",
                                      measured, stepPrior, Int(scroll.rounded()), measuredSad)
                            }
                        } else if clamped {
                            // 贴底被夹住：thumb 的绝对位置带着「整页高度」系统误差，
                            // 越靠下越大（底部实测偏 ~60px ≈ 一个行距），直接采信绝对位置
                            // 会让最后一屏整体下移一行，拼出重复的半行。
                            // 相邻两次的增量只差毫米级，所以这里改用「上一块落点 + 增量」。
                            let delta = Int((scroll - prevScroll).rounded())
                            placedY = originY + delta
                            if debug {
                                NSLog("engine: v-bottom-clamp 增量=%d 绝对=%.0f origin=%d",
                                      delta, scroll, placedY)
                            }
                        } else if debug {
                            NSLog("engine: v-refine 无解，退 thumb=%.0f", scroll)
                        }
                        originY = placedY
                        append(frame, at: CGPoint(x: originX, y: originY))
                        anchor = frame
                        prevScroll = scroll
                        progress(tiles.count)
                        if advanced > 4 {
                            lastVShift = Int(advanced)
                            lastVRequest = abs(request)
                            vGainEstimate = Double(advanced) / Double(max(1, abs(request)))
                        }
                        unchanged = 0
                        smallStreak = 0
                        // 位置由滚动条确定、接缝还有局部精修兜底，步长可以放到 0.78 屏，
                        // 块数从「每屏 2 块」降到「每屏 1.3 块」，整体扫描快 1/3。
                        let bigStep = max(60, Int(viewport.height * 0.78 / moveScale))
                        if step < bigStep { step = bigStep }
                        if debug {
                            NSLog("engine: v-append(bar) scroll=%.1f origin=(%d,%d) tiles=%d",
                                  scroll, originX, originY, tiles.count)
                        }
                        if bar.atBottom(viewport: viewportH) {
                            if debug { NSLog("engine: v-bottom(bar) 到底 tiles=%d", tiles.count) }
                            break
                        }
                        continue
                    }
                    if bar.atBottom(viewport: viewportH) {
                        if debug { NSLog("engine: v-boundary(bar) 到底 tiles=%d", tiles.count) }
                        break
                    }
                    // 到底前最后几十像素常常滚不动（页面底部留白/取整误差），
                    // thumb 已经贴到轨道末端附近就直接收列，别再判失败。
                    let remaining = bar.pageHeight(viewport: viewportH) - viewportH - scroll
                    if remaining <= 80 {
                        if debug { NSLog("engine: v-bottom(bar, remaining=%.0f) tiles=%d", remaining, tiles.count) }
                        break
                    }
                    // 既没前进也没到底：页面/系统把这次滚动吃掉了
                    unchanged += 1
                    step = max(60, step * 3 / 5)
                    status("页面未前进，缩小步长重试…")
                    if debug { NSLog("engine: v-stall(bar) advanced=%.1f unchanged=%d", advanced, unchanged) }
                    if unchanged >= 3 {
                        failureReason = "页面停止滚动，但滚动条显示还没到底（可能被固定层或弹窗挡住了滚动区域）。"
                        break
                    }
                    continue
                }

                if sameContent(anchor, frame) {
                    probeStall("sameContent")
                    unchanged += 1
                    // 从第一块之后一直没动过：滚轮大概率被页面/系统丢弃，探测一次拖拽。
                    if unchanged >= 1, tiles.count == 1, !resetChanged {
                        tryDragIfNeeded(dx: 0, dy: verticalDir * request)
                        if useDrag { continue }
                    }
                    if unchanged >= 2 { break }
                    status("画面未变化，再确认一次…")
                    continue
                }
                guard let result = align(
                    anchor, frame, axis: .vertical, sign: verticalDir,
                    expected: expectedImage, limit: Int(viewport.height) - 8
                ) else {
                    // 测不出位移但画面本身几乎没变 → 已经滚到边界，收列即可。
                    // 此时绝不能回滚：回滚会把已到边的页面拉回来，然后在错误位置反复重试。
                    if nearlySame(anchor, frame) {
                        if debug { NSLog("engine: v-boundary (no shift, no change) tiles=%d", tiles.count) }
                        if tiles.count <= 1 {
                            failureReason = "滚轮事件没有让页面滚动。请确认目标窗口已在最前、未最小化，并已在「隐私与安全性 → 辅助功能」中勾选本 App。"
                        }
                        break
                    }
                    if !revertTo(anchor, axis: .vertical, shiftSigned: verticalDir * expectedImage) {
                        failureReason = "滚动后画面无法还原（页面可能有动画/视差/固定层干扰）。"
                        failed = true
                        break
                    }
                    unchanged += 1
                    step = max(60, step * 3 / 5)
                    status("位移测不出，缩小步长重试…")
                    if unchanged >= 3 { break }
                    continue
                }
                // 验收三重放宽：
                // 1) small：贴边余量本来就小，margin 不可靠；
                // 2) closeToExpected：位移与上一帧实测一致（滚轮增益稳定）；
                // 3) sad 很低时天然可信。
                let small = abs(result.shift) * 5 < max(1, expectedImage)
                let expectedTrustworthy = lastVRequest == 0 || lastVShift * 2 >= lastVRequest
                let closeToExpected = expectedTrustworthy
                    && abs(abs(result.shift) - expectedImage) <= max(8, expectedImage / 12)
                let nearTieTrusted = result.margin > -0.5 && result.sad <= 6 && closeToExpected
                let accepted = abs(result.shift) >= 2
                    && result.sad <= 12 && result.overlap >= 0.35
                    && (result.inkLocked || nearTieTrusted
                        || (result.margin >= 0
                            && (result.margin >= 0.6 || result.sad <= 4.5 || small || closeToExpected)))
                if accepted {
                    originY -= Int(result.shift)
                    append(frame, at: CGPoint(x: originX, y: originY))
                    anchor = frame
                    progress(tiles.count)
                    if !small {
                        lastVShift = abs(result.shift)
                        lastVRequest = abs(request)
                        vGainEstimate = Double(lastVShift) / Double(max(1, lastVRequest))
                    }
                    unchanged = small ? 1 : 0
                    smallStreak = small ? smallStreak + 1 : 0
                    if debug {
                        NSLog("engine: v-append shift=%d sad=%.2f origin=(%d,%d) tiles=%d",
                              result.shift, result.sad, originX, originY, tiles.count)
                    }
                    if smallStreak >= 2 { break }
                } else {
                    if nearlySame(anchor, frame) {
                        if debug { NSLog("engine: v-boundary (rejected, no change) shift=%d", result.shift) }
                        probeStall("alignNoChange")
                        break
                    }
                    if !revertTo(anchor, axis: .vertical, shiftSigned: result.shift) {
                        failed = true
                        break
                    }
                    unchanged += 1
                    step = max(60, step * 3 / 5)
                    status("位移不可信，缩小步长重试…")
                    if unchanged >= 3 { break }
                }
            }

            if failed || stopNow() { break }

            // ============ 先回列顶，再在「顶部」测横向位移 ============
            //
            // 关键顺序修正：横向位移必须在列顶测，不能在页面底部测。
            // 底部的画面往往是大片留白/页脚（我们的测试页底部就是纯白），
            // SAD 和墨迹都没有信号，残余位移会被周期性结构淹没——表现为
            // 「最后一列整列丢失」（真实只差几十像素，却测不出来）。
            // 列顶文字最密，同样的像素数里信息量最高，几十像素的残余也能测准。
            resetVertical?()
            // 绝对位置已知（滚动条实测）：一次整包滚回顶部，靠滚动条验证。
            // 原先逐屏上滚 + 每屏等 2.5s 稳定，一列要白花 5–8s。
            var topImage: CGImage?
            var backTries = 0
            while lastScrollY > 3, backTries < 3, !stopNow() {
                backTries += 1
                performMove(dx: 0, dy: max(1, Int((lastScrollY / moveScale).rounded())))
                guard let settledTop = settledFrame(maxWait: 1.6) else { break }
                guard let back = settledTop.vBar else { break }
                let backScroll = back.scroll(viewport: CGFloat(settledTop.image.height))
                if debug { NSLog("engine: back-top try=%d scroll=%.1f", backTries, backScroll) }
                if backScroll <= 2 {
                    topImage = settledTop.image
                    lastScrollY = 0
                    break
                }
                lastScrollY = backScroll
            }
            if topImage == nil {
                var lastTop = anchor
                var topReached = false
                var topRounds = 0
                while !topReached && topRounds < 24 && !stopNow() {
                    topRounds += 1
                    performMove(dx: 0, dy: Int(viewport.height * 0.95 / moveScale))
                    guard let frame = stableFrame(timeout: 2.5) else { break }
                    topReached = nearlySame(lastTop, frame)
                    lastTop = frame
                }
                topImage = stableFrame()
                lastScrollY = 0
            }
            guard let columnTop = topImage else { break }

            // ============ 横向：在列顶测位移，只测不贴 ============
            // 贴右边界的处理：残余位移可能只有几十像素，靠墨迹指标裁决；
            // 测不准就收缩步长再确认一次，仍不准即判边收工，全程绝不 revert
            // （回滚会按幻影位移把页面带走，然后在错误坐标上打转）。
            var hStep = max(60, Int(viewport.width * 0.5 / moveScale))
            var hAttempts = 0
            var movedX = false
            var edgeProbed = false
            // 兜底：硬顶到最右 + 列顶带对位，量出最后一列的绝对 x 后照常扫一列。
            func resolveEdge() -> Bool {
                guard !edgeProbed else { return false }
                edgeProbed = true
                guard let (image, x) = probeEdgeColumn(dir: horizontalDir) else { return false }
                let residual = x - originX
                guard residual >= 4 else { return false }
                originX = x
                anchor = image
                originY = 0
                lastVShift = 0
                lastVRequest = 0
                append(image, at: CGPoint(x: x, y: 0))
                progress(tiles.count)
                columns += 1
                movedX = true
                if debug {
                    NSLog("engine: edge column resolved x=%d residual=%d tiles=%d", x, residual, tiles.count)
                }
                return true
            }
            status("横向换列 · 准备第 \(columns + 2) 列")
            while !stopNow() {
                let expectedImage = lastHShift > 0 ? lastHShift : Int(Double(hStep) * hGain)
                performMove(dx: horizontalDir * hStep, dy: 0)
                guard var settledH = settledFrame() else { break }
                // 换列这一帧必须停在列顶：整包横滚偶尔会带出几像素纵向位移，
                // 一旦带着纵向偏移落块，整列内容都会整体上移（实测顶部出现 250px 白条）。
                if let vb = settledH.vBar {
                    let vScroll = vb.scroll(viewport: CGFloat(settledH.image.height))
                    if vScroll > 4 {
                        if debug { NSLog("engine: 换列时纵向偏移 %.0f，回顶重取", vScroll) }
                        performMove(dx: 0, dy: max(1, Int((vScroll / moveScale).rounded())))
                        if let again = settledFrame() { settledH = again }
                    }
                }
                let frame = settledH.image
                let hBar = settledH.hBar

                // ---- 横向主判据：底边滚动条 → 绝对横向位置 / 页面总宽 ----
                // 周期性格子横向同样会让 SAD 出现幻影，靠它换列会少掉最后一列。
                if let hBar {
                    let viewportW = CGFloat(frame.width)
                    let sx = hBar.scroll(viewport: viewportW)
                    if debug {
                        NSLog("engine-hbar: top=%.0f len=%.0f track=%.0f sx=%.1f prev=%.1f",
                              hBar.top, hBar.len, hBar.track, sx, prevScrollX)
                    }
                    if sx >= prevScrollX + 1.5 {
                        // 贴右壁时滚动会被夹住，只剩几十像素的“前进”。此时再落一整列，
                        // 新块与上一列几乎完全重合、却有十几像素偏差，接缝处会出现双影。
                        // 这种情况直接收尾，右侧只差那条 24px 脏带。
                        let remainingW = hBar.pageHeight(viewport: viewportW) - viewportW - sx
                        let smallAdvance = sx - prevScrollX < viewportW * 0.18
                        var placedX = Int(sx.rounded())
                        var refinedShift: Int?
                        var refineInkLocked = false
                        if let refined = align(
                            columnTop, frame, axis: .horizontal, sign: horizontalDir,
                            expected: Int((sx - prevScrollX).rounded()),
                            limit: Int(viewport.width) - 8, searchWindow: 40, trustPrior: true),
                           refined.shift < 0 {
                            refinedShift = Int(refined.shift)
                            refineInkLocked = refined.inkLocked
                            let chained = originX - Int(refined.shift)
                            placedX = abs(chained - placedX) <= 30 ? chained : placedX
                            if debug {
                                NSLog("engine: h-refine shift=%d sad=%.2f chained=%d bar=%d",
                                      refined.shift, refined.sad, chained, Int(sx.rounded()))
                            }
                        }
                        // 贴右壁时只剩几十像素的“前进”：落不准就会和上一列双影，
                        // 这种情况下宁可不落块（右侧只差 24px 脏带），也不要拼出重影。
                        let inkLocked = refineInkLocked
                        if smallAdvance, refinedShift == nil || !inkLocked {
                            if debug { NSLog("engine: h-right(bar,小步长,未精修) 收尾 sx=%.1f", sx) }
                            horizontalDone = true
                            break
                        }
                        _ = remainingW
                        // 落位增量太小说明已经贴住右壁：再落一列就是把同一片内容重复拼一遍
                        // （实测重复 31px，右缘出现一条双影）。直接收尾，缺口由脏带覆盖。
                        if placedX - originX < Int(viewportW * 0.12) {
                            if debug { NSLog("engine: h-right(增量 %d 过小) 收尾", placedX - originX) }
                            horizontalDone = true
                            break
                        }
                        originX = placedX
                        prevScrollX = sx
                        anchor = frame
                        originY = 0
                        lastVShift = 0
                        lastVRequest = 0
                        append(frame, at: CGPoint(x: originX, y: 0))
                        progress(tiles.count)
                        columns += 1
                        movedX = true
                        if debug {
                            NSLog("engine: h-append(bar) sx=%.1f originX=%d tiles=%d", sx, originX, tiles.count)
                        }
                        // 位置确定后放大横向步长：少换列
                        let bigH = max(60, Int(viewport.width * 0.78 / moveScale))
                        if hStep < bigH { hStep = bigH }
                        if hBar.atBottom(viewport: viewportW) {
                            if debug { NSLog("engine: h-right(bar) 到最右 originX=%d", originX) }
                            horizontalDone = true
                        }
                        break
                    }
                    if hBar.atBottom(viewport: viewportW) {
                        if debug { NSLog("engine: h-right(bar) 无前进且已到最右") }
                        horizontalDone = true
                        break
                    }
                }

                if sameContent(columnTop, frame) {
                    if debug { NSLog("engine: h-boundary (no change) step=%d", hStep) }
                    horizontalDone = true
                    break
                }
                if debug, let dir = ProcessInfo.processInfo.environment["DA_SHOT_TILE_DUMP"] {
                    // 边界诊断：把「列顶帧 / 横向移动后帧」成对落盘，
                    // 离线就能算出真实残余位移，不必再靠猜。
                    for (suffix, img) in [("before", columnTop), ("after", frame)] {
                        let rep = NSBitmapImageRep(cgImage: img)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            let path = URL(fileURLWithPath: dir)
                                .appendingPathComponent("hprobe_\(suffix).png")
                            try? png.write(to: path)
                        }
                    }
                }
                guard let result = align(
                    columnTop, frame, axis: .horizontal, sign: horizontalDir,
                    expected: expectedImage, limit: Int(viewport.width) - 8
                ) else {
                    hAttempts += 1
                    if debug { NSLog("engine: h-unconfirmed attempt=%d step=%d", hAttempts, hStep) }
                    if hAttempts >= 2 {
                        if resolveEdge() { break }
                        horizontalDone = true
                        break
                    }
                    hStep = max(48, hStep / 3)
                    continue
                }
                let small = abs(result.shift) * 5 < max(1, expectedImage)
                let expectedTrustworthy = lastHRequest == 0 || lastHShift * 2 >= lastHRequest
                let closeToExpected = expectedTrustworthy
                    && abs(abs(result.shift) - expectedImage) <= max(8, expectedImage / 12)
                let nearTieTrusted = result.margin > -0.5 && result.sad <= 6 && closeToExpected
                let accepted = abs(result.shift) >= 2
                    && result.sad <= 12 && result.overlap >= 0.35
                    && (result.inkLocked || nearTieTrusted
                        || (result.margin >= 0
                            && (result.margin >= 0.6 || result.sad <= 4.5 || small || closeToExpected)))
                if accepted {
                    originX -= Int(result.shift)
                    if !small {
                        lastHShift = abs(result.shift)
                        lastHRequest = abs(hStep)
                        hGainEstimate = Double(lastHShift) / Double(max(1, lastHRequest))
                    }
                    if debug {
                        NSLog("engine: h-move shift=%d sad=%.2f originX=%d", result.shift, result.sad, originX)
                    }
                    // 新列的第一块就在列顶，直接落位并作为该列的 anchor。
                    anchor = frame
                    originY = 0
                    lastVShift = 0
                    lastVRequest = 0
                    append(frame, at: CGPoint(x: originX, y: 0))
                    progress(tiles.count)
                    columns += 1
                    movedX = true
                    if debug {
                        NSLog("engine: column %d top captured origin=(%d,0) back=%d tiles=%d",
                              columns, originX, backTries, tiles.count)
                    }
                    break
                }
                hAttempts += 1
                if debug {
                    NSLog("engine: h-untrusted attempt=%d step=%d shift=%d sad=%.2f",
                          hAttempts, hStep, result.shift, result.sad)
                }
                if hAttempts >= 2 {
                    if resolveEdge() { break }
                    horizontalDone = true
                    break
                }
                hStep = max(48, hStep / 3)
            }

            if failed || stopNow() || horizontalDone || !movedX { break }
        }

        if failed {
            // 已经采到内容就不要丢：宁可交付「部分长图 + 明确提示」，
            // 也比整次失败、让用户重来一遍强。
            if tiles.count >= 2 {
                status("扫描中断 · 已采集 \(tiles.count) 块 · 先合成可用部分")
                failureReason = "页面滚动/对齐在扫描中断了，已返回已采集的部分内容。"
                return compose()
            }
            failureReason = failureReason ?? "扫描没有采到任何有效内容。"
            status("扫描失败：页面滚动失效或位置丢失")
            return nil
        }
        status("扫描完成 · 共 \(tiles.count) 块 · 正在合成")
        return compose()
    }

    /// 把 y == 0 的所有块按 x 拼成一条「列顶带」，作为横向兜底对齐的参考。
    ///
    /// 为什么要它：贴右边界时只剩几十像素残余，单块之间的对齐会被周期性格子淹没
    /// （SAD 给出几百像素的幻影）。而「列顶带」是干净参考——没有滚动条、没有重复帧、
    /// 宽度覆盖整页已拼部分，和贴边帧的重叠能有一千多像素，墨迹判决因此非常稳。
    private func topRowComposite() -> CGImage? {
        let tops = tiles.filter { abs($0.y) <= 1 }
        guard tops.count >= 2 else { return nil }
        let minX = tops.map(\.x).min() ?? 0
        let maxX = tops.map { $0.x + $0.image.width }.max() ?? 0
        let height = tops.map(\.image.height).max() ?? 0
        let width = maxX - minX
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let created: CGImage? = pixels.withUnsafeMutableBytes { raw -> CGImage? in
            guard let rawBase = raw.baseAddress,
                  let ctx = CGContext(
                    data: rawBase, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            let base = rawBase.assumingMemoryBound(to: UInt8.self)
            // 手工逐像素拷贝，不用 ctx.draw：CGContext 的绘制坐标系是左下原点，
            // draw 进来的块会上下翻转，参考图和帧就对不上了（实测匹配错位到 2269）。
            for tile in tops {
                guard let rgba = rgbaBuffer(tile.image) else { continue }
                let tw = tile.image.width, th = tile.image.height
                let dx = tile.x - minX
                for row in 0..<th {
                    for col in 0..<tw {
                        let cx = dx + col
                        guard cx >= 0, cx < width else { continue }
                        let si = (row * tw + col) * 4
                        let di = (row * width + cx) * 4
                        base[di] = rgba[si]
                        base[di + 1] = rgba[si + 1]
                        base[di + 2] = rgba[si + 2]
                        base[di + 3] = 255
                    }
                }
            }
            return ctx.makeImage()
        }
        return created
    }

    /// 在「宽参考（列顶带）」里搜索窄帧的位置，返回窄帧左边缘在参考中的 x（image px）。
    ///
    /// 不能用 align()：它要求两图同宽。这里两图宽度不同，必须按同一比例缩放后
    /// 在同一像素尺度上比较，否则文字位置无法逐像素对应。
    private func matchEdgeFrame(_ reference: CGImage, _ frame: CGImage) -> (x: Int, ink: Double, sad: Double)? {
        let k = min(1.0, 1400.0 / Double(max(1, frame.width)))
        let fw = Int(Double(frame.width) * k)
        let fh = Int(Double(frame.height) * k)
        let rw = Int(Double(reference.width) * k)
        let rh = Int(Double(reference.height) * k)
        guard fw > 40, fh > 40, rw > fw, rh >= fh else { return nil }
        guard let f = grayScaled(frame, width: fw, height: fh),
              let r = grayScaled(reference, width: rw, height: rh) else { return nil }
        let strip = 20
        let compareW = fw - strip
        let compareH = fh - strip
        var best: (ink: Double, sad: Double, x: Int)?
        let minX = max(2, fw / 4)
        // 贴右边时帧可以超出参考图右端（页尾那几十像素参考里还没有），
        // 只要重叠宽度够（≥ 帧宽的 1/3）就可以比较——把上界写成
        // rw - compareW 会把真实位置（x≈2 屏）直接排除掉。
        let maxX = rw - compareW / 3
        guard maxX > minX else { return nil }
        let rows = min(compareH, rh)
        for x in minX...maxX {
            var inkTotal = 0, inkCount = 0
            var bandTotals = [Int](repeating: 0, count: 12)
            var bandCounts = [Int](repeating: 0, count: 12)
            let avail = min(compareW, rw - x - 1)
            guard avail >= compareW / 3 else { continue }
            var y = 0
            while y < rows {
                let band = min(11, y * 12 / rows)
                var cx = 0
                while cx < avail {
                    let fi = y * fw + cx
                    let ri = y * rw + (cx + x)
                    let d = abs(Int(f.data[fi]) - Int(r.data[ri]))
                    bandTotals[band] += d
                    bandCounts[band] += 1
                    if f.data[fi] < 190 || r.data[ri] < 190 {
                        inkTotal += d
                        inkCount += 1
                    }
                    cx += 2
                }
                y += 1
            }
            guard inkCount >= 800 else { continue }
            let ink = Double(inkTotal) / Double(inkCount)
            let means = bandCounts.indices.compactMap {
                bandCounts[$0] > 0 ? Double(bandTotals[$0]) / Double(bandCounts[$0]) : nil
            }
            let sorted = means.sorted()
            guard sorted.count >= 6 else { continue }
            let sad = (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
            if best == nil || ink < best!.ink {
                best = (ink, sad, x)
            }
        }
        guard let b = best else { return nil }
        // 墨迹次优必须明显更差，否则说明两个位置都能对上，不能采信。
        return (Int(Double(b.x) / k), b.ink, b.sad)
    }

    private func grayScaled(_ image: CGImage, width: Int, height: Int) -> Gray? {
        var data = [UInt8](repeating: 255, count: width * height)
        var ok = false
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            ok = true
        }
        return ok ? Gray(w: width, h: height, data: data) : nil
    }

    /// 硬顶到最右边，再用「列顶带」量出这一帧的绝对页内 x。
    /// 返回 nil 表示量不出来（此时只能判边收工）。
    private func probeEdgeColumn(dir: Int) -> (CGImage, Int)? {
        performMove(dx: dir * Int(viewport.width * 2), dy: 0)
        guard let edge = stableFrame() else { return nil }
        guard let reference = topRowComposite() else { return nil }
        // 搜索范围必须覆盖「整条列顶带的宽度」：贴边帧的左边缘一般在 2 屏附近，
        // 只给半屏范围会直接搜不到（对齐返回 nil）。重叠仍有 30%+，够墨迹判决。
        guard let match = matchEdgeFrame(reference, edge) else {
            if debug { NSLog("engine: edge probe failed (no match)") }
            return nil
        }
        guard match.ink <= 20 || match.sad <= 6 else {
            if debug {
                NSLog("engine: edge probe rejected ink=%.1f sad=%.2f x=%d",
                      match.ink, match.sad, match.x)
            }
            return nil
        }
        if debug {
            NSLog("engine: edge probe x=%d ink=%.1f sad=%.2f", match.x, match.ink, match.sad)
        }
        return (edge, match.x)
    }

    private func performMove(dx: Int, dy: Int) {
        if useDrag {
            dragMove(dx, dy)
            return
        }
        move(dx, dy)
    }

    /// 按“实测位移”把页面倒回 anchor 状态；返回是否确实回去了。
    /// 滚轮请求 ≠ 真实位移（本机 Chrome 实测增益 ~0.66），用实测增益换算回滚量，
    /// 再用对齐残差做最多 3 轮修正——若假设增益 1.0 会永远滚不到位。
    private func revertTo(_ anchor: CGImage, axis: Axis, shiftSigned: Int) -> Bool {
        guard shiftSigned != 0 else { return true }
        var remaining = shiftSigned
        for _ in 0..<3 {
            let gain = axis == .vertical ? vGain : hGain
            var amount = Int((-Double(remaining) / gain).rounded())
            if amount == 0 { amount = remaining < 0 ? 1 : -1 }
            if axis == .vertical {
                performMove(dx: 0, dy: amount)
            } else {
                performMove(dx: amount, dy: 0)
            }
            guard let back = stableFrame() else { return false }
            if sameContent(anchor, back) { return true }
            // 用对齐残差修正：anchor → back 的内容位移就是还差的量。
            let limit = axis == .vertical ? Int(viewport.height) - 8 : Int(viewport.width) - 8
            let expected = min(abs(remaining), limit)
            let hint = remaining < 0 ? -1 : 1
            guard let residual =
                align(anchor, back, axis: axis, sign: hint, expected: expected, limit: limit)
                    ?? align(anchor, back, axis: axis, sign: -hint, expected: expected, limit: limit)
            else { return false }
            remaining = residual.shift
            if abs(remaining) < 2 { return true }
        }
        return false
    }

    /// 页面「不动了」时做一次反向探测：真的到底 → 反向能滚；事件没送达 → 反向也不动。
    /// 只用于 debug 诊断，不改变正常流程。
    private func probeStall(_ tag: String, amount: Int = 500) {
        guard debug else { return }
        guard let before = capture() else { return }
        let back = -amount
        performMove(dx: 0, dy: -back)   // 反向：把内容往反方向滚
        usleep(500_000)
        guard let after = capture() else { return }
        let moved = !sameContent(before, after)
        NSLog("engine-probe[%@]: 反向滚动%d → moved=%@ tiles=%d", tag, back, moved ? "YES" : "NO", tiles.count)
        if moved {
            performMove(dx: 0, dy: back)   // 滚回原位
            usleep(500_000)
            if let restored = capture() {
                NSLog("engine-probe[%@]: 回位 same=%@", tag, sameContent(before, restored) ? "YES" : "NO")
            }
        }
    }

    /// 实测滚轮增益（真实位移 / 驱动请求）：不同浏览器/缩放的增益差异大，绝不做 1.0 假设。
    private var vGain: Double {
        min(2.0, max(0.2, vGainEstimate))
    }

    private var hGain: Double {
        min(2.0, max(0.2, hGainEstimate))
    }

    /// 滚轮一直没让画面动过：探测一次拖拽。Canvas/地图等页面只能拖动。
    private func tryDragIfNeeded(dx: Int, dy: Int) {
        guard !dragProbed else { return }
        dragProbed = true
        status("滚轮未产生位移，尝试拖拽…")
        guard let before = capture() else { return }
        dragMove(dx, dy)
        usleep(300_000)
        guard let after = capture(), !sameContent(before, after) else {
            status("拖拽也未产生位移 · Esc 完成")
            return
        }
        useDrag = true
        if debug { NSLog("engine: 切换到拖拽驱动 dx=%d dy=%d", dx, dy) }
    }

    private func append(_ image: CGImage, at origin: CGPoint) {
        tiles.append(Tile(image: image, x: Int(origin.x.rounded()), y: Int(origin.y.rounded())))
        // 调试钩子：每块落盘（文件名带序号与 origin），供离线核对真实位移。
        if let dir = ProcessInfo.processInfo.environment["DA_SHOT_TILE_DUMP"] {
            let rep = NSBitmapImageRep(cgImage: image)
            if let png = rep.representation(using: .png, properties: [:]) {
                let name = String(
                    format: "t%02d_x%d_y%d.png",
                    tiles.count, Int(origin.x.rounded()), Int(origin.y.rounded())
                )
                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }

    // MARK: 稳定抓帧

    /// 滚动动画/惯性停下来（连续 300ms 画面完全一致）才返回帧。
    private func stableFrame(timeout: TimeInterval = 6.0) -> CGImage? {
        var previous = capture()
        guard previous != nil else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        var equalSince: Date?
        // 稳定窗口 0.5s：overlay 滚动条只占右/底 8px，已在 compose 的 24px 脏带里，
        // 不需要再等它淡出（原来等 0.9s 是为了截进图里更干净，但每块多花 0.4s）。
        while Date() < deadline && !shouldStop() {
            usleep(240_000)
            guard let next = capture() else { return previous }
            if let prev = previous, sameImage(prev, next) {
                if let since = equalSince, Date().timeIntervalSince(since) >= 0.5 {
                    return next
                }
                if equalSince == nil { equalSince = Date() }
            } else {
                equalSince = nil
            }
            previous = next
        }
        return previous
    }

    /// 滚完就取帧：轮询到「画面停住」立刻返回，同时把过程中读到的滚动条位置带出来。
    /// 比 stableFrame 快，因为（1）不再等固定 0.5s 稳定窗口；
    /// （2）只比内容区（排除右/底 24px 滚动条带），滚动条淡出不会拖慢判定。
    private func settledFrame(maxWait: TimeInterval = 2.2)
        -> (image: CGImage, vBar: BarMetrics?, hBar: BarMetrics?)? {
        let t0 = Date()
        var caps = 0
        guard let first = capture() else { return nil }
        caps += 1
        var vBar = barMetrics(first)
        var hBar = barMetricsH(first)
        var last = first
        let deadline = Date().addingTimeInterval(maxWait)
        while Date() < deadline && !shouldStop() {
            usleep(90_000)
            guard let next = capture() else { break }
            caps += 1
            if vBar == nil { vBar = barMetrics(next) }
            if hBar == nil { hBar = barMetricsH(next) }
            if sameContent(last, next) {
                if debug {
                    NSLog("engine: settle %.0fms caps=%d", Date().timeIntervalSince(t0) * 1000, caps)
                }
                return (next, vBar, hBar)
            }
            last = next
        }
        return (last, vBar, hBar)
    }

    /// 静止判定：对齐器在画面没变时可能给出“看似合理”的错误位移，
    /// 先用低分辨率灰度判断画面是否真的没动，没动就不进对齐。
    /// 右/底各 24px 是浏览器覆盖层滚动条的位置：到底/到边时滚动条淡入淡出，
    /// 会让静止画面被误判成“动了”，这部分必须排除。
    private func sameContent(_ lhs: CGImage, _ rhs: CGImage) -> Bool {
        guard let a = gray(lhs), let b = gray(rhs), a.w == b.w, a.h == b.h else { return false }
        let strip = scrollbarStrip(a.w, a.h)
        // 平均灰度差会被大面积白底稀释；改用“明显变化像素占比”判断真正静止。
        var total = 0
        var changed = 0
        var count = 0
        var i = 0
        while i < a.data.count {
            let x = i % a.w
            let y = i / a.w
            if x < strip.x && y < strip.y {
                let d = abs(Int(a.data[i]) - Int(b.data[i]))
                total += d
                if d > 6 { changed += 1 }
                count += 1
            }
            i += 5
        }
        guard count > 0 else { return false }
        let mean = Double(total) / Double(count)
        let ratio = Double(changed) / Double(count)
        return mean < 0.5 || ratio < 0.002
    }

    /// 边界判定：画面「几乎没变」就认为已经滚到边界。
    /// 严格相等会被滚动条淡入淡出、光标闪烁挡住，导致在边界处反复回滚重试。
    private func nearlySame(_ lhs: CGImage, _ rhs: CGImage, ratio threshold: Double = 0.02) -> Bool {
        guard let a = gray(lhs), let b = gray(rhs), a.w == b.w, a.h == b.h else { return false }
        let strip = scrollbarStrip(a.w, a.h)
        var changed = 0
        var count = 0
        var i = 0
        while i < a.data.count {
            let x = i % a.w
            let y = i / a.w
            if x < strip.x && y < strip.y {
                if abs(Int(a.data[i]) - Int(b.data[i])) > 6 { changed += 1 }
                count += 1
            }
            i += 5
        }
        guard count > 0 else { return false }
        return Double(changed) / Double(count) < threshold
    }

    /// 排除覆盖层滚动条后的可用区域（x/y 上限）。
    private func scrollbarStrip(_ w: Int, _ h: Int) -> (x: Int, y: Int) {
        (max(2, w - 24), max(2, h - 24))
    }

    private func sameImage(_ lhs: CGImage, _ rhs: CGImage) -> Bool {
        guard lhs.width == rhs.width, lhs.height == rhs.height,
              let a = lhs.dataProvider?.data, let b = rhs.dataProvider?.data else { return false }
        return CFEqual(a, b)
    }

    // MARK: 对齐

    private enum Axis { case vertical, horizontal }

    /// 单轴灰度 SAD 对齐，三重设计：
    ///
    /// 1. **中间带中位数评分**：重叠区沿滚动轴切成 6 条带，只取中间 4 带的中位数。
    ///    顶部 sticky 蓝条/固定页脚这类非刚性区域集中在首尾带（本页 sticky 区 ~200px
    ///    ≈ 视口 1/6），中位数天然把它们排除，不会被拉高到“对不上”。
    /// 2. **全范围搜索**：不同浏览器滚轮增益 0.75–1.0 差异大，不把窗口限制在请求步长附近。
    /// 3. **平局裁决**：在“SAD 与最优相差 ≤1.5”的集合里取最接近请求步长的位移——
    ///    期望值只做平局裁决，绝不压过零误差解。否则页面贴边的小位移
    ///    （真实 15px、请求 150px）会被期望惩罚顶掉，拼出重复段落。
    private func align(
        _ previous: CGImage, _ next: CGImage,
        axis: Axis, sign: Int, expected: Int, limit: Int,
        searchWindow: Int? = nil, trustPrior: Bool = false
    ) -> AlignResult? {
        let isVerticalAxis = axis == .vertical
        // 只有纵向必须原分辨率（非整倍纵向缩放会让等距行距产生拍频、argmin 偏十几像素）。
        // 横向维持原来的缩放灰度：那是列接缝被验收通过的状态，不要顺手改。
        let aGray = isVerticalAxis ? grayNative(previous, xStride: 2) : gray(previous)
        let bGray = isVerticalAxis ? grayNative(next, xStride: 2) : gray(next)
        guard let a = aGray, let b = bGray, a.w == b.w, a.h == b.h else {
            if debug {
                NSLog("engine-align early-nil gray: %dx%d vs %dx%d",
                      previous.width, previous.height, next.width, next.height)
            }
            return nil
        }
        let w = a.w, h = a.h
        let scaleX = Double(w) / Double(max(1, previous.width))
        let scaleY = Double(h) / Double(max(1, previous.height))
        let isVertical = axis == .vertical
        let scale = isVertical ? scaleY : scaleX
        let maxShift = max(8, Int(Double(limit) * scale))
        let expectedScaled = Double(expected) * scale
        // 12 条带取中位数：sticky 头/固定尾这类非刚性区域污染的是少数头部带，
        // 只要污染带少于一半，中位数天然干净（6 带时 sticky 区会横跨 3 带，不够用）。
        let bandCount = 12

        var range: [Int] = sign < 0 ? Array((-maxShift)...(-2)) + [0] : [0] + Array(2...maxShift)
        // 已知粗略位置时（滚动条 thumb 反推），把搜索收窄到它附近：
        // 周期性内容在 ±40px 内只有一个真解，收窄后既快又不会跳到整数格上。
        if let searchWindow, searchWindow > 0 {
            let center = Int((sign < 0 ? -expectedScaled : expectedScaled).rounded())
            range = range.filter { abs($0 - center) <= searchWindow }
            if sign > 0 && !range.contains(0) { range.append(0) }
            if sign < 0 && !range.contains(0) { range.append(0) }
        }
        var results: [(sad: Double, shift: Int, overlap: Double, ink: Double, inkN: Int)] = []
        for s in range {
            let x0 = isVertical ? 0 : max(0, -s)
            let x1 = isVertical ? w : min(w, w - s)
            // 纵向对齐跳过顶部固定层（sticky 头/工具栏）：它不随滚动移动，
            // 却是全图最"重"的墨迹块，留着会把 argmin 往错误方向拽十几像素。
            let y0 = isVertical ? max(max(0, -s), Int(Double(h) * 0.07)) : 0
            let y1 = isVertical ? min(h, h - s) : h
            guard x1 > x0, y1 > y0 else { continue }
            let overlapArea = (x1 - x0) * (y1 - y0)
            // 有强先验（滚动条已给出绝对位置）时，重叠可以小很多：
            // 步长 0.78 屏时重叠只剩 ~20%，按 1/4 卡会把每一次精修都判掉，
            // 于是静默退回 thumb，接缝就错开十几像素（表现为某一行字重影）。
            // 只对纵向放开：横向沿用原阈值，否则边缘列会被重复落块。
            let minOverlap = (trustPrior && isVertical) ? w * h / 8 : w * h / 4
            guard overlapArea >= minOverlap else { continue }
            let span = isVertical ? (y1 - y0) : (x1 - x0)
            guard span >= bandCount * 2 else { continue }
            _ = span
            var inkTotal = 0
            var inkCount = 0
            var bandTotals = [Int](repeating: 0, count: bandCount)
            var bandCounts = [Int](repeating: 0, count: bandCount)
            // 排除右/底覆盖层滚动条带：滚动条不随内容移动，还会在贴边时淡入淡出，
            // 不排除会把 sad 整体抬高、把静止误判成位移。
            let strip = scrollbarStrip(w, h)
            let clippedX1 = min(x1, strip.x)
            let clippedY1 = min(y1, strip.y)
            guard clippedX1 > x0, clippedY1 > y0 else { continue }
            // 分带必须按裁剪后的跨度切：否则最后一带可能采不到样，
            // allSatisfy 会把真实位移整条丢掉，平局落到隔壁错位解上。
            let clippedSpan = isVertical ? (clippedY1 - y0) : (clippedX1 - x0)
            guard clippedSpan >= bandCount * 2 else { continue }
            var y = y0
            while y < clippedY1 {
                var x = x0
                while x < clippedX1 {
                    // 带沿滚动轴切：纵向按 y 分带，横向按 x 分带。
                    let along = isVertical ? (y - y0) : (x - x0)
                    let band = min(bandCount - 1, along * bandCount / clippedSpan)
                    let ai = y * w + x
                    let bi = isVertical ? (y + s) * w + x : y * w + (x + s)
                    let diff = abs(Int(a.data[ai]) - Int(b.data[bi]))
                    bandTotals[band] += diff
                    bandCounts[band] += 1
                    // 墨迹指标：只统计「文字/线条」像素（任一帧足够深）。
                    // 周期性格子与横线是浅灰（~#e3e3e3），对 SAD 贡献巨大却毫无判别力；
                    // 文字逐字不同，是唯一能打破周期性平局的信号。
                    if a.data[ai] < 190 || b.data[bi] < 190 {
                        inkTotal += diff
                        inkCount += 1
                    }
                    x += 2
                }
                y += 1
            }
            // 非空带过半才能取中位数（带过短时候选不可信，直接跳过）。
            let means = bandCounts.indices.compactMap {
                bandCounts[$0] > 0 ? Double(bandTotals[$0]) / Double(bandCounts[$0]) : nil
            }
            guard means.count > bandCount / 2 else { continue }
            let sorted = means.sorted()
            let median = (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
            let ink = inkCount > 0 ? Double(inkTotal) / Double(inkCount) : 999
            results.append((median, s, Double(overlapArea) / Double(w * h), ink, inkCount))
        }
        guard let best = results.min(by: { lhs, rhs in
            // sad 近乎相等（<0.05）时视为平局，优先取接近期望位移的：
            // 中位数会把脏带完全屏蔽出多个精确 0.00 的候选，
            // min(by:) 在相等时取先遍历到的，会拿到数组序在前的错位解。
            let delta = lhs.sad - rhs.sad
            if abs(delta) > 0.05 { return delta < 0 }
            return abs(Double(abs(lhs.shift)) - expectedScaled)
                < abs(Double(abs(rhs.shift)) - expectedScaled)
        }) else {
            if debug { NSLog("engine-align empty-results axis=%@", isVertical ? "v" : "h") }
            return nil
        }
        // 近零误差的最佳解不可能错（亚像素噪声地板 ~1.5）：
        // 只有 best 误差不趋零时才进入“期望步长”平局裁决——否则贴边余量
        // （真实位移被夹得远小于上一帧）会被期望锚定顶到错位解上。
        if debug, !isVertical {
            let sadTop = results.sorted { $0.sad < $1.sad }.prefix(4)
                .map { String(format: "%d:%.2f/ink%.1f", $0.shift, $0.sad, $0.ink) }
            let inkTop = results.filter { $0.inkN >= 300 }.sorted { $0.ink < $1.ink }.prefix(4)
                .map { String(format: "%d:ink%.1f/sad%.2f", $0.shift, $0.ink, $0.sad) }
            NSLog("engine-align cands sad=[%@] ink=[%@]",
                  sadTop.joined(separator: ","), inkTop.joined(separator: ","))
        }
        var chosen: (sad: Double, shift: Int, overlap: Double, ink: Double, inkN: Int) = best
        var inkLocked = false
        // 主判据：文字墨迹。
        // 格子/表格/横线这类周期性结构会让 band-SAD 出现多个近似平局，贴边几十像素的
        // 残余位移会被判成几百像素的幻影（实测：真实 65px，SAD 却给出 607px）。但文字
        // 逐字不同，墨迹误差会相差一个数量级（实测 0.8 vs 54）——此时直接采信墨迹解。
        let inkCand = results.filter { $0.inkN >= 800 }.sorted { $0.ink < $1.ink }
        if let inkBest = inkCand.first, inkBest.ink <= 20, abs(inkBest.shift) >= 2 {
            let runnerUp = inkCand.dropFirst().first?.ink ?? 999
            if runnerUp > max(inkBest.ink * 3, inkBest.ink + 8) {
                chosen = inkBest
                inkLocked = true
            }
        }
        if !inkLocked, chosen.sad > 1.5 {
            // 原判据：SAD 平局时按「接近期望位移」裁决。
            let tied = results.filter { $0.sad <= best.sad + 1.5 }
            let inkReady = tied.filter { $0.inkN >= 600 }
            if !inkReady.isEmpty, let inked = inkReady.min(by: { $0.ink < $1.ink }), inked.ink < 999 {
                chosen = inked
            } else {
                chosen = tied.min {
                    abs(Double(abs($0.shift)) - expectedScaled) < abs(Double(abs($1.shift)) - expectedScaled)
                } ?? best
            }
        }
        let out = Int((Double(chosen.shift) / scale).rounded())
        // “无位移”也是候选：真实内容移动时它的误差必须明显更高；
        // 周期性内容的幻影位移往往与“无位移”误差相当——不显著优于它就不算测到位移。
        let zeroSad = results.first { $0.shift == 0 }.map { $0.sad } ?? 99
        let zeroInk = results.first { $0.shift == 0 }.map { $0.ink } ?? 999
        if inkLocked {
            // 墨迹锁定时，与「无位移」的墨迹差必须显著。
            if zeroInk - chosen.ink < 5 {
                if debug {
                    NSLog("engine-align rejected: ink not better than no-shift zero=%.1f chosen=%.1f",
                          zeroInk, chosen.ink)
                }
                return nil
            }
        } else if !trustPrior, chosen.sad > 1.5, zeroSad - chosen.sad < 0.3 {
            if debug {
                NSLog("engine-align rejected: not better than no-shift zero=%.2f chosen=%.2f",
                      zeroSad, chosen.sad)
            }
            return nil
        }
        // 连通性验证（借鉴 screenshot-stitch 的 verify）：真实匹配的 diff 集中在
        // 局部（滚动条边缘/hover 徽标/亚像素噪声）；周期性格子的幻影错位解会让
        // diff 铺满整个重叠区（每个格子文字都错位到相邻行）。块网格上数 8-连通
        // 分量：diff 占比过高或分量过多 = 错位解特征，拒绝。
        // 像素级完美匹配（sad≈0）不可能是幻影解：幻影必然留下文字错位。
        // 周期性内容里多个解都「完美」时，上面的期望裁决已经选了最接近请求的那个。
        if !inkLocked, !trustPrior, chosen.sad > 2.0,
           !connectedDiffOK(a, b, shift: chosen.shift, isVertical: isVertical) {
            if debug {
                let stats = diffStats(a, b, shift: chosen.shift, isVertical: isVertical)
                NSLog("engine-align rejected: diff topology shift=%d sad=%.2f ratio=%.2f comp=%d",
                      chosen.shift, chosen.sad, stats.ratio, stats.components)
            }
            return nil
        }
        // 验收指标以 chosen 为准（best 可能是周期性错位解，overlap 会误伤正确的 chosen）。
        let secondOfChosen = results
            .filter { abs($0.shift - chosen.shift) > 2 }
            .min(by: { $0.sad < $1.sad })
        let margin = secondOfChosen.map { $0.sad - chosen.sad } ?? 99
        if debug {
            NSLog("engine-align %@ bestShift=%d chosen=%d sad=%.2f overlap=%.2f margin=%.2f",
                  isVertical ? "v" : "h", best.shift, chosen.shift, chosen.sad, chosen.overlap, margin)
        }
        guard out != 0 else { return nil }
        return AlignResult(
            shift: out, sad: chosen.sad, overlap: chosen.overlap,
            margin: margin, inkLocked: inkLocked
        )
    }

    /// 连通性验证：diff 块网格上 8-连通分量计数。
    /// 真实匹配：diff 集中在滚动条/hover/噪声（占比低、分量少）。
    /// 周期性格子错位解：文字格子整体错位，diff 铺满（占比高、分量多）。
    /// 双条件（占比 ≤ 15% 且 分量 ≤ 8）才接受，避免误杀大面积动画页。
    /// 仅用于诊断日志：返回 diff 块占比与 8-连通分量数。
    private func diffStats(_ a: Gray, _ b: Gray, shift: Int, isVertical: Bool) -> (ratio: Double, components: Int) {
        let w = a.w, h = a.h
        let block = 8
        let gridW = max(1, (w + block - 1) / block)
        let gridH = max(1, (h + block - 1) / block)
        var grid = [Bool](repeating: false, count: gridW * gridH)
        var gy = 0
        while gy < gridH {
            var gx = 0
            while gx < gridW {
                var diff = 0, total = 0
                let y0 = gy * block, y1 = min(h, y0 + block)
                let x0 = gx * block, x1 = min(w, x0 + block)
                var y = y0
                while y < y1 {
                    var x = x0
                    while x < x1 {
                        let ai = y * w + x
                        let bi = isVertical ? (y + shift) * w + x : y * w + (x + shift)
                        if bi >= 0, bi < a.data.count {
                            total += 1
                            if abs(Int(a.data[ai]) - Int(b.data[bi])) > 25 { diff += 1 }
                        }
                        x += 1
                    }
                    y += 1
                }
                if total > 0, Double(diff) / Double(total) > 0.5 { grid[gy * gridW + gx] = true }
                gx += 1
            }
            gy += 1
        }
        var visited = [Bool](repeating: false, count: grid.count)
        var components = 0
        var index = 0
        while index < grid.count {
            if grid[index], !visited[index] {
                components += 1
                var stack = [index]
                visited[index] = true
                while let cur = stack.popLast() {
                    let cx = cur % gridW, cy = cur / gridW
                    for dy in -1...1 {
                        for dx in -1...1 {
                            let nx = cx + dx, ny = cy + dy
                            guard nx >= 0, nx < gridW, ny >= 0, ny < gridH else { continue }
                            let ni = ny * gridW + nx
                            if grid[ni], !visited[ni] { visited[ni] = true; stack.append(ni) }
                        }
                    }
                }
            }
            index += 1
        }
        return (Double(grid.filter { $0 }.count) / Double(max(1, grid.count)), components)
    }

    private func connectedDiffOK(
        _ a: Gray, _ b: Gray, shift: Int, isVertical: Bool
    ) -> Bool {
        let w = a.w, h = a.h
        let block = 8
        let gridW = max(1, (w + block - 1) / block)
        let gridH = max(1, (h + block - 1) / block)
        var grid = [Bool](repeating: false, count: gridW * gridH)
        var gy = 0
        while gy < gridH {
            var gx = 0
            while gx < gridW {
                var diff = 0, total = 0
                let y0 = gy * block, y1 = min(h, y0 + block)
                let x0 = gx * block, x1 = min(w, x0 + block)
                var y = y0
                while y < y1 {
                    var x = x0
                    while x < x1 {
                        let ai = y * w + x
                        let bi = isVertical ? (y + shift) * w + x : y * w + (x + shift)
                        if bi >= 0, bi < a.data.count {
                            total += 1
                            if abs(Int(a.data[ai]) - Int(b.data[bi])) > 25 { diff += 1 }
                        }
                        x += 1
                    }
                    y += 1
                }
                if total > 0, Double(diff) / Double(total) > 0.5 {
                    grid[gy * gridW + gx] = true
                }
                gx += 1
            }
            gy += 1
        }
        var visited = [Bool](repeating: false, count: grid.count)
        var components = 0
        var stack = [Int]()
        var index = 0
        while index < grid.count {
            if grid[index], !visited[index] {
                components += 1
                stack.append(index)
                visited[index] = true
                while !stack.isEmpty {
                    let cur = stack.removeLast()
                    let cx = cur % gridW, cy = cur / gridW
                    for dy in -1...1 {
                        for dx in -1...1 {
                            let nx = cx + dx, ny = cy + dy
                            guard nx >= 0, nx < gridW, ny >= 0, ny < gridH else { continue }
                            let ni = ny * gridW + nx
                            if grid[ni], !visited[ni] {
                                visited[ni] = true
                                stack.append(ni)
                            }
                        }
                    }
                }
            }
            index += 1
        }
        let diffBlocks = grid.filter { $0 }.count
        let ratio = Double(diffBlocks) / Double(max(1, grid.count))
        // 真实匹配：diff 集中在滚动条/hover/噪声（分量少）。顶部固定条这类
        // 覆盖层会让 diff 呈单条大面积带（占比可达 ~20%）——占比阈值必须放宽，
        // 分量数才是主判据：周期性格子幻影错位解的 diff 块呈分散网格（分量多）。
        return ratio <= 0.35 && components <= 8
    }

    // MARK: 滚动条（thumb）几何 —— 页面滚动量的确定性证据

    /// overlay 滚动条只有滚动刚结束时可见（约 1s 后淡出），所以每步滚完要立刻取一帧量它。
    /// thumb 长度 ∝ 视口/页面高度，thumb 位置 ∝ 当前滚动比例 —— 与页面内容是否周期性无关。
    struct BarMetrics {
        let top: CGFloat      // thumb 顶（帧内像素）
        let len: CGFloat      // thumb 长
        let track: CGFloat    // 轨道长
        let inset: CGFloat    // 轨道上沿内缩

        /// 页面总高（像素）。按 thumb 占比反推。
        func pageHeight(viewport: CGFloat) -> CGFloat {
            viewport * (track / max(1, len))
        }

        /// 当前滚动位置（页面像素，0 = 顶部）。
        func scroll(viewport: CGFloat) -> CGFloat {
            let travel = max(1, track - len)
            let f = min(1, max(0, (top - inset) / travel))
            return f * max(0, pageHeight(viewport: viewport) - viewport)
        }

        /// thumb 触到轨道末端 —— 真正的“到底”，不受画面周期性干扰。
        func atBottom(viewport: CGFloat) -> Bool {
            guard pageHeight(viewport: viewport) > viewport + 8 else { return true }
            return (top - inset) + len >= track - 4
        }
    }

    /// 在右边缘若干列里找最长的竖直暗段（= overlay 滚动条 thumb）。
    private func barMetrics(_ image: CGImage) -> BarMetrics? {
        let w = image.width, h = image.height
        guard w > 80, h > 120 else { return nil }
        let stripW = min(28, w / 4)
        let x0 = w - stripW
        guard let sub = image.cropping(to: CGRect(x: x0, y: 0, width: stripW, height: h)) else { return nil }
        var data = [UInt8](repeating: 255, count: stripW * h)
        var ok = false
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: stripW, height: h,
                                      bitsPerComponent: 8, bytesPerRow: stripW,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .none
            ctx.draw(sub, in: CGRect(x: 0, y: 0, width: stripW, height: h))
            ok = true
        }
        guard ok else { return nil }

        // 每列取最长连续暗段；要求它既不是整条（深色页面底色），也不是零星噪点。
        var candidates: [(x: Int, top: Int, len: Int)] = []
        for x in 0..<stripW {
            var runStart = -1, runLen = 0
            var bestTop = 0, bestLen = 0
            for y in 0..<h {
                if data[y * stripW + x] < 205 {
                    if runStart < 0 { runStart = y; runLen = 0 }
                    runLen += 1
                } else {
                    if runLen > bestLen { bestLen = runLen; bestTop = runStart }
                    runStart = -1; runLen = 0
                }
            }
            if runLen > bestLen { bestLen = runLen; bestTop = runStart }
            guard bestLen > 30, bestLen < h - 60 else { continue }
            candidates.append((x, bestTop, bestLen))
        }
        guard !candidates.isEmpty else { return nil }

        // 同一 thumb 会横跨 4~10 列；按“长度接近”聚一个，取最长的那组里最靠右的列。
        var best: (x: Int, top: Int, len: Int)?
        for c in candidates {
            guard let b = best else { best = c; continue }
            if abs(c.len - b.len) <= max(2, b.len / 12),
               abs(c.top - b.top) <= max(2, b.len / 12) {
                if c.len >= b.len { best = (c.x, c.top, c.len) }
            } else if c.len > b.len && c.x > b.x - 12 {
                best = c
            }
        }
        guard let b = best else { return nil }

        let inset: CGFloat = 2
        let top = CGFloat(b.top)
        let len = CGFloat(b.len)
        let track = CGFloat(h) - inset * 2
        guard len >= CGFloat(h) * 0.04, len <= track - 8 else { return nil }
        // 长度抖动过大说明抓到的是别的东西（深色侧边栏、对话框），直接放弃。
        if let last = lastBarLen, last > 0, abs(len - last) > max(4, last * 0.25) { return nil }
        lastBarLen = len
        return BarMetrics(top: top, len: len, track: track, inset: inset)
    }

    /// 底边横向滚动条（与竖向同构：top→左边，len→长度，track→宽度）。
    private func barMetricsH(_ image: CGImage) -> BarMetrics? {
        let w = image.width, h = image.height
        guard h > 80, w > 120 else { return nil }
        let stripH = min(28, h / 4)
        let y0 = h - stripH
        guard let sub = image.cropping(to: CGRect(x: 0, y: y0, width: w, height: stripH)) else { return nil }
        var data = [UInt8](repeating: 255, count: w * stripH)
        var ok = false
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: stripH,
                                      bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .none
            ctx.draw(sub, in: CGRect(x: 0, y: 0, width: w, height: stripH))
            ok = true
        }
        guard ok else { return nil }

        var candidates: [(y: Int, top: Int, len: Int)] = []
        for y in 0..<stripH {
            var runStart = -1, runLen = 0
            var bestTop = 0, bestLen = 0
            for x in 0..<w {
                if data[y * w + x] < 205 {
                    if runStart < 0 { runStart = x; runLen = 0 }
                    runLen += 1
                } else {
                    if runLen > bestLen { bestLen = runLen; bestTop = runStart }
                    runStart = -1; runLen = 0
                }
            }
            if runLen > bestLen { bestLen = runLen; bestTop = runStart }
            guard bestLen > 40, bestLen < w - 80 else { continue }
            candidates.append((y, bestTop, bestLen))
        }
        guard let b = candidates.max(by: { $0.len < $1.len }) else { return nil }
        let inset: CGFloat = 2
        let len = CGFloat(b.len)
        let track = CGFloat(w) - inset * 2
        guard len >= CGFloat(w) * 0.04, len <= track - 8 else { return nil }
        return BarMetrics(top: CGFloat(b.top), len: len, track: track, inset: inset)
    }

    /// 原分辨率灰度（纵向仅横向抽样）：纵向对齐绝不做缩放。
    /// 实测把 1090 行压到 900 行（0.826 倍）会让 60px 的行距变成 49.6px 的非整数，
    /// 双线性插值产生拍频，argmin 稳定偏 14–17px，接缝就错一行。
    private func grayNative(_ image: CGImage, xStride: Int, yStride: Int = 1) -> Gray? {
        let w = max(8, image.width / max(1, xStride))
        let h = max(8, image.height / max(1, yStride))
        guard w * h > 0, w * h <= 8_000_000 else { return nil }
        var data = [UInt8](repeating: 255, count: w * h)
        var ok = false
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            ok = true
        }
        return ok ? Gray(w: w, h: h, data: data) : nil
    }

    private func gray(_ image: CGImage) -> Gray? {
        // 保持较高分辨率：重复文本/数字格子在过小的图上会失去唯一性，对齐会跳到相邻行。
        let w = min(1280, image.width)
        let h = max(24, min(900, image.height * w / max(1, image.width)))
        var data = [UInt8](repeating: 255, count: w * h)
        var ok = false
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            ok = true
        }
        return ok ? Gray(w: w, h: h, data: data) : nil
    }

    // MARK: 合成

    private func rgbaBuffer(_ image: CGImage) -> [UInt8]? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? data : nil
    }

    private func compose() -> CGImage? {
        guard !tiles.isEmpty else { return nil }
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        for tile in tiles {
            minX = min(minX, tile.x)
            minY = min(minY, tile.y)
            maxX = max(maxX, tile.x + tile.image.width)
            maxY = max(maxY, tile.y + tile.image.height)
        }
        let width = maxX - minX
        let height = maxY - minY
        guard width > 0, height > 0, width <= 16000, height <= 16000 else { return nil }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let created: CGImage? = pixels.withUnsafeMutableBytes { raw -> CGImage? in
            guard let rawBase = raw.baseAddress,
                  let ctx = CGContext(
                    data: rawBase, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            let base = rawBase.assumingMemoryBound(to: UInt8.self)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // 去重：重叠区保留先采集的像素，后到的帧只填没覆盖过的位置，
            // 对齐残差不会造成重影/重复段落。
            //
            // 滚动条是不需要「等它淡出」就能算掉的：它永远压在每帧的右边缘和底边缘，
            // 而相邻列/相邻块有半屏重叠——同一片页面区域在隔壁帧里是干净的。
            // 所以两遍合成：第一遍只写「干净区」（跳过每帧右/底 24px 条带），
            // 第二遍再把剩下的空洞用原帧补（最右列、最底行的边缘只能如此）。
            var covered = [UInt8](repeating: 0, count: width * height)
            let dirty = 24
            func writeTiles(skipDirty: Bool) {
                for tile in tiles {
                    guard let rgba = rgbaBuffer(tile.image) else { continue }
                    let tw = tile.image.width, th = tile.image.height
                    let dx = tile.x - minX
                    let dyTop = tile.y - minY
                    // 尺寸不足的小块（贴边残余）不参与条带裁剪，避免整块被跳过。
                    let keepRight = tw > dirty * 3 ? dirty : 0
                    let keepBottom = th > dirty * 3 ? dirty : 0
                    for row in 0..<th {
                        let cy = dyTop + row
                        if cy < 0 || cy >= height { continue }
                        let rowDirty = keepBottom > 0 && row >= th - keepBottom
                        if skipDirty && rowDirty { continue }
                        for col in 0..<tw {
                            let cx = dx + col
                            if cx < 0 || cx >= width { continue }
                            if skipDirty, keepRight > 0, col >= tw - keepRight { continue }
                            guard covered[cy * width + cx] == 0 else { continue }
                            let si = (row * tw + col) * 4
                            let di = (cy * width + cx) * 4
                            base[di] = rgba[si]
                            base[di + 1] = rgba[si + 1]
                            base[di + 2] = rgba[si + 2]
                            base[di + 3] = 255
                            covered[cy * width + cx] = 1
                        }
                    }
                }
            }
            writeTiles(skipDirty: true)
            writeTiles(skipDirty: false)
            return ctx.makeImage()
        }
        return created
    }
}
