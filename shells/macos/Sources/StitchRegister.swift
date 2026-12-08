// M2：先验约束的 2D 配准。
//
// 输入两张同尺寸帧（设备像素），输出当前帧相对上一帧的位移 d，约定：
//   cur(x) == prev(x - d)   —— 即内容在屏幕上"往 d 方向走了多少"。
//   d 越大表示内容向右/向下移动；y 向下为正，与 CGImage 行序一致。
//
// 三个层次：
//   1) 粗层：相位相关（全范围，不需要先验），取前 3 个局部峰；
//   2) 精层：在粗峰附近用梯度幅值的归一化互相关（NCC）整数搜索；
//   3) 复验：留出带（把重叠区劈一半，用没参与匹配的那半再算一次 NCC），
//            再过抛物线亚像素拟合。
// 先验只用来缩小精层搜索窗口；先验是错的也不会把真实解排除在粗层之外。

import CoreGraphics
import Foundation

struct StitchMatch {
    /// 相对位移，设备像素，y 向下
    let dx: Double
    let dy: Double
    /// 0…1，越大越可信
    let confidence: Double
    /// 重叠面积 / 当前帧面积
    let overlap: Double
    /// 粗层峰与精层峰是否一致（不一致通常意味着重复纹理里跳了周期）
    let consistent: Bool
    /// 重叠区里"有结构"的像素占比。大面积空白页这一项会很低——
    /// 那种画面的相似度说明不了位置对不对（空白对空白也很像）。
    var evidence: Double = 0
    /// 存在另一个分数几乎一样、位置却明显不同的解：重复背景，位置不确定
    var ambiguous: Bool = false
    /// 相关面上还有别的峰（位置明显不同），只是分数低一些：画面以重复底纹为主
    var multiPeak: Bool = false
}

enum StitchRegister {
    /// 上一次 match 失败的具体原因，抓帧处会打日志。
    enum Failure: String {
        case none = ""
        case sizeMismatch = "两帧尺寸不对"
        case noPlane = "灰度平面创建失败"
        case noCandidate = "没有任何候选"
        case lowGradient = "梯度相关太低"
        case lowHoldout = "留出带复验没过"
        case lowLuma = "亮度相关太低"
        case geometricallyImpossible = "重叠区不足"
    }

    /// 最后一次成功匹配的三项分数（排查"为什么置信度低"用）
    static var lastScore: (gradient: Double, holdout: Double, luma: Double, lumaHold: Double, overlap: Double)?

    /// 上一次失败的诊断。**只在主线程写**：后台（鬼影实时探测）走 `matchValue`，
    /// 它把诊断装进返回值，不碰这两个 static。
    static var lastFailure: (reason: Failure, score: Double, holdout: Double, luma: Double, d: CGPoint)?
        = nil

    /// 一次匹配的诊断结果（纯值，可在后台线程传递）
    struct Notes {
        var failure: (reason: Failure, score: Double, holdout: Double, luma: Double, d: CGPoint)?
        var score: (gradient: Double, holdout: Double, luma: Double, lumaHold: Double, overlap: Double)?
    }

    enum Prior {
        /// 已知得很准（只有相机在动）
        case exact(CGPoint)
        /// 只知道大概（自检/工具用；抓帧链路不用，鼠标位移不可信）
        case approx(CGPoint, tolerance: CGFloat)
        /// 只给方向，不约束位置：用来在"分数接近的几个位置"里挑和鬼影同向的那个。
        /// 正常抓帧走这一档——对齐完全靠内容匹配。
        case direction(CGPoint)
        /// 什么都不知道（点按钮翻页）
        case none

        var point: CGPoint? {
            switch self {
            case .exact(let p): return p
            case .approx(let p, _): return p
            case .direction, .none: return nil
            }
        }

        var tolerance: CGFloat {
            switch self {
            case .exact: return 24
            case .approx(_, let t): return t
            case .direction, .none: return 0
            }
        }

        /// 期望的移动方向（设备像素，y 向下），只用于分数接近时的取舍
        var drift: CGPoint? {
            if case .direction(let p) = self { return p }
            return nil
        }
    }

    // MARK: 对外

    /// 画面几乎没有纹理（纯色页、空白背景）时配准无从下手，
    /// 这种页面怎么摆都一样，上层可以放心按先验落块。
    static func lowInformation(_ image: CGImage) -> Bool {
        guard let plane = Plane(image: image, scale: 4, gradient: true) else { return true }
        return plane.texture < 0.01
    }

