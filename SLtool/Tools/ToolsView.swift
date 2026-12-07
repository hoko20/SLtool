import SwiftUI

/// 工具页：只负责「有哪些工具」以及工具入口。
/// 每个工具的实现放在 `SLtool/Tools/<工具名>/`，共用能力放在 `SLtool/Core/FileKit/`，
/// 这样宿主需要文件管理、查看编辑或 Wi-Fi 共享时可以直接调用，不用复制代码。
struct ToolsView: View {
    @State private var showWQFiles = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    installedTools
                    sharedCapabilities
                    footer
                }
                .padding(18)
            }
            .background(SLTheme.background)
            .navigationTitle("工具")
        }
        .sheet(isPresented: $showWQFiles) {
            WQFilesRootView()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("工具箱")
                .font(.system(size: 27, weight: .bold))
            Text("文件与传输相关的小工具，按需打开")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
        }
    }

    private var installedTools: some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "已安装工具")
                .padding(.horizontal, 2)

            Button {
                showWQFiles = true
            } label: {
                WQFilesToolCard()
            }
            .buttonStyle(.plain)
        }
    }

    private var sharedCapabilities: some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "共享能力")
                .padding(.horizontal, 2)

            SLCard(padding: 0) {
                VStack(spacing: 0) {
                    capabilityRow(icon: "folder.fill",
                                  tint: Color(red: 0.30, green: 0.52, blue: 0.98),
                                  title: "文件管理器",
                                  detail: "浏览、导入、重命名、压缩、回收站")
                    Divider().padding(.leading, 52)
                    capabilityRow(icon: "doc.text.magnifyingglass",
                                  tint: Color(red: 0.20, green: 0.68, blue: 0.60),
                                  title: "查看器 / 编辑器",
                                  detail: "文本编辑、图片、视频、plist、SQLite")
                    Divider().padding(.leading, 52)
                    capabilityRow(icon: "wifi",
                                  tint: Color(red: 0.95, green: 0.52, blue: 0.24),
                                  title: "Wi-Fi 共享",
                                  detail: "电脑浏览器直接上传、下载")
                }
            }

            Text("这些能力位于 Core/FileKit，宿主和任意工具都能直接复用同一套实现。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
    }

    private func capabilityRow(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("数据隔离", systemImage: "lock.shield")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
            Text("工具直接读取系统沙盒，不会把其他 App 的数据复制进宿主；修改或删除会作用于目标 App，请谨慎操作。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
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
                    Text("读取任意 App 沙盒 · 文件管理 · 替换与收藏")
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
                chip("替换", "arrow.triangle.2.circlepath")
                chip("收藏", "star")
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
