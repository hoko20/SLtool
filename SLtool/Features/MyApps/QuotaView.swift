import SwiftUI
import SideSign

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
                            HStack(spacing: 6) {
                                Text(appID.bundleIdentifier)
                                    .font(.system(size: 12, design: .monospaced))
                                    .lineLimit(1)
                                // 孤儿名额：团队里登记的 App ID，本机却没有对应应用占用。
                                // 免费账号只有 10 个名额，这种"占着不用"的最浪费，标出来提示删除。
                                if isOrphan(appID) {
                                    Text("本机已无此应用")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(SLTheme.warning)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(SLTheme.warning.opacity(0.13)))
                                        .lineLimit(1)
                                }
                            }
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
                        Text("更新于 \(shortDate(updated))。免费账号每 7 天最多创建 10 个 App ID。标注「本机已无此应用」的是空闲名额，左滑删除即可释放。")
                    } else {
                        Text("免费账号每 7 天最多创建 10 个 App ID。标注「本机已无此应用」的是空闲名额，左滑删除即可释放。")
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

    /// 该 App ID 是否已无本机应用占用（孤儿名额）。
    /// 判据：没有任何「未停用」的已安装应用满足
    ///   - 应用 bundle id == 该 App ID 的 bundle id（宿主），或
    ///   - 该 App ID 是某应用的子项（扩展，形如 `com.app.extension`）。
    /// 已停用的应用已经卸载、不占名额，因此不算占用者。
    private func isOrphan(_ appID: AppID) -> Bool {
        let occupied = model.installed.contains { app in
            guard !app.deactivated else { return false }
            let id = app.bundleIdentifier
            return appID.bundleIdentifier == id || appID.bundleIdentifier.hasPrefix(id + ".")
        }
        return !occupied
    }
}