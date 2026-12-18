// 试卷切分位置的预览页。
// 自动识别和手动定位合成一条路：进来自动定位到答案标题，红线就停在那儿；
// 识别不出来就从第一页开头开始，用户自己滚到答案处。红线可以上下拖微调。

import SwiftUI
import PDFKit

/// 切分位置：第 `page` 页（1 起算），从这页顶端往下 `cutFromTop` 点处切开。
struct ExamCut: Equatable {
    var page: Int
    var cutFromTop: CGFloat
    var pageHeight: CGFloat

    /// 0…1，用来显示「距顶部 42%」。
    var fraction: CGFloat {
        pageHeight > 0 ? min(1, max(0, cutFromTop / pageHeight)) : 0
    }
}

/// 包一层 PDFView，顺便提供「视图坐标 ↔ 页内坐标」的换算。
final class PDFCutProbe: ObservableObject {
    weak var view: PDFView?
    /// 红线当前所在的视图坐标（y），对齐和重算都以它为准。
    var lineY: CGFloat = 0

    /// 红线当前位置对应的切点。点在页面留白（页外）时给最近的页，纵向自动夹到 0…页高。
    func cut(at point: CGPoint) -> ExamCut? {
        guard let view, let page = view.page(for: point, nearest: true),
              let doc = view.document else { return nil }
        let index = doc.index(for: page)
        guard index >= 0 else { return nil }
        let inPage = view.convert(point, to: page)
        let bounds = page.bounds(for: .mediaBox)
        let cut = min(max(bounds.height - inPage.y, 0), bounds.height)
        return ExamCut(page: index + 1, cutFromTop: cut, pageHeight: bounds.height)
    }

    /// 打开时把检测到的切点对齐到红线上；没有检测结果就停在第一页开头。
    func startup(cut: ExamCut?) {
        guard let view else { return }
        if let cut, let page = view.document?.page(at: cut.page - 1) {
            view.go(to: page)
            // 先把切点滚进视野（即使找不到内部 scrollView 也不至于停在第 1 页顶部），
            // 再按红线位置微调。布局和 autoScales 未必这么早就绪，多点几次。
            for delay in [0.0, 0.25, 0.7] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.align(cut: cut)
                }
            }
        } else if let first = view.document?.page(at: 0) {
            view.go(to: first)
        }
    }

    /// 让「切点」正好落在红线上。
    private func align(cut: ExamCut) {
        guard let view, let page = view.document?.page(at: cut.page - 1),
              let scroll = Self.scrollView(in: view) else { return }
        let height = page.bounds(for: .mediaBox).height
        let pagePoint = CGPoint(x: 0, y: max(0, height - cut.cutFromTop))
        let inView = view.convert(pagePoint, from: page)
        var offset = scroll.contentOffset
        offset.y += inView.y - lineY
        let maxY = max(0, scroll.contentSize.height - scroll.bounds.height)
        offset.y = min(max(0, offset.y), maxY)
        scroll.setContentOffset(offset, animated: false)
    }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for sub in view.subviews {
            if let found = scrollView(in: sub) { return found }
        }
        return nil
    }
}

private struct PDFCutView: UIViewRepresentable {
    let url: URL
    let probe: PDFCutProbe

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.backgroundColor = .secondarySystemBackground
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = PDFDocument(url: url)
        probe.view = view
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        probe.view = uiView
    }
}

struct ExamCutPreview: View {
    let url: URL
    /// 自动识别出来的切点；没有就从头开始让用户自己找。
    let initial: ExamCut?
    var onConfirm: (ExamCut) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var probe = PDFCutProbe()
    @State private var size: CGSize = .zero
    /// nil 表示还没定：等尺寸就绪后放到屏幕中线。
    @State private var lineY: CGFloat?
    @State private var dragStart: CGFloat?
    @State private var current: ExamCut?
    @State private var readout = "正在打开…"
    @State private var started = false

    private let tick = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let h = geo.size.height
                let w = geo.size.width
                let line = lineY ?? (h > 0 ? h / 2 : 0)

                ZStack(alignment: .topLeading) {
                    PDFCutView(url: url, probe: probe)
                        .ignoresSafeArea(edges: .bottom)

                    if h > 0, w > 0 {
                        // 红线 + 把手
                        Rectangle()
                            .fill(Color.red)
                            .frame(width: w, height: 2)
                            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                            .position(x: w / 2, y: line)

                        Circle()
                            .fill(Color.red)
                            .frame(width: 38, height: 38)
                            .overlay {
                                Image(systemName: "arrow.up.and.down")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                            .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                            .position(x: w - 34, y: line)

                        // 拖动热区：红线上下各 30 点，其余区域照常滚页。
                        Color.clear
                            .contentShape(Rectangle())
                            .frame(width: w, height: 60)
                            .position(x: w / 2, y: line)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        let base = dragStart ?? line
                                        if dragStart == nil { dragStart = base }
                                        let target = min(max(12, base + value.translation.height), max(12, h - 12))
                                        lineY = target
                                        probe.lineY = target
                                        refresh()
                                    }
                                    .onEnded { _ in
                                        dragStart = nil
                                        refresh()
                                    }
                            )

                        // 读数固定在顶部，不跟着线跑，免得被导航栏挤掉。
                        Text(readout)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.red, in: Capsule())
                            .padding(.leading, 12)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
                }
                .onAppear { setup(geo.size) }
                .onChange(of: geo.size) { _, new in setup(new) }
            }
            .navigationTitle("切分位置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("就用这里") {
                        if let cut = current {
                            onConfirm(cut)
                        }
                        dismiss()
                    }
                    .disabled(current == nil)
                }
            }
            .onReceive(tick) { _ in
                // 用户滚动时红线不动、内容是流动的，所以要按当前画面重算。
                refresh()
            }
        }
    }

    /// 尺寸就绪后再定红线位置（首次 onAppear 时 geo 可能还是 0，绝不能拿 0 当位置）。
    private func setup(_ newSize: CGSize) {
        guard newSize.width > 0, newSize.height > 0 else { return }
        size = newSize
        guard !started else { return }
        started = true
        let mid = newSize.height / 2
        lineY = mid
        probe.lineY = mid
        probe.startup(cut: initial)
        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { refresh() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { refresh() }
    }

    private func refresh() {
        let h = size.height
        guard size.width > 0, h > 0 else { return }
        let y = lineY ?? h / 2
        guard let cut = probe.cut(at: CGPoint(x: size.width / 2, y: y)) else {
            readout = "把红线拖到答案开始的位置"
            return
        }
        current = cut
        readout = "第 \(cut.page) 页 · 距顶部 \(Int((cut.fraction * 100).rounded()))%"
    }
}
