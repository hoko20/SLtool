import SwiftUI

/// 跨 App 容器：本地容器应用直接打开；
/// 设备上已安装的应用通过 worse_query 申请数据容器访问权限后打开。
struct WQFilesCrossAppView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var containers = ContainerManager.shared

    @State private var openingBundle: String?
    @State private var opened: OpenTarget?
    @State private var errorText: String?

    struct OpenTarget: Identifiable {
        let id = UUID()
        let url: URL
        let title: String
    }

    private var localApps: [ContainerApp] {
        containers.apps.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    private var deviceApps: [InstalledApp] {
        model.installed
            .filter { !$0.isCurrentApp && !$0.deactivated }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var unavailableReason: String? {
        SLCrossAppAccess.unavailableReason()
    }

    var body: some View {
        List {
            if let reason = unavailableReason {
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
                if localApps.isEmpty {
                    Text("还没有容器应用。先在「APP」页导入应用。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ForEach(localApps) { app in
                        Button {
                            openLocal(app)
                        } label: {
                            localRow(app)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                Text("本地容器应用")
            } footer: {
                Text("这些 App 的数据本来就在 SLtool 自己的沙盒里，不需要额外授权。")
                    .font(.system(size: 11))
            }

            Section {
                if deviceApps.isEmpty {
                    Text("没有其他已安装应用。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ForEach(deviceApps) { app in
                        Button {
                            openDevice(app)
                        } label: {
                            deviceRow(app)
                        }
                        .buttonStyle(.plain)
                        .disabled(openingBundle != nil)
                    }
                }
            } header: {
                Text("已安装应用")
            } footer: {
                Text("通过 worse_query 临时申请目标 App 数据容器的读写权限。需要签名保留 App Group；iOS 27.3 beta 2 起 Apple 已修复该漏洞，届时会显示具体失败原因。未越狱、不修改系统。")
                    .font(.system(size: 11))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("跨 App 容器")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $opened) { target in
            NavigationStack {
                SLFileBrowserView(root: target.url,
                                  title: target.title,
                                  allowsEditing: true)
            }
        }
        .alert("打不开这个容器", isPresented: Binding(get: { errorText != nil },
                                                      set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    private func localRow(_ app: ContainerApp) -> some View {
        HStack(spacing: 12) {
            SLAppIcon(image: ContainerIconStore.image(for: app), size: 42)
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

    private func deviceRow(_ app: InstalledApp) -> some View {
        HStack(spacing: 12) {
            SLAppIcon(data: app.icon, size: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(app.bundleIdentifier)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if openingBundle == app.bundleIdentifier {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "lock.open")
                    .foregroundStyle(SLTheme.accent)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func openLocal(_ app: ContainerApp) {
        guard let directory = ContainerManager.shared.existingDataDirectory(for: app)
                ?? ContainerManager.shared.dataDirectory(for: app) else {
            errorText = "找不到这个 App 的数据目录"
            return
        }
        opened = OpenTarget(url: directory, title: app.title)
    }

    private func openDevice(_ app: InstalledApp) {
        openingBundle = app.bundleIdentifier
        let bundleID = app.bundleIdentifier
        let title = app.name
        Task.detached(priority: .userInitiated) {
            let found = SLCrossAppAccess.dataContainerPath(forBundleID: bundleID)
            var granted = false
            if let path = found {
                granted = SLCrossAppAccess.grantAccess(toPath: path)
            }
            let reason = SLCrossAppAccess.lastError()
            await MainActor.run {
                openingBundle = nil
                if granted, let path = found {
                    opened = OpenTarget(url: URL(fileURLWithPath: path, isDirectory: true),
                                        title: title)
                } else if let reason, !reason.isEmpty {
                    errorText = reason
                } else {
                    errorText = found == nil
                        ? "找不到这个 App 的数据容器。它可能已经被卸载，或当前系统不允许查询。"
                        : "申请访问权限失败。请确认签名保留了 App Group。"
                }
            }
        }
    }
}
