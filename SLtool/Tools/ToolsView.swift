import SwiftUI

/// 工具页：只负责「有哪些工具」以及工具入口。
/// 每个工具的实现放在 `SLtool/Tools/<工具名>/`，共用能力放在 `SLtool/Core/FileKit/`，
/// 这样宿主需要文件管理、查看编辑或 Wi-Fi 共享时可以直接调用，不用复制代码。
struct ToolsView: View {
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    installedTools
                }
                .padding(18)
            }
            .background(SLTheme.background)
            .navigationTitle("工具")
        }
    }

    private var installedTools: some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "功能列表")
                .padding(.horizontal, 2)

            NavigationLink {
                WQFilesHomeView()
            } label: {
                WQFilesToolCard()
            }
            .buttonStyle(.plain)

            NavigationLink {
                ReplaceFileView()
            } label: {
                ReplaceFileToolCard()
            }
            .buttonStyle(.plain)
        }
    }

}

/// WQFiles 工具入口卡片。
private struct WQFilesToolCard: View {
    private let tint = Color(red: 0.30, green: 0.52, blue: 0.98)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(LinearGradient(colors: [tint, Color(red: 0.48, green: 0.36, blue: 0.95)],
                                             startPoint: .topLeading,
                                             endPoint: .bottomTrailing))
                    Text("WQ")
                        .font(.system(size: 20, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                }
                .frame(width: 56, height: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text("WQFiles")
                            .font(.system(size: 17, weight: .semibold))
                        SLBadge(text: "已启用", color: SLTheme.success)
                    }
                    Text("读取 App 沙盒 · 缓存清理 · 查看编辑 · Wi-Fi 共享")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                chip("沙盒", "shield.lefthalf.filled")
                chip("编辑", "pencil")
                chip("传输", "wifi")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func chip(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            Text(title).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.10), in: Capsule())
    }
}

/// 替换文件工具入口卡片（与 WQtool 的功能一致）。
private struct ReplaceFileToolCard: View {
    private let tint = Color(red: 0.72, green: 0.35, blue: 0.30)

    var body: some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(tint.opacity(0.14))
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .frame(width: 56, height: 56)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text("替换文件")
                        .font(.system(size: 17, weight: .semibold))
                    SLBadge(text: "已启用", color: SLTheme.success)
                }
                Text(".aud / .amr 覆盖 .aud_tmp · 自动备份 · 保持文件名")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}