    static func match(previous: CGImage, current: CGImage, prior: Prior) -> StitchMatch? {
        let (match, notes) = matchValue(previous: previous, current: current, prior: prior)
        lastScore = notes.score
        lastFailure = notes.failure
        return match
    }

    /// 纯函数版本：不读写任何 static，可以放心在后台线程跑（鬼影实时探测用）。
    static func matchValue(
        previous: CGImage, current: CGImage, prior: Prior
    ) -> (match: StitchMatch?, notes: Notes) {
        // 框坐标是小数，两次裁切可能差 1px；按公共尺寸对齐再比
        let width = min(previous.width, current.width)
        let height = min(previous.height, current.height)
        guard width >= 32, height >= 32 else {
            return (nil, Notes(failure: (.sizeMismatch, 0, 0, 0, .zero), score: nil))
        }
        let prevImage = (previous.width == width && previous.height == height)
            ? previous : previous.cropping(to: CGRect(x: 0, y: 0, width: width, height: height))
        let curImage = (current.width == width && current.height == height)
            ? current : current.cropping(to: CGRect(x: 0, y: 0, width: width, height: height))
        guard let prevImage, let curImage else {
            return (nil, Notes(failure: (.sizeMismatch, 0, 0, 0, .zero), score: nil))
        }
        let first = matchAligned(previous: prevImage, current: curImage, prior: prior)
        if let match = first.match {
            return (match, first.notes)
        }
        // 先验救不回来就放开重打一次：抓帧时的真实位移未必等于鼠标位移
        // （滚轮、滚动条、惯性滑动都不产生 leftMouseDragged），死守先验会把
        // 正确解挤到搜索窗之外，表现就是"明明对齐了却报没对上"。
        var notes = first.notes
        if prior.point != nil {
            let kept = first.notes.failure
            let second = matchAligned(previous: prevImage, current: curImage, prior: .none)
            if let match = second.match {
                return (match, second.notes)
            }
            if let kept, let now = second.notes.failure,
               max(kept.score, kept.luma) >= max(now.score, now.luma) {
                notes.failure = kept
            } else if let now = second.notes.failure {
                notes.failure = now
            }
            notes.score = second.notes.score ?? notes.score
        }
        return (nil, notes)
    }

