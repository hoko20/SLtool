import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// WQtool「替换文件」功能的本地实现：
/// 选一个目标目录（*.aud_tmp），再选一个源音频（.aud / .amr，可来自沙盒目录或导入包），
/// 确认后用目标自己的文件名覆盖内容，原文件自动备份。
struct ReplaceFileView: View {
    @StateObject private var model = ReplaceFileModel()

    @State private var pickTarget = false
    @State private var pickSource = false
    @State private var showImporter = false
    @State private var confirmReplace = false
    @State private var manualPath = ""
    @State private var sourceMode: SourceMode = .directory
    @AppStorage("replacefile.intro.expanded") private var introExpanded = false
    @State private var showAllLogs = false
    @State private var previewSource = false
    @State private var confirmClearVoiceCache = false

    private enum SourceMode: String, CaseIterable, Identifiable {
        case directory = "沙盒目录"
        case imported = "导入文件"
        var id: String { rawValue }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                introCard
                targetSection
                sourceSection
                actionSection

                if model.busy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(model.busyText)
                            .font(.system(size: 12))
                            .foregroundStyle(WQPalette.secondary)
                    }
                }

                Spacer(minLength: hasSelection ? 168 : 80)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
        }
        .background(WQPalette.background)
        .navigationTitle("语音转发")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    confirmClearVoiceCache = true
                } label: {
                    Image(systemName: "trash.circle")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(WQPalette.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空语音解码缓存")
            }
        }
        .overlay(alignment: .bottom) {
            if hasSelection {
                replaceDock
                    .padding(.horizontal, 18)
                    .padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: hasSelection)
        .sheet(isPresented: $pickTarget) {
            ReplaceDirectoryPicker(title: "选择目标目录", initialPath: model.targetDir) { path, title in
                model.setTargetDirectory(path: path, title: title)
            }
        }
        .sheet(isPresented: $pickSource) {
            ReplaceDirectoryPicker(title: "选择源目录", initialPath: model.sourceDir) { path, title in
                model.setSourceDirectory(path: path, title: title)
            }
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                sourceMode = .imported
                model.importFiles(urls)
            case .failure(let error):
                model.errorText = error.localizedDescription
            }
        }
        .onAppear { model.refreshImported() }
        .sheet(isPresented: $confirmReplace) {
            if let source = model.selectedSourceFile,
               let target = model.selectedTargetFile {
                ReplaceConfirmSheet(source: source, target: target) {
                    confirmReplace = false
                    model.replace()
                }
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
            }
        }
        .sheet(isPresented: $previewSource) {
            if let source = model.selectedSourceFile {
                NavigationStack {
                    SourcePreviewSheet(file: source) { previewSource = false }
                }
            }
        }
        .alert("清空语音解码缓存？", isPresented: $confirmClearVoiceCache) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                SLVoiceConverter.clearCache()
                model.notice = "已清空语音解码缓存，下次试听会重新解码"
            }
        } message: {
            Text("将清空试听 .aud / .amr 时解码生成的 WAV 缓存（音频转换、文件查看器、语音转发共用）。删除后再次试听会重新解码，源文件不受影响。")
        }
    }

    private var hasSelection: Bool {
        model.selectedTargetFile != nil || model.selectedSourceFile != nil
    }

    private var logRows: [String] {
        showAllLogs ? model.importLog : Array(model.importLog.prefix(3))
    }

    // MARK: - 说明

    private var introCard: some View {
        ReplaceCard(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { introExpanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                        Text("用 .aud / .amr 覆盖 .aud_tmp")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(WQPalette.ink)
                        Spacer(minLength: 4)
                        Text(introExpanded ? "收起" : "说明")
                            .font(.system(size: 11))
                            .foregroundStyle(WQPalette.secondary)
                        Image(systemName: introExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(WQPalette.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if introExpanded {
                    Text("① 选目标目录（可浏览 App 容器或已收藏目录），只列 *.aud_tmp   ② 选源音频（沙盒目录 / 导入单文件或 zip / ipa）   ③ 确认后只替换内容，目标文件名保持原样。原文件会自动备份。")
                        .font(.system(size: 12))
                        .foregroundStyle(WQPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 目标

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ReplaceSectionLabel(text: "① 目标 .aud_tmp")

            ReplaceCard(radius: 20, padding: 0) {
                VStack(spacing: 0) {
                    Button { pickTarget = true } label: {
                        directoryRow(icon: "folder.badge.minus",
                                     title: model.targetDir == nil ? "选择目标目录" : model.targetDirTitle,
                                     subtitle: model.targetDir ?? "可浏览任意 App 容器或已收藏目录")
                    }
                    .buttonStyle(.plain)

                    if model.targetDir != nil {
                        ReplaceSeparator().padding(.leading, 16)

                        HStack(spacing: 12) {
                            Toggle(isOn: Binding(get: { model.targetRecursive },
                                                 set: { _ in model.toggleTargetRecursive() })) {
                                Text("包含子目录")
                                    .font(.system(size: 13))
                                    .foregroundStyle(WQPalette.ink)
                            }
                            .tint(SLTheme.accent)

                            Spacer(minLength: 4)
                            Text("\(model.targets.count)")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(WQPalette.secondary)

                            Button {
                                UIPasteboard.general.string = model.targetDir ?? ""
                                model.notice = "路径已复制"
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(SLTheme.accent)
                            }
                            .buttonStyle(.plain)

                            Button { model.loadTargets() } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(SLTheme.accent)
                            }
                            .buttonStyle(.plain)
                            .disabled(model.busy)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)

                        ReplaceSeparator().padding(.leading, 16)

                        if model.targets.isEmpty {
                            emptyHint("这个目录里没有 .aud_tmp 文件。换一个目录，或打开「包含子目录」。")
                        } else {
                            ReplaceFileList(files: model.targets,
                                            selected: model.selectedTarget,
                                            badge: { _ in nil }) { file in
                                model.selectedTarget = file.path
                                model.result = nil
                                model.errorText = nil
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
    }

    // MARK: - 源

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ReplaceSectionLabel(text: "② 源文件 .aud / .amr")

            Picker("来源", selection: $sourceMode) {
                ForEach(SourceMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            if sourceMode == .directory {
                directorySourceCard
            } else {
                importedSourceCard
            }
        }
    }

    private var directorySourceCard: some View {
        ReplaceCard(radius: 20, padding: 0) {
            VStack(spacing: 0) {
                Button { pickSource = true } label: {
                    directoryRow(icon: "folder",
                                 title: model.sourceDir == nil ? "选择源目录" : model.sourceDirTitle,
                                 subtitle: model.sourceDir ?? "只显示 .aud / .amr 文件")
                }
                .buttonStyle(.plain)

                ReplaceSeparator().padding(.leading, 16)

                HStack(spacing: 8) {
                    TextField("或粘贴绝对路径", text: $manualPath)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(WQPalette.ink)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .padding(9)
                        .background(WQPalette.placeholder, in: RoundedRectangle(cornerRadius: 10))

                    Button {
                        let path = manualPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard path.hasPrefix("/"), path.count > 1 else {
                            model.errorText = "请输入以 / 开头的绝对路径"
                            return
                        }
                        model.errorText = nil
                        model.setSourceDirectory(path: path, title: "")
                    } label: {
                        Text("加载")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WQPalette.ink)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(WQPalette.selected, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if model.sourceDir != nil {
                    ReplaceSeparator().padding(.leading, 16)

                    HStack(spacing: 12) {
                        Toggle(isOn: Binding(get: { model.recursive },
                                             set: { _ in model.toggleRecursive() })) {
                            Text("包含子目录")
                                .font(.system(size: 13))
                                .foregroundStyle(WQPalette.ink)
                        }
                        .tint(SLTheme.accent)

                        Spacer(minLength: 4)
                        Text("\(model.sources.count)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WQPalette.secondary)

                        Button { model.loadSources() } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(SLTheme.accent)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.busy)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                    ReplaceSeparator().padding(.leading, 16)

                    if model.sources.isEmpty {
                        emptyHint("这个目录里没有 .aud / .amr 文件。试试「包含子目录」或换个目录。")
                    } else {
                        ReplaceFileList(files: model.sources,
                                        selected: model.selectedSource,
                                        badge: { file in model.recursive ? file.relative : nil }) { file in
                            model.selectedSource = file.path
                            model.result = nil
                            model.errorText = nil
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private var importedSourceCard: some View {
        ReplaceCard(radius: 20, padding: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button { showImporter = true } label: {
                        replacePill("导入文件 / 压缩包", "square.and.arrow.down")
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy)

                    Button { model.refreshImported() } label: {
                        replacePill("刷新", "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy)

                    Spacer(minLength: 4)

                    if !model.imported.isEmpty {
                        Button { model.clearImported() } label: {
                            replacePill("清空", "trash", tone: WQPalette.danger)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.busy)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                ReplaceSeparator().padding(.leading, 16)

                if model.imported.isEmpty {
                    emptyHint("还没有导入。可选 .aud / .amr 单文件，也可选 zip / ipa 包，包内音频会自动解出。")
                } else {
                    ReplaceFileList(files: model.imported,
                                    selected: model.selectedSource,
                                    badge: { $0.origin }) { file in
                        model.selectedSource = file.path
                        model.result = nil
                        model.errorText = nil
                    }
                }

                if !model.importLog.isEmpty {
                    ReplaceSeparator().padding(.leading, 16)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(logRows.indices, id: \.self) { index in
                            Text(logRows[index])
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(WQPalette.secondary)
                                .lineLimit(2)
                        }
                        if model.importLog.count > 3 {
                            Button { showAllLogs.toggle() } label: {
                                Text(showAllLogs ? "收起" : "更多 \(model.importLog.count - 3) 条")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(WQPalette.ink)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    // MARK: - 操作

    private var actionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ReplaceSectionLabel(text: "③ 确认覆盖")

            ReplaceCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 8) {
                        summaryRow("源", model.selectedSourceFile)
                        if model.selectedSourceFile != nil {
                            Button {
                                previewSource = true
                            } label: {
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 26))
                                    .foregroundStyle(SLTheme.accent)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("试听源语音")
                        }
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(WQPalette.tertiary)
                        Text("以目标文件名写入，仅替换内容")
                            .font(.system(size: 11))
                            .foregroundStyle(WQPalette.tertiary)
                    }
                    .padding(.leading, 38)
                    summaryRow("目标", model.selectedTargetFile)

                    ReplaceSeparator()

                    Button { confirmReplace = true } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 15, weight: .semibold))
                            Text("覆盖文件")
                                .font(.system(size: 16, weight: .semibold))
                            Spacer(minLength: 0)
                            Text(model.canReplace ? "就绪" : "待选择")
                                .font(.system(size: 12))
                                .opacity(0.65)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 15)
                        .frame(maxWidth: .infinity)
                        .background(WQPalette.ink, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canReplace)
                    .opacity(model.canReplace ? 1 : 0.38)
                }
            }

            if let error = model.errorText {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(WQPalette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let result = model.result {
                resultCard(result)
            }
            if let notice = model.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(WQPalette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("覆盖走 wq_write_from_file：先备份目标，再截断并流式写入，目标路径、文件名和 inode 都不变。")
                .font(.system(size: 11))
                .foregroundStyle(WQPalette.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var replaceDock: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.selectedTargetFile?.name ?? "未选择目标")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(model.selectedTargetFile == nil ? WQPalette.tertiary : WQPalette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(model.selectedSourceFile.map { "← " + $0.name } ?? "未选择源")
                    .font(.system(size: 10))
                    .foregroundStyle(model.selectedSourceFile == nil ? WQPalette.tertiary : WQPalette.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Button { confirmReplace = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 13, weight: .semibold))
                    Text("覆盖")
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(WQPalette.ink, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!model.canReplace)
            .opacity(model.canReplace ? 1 : 0.32)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.55), lineWidth: 0.5))
        .shadow(color: Color.black.opacity(0.16), radius: 18, x: 0, y: 6)
    }

    // MARK: - 小组件

    private func directoryRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(WQPalette.placeholder)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WQPalette.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(WQPalette.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WQPalette.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }

    private func summaryRow(_ label: String, _ file: ReplaceMediaFile?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(WQPalette.secondary)
                .frame(width: 28, alignment: .leading)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                if let file {
                    Text(file.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WQPalette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(file.sizeText) · \(file.origin)")
                        .font(.system(size: 11))
                        .foregroundStyle(WQPalette.secondary)
                        .lineLimit(1)
                } else {
                    Text("未选择")
                        .font(.system(size: 13))
                        .foregroundStyle(WQPalette.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func emptyHint(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 14))
                .foregroundStyle(WQPalette.tertiary)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(WQPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    private func replacePill(_ title: String, _ system: String, tone: Color = SLTheme.accent) -> some View {
        HStack(spacing: 6) {
            Image(systemName: system).font(.system(size: 12, weight: .semibold))
            Text(title).font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(tone)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(WQPalette.placeholder, in: Capsule())
    }

    private func resultCard(_ result: ReplaceFileModel.ReplaceResult) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: result.ok ? "checkmark.seal" : "exclamationmark.triangle")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(result.ok ? SLTheme.accent : WQPalette.danger)
            VStack(alignment: .leading, spacing: 4) {
                Text(result.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WQPalette.ink)
                Text(result.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(WQPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background((result.ok ? WQPalette.ink : WQPalette.danger).opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - 通用小组件

private struct ReplaceSectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(WQPalette.secondary)
            .padding(.horizontal, 2)
    }
}

private struct ReplaceCard<Content: View>: View {
    var radius: CGFloat = 18
    var padding: CGFloat = 14
    let content: Content

    init(radius: CGFloat = 18, padding: CGFloat = 14, @ViewBuilder content: () -> Content) {
        self.radius = radius
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WQPalette.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .shadow(color: Color.black.opacity(0.025), radius: 10, x: 0, y: 3)
    }
}

private struct ReplaceSeparator: View {
    var body: some View {
        Rectangle().fill(WQPalette.separator).frame(height: 0.5)
    }
}

// MARK: - 高度受限的可搜索文件列表

private struct ReplaceFileList: View {
    let files: [ReplaceMediaFile]
    let selected: String?
    var badge: (ReplaceMediaFile) -> String?
    let onPick: (ReplaceMediaFile) -> Void

    @State private var expanded = false
    @State private var showSearch = false
    @State private var query = ""

    private let rowHeight: CGFloat = 50
    private let collapsedRows = 4

    private var filtered: [ReplaceMediaFile] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return files }
        return files.filter {
            $0.name.localizedCaseInsensitiveContains(text) ||
            $0.relative.localizedCaseInsensitiveContains(text)
        }
    }

    private var listHeight: CGFloat {
        expanded ? 420 : min(CGFloat(filtered.count) * rowHeight, CGFloat(collapsedRows) * rowHeight)
    }

    var body: some View {
        VStack(spacing: 0) {
            if files.count > collapsedRows {
                HStack(spacing: 10) {
                    Text(filtered.count == files.count
                         ? "按最新时间 · 共 \(files.count) 个"
                         : "匹配 \(filtered.count) / \(files.count) 个")
                        .font(.system(size: 11))
                        .foregroundStyle(WQPalette.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showSearch.toggle()
                            if !showSearch { query = "" }
                        }
                    } label: {
                        Image(systemName: showSearch ? "magnifyingglass.circle.fill" : "magnifyingglass")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(showSearch ? WQPalette.ink : WQPalette.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text(expanded ? "收起" : "展开全部")
                                .font(.system(size: 11, weight: .medium))
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundStyle(WQPalette.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(WQPalette.placeholder, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            if showSearch {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WQPalette.tertiary)
                    TextField("按文件名筛选", text: $query)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(WQPalette.ink)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(WQPalette.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(WQPalette.placeholder, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            if filtered.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(WQPalette.tertiary)
                    Text("没有匹配「\(query)」的文件")
                        .font(.system(size: 12))
                        .foregroundStyle(WQPalette.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 15)
            } else {
                ScrollView(.vertical, showsIndicators: expanded) {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered.indices, id: \.self) { index in
                            if index > 0 { ReplaceSeparator().padding(.leading, 16) }
                            ReplacePickRow(file: filtered[index],
                                           selected: selected == filtered[index].path,
                                           badge: badge(filtered[index])) {
                                onPick(filtered[index])
                            }
                        }
                    }
                }
                .frame(height: listHeight)
                .scrollBounceBehavior(.basedOnSize)
                .clipped()
            }
        }
    }
}

private struct ReplacePickRow: View {
    let file: ReplaceMediaFile
    let selected: Bool
    var badge: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 17))
                    .foregroundStyle(selected ? SLTheme.accent : WQPalette.tertiary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(WQPalette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 5) {
                        Text(file.sizeText)
                        if !file.dateText.isEmpty {
                            Text("·")
                            Text(file.dateText)
                        }
                        if let badge, !badge.isEmpty, badge != file.name {
                            Text("·")
                            Text(badge)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(WQPalette.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(SLTheme.accent)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 确认弹窗

private struct ReplaceConfirmSheet: View {
    let source: ReplaceMediaFile
    let target: ReplaceMediaFile
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WQPalette.ink)
                Text("确认覆盖这个文件？")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(WQPalette.ink)
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 10) {
                fileLine("源", source, strong: false)
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(WQPalette.tertiary)
                    Text("以目标文件名写入，仅替换内容")
                        .font(.system(size: 11))
                        .foregroundStyle(WQPalette.tertiary)
                }
                .padding(.leading, 30)
                fileLine("目标", target, strong: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WQPalette.placeholder.opacity(0.6),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Text("原文件会自动备份；目标路径、文件名和 inode 都不变。")
                .font(.system(size: 11))
                .foregroundStyle(WQPalette.secondary)

            Button {
                dismiss()
                onConfirm()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 15, weight: .semibold))
                    Text("覆盖 \(target.name)")
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 15)
                .frame(maxWidth: .infinity)
                .background(WQPalette.danger, in: Capsule())
            }
            .buttonStyle(.plain)

            Button("取消") { dismiss() }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WQPalette.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(WQPalette.card)
    }

    private func fileLine(_ label: String, _ file: ReplaceMediaFile, strong: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(WQPalette.secondary)
                .frame(width: 22, alignment: .leading)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(.system(size: 13.5, weight: strong ? .semibold : .medium))
                    .foregroundStyle(WQPalette.ink)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text("\(file.sizeText) · \(file.origin)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(WQPalette.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - 源语音试听

/// 复用共享音频播放卡片试听选中的源 .aud / .amr。
/// SILK 语音经 SLVoiceConverter 解码为 WAV 后播放，与文件查看器、音频转换同一套 UI。
private struct SourcePreviewSheet: View {
    let file: ReplaceMediaFile
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SLAudioPlayerCard(url: URL(fileURLWithPath: file.path), hint: nil)
            Text(file.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .center)
            Spacer(minLength: 0)
        }
        .padding(20)
        .navigationTitle("试听源语音")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("完成") { onClose() }
            }
        }
    }
}
