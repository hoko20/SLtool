import SwiftUI

/// 缓存清理：只清 SLtool 自己的缓存、临时文件、运行日志、插件映射副本和工具回收站。
/// Apps、Tweaks、签名数据不在列表里，避免误删。
struct WQFilesCacheView: View {
    @State private var items: [CacheItem] = []
    @State private var selected: Set<String> = []
    @State private var loading = true
    @State private var busy = false
    @State private var message: String?
    @State private var confirmClean = false

    struct CacheItem: Identifiable {
        let id: String
        let title: String
        let detail: String
        let icon: String
        let urls: [URL]
        var size: Int64
    }

    private var totalSelected: Int64 {
        items.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.size }
    }

    var body: some View {
        List {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("可释放")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(ByteCountFormatter.string(fromByteCount: totalSelected, countStyle: .file))
                            .font(.system(size: 22, weight: .bold))
                    }
                    Spacer()
                    Button {
                        if selected.count == items.filter({ $0.size > 0 }).count {
                            selected.removeAll()
                        } else {
                            selected = Set(items.filter { $0.size > 0 }.map(\.id))
                        }
                    } label: {
                        Text(selected.isEmpty ? "全选" : "取消全选")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
            }

            Section {
                ForEach(items) { item in
                    Button {
                        if selected.contains(item.id) { selected.remove(item.id) }
                        else { selected.insert(item.id) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: item.icon)
                                .font(.system(size: 15))
                                .foregroundStyle(item.id == "trash" ? SLTheme.danger : SLTheme.accent)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.primary)
                                Text(item.detail)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 6)
                            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 17))
                                .foregroundStyle(selected.contains(item.id) ? SLTheme.accent : Color.secondary.opacity(0.45))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("临时文件只清 1 小时前的，避免影响正在进行的导入或签名。")
                    .font(.system(size: 11))
            }

            Section {
                Button {
                    confirmClean = true
                } label: {
                    HStack {
                        Spacer()
                        if busy {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("清理选中")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(selected.isEmpty ? Color.secondary : SLTheme.danger)
                        }
                        Spacer()
                    }
                }
                .disabled(selected.isEmpty || busy)
            }

            if let message {
                Section {
                    Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("缓存清理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(loading || busy)
            }
        }
        .confirmationDialog("清理选中的 \(selected.count) 项？",
                            isPresented: $confirmClean,
                            titleVisibility: .visible) {
            Button("清理", role: .destructive) { clean() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("预计释放 \(ByteCountFormatter.string(fromByteCount: totalSelected, countStyle: .file))，不会动 Apps、Tweaks 和签名数据。")
        }
        .task { await refresh() }
    }

    private func refresh() async {
        loading = true
        let scanned = await Task.detached(priority: .utility) { () -> [CacheItem] in
            var result: [CacheItem] = []

            let caches = AppPaths.caches
            result.append(CacheItem(id: "caches", title: "系统缓存",
                                    detail: "图片、网络等临时缓存",
                                    icon: "internaldrive",
                                    urls: [caches],
                                    size: AppPaths.sizeOfDirectory(caches)))

            let tmp = FileManager.default.temporaryDirectory
            result.append(CacheItem(id: "tmp", title: "临时文件",
                                    detail: "只清 1 小时前的残留",
                                    icon: "clock.arrow.circlepath",
                                    urls: [tmp],
                                    size: Self.sizeOfDirectory(tmp, onlyOlderThan: 3600)))

            var logs: [URL] = []
            let documents = AppPaths.documents
            if let children = try? FileManager.default.contentsOfDirectory(at: documents,
                                                                          includingPropertiesForKeys: [.fileSizeKey]) {
                logs = children.filter {
                    $0.lastPathComponent.hasPrefix("sl-") && $0.pathExtension.lowercased() == "log"
                }
            }
            let logFolder = documents.appendingPathComponent("Logs", isDirectory: true)
            var logSize = logs.reduce(Int64(0)) { partial, url in
                partial + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            if FileManager.default.fileExists(atPath: logFolder.path) {
                logs.append(logFolder)
                logSize += AppPaths.sizeOfDirectory(logFolder)
            }
            result.append(CacheItem(id: "logs", title: "运行日志",
                                    detail: "启动、崩溃与多任务追踪日志",
                                    icon: "doc.text.magnifyingglass",
                                    urls: logs,
                                    size: logSize))

            let mmap = documents.appendingPathComponent(".slmmap", isDirectory: true)
            result.append(CacheItem(id: "mmap", title: "插件映射副本",
                                    detail: "多窗口加载插件时的临时副本，可安全删除",
                                    icon: "shippingbox",
                                    urls: [mmap],
                                    size: AppPaths.sizeOfDirectory(mmap)))

            let trash = WQFilesTool.trash
            result.append(CacheItem(id: "trash", title: "WQFiles 回收站",
                                    detail: "删除的文件，7 天后自动清理",
                                    icon: "trash",
                                    urls: [trash],
                                    size: AppPaths.sizeOfDirectory(trash)))

            return result
        }.value

        items = scanned
        selected = selected.intersection(Set(scanned.filter { $0.size > 0 }.map(\.id)))
        loading = false
    }

    private func clean() {
        let targets = items.filter { selected.contains($0.id) }
        busy = true
        message = nil
        Task {
            let freed = await Task.detached(priority: .userInitiated) { () -> Int64 in
                var freed: Int64 = 0
                let fm = FileManager.default
                for item in targets {
                    for url in item.urls {
                        var isDirectory: ObjCBool = false
                        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
                        if isDirectory.boolValue {
                            guard let children = try? fm.contentsOfDirectory(at: url,
                                                                              includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
                            for child in children {
                                if item.id == "tmp" {
                                    let date = (try? child.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture
                                    guard date < Date().addingTimeInterval(-3600) else { continue }
                                }
                                let size = Self.size(of: child)
                                if (try? fm.removeItem(at: child)) != nil { freed += size }
                            }
                            if item.id == "mmap" || item.id == "trash" {
                                try? fm.createDirectory(at: url, withIntermediateDirectories: true)
                            }
                        } else {
                            let size = Self.size(of: url)
                            if (try? fm.removeItem(at: url)) != nil { freed += size }
                        }
                    }
                }
                return freed
            }.value

            await MainActor.run {
                busy = false
                selected.removeAll()
                message = "已清理，释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))"
            }
            await refresh()
        }
    }

    private static func size(of url: URL) -> Int64 {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if isDirectory.boolValue { return AppPaths.sizeOfDirectory(url) }
        return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private static func sizeOfDirectory(_ url: URL, onlyOlderThan seconds: TimeInterval) -> Int64 {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: url,
                                                          includingPropertiesForKeys: [.contentModificationDateKey]) else { return 0 }
        let cutoff = Date().addingTimeInterval(-seconds)
        return children.reduce(Int64(0)) { total, child in
            let date = (try? child.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return date < cutoff ? total + size(of: child) : total
        }
    }
}
