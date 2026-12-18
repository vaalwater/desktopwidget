import SwiftUI

/// 本次简单打印会话里提交过的批次。
struct PrintQueueEntry: Identifiable {
    enum State {
        case pending, sending, sent, failed, cancelled
    }
    let id: UUID
    let title: String
    let pages: [Int]
    var state: State = .pending

    var stateText: String {
        switch state {
        case .pending: return "等待发送"
        case .sending: return "正在发送…"
        case .sent: return "已发送到打印机"
        case .failed: return "发送失败"
        case .cancelled: return "已取消"
        }
    }

    var stateColor: Color {
        switch state {
        case .pending, .sending: return .secondary
        case .sent: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }
}

/// 打印队列页：查看已提交 / 等待的批次，并取消尚未发送的批次。
struct PrintQueueSheet: View {
    let entries: [PrintQueueEntry]
    var onCancelRemaining: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var hasPending: Bool {
        entries.contains { $0.state == .pending }
    }

    var body: some View {
        NavigationStack {
            List {
                if entries.isEmpty {
                    Text("还没有提交过打印任务。")
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(entries) { entry in
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.title)
                                        .font(.subheadline.weight(.semibold))
                                    Text(entry.pages.map(String.init).joined(separator: "、"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(entry.stateText)
                                    .font(.caption)
                                    .foregroundStyle(entry.stateColor)
                            }
                            .padding(.vertical, 2)
                        }
                    } footer: {
                        Text("已发送的任务由系统打印服务接手；这里只能取消还没发送的批次。要中止正在打印的任务，可在系统打印进度弹窗里点「取消」。")
                    }

                    if hasPending {
                        Section {
                            Button(role: .destructive) {
                                onCancelRemaining()
                                dismiss()
                            } label: {
                                HStack {
                                    Spacer()
                                    Text("取消剩余批次")
                                    Spacer()
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("打印队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
