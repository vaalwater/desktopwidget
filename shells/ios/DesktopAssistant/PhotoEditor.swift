import SwiftUI
import UIKit

enum PhotoCropRatio: String, CaseIterable, Identifiable {
    case free = "自由"
    case square = "1:1"
    case fourThree = "4:3"
    case threeFour = "3:4"
    case sixteenNine = "16:9"

    var id: String { rawValue }

    /// nil = 自由裁剪，四边各自拖。
    var value: CGFloat? {
        switch self {
        case .free: return nil
        case .square: return 1
        case .fourThree: return 4.0 / 3.0
        case .threeFour: return 3.0 / 4.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }
}

/// 一笔标注。点坐标是归一化的（相对当前这张已旋转、未裁剪的图）。
struct PhotoStroke: Identifiable {
    let id = UUID()
    var points: [CGPoint]
    var color: UIColor
    var width: CGFloat
}

private enum EditorMode: String, CaseIterable, Identifiable {
    case crop = "剪裁"
    case draw = "标注"
    var id: String { rawValue }
}

private let penColors: [(String, UIColor)] = [
    ("红", .systemRed),
    ("黄", .systemYellow),
    ("蓝", .systemBlue),
    ("白", .white),
    ("黑", .black)
]

struct PhotoEditorView: View {
    let source: UIImage
    var onCancel: () -> Void
    var onDone: (UIImage) -> Void

    @State private var quarterTurns = 0
    @State private var mode: EditorMode = .crop
    @State private var ratio: PhotoCropRatio = .free
    /// 归一化的裁剪框（在已旋转的图里）。
    @State private var cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var strokes: [PhotoStroke] = []
    @State private var live: PhotoStroke?
    @State private var penColor: UIColor = .systemRed
    @State private var dragStart: CGRect?

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                GeometryReader { geo in
                    let rect = fittedRect(in: geo.size)
                    ZStack {
                        Color.black
                        Image(uiImage: rotatedImage)
                            .resizable()
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)

                        // 笔迹：已有的 + 正在画的
                        Canvas { ctx, _ in
                            for stroke in strokes + (live.map { [$0] } ?? []) {
                                guard let first = stroke.points.first else { continue }
                                var path = Path()
                                path.move(to: viewPoint(first, in: rect))
                                for p in stroke.points.dropFirst() {
                                    path.addLine(to: viewPoint(p, in: rect))
                                }
                                ctx.stroke(
                                    path,
                                    with: .color(Color(uiColor: stroke.color)),
                                    style: StrokeStyle(
                                        lineWidth: max(1.5, stroke.width * rect.width),
                                        lineCap: .round,
                                        lineJoin: .round
                                    )
                                )
                            }
                        }
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(mode == .draw)
                        .gesture(drawGesture(in: rect), including: mode == .draw ? .all : .none)

                        if mode == .crop {
                            cropOverlay(in: rect)
                        }
                    }
                }

