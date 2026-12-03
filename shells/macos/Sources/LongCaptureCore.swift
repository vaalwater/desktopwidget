import AppKit
import CoreGraphics

// MARK: - 长截屏核心：二维对齐

/// 一帧相对上一帧的位移。dx/dy 是画面内容的移动量，不是滚动条方向。
struct LongCaptureAlignment {
    let dx: Int
    let dy: Int
    /// 0...1，越高越可信。
    let confidence: Double
    /// 两帧重叠面积占单帧面积的比例。
    let overlap: Double
}

/// 基于“墨迹 + 边缘投影”的多尺度二维对齐器。
///
/// 不依赖页面的滚动事件，也不假设只有一个轴在动。Canvas 拖拽、滚动条、
/// 键盘滚动都只是产生两帧画面，这里统一测出真实平移。
enum LongCaptureAligner {
    private struct Gray {
        let w: Int
        let h: Int
        let data: [UInt8]
    }

    private static func gray(_ image: CGImage, width: Int = 640) -> Gray? {
        let w = width
        let h = max(24, min(720, image.height * w / max(1, image.width)))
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

    /// 墨迹掩码：只保留文字/图形笔画，忽略大面积留白。
    private static func inkMask(_ g: Gray, threshold: UInt8 = 190) -> [Bool] {
        var mask = [Bool](repeating: false, count: g.w * g.h)
        for i in 0..<(g.w * g.h) { mask[i] = g.data[i] < threshold }
        return mask
    }

    /// 行/列墨迹投影，用于粗搜索。文本页的列投影同样有效，只是峰值更窄。
    private static func profiles(_ mask: [Bool], w: Int, h: Int) -> (cols: [Double], rows: [Double]) {
        var cols = [Double](repeating: 0, count: w)
        var rows = [Double](repeating: 0, count: h)
        for y in 0..<h {
            for x in 0..<w where mask[y * w + x] {
                cols[x] += 1
                rows[y] += 1
            }
        }
        return (cols, rows)
    }

    /// 一维投影匹配：返回多个互不邻近的候选位移，满足 a[i] ≈ b[i+shift]。
    private static func bestShifts(
        _ a: [Double], _ b: [Double], limit: Int, sign: Int?, count: Int = 3
    ) -> [Int] {
        let n = a.count
        let bound = max(4, min(limit, n - 8))
        func score(_ s: Int) -> Double? {
            let start = max(0, -s)
            let end = min(n, n - s)
            guard end - start > n / 5 else { return nil }
            var total = 0.0
            var counter = 0
            var i = start
            while i < end {
                total += abs(a[i] - b[i + s])
                counter += 1
                i += 2
            }
            return total / Double(max(1, counter))
        }
        var ranked: [(Int, Double)] = []
        for s in -bound...bound where abs(s) >= 2 {
            if let sign, s != 0, (s < 0) != (sign < 0) { continue }
            guard let v = score(s) else { continue }
            ranked.append((s, v))
        }
        ranked.sort { $0.1 < $1.1 }
        var picked: [Int] = []
        for item in ranked {
            if picked.contains(where: { abs($0 - item.0) <= 6 }) { continue }
            picked.append(item.0)
            if picked.count >= count { break }
        }
        return picked
    }

    private static func bestShift(_ a: [Double], _ b: [Double], limit: Int, sign: Int?) -> Int? {
        bestShifts(a, b, limit: limit, sign: sign, count: 1).first
    }

    /// 墨迹重合度：重叠区里 ink 的对称差 / 并集，越低越好。
    /// 灰度 + 墨迹混合误差：纯墨迹在宽窗口缩略后会因抗锯齿/重绘差异偏高，
    /// 加上灰度 SAD 可以让真实位移从近似候选里区分出来。
    private static func matchScore(
        _ ga: Gray, _ gb: Gray,
        ma: [Bool], mb: [Bool],
        dx: Int, dy: Int
    ) -> (score: Double, overlap: Double, pixels: Int)? {
        let w = ga.w, h = ga.h
        let x0 = max(0, -dx), x1 = min(w, w - dx)
        let y0 = max(0, -dy), y1 = min(h, h - dy)
        guard x1 > x0, y1 > y0 else { return nil }
        let overlapArea = (x1 - x0) * (y1 - y0)
        guard overlapArea > w * h / 6 else { return nil }
        var grayTotal = 0
        var grayCount = 0
        var union = 0
        var mismatch = 0
        var y = y0
        while y < y1 {
            var x = x0
            while x < x1 {
                let aIdx = y * w + x
                let bIdx = (y + dy) * w + (x + dx)
                if (x - x0) % 2 == 0 && (y - y0) % 2 == 0 {
                    grayTotal += abs(Int(ga.data[aIdx]) - Int(gb.data[bIdx]))
                    grayCount += 1
                }
                let va = ma[aIdx], vb = mb[bIdx]
                if va || vb {
                    union += 1
                    if va != vb { mismatch += 1 }
                }
                x += 1
            }
            y += 1
        }
        guard union > 100, grayCount > 0 else { return nil }
        let gray = Double(grayTotal) / Double(grayCount) / 255.0
        let ink = Double(mismatch) / Double(union)
        return (gray * 0.65 + ink * 0.35, Double(overlapArea) / Double(w * h), union)
    }

    private static func inkScore(
        _ a: [Bool], _ b: [Bool], w: Int, h: Int, dx: Int, dy: Int
    ) -> (score: Double, overlap: Double, pixels: Int)? {
        let x0 = max(0, -dx), x1 = min(w, w - dx)
        let y0 = max(0, -dy), y1 = min(h, h - dy)
        guard x1 > x0, y1 > y0 else { return nil }
        let overlapArea = (x1 - x0) * (y1 - y0)
        let frameArea = w * h
        guard overlapArea > frameArea / 6 else { return nil }
        var union = 0
        var mismatch = 0
        var y = y0
        while y < y1 {
            var x = x0
            while x < x1 {
                let aIdx = y * w + x
                let bIdx = (y + dy) * w + (x + dx)
                let va = a[aIdx], vb = b[bIdx]
                if va || vb {
                    union += 1
                    if va != vb { mismatch += 1 }
                }
                x += 1
            }
            y += 1
        }
        guard union > 100 else { return nil }
        return (Double(mismatch) / Double(union), Double(overlapArea) / Double(frameArea), union)
    }

    /// - Parameters:
    ///   - expectedDx/expectedDy: 程序发起的移动方向；只用来缩小搜索范围，绝不当作真实位移。
    ///   - maxDx/maxDy: 单帧允许的最大位移。
    static func align(
        previous: CGImage,
        next: CGImage,
        expectedDx: Int? = nil,
        expectedDy: Int? = nil,
        maxDx: Int,
        maxDy: Int
    ) -> LongCaptureAlignment? {
        guard let ga = gray(previous), let gb = gray(next), ga.w == gb.w, ga.h == gb.h else { return nil }
        let w = ga.w, h = ga.h
        // 对齐在缩略图上做，位移/搜索范围必须换算到缩略图坐标。
        let scaleX = Double(w) / Double(max(1, previous.width))
        let scaleY = Double(h) / Double(max(1, previous.height))
        let maxSX = max(8, Int(Double(maxDx) * scaleX))
        let maxSY = max(8, Int(Double(maxDy) * scaleY))
        let expSX = expectedDx.map { Int(Double($0) * scaleX) }
        let expSY = expectedDy.map { Int(Double($0) * scaleY) }
        let ma = inkMask(ga), mb = inkMask(gb)
        let pa = profiles(ma, w: w, h: h)
        let pb = profiles(mb, w: w, h: h)

        let axisX = expSX != nil && expSX != 0
        let axisY = expSY != nil && expSY != 0
        let signX = expSX.map { $0 > 0 ? 1 : -1 }
        let signY = expSY.map { $0 > 0 ? 1 : -1 }

        var coarseX = 0
        var coarseY = 0
        var coarseXs = [0]
        var coarseYs = [0]
        if !axisY || axisX {
            coarseXs = bestShifts(pa.cols, pb.cols, limit: maxSX, sign: signX, count: axisX ? 1 : 8)
            coarseX = coarseXs.first ?? 0
        }
        if !axisX || axisY {
            coarseYs = bestShifts(pa.rows, pb.rows, limit: maxSY, sign: signY, count: axisY ? 1 : 8)
            coarseY = coarseYs.first ?? 0
        }

        // 在粗位移附近做二维精搜索；单轴模式严格锁死另一轴。
        // 没有期望方向时保留多个投影候选，避免重复纹理把唯一粗搜索带偏。
        let rangeX: [Int]
        if axisY && !axisX {
            rangeX = [0]
        } else if axisX {
            rangeX = Array(max(-maxSX, coarseX - 5)...min(maxSX, coarseX + 5))
        } else {
            rangeX = Array(Set(coarseXs.flatMap { c in
                Array(max(-maxSX, c - 5)...min(maxSX, c + 5))
            } + [0])).sorted()
        }
        let rangeY: [Int]
        if axisX && !axisY {
            rangeY = [0]
        } else if axisY {
            rangeY = Array(max(-maxSY, coarseY - 5)...min(maxSY, coarseY + 5))
        } else {
            rangeY = Array(Set(coarseYs.flatMap { c in
                Array(max(-maxSY, c - 5)...min(maxSY, c + 5))
            } + [0])).sorted()
        }

        var best: (dx: Int, dy: Int, score: Double, overlap: Double)?
        var second: (dx: Int, dy: Int, score: Double)?
        for dy in rangeY {
            for dx in rangeX {
                if let signX, dx != 0, (dx < 0) != (signX < 0) { continue }
                if let signY, dy != 0, (dy < 0) != (signY < 0) { continue }
                guard abs(dx) >= 2 || abs(dy) >= 2 else { continue }
                guard let r = matchScore(ga, gb, ma: ma, mb: mb, dx: dx, dy: dy) else { continue }
                if best == nil || r.score < best!.score {
                    if let b = best, abs(b.dx - dx) + abs(b.dy - dy) > 6 {
                        second = (b.dx, b.dy, b.score)
                    }
                    best = (dx, dy, r.score, r.overlap)
                } else if second == nil || r.score < second!.score {
                    if abs(dx - best!.dx) + abs(dy - best!.dy) > 6 {
                        second = (dx, dy, r.score)
                    }
                }
            }
        }
        guard let b = best else { return nil }
        let debug = ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil
        let margin = second.map { $0.score - b.score } ?? 1.0
        if debug {
            NSLog("aligner: best=(%d,%d) score=%.3f overlap=%.2f margin=%.3f scale=(%.2f,%.2f)",
                  b.dx, b.dy, b.score, b.overlap, margin, scaleX, scaleY)
        }
        guard abs(b.dx) >= 2 || abs(b.dy) >= 2 else { return nil }
        guard b.overlap >= 0.32 else { return nil }
        guard b.score <= 0.32 else { return nil }
        // 重复段落会制造多个相近高分；分差不够就拒绝，交给用户重试。
        guard margin >= 0.04 || b.score <= 0.18 else { return nil }

        let confidence = max(0, min(1, (1 - b.score) * min(1, margin / 0.15 + 0.35)))
        let outDx = Int((Double(b.dx) / scaleX).rounded())
        let outDy = Int((Double(b.dy) / scaleY).rounded())
        guard abs(outDx) >= 2 || abs(outDy) >= 2 else { return nil }
        return LongCaptureAlignment(dx: outDx, dy: outDy, confidence: confidence, overlap: b.overlap)
    }

    /// 整窗网页：浏览器 chrome 固定、页面只会纵向移动。直接在灰度图上扫完整纵向范围，
    /// 比投影粗搜索更适合 GitHub 这类行高重复、文字密集的页面。
    static func alignVerticalPage(
        previous: CGImage,
        next: CGImage,
        maxDy: Int
    ) -> LongCaptureAlignment? {
        guard let ga = gray(previous), let gb = gray(next), ga.w == gb.w, ga.h == gb.h else { return nil }
        let w = ga.w, h = ga.h
        let scaleY = Double(h) / Double(max(1, previous.height))
        let maxSY = max(8, Int(Double(maxDy) * scaleY))
        let minOverlapRows = max(40, h / 3)
        var results: [(score: Double, dy: Int, overlap: Double)] = []
        // 只接受页面向下滚动（画面内容上移，dy < 0）。
        for dy in -maxSY...(-2) {
            let y0 = max(0, -dy), y1 = min(h, h - dy)
            guard y1 - y0 >= minOverlapRows else { continue }
            var total = 0
            var count = 0
            var y = y0
            while y < y1 {
                var x = 0
                while x < w {
                    total += abs(Int(ga.data[y * w + x]) - Int(gb.data[(y + dy) * w + x]))
                    count += 1
                    x += 3
                }
                y += 2
            }
            guard count > 0 else { continue }
            results.append((Double(total) / Double(count), dy, Double(y1 - y0) / Double(h)))
        }
        guard let best = results.min(by: { $0.score < $1.score }) else { return nil }
        let second = results
            .filter { abs($0.dy - best.dy) > 3 }
            .min(by: { $0.score < $1.score })
        let margin = second.map { $0.score - best.score } ?? 99
        if ProcessInfo.processInfo.environment["DA_SHOT_DEBUG"] != nil {
            NSLog("aligner-vertical: dy=%d score=%.2f overlap=%.2f margin=%.2f", best.dy, best.score, best.overlap, margin)
        }
        guard best.overlap >= 0.30 else { return nil }
        guard best.score <= 15 else { return nil }
        let outDy = Int((Double(best.dy) / scaleY).rounded())
        guard outDy <= -2 else { return nil }
        return LongCaptureAlignment(
            dx: 0, dy: outDy,
            confidence: max(0, min(1, 1 - best.score / 60)),
            overlap: best.overlap
        )
    }
}
