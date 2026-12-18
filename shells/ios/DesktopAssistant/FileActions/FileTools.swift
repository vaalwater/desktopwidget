// 「解压查看」独立页：zip 解到临时目录，列出结果并给出后续动作。
// 原先的「文件工具」聚合页已拆掉，拆分功能独立成 FileActions/DocumentSplitView.swift。

import SwiftUI

struct UnzipView: View {
    let url: URL

    @Environment(\.dismiss) private var dismiss

    @State private var outputs: [URL] = []
    @State private var tempDir: URL?
    @State private var working = false
    @State private var didStart = false
    @State private var message: String?
    @State private var preview: URL?
    @State private var action: FileActionSheet?

    /// 结果行里的 Menu 收起后再弹 sheet，否则 set 的 sheet 会挂在正在消失的菜单上。
    private func presentAction(_ next: FileActionSheet) {
        SheetPresentation.present(next, into: $action)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("压缩包", value: url.lastPathComponent)
                }

                if working {
                    Section {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在解压…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if !outputs.isEmpty {
                    Section {
                        ForEach(outputs, id: \.absoluteString) { file in
                            ToolResultRow(
                                file: file,
                                onPreview: { preview = file },
                                onAction: { action in presentAction(action) }
                            )
                        }
                    } header: {
                        Text("解出的文件（\(outputs.count) 个）")
                    } footer: {
                        Text("点文件名预览；右侧菜单可以发送给其它设备、分享、打印或继续拆分。离开本页后临时文件会清理。")
                    }
                }
            }
            .navigationTitle("解压查看")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $preview) { file in
                QuickLookView(url: file).ignoresSafeArea()
            }
            .fileActionSheets($action)
            .onAppear { start() }
            .onDisappear {
                DocumentTools.removeTempDir(tempDir)
                tempDir = nil
            }
        }
    }

    private func start() {
        guard !didStart else { return }
        didStart = true
        working = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result = try DocumentTools.unzipToTemp(at: url)
                DispatchQueue.main.async {
                    working = false
                    tempDir = result.dir
                    outputs = result.files
                    message = "解出 \(result.files.count) 个文件。"
                }
            } catch {
                let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    working = false
                    message = text
                }
            }
        }
    }
}