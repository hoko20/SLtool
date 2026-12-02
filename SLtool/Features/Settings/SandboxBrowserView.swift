import SwiftUI
import QuickLook
import UIKit

/// SLtool 自己的沙盒文件浏览。
///
/// 容器应用的包和 guest 数据都在宿主沙盒的 Documents 下；出问题时需要能直接
/// 看目录、看 Info.plist / LCAppInfo.plist、把文件导出来。系统「文件」App 只暴露
/// Documents，看不到 Library/Caches 里的启动日志和多任务追踪，所以这里直接从
/// 沙盒根目录开始浏览。
struct SandboxBrowserView: View {
    /// nil = 从沙盒根目录开始
    var directory: URL? = nil

    @State private var current: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    @State private var entries: [Entry] = []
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
                        UIPasteboard.general.string = current.path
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
                    ForEach(entries) { entry in
                        if entry.isDirectory {
                            NavigationLink {
                                SandboxBrowserView(directory: entry.url)
                            } label: {
                                row(entry)
                            }
                        } else {
                            Button {
                                preview = PreviewItem(url: entry.url)
                            } label: {
                                row(entry)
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
        .navigationTitle(current.lastPathComponent.isEmpty ? "沙盒" : current.lastPathComponent)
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
                        UIPasteboard.general.string = current.path
                    } label: {
                        Label("复制当前路径", systemImage: "doc.on.doc")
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
            if let directory { current = directory }
            reload()
        }
    }

    private var displayPath: String {
        let home = NSHomeDirectory()
        let path = current.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func row(_ entry: Entry) -> some View {
        HStack(spacing: 10) {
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
            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func reload() {
        let fm = FileManager.default
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !showHidden { options.insert(.skipsHiddenFiles) }
        do {
            let urls = try fm.contentsOfDirectory(at: current,
                                                 includingPropertiesForKeys: [.isDirectoryKey,
                                                                              .fileSizeKey,
                                                                              .contentModificationDateKey],
                                                 options: options)
            entries = urls.compactMap { url in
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
            error = nil
        } catch {
            entries = []
            self.error = error.localizedDescription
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
