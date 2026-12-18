import SwiftUI
import StoreKit

/// 付费页：一次买断解锁专业版。
///
/// 放在用户真正用到某个高级功能的那一刻弹（点双面打印、加第三段拆分），
/// 不做启动拦截——工具类 App 一进门就被收费墙挡住，卸载率最高。
struct PaywallView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var pro = ProStore.shared

    private struct Benefit: Identifiable {
        let id = UUID()
        let icon: String
        let title: String
        let detail: String
    }

    private let benefits: [Benefit] = [
        .init(icon: "printer.fill", title: "手动双面打印",
              detail: "一张纸打两页：先打背面，翻面再打正面。"),
        .init(icon: "scissors", title: "多段拆分与试卷拆分",
              detail: "按多组页码拆成多个文件，或按答案位置把试卷切成试卷 + 答案。"),
        .init(icon: "checkmark.seal", title: "永久有效",
              detail: "一次买断，不订阅、不自动续费，换设备可恢复。"),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    header
                    VStack(spacing: 14) {
                        ForEach(benefits) { item in
                            row(item)
                        }
                    }
                    .padding(.horizontal, 20)

                    buyArea

                    if let message = pro.message, !message.isEmpty {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }

                    footer
                }
                .padding(.vertical, 24)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("专业版")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await pro.loadProduct() }
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            Image(systemName: "seal.fill")
                .font(.system(size: 46))
                .foregroundStyle(.tint)
            Text("解锁专业版")
                .font(.title2.weight(.semibold))
            Text("把这些一次做对")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private func row(_ item: Benefit) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: item.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 26, height: 26)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.system(size: 15, weight: .semibold))
                Text(item.detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private var buyArea: some View {
        VStack(spacing: 12) {
            Button {
                Task {
                    if await pro.purchase() { dismiss() }
                }
            } label: {
                HStack(spacing: 8) {
                    if pro.busy { ProgressView().tint(.white) }
                    Text(buyTitle)
                        .font(.system(size: 16, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .disabled(pro.busy || pro.isPro)
            .padding(.horizontal, 20)

            Button {
                Task { await pro.restore() }
            } label: {
                Text("恢复购买")
                    .font(.system(size: 14))
            }
            .disabled(pro.busy)
        }
    }

    private var buyTitle: String {
        if pro.isPro { return "已解锁" }
        if let price = pro.product?.displayPrice { return "解锁专业版 · \(price)" }
        return "解锁专业版"
    }

    private var footer: some View {
        VStack(spacing: 6) {
            Text("一次买断，永久有效，不自动续费。")
            Link("隐私政策", destination: URL(string: "https://drizzlee.cn/privacy.html")!)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.top, 4)
    }
}