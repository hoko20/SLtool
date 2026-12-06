import SwiftUI

/// 工具页：每个工具是独立的一格入口，代码也放在各自目录里。
/// 现在只有 WQFiles，后续新增工具只要往 tools 列表里加一项，不用改页面结构。
struct ToolsView: View {
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header

                    SLSectionTitle(text: "文件与系统")
                        .padding(.horizontal, 2)

                    NavigationLink {
                        WQFilesHomeView()
                    } label: {
                        toolCard(icon: "folder.badge.gearshape",
                                 tint: Color(red: 0.30, green: 0.52, blue: 0.98),
                                 title: "WQFiles",
                                 subtitle: "文件管理、预览编辑、Wi-Fi 共享与缓存清理",
                                 badge: "已启用")
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("工具说明")
                            .font(.system(size: 13, weight: .semibold))
                        Text("每个工具使用独立的数据目录，不会写入宿主 SLtool 的 Apps、Tweaks 和签名数据。后续新增的工具会按同样方式归类到这里。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 4)
                }
                .padding(18)
            }
            .background(SLTheme.background)
            .navigationTitle("工具")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("工具箱")
                .font(.system(size: 26, weight: .bold))
            Text("常用文件工具集中在这里，按需打开")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
        }
        .padding(.bottom, 2)
    }

    private func toolCard(icon: String,
                          tint: Color,
                          title: String,
                          subtitle: String,
                          badge: String) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [tint.opacity(0.95), tint.opacity(0.55)],
                                         startPoint: .topLeading,
                                         endPoint: .bottomTrailing))
                Image(systemName: icon)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 58, height: 58)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                    SLBadge(text: badge, color: SLTheme.success)
                }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }

            Spacer(minLength: 6)

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}
