import SwiftUI

/// 证书与 App ID 配额详情
struct QuotaView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("签名证书到期", model.certificateExpiryText,
                        color: model.certificateExpiry == nil ? SLTheme.warning : SLTheme.success)
                    if let record = CertificateService.shared.stored() {
                        row("证书序列号", String(record.serial.prefix(12)) + "…", color: .secondary)
                        row("所属团队", model.account?.team.name ?? "—", color: .secondary)
                    }
                } header: {
                    Text("证书")
                } footer: {
                    Text("证书本身有效期一年，但描述文件只有 7 天，到期需要刷新应用。")
                }

                Section {
                    if model.appIDs.isEmpty {
                        Text(model.loadingQuota ? "正在读取…" : "还没有 App ID")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.appIDs) { appID in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(appID.bundleIdentifier)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text(appID.name)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let date = appID.expirationDate {
                                    Text("· \(shortDate(date))")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                Task { await model.deleteAppID(appID) }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("App ID  \(model.appIDs.count)/\(model.appIDLimit)")
                        Spacer()
                        if model.loadingQuota {
                            ProgressView().scaleEffect(0.7)
                        }
                    }
                } footer: {
                    if let error = model.quotaError {
                        Text("这次没能刷新（沿用上次结果）：\(error)")
                            .foregroundStyle(SLTheme.warning)
                    } else if let updated = model.quotaUpdatedAt {
                        Text("更新于 \(shortDate(updated))。免费账号每 7 天最多创建 10 个 App ID，每个应用扩展单独占一个。左滑可删除不再使用的。")
                    } else {
                        Text("免费账号每 7 天最多创建 10 个 App ID，每个应用扩展单独占一个。左滑可删除不再使用的。")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(SLTheme.background)
            .navigationTitle("证书与名额")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await model.refreshQuota(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(model.loadingQuota)
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { dismiss() }
                }
            }
            .task { await model.refreshQuota() }
        }
    }

    private func row(_ title: String, _ value: String, color: Color) -> some View {
        HStack {
            Text(title).font(.system(size: 13))
            Spacer()
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(color)
        }
    }

    private func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd"
        return formatter.string(from: date)
    }
}