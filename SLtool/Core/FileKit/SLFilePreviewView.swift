import SwiftUI
import UIKit
import AVKit
import ImageIO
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

    enum Kind: Equatable {
        case loading, text, plistBinary, image, media, audio, voice, sqlite, binary, quicklook, failed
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
                    VideoPreviewView(url: url)
                case .audio:
                    audioStage {
                        SLAudioPlayerCard(url: url, hint: nil)
                    }
                case .voice:
                    audioStage {
                        SLAudioPlayerCard(url: url, hint: "已就绪，点按播放可循环试听。")
                    }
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
                    HStack(spacing: 12) {
                        Button("完成") {
                            onClose?()
                            dismiss()
                        }
                        Button {
                            share()
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("分享文件")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if kind == .text {
                        Button {
                            save()
                        } label: {
                            Text("保存").fontWeight(.semibold)
                        }
                        .disabled(!isEdited)
                    }
                }
            }
            .overlay(alignment: .top) { toastView }
            .task { load() }
        }
    }

    // MARK: - 音频舞台

    /// 音频卡片贴在顶部、左右留白；下方 Spacer 吃掉剩余空间。
    /// 之前只给卡片 `frame(maxWidth: .infinity, alignment: .top)`，没有约束高度，
    /// Group 里卡片会垂直居中，看起来「上方一大片空白、卡片沉到下面」。
    @ViewBuilder
    private func audioStage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.horizontal, 16)
        .padding(.top, 20)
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
    @State private var previewImage: UIImage?
    @State private var imageFailed = false

    private var imageView: some View {
        ScrollView([.horizontal, .vertical]) {
            if let previewImage {
                Image(uiImage: previewImage)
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
            } else if imageFailed {
                SLEmptyState(icon: "photo", title: "无法解码", message: "这张图片可能已损坏")
            } else {
                ProgressView().padding(40)
            }
        }
        .task(id: url) {
            let loaded = await Self.downsample(url)
            previewImage = loaded
            imageFailed = loaded == nil
        }
    }

    /// 按最长边 4096 像素解码，避免超大照片整份读进内存。
    private static func downsample(_ url: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 4096
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cgImage)
        }.value
    }

    // MARK: - 读取

    private func load() {
        guard !loaded else { return }
        loaded = true
        let target = url
        // 磁盘读取和 plist 解析都放到后台：大文件在主线程解析会直接卡死界面。
        Task.detached(priority: .userInitiated) {
            let inspected = Self.inspect(target)
            await MainActor.run { self.apply(inspected) }
        }
    }

    private struct Inspected {
        var kind: Kind
        var text = ""
        var large = false
    }

    private func apply(_ inspected: Inspected) {
        kind = inspected.kind
        text = inspected.text
        originalText = inspected.text
        largeText = inspected.large
    }

    private static func inspect(_ url: URL) -> Inspected {
        let ext = url.pathExtension.lowercased()
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0

        if ["png", "jpg", "jpeg", "heic", "gif", "webp", "tiff"].contains(ext) {
            return Inspected(kind: .image)
        }
        // 微信语音（SILK v3 / AMR）不能直接用系统播放器，走内置解码转换。
        if SLVoiceConverter.voiceExtensions.contains(ext) {
            return Inspected(kind: .voice)
        }
        if ["mp4", "mov", "m4v"].contains(ext) {
            return Inspected(kind: .media)
        }
        // 纯音频统一走共享播放卡片，UI 与音频转换试听一致。
        if ["mp3", "m4a", "wav", "aac", "flac", "aiff", "aif", "caf",
            "ogg", "opus"].contains(ext) {
            return Inspected(kind: .audio)
        }
        if ["sqlite", "db", "sqlite3"].contains(ext) || hasSQLiteHeader(url) {
            return Inspected(kind: .sqlite)
        }

        if ext == "plist" {
            if hasBinaryPlistHeader(url) {
                // 二进制 plist 会整份展开成 XML，体积可能放大几十倍。
                guard size <= 1_000_000 else {
                    return Inspected(kind: .plistBinary,
                                     text: "这个 plist 有 \(sizeText(size))，已跳过解析以避免卡死。",
                                     large: true)
                }
                let data = (try? Data(contentsOf: url)) ?? Data()
                guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                      let xml = try? PropertyListSerialization.data(fromPropertyList: plist,
                                                                    format: .xml,
                                                                    options: 0) else {
                    return Inspected(kind: .plistBinary, text: "无法解析这个 plist", large: true)
                }
                let converted = String(decoding: xml, as: UTF8.self)
                return Inspected(kind: .plistBinary,
                                 text: limited(converted, limit: 512 * 1024),
                                 large: converted.utf8.count > 512 * 1024)
            }
            let (text, truncated) = loadText(url, size: size)
            return Inspected(kind: .text, text: text, large: truncated)
        }

        if isLikelyText(url) {
            let (text, truncated) = loadText(url, size: size)
            return Inspected(kind: .text, text: text, large: truncated)
        }
        return Inspected(kind: .binary)
    }

    private static let textPreviewLimit = 256 * 1024
    private static let textFullLimit: Int64 = 2_000_000

    /// 小文件整份读取；大文件只读前 256KB，避免把几 MB 文本塞进 TextEditor。
    private static func loadText(_ url: URL, size: Int64) -> (String, Bool) {
        guard size > textFullLimit else {
            return ((try? String(contentsOf: url, encoding: .utf8)) ?? "", false)
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return ("", true)
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: textPreviewLimit)) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        text += "\n\n… 文件较大（\(sizeText(size))），只显示前 256 KB。"
        return (text, true)
    }

    private static func limited(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        return String(text.prefix(limit / 2)) + "\n\n… 内容较大，已截断显示。"
    }

    private static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func isLikelyText(_ url: URL) -> Bool {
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

    private static func hasSQLiteHeader(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 16)) ?? Data()
        return data.starts(with: Data("SQLite format 3".utf8))
    }

    private static func hasBinaryPlistHeader(_ url: URL) -> Bool {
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
                SLSharePresenter.present(SLShareItem(exported) {
                    SLShareExport.clean(exported)
                })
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

// MARK: - 视频播放

/// 视频（mp4 / mov / m4v）仍用系统播放器；纯音频与微信语音走 SLAudioPlayerCard。
/// 持有稳定的 AVPlayer，避免视图重建导致播放中断。
private struct VideoPreviewView: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea(edges: .bottom)
            } else {
                ProgressView("正在加载…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            let p = AVPlayer(url: url)
            await MainActor.run { player = p }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

// MARK: - 文件信息

struct SLFileInfoView: View {
    let entry: SLFileEntry
    /// 权限被修改后回调，让上层刷新列表里的权限显示。
    var onPermissionChanged: (() -> Void)? = nil
    /// 从「修改权限」入口进来时自动弹出编辑器，省一次点击。
    var autoOpenPermission = false

    @Environment(\.dismiss) private var dismiss
    @State private var hash: String?
    @State private var folderSize: Int64?
    @State private var showPermissionEditor = false
    /// 修改后的权限覆盖值；nil 时读磁盘真实值。
    @State private var permissionOverride: String?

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
                    if let shown = permissionOverride ?? permissions {
                        Button {
                            showPermissionEditor = true
                        } label: {
                            HStack {
                                LabeledContent("权限", value: shown)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.quaternary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    if entry.isDirectory {
                        Text("文件夹大小包含所有子目录，文件较多时需要几秒。点权限可修改。")
                    } else {
                        Text("点权限可修改。部分系统保护的路径不允许修改。")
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
            .sheet(isPresented: $showPermissionEditor) {
                SLPermissionEditView(entry: entry) { newValue in
                    permissionOverride = newValue
                    onPermissionChanged?()
                }
            }
            .task {
                // 等本层信息面板呈现事务结束后再弹编辑器，避免连续 present。
                if autoOpenPermission {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    showPermissionEditor = true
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

/// 权限编辑卡片：常用预设 + 自定义八进制输入。
/// 只改当前文件/目录本身的 permission bits，不递归、不改子项。
struct SLPermissionEditView: View {
    let entry: SLFileEntry
    let onSaved: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var errorText: String?
    @State private var saved = false

    /// rwx 三位一组。常规预设之外，补齐 6 开头（rw- 可读写）与 5 开头（r-x 可读执行）两组，
    /// 便于快速设置无需执行权限的文件/目录，或只读可执行的内容。
    private var presets: [(mode: Int, label: String)] {
        if entry.isDirectory {
            return [(0o755, "755 默认"), (0o700, "700 私有"),
                    (0o750, "750 群组可读"), (0o777, "777 全开放"),
                    (0o666, "666 全读写"), (0o660, "660 群组读写"), (0o600, "600 私有读写"),
                    (0o555, "555 全读执行"), (0o550, "550 群组读执行"), (0o500, "500 私有读执行")]
        }
        return [(0o644, "644 默认"), (0o755, "755 可执行"),
                (0o640, "640 群组可读"),
                (0o666, "666 全读写"), (0o660, "660 群组读写"), (0o600, "600 私有读写"),
                (0o555, "555 全读执行"), (0o550, "550 群组读执行"), (0o500, "500 私有读执行")]
    }

    /// 把权限值转成固定 3 位的八进制文本（755）。
    private static func octal(_ mode: Int) -> String {
        String(format: "%03o", mode)
    }

    init(entry: SLFileEntry, onSaved: @escaping (String) -> Void) {
        self.entry = entry
        self.onSaved = onSaved
        var current: NSNumber?
        if let attributes = try? FileManager.default.attributesOfItem(atPath: entry.url.path) {
            current = attributes[.posixPermissions] as? NSNumber
        }
        // 读不到当前权限时按类型给合理默认值：目录 755、文件 644。
        let fallback = entry.isDirectory ? "755" : "644"
        _draft = State(initialValue: current.map { String(format: "%03o", $0.intValue) } ?? fallback)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(entry.name)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(entry.url.path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                } header: {
                    Text("目标")
                }

                Section {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        ForEach(presets, id: \.mode) { preset in
                            let octal = Self.octal(preset.mode)
                            Button {
                                draft = octal
                                errorText = nil
                            } label: {
                                Text(preset.label)
                                    .font(.system(size: 12))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(
                                        draft == octal
                                            ? SLTheme.accent.opacity(0.16)
                                            : Color.secondary.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(draft == octal ? SLTheme.accent : .primary)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("常用权限")
                }

                Section {
                    TextField("八进制，如 755", text: $draft)
                        .keyboardType(.numberPad)
                        .font(.system(size: 14, design: .monospaced))
                        .onChange(of: draft) { _, _ in errorText = nil }
                    Text("格式：属主 / 群组 / 其他 各三位（读 4、写 2、执行 1）。")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    if let errorText {
                        Text(errorText)
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("自定义")
                }

                Section {
                    Button("保存权限") { save() }
                        .fontWeight(.semibold)
                        .disabled(saved)
                }
            }
            .navigationTitle("修改权限")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func save() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 4,
              trimmed.allSatisfy({ $0 >= "0" && $0 <= "7" }),
              let mode = Int(trimmed, radix: 8), mode <= 0o7777 else {
            errorText = "请输入 0~7 组成的八进制权限（如 755）。"
            return
        }
        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: mode)],
                ofItemAtPath: entry.url.path
            )
            saved = true
            let text = String(format: "%03o", mode)
            onSaved(text)
            dismiss()
        } catch {
            errorText = "修改失败：\(error.localizedDescription)"
            saved = false
        }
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
