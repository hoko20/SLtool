import SwiftUI
import UIKit
import AVKit
import AVFoundation
import Combine
import PhotosUI
import UniformTypeIdentifiers

/// 音频转换：
/// - 转语音：mp3 / mp4 / m4a 等 → NB / WB / aud(SILK v3) / M4A
/// - 转可播放：微信语音 .aud / .amr → WAV（复用文件查看器的解码器）
///
/// 转换在后台进行，结果落磁盘缓存；列表只持有路径与显示名，不持有音频数据。
/// 列表持久化到 UserDefaults，退出 App 不会自动清理；只在缓存清理页或这里主动清空。
struct AudioConvertView: View {
    @State private var mode: ToolMode = .toVoice
    @State private var outputFormat: SLMediaConverter.OutputFormat = .aud
    @State private var results: [ConvertEntry] = []
    @State private var sourceURL: URL?
    @State private var sourcePath = ""
    @State private var showImporter = false
    @State private var photoItem: PhotosPickerItem?
    @State private var busy = false
    @State private var notice: String?
    @State private var showShare = false
    @State private var shareItems: [URL] = []
    @State private var playing: ConvertEntry?
    @State private var renaming: ConvertEntry?
    @State private var nameDraft = ""
    @State private var showClearConfirm = false

    private enum ToolMode: String, CaseIterable {
        case toVoice = "转语音"
        case toPlayable = "转可播放"
    }

    private struct ConvertEntry: Codable, Identifiable, Hashable {
        let id: UUID
        var title: String
        let subtitle: String
        let path: String
        let date: Date

