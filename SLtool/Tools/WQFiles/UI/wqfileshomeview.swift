import SwiftUI
import UIKit

/// WQFiles 首页：单页展示「访问状态 / 应用 / 系统容器 / 工具 / 收藏夹 / 最近打开」。
///
/// 只依赖工具自己的 Logic 和 Core/FileKit 的共享能力，
/// 不引用宿主的 AppModel、ContainerManager 或宿主目录。
struct WQFilesHomeView: View {
    @State private var health = WQFilesHealth.checking
    @State private var checking = true
    @State private var apps: [WQFilesSandboxApp] = []
    @State private var loadingApps = true
    @State private var showSystemApps = false
    @State private var showAllApps = false
    @State private var query = ""
    @State private var recents: [WQFilesRecentItem] = []
    @State private var favorites: [WQFilesFavorite] = []
    @State private var openingID: String?
    @State private var route: Route?
    @State private var errorText: String?
    @State private var showGoToPath = false
    @State private var goToPath = ""
    @State private var showLog = false
    @State private var scanProgress: Double?
    @State private var scanFound = 0

    private enum Route: Identifiable {
        case browse(URL, String)
        case wifi(URL, String)
        case containers(WQFilesSystemRoot)

        var id: String {
            switch self {
            case .browse(let url, _): return "browse-\(url.path)"
            case .wifi(let url, _): return "wifi-\(url.path)"
            case .containers(let root): return "containers-\(root.path)"
            }
        }
    }