    private static func matchAligned(
        previous: CGImage, current: CGImage, prior: Prior
    ) -> (match: StitchMatch?, notes: Notes) {
        var notes = Notes(failure: nil, score: nil)
        let width = previous.width, height = previous.height
        let maxDim = max(width, height)
        guard maxDim >= 32 else { return (nil, notes) }

        let coarseScale = max(1, Int((Double(maxDim) / 320).rounded(.down)))
        let refineScale = max(1, coarseScale / 2)

        guard let prevCoarse = Plane(image: previous, scale: coarseScale),
              let curCoarse = Plane(image: current, scale: coarseScale) else { return (nil, notes) }
        guard let prevFine = Plane(image: previous, scale: refineScale, gradient: true),
              let curFine = Plane(image: current, scale: refineScale, gradient: true) else { return (nil, notes) }
        // 亮度平面做交叉验证：梯度只看边缘强弱，碰到周期性网格（表格、代码行）
        // 会把错位也对得很像；亮度还能认出像素级的细纹理差异。
        let prevLuma = Plane(image: previous, scale: refineScale)
        let curLuma = Plane(image: current, scale: refineScale)

        // 粗层：相位相关给出若干候选（全范围，先验不参与）
        // 相关峰位置是 -d，统一翻成正的位移方向再交给 NCC 精修
        var candidates = PhaseCorrelation.peaks(prevCoarse, curCoarse, maxPeaks: 3)
            .map { CGPoint(x: -$0.x, y: -$0.y) }
        // 先验本身也是一个候选：重叠区小的时候相位相关常常给不出正确峰，
        // 这时候"只有相机在动"的精确先验几乎是可信的，必须让它有资格参赛。
        if let point = prior.point {
            let guess = CGPoint(
                x: (point.x / CGFloat(coarseScale)).rounded(),
                y: (point.y / CGFloat(coarseScale)).rounded()
            )
            if !candidates.contains(where: { hypot($0.x - guess.x, $0.y - guess.y) < 2 }) {
                candidates.insert(guess, at: 0)
            }
        }
        guard !candidates.isEmpty else { return (nil, notes) }
        candidates = Array(candidates.prefix(4))

        let ratio = Double(coarseScale) / Double(refineScale)
        let priorFine = prior.point.map {
            CGPoint(x: $0.x / CGFloat(refineScale), y: $0.y / CGFloat(refineScale))
        }

        // 粗层整数搜索的半径：先验越准越小；无先验就靠相位相关给的峰
        let coarseRadius = min(24, max(2, Int(prior.tolerance / CGFloat(coarseScale)) + 3))

        func note(_ reason: Failure, _ score: Double, _ holdout: Double, _ luma: Double, _ d: CGPoint) {
            let best = notes.failure
            if best == nil || max(score, luma) > max(best!.score, best!.luma) {
                notes.failure = (reason, score, holdout, luma, d)
            }
        }

        /// 对一个粗层候选做精修 + 复验，给出结论或 nil
        func evaluate(_ peak: CGPoint) -> StitchMatch? {
            guard let coarseBest = search(
                prevCoarse, curCoarse, center: (Int(peak.x), Int(peak.y)),
                radius: coarseRadius, priorBias: nil
            ) else {
                note(.geometricallyImpossible, 0, 0, 0, peak)
                return nil
            }

            let centerFine = (
                Int((Double(coarseBest.x) * ratio).rounded()),
                Int((Double(coarseBest.y) * ratio).rounded())
            )
            guard let fineBest = search(
                prevFine, curFine, center: centerFine, radius: 3, priorBias: priorFine
            ) else { return nil }

            let holdout = ncc(prevFine, curFine, dx: fineBest.x, dy: fineBest.y, holdout: true) ?? 0

            // 亮度平面：既做周期纹理的交叉验证，也是"柔和画面"（大图、渐变、
            // 视频帧）唯一靠得住的判据——那种画面梯度本来就弱，只看梯度会被冤杀。
            var lumaScore: Double? = nil
            var lumaHold: Double? = nil
            if let prevLuma, let curLuma {
                lumaScore = ncc(prevLuma, curLuma, dx: fineBest.x, dy: fineBest.y, holdout: nil)
                lumaHold = ncc(prevLuma, curLuma, dx: fineBest.x, dy: fineBest.y, holdout: true)
            }
            let here = CGPoint(x: fineBest.x, y: fineBest.y)
            let gradientOK = fineBest.score > 0.18 && holdout > 0.12
                && (lumaScore == nil || lumaScore! > 0.25)
            // 梯度弱但亮度对得上：接受（这类画面本来就没什么边缘）
            let lumaStrong = (lumaScore ?? 0) > 0.55 && (lumaHold ?? 0) > 0.40
            guard gradientOK || lumaStrong else {
                if fineBest.score <= 0.18 { note(.lowGradient, fineBest.score, holdout, lumaScore ?? 0, here) }
                else if holdout <= 0.12 { note(.lowHoldout, fineBest.score, holdout, lumaScore ?? 0, here) }
                else { note(.lowLuma, fineBest.score, holdout, lumaScore ?? 0, here) }
                return nil
            }

            let dxSub = Double(fineBest.x) + subpixel(fineBest.scores, x: fineBest.x, y: fineBest.y, axis: .x)
            let dySub = Double(fineBest.y) + subpixel(fineBest.scores, x: fineBest.x, y: fineBest.y, axis: .y)

            let overlap = overlapRatio(
                dx: Int(dxSub.rounded()), dy: Int(dySub.rounded()),
                width: prevFine.width, height: prevFine.height
            )
            let evidence = structureRatio(
                prevFine, dx: fineBest.x, dy: fineBest.y, threshold: 0.12
            )
            notes.score = (
                fineBest.score, holdout, lumaScore ?? -1, lumaHold ?? -1, Double(overlap)
            )
            var blended = lumaScore.map { fineBest.score * 0.4 + holdout * 0.25 + $0 * 0.35 }
                ?? (fineBest.score * 0.6 + holdout * 0.4)
            let score = max(0, min(1, blended))
            return StitchMatch(
                dx: dxSub * Double(refineScale),
                dy: dySub * Double(refineScale),
                confidence: score,
                overlap: Double(overlap),
                // 精细结果落在粗峰附近才算自洽（重复纹理常在这里露馅）
                consistent: hypot(
                    Double(fineBest.x) - Double(coarseBest.x) * ratio,
                    Double(fineBest.y) - Double(coarseBest.y) * ratio
                ) <= Double(6) * ratio,
                evidence: evidence
            )
        }

        var results: [StitchMatch] = []
        for peak in candidates {
            if let candidate = evaluate(peak) { results.append(candidate) }
        }

        // 完全没有先验（点了按钮跳到别处）而且相位相关没给出可用峰时，
        // 退到超低分辨率上做一次全范围扫描兜底。
        if results.isEmpty, prior.point == nil {
            var fallback: [StitchMatch] = []
            for guess in fullRangeGuesses(previous, current, coarseScale: coarseScale) {
                if let candidate = evaluate(guess) { fallback.append(candidate) }
            }
            // 重复纹理（表格、代码行）：几个互不相容的位置分数差不多时，宁可不给结论
            if let winner = fallback.max(by: { $0.confidence < $1.confidence }) {
                let ambiguous = fallback.contains {
                    hypot($0.dx - winner.dx, $0.dy - winner.dy) > 8
                        && $0.confidence > winner.confidence - 0.12
                }
                if !ambiguous { results = [winner] }
            }
        }
        // 重复背景（点阵、网格、表格）：几个位置分数几乎一样但位置差很远时，
        // 位置是猜的。哪怕最高分是 1.00 也要标出来，让上层拒绝落块。
        if let best = results.max(by: { $0.confidence < $1.confidence }) {
            let otherPeaks = results.filter {
                hypot($0.dx - best.dx, $0.dy - best.dy) > 12
            }
            let closeRival = otherPeaks.contains { $0.confidence > best.confidence - 0.10 }
            for index in results.indices {
                results[index].multiPeak = !otherPeaks.isEmpty
                results[index].ambiguous = closeRival
            }
        }

        guard let drift = prior.drift else {
            return (results.max(by: { $0.confidence < $1.confidence }), notes)
        }
        // 方向只做"同分时的取舍"：和鬼影同向的候选加一点点分，
        // 分数本身差得多时完全不影响结果
        func directionalScore(_ m: StitchMatch) -> Double {
            m.dx * Double(drift.x) + m.dy * Double(drift.y) > 0 ? 0.05 : -0.05
        }
        return (results.max {
            ($0.confidence + directionalScore($0)) < ($1.confidence + directionalScore($1))
        }, notes)
    }