        var url: URL { URL(fileURLWithPath: path) }
        var dateText: String {
            let formatter = DateFormatter()
            formatter.dateFormat = "MM-dd HH:mm:ss"
            return formatter.string(from: date)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                introCard

                Picker("", selection: $mode) {
                    ForEach(ToolMode.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                sourceCard

                if mode == .toVoice {
                    formatCard
                }

                Button {
                    start()
                } label: {
                    HStack(spacing: 8) {
                        if busy {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text(busy ? "正在转换…" : "开始转换")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(busy ? Color.secondary : SLTheme.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(SLTheme.accent.opacity(busy ? 0.05 : 0.12),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(busy || sourceURL == nil)

                if let notice {
                    Text(notice)
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !results.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("输出文件 · 共 \(results.count) 个")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Button {
                                showClearConfirm = true
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "trash")
                                    Text("清空")
                                }
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(SLTheme.danger)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(SLTheme.danger.opacity(0.10), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        LazyVStack(spacing: 10) {
                            ForEach(results) { entry in
                                resultRow(entry)
                            }
                        }

                        Button {
                            shareAll()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "square.and.arrow.up")
                                Text("分享全部")
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(SLTheme.accent.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer(minLength: 40)
            }
            .padding(16)
        }
        .background(SLTheme.background)
        .navigationTitle("音频转换")
        .navigationBarTitleDisplayMode(.inline)
        .task { results = Self.loadEntries() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.audio, .movie],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let first = urls.first { setSource(first) }
            case .failure:
                notice = "没有选择文件"
            }
        }
        .sheet(isPresented: $showShare, onDismiss: {
            SLShareExport.clean(shareItems)
            shareItems = []
        }) {
            SLShareSheet(items: shareItems)
        }
        .sheet(item: $playing) { entry in
            NavigationStack {
                AudioConvertPlayer(fileURL: entry.url, title: entry.title)
            }
        }
        .task(id: photoItem) {
            await loadPhoto()
        }
        .alert("重命名显示名称", isPresented: Binding(get: { renaming != nil },
                                                  set: { if !$0 { renaming = nil } })) {
            TextField("名称", text: $nameDraft)
            Button("保存") {
                if let entry = renaming,
                   let index = results.firstIndex(where: { $0.id == entry.id }) {
                    let name = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty {
                        results[index].title = name
                        Self.saveEntries(results)
                    }
                }
                renaming = nil
            }
            Button("取消", role: .cancel) { renaming = nil }
        } message: {
            Text("只改列表里的显示名称，不修改磁盘上的文件名。")
        }
        .alert("清空输出文件？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空全部", role: .destructive) { clearAll() }
        } message: {
            Text("会删除列表中全部 \(results.count) 个转换结果文件，并清理音频转换缓存。这个操作不可撤销。")
        }
    }

    // MARK: - UI

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                Text("音频转换")
                    .font(.system(size: 15, weight: .semibold))
            }
            Text("把 mp3 / mp4 等音频转成 SILK 语音或 M4A；也可以把微信语音 .aud / .amr 转成可播放 WAV。转换在后台进行，结果缓存复用。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("源文件")
                .font(.system(size: 13, weight: .semibold))

            HStack(spacing: 10) {
                Button {
                    showImporter = true
                } label: {
                    sourceButton("文件夹", "folder")
                }
                .buttonStyle(.plain)

                PhotosPicker(selection: $photoItem, matching: .videos) {
                    sourceButton("相册", "photo")
                }
                .buttonStyle(.plain)

                Button {
                    pastePath()
                } label: {
                    sourceButton("粘贴路径", "doc.on.clipboard")
                }
                .buttonStyle(.plain)
            }

            Text(sourcePath.isEmpty
                 ? (mode == .toVoice ? "mp3 / mp4 · 路径，或点上方按钮选择" : ".aud / .amr 路径，或点上方按钮选择")
                 : sourcePath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(sourcePath.isEmpty ? Color.secondary.opacity(0.6) : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(SLTheme.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func sourceButton(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
            Text(title)
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(SLTheme.accent)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(SLTheme.accent.opacity(0.10), in: Capsule())
    }

    private var formatCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("输出格式")
                .font(.system(size: 13, weight: .semibold))

            HStack(spacing: 8) {
                ForEach(SLMediaConverter.OutputFormat.allCases) { format in
                    Button {
                        outputFormat = format
                    } label: {
                        Text(format.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(outputFormat == format ? SLTheme.accent : Color.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(outputFormat == format
                                        ? SLTheme.accent.opacity(0.14)
                                        : SLTheme.card.opacity(0.7),
                                        in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(outputFormat.detail)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func resultRow(_ entry: ConvertEntry) -> some View {
        // 自定义左滑：ScrollView + LazyVStack 里的系统 swipeActions 在真机上
        // 经常不响应，只有长按菜单可靠。这里用 DragGesture 自己实现，
        // 左滑露出「重命名 / 删除」，同时保留长按菜单。
        AudioSwipeRow(
            onRename: {
                nameDraft = entry.title
                renaming = entry
            },
            onDelete: {
                delete(entry)
            }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(SLTheme.accent.opacity(0.12))
                        Image(systemName: "waveform")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                    }
                    .frame(width: 38, height: 38)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.title)
                            .font(.system(size: 13, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Text("\(entry.dateText) · \(entry.subtitle)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 6)

                    Button {
                        playing = entry
                    } label: {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(SLTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("试听")
                }

                // 路径完整显示：不截断、可长按选择复制。
                Text(entry.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(SLTheme.background.opacity(0.7),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .padding(12)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contextMenu {
                Button {
                    playing = entry
                } label: {
                    Label("试听", systemImage: "play.circle")
                }
                Button {
                    share([entry.url])
                } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                Button {
                    nameDraft = entry.title
                    renaming = entry
                } label: {
                    Label("重命名显示", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    delete(entry)
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
    }

    // MARK: - 持久化

    private static let entriesKey = "sl.audioconvert.entries.v1"

    private static func loadEntries() -> [ConvertEntry] {
        guard let data = UserDefaults.standard.data(forKey: entriesKey),
              let list = try? JSONDecoder().decode([ConvertEntry].self, from: data) else { return [] }
        // 缓存目录被系统清掉时，自动隐藏失效记录，不把坏链接留在列表里。
        return list.filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { $0.date > $1.date }
    }

    private static func saveEntries(_ list: [ConvertEntry]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: entriesKey)
    }

    /// 缓存清理页清掉音频转换缓存时，同步移除列表记录，避免留下失效文件。
    static func clearPersistedEntries() {
        UserDefaults.standard.removeObject(forKey: entriesKey)
    }

    // MARK: - Actions

    private func setSource(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let supported = mode == .toVoice
            ? SLMediaConverter.isSupportedSource(url)
            : SLVoiceConverter.isVoiceFile(url)
        guard supported else {
            notice = mode == .toVoice
                ? "请选择 mp3 / mp4 / m4a / wav 等音频文件"
                : "请选择 .aud / .amr / .slk 语音文件"
            return
        }
        notice = nil
        sourceURL = url
        sourcePath = url.path
    }

    private func pastePath() {
        guard var text = UIPasteboard.general.string?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            notice = "剪贴板里没有路径"
            return
        }
        let url: URL
        if text.hasPrefix("file://"), let parsed = URL(string: text) {
            url = parsed
        } else {
            if text.hasPrefix("'") && text.hasSuffix("'") {
                text = String(text.dropFirst().dropLast())
            }
            url = URL(fileURLWithPath: text)
        }
        setSource(url)
    }

    private func loadPhoto() async {
        guard let photoItem else { return }
        do {
            guard let data = try await photoItem.loadTransferable(type: Data.self) else { return }
            let ext = photoItem.supportedContentTypes.first?.preferredFilenameExtension ?? "m4a"
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("SLPhoto-\(UUID().uuidString).\(ext)")
            try data.write(to: temp)
            await MainActor.run { setSource(temp) }
        } catch {
            await MainActor.run { notice = "读取相册文件失败：\(error.localizedDescription)" }
        }
    }

    private func start() {
        guard let source = sourceURL else {
            notice = "请先选择源文件"
            return
        }
        busy = true
        notice = nil

        Task {
            do {
                let entry: ConvertEntry
                switch mode {
                case .toVoice:
                    let converted = try await SLMediaConverter.convert(source: source,
                                                                        format: outputFormat)
                    entry = ConvertEntry(id: UUID(),
                                         title: converted.url.lastPathComponent,
                                         subtitle: "\(converted.format.title) · \(converted.durationText) · \(converted.sizeText)",
                                         path: converted.url.path,
                                         date: Date())
                case .toPlayable:
                    let result = await SLVoiceConverter.convert(source)
                    switch result {
                    case .success(let converted):
                        let fileBytes = (try? converted.wavURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        let pcmBytes = max(0, fileBytes - 44)
                        let seconds = Double(pcmBytes) / (Double(converted.sampleRate) * 2.0)
                        entry = ConvertEntry(id: UUID(),
                                             title: converted.wavURL.lastPathComponent,
                                             subtitle: "WAV · \(String(format: "%.1f 秒", seconds)) · \(converted.sampleRate / 1000) kHz",
                                             path: converted.wavURL.path,
                                             date: Date())
                    case .failure(let error):
                        throw error
                    }
                }
                await MainActor.run {
                    // 最新转换排在第一个。
                    results.insert(entry, at: 0)
                    Self.saveEntries(results)
                    busy = false
                }
            } catch {
                await MainActor.run {
                    notice = error.localizedDescription
                    busy = false
                }
            }
        }
    }

    private func share(_ urls: [URL]) {
        let exported = SLShareExport.prepare(urls)
        guard !exported.isEmpty else {
            notice = "导出失败，无法分享"
            return
        }
        shareItems = exported
        showShare = true
    }

    private func shareAll() {
        share(results.map { $0.url })
    }

    private func delete(_ entry: ConvertEntry) {
        guard let index = results.firstIndex(where: { $0.id == entry.id }) else { return }
        results.remove(at: index)
        Self.saveEntries(results)
        if playing?.id == entry.id { playing = nil }
        Self.removeCachedFile(entry.url)
    }

    private func clearAll() {
        for entry in results { Self.removeCachedFile(entry.url) }
        playing = nil
        results = []
        Self.saveEntries(results)
        SLMediaConverter.clearCache()
        SLVoiceConverter.clearCache()
    }

    /// 只删除自己创建的转换缓存，绝不碰用户源文件。
    private static func removeCachedFile(_ url: URL) {
        let path = url.path
        guard path.contains("SLMediaConvertCache") || path.contains("SLVoiceCache") else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// 音频转换结果试听页：与共享文件查看器使用同一张播放卡片，左上角补一个分享入口。
private struct AudioConvertPlayer: View {
    let fileURL: URL
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var showShare = false
    @State private var shareItems: [URL] = []

    var body: some View {
        VStack(spacing: 16) {
            SLAudioPlayerCard(url: fileURL)

            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .navigationTitle("试听")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                HStack(spacing: 12) {
                    Button("完成") { dismiss() }
                    Button {
                        let exported = SLShareExport.prepare([fileURL])
                        guard !exported.isEmpty else { return }
                        shareItems = exported
                        showShare = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("分享文件")
                }
            }
        }
        .sheet(isPresented: $showShare, onDismiss: {
            SLShareExport.clean(shareItems)
            shareItems = []
        }) {
            SLShareSheet(items: shareItems)
        }
    }
}

/// 自定义左滑行：左滑露出「重命名 / 删除」两个按钮，点按后自动复位。
/// 只在水平位移占优时接管手势，纵向滑动仍交给外层 ScrollView。
private struct AudioSwipeRow<Content: View>: View {
    let onRename: () -> Void
    let onDelete: () -> Void
    let content: Content

    @State private var offset: CGFloat = 0
    private let actionWidth: CGFloat = 148

    init(onRename: @escaping () -> Void,
         onDelete: @escaping () -> Void,
         @ViewBuilder content: () -> Content) {
        self.onRename = onRename
        self.onDelete = onDelete
        self.content = content()
    }

    var body: some View {
        ZStack {
            // 操作层：两个按钮并排，最右是删除（ destructive 色），左边是重命名。
            HStack(spacing: 0) {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { offset = 0 }
                    onRename()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "pencil")
                            .font(.system(size: 17, weight: .semibold))
                        Text("重命名")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 74)
                    .frame(maxHeight: .infinity)
                    .background(SLTheme.accent)
                }
                .buttonStyle(.plain)

                Button(role: .destructive) {
                    withAnimation(.easeOut(duration: 0.2)) { offset = 0 }
                    onDelete()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.system(size: 17, weight: .semibold))
                        Text("删除")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 74)
                    .frame(maxHeight: .infinity)
                    .background(SLTheme.danger)
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            // 前景内容：跟随手势水平位移。
            content
                .offset(x: offset)
                .gesture(
                    DragGesture(minimumDistance: 16)
                        .onChanged { value in
                            // 纵向滑动不接管，避免和列表滚动打架。
                            guard abs(value.translation.width) > abs(value.translation.height) else { return }
                            let t = value.translation.width
                            if t < 0 {
                                offset = max(-actionWidth, t)
                            } else if offset < 0 {
                                offset = min(0, offset + t)
                            }
                        }
                        .onEnded { _ in
                            withAnimation(.easeOut(duration: 0.2)) {
                                offset = offset < -actionWidth / 2 ? -actionWidth : 0
                            }
                        }
                )
        }
        .clipped()
    }
}
