import SwiftUI

/// WQFiles 工具首页：概览 + 四个入口 + 最近/收藏。
/// 所有路径都限制在 WQFilesTool.root 内，不碰宿主的 Apps、Tweaks 和凭据。
struct WQFilesHomeView: View {
    @State private var totalSize: Int64 = 0
    @State private var fileCount = 0
    @State private var folderCount = 0
    @State private var recents: [String] = []
    @State private var favorites: [String] = []
    @State private var preview: PreviewTarget?

    struct PreviewTarget: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                statsCard
                actions
                recentSection
                favoriteSection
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
            recents = WQFilesTool.recents
            favorites = WQFilesTool.favorites
        }
        .sheet(item: $preview) { item in
            SLFilePreviewView(url: item.url)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.30, green: 0.52, blue: 0.98),
                                                  Color(red: 0.45, green: 0.36, blue: 0.95)],
                                         startPoint: .topLeading,
                                         endPoint: .bottomTrailing))
                Text("WQ")
                    .font(.system(size: 22, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: 62, height: 62)

            VStack(alignment: .leading, spacing: 3) {
                Text("WQFiles")
                    .font(.system(size: 20, weight: .bold))
                Text("文件管理 · 预览编辑 · Wi-Fi 共享")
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

    private var statsCard: some View {
        SLCard {
            HStack(spacing: 0) {
                statItem(value: ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file),
                         title: "已用空间",
                         icon: "internaldrive")
                Divider().frame(height: 34)
                statItem(value: "\(fileCount)", title: "文件", icon: "doc")
                Divider().frame(height: 34)
                statItem(value: "\(folderCount)", title: "文件夹", icon: "folder")
            }
        }
    }

    private func statItem(value: String, title: String, icon: String) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10)).foregroundStyle(SLTheme.accent)
                Text(value).font(.system(size: 15, weight: .semibold))
            }
            Text(title).font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var actions: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10)], spacing: 10) {
            NavigationLink {
                SLFileBrowserView(root: WQFilesTool.root,
                                  title: "文件",
                                  allowsEditing: true,
                                  trash: WQFilesTool.trash)
            } label: {
                actionTile(title: "文件管理", subtitle: "浏览、导入、重命名",
                           icon: "folder.fill", tint: Color(red: 0.30, green: 0.52, blue: 0.98))
            }
            .buttonStyle(.plain)

            NavigationLink {
                SLWiFiShareView(root: WQFilesTool.root)
            } label: {
                actionTile(title: "Wi-Fi 共享", subtitle: "电脑浏览器传文件",
                           icon: "wifi", tint: Color(red: 0.20, green: 0.68, blue: 0.60))
            }
            .buttonStyle(.plain)

            NavigationLink {
                WQFilesCacheView()
            } label: {
                actionTile(title: "缓存清理", subtitle: "缓存、临时文件、日志",
                           icon: "trash.slash.fill", tint: Color(red: 0.95, green: 0.52, blue: 0.24))
            }
            .buttonStyle(.plain)

            NavigationLink {
                WQFilesAppBackupView()
            } label: {
                actionTile(title: "App 备份", subtitle: "容器数据备份与恢复",
                           icon: "archivebox.fill", tint: Color(red: 0.36, green: 0.62, blue: 0.36))
            }
            .buttonStyle(.plain)

            NavigationLink {
                WQFilesCrossAppView()
            } label: {
                actionTile(title: "跨 App 容器", subtitle: "浏览其他 App 的数据",
                           icon: "square.on.square", tint: Color(red: 0.52, green: 0.40, blue: 0.90))
            }
            .buttonStyle(.plain)

            NavigationLink {
                SLFileBrowserView(root: WQFilesTool.root,
                                  title: "回收站",
                                  allowsEditing: true,
                                  trash: nil,
                                  initialURL: WQFilesTool.trash)
            } label: {
                actionTile(title: "回收站", subtitle: "7 天内可恢复",
                           icon: "arrow.uturn.backward.circle.fill", tint: Color(red: 0.55, green: 0.48, blue: 0.92))
            }
            .buttonStyle(.plain)
        }
    }

    private func actionTile(title: String, subtitle: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 36, height: 36)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary)
            Text(subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(13)
        .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder
    private var recentSection: some View {
        if !recents.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SLSectionTitle(text: "最近打开").padding(.horizontal, 2)
                SLCard(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(Array(recents.prefix(5).enumerated()), id: \.offset) { index, path in
                            shortcutItem(path)
                            if index < min(recents.count, 5) - 1 {
                                Divider().padding(.leading, 46)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var favoriteSection: some View {
        if !favorites.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SLSectionTitle(text: "收藏").padding(.horizontal, 2)
                SLCard(padding: 0) {
                    VStack(spacing: 0) {
                        ForEach(Array(favorites.enumerated()), id: \.offset) { index, path in
                            shortcutItem(path)
                            if index < favorites.count - 1 {
                                Divider().padding(.leading, 46)
                            }
                        }
                    }
                }
            }
        }
    }

    private func shortcutRow(url: URL, title: String, isDirectory: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: isDirectory ? "folder.fill" : "doc.text")
                .font(.system(size: 15))
                .foregroundStyle(SLTheme.accent)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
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
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("数据独立存放", systemImage: "lock.shield")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
            Text("WQFiles 的所有文件都在上面的工作目录里，不会写入 SLtool 的 Apps、Tweaks、签名与凭据。卸载 SLtool 时会一起删除，重要文件请先分享出去。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private var displayRoot: String {
        let home = NSHomeDirectory()
        let path = WQFilesTool.root.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func refresh() async {
        let stats = await Task.detached(priority: .utility) {
            WQFilesTool.statistics()
        }.value
        totalSize = stats.size
        fileCount = stats.files
        folderCount = stats.folders
        recents = WQFilesTool.recents
        favorites = WQFilesTool.favorites
    }

    @ViewBuilder
    private func shortcutItem(_ path: String) -> some View {
        let url = WQFilesTool.absoluteURL(for: path)
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if isDirectory {
            NavigationLink {
                SLFileBrowserView(root: WQFilesTool.root,
                                  title: url.lastPathComponent.isEmpty ? "文件" : url.lastPathComponent,
                                  allowsEditing: true,
                                  trash: WQFilesTool.trash,
                                  initialURL: url)
            } label: {
                shortcutRow(url: url, title: url.lastPathComponent.isEmpty ? path : url.lastPathComponent,
                            isDirectory: true)
            }
            .buttonStyle(.plain)
        } else {
            Button {
                WQFilesTool.addRecent(url)
                preview = PreviewTarget(url: url)
            } label: {
                shortcutRow(url: url, title: url.lastPathComponent.isEmpty ? path : url.lastPathComponent,
                            isDirectory: false)
            }
            .buttonStyle(.plain)
        }
    }
}