    /// 1/160 分辨率（步长 2）全范围 NCC 扫描，只用来给精层提供起点。
    private static func fullRangeGuesses(
        _ previous: CGImage, _ current: CGImage, coarseScale: Int
    ) -> [CGPoint] {
        let maxDim = max(previous.width, previous.height)
        let scale = max(1, Int(Double(maxDim) / 160))
        guard let a = Plane(image: previous, scale: scale, gradient: true),
              let b = Plane(image: current, scale: scale, gradient: true) else { return [] }

        var found: [(CGPoint, Double)] = []
        let maxDX = a.width - 16, maxDY = a.height - 16
        var dy = -maxDY
        while dy <= maxDY {
            var dx = -maxDX
            while dx <= maxDX {
                if let score = ncc(a, b, dx: dx, dy: dy, holdout: nil), score > 0.25 {
                    found.append((CGPoint(x: dx, y: dy), score))
                }
                dx += 2
            }
            dy += 2
        }
        found.sort { $0.1 > $1.1 }

        var picked: [CGPoint] = []
        let suppressRadius = CGFloat(scale * 6)
        for (point, _) in found {
            if picked.contains(where: { hypot($0.x - point.x, $0.y - point.y) < suppressRadius }) {
                continue
            }
            picked.append(point)
            if picked.count >= 3 { break }
        }
        let toCoarse = CGFloat(scale) / CGFloat(coarseScale)
        return picked.map { CGPoint(x: $0.x * toCoarse, y: $0.y * toCoarse) }
    }

    // MARK: 整数搜索

    private struct SearchResult {
        let x: Int
        let y: Int
        let score: Double
        let scores: [Int: [Int: Double]]
    }

    private static func search(
        _ prev: Plane, _ cur: Plane,
        center: (Int, Int), radius: Int, priorBias: CGPoint?
    ) -> SearchResult? {
        let minOverlap: CGFloat = 0.12
        var scores: [Int: [Int: Double]] = [:]
        var bestX = center.0, bestY = center.1
        var bestAdjusted = -Double.infinity

        let bias = priorBias.map { (Int($0.x.rounded()), Int($0.y.rounded())) }

        for dy in (center.1 - radius)...(center.1 + radius) {
            for dx in (center.0 - radius)...(center.0 + radius) {
                let overlap = overlapRatio(dx: dx, dy: dy, width: prev.width, height: prev.height)
                guard overlap >= minOverlap else { continue }
                guard let score = ncc(prev, cur, dx: dx, dy: dy, holdout: nil) else { continue }
                scores[dy, default: [:]][dx] = score

                var adjusted = score
                if let bias {
                    // 极轻微的先验偏置：只在分数几乎打平时起作用
                    adjusted -= hypot(Double(dx - bias.0), Double(dy - bias.1)) * 0.0006
                }
                if adjusted > bestAdjusted {
                    bestAdjusted = adjusted
                    bestX = dx
                    bestY = dy
                }
            }
        }
        guard bestAdjusted > -.infinity, let score = scores[bestY]?[bestX] else { return nil }
        return SearchResult(x: bestX, y: bestY, score: score, scores: scores)
    }

