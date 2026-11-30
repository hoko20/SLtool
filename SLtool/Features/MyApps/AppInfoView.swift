import SwiftUI

/// 应用详情（对应 SideStore 的 Info）：展示签名、描述文件、有效期等记录信息。
struct AppInfoView: View {
    @EnvironmentObject private var model: AppModel
    let app: InstalledApp

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    SLAppIcon(data: app.icon, size: 54)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.name)
                            .font(.system(size: 16, weight: .semibold))
                        Text(app.bundleIdentifier)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section("应用信息") {
                ForEach(model.appInfo(app), id: \.title) { row in
                    HStack(alignment: .top) {
                        Text(row.title)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 96, alignment: .leading)
                        Text(row.value)
                            .font(.system(size: 12, design: row.title.contains("ID") || row.title.contains("UUID") ? .monospaced : .default))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            Section {
                Text("「到期时间」是本机记录的描述文件有效期；免费 Apple ID 的签名通常 7 天到期，需要定期刷新。重签会申请新的证书与描述文件。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("应用信息")
        .navigationBarTitleDisplayMode(.inline)
    }
}
