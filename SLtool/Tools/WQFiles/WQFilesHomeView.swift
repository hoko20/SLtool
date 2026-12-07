import SwiftUI

/// WQFiles 工具首页。
///
/// 页面只做三件事：展示工具数据概览、提供入口、显示最近打开。
/// 文件浏览 / 查看编辑 / Wi-Fi 共享都直接调用 `Core/FileKit` 里的共享实现，
/// 这里不再复制任何文件操作逻辑。
struct WQFilesHomeView: View {
    @State private var stats = Stats()
    @State private var recents: [URL] = []
    @State private var preview: PreviewTarget?

    private struct Stats {
        var size: Int64 = 0
        var files = 0
        var folders = 0
    }

    struct PreviewTarget: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                overviewCard
                quickActions
                recentSection
                noteCard
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("WQFiles")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            WQFilesTool.prepare()
            await refresh()
        }
        .onAppear {
            recents = WQFilesTool.recentURLs
        }
        .sheet(item: $preview) { item in
            SLFilePreviewView(url: item.url)
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.30, green: 0.52, blue: 0.98),
                                                  Color(red: 0.46, green: 0.36, blue: 0.95)],
                                         startPoint: .topLeading,
                                         endPoint: .bottomTrailing))
                Text("WQ")
                    .font(.system(size: 21, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: 58, height: 58)

            VStack(alignment: .leading, spacing: 3) {
                Text("WQFiles")
                    .font(.system(size: 19, weight: .bold))
                Text("独立文件空间，不占用宿主数据")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Text(displayRoot)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - 概览 + 主入口

    private var overviewCard: some View {
        SLCard {
            VStack(spacing: 14) {
                HStack(spacing: 0) {
                    statItem(value: ByteCountFormatter.string(fromByteCount: stats.size, countStyle: .file),
                             title: "已用", icon: "internaldrive")
                    Divider().frame(height: 32)
                    statItem(value: "\(stats.files)", title: "文件", icon: "doc")
                    Divider().frame(height: 32)
                    statItem(value: "\(stats.folders)", title: "文件夹", icon: "folder")
                }

                NavigationLink {
                    browser()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("打开文件管理")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text("浏览、导入、重命名、压缩与查看")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                    }
                    .padding(12)
                    .background(SLTheme.accent.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func statItem(value: String, title: String, icon: String) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                    .foregroundStyle(SLTheme.accent)
                Text(value)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 快捷入口

    private var quickActions: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                  spacing: 10) {
            NavigationLink {
                SLWiFiShareView(root: WQFilesTool.root)
            } label: {
                quickTile(title: "Wi-Fi 共享", icon: "wifi",
                          tint: Color(red: 0.20, green: 0.68, blue: 0.60))
            }
            .buttonStyle(.plain)

            NavigationLink {
                WQFilesCacheView()
            } label: {
                quickTile(title: "缓存清理", icon: "trash.slash.fill",
                          tint: Color(red: 0.95, green: 0.52, blue: 0.24))
            }
            .buttonStyle(.plain)

            NavigationLink {
                trashBrowser()
            } label: {
                quickTile(title: "回收站", icon: "arrow.uturn.backward",
                          tint: Color(red: 0.55, green: 0.48, blue: 0.92))
            }
            .buttonStyle(.plain)
        }
    }

    private func quickTile(title: String, icon: String, tint: Color) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .background(tint.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 最近打开

    @ViewBuilder
    private var recentSection: some View {
        if !recents.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SLSectionTitle(text: "最近打开")
                    .padding(.horizontal, 2)

                SLCard(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(Array(recents.prefix(6).enumerated()), id: \.offset) { index, url in
                            recentRow(url)
                            if index < min(recents.count, 6) - 1 {
                                Divider().padding(.leading, 46)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func recentRow(_ url: URL) -> some View {
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false

        if isDirectory {
            NavigationLink {
                browser(initialURL: url, title: url.lastPathComponent)
            } label: {
                recentLabel(url, isDirectory: true)
            }
            .buttonStyle(.plain)
        } else {
            Button {
                preview = PreviewTarget(url: url)
            } label: {
                recentLabel(url, isDirectory: false)
            }
            .buttonStyle(.plain)
        }
    }

    private func recentLabel(_ url: URL, isDirectory: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: isDirectory ? "folder.fill" : "doc.text")
                .font(.system(size: 15))
                .foregroundStyle(isDirectory ? SLTheme.accent : Color.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent.isEmpty ? "根目录" : url.lastPathComponent)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(WQFilesTool.relativePath(url))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }

    // MARK: - 说明

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("数据独立存放", systemImage: "lock.shield")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
            Text("所有文件都在 \(displayRoot)，不会写入 SLtool 的 Apps、Tweaks、签名与凭据。卸载 SLtool 时会一起删除，重要文件请先分享出去。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    // MARK: - 构造共享浏览器

    private func browser(initialURL: URL? = nil,
                         title: String = "文件") -> some View {
        SLFileBrowserView(root: WQFilesTool.root,
                          title: title,
                          allowsEditing: true,
                          trash: WQFilesTool.trash,
                          initialURL: initialURL,
                          onOpen: { WQFilesTool.addRecent($0) })
    }

    private func trashBrowser() -> some View {
        SLFileBrowserView(root: WQFilesTool.root,
                          title: "回收站",
                          allowsEditing: true,
                          trash: nil,
                          initialURL: WQFilesTool.trash)
    }

    private var displayRoot: String {
        let home = NSHomeDirectory()
        let path = WQFilesTool.root.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func refresh() async {
        let scanned = await Task.detached(priority: .utility) {
            WQFilesTool.statistics()
        }.value
        stats = Stats(size: scanned.size, files: scanned.files, folders: scanned.folders)
        recents = WQFilesTool.recentURLs
    }
}