    private enum Axis { case x, y }


    private static func subpixel(
        _ scores: [Int: [Int: Double]], x: Int, y: Int, axis: Axis
    ) -> Double {
        let a: Double?, b: Double?, c: Double?
        switch axis {
        case .x:
            a = scores[y]?[x - 1]; b = scores[y]?[x]; c = scores[y]?[x + 1]
        case .y:
            a = scores[y - 1]?[x]; b = scores[y]?[x]; c = scores[y + 1]?[x]
        }
        guard let a, let b, let c, b > a, b > c else { return 0 }
        let denominator = a - 2 * b + c
        guard abs(denominator) > 1e-6 else { return 0 }
        let delta = 0.5 * (a - c) / denominator
        return max(-0.5, min(0.5, delta))
    }

    /// 重叠区里有结构的像素占比（gradient 平面超过阈值）
    private static func structureRatio(
        _ plane: Plane, dx: Int, dy: Int, threshold: Float
    ) -> Double {
        let width = plane.width, height = plane.height
        let x0 = max(0, -dx), x1 = min(width, width - dx)
        let y0 = max(0, -dy), y1 = min(height, height - dy)
        guard x1 > x0, y1 > y0 else { return 0 }
        var strong = 0, total = 0
        let values = plane.values
        for y in y0..<y1 {
            let row = y * width
            for x in x0..<x1 {
                if values[row + x] > threshold { strong += 1 }
                total += 1
            }
        }
        return total > 0 ? Double(strong) / Double(total) : 0
    }

    private static func overlapRatio(dx: Int, dy: Int, width: Int, height: Int) -> CGFloat {
        let w = width - abs(dx), h = height - abs(dy)
        guard w > 0, h > 0 else { return 0 }
        return CGFloat(w * h) / CGFloat(width * height)
    }

    // MARK: NCC

    /// 用 prev(x,y) 与 cur(x+dx, y+dy) 对齐后算归一化互相关。
    /// holdout = true 时只用"留出"的那一半重叠区（沿主轴右侧/下侧），主匹配用另一半。
    private static func ncc(
        _ prev: Plane, _ cur: Plane, dx: Int, dy: Int, holdout: Bool?
    ) -> Double? {
        let width = prev.width, height = prev.height
        var x0 = max(0, -dx), x1 = min(width, width - dx)
        var y0 = max(0, -dy), y1 = min(height, height - dy)
        guard x1 - x0 >= 12, y1 - y0 >= 12 else { return nil }

        if let holdout {
            if abs(dx) >= abs(dy) {
                let mid = (x0 + x1) / 2
                if holdout { x0 = mid } else { x1 = mid }
            } else {
                let mid = (y0 + y1) / 2
                if holdout { y0 = mid } else { y1 = mid }
            }
        }
        guard x1 - x0 >= 10, y1 - y0 >= 10 else { return nil }

        var sumA = 0.0, sumB = 0.0, sumAA = 0.0, sumBB = 0.0, sumAB = 0.0
        var count = 0.0
        let ap = prev.values, bp = cur.values
        for y in y0..<y1 {
            let rowA = y * width
            let rowB = (y + dy) * width + dx
            for x in x0..<x1 {
                let a = Double(ap[rowA + x])
                let b = Double(bp[rowB + x])
                sumA += a; sumB += b
                sumAA += a * a; sumBB += b * b; sumAB += a * b
                count += 1
            }
        }
        guard count > 0 else { return nil }
        let meanA = sumA / count, meanB = sumB / count
        let varA = sumAA / count - meanA * meanA
        let varB = sumBB / count - meanB * meanB
        // 梯度图上两块都是平坦区 → 分母趋零，直接判为无信息
        guard varA > 1e-4, varB > 1e-4 else { return nil }
        let covariance = sumAB / count - meanA * meanB
        return covariance / sqrt(varA * varB)
    }
}

