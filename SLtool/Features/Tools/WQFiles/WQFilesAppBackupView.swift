import SwiftUI

/// 容器 App 备份列表：一眼看到每个 App 有几份备份、占多少空间。
struct WQFilesAppBackupView: View {
    @ObservedObject private var manager = ContainerManager.shared
    @State private var summaries: [String: Summary] = [:]
    @State private var loading = true

    private struct Summary {
        let count: Int
        let latest: Date?
        let size: Int64
    }

    private var apps: [ContainerApp] {
        manager.apps.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    var body: some View {
        List {
            if apps.isEmpty {
                SLEmptyState(icon: "shippingbox",
                             title: "还没有容器应用",
                             message: "先在「APP」页导入应用，启动一次写出数据后就能在这里备份。")
                    .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(apps) { app in
                        NavigationLink {
                            WQFilesAppBackupDetailView(app: app)
                        } label: {
                            row(for: app)
                        }
                    }
                } header: {
                    Text("容器应用")
                } footer: {
                    Text("备份只包含 Documents 与 Library（跳过 Caches），不会打包 tmp。恢复前请先关闭对应 App。")
                        .font(.system(size: 11))
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("App 备份")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await loadSummaries() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(loading)
            }
        }
        .task { await loadSummaries() }
        .onAppear {
            Task { await loadSummaries() }
        }
    }

    private func row(for app: ContainerApp) -> some View {
        let summary = summaries[app.id]
        return HStack(spacing: 12) {
            SLAppIcon(image: ContainerIconStore.image(for: app), size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.title)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                Text(app.bundleIdentifier)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if let summary, summary.count > 0 {
                    Text("\(summary.count) 份备份 · \(ByteCountFormatter.string(fromByteCount: summary.size, countStyle: .file))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SLTheme.accent)
                } else {
                    Text("还没有备份")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 6)
        }
        .padding(.vertical, 2)
    }

    private func loadSummaries() async {
        loading = true
        let items = apps
        let scanned = await Task.detached(priority: .utility) { () -> [String: Summary] in
            var result: [String: Summary] = [:]
            for app in items {
                let summary = WQFilesBackupTool.summary(for: app)
                result[app.id] = Summary(count: summary.count,
                                         latest: summary.latest,
                                         size: summary.size)
            }
            return result
        }.value
        summaries = scanned
        loading = false
    }
}

/// 单个 App 的备份详情：立即备份、恢复、删除、分享。
struct WQFilesAppBackupDetailView: View {
    let app: ContainerApp

    @State private var backups: [WQFilesAppBackup] = []
    @State private var busy = false
    @State private var toast: String?
    @State private var errorText: String?
    @State private var restoreTarget: WQFilesAppBackup?
    @State private var deleteTarget: WQFilesAppBackup?

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    SLAppIcon(image: ContainerIconStore.image(for: app), size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.title).font(.system(size: 15, weight: .semibold))
                        Text(app.bundleIdentifier)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text("数据目录：\(dataDirectoryText)")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .padding(.vertical, 2)

                Button {
                    backupNow()
                } label: {
                    HStack {
                        if busy { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.down.doc.fill") }
                        Text(busy ? "处理中…" : "立即备份")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.borderless)
                .disabled(busy)
            }

            Section {
                if backups.isEmpty {
                    Text("还没有备份。点上面的「立即备份」创建第一份。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 18)
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(backups) { backup in
                        backupRow(backup)
                    }
                }
            } header: {
                Text("备份记录")
            } footer: {
                Text("恢复会先把你现在的数据放到 .safety（每个 App 只留最近一份），失败会自动回滚。")
                    .font(.system(size: 11))
            }

            if let errorText {
                Section {
                    Text(errorText)
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.danger)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("App 备份")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .top) { toastView }
        .confirmationDialog("恢复这个备份？",
                            isPresented: Binding(get: { restoreTarget != nil },
                                                 set: { if !$0 { restoreTarget = nil } }),
                            titleVisibility: .visible) {
            Button("恢复", role: .destructive) { restoreNow() }
            Button("取消", role: .cancel) { restoreTarget = nil }
        } message: {
            Text("请先关闭 \(app.title)。当前数据会先复制到 .safety，恢复过程出错会自动回滚。")
        }
        .confirmationDialog("删除这个备份？",
                            isPresented: Binding(get: { deleteTarget != nil },
                                                 set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) { deleteNow() }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("备份文件会被永久删除，无法恢复。")
        }
        .task { load() }
    }

    private var dataDirectoryText: String {
        let home = NSHomeDirectory()
        guard let url = ContainerManager.shared.existingDataDirectory(for: app) else { return "尚未创建" }
        let path = url.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func backupRow(_ backup: WQFilesAppBackup) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "archivebox.fill")
                .font(.system(size: 15))
                .foregroundStyle(SLTheme.accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(backup.dateText)
                    .font(.system(size: 13, weight: .medium))
                Text("\(backup.parts.joined(separator: " + ")) · \(backup.sizeText)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Button("恢复") {
                restoreTarget = backup
            }
            .font(.system(size: 12, weight: .semibold))
            .buttonStyle(.borderless)
            .disabled(busy)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                deleteTarget = backup
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .contextMenu {
            Button {
                restoreTarget = backup
            } label: {
                Label("恢复", systemImage: "arrow.uturn.backward")
            }
            ShareLink(item: backup.url) {
                Label("分享备份", systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) {
                deleteTarget = backup
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private var toastView: some View {
        Group {
            if let toast {
                SLToast(text: toast)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        withAnimation { self.toast = nil }
                    }
            }
        }
    }

    private func load() {
        let app = self.app
        Task.detached(priority: .utility) {
            let items = WQFilesBackupTool.backups(for: app)
            await MainActor.run { backups = items }
        }
    }

    private func backupNow() {
        guard let directory = ContainerManager.shared.existingDataDirectory(for: app)
                ?? ContainerManager.shared.dataDirectory(for: app) else {
            errorText = "找不到这个 App 的数据目录"
            return
        }
        busy = true
        errorText = nil
        let app = self.app
        Task.detached(priority: .userInitiated) {
            do {
                _ = try WQFilesBackupTool.createBackup(for: app, dataDirectory: directory)
                let items = WQFilesBackupTool.backups(for: app)
                await MainActor.run {
                    busy = false
                    backups = items
                    toast = "备份完成"
                }
            } catch {
                await MainActor.run {
                    busy = false
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func restoreNow() {
        guard let backup = restoreTarget else { return }
        restoreTarget = nil
        guard let directory = ContainerManager.shared.existingDataDirectory(for: app)
                ?? ContainerManager.shared.dataDirectory(for: app) else {
            errorText = "找不到这个 App 的数据目录"
            return
        }
        busy = true
        errorText = nil
        Task.detached(priority: .userInitiated) {
            do {
                try WQFilesBackupTool.restore(backup, to: directory)
                await MainActor.run {
                    busy = false
                    toast = "已恢复"
                }
            } catch {
                await MainActor.run {
                    busy = false
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func deleteNow() {
        guard let backup = deleteTarget else { return }
        deleteTarget = nil
        do {
            try WQFilesBackupTool.delete(backup)
            backups = WQFilesBackupTool.backups(for: app)
            toast = "已删除备份"
        } catch {
            errorText = error.localizedDescription
        }
    }
}
