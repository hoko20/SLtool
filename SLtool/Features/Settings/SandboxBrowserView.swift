import SwiftUI
import QuickLook
import UIKit

/// SLtool 自己的沙盒文件浏览。
///
/// 容器应用的包和 guest 数据都在宿主沙盒的 Documents 下；出问题时需要能直接
/// 看目录、看 Info.plist / LCAppInfo.plist、把文件导出来。系统「文件」App 只暴露
/// Documents，看不到 Library/Caches 里的启动日志和多任务追踪，所以这里直接从
/// 沙盒根目录开始浏览。
///
/// 目录在当前页原地展开（和「文件」App 的列表不同，不 push 新页）：
/// 点文件夹时才枚举它的子项，层级越深加载得越晚，列表里也只保留一个箭头。
struct SandboxBrowserView: View {
    /// nil = 从沙盒根目录开始
    var directory: URL? = nil

    @State private var root: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    @State private var entries: [Entry] = []
    /// 已展开的文件夹 id（url.path）
    @State private var expandedIDs: Set<String> = []
    /// 展开时才加载的子项，按文件夹 id 缓存，收起再展开不会重复扫盘
    @State private var children: [String: [Entry]] = [:]
    @State private var deepestExpanded: URL?
    @State private var preview: PreviewItem?
    @State private var error: String?
    @State private var showHidden = false

    struct Entry: Identifiable, Hashable {
        let url: URL
        let isDirectory: Bool
        let size: Int64
        let modified: Date?

        var id: String { url.path }

        var name: String { url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent }

        var sizeText: String {
            isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }

        var icon: String {
            if isDirectory { return "folder.fill" }
            switch url.pathExtension.lowercased() {
            case "plist": return "list.bullet.rectangle"
            case "log", "txt", "json": return "doc.text"
            case "dylib", "framework": return "shippingbox.fill"
            case "ipa": return "archivebox.fill"
            case "png", "jpg", "jpeg", "heic": return "photo"
            default: return "doc"
            }
        }
    }

    struct PreviewItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    private struct FlatRow: Identifiable {
        let entry: Entry
        let depth: Int
        var id: String { entry.id }
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    Image(systemName: "internaldrive")
                        .foregroundStyle(SLTheme.accent)
                    Text(displayPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button {
                        UIPasteboard.general.string = displayURL.path
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.borderless)
                }
            }

            Section {
                if entries.isEmpty {
                    SLEmptyState(icon: "folder",
                                 title: "空目录",
                                 message: "这个目录里没有文件")
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(flatRows) { row in
                        entryRow(row.entry, depth: row.depth)
                    }
                }
            } footer: {
                Text("只读浏览：这里不做删除/移动，避免误删容器或凭据。需要导出时点文件的「导出文件」。")
                    .font(.system(size: 11.5))
            }

