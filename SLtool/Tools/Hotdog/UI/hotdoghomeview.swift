import SwiftUI
import UIKit

/// Hotdog 首页：单页展示「系统容器 / 工具 / 收藏夹 / 最近打开」。
///
/// 共享的沙盒检查卡片、访问日志已移到 Core/SandboxAccess/Shared：
/// 检查的是所有工具共用的能力，统一在设置页「沙盒容器访问」展示。
/// 本页只保留一个入口，不重复做扫描与状态维护。
///
/// 只依赖工具自己的 Logic 和 Core/FileKit 的共享能力，
/// 不引用宿主的 AppModel、ContainerManager 或宿主目录。
struct HotdogHomeView: View {
    /// 订阅主题：去掉 RootView 的 .id() 重建后，本页靠 theme 依赖就地重绘，
    /// 保证停留在沙盒页时改主题色/底色能立即生效，不必返回重进。
    @EnvironmentObject private var theme: AppTheme

    @State private var recents: [HotdogRecentItem] = []
    @State private var favorites: [HotdogFavorite] = []
    @State private var openingID: String?
    @State private var route: Route?
    @State private var errorText: String?
    @State private var showGoToPath = false
    @State private var goToPath = ""
    /// 重命名只作用于收藏记录的显示名，不会碰真实路径。
    @State private var renamingFavorite: HotdogFavorite?
    @State private var favoriteDraft = ""
    /// 工具内不再做检查，只提供直达设置页共享中心的人口。
    @State private var showAccessCenter = false

    private enum Route: Identifiable, Hashable {
        case browse(URL, String)
        case wifi(URL, String)
        case containers(SandboxSystemRoot, wifi: Bool)

        var id: String {
            switch self {
            case .browse(let url, _): return "browse-\(url.path)"
            case .wifi(let url, _): return "wifi-\(url.path)"
            case .containers(let root, let wifi): return "containers-\(root.path)-\(wifi)"
            }
        }
    }

