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
    @State private var fileTools: FileToolsRequest?
    @State private var retryingJob: TransferJob?
    @State private var handledFailedJobs: Set<String> = []
    @State private var errorMessage: String?
    #if DEBUG
    @State private var didAutoSend = false
    #endif

    private var currentPeer: Peer {
        store.snapshot.peers.first { $0.id == peer.id } ?? peer
    }

    private var jobs: [TransferJob] {
        store.snapshot.jobs(for: peer.id)
    }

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

            if !currentPeer.isOnline {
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
            composer
                .padding(.bottom, 26)
                .background(.bar)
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
                        Text("\(currentPeer.isOnline ? "在线" : "离线") · \(currentPeer.platformLabel)")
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
            Text("照片可先编辑再发送，最多一次选 9 张。")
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
        .sheet(item: $fileTools) { request in
            FileToolsSheet(url: request.url)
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
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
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
                        .padding(.top, 80)
                    }

                    ForEach(jobs) { job in
                        MessageRow(
                            job: job,
                            thumbnail: thumbnail(for: job),
                            onOpen: { open(job) },
                            onRetry: { retry(job) },
                            onFavorite: { store.setFavorite(job, !job.favorite) }
                        )
                        .contextMenu {
                            if !job.isText, !job.isImage, job.isDone,
                               let url = store.localURL(for: job),
                               FileToolsSheet.supports(url) {
                                Button {
                                    fileTools = FileToolsRequest(url: url)
                                } label: {
                                    Label("文件工具…", systemImage: "wrench.and.screwdriver")
                                }
                            }
                        }
                    }

                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: jobs.count) {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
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
            // 选完照片先进入编辑，确认后再发送。
            editingPhoto = EditablePhoto(index: start, url: staged[0])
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