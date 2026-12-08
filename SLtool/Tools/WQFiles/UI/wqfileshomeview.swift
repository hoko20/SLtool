import SwiftUI
import UIKit

/// WQFiles 首页：单页展示「访问状态 / 应用 / 系统容器 / 工具 / 收藏夹 / 最近打开」。
///
/// 只依赖工具自己的 Logic 和 Core/FileKit 的共享能力，
/// 不引用宿主的 AppModel、ContainerManager 或宿主目录。
struct WQFilesHomeView: View {
    @State private var health = WQFilesHealth.checking
    @State private var checking = true
    @State private var recents: [WQFilesRecentItem] = []
    @State private var favorites: [WQFilesFavorite] = []
    @State private var openingID: String?
    @State private var route: Route?
    @State private var errorText: String?
    @State private var showGoToPath = false
    @State private var goToPath = ""
    @State private var showLog = false
    @State private var scanFound = 0
    @State private var scanTotal = 0
    /// 原生扫描回调稀疏时用它做平滑推进，避免进度长期停在 0%。
    @State private var progressFloor = 0.0
    @State private var progressPulse = 0.0
    private let progressTimer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    /// 返回本页时 SwiftUI 会再次触发 .task；只在首次进入时做访问检查。
    @State private var didInitialLoad = false

    private enum Route: Identifiable, Hashable {
        case browse(URL, String)
        case wifi(URL, String)
        case containers(WQFilesSystemRoot, wifi: Bool)

        var id: String {
            switch self {
            case .browse(let url, _): return "browse-\(url.path)"
            case .wifi(let url, _): return "wifi-\(url.path)"
            case .containers(let root, let wifi): return "containers-\(root.path)-\(wifi)"
            }
        }
    }

    /// 原生 progress 给出真实下界；心跳只做视觉推进，不会回退也不会假装完成。
    private var animatedProgress: Double? {
        guard checking else { return nil }
        return min(0.99, max(progressFloor, progressFloor + progressPulse))
    }

    var body: some View {
        List {
            heroSection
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
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if checking && scanFound > 0 {
                    Text("\(scanFound) 个容器")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SLTheme.accent)
                        .monospacedDigit()
                }
            }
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
            guard !didInitialLoad else { return }
            didInitialLoad = true
            await refresh()
        }
        .onReceive(progressTimer) { _ in
            guard checking else { return }
            progressPulse = min(0.55, progressPulse + 0.012)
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
                                      WQFilesRecentStore.add(path: opened.path,
                                                             title: opened.lastPathComponent)
                                      recents = WQFilesRecentStore.items
                                  },
                                  enablesFavorite: true)
            case .wifi(let url, let title):
                SLWiFiShareView(root: url)
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
            case .containers(let root, let wifi):
                WQFilesContainerListView(root: root, initialWiFi: wifi)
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
                            scanProgress: animatedProgress,
                            scanFound: scanFound,
                            scanTotal: scanTotal,
                            onCheck: { Task { await refresh() } },
                            onReset: { resetCache() },
                            onLog: { showLog = true })
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                .listRowBackground(Color.clear)
        }
    }

    // MARK: - 系统容器

    private var containersSection: some View {
        Section {
            ForEach(WQFilesSandboxService.systemRoots) { root in
                Button {
                    route = Route.containers(root, wifi: false)
                } label: {
                    WQFilesSystemRootRow(root: root)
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
                        route = Route.containers(root, wifi: true)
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
                Text("在容器条目的长按菜单里点「收藏目录」即可加入。")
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
                ForEach(recents.prefix(5)) { item in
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
        health = .checking
        scanFound = 0
        scanTotal = 0
        progressFloor = 0
        progressPulse = 0

        let health = await Task.detached(priority: .userInitiated) {
            let list = WQFilesSandboxService.scanInstalledApps(refresh: forceScan,
                progress: { fraction, found, total in
                    Task { @MainActor in
                        self.progressFloor = max(self.progressFloor, fraction)
                        self.progressPulse = 0
                        self.scanFound = max(self.scanFound, found)
                        self.scanTotal = max(self.scanTotal, total)
                    }
                },
                onAppFound: { _, index, total in
                    Task { @MainActor in
                        self.scanFound = max(self.scanFound, Int(index) + 1)
                        self.scanTotal = max(self.scanTotal, Int(total))
                    }
                })
            return WQFilesSandboxService.healthCheck(using: list)
        }.value

        self.health = health
        checking = false
        progressFloor = 0
        progressPulse = 0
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