    var body: some View {
        List {
            containersSection
            toolsSection
            favoritesSection
            recentsSection
            warningSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(theme.background)
        .tint(theme.accent)
        .navigationTitle("沙盒APP应用")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAccessCenter = true
                } label: {
                    Image(systemName: "shield.checkered")
                }
            }
        }
        .task {
            recents = HotdogRecentStore.items
            favorites = HotdogFavoriteStore.items
        }
        // 统一走导航推入：系统容器页、文件浏览、Wi-Fi 共享都是「进去」而不是弹窗，
        // 返回用系统返回键，避免 sheet 里再套 NavigationStack 导致工具栏/搜索栏显示异常。
        .navigationDestination(item: $route) { activeRoute in
            switch activeRoute {
            case .browse(let url, let title):
                SLFileBrowserView(root: url,
                                  title: title,
                                  allowsEditing: true,
                                  onOpen: { opened in
                                      HotdogRecentStore.add(path: opened.path,
                                                             title: opened.lastPathComponent)
                                      recents = HotdogRecentStore.items
                                  },
                                  enablesFavorite: true)
            case .wifi(let url, let title):
                SLWiFiShareView(root: url)
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
            case .containers(let root, let wifi):
                HotdogContainerListView(root: root, initialWiFi: wifi)
            }
        }
        // 共享中心以 sheet 承载，避免和设置页互相 push 造成导航栈循环。
        .sheet(isPresented: $showAccessCenter) {
            NavigationStack {
                SandboxAccessView()
            }
        }
        .alert("打不开这个位置", isPresented: Binding(get: { errorText != nil },
                                                      set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
        .alert("重命名收藏", isPresented: Binding(get: { renamingFavorite != nil },
                                                set: { if !$0 { renamingFavorite = nil } })) {
            TextField("显示名称", text: $favoriteDraft)
            Button("保存") {
                if let item = renamingFavorite {
                    HotdogFavoriteStore.rename(path: item.path, to: favoriteDraft)
                    favorites = HotdogFavoriteStore.items
                }
                renamingFavorite = nil
            }
            Button("取消", role: .cancel) { renamingFavorite = nil }
        } message: {
            Text("只修改这条收藏记录的显示名称，不会修改真实的文件夹或文件名。")
        }
    }

    // MARK: - 系统容器

    private var containersSection: some View {
        Section {
            ForEach(SandboxAccessService.systemRoots) { root in
                Button {
                    route = Route.containers(root, wifi: false)
                } label: {
                    SandboxSystemRootRow(root: root)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button {
                        route = Route.containers(root, wifi: false)
                    } label: {
                        Label("浏览", systemImage: "folder")
                    }
                    Button {
                        route = Route.containers(root, wifi: true)
                    } label: {
                        Label("Wi-Fi 共享", systemImage: "wifi")
                    }
                    Button {
                        toggleFavorite(path: root.path, title: root.title)
                    } label: {
                        Label(HotdogFavoriteStore.contains(root.path) ? "取消收藏" : "收藏目录",
                              systemImage: HotdogFavoriteStore.contains(root.path) ? "star.slash" : "star")
                    }
                    Button {
                        UIPasteboard.general.string = root.path
                    } label: {
                        Label("复制路径", systemImage: "doc.on.doc")
                    }
                }
            }
        } header: {
            Text("系统容器")
        } footer: {
            Text("iOS 26 无法直接授权系统容器父目录；点开后会列出子容器，进入哪一个就单独授权哪一个。")
                .font(.system(size: 11))
        }
    }

    // MARK: - 工具

    private var toolsSection: some View {
        Section {
            NavigationLink {
                HotdogCacheView()
            } label: {
                HotdogToolRow(title: "缓存清理",
                               subtitle: "扫描并清理其他 App 的 Library/Caches 与 tmp",
                               icon: "sparkles",
                               showsChevron: false)
            }

            Button {
                showGoToPath = true
            } label: {
                HotdogToolRow(title: "前往路径…",
                               subtitle: "输入 /var 或 /private/var 下的路径",
                               icon: "arrow.right.circle")
            }
            .buttonStyle(.plain)
            .alert("前往路径", isPresented: $showGoToPath) {
                TextField("/private/var/mobile/…", text: $goToPath)
                Button("打开") {
                    let value = goToPath
                    goToPath = ""
                    openPath(value, title: "")
                }
                Button("取消", role: .cancel) { goToPath = "" }
            } message: {
                Text("输入 App 沙盒或系统容器路径，支持 /var 与 /private/var。")
            }

            Menu {
                ForEach(SandboxAccessService.systemRoots) { root in
                    Button(root.title) {
                        route = Route.containers(root, wifi: true)
                    }
                }
            } label: {
                HotdogToolRow(title: "Wi-Fi 共享",
                               subtitle: "选择容器后在电脑浏览器上传 / 下载",
                               icon: "wifi")
            }

            Button {
                HotdogRecentStore.clear()
                recents = []
            } label: {
                HotdogToolRow(title: "清空最近打开",
                               subtitle: "只清除记录，不删除任何文件",
                               icon: "trash.slash",
                               showsChevron: false)
            }
            .buttonStyle(.plain)
            .disabled(recents.isEmpty)
        } header: {
            Text("工具")
        }
    }

    // MARK: - 收藏夹

    @ViewBuilder
    private var favoritesSection: some View {
        Section {
            if favorites.isEmpty {
                Text("在容器条目的长按菜单里点「收藏目录」即可加入。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(favorites) { item in
                    Button {
                        openPath(item.path, title: item.title)
                    } label: {
                        HotdogFavoriteRow(item: item)
                    }
                    .buttonStyle(.plain)
                    .disabled(openingID != nil)
                    .contextMenu {
                        Button {
                            openPath(item.path, title: item.title)
                        } label: {
                            Label("浏览", systemImage: "folder")
                        }
                        Button {
                            openPath(item.path, title: item.title, wifi: true)
                        } label: {
                            Label("Wi-Fi 共享", systemImage: "wifi")
                        }
                        Button {
                            startRename(item)
                        } label: {
                            Label("重命名显示", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            removeFavorite(item)
                        } label: {
                            Label("取消收藏", systemImage: "star.slash")
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button {
                            startRename(item)
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        .tint(SLTheme.accent)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            removeFavorite(item)
                        } label: {
                            Label("取消收藏", systemImage: "star.slash")
                        }
                    }
                }
            }
        } header: {
            Text("收藏夹")
        } footer: {
            if !favorites.isEmpty {
                Text("收藏只记录目录路径，不会复制其中的文件。左滑或长按可重命名显示，仅改记录名称。")
                    .font(.system(size: 11))
            }
        }
    }

    // MARK: - 最近打开

    @ViewBuilder
    private var recentsSection: some View {
        if !recents.isEmpty {
            Section {
                ForEach(recents.prefix(5)) { item in
                    Button {
                        openRecent(item)
                    } label: {
                        HotdogRecentRow(item: item)
                    }
                    .buttonStyle(.plain)
                    .disabled(openingID != nil)
                    .contextMenu {
                        Button {
                            openRecent(item)
                        } label: {
                            Label("浏览", systemImage: "folder")
                        }
                        Button {
                            toggleFavorite(path: item.path, title: item.title)
                        } label: {
                            Label(HotdogFavoriteStore.contains(item.path) ? "取消收藏" : "收藏目录",
                                  systemImage: HotdogFavoriteStore.contains(item.path) ? "star.slash" : "star")
                        }
                        Button(role: .destructive) {
                            HotdogRecentStore.remove(item)
                            recents = HotdogRecentStore.items
                        } label: {
                            Label("删除记录", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            HotdogRecentStore.remove(item)
                            recents = HotdogRecentStore.items
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("最近打开")
            } footer: {
                Text("再次打开时会重新申请沙盒权限；路径失效的记录可以直接左滑删除。")
                    .font(.system(size: 11))
            }
        }
    }

    private var warningSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label("请谨慎修改", systemImage: "exclamationmark.shield.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SLTheme.danger)
                Text("这里直接读写其他 App 的真实沙盒。修改或删除其中的文件可能导致对应 App 异常，操作前请确认。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - 数据

    private func toggleFavorite(path: String, title: String) {
        HotdogFavoriteStore.toggle(path: path, title: title)
        favorites = HotdogFavoriteStore.items
    }

    private func removeFavorite(_ item: HotdogFavorite) {
        HotdogFavoriteStore.remove(item)
        favorites = HotdogFavoriteStore.items
    }

    private func startRename(_ item: HotdogFavorite) {
        favoriteDraft = item.title
        renamingFavorite = item
    }

    // MARK: - 打开

    private func openRecent(_ item: HotdogRecentItem) {
        openPath(item.path, title: item.title)
    }

    private func openPath(_ raw: String, title: String, wifi: Bool = false) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard openingID == nil else { return }
        openingID = "path"

        Task.detached(priority: .userInitiated) {
            let path = SandboxAccessService.normalizePath(trimmed)
            guard SandboxAccessService.grant(path) else {
                await finishOpen(error: SandboxAccessService.lastError() ?? "无法访问这个路径")
                return
            }

            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            guard exists else {
                await finishOpen(error: "路径不存在：\(path)")
                return
            }
            let target: String
            if isDirectory.boolValue {
                target = path
            } else {
                // 文件本身：先给所在目录授权，浏览器才能列出内容。
                let parent = (path as NSString).deletingLastPathComponent
                guard SandboxAccessService.grant(parent) else {
                    await finishOpen(error: SandboxAccessService.lastError() ?? "无法访问文件所在目录")
                    return
                }
                target = parent
            }
            let name = (target as NSString).lastPathComponent
            let resolvedTitle = title.isEmpty ? (name.isEmpty ? "自定义路径" : name) : title
            await present(path: target, title: resolvedTitle, wifi: wifi)
        }
    }

    @MainActor
    private func present(path: String, title: String, wifi: Bool) {
        openingID = nil
        let url = URL(fileURLWithPath: path, isDirectory: true)
        if !wifi {
            HotdogRecentStore.add(path: path, title: title)
            recents = HotdogRecentStore.items
        }
        route = wifi ? .wifi(url, title) : .browse(url, title)
    }

    @MainActor
    private func finishOpen(error: String) {
        openingID = nil
        SandboxAccessLog.add("打开失败：\(error)")
        errorText = error
    }
}
