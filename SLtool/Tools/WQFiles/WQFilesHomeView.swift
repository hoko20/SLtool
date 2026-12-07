import SwiftUI

/// WQFiles 工具首页：读取设备上的 App 沙盒与系统容器。
///
/// 这里不是 SLtool 自己的文件目录，而是通过 sandbox token 打开其他 App 的
/// 数据容器；文件浏览 / 编辑 / Wi-Fi 共享全部复用 Core/FileKit。
struct WQFilesHomeView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var containers = ContainerManager.shared

    @State private var scanned: [WQFilesSandboxApp] = []
    @State private var loading = true
    @State private var showSystem = false
    @State private var query = ""
    @State private var openingID: String?
    @State private var route: Route?
    @State private var errorText: String?

    enum Route: Identifiable {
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
            if let reason = WQFilesSystemFiles.unavailableReason() {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(SLTheme.warning)
                        Text(reason)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text("访问受限")
                }
            }

            Section {
                Toggle("显示系统应用", isOn: $showSystem)
                if loading {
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
                        .padding(.vertical, 6)
                } else {
                    ForEach(visibleApps) { app in
                        appButton(app)
                    }
                }
            } header: {
                Text("已安装应用")
            } footer: {
                Text("点开后会申请该 App 数据容器的访问权限；长按可直接用 Wi-Fi 共享。")
                    .font(.system(size: 11))
            }

            if !containers.apps.isEmpty {
                Section {
                    ForEach(containers.apps) { app in
                        Button {
                            openLocal(app)
                        } label: {
                            localRow(app)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("本地容器应用")
                } footer: {
                    Text("这些 App 由 SLtool 运行，数据本来就在宿主沙盒内，不需要额外授权。")
                        .font(.system(size: 11))
                }
            }

            Section {
                ForEach(WQFilesSystemFiles.systemRoots) { root in
                    Button {
                        openSystemRoot(root)
                    } label: {
                        systemRow(root)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("系统容器")
            } footer: {
                Text("系统容器目录受 iOS 沙盒保护，个别目录在部分系统版本上可能无法列出内容。")
                    .font(.system(size: 11))
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label("请谨慎修改", systemImage: "exclamationmark.shield.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SLTheme.danger)
                    Text("这里读写的是其他 App 的真实沙盒。修改或删除其中的文件可能导致对应 App 异常，操作前请确认。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("WQFiles")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索应用")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await reload() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(loading)
            }
        }
        .task { await reload() }
        .sheet(item: $route) { route in
            NavigationStack {
                switch route {
                case .browse(let url, let title):
                    SLFileBrowserView(root: url, title: title, allowsEditing: true)
                case .wifi(let url, let title):
                    SLWiFiShareView(root: url)
                        .navigationTitle("Wi-Fi 共享")
                        .navigationBarTitleDisplayMode(.inline)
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

    // MARK: - 列表数据

    private var installedLookup: [String: InstalledApp] {
        var lookup: [String: InstalledApp] = [:]
        for app in model.installed {
            lookup[app.bundleIdentifier] = app
        }
        return lookup
    }

    private var allApps: [WQFilesSandboxApp] {
        var list = scanned
        let known = Set(list.map(\.bundleID))
        for app in model.installed
        where !app.deactivated && !app.isCurrentApp && !known.contains(app.bundleIdentifier) {
            list.append(WQFilesSandboxApp(bundleID: app.bundleIdentifier,
                                          name: app.name,
                                          dataPath: nil,
                                          isSystem: false))
        }
        return list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var visibleApps: [WQFilesSandboxApp] {
        var list = showSystem ? allApps : allApps.filter { !$0.isSystem }
        if !query.isEmpty {
            list = list.filter {
                $0.name.localizedCaseInsensitiveContains(query) ||
                $0.bundleID.localizedCaseInsensitiveContains(query)
            }
        }
        return list
    }

    // MARK: - 行

    private func appButton(_ app: WQFilesSandboxApp) -> some View {
        Button {
            openApp(app)
        } label: {
            HStack(spacing: 12) {
                SLAppIcon(data: installedLookup[app.bundleID]?.icon, size: 40)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if app.isSystem {
                            SLBadge(text: "系统", color: SLTheme.tertiary)
                        }
                    }
                    Text(app.bundleID)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if openingID == app.id {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(SLTheme.accent)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.quaternary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(openingID != nil)
        .contextMenu {
            Button {
                openApp(app)
            } label: {
                Label("浏览数据", systemImage: "folder")
            }
            Button {
                openApp(app, wifi: true)
            } label: {
                Label("Wi-Fi 共享", systemImage: "wifi")
            }
        }
    }

    private func localRow(_ app: ContainerApp) -> some View {
        HStack(spacing: 12) {
            SLAppIcon(image: ContainerIconStore.image(for: app), size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(app.bundleIdentifier)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Image(systemName: "folder.fill")
                .foregroundStyle(SLTheme.accent)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func systemRow(_ root: WQFilesSystemRoot) -> some View {
        HStack(spacing: 12) {
            Image(systemName: root.icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
                .frame(width: 34, height: 34)
                .background(SLTheme.accent.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(root.title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.primary)
                Text(root.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if openingID == root.id {
                ProgressView().controlSize(.small)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    // MARK: - 打开

    private func reload() async {
        loading = true
        let apps = await Task.detached(priority: .userInitiated) {
            WQFilesSystemFiles.scanInstalledApps()
        }.value
        scanned = apps
        loading = false
    }

    private func openApp(_ app: WQFilesSandboxApp, wifi: Bool = false) {
        guard openingID == nil else { return }
        openingID = app.id

        Task.detached(priority: .userInitiated) {
            guard let path = WQFilesSystemFiles.dataPath(for: app) else {
                await MainActor.run {
                    openingID = nil
                    errorText = "找不到 \(app.name) 的数据容器。它可能已被卸载，或当前系统不允许查询。"
                }
                return
            }

            guard WQFilesSystemFiles.grant(path) else {
                let reason = WQFilesSystemFiles.lastError() ?? "申请沙盒访问权限失败"
                await MainActor.run {
                    openingID = nil
                    errorText = reason
                }
                return
            }

            let url = URL(fileURLWithPath: path, isDirectory: true)
            await MainActor.run {
                openingID = nil
                route = wifi ? .wifi(url, app.name) : .browse(url, app.name)
            }
        }
    }

    private func openLocal(_ app: ContainerApp) {
        guard let directory = ContainerManager.shared.existingDataDirectory(for: app)
                ?? ContainerManager.shared.dataDirectory(for: app) else {
            errorText = "找不到这个 App 的数据目录"
            return
        }
        route = .browse(directory, app.title)
    }

    private func openSystemRoot(_ root: WQFilesSystemRoot) {
        guard openingID == nil else { return }
        openingID = root.id

        Task.detached(priority: .userInitiated) {
            let path = WQFilesSystemFiles.normalizePath(root.path)
            guard WQFilesSystemFiles.grant(path) else {
                let reason = WQFilesSystemFiles.lastError() ?? "无法访问 \(root.title)"
                await MainActor.run {
                    openingID = nil
                    errorText = reason
                }
                return
            }
            await MainActor.run {
                openingID = nil
                route = .browse(URL(fileURLWithPath: path, isDirectory: true), root.title)
            }
        }
    }
}
