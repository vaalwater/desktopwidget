// 窗口扫描：给宠物的"游到某个窗口边上"提供候选目标。
//
// 只读 bounds / layer / pid，**不读窗口标题**（标题需要屏幕录制权限，而这里的用途用不上）。
// 输出 AppKit 全局坐标（左下原点，pt），每秒最多推一次给 core。

import AppKit

enum WindowScanner {
    /// 主屏高度：CG 的 y 从屏幕顶往下，AppKit 从主屏底往上，翻转基准必须用主屏而不是 `NSScreen.main`
    ///（后者随焦点屏变化，多屏时会整体错位）。
    private static var flipBase: CGFloat {
        NSScreen.screens.first?.frame.maxY ?? 0
    }

    /// 枚举所有可当目标的窗口。规则见开发文档 §8.1。
    static func candidates(excluding pid: pid_t) -> [CGRect] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let screens = NSScreen.screens
        // 屏幕并集只算一次：原来写在循环里，等于每个窗口都重算一遍。
        let union = screens.reduce(CGRect.null) { acc, screen in
            acc.isNull ? screen.frame : acc.union(screen.frame)
        }
        var seen = Set<String>()
        var result: [CGRect] = []

        for info in raw {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let owner = info[kCGWindowOwnerPID as String] as? pid_t, owner != pid else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cg = CGRect(dictionaryRepresentation: boundsDict)
            else { continue }

            // 小面板、工具条不要
            guard cg.width >= 200, cg.height >= 120 else { continue }
            // 菜单栏区域（CG 坐标 top < 40）不要
            guard cg.minY >= 40 else { continue }

            // 名字可能为空（无屏幕录制权限），只按名字排掉几个系统进程
            if let name = info[kCGWindowOwnerName as String] as? String {
                if name.contains("Dock") || name.contains("Window Server") || name.contains("Control Center") {
                    continue
                }
            }

            // 窗口可能有一部分探出屏幕（比如整扇窗挂在屏幕上方）：钳进屏幕，
            // 这样"屋顶"永远在看得见的地方，宠物不会跳到屏幕外面去。
            var rect = CGRect(
                x: cg.minX,
                y: flipBase - cg.maxY,
                width: cg.width,
                height: cg.height
            )
            if !union.isNull { rect = rect.intersection(union) }
            guard !rect.isNull, rect.width >= 200, rect.height >= 120 else { continue }

            // 全屏 App 不当目标（宠物贴上去会被压在下面）。
            // 注意是"窗口占满整块屏幕"，不是"窗口自己全在屏里"——后者会把所有正常窗口都滤掉。
            let fullscreen = screens.contains { screen in
                let inter = screen.frame.intersection(rect)
                let sa = screen.frame.width * screen.frame.height
                return sa > 0 && !inter.isNull && inter.width * inter.height / sa > 0.95
            }
            if fullscreen { continue }

            // 同一 owner + 同一矩形常出现多条（同进程多窗口共享 bounds）
            let key = "\(owner)-\(Int(rect.minX))-\(Int(rect.minY))-\(Int(rect.width))-\(Int(rect.height))"
            guard seen.insert(key).inserted else { continue }

            result.append(rect)
            if result.count >= 64 { break }
        }

        // 没有「屏幕录制」权限时 `CGWindowListCopyWindowInfo` 只返回自家窗口（已被排除），
        // 结果就是空表。这时退化成"桌面左上区域"，宠物仍有明确去处，不会原地卡住。
        if result.isEmpty, let scr = NSScreen.main {
            let f = scr.visibleFrame
            result.append(
                CGRect(
                    x: f.minX + f.width * 0.08,
                    y: f.minY + f.height * 0.58,
                    width: f.width * 0.40,
                    height: f.height * 0.30
                )
            )
        }
        return result
    }

    /// 打成 `[x, y, w, h] × n` 的扁平数组，直接喂 `da_pet_set_candidates`。
    static func pack(_ rects: [CGRect]) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(rects.count * 4)
        for r in rects {
            out.append(Float(r.minX))
            out.append(Float(r.minY))
            out.append(Float(r.width))
            out.append(Float(r.height))
        }
        return out
    }
}