// MARK: - 灰度/梯度平面

struct Plane {
    let width: Int
    let height: Int
    let values: [Float]

    init?(image: CGImage, scale: Int, gradient: Bool = false) {
        let w = max(1, image.width / scale)
        let h = max(1, image.height / scale)
        guard let ctx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let buffer = data.bindMemory(to: UInt8.self, capacity: w * h)

        var luma = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) { luma[i] = Float(buffer[i]) / 255 }

        if gradient {
            luma = Plane.sobel(luma, width: w, height: h)
        }
        self.width = w
        self.height = h
        self.values = luma
    }

    init(width: Int, height: Int, values: [Float]) {
        self.width = width
        self.height = height
        self.values = values
    }

    static func sobel(_ input: [Float], width: Int, height: Int) -> [Float] {
        var output = [Float](repeating: 0, count: width * height)
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                let gx = -input[i - width - 1] - 2 * input[i - 1] - input[i + width - 1]
                    + input[i - width + 1] + 2 * input[i + 1] + input[i + width + 1]
                let gy = -input[i - width - 1] - 2 * input[i - width] - input[i - width + 1]
                    + input[i + width - 1] + 2 * input[i + width] + input[i + width + 1]
                output[i] = sqrt(gx * gx + gy * gy)
            }
        }
        return output
    }

    /// 纹理强度：全图梯度均值。近乎纯色的画面配准没有意义，需要上层特殊处理。
    var texture: Double {
        guard !values.isEmpty else { return 0 }
        var sum: Double = 0
        for value in values { sum += Double(value) }
        return sum / Double(values.count)
    }
}

// MARK: - 相位相关

enum PhaseCorrelation {
    /// 返回粗位移候选（粗层像素，y 向下），按相关峰从强到弱。
    static func peaks(_ a: Plane, _ b: Plane, maxPeaks: Int) -> [CGPoint] {
        let w = FFT.nextPowerOfTwo(max(a.width, b.width))
        let h = FFT.nextPowerOfTwo(max(a.height, b.height))
        guard w > 0, h > 0, w * h <= 4096 * 4096 else { return [] }

        var ar = [Float](repeating: 0, count: w * h), ai = ar
        var br = ar, bi = ar

        // 去均值 + Hann 窗，压边缘泄漏
        let meanA = mean(a.values), meanB = mean(b.values)
        fill(&ar, plane: a, width: w, height: h, mean: meanA)
        fill(&br, plane: b, width: w, height: h, mean: meanB)

        FFT.transform2D(&ar, &ai, width: w, height: h, inverse: false)
        FFT.transform2D(&br, &bi, width: w, height: h, inverse: false)

        // 互功率谱归一化
        var cr = [Float](repeating: 0, count: w * h)
        var ci = cr
        for i in 0..<(w * h) {
            let re = ar[i] * br[i] + ai[i] * bi[i]
            let im = ai[i] * br[i] - ar[i] * bi[i]
            let magnitude = max(sqrt(re * re + im * im), 1e-8)
            cr[i] = re / magnitude
            ci[i] = im / magnitude
        }
        FFT.transform2D(&cr, &ci, width: w, height: h, inverse: true)

        var surface = [Double](repeating: 0, count: w * h)
        var maxValue = 0.0
        for i in 0..<(w * h) {
            let value = Double(cr[i] * cr[i] + ci[i] * ci[i])
            surface[i] = value
            if value > maxValue { maxValue = value }
        }
        guard maxValue > 0 else { return [] }

        var result: [CGPoint] = []
        var working = surface
        for _ in 0..<maxPeaks {
            var bestIndex = -1
            var bestValue = -Double.infinity
            for i in 0..<(w * h) where working[i] > bestValue {
                bestValue = working[i]
                bestIndex = i
            }
            guard bestIndex >= 0, bestValue > maxValue * 0.05 else { break }
            let py = bestIndex / w, px = bestIndex % w
            // 环绕：超过一半就是负位移
            let shiftX = px <= w / 2 ? px : px - w
            let shiftY = py <= h / 2 ? py : py - h
            result.append(CGPoint(x: shiftX, y: shiftY))
            // 抑制邻域，找下一个峰
            let radius = 6
            for dy in -radius...radius {
                for dx in -radius...radius {
                    let yy = (py + dy + h) % h
                    let xx = (px + dx + w) % w
                    working[yy * w + xx] = 0
                }
            }
        }
        return result
    }

    private static func mean(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        var sum: Float = 0
        for value in values { sum += value }
        return sum / Float(values.count)
    }