    var body: some View {
        List {
            heroSection
            appsSection
            containersSection
            toolsSection
            favoritesSection
            recentsSection
            warningSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("WQFiles")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "搜索应用")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refresh(forceScan: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(checking)
            }
        }
        .task {
            recents = WQFilesRecentStore.items
            favorites = WQFilesFavoriteStore.items
            await refresh()
        }
        .sheet(item: $route) { activeRoute in
            NavigationStack {
                switch activeRoute {
                case .browse(let url, let title):
                    SLFileBrowserView(root: url,
                                      title: title,
                                      allowsEditing: true,
                                      onOpen: { opened in
                                          WQFilesRecentStore.add(path: opened.path,
                                                                 title: opened.lastPathComponent)
                                          recents = WQFilesRecentStore.items
                                      },
                                      onClose: { route = nil })
                case .wifi(let url, let title):
                    SLWiFiShareView(root: url)
                        .navigationTitle(title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") { route = nil }
                            }
                        }
                case .containers(let root):
                    WQFilesContainerListView(root: root, onClose: { route = nil })
                }
            }
        }
        .sheet(isPresented: $showLog) {
            WQFilesLogView()
        }
        .alert("打不开这个位置", isPresented: Binding(get: { errorText != nil },
                                                      set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    // MARK: - 顶部状态

    private var heroSection: some View {
        Section {
            WQFilesHeroCard(health: health,
                            checking: checking,
                            scanProgress: scanProgress,
                            onCheck: { Task { await refresh() } },
                            onReset: { resetCache() },
                            onLog: { showLog = true })
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                .listRowBackground(Color.clear)
        }
    }

    // MARK: - 应用

    private var appsSection: some View {
        Section {
            if loadingApps {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(scanProgress.map { "正在扫描容器 \(Int($0 * 100))%…" } ?? "正在扫描应用…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    if scanFound > 0 {
                        Text("已找到 \(scanFound) 个")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
            } else if visibleApps.isEmpty {
                Text(query.isEmpty ? "没有找到可浏览的应用。" : "没有匹配的应用。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(visibleApps.prefix(appLimit)) { app in
                    Button {
                        open(app)
                    } label: {
                        WQFilesAppRow(app: app, opening: openingID == app.id)
                    }
                    .buttonStyle(.plain)
                    .disabled(openingID != nil)
                    .contextMenu {
                        Button {
                            open(app)
                        } label: {
                            Label("浏览数据", systemImage: "folder")
                        }
                        Button {
                            open(app, wifi: true)
                        } label: {
                            Label("Wi-Fi 共享", systemImage: "wifi")
                        }
                        if let path = WQFilesSandboxService.dataPath(for: app) {
                            Button {
                                toggleFavorite(path: path, title: app.name)
                            } label: {
                                Label(WQFilesFavoriteStore.contains(path) ? "取消收藏" : "收藏目录",
                                      systemImage: WQFilesFavoriteStore.contains(path) ? "star.slash" : "star")
                            }
                            Button {
                                UIPasteboard.general.string = path
                            } label: {
                                Label("复制路径", systemImage: "doc.on.doc")
                            }
                        }
                    }
                }

                if query.isEmpty && allApps.count > appLimit {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showAllApps.toggle()
                        }
                    } label: {
                        Text(showAllApps ? "收起应用列表" : "显示全部 \(allApps.count) 个应用")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(SLTheme.accent)
                    }
                }
            }

            Toggle("显示系统应用", isOn: $showSystemApps)
                .font(.system(size: 13))

            Button {
                Task { await refresh(forceScan: true) }
            } label: {
                Label("重新扫描应用列表", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
            }
            .buttonStyle(.plain)
            .disabled(checking)
        } header: {
            Text("应用")
        } footer: {
            Text("首次进入需要扫描文件 ID，可能较慢；之后走增量扫描，很快。点开后会申请该 App 数据容器的访问权限。")
                .font(.system(size: 11))
        }
    }

    private var appLimit: Int {
        (showAllApps || !query.isEmpty) ? Int.max : 8
    }

    private var allApps: [WQFilesSandboxApp] {
        apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var visibleApps: [WQFilesSandboxApp] {
        var list = showSystemApps ? allApps : allApps.filter { !$0.isSystem }
        if !query.isEmpty {
            list = list.filter {
                $0.name.localizedCaseInsensitiveContains(query) ||
                $0.bundleID.localizedCaseInsensitiveContains(query)
            }
        }
        return list
    }

    // MARK: - 系统容器

    private var containersSection: some View {
        Section {
            ForEach(WQFilesSandboxService.systemRoots) { root in
                Button {
                    open(root)
                } label: {
                    WQFilesSystemRootRow(root: root, opening: openingID == root.id)
                }
                .buttonStyle(.plain)
                .disabled(openingID != nil)
                .contextMenu {
                    Button {
                        open(root)
                    } label: {
                        Label("浏览", systemImage: "folder")
                    }
                    Button {
                        open(root, wifi: true)
                    } label: {
                        Label("Wi-Fi 共享", systemImage: "wifi")
                    }
                    Button {
                        toggleFavorite(path: root.path, title: root.title)
                    } label: {
                        Label(WQFilesFavoriteStore.contains(root.path) ? "取消收藏" : "收藏目录",
                              systemImage: WQFilesFavoriteStore.contains(root.path) ? "star.slash" : "star")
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
                WQFilesCacheView()
            } label: {
                WQFilesToolRow(title: "缓存清理",
                               subtitle: "扫描并清理其他 App 的 Library/Caches 与 tmp",
                               icon: "sparkles",
                               showsChevron: false)
            }

            Button {
                showGoToPath = true
            } label: {
                WQFilesToolRow(title: "前往路径…",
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
                ForEach(WQFilesSandboxService.systemRoots) { root in
                    Button(root.title) {
                        open(root, wifi: true)
                    }
                }
            } label: {
                WQFilesToolRow(title: "Wi-Fi 共享",
                               subtitle: "选择容器后在电脑浏览器上传 / 下载",
                               icon: "wifi")
            }

            Button {
                WQFilesRecentStore.clear()
                recents = []
            } label: {
                WQFilesToolRow(title: "清空最近打开",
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
                Text("在应用或容器的长按菜单里点「收藏目录」即可加入。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(favorites) { item in
                    Button {
                        openPath(item.path, title: item.title)
                    } label: {
                        WQFilesFavoriteRow(item: item)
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
                        Button(role: .destructive) {
                            removeFavorite(item)
                        } label: {
                            Label("取消收藏", systemImage: "star.slash")
                        }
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
                Text("收藏只记录目录路径，不会复制其中的文件。")
                    .font(.system(size: 11))
            }
        }
    }

    // MARK: - 最近打开

    @ViewBuilder
    private var recentsSection: some View {
        if !recents.isEmpty {
            Section {
                ForEach(recents.prefix(6)) { item in
                    Button {
                        openRecent(item)
                    } label: {
                        WQFilesRecentRow(item: item)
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
                            Label(WQFilesFavoriteStore.contains(item.path) ? "取消收藏" : "收藏目录",
                                  systemImage: WQFilesFavoriteStore.contains(item.path) ? "star.slash" : "star")
                        }
                        Button(role: .destructive) {
                            WQFilesRecentStore.remove(item)
                            recents = WQFilesRecentStore.items
                        } label: {
                            Label("删除记录", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            WQFilesRecentStore.remove(item)
                            recents = WQFilesRecentStore.items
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

    private func refresh(forceScan: Bool = false) async {
        checking = true
        loadingApps = true
        health = .checking
        scanProgress = nil
        scanFound = 0

        let result = await Task.detached(priority: .userInitiated) {
            let list = WQFilesSandboxService.scanInstalledApps(refresh: forceScan) { fraction, found in
                Task { @MainActor in
                    scanProgress = fraction
                    scanFound = found
                }
            }
            let health = WQFilesSandboxService.healthCheck(using: list)
            return (list, health)
        }.value

        apps = result.0
        health = result.1
        loadingApps = false
        checking = false
        scanProgress = nil
        scanFound = 0
    }

    private func resetCache() {
        Task {
            let error = await Task.detached(priority: .userInitiated) {
                WQFilesSandboxService.resetAccessCache()
            }.value
            if let error {
                errorText = error
            } else {
                await refresh()
            }
        }
    }

    private func toggleFavorite(path: String, title: String) {
        WQFilesFavoriteStore.toggle(path: path, title: title)
        favorites = WQFilesFavoriteStore.items
    }

    private func removeFavorite(_ item: WQFilesFavorite) {
        WQFilesFavoriteStore.remove(item)
        favorites = WQFilesFavoriteStore.items
    }

    // MARK: - 打开

    private func open(_ app: WQFilesSandboxApp, wifi: Bool = false) {
        guard openingID == nil else { return }
        openingID = app.id

        Task.detached(priority: .userInitiated) {
            guard let path = WQFilesSandboxService.dataPath(for: app) else {
                await finishOpen(error: "找不到 \(app.name) 的数据容器。它可能已被卸载，或当前系统不允许查询。")
                return
            }
            guard WQFilesSandboxService.grant(path) else {
                await finishOpen(error: WQFilesSandboxService.lastError() ?? "申请沙盒访问权限失败")
                return
            }
            await present(path: path, title: app.name, wifi: wifi)
        }
    }

    private func open(_ root: WQFilesSystemRoot, wifi: Bool = false) {
        guard openingID == nil else { return }
        openingID = root.id

        Task.detached(priority: .userInitiated) {
            let path = WQFilesSandboxService.normalizePath(root.path)
            if WQFilesSandboxService.grant(path),
               (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil {
                await present(path: path, title: root.title, wifi: wifi)
                return
            }
            // iOS 26 无法授权系统容器父目录，改为列出子容器，逐个打开。
            WQFilesAccessLog.add("\(root.title)：父目录无法直接授权，改用容器列表")
            await presentContainerList(root)
        }
    }

    @MainActor
    private func presentContainerList(_ root: WQFilesSystemRoot) {
        openingID = nil
        route = .containers(root)
    }

    private func openRecent(_ item: WQFilesRecentItem) {
        openPath(item.path, title: item.title)
    }

    private func openPath(_ raw: String, title: String, wifi: Bool = false) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard openingID == nil else { return }
        openingID = "path"

        Task.detached(priority: .userInitiated) {
            let path = WQFilesSandboxService.normalizePath(trimmed)
            guard WQFilesSandboxService.grant(path) else {
                await finishOpen(error: WQFilesSandboxService.lastError() ?? "无法访问这个路径")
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
                guard WQFilesSandboxService.grant(parent) else {
                    await finishOpen(error: WQFilesSandboxService.lastError() ?? "无法访问文件所在目录")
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
            WQFilesRecentStore.add(path: path, title: title)
            recents = WQFilesRecentStore.items
        }
        route = wifi ? .wifi(url, title) : .browse(url, title)
    }

    @MainActor
    private func finishOpen(error: String) {
        openingID = nil
        WQFilesAccessLog.add("打开失败：\(error)")
        errorText = error
    }
}
