import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

enum OutgoingPayload {
    case text(String)
    case files([URL], String?)
}

struct CodeRequest: Identifiable {
    let id = UUID()
    let peer: Peer
    let payload: OutgoingPayload
}

struct EditablePhoto: Identifiable {
    let id = UUID()
    let index: Int
    let url: URL
}

struct ChatView: View {
    @EnvironmentObject private var store: TransferStore
    @Environment(\.dismiss) private var dismiss
    let peer: Peer

    @State private var draft = ""
    @State private var pendingFiles: [URL] = []
    @State private var showImporter = false
    @State private var showPhotoPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showAttachmentMenu = false
    @State private var isLoadingPhotos = false
    @State private var editingPhoto: EditablePhoto?
    @State private var codeRequest: CodeRequest?
    @State private var preview: URL?
    @State private var imagePreview: URL?
    @State private var fileAction: FileActionSheet?
    @State private var retryingJob: TransferJob?
    @State private var handledFailedJobs: Set<String> = []
    @State private var errorMessage: String?
    @State private var actionJob: TransferJob?
    @State private var showActions = false
    @State private var deleteJob: TransferJob?
    @State private var deletedNotice: String?
    #if DEBUG
    @State private var didAutoSend = false
    #endif

    private var currentPeer: Peer {
        store.snapshot.peers.first { $0.id == peer.id } ?? peer
    }

    private var jobs: [TransferJob] {
        store.snapshot.jobs(for: peer.id)
    }

    /// 外部文件归档用的「助手」会话：只读、只收。
    private var isLocalInbox: Bool { peer.id == "external-local" }