    private static func fill(
        _ target: inout [Float], plane: Plane, width: Int, height: Int, mean: Float
    ) {
        for y in 0..<height {
            for x in 0..<width {
                var value: Float = 0
                if x < plane.width, y < plane.height {
                    value = plane.values[y * plane.width + x] - mean
                    // Hann 窗
                    let wx = 0.5 - 0.5 * cos(2 * Float.pi * Float(x) / Float(max(plane.width - 1, 1)))
                    let wy = 0.5 - 0.5 * cos(2 * Float.pi * Float(y) / Float(max(plane.height - 1, 1)))
                    value *= wx * wy
                }
                target[y * width + x] = value
            }
        }
    }
}

// MARK: - FFT（radix-2，自实现，避免额外依赖）

enum FFT {
    static func nextPowerOfTwo(_ value: Int) -> Int {
        var result = 1
        while result < value { result <<= 1 }
        return result
    }

    static func transform(_ re: inout [Float], _ im: inout [Float], inverse: Bool) {
        let n = re.count
        guard n > 1, (n & (n - 1)) == 0 else { return }

        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 {
                j ^= bit
                bit >>= 1
            }
            j |= bit
            if i < j {
                re.swapAt(i, j)
                im.swapAt(i, j)
            }
        }

        var length = 2
        while length <= n {
            let angle = (inverse ? 2.0 : -2.0) * Double.pi / Double(length)
            let wr = Float(cos(angle)), wi = Float(sin(angle))
            var start = 0
            while start < n {
                var curR: Float = 1, curI: Float = 0
                let half = length / 2
                for k in 0..<half {
                    let i0 = start + k
                    let i1 = i0 + half
                    let vR = re[i1] * curR - im[i1] * curI
                    let vI = re[i1] * curI + im[i1] * curR
                    re[i1] = re[i0] - vR
                    im[i1] = im[i0] - vI
                    re[i0] += vR
                    im[i0] += vI
                    let nextR = curR * wr - curI * wi
                    curI = curR * wi + curI * wr
                    curR = nextR
                }
                start += length
            }
            length <<= 1
        }

        if inverse {
            let scale = 1 / Float(n)
            for i in 0..<n {
                re[i] *= scale
                im[i] *= scale
            }
        }
    }

    static func transform2D(_ re: inout [Float], _ im: inout [Float], width: Int, height: Int, inverse: Bool) {
        var rowR = [Float](repeating: 0, count: width)
        var rowI = rowR
        for y in 0..<height {
            let base = y * width
            for x in 0..<width {
                rowR[x] = re[base + x]
                rowI[x] = im[base + x]
            }
            transform(&rowR, &rowI, inverse: inverse)
            for x in 0..<width {
                re[base + x] = rowR[x]
                im[base + x] = rowI[x]
            }
        }

        var colR = [Float](repeating: 0, count: height)
        var colI = colR
        for x in 0..<width {
            for y in 0..<height {
                colR[y] = re[y * width + x]
                colI[y] = im[y * width + x]
            }
            transform(&colR, &colI, inverse: inverse)
            for y in 0..<height {
                re[y * width + x] = colR[y]
                im[y * width + x] = colI[y]
            }
        }
    }
}
// MARK: - M2 自检

