import SwiftUI
import QuickLook

struct StatusSquare: View {
    let color: Color
    var pulsing: Bool = false
    @State private var dimmed = false

    var body: some View {
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(color)
            .frame(width: 8, height: 8)
            .opacity(pulsing ? (dimmed ? 0.25 : 1) : 1)
            .onAppear { startPulseIfNeeded() }
            .onChange(of: pulsing) { _, _ in startPulseIfNeeded() }
            .accessibilityHidden(true)
    }

    private func startPulseIfNeeded() {
        guard pulsing else {
            dimmed = false
            return
        }
        dimmed = false
        withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
            dimmed = true
        }
    }
}

extension TransferJob {
    var statusColor: Color {
        switch state {
        case "queued", "waiting_connection": return Color(.systemGray3)
        case "sending", "receiving": return Color(red: 0.58, green: 0.88, blue: 0.64)
        case "received": return Color(red: 0.18, green: 0.68, blue: 0.36)
        case "failed", "canceled": return Color(red: 0.90, green: 0.26, blue: 0.24)
        default: return Color(.systemGray3)
        }
    }

    var statusPulses: Bool { isActive }
}

private struct BubblePalette {
    let background: Color
    let primary: Color
    let secondary: Color
    let accent: Color
}

private func palette(for job: TransferJob, scheme: ColorScheme) -> BubblePalette {
    if job.isOutgoing {
        if scheme == .dark {
            return BubblePalette(
                background: Color(red: 0.16, green: 0.34, blue: 0.23),
                primary: .white,
                secondary: Color.white.opacity(0.72),
                accent: Color(red: 0.62, green: 0.92, blue: 0.70)
            )
        }
        return BubblePalette(
            background: Color(red: 0.85, green: 0.96, blue: 0.89),
            primary: Color(red: 0.08, green: 0.22, blue: 0.13),
            secondary: Color(red: 0.20, green: 0.40, blue: 0.28),
            accent: Color(red: 0.10, green: 0.48, blue: 0.28)
        )
    }
    return BubblePalette(
        background: Color(.secondarySystemBackground),
        primary: .primary,
        secondary: .secondary,
        accent: .accentColor
    )
}

