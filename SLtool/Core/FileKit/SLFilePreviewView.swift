import SwiftUI
import UIKit
import AVKit
import QuickLook
import SQLite3
import UniformTypeIdentifiers

/// 统一的文件预览 / 编辑入口：按类型自动路由到文本、图片、媒体、plist、SQLite 或十六进制。
/// 只提供真实可用的能力：文本可编辑保存，其余明确标注为只读。
struct SLFilePreviewView: View {
    let url: URL
    var onClose: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var kind: Kind = .loading
    @State private var text = ""
    @State private var originalText = ""
    @State private var loaded = false
    @State private var largeText = false
    @State private var errorText: String?
    @State private var toast: String?
    @State private var showShare = false
    @State private var shareItems: [URL] = []

    enum Kind: Equatable {
        case loading, text, plistBinary, image, media, sqlite, binary, quicklook, failed
    }

    private var isEdited: Bool { kind == .text && text != originalText }

    var body: some View {
        NavigationStack {
            Group {
                switch kind {
                case .loading:
                    ProgressView("正在读取…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .text:
                    textEditor
                case .plistBinary:
                    plistBinaryView
                case .image:
                    imageView
                case .media:
                    VideoPlayer(player: AVPlayer(url: url))
                        .ignoresSafeArea(edges: .bottom)
                case .sqlite:
                    SLSQLiteView(url: url)
                case .binary:
                    SLHexView(url: url)
                case .quicklook:
                    SLQuickLookView(url: url)
                        .ignoresSafeArea()
                case .failed:
                    SLEmptyState(icon: "exclamationmark.triangle",
                                 title: "打不开这个文件",
                                 message: errorText ?? "格式暂不支持")
                }
            }
            .background(SLTheme.background)
            .navigationTitle(url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") {
                        onClose?()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        if kind == .text {
                            Button {
                                save()
                            } label: {
                                Text("保存").fontWeight(.semibold)
                            }
                            .disabled(!isEdited)
                        }
                        Button {
                            share()
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
            .overlay(alignment: .top) { toastView }
            .task { load() }
            .sheet(isPresented: $showShare, onDismiss: {
                SLShareExport.clean(shareItems)
                shareItems = []
            }) {
                SLShareSheet(items: shareItems)
            }
        }
    }

    // MARK: - 文本

    private var textEditor: some View {
        VStack(alignment: .leading, spacing: 0) {
            if largeText {
                Label("文件较大，已切换为只读预览", systemImage: "lock")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            TextEditor(text: Binding(get: { text },
                                     set: { if !largeText { text = $0 } }))
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 10)
                .disabled(largeText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    private var plistBinaryView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("二进制 plist，仅预览；需要修改请先转成 XML", systemImage: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 8)
            ScrollView {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
    }

    // MARK: - 图片

    @State private var zoom: CGFloat = 1

    private var imageView: some View {
        ScrollView([.horizontal, .vertical]) {
            if let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(zoom)
                    .frame(maxWidth: .infinity)
                    .gesture(MagnificationGesture()
                        .onChanged { value in zoom = min(max(value, 0.8), 6) })
                    .onTapGesture(count: 2) {
                        withAnimation { zoom = zoom > 1 ? 1 : 2.5 }
                    }
                    .padding(12)
            } else {
                SLEmptyState(icon: "photo", title: "无法解码", message: "这张图片可能已损坏")
            }
        }
    }

    // MARK: - 读取

    private func load() {
        guard !loaded else { return }
        loaded = true
        let ext = url.pathExtension.lowercased()
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0

        if ["png", "jpg", "jpeg", "heic", "gif", "webp", "tiff"].contains(ext) {
            kind = .image
            return
        }
        if ["mp4", "mov", "m4v", "mp3", "m4a", "wav", "aac", "flac"].contains(ext) {
            kind = .media
            return
        }
        if ["sqlite", "db", "sqlite3"].contains(ext) || hasSQLiteHeader(url) {
            kind = .sqlite
            return
        }
        if ext == "plist" {
            if hasBinaryPlistHeader(url) {
                kind = .plistBinary
                let data = (try? Data(contentsOf: url)) ?? Data()
                if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                   let xml = try? PropertyListSerialization.data(fromPropertyList: plist,
                                                                 format: .xml,
                                                                 options: 0) {
                    text = String(decoding: xml, as: UTF8.self)
                } else {
                    text = "无法解析这个 plist"
                }
            } else {
                kind = .text
                text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                originalText = text
                largeText = text.utf8.count > 2_000_000
            }
            return
        }

        let isText = isLikelyText(url, size: size)
        if isText {
            kind = .text
            text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            originalText = text
            largeText = text.utf8.count > 2_000_000
        } else {
            kind = .binary
        }
    }

    private func isLikelyText(_ url: URL, size: Int64) -> Bool {
        let textExtensions = ["txt", "log", "md", "json", "xml", "yml", "yaml", "html", "css",
                              "js", "ts", "swift", "m", "mm", "h", "c", "cpp", "sh", "py",
                              "conf", "ini", "csv", "strings", "entitlements"]
        if textExtensions.contains(url.pathExtension.lowercased()) { return true }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 4096)) ?? Data()
        guard !data.isEmpty else { return true }
        if data.contains(0) { return false }
        return String(data: data, encoding: .utf8) != nil
    }

    private func hasSQLiteHeader(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 16)) ?? Data()
        return data.starts(with: Data("SQLite format 3".utf8))
    }

    private func hasBinaryPlistHeader(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 8)) ?? Data()
        return data.starts(with: Data("bplist".utf8))
    }

    private func save() {
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            originalText = text
            show("已保存")
        } catch {
            show("保存失败：\(error.localizedDescription)")
        }
    }

    /// 分享前先导出副本：其他 App 沙盒的路径对分享扩展不可见。
    private func share() {
        Task.detached(priority: .userInitiated) {
            let exported = SLShareExport.prepare([url])
            await MainActor.run {
                guard !exported.isEmpty else {
                    show("导出失败，无法分享")
                    return
                }
                shareItems = exported
                showShare = true
            }
        }
    }

    private func show(_ message: String) {
        withAnimation { toast = message }
    }

    private var toastView: some View {
        Group {
            if let toast {
                SLToast(text: toast)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation { self.toast = nil }
                    }
            }
        }
    }
}