                Picker("模式", selection: $mode) {
                    ForEach(EditorMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)

                if mode == .crop {
                    cropControls
                } else {
                    penControls
                }
            }
            .navigationTitle("编辑照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { onDone(rendered()) }
                }
            }
            .onAppear {
                applyRatio()
                #if DEBUG
                // 回归钩子：铺一条笔迹 + 一个裁剪框，把成品写到 Documents 方便肉眼核对。
                if ProcessInfo.processInfo.environment["DA_IOS_PHOTO_DEMO"] == "1" {
                    mode = .draw
                    cropRect = CGRect(x: 0.15, y: 0.2, width: 0.6, height: 0.55)
                    strokes = [PhotoStroke(
                        points: (0...24).map { i in
                            CGPoint(x: 0.2 + 0.6 * Double(i) / 24, y: 0.75 - 0.4 * Double(i) / 24)
                        },
                        color: .systemRed,
                        width: 0.012
                    )]
                    let out = rendered()
                    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    if let data = out.jpegData(compressionQuality: 0.92) {
                        try? data.write(to: dir.appendingPathComponent("photo-demo-render.jpg"))
                    }
                }
                #endif
            }
        }
    }

    // MARK: - 控制条

    private var cropControls: some View {
        VStack(spacing: 8) {
            Picker("比例", selection: $ratio) {
                ForEach(PhotoCropRatio.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .onChange(of: ratio) { _, _ in applyRatio() }

            HStack(spacing: 8) {
                Button {
                    turn(right: false)
                } label: {
                    Label("左转", systemImage: "rotate.left")
                }
                .buttonStyle(.bordered)

                Button {
                    turn(right: true)
                } label: {
                    Label("右转", systemImage: "rotate.right")
                }
                .buttonStyle(.bordered)

                Button {
                    quarterTurns = 0
                    strokes = []
                    ratio = .free
                    applyRatio()
                } label: {
                    Label("重置", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)

                Spacer(minLength: 0)

                Text("拖四个角剪裁")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 6)
    }

    private var penControls: some View {
        HStack(spacing: 12) {
            ForEach(penColors, id: \.0) { name, color in
                Button {
                    penColor = color
                } label: {
                    Circle()
                        .fill(Color(uiColor: color))
                        .frame(width: 26, height: 26)
                        .overlay(
                            Circle().stroke(
                                Color(.label).opacity(penColor == color ? 0.85 : 0),
                                lineWidth: 2
                            )
                        )
                }
                .accessibilityLabel("\(name)色画笔")
            }
            Spacer(minLength: 4)
            Button {
                if !strokes.isEmpty { strokes.removeLast() }
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .buttonStyle(.bordered)
            .disabled(strokes.isEmpty)
            .accessibilityLabel("撤销上一步")

            Button {
                strokes = []
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.bordered)
            .disabled(strokes.isEmpty)
            .accessibilityLabel("清空标注")
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }

    // MARK: - 裁剪框

    private func cropOverlay(in rect: CGRect) -> some View {
        let frame = viewRect(cropRect, in: rect)
        return ZStack {
            // 框外压暗
            Path { p in
                p.addRect(rect)
                p.addRect(frame)
            }
            .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            // 三分线
            Path { p in
                for i in 1...2 {
                    let x = frame.minX + frame.width * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: frame.minY))
                    p.addLine(to: CGPoint(x: x, y: frame.maxY))
                    let y = frame.minY + frame.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: frame.minX, y: y))
                    p.addLine(to: CGPoint(x: frame.maxX, y: y))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.8)
            .allowsHitTesting(false)

            Rectangle()
                .stroke(Color.white, lineWidth: 1.5)
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
                .contentShape(Rectangle())
                .gesture(moveGesture(in: rect))

            handle(.tl, at: CGPoint(x: cropRect.minX, y: cropRect.minY), in: rect)
            handle(.tr, at: CGPoint(x: cropRect.maxX, y: cropRect.minY), in: rect)
            handle(.bl, at: CGPoint(x: cropRect.minX, y: cropRect.maxY), in: rect)
            handle(.br, at: CGPoint(x: cropRect.maxX, y: cropRect.maxY), in: rect)
        }
    }

    private enum Corner: Hashable { case tl, tr, bl, br }

    private func handle(_ corner: Corner, at p: CGPoint, in rect: CGRect) -> some View {
        let c = viewPoint(p, in: rect)
        return Circle()
            .fill(Color.white)
            .frame(width: 20, height: 20)
            .overlay(Circle().stroke(Color.accentColor, lineWidth: 1))
            .contentShape(Circle().inset(by: -14))
            .position(x: c.x, y: c.y)
            .gesture(cornerGesture(corner, in: rect))
    }

    private func cornerGesture(_ corner: Corner, in rect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let p = CGPoint(
                    x: min(1, max(0, (value.location.x - rect.minX) / rect.width)),
                    y: min(1, max(0, (value.location.y - rect.minY) / rect.height))
                )
                var r = cropRect
                switch corner {
                case .tl:
                    r = CGRect(x: min(p.x, cropRect.maxX - 0.08), y: min(p.y, cropRect.maxY - 0.08),
                               width: cropRect.maxX - min(p.x, cropRect.maxX - 0.08),
                               height: cropRect.maxY - min(p.y, cropRect.maxY - 0.08))
                case .tr:
                    let right = max(p.x, cropRect.minX + 0.08)
                    let top = min(p.y, cropRect.maxY - 0.08)
                    r = CGRect(x: cropRect.minX, y: top, width: right - cropRect.minX, height: cropRect.maxY - top)
                case .bl:
                    let left = min(p.x, cropRect.maxX - 0.08)
                    let bottom = max(p.y, cropRect.minY + 0.08)
                    r = CGRect(x: left, y: cropRect.minY, width: cropRect.maxX - left, height: bottom - cropRect.minY)
                case .br:
                    let right = max(p.x, cropRect.minX + 0.08)
                    let bottom = max(p.y, cropRect.minY + 0.08)
                    r = CGRect(x: cropRect.minX, y: cropRect.minY,
                               width: right - cropRect.minX, height: bottom - cropRect.minY)
                }
                cropRect = constrain(r)
            }
    }

    private func moveGesture(in rect: CGRect) -> some Gesture {
        DragGesture()
            .onChanged { value in
                if dragStart == nil { dragStart = cropRect }
                guard let start = dragStart else { return }
                var r = start
                r.origin.x = min(1 - r.width, max(0, start.minX + value.translation.width / rect.width))
                r.origin.y = min(1 - r.height, max(0, start.minY + value.translation.height / rect.height))
                cropRect = r
            }
            .onEnded { _ in dragStart = nil }
    }

    /// 锁比例时把自由拖出来的框修正成目标比例；自由模式只做边界和最小尺寸约束。
    private func constrain(_ raw: CGRect) -> CGRect {
        var r = raw
        r.size.width = min(1, max(0.08, r.width))
        r.size.height = min(1, max(0.08, r.height))

        if let fixed = ratio.value {
            let imageAspect = currentAspectRatio
            // 归一化宽 w、高 h 时像素比 = (w*W)/(h*H) = fixed
            let h = r.width * imageAspect / fixed
            if h <= 1 {
                r.size.height = h
            } else {
                r.size.height = 1
                r.size.width = fixed / imageAspect
            }
        }
        r.origin.x = min(max(0, r.minX), 1 - r.width)
        r.origin.y = min(max(0, r.minY), 1 - r.height)
        return r
    }

    private func applyRatio() {
        guard let fixed = ratio.value else {
            cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            return
        }
        let aspect = currentAspectRatio
        var w: CGFloat = 1
        var h = w * aspect / fixed
        if h > 1 {
            h = 1
            w = fixed / aspect
        }
        cropRect = CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }

    /// 当前（已旋转）图片的宽高比。
    private var currentAspectRatio: CGFloat {
        let s = rotatedImage.size
        guard s.height > 0 else { return 1 }
        return s.width / s.height
    }

    // MARK: - 画笔

    private func drawGesture(in rect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let p = CGPoint(
                    x: min(1, max(0, (value.location.x - rect.minX) / rect.width)),
                    y: min(1, max(0, (value.location.y - rect.minY) / rect.height))
                )
                if live == nil {
                    live = PhotoStroke(points: [p], color: penColor, width: 0.006)
                } else {
                    live?.points.append(p)
                }
            }
            .onEnded { _ in
                if let stroke = live, stroke.points.count > 1 {
                    strokes.append(stroke)
                } else if let stroke = live, let only = stroke.points.first {
                    // 点一下也算一个圆点，方便点标注重点。
                    strokes.append(PhotoStroke(points: [only, only], color: stroke.color, width: stroke.width * 2.4))
                }
                live = nil
            }
    }

    // MARK: - 旋转

    private func turn(right: Bool) {
        quarterTurns = ((quarterTurns + (right ? 1 : 3)) % 4 + 4) % 4
        // 笔迹和裁剪框都是归一化坐标，跟着换轴就行。
        strokes = strokes.map { stroke in
            var s = stroke
            s.points = stroke.points.map { p in
                right ? CGPoint(x: 1 - p.y, y: p.x) : CGPoint(x: p.y, y: 1 - p.x)
            }
            return s
        }
        let r = cropRect
        cropRect = right
            ? CGRect(x: 1 - r.maxY, y: r.minX, width: r.height, height: r.width)
            : CGRect(x: r.minY, y: 1 - r.maxX, width: r.height, height: r.width)
    }

    // MARK: - 几何换算

    private var rotatedImage: UIImage {
        let base = source.normalizedImage()
        return quarterTurns == 0 ? base : base.rotated(quarterTurns: quarterTurns)
    }

    private func fittedRect(in size: CGSize) -> CGRect {
        let imageSize = rotatedImage.size
        guard imageSize.width > 0, imageSize.height > 0,
              size.width > 0, size.height > 0 else { return .zero }
        let scale = min(size.width / imageSize.width, size.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private func viewRect(_ r: CGRect, in rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX + r.minX * rect.width,
            y: rect.minY + r.minY * rect.height,
            width: r.width * rect.width,
            height: r.height * rect.height
        )
    }

    private func viewPoint(_ p: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
    }

    // MARK: - 出图

    private func rendered() -> UIImage {
        var image = rotatedImage
        let r = cropRect

        // 1) 先按裁剪框裁掉
        let fullFrame = r.minX <= 0.001 && r.minY <= 0.001 && r.width >= 0.999 && r.height >= 0.999
        if !fullFrame {
            let w = image.size.width * image.scale
            let h = image.size.height * image.scale
            let pixel = CGRect(x: r.minX * w, y: r.minY * h, width: r.width * w, height: r.height * h).integral
            if let cg = image.cgImage?.cropping(to: pixel) {
                image = UIImage(cgImage: cg, scale: image.scale, orientation: .up)
            }
        }
        guard !strokes.isEmpty else { return image }

        // 2) 再把笔迹按裁剪框换算，描到成品上
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: format).image { context in
            image.draw(at: .zero)
            let cg = context.cgContext
            for stroke in strokes {
                let mapped = stroke.points.map { p -> CGPoint in
                    CGPoint(
                        x: (p.x - r.minX) / r.width * image.size.width,
                        y: (p.y - r.minY) / r.height * image.size.height
                    )
                }
                guard let first = mapped.first else { continue }
                cg.setStrokeColor(stroke.color.cgColor)
                cg.setLineWidth(max(1.5, stroke.width * image.size.width / max(r.width, 0.01)))
                cg.setLineCap(.round)
                cg.setLineJoin(.round)
                cg.move(to: first)
                for p in mapped.dropFirst() { cg.addLine(to: p) }
                cg.strokePath()
            }
        }
    }
}

