import SwiftUI

/// WQFiles 首页：单页展示「应用 / 系统容器 / 工具 / 最近打开」。
///
/// 只依赖工具自己的 Logic 和 Core/FileKit 的共享能力，
/// 不引用宿主的 AppModel、ContainerManager 或宿主目录。
struct WQFilesHomeView: View {
    @State private var apps: [WQFilesSandboxApp] = []
    @State private var loadingApps = true
    @State private var showSystemApps = false
    @State private var showAllApps = false
    @State private var query = ""
    @State private var recents: [WQFilesRecentItem] = []
    @State private var openingID: String?
    @State private var route: Route?
    @State private var errorText: String?
    @State private var showGoToPath = false
    @State private var goToPath = ""

    private enum Route: Identifiable {
        case browse(URL, String)
        case wifi(URL, String)

        var id: String {
            switch self {
            case .browse(let url, _): return "browse-\(url.path)"
            case .wifi(let url, _): return "wifi-\(url.path)"
            }
        }
    }

    var body: some View {
        List {
            statusSection
            appsSection
            containersSection
            toolsSection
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
                    Task { await reloadApps() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(loadingApps)
            }
        }
        .task {
            recents = WQFilesRecentStore.items
            await reloadApps()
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
                }
            }
        }
        .alert("打不开这个位置", isPresented: Binding(get: { errorText != nil },
                                                      set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    // MARK: - 状态

    @ViewBuilder
    private var statusSection: some View {
        if let reason = WQFilesSandboxService.unavailableReason() {
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(SLTheme.warning)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("沙盒访问受限")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(reason)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else {
            Section {
                HStack(spacing: 8) {
                    Circle()
                        .fill(SLTheme.success)
                        .frame(width: 7, height: 7)
                    Text("沙盒访问已就绪")
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer(minLength: 4)
                    Text("App Group 已授权")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - 应用

    private var appsSection: some View {
        Section {
            if loadingApps {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取应用列表…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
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
        } header: {
            Text("应用")
        } footer: {
            Text("点开后会申请该 App 数据容器的访问权限；长按可以直接用 Wi-Fi 共享。")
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
                }
            }
        } header: {
            Text("系统容器")
        } footer: {
            Text("系统容器受 iOS 沙盒保护，个别目录在部分系统版本上可能无法列出内容。")
                .font(.system(size: 11))
        }
    }

    // MARK: - 工具

    private var toolsSection: some View {
        Section {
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
                    openPath(value)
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

    // MARK: - 打开

    private func reloadApps() async {
        loadingApps = true
        let scanned = await Task.detached(priority: .userInitiated) {
            WQFilesSandboxService.scanInstalledApps()
        }.value
        apps = scanned
        loadingApps = false
    }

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
            guard WQFilesSandboxService.grant(path) else {
                await finishOpen(error: WQFilesSandboxService.lastError() ?? "无法访问 \(root.title)")
                return
            }
            await present(path: path, title: root.title, wifi: wifi)
        }
    }

    private func openRecent(_ item: WQFilesRecentItem) {
        guard openingID == nil else { return }
        openingID = item.id

        Task.detached(priority: .userInitiated) {
            guard WQFilesSandboxService.grant(item.path) else {
                await finishOpen(error: WQFilesSandboxService.lastError() ?? "这个位置已经无法访问")
                return
            }
            await present(path: item.path, title: item.title, wifi: false)
        }
    }

    private func openPath(_ raw: String) {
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
            let target = isDirectory.boolValue ? path : (path as NSString).deletingLastPathComponent
            let title = (target as NSString).lastPathComponent
            await present(path: target, title: title.isEmpty ? "自定义路径" : title, wifi: false)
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
        errorText = error
    }
}
