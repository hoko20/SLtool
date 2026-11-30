import SwiftUI
import UIKit

/// 打开某个容器应用的数据文件夹（相当于 LiveContainer 菜单里的「打开数据文件夹」）。
/// guest 的 Documents / Library / tmp 都在这里，导出的文件可以直接分享出去。
struct ContainerDataBrowserView: View {
    let app: ContainerApp

    @Environment(\.dismiss) private var dismiss
    @State private var path: [URL] = []
    @State private var toast: String?

    private var root: URL? { ContainerManager.shared.dataDirectory(for: app) }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let root {
                    ContainerFolderList(url: root) { message in
                        withAnimation { toast = message }
                    }
                } else {
                    SLEmptyState(icon: "folder.badge.questionmark",
                                 title: "还没有数据容器",
                                 message: "数据目录会在第一次启动这个应用时创建。先回列表点一次「启动」。")
                }
            }
            .navigationTitle("数据文件夹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let root {
                            Button {
                                UIPasteboard.general.string = root.path
                                withAnimation { toast = "路径已复制" }
                            } label: {
                                Label("复制路径", systemImage: "doc.on.doc")
                            }
                            Button {
                                openInFiles(root)
                            } label: {
                                Label("在「文件」中打开", systemImage: "folder")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .navigationDestination(for: URL.self) { url in
                ContainerFolderList(url: url) { message in
                    withAnimation { toast = message }
                }
                .navigationTitle(url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .overlay(alignment: .top) {
            if let toast {
                SLToast(text: toast)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation { self.toast = nil }
                    }
            }
        }
    }

    /// SLtool 开了 UIFileSharingEnabled，Documents 整个出现在「文件」App 的 SLtool 目录下，
    /// shareddocuments:// 可以带路径直接定位过去（只对本 App 的容器有效）。
    private func openInFiles(_ url: URL) {
        guard let scheme = URL(string: "shareddocuments://\(url.path)") else { return }
        UIApplication.shared.open(scheme, options: [:]) { ok in
            if !ok {
                UIPasteboard.general.string = url.path
                withAnimation { toast = "已复制路径，可在「文件」App 的 SLtool 目录下找到" }
            }
        }
    }
}

/// 一层目录列表。自己引用自己会让 body 变成递归类型，
/// 所以翻页统一走 NavigationStack 的 navigationDestination(for: URL.self)。
struct ContainerFolderList: View {
    let url: URL
    var onToast: (String) -> Void

    @State private var entries: [Entry] = []
    @State private var loaded = false

    struct Entry: Identifiable {
        let url: URL
        let isDirectory: Bool
        let size: Int64

        var id: String { url.path }

        var sizeText: String {
            isDirectory ? "" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
    }

    var body: some View {
        List {
            if loaded && entries.isEmpty {
                Text("这个目录是空的")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 28)
                    .listRowBackground(Color.clear)
            }

            ForEach(entries) { entry in
                if entry.isDirectory {
                    NavigationLink(value: entry.url) {
                        row(entry)
                    }
                } else {
                    ShareLink(item: entry.url) {
                        row(entry)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .task { load() }
    }

    private func row(_ entry: Entry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: entry.isDirectory ? "folder.fill" : icon(for: entry.url))
                .font(.system(size: 15))
                .foregroundStyle(entry.isDirectory ? SLTheme.accent : Color.secondary)
                .frame(width: 22)

            Text(entry.url.lastPathComponent)
                .font(.system(size: 13.5))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 6)

            if !entry.sizeText.isEmpty {
                Text(entry.sizeText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 1)
    }

    private func icon(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "heic", "gif": return "photo"
        case "plist": return "list.bullet.rectangle"
        case "db", "sqlite", "sqlite3": return "cylinder.split.1x2"
        case "json": return "curlybraces"
        case "mp4", "mov": return "film"
        case "mp3", "m4a", "wav": return "waveform"
        default: return "doc"
        }
    }

    private func load() {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: url,
                                                                  includingPropertiesForKeys: keys,
                                                                  options: [.skipsHiddenFiles])) ?? []
        entries = items.compactMap { item -> Entry? in
            let values = try? item.resourceValues(forKeys: Set(keys))
            let isDirectory = values?.isDirectory ?? false
            return Entry(url: item,
                         isDirectory: isDirectory,
                         size: Int64(values?.fileSize ?? 0))
        }
        .sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
        loaded = true
    }
}