enum StitchRegisterSelfTest {
    static func run() -> Bool {
        var failures: [String] = []
        let started = Date()

        func check(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }

        guard let canvas = texture(width: 900, height: 700, seed: 7) else {
            print("[stitch-reg] 无法生成测试纹理")
            return false
        }

        func crop(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> CGImage? {
            canvas.cropping(to: CGRect(x: x, y: y, width: w, height: h))
        }
        // cur(x,y) == prev(x - dx, y - dy)，所以 cur 从 (origin - d) 裁
        func pair(dx: Int, dy: Int, w: Int = 420, h: Int = 320) -> (CGImage, CGImage)? {
            guard let prev = crop(220, 200, w, h),
                  let cur = crop(220 - dx, 200 - dy, w, h) else { return nil }
            return (prev, cur)
        }

        // 1) 无先验，纯靠配准找回 (37, 21)
        if let (prev, cur) = pair(dx: 37, dy: 21) {
            let t0 = Date()
            let match = StitchRegister.match(previous: prev, current: cur, prior: .none)
            let elapsed = Date().timeIntervalSince(t0)
            if let match {
                check(abs(match.dx - 37) <= 1.0, "无先验 dx=\(match.dx)，期望 37")
                check(abs(match.dy - 21) <= 1.0, "无先验 dy=\(match.dy)，期望 21")
                check(match.confidence > 0.3, "无先验置信度过低 \(match.confidence)")
                check(match.overlap > 0.5, "重叠率异常 \(match.overlap)")
                print(String(format: "[stitch-reg] 无先验: d=(%.2f, %.2f) conf=%.2f overlap=%.2f %.0fms",
                             match.dx, match.dy, match.confidence, match.overlap, elapsed * 1000))
            } else {
                failures.append("无先验配准返回 nil，期望 (37, 21)")
            }
        } else {
            failures.append("测试素材构造失败")
        }

        // 2) 精确先验（只有相机在动）
        if let (prev, cur) = pair(dx: -52, dy: -33) {
            let prior = StitchRegister.Prior.exact(CGPoint(x: -52, y: -33))
            if let match = StitchRegister.match(previous: prev, current: cur, prior: prior) {
                check(abs(match.dx + 52) <= 1.0, "精确先验 dx=\(match.dx)，期望 -52")
                check(abs(match.dy + 33) <= 1.0, "精确先验 dy=\(match.dy)，期望 -33")
                print(String(format: "[stitch-reg] 精确先验: d=(%.2f, %.2f) conf=%.2f",
                             match.dx, match.dy, match.confidence))
            } else {
                failures.append("精确先验配准返回 nil，期望 (-52, -33)")
            }
        }

        // 3) 先验有偏（拖内容时鼠标位移不准），配准要能拉回来
        if let (prev, cur) = pair(dx: 41, dy: 12) {
            let prior = StitchRegister.Prior.approx(CGPoint(x: 28, y: 4), tolerance: 40)
            if let match = StitchRegister.match(previous: prev, current: cur, prior: prior) {
                check(abs(match.dx - 41) <= 1.5, "偏差先验 dx=\(match.dx)，期望 41")
                check(abs(match.dy - 12) <= 1.5, "偏差先验 dy=\(match.dy)，期望 12")
                print(String(format: "[stitch-reg] 偏差先验: d=(%.2f, %.2f) conf=%.2f",
                             match.dx, match.dy, match.confidence))
            } else {
                failures.append("偏差先验配准返回 nil，期望 (41, 12)")
            }
        }

        // 4) 纯色帧：配准必须放弃，让上层走兜底
        if let flat = solid(width: 300, height: 220, value: 250) {
            let match = StitchRegister.match(previous: flat, current: flat, prior: .exact(CGPoint(x: 10, y: 10)))
            check(match == nil, "纯色帧不应给出配准结果，实际 \(String(describing: match))")
        }

        // 5) 重叠太少：必须拒绝，不能硬拼（两块只压到 7%）
        if let prev = crop(400, 200, 420, 320), let cur = crop(10, 200, 420, 320) {
            let match = StitchRegister.match(previous: prev, current: cur, prior: .none)
            check(match == nil, "重叠 7% 时应拒绝，实际 \(String(describing: match))")
        }

        let total = Date().timeIntervalSince(started)
        if failures.isEmpty {
            print(String(format: "[stitch-reg] PASS (%.0fms)", total * 1000))
            return true
        }
        for failure in failures { print("[stitch-reg] FAIL \(failure)") }
        print(String(format: "[stitch-reg] FAILED (%d 项, %.0fms)", failures.count, total * 1000))
        return false
    }

    // MARK: 素材

    /// 两级噪声：粗块给结构，细噪声给边缘，接近真实截图而非纯随机。
    static func texture(width: Int, height: Int, seed: UInt64) -> CGImage? {
        var state = seed &* 2862933555777941757 &+ 3037000493
        func next() -> UInt8 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8((state >> 33) & 0xFF)
        }
        let blockW = 23, blockH = 17
        let cols = (width + blockW - 1) / blockW
        var blocks = [UInt8](repeating: 0, count: cols * ((height + blockH - 1) / blockH))
        for i in 0..<blocks.count { blocks[i] = 40 &+ next() / 2 }

        var buffer = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let b = blocks[(y / blockH) * cols + (x / blockW)]
                let fine = Int(next() / 16)
                buffer[y * width + x] = UInt8(min(255, Int(b) + fine))
            }
        }
        return image(from: buffer, width: width, height: height)
    }

    static func solid(width: Int, height: Int, value: UInt8) -> CGImage? {
        image(from: [UInt8](repeating: value, count: width * height), width: width, height: height)
    }

    static func image(from buffer: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(buffer) as CFData) else { return nil }
        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