extension UIImage {
    func normalizedImage() -> UIImage {
        if imageOrientation == .up { return self }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func rotated(quarterTurns: Int) -> UIImage {
        let turns = ((quarterTurns % 4) + 4) % 4
        guard turns != 0 else { return self }

        let radians = CGFloat(turns) * .pi / 2
        let newSize = turns % 2 == 0
            ? size
            : CGSize(width: size.height, height: size.width)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale

        return UIGraphicsImageRenderer(size: newSize, format: format).image { context in
            let cg = context.cgContext
            cg.translateBy(x: newSize.width / 2, y: newSize.height / 2)
            cg.rotate(by: radians)
            draw(in: CGRect(
                x: -size.width / 2,
                y: -size.height / 2,
                width: size.width,
                height: size.height
            ))
        }
    }

    func centerCropped(aspect: CGFloat) -> UIImage {
        guard aspect > 0, let cg = cgImage else { return self }
        let width = CGFloat(cg.width)
        let height = CGFloat(cg.height)
        let current = width / height

        let cropRect: CGRect
        if current > aspect {
            let targetWidth = height * aspect
            cropRect = CGRect(x: (width - targetWidth) / 2, y: 0, width: targetWidth, height: height)
        } else {
            let targetHeight = width / aspect
            cropRect = CGRect(x: 0, y: (height - targetHeight) / 2, width: width, height: targetHeight)
        }

        guard let cropped = cg.cropping(to: cropRect.integral) else { return self }
        return UIImage(cgImage: cropped, scale: scale, orientation: .up)
    }
}