struct TextBubble: View {
    let job: TransferJob
    var onJoinInvite: ((PartyInvite.Payload) -> Void)?
    var onOpenLedger: ((LedgerInvite.Payload) -> Void)?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = palette(for: job, scheme: scheme)
        if let invite = PartyInvite.parse(job.text) {
            inviteBubble(invite, palette: p)
        } else if let invite = LedgerInvite.parse(job.text) {
            ledgerBubble(invite, palette: p)
        } else {
            Text(job.text ?? "")
                .font(.system(size: 15))
                .foregroundStyle(p.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(p.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    /// 邀请消息不用纯文本：一眼能看出是「进房邀请」，点一下直接加入。
    private func inviteBubble(_ invite: PartyInvite.Payload, palette p: BubblePalette) -> some View {
        Button {
            onJoinInvite?(invite)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "person.3.fill").font(.system(size: 13, weight: .semibold))
                    Text("聚会邀请").font(.system(size: 14, weight: .semibold))
                }
                Text("\(invite.from) 开了个房间")
                    .font(.system(size: 12))
                    .opacity(0.8)
                HStack(spacing: 6) {
                    Text("房间 \(invite.code)")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Spacer(minLength: 6)
                    Text("加入")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.white.opacity(job.isOutgoing ? 0.22 : 0.18),
                                    in: Capsule())
                }
            }
            .foregroundStyle(p.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 210, alignment: .leading)
            .background(p.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    /// 备忘邀请：和聚会邀请同样的手感，点一下直接进那本备忘。
    private func ledgerBubble(_ invite: LedgerInvite.Payload, palette p: BubblePalette) -> some View {
        Button {
            onOpenLedger?(invite)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "tablecells").font(.system(size: 13, weight: .semibold))
                    Text("备忘邀请").font(.system(size: 14, weight: .semibold))
                }
                Text("\(invite.from ?? "对方") 把「\(invite.title ?? "一份备忘")」共享给你")
                    .font(.system(size: 12))
                    .opacity(0.8)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer(minLength: 0)
                    Text("打开")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.white.opacity(job.isOutgoing ? 0.22 : 0.18), in: Capsule())
                }
            }
            .foregroundStyle(p.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 220, alignment: .leading)
            .background(p.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

struct ImageBubble: View {
    let job: TransferJob
    var thumbnail: UIImage?
    var onOpen: (() -> Void)?

    /// 发图时一起写的那句话。跟图片是同一条消息，不能画在图片上被图盖住。
    private var note: String? {
        let n = (job.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? nil : n
    }

    var body: some View {
        Button {
            onOpen?()
        } label: {
            VStack(spacing: 0) {
                Group {
                    if job.filesCleared {
                        ZStack {
                            Color(.tertiarySystemFill)
                            VStack(spacing: 6) {
                                Image(systemName: "trash.slash")
                                    .font(.system(size: 24))
                                    .foregroundStyle(.secondary)
                                Text("文件已删除")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            Color(.tertiarySystemFill)
                            Image(systemName: "photo")
                                .font(.system(size: 26))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(width: 210, height: 150)
                .clipped()

                // 图片下面单独一条深色底：留言 + 文件名 + 大小，永远看得见。
                VStack(alignment: .leading, spacing: 3) {
                    if let note {
                        Text(note)
                            .font(.system(size: 12))
                            .foregroundStyle(.white)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: 6) {
                        Text(job.fileName)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(job.filesCleared ? "文件已删除" : job.sizeLabel)
                            .font(.system(size: 9.5))
                            .fixedSize()
                    }
                    .foregroundStyle(.white.opacity(note == nil ? 0.9 : 0.6))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .frame(width: 210, alignment: .leading)
                .background(Color(white: 0.13))
            }
            .frame(width: 210)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

struct FileBubble: View {
    let job: TransferJob
    var onOpen: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = palette(for: job, scheme: scheme)
        Button {
            if job.isDone { onOpen?() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: job.filesCleared ? "trash.slash" : "doc.fill")
                    .font(.system(size: 19))
                    .foregroundStyle(p.accent)
                    .frame(width: 34, height: 40)
                    .background(p.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 3) {
                    Text(job.fileName)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(p.primary)
                        .lineLimit(2)
                    // 文件被删掉之后消息还在，这里明确写清楚，别让人以为点开还能看。
                    if job.filesCleared {
                        Text("文件已删除")
                            .font(.caption2)
                            .foregroundStyle(p.secondary)
                    } else {
                        Text(job.isOutgoing ? "\(job.sizeLabel) · \(job.statusLabel)" : job.sizeLabel)
                            .font(.caption2)
                            .foregroundStyle(p.secondary)
                    }
                    // 随文件写的那句留言，发送方 / 接收方都要看得到。
                    if let note = job.note, !note.isEmpty {
                        Text(note)
                            .font(.system(size: 12))
                            .foregroundStyle(p.primary.opacity(0.85))
                            .lineLimit(4)
                            .multilineTextAlignment(.leading)
                            .padding(.top, 1)
                    }
                }
                Spacer(minLength: 2)
            }
            .padding(10)
            .frame(maxWidth: 240, alignment: .leading)
            .background(p.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

struct MessageRow: View {
    let job: TransferJob
    var thumbnail: UIImage?
    var onOpen: (() -> Void)?
    var onRetry: (() -> Void)?
    var onFavorite: (() -> Void)?
    var onJoinInvite: ((PartyInvite.Payload) -> Void)?
    var onOpenLedger: ((LedgerInvite.Payload) -> Void)?

    var body: some View {
        HStack(alignment: .bottom, spacing: 7) {
            if job.isOutgoing { Spacer(minLength: 42) }

            VStack(alignment: job.isOutgoing ? .trailing : .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 7) {
                    // 状态已经写在气泡下面的「已送达 / 发送中」里，不再额外挂小方块。
                    if job.isText {
                        TextBubble(job: job, onJoinInvite: onJoinInvite, onOpenLedger: onOpenLedger)
                    } else if job.isImage {
                        ImageBubble(job: job, thumbnail: thumbnail, onOpen: onOpen)
                    } else {
                        FileBubble(job: job, onOpen: onOpen)
                    }
                }

                HStack(spacing: 4) {
                    Text(job.timeLabel)
                    if job.isOutgoing { Text("· \(job.statusLabel)") }
                    if let err = job.error, !err.isEmpty {
                        Text("· \(err)").lineLimit(1)
                    }
                    // 收藏：收藏的消息不会被保留期清理，收藏的文件也不会被删除。
                    Button {
                        onFavorite?()
                    } label: {
                        Image(systemName: job.favorite ? "star.fill" : "star")
                            .font(.system(size: 11))
                            .foregroundStyle(job.favorite ? Color.yellow : Color.secondary.opacity(0.6))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(job.favorite ? "取消收藏" : "收藏")
                }
                .font(.system(size: 10))
                .foregroundStyle(job.isFailed ? Color.red.opacity(0.85) : Color.secondary.opacity(0.75))
                .padding(.horizontal, 2)

                if job.isFailed && job.isOutgoing {
                    Button {
                        onRetry?()
                    } label: {
                        Label("重新发送", systemImage: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                }
            }

            if !job.isOutgoing { Spacer(minLength: 42) }
        }
    }
}

/// QuickLook 预览收到的文件。
struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        context.coordinator.url = url
        controller.reloadData()
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

/// 图片全屏浏览，支持双击放大和拖动。
struct ImagePreviewView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { scale = min(max(lastScale * $0, 1), 5) }
                            .onEnded { _ in lastScale = scale }
                    )
                    .gesture(
                        DragGesture()
                            .onChanged {
                                offset = CGSize(
                                    width: lastOffset.width + $0.translation.width,
                                    height: lastOffset.height + $0.translation.height
                                )
                            }
                            .onEnded { _ in lastOffset = offset }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation {
                            scale = scale > 1 ? 1 : 2.5
                            lastScale = scale
                            if scale == 1 {
                                offset = .zero
                                lastOffset = .zero
                            }
                        }
                    }
            }
            VStack {
                HStack {
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.white.opacity(0.18), in: Circle())
                    }
                    .padding(16)
                }
                Spacer()
            }
        }
    }
}
/// 前台常亮开关：默认开，设置里可以关掉（关掉后按系统时间熄屏）。
enum KeepAwake {
    static let key = "daKeepAwake"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    static func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
        refresh()
    }

    /// 在聚会房间里（等人、看到牌桌）一律常亮，不看设置——房间里有倒计时，
    /// 熄屏等于掉线。离开房间就把控制权还给设置。
    private(set) static var inGame = false

    static func setInGame(_ on: Bool) {
        guard inGame != on else { return }
        inGame = on
        refresh()
    }

    /// 只在应用可见时接管自动熄屏；后台一律还给系统。
    static func refresh() {
        let visible = UIApplication.shared.applicationState != .background
        UIApplication.shared.isIdleTimerDisabled = visible && (enabled || inGame)
    }
}