            if let error {
                Section {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.danger)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle(currentTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showHidden.toggle()
                        reload()
                    } label: {
                        Label(showHidden ? "隐藏隐藏文件" : "显示隐藏文件",
                              systemImage: showHidden ? "eye.slash" : "eye")
                    }
                    Button {
                        UIPasteboard.general.string = displayURL.path
                    } label: {
                        Label("复制当前路径", systemImage: "doc.on.doc")
                    }
                    if !expandedIDs.isEmpty {
                        Button("收起全部文件夹", systemImage: "arrow.uturn.up") {
                            expandedIDs.removeAll()
                            deepestExpanded = nil
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(item: $preview) { item in
            QuickLookPreview(url: item.url)
                .ignoresSafeArea()
        }
        .onAppear {
            if let directory { root = directory }
            reload()
        }
    }

    // MARK: - 动态展开

    /// 把已展开的目录就地铺平成带缩进的行；只有点开的目录才在 children 里有数据。
    private var flatRows: [FlatRow] {
        var result: [FlatRow] = []
        func append(_ list: [Entry], depth: Int) {
            for entry in list {
                result.append(FlatRow(entry: entry, depth: depth))
                if entry.isDirectory, expandedIDs.contains(entry.id) {
                    append(children[entry.id] ?? [], depth: depth + 1)
                }
            }
        }
        append(entries, depth: 0)
        return result
    }

    private var displayURL: URL { deepestExpanded ?? root }

    private var currentTitle: String {
        let name = displayURL.lastPathComponent
        return name.isEmpty ? "沙盒" : name
    }

    private var displayPath: String {
        let home = NSHomeDirectory()
        let path = displayURL.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func toggle(_ entry: Entry) {
        if expandedIDs.contains(entry.id) {
            expandedIDs.remove(entry.id)
            if deepestExpanded?.path.hasPrefix(entry.url.path) == true {
                deepestExpanded = parentExpandedPath(under: entry.url)
            }
            return
        }
        expandedIDs.insert(entry.id)
        deepestExpanded = entry.url
        if children[entry.id] == nil {
            children[entry.id] = loadEntries(at: entry.url)
        }
    }

    /// 收起某层后，路径栏退回它上面最近的那一层。
    private func parentExpandedPath(under url: URL) -> URL? {
        let candidates = expandedIDs.compactMap { id -> URL? in
            guard id != url.path else { return nil }
            return URL(fileURLWithPath: id, isDirectory: true)
        }
        return candidates
            .filter { url.path.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
    }

    // MARK: - 行

    @ViewBuilder
    private func entryRow(_ entry: Entry, depth: Int) -> some View {
        Button {
            if entry.isDirectory {
                toggle(entry)
            } else {
                preview = PreviewItem(url: entry.url)
            }
        } label: {
            HStack(spacing: 10) {
                // 一个文件夹只有一个箭头：之前 NavigationLink 自带一个、
                // row() 里又画一个，所以列表里出现两个 "＞"。
                Image(systemName: entry.isDirectory
                      ? (expandedIDs.contains(entry.id) ? "chevron.down" : "chevron.right")
                      : "doc")
                    .font(.system(size: entry.isDirectory ? 10 : 9, weight: .semibold))
                    .foregroundStyle(entry.isDirectory ? Color.secondary.opacity(0.55) : Color.clear)
                    .frame(width: 12)

                Image(systemName: entry.icon)
                    .font(.system(size: 15))
                    .foregroundStyle(entry.isDirectory ? SLTheme.accent : Color.secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if !entry.isDirectory {
                        Text(entry.sizeText)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 6)
            }
            .padding(.leading, CGFloat(depth) * 18)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                UIPasteboard.general.string = entry.url.path
            } label: {
                Label("复制路径", systemImage: "doc.on.doc")
            }
            ShareLink(item: entry.url) {
                Label("导出文件", systemImage: "square.and.arrow.up")
            }
        }
    }

    // MARK: - 目录扫描

    private func reload() {
        entries = loadEntries(at: root)
        expandedIDs.removeAll()
        children.removeAll()
        deepestExpanded = nil
        error = nil
    }

    private func loadEntries(at directory: URL) -> [Entry] {
        let fm = FileManager.default
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !showHidden { options.insert(.skipsHiddenFiles) }
        do {
            let urls = try fm.contentsOfDirectory(at: directory,
                                                  includingPropertiesForKeys: [.isDirectoryKey,
                                                                               .fileSizeKey,
                                                                               .contentModificationDateKey],
                                                  options: options)
            error = nil
            return urls.compactMap { url in
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey,
                                                               .fileSizeKey,
                                                               .contentModificationDateKey])
                let isDir = values?.isDirectory ?? false
                return Entry(url: url,
                             isDirectory: isDir,
                             size: Int64(values?.fileSize ?? 0),
                             modified: values?.contentModificationDate)
            }
            .sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        } catch {
            self.error = error.localizedDescription
            return []
        }
    }
}

/// QuickLook 包装：plist / 日志 / 图片 / IPA 都能直接预览。
private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        controller.reloadData()
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