    private var todaySummary: String {
        let s = store.snapshot.todaySummary(for: peer.id)
        var text = "今天 发 \(s.sent) · 收 \(s.received)"
        if s.bytes > 0 {
            text += " · \(ByteCountFormatter.string(fromByteCount: Int64(s.bytes), countStyle: .file))"
        }
        return text
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(todaySummary)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(Color(.secondarySystemBackground).opacity(0.6))

            if !currentPeer.isOnline && !isLocalInbox {
                Label("对方当前不在线，消息会进入等待队列", systemImage: "wifi.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(Color(.secondarySystemBackground))
            }

            messageList
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isLocalInbox {
                Label("这里只收本机其它 App 分享过来的文件，不能往外发", systemImage: "tray.and.arrow.down")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .background(.bar)
            } else {
                composer
                    .padding(.bottom, 26)
                    .background(.bar)
            }
        }
        .navigationTitle(currentPeer.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel("关闭")
            }
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(currentPeer.name).font(.headline)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(currentPeer.isOnline ? Color.green : Color.gray.opacity(0.5))
                            .frame(width: 6, height: 6)
                        Text(isLocalInbox ? "本机 · 其它 App 分享的文件" : "\(currentPeer.isOnline ? "在线" : "离线") · \(currentPeer.platformLabel)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                do {
                    pendingFiles.append(contentsOf: try urls.map { try store.stagePickedFile($0) })
                } catch {
                    errorMessage = "无法读取所选文件：\(error.localizedDescription)"
                }
            case .failure(let error):
                errorMessage = "选择文件失败：\(error.localizedDescription)"
            }
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $photoItems,
            maxSelectionCount: 9,
            matching: .images,
            photoLibrary: .shared()
        )
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await loadPhotos(items) }
        }
        .confirmationDialog("添加附件", isPresented: $showAttachmentMenu, titleVisibility: .visible) {
            Button("从照片选择") { showPhotoPicker = true }
            Button("选择文件") { showImporter = true }
            Button("取消", role: .cancel) {}
        } message: {
            Text("最多一次选 9 张；选一张会先进编辑，多选则直接加入待发送。")
        }
        .sheet(item: $codeRequest) { request in
            CodePromptView(peer: request.peer) { code in
                store.setCode(code, for: request.peer.id)
                deliver(request.payload, code: code)
                codeRequest = nil
            } onCancel: {
                codeRequest = nil
                retryingJob = nil
            }
            .presentationDetents([.height(270)])
        }
        .sheet(item: $editingPhoto) { item in
            if let image = UIImage(contentsOfFile: item.url.path) {
                PhotoEditorView(source: image) {
                    editingPhoto = nil
                } onDone: { edited in
                    replacePhoto(at: item.index, with: edited)
                    editingPhoto = nil
                }
            }
        }
        .sheet(item: $preview) { url in
            QuickLookView(url: url)
                .ignoresSafeArea()
        }
        .fileActionSheets($fileAction)
        .messageActionDialog(
            job: actionJob,
            store: store,
            sheet: $fileAction,
            onFailure: { errorMessage = $0 },
            isPresented: $showActions
        )
        .confirmationDialog(
            "删除这条消息？",
            isPresented: Binding(get: { deleteJob != nil }, set: { if !$0 { deleteJob = nil } }),
            titleVisibility: .visible,
            presenting: deleteJob
        ) { job in
            Button("删除", role: .destructive) {
                if !store.delete(job) { errorMessage = "删除失败，可能已被清理" }
                deleteJob = nil
            }
            Button("取消", role: .cancel) { deleteJob = nil }
        } message: { job in
            Text(job.isText ? "这条文本消息会从本机记录里移除。" : "「\(job.fileName)」和本机文件会一起删掉。")
        }
        .fullScreenCover(item: $imagePreview) { url in
            ImagePreviewView(url: url)
        }
        .onChange(of: jobs.map { "\($0.id):\($0.state)" }) {
            if let failed = jobs.last(where: { job in
                job.isOutgoing && job.isFailed &&
                (job.error?.contains("口令") ?? false)
            }), !handledFailedJobs.contains(failed.id) {
                handledFailedJobs.insert(failed.id)
                retryingJob = failed
                if let payload = retryPayload(for: failed) {
                    codeRequest = CodeRequest(peer: currentPeer, payload: payload)
                }
            }
        }
        .onAppear {
            #if DEBUG
            guard !didAutoSend else { return }
            let env = ProcessInfo.processInfo.environment
            let code = env["DA_IOS_DEMO_CODE"] ?? "0000"
            if let text = env["DA_IOS_DEMO_TEXT"] {
                didAutoSend = true
                store.setCode(code, for: peer.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    _ = store.sendText(text, to: currentPeer, code: code)
                }
            } else if env["DA_IOS_PHOTO_EDIT"] == "1" {
                // 布局回归：造一张测试图直接进编辑页，验证剪裁框和标注笔。
                didAutoSend = true
                if let url = try? Self.makeTestPhoto() {
                    let staged = (try? store.stagePickedFile(url)) ?? url
                    pendingFiles = [staged]
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        editingPhoto = EditablePhoto(index: 0, url: staged)
                    }
                }
            } else if let path = env["DA_IOS_DEMO_FILE"] {
                didAutoSend = true
                store.setCode(code, for: peer.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    _ = store.sendFile(at: URL(fileURLWithPath: path), note: "来自 iPhone 的文件", to: currentPeer, code: code)
                }
            }
            #endif
        }
        .alert("操作失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("文件已删除", isPresented: Binding(
            get: { deletedNotice != nil },
            set: { if !$0 { deletedNotice = nil } }
        )) {
            Button("好", role: .cancel) { deletedNotice = nil }
        } message: {
            Text("这个文件已经从本机删掉，消息记录还留着。")
        }
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            List {
                if jobs.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text("还没有消息")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("发一条文本，或从「照片」「文件」里选一个")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                ForEach(jobs) { job in
                    // 用 List 的原生滑动：右滑删除、左滑收藏 / 操作。
                    // 不要自己糊 DragGesture——它和气泡自己的点击手势打架，滑动会被当成点开文件。
                    MessageRow(
                        job: job,
                        thumbnail: thumbnail(for: job),
                        onOpen: { open(job) },
                        onRetry: { retry(job) },
                        onFavorite: { store.setFavorite(job, !job.favorite) },
                        onJoinInvite: { invite in
                            PartyRouter.shared.acceptInvite(code: invite.code, address: invite.address)
                            dismiss()
                        },
                        onOpenLedger: { invite in
                            // 先收起聊天，再让「备忘」页把这一本顶出来。
                            LedgerOpenBus.shared.request(invite.ledger)
                            dismiss()
                        }
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 5, leading: 14, bottom: 5, trailing: 14))
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteJob = job
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            store.setFavorite(job, !job.favorite)
                        } label: {
                            Label(job.favorite ? "取消收藏" : "收藏",
                                  systemImage: job.favorite ? "star.slash" : "star")
                        }
                        .tint(.orange)
                        Button {
                            actionJob = job
                            showActions = true
                        } label: {
                            Label("操作", systemImage: "ellipsis.circle")
                        }
                        .tint(.blue)
                    }
                    .contextMenu {
                        MessageActionMenu(
                            job: job,
                            store: store,
                            sheet: $fileAction,
                            onFailure: { errorMessage = $0 }
                        )
                    }
                }

                Color.clear.frame(height: 1)
                    .id("bottom")
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets())
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: jobs.count) {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                // 人在这个会话里，来的新消息直接算已读。
                store.markChatSeen(peer.id)
            }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
                if isLocalInbox { store.markFilesSeen() }
                store.markChatSeen(peer.id)
            }
        }
        .background(Color(.systemBackground))
    }

    private var composer: some View {
        VStack(spacing: 6) {
            if !pendingFiles.isEmpty || isLoadingPhotos {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if isLoadingPhotos {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text("正在读取照片…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                        }

                        ForEach(pendingFiles.indices, id: \.self) { index in
                            let file = pendingFiles[index]
                            HStack(spacing: 7) {
                                if let image = UIImage(contentsOfFile: file.path) {
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 36, height: 36)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                        .overlay(alignment: .bottomTrailing) {
                                            Image(systemName: "pencil.circle.fill")
                                                .font(.system(size: 13))
                                                .foregroundStyle(.white, .black.opacity(0.55))
                                        }
                                        .onTapGesture {
                                            editingPhoto = EditablePhoto(index: index, url: file)
                                        }
                                } else {
                                    Image(systemName: "doc.fill")
                                        .foregroundStyle(.tint)
                                }
                                Text(file.lastPathComponent)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .frame(maxWidth: 120, alignment: .leading)
                                Button {
                                    pendingFiles.removeAll { $0 == file }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.tertiary)
                                }
                                .accessibilityLabel("移除 \(file.lastPathComponent)")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    showAttachmentMenu = true
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 18, weight: .medium))
                        .frame(width: 38, height: 38)
                        .background(Color(.secondarySystemBackground), in: Circle())
                }
                .accessibilityLabel("添加照片或文件")

                TextField(
                    pendingFiles.isEmpty ? "输入消息…" : "已选 \(pendingFiles.count) 个文件（可加留言）",
                    text: $draft,
                    axis: .vertical
                )
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                .onSubmit(submit)

                Button(action: submit) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(canSend ? Color.accentColor : Color(.systemGray3), in: Circle())
                }
                .disabled(!canSend)
                .accessibilityLabel("发送")
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 6)
        }
        .background(.bar)
    }

    private var canSend: Bool {
        !pendingFiles.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pendingFiles.isEmpty || !text.isEmpty else { return }

        let payload: OutgoingPayload
        if !pendingFiles.isEmpty {
            payload = .files(pendingFiles, text.isEmpty ? nil : text)
        } else {
            payload = .text(text)
        }

        if let code = store.code(for: peer.id), code.count == 4 {
            deliver(payload, code: code)
        } else {
            codeRequest = CodeRequest(peer: currentPeer, payload: payload)
        }
    }

    private func retry(_ job: TransferJob) {
        // 优先让 core 重发同一条记录；只有在记录里没有可用来源时
        // （老数据、原件已移走）才退回按原内容重新发一条。
        if store.retry(job) {
            return
        }
        if let reason = store.lastError,
           !reason.contains("原文件") && !reason.contains("找不到") && !reason.contains("No such") {
            errorMessage = reason
            return
        }
        guard let payload = retryPayload(for: job) else {
            errorMessage = "原文件已不在临时目录，请重新选择后再发送。"
            return
        }
        retryingJob = job
        if let code = store.code(for: peer.id), code.count == 4 {
            deliver(payload, code: code)
        } else {
            codeRequest = CodeRequest(peer: currentPeer, payload: payload)
        }
    }

    private func retryPayload(for job: TransferJob) -> OutgoingPayload? {
        if job.isText {
            guard let text = job.text, !text.isEmpty else { return nil }
            return .text(text)
        }
        guard let url = store.localURL(for: job) else { return nil }
        return .files([url], job.note)
    }

    private func deliver(_ payload: OutgoingPayload, code: String) {
        switch payload {
        case .text(let text):
            if store.sendText(text, to: currentPeer, code: code) {
                draft = ""
            } else {
                errorMessage = store.lastError ?? "发送失败"
            }
        case .files(let urls, let note):
            var failed: String?
            for url in urls {
                if !store.sendFile(at: url, note: note, to: currentPeer, code: code) {
                    failed = store.lastError ?? "发送失败"
                    break
                }
            }
            if let failed {
                errorMessage = failed
            } else {
                draft = ""
                pendingFiles = []
            }
        }
    }

    private func thumbnail(for job: TransferJob) -> UIImage? {
        guard job.isImage, let url = store.localURL(for: job) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    private func open(_ job: TransferJob) {
        // 文件被删掉之后消息还在：点它只能看到一句「文件已删除」。
        if job.filesCleared || store.localURL(for: job) == nil {
            deletedNotice = "文件已删除"
            return
        }
        guard job.isDone, let url = store.localURL(for: job) else { return }
        if job.isImage {
            imagePreview = url
        } else {
            preview = url
        }
    }

    private func loadPhotos(_ items: [PhotosPickerItem]) async {
        isLoadingPhotos = true
        defer {
            isLoadingPhotos = false
            photoItems = []
        }

        var staged: [URL] = []
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("photo-\(UUID().uuidString).\(ext)")
            do {
                try data.write(to: temp, options: .atomic)
                staged.append(try store.stagePickedFile(temp))
                try? FileManager.default.removeItem(at: temp)
            } catch {
                errorMessage = "读取照片失败：\(error.localizedDescription)"
            }
        }
        if !staged.isEmpty {
            let start = pendingFiles.count
            pendingFiles.append(contentsOf: staged)
            // 只有单选才顺带进编辑；多选直接排进待发送，想修哪张再点缩略图。
            if staged.count == 1 {
                editingPhoto = EditablePhoto(index: start, url: staged[0])
            }
        }
    }

    private func replacePhoto(at index: Int, with image: UIImage) {
        guard index < pendingFiles.count else { return }
        do {
            let url = try writeJPEG(image)
            let stagedURL = try store.stagePickedFile(url)
            pendingFiles[index] = stagedURL
            try? FileManager.default.removeItem(at: url)
        } catch {
            errorMessage = "保存编辑后的照片失败：\(error.localizedDescription)"
        }
    }

    #if DEBUG
    /// 编辑页回归用的测试图：斜向渐变 + 九宫格 + 一段文字，方便看剪裁和笔迹对不上。
    static func makeTestPhoto() throws -> URL {
        let size = CGSize(width: 1200, height: 900)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let colors = [UIColor.systemTeal.cgColor, UIColor.systemIndigo.cgColor]
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: [0, 1]
            ) {
                ctx.cgContext.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }
            ctx.cgContext.setStrokeColor(UIColor.white.withAlphaComponent(0.5).cgColor)
            ctx.cgContext.setLineWidth(2)
            for i in 1...5 {
                let x = size.width * CGFloat(i) / 6
                ctx.cgContext.move(to: CGPoint(x: x, y: 0))
                ctx.cgContext.addLine(to: CGPoint(x: x, y: size.height))
                let y = size.height * CGFloat(i) / 6
                ctx.cgContext.move(to: CGPoint(x: 0, y: y))
                ctx.cgContext.addLine(to: CGPoint(x: size.width, y: y))
            }
            ctx.cgContext.strokePath()
            let text = "测试图片 1200×900"
            text.draw(
                at: CGPoint(x: 60, y: 60),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 64, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
            )
        }
        guard let data = image.jpegData(compressionQuality: 0.92) else {
            throw NSError(domain: "PhotoEditor", code: 2, userInfo: [NSLocalizedDescriptionKey: "造图失败"])
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("photo-edit-test.jpg")
        try data.write(to: url, options: .atomic)
        return url
    }
    #endif

    private func writeJPEG(_ image: UIImage) throws -> URL {
        guard let data = image.jpegData(compressionQuality: 0.92) else {
            throw NSError(domain: "PhotoEditor", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法编码图片"])
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("edited-\(UUID().uuidString).jpg")
        try data.write(to: url, options: .atomic)
        return url
    }
}

struct CodePromptView: View {
    let peer: Peer
    var onSend: (String) -> Void
    var onCancel: () -> Void

    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("输入「\(peer.name)」屏幕上显示的 4 位连接口令")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                TextField("••••", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .focused($focused)
                    .padding(.vertical, 12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 48)
                    .onChange(of: code) { _, newValue in
                        code = String(newValue.filter(\.isNumber).prefix(4))
                    }

                Text("口令在对方的「通用设置」里，可随时刷新。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                Spacer(minLength: 0)
            }
            .padding(.top, 24)
            .navigationTitle("连接口令")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") { onSend(code) }
                        .disabled(code.count != 4)
                }
            }
            .onAppear { focused = true }
        }
    }
}