// MARK: - 文件信息

struct SLFileInfoView: View {
    let entry: SLFileEntry

    @Environment(\.dismiss) private var dismiss
    @State private var hash: String?
    @State private var folderSize: Int64?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("名称", value: entry.name)
                    LabeledContent("类型", value: entry.isDirectory ? "文件夹" : (entry.url.pathExtension.uppercased().isEmpty ? "文件" : entry.url.pathExtension.uppercased()))
                    LabeledContent("大小", value: sizeText)
                    if let modified = entry.modified {
                        LabeledContent("修改时间", value: modified.formatted(date: .numeric, time: .standard))
                    }
                }

                Section {
                    Text(entry.url.path)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = entry.url.path
                    } label: {
                        Label("复制路径", systemImage: "doc.on.doc")
                    }
                } header: {
                    Text("路径")
                }

                Section {
                    if entry.isDirectory {
                        LabeledContent("总大小", value: folderSize.map {
                            ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
                        } ?? "计算中…")
                    } else {
                        LabeledContent("SHA-256", value: hash ?? "计算中…")
                    }
                    if let permissions = permissions {
                        LabeledContent("权限", value: permissions)
                    }
                } footer: {
                    if entry.isDirectory {
                        Text("文件夹大小包含所有子目录，文件较多时需要几秒。")
                    }
                }
            }
            .navigationTitle("信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                if entry.isDirectory {
                    let url = entry.url
                    folderSize = await Task.detached(priority: .utility) {
                        AppPaths.sizeOfDirectory(url)
                    }.value
                } else {
                    let url = entry.url
                    hash = await Task.detached(priority: .utility) {
                        SLFileEntry.sha256(of: url)
                    }.value
                }
            }
        }
    }

    private var sizeText: String {
        entry.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
    }

    private var permissions: String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: entry.url.path),
              let value = attributes[.posixPermissions] as? NSNumber else { return nil }
        return String(format: "%03o", value.intValue)
    }
}

// MARK: - QuickLook

struct SLQuickLookView: UIViewControllerRepresentable {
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
