import SwiftUI
import UIKit

struct LogsView: View {
    @ObservedObject private var logs = LogStore.shared

    private enum Tab: String, CaseIterable {
        case all = "全部"
        case container = "容器报错"
        case files = "日志文件"
    }

    @State private var tab: Tab = .all
    @State private var detail: LogEntry?
    @State private var files: [DiskLogFile] = []
    @State private var fileDetail: DiskLogFile?

    /// 当前 tab 展示的记录。容器报错固定只显示最新 5 条，
    /// 完整历史仍在「全部」里（总量 100 条，日志页不再无限增长）。
    private var shown: [LogEntry] {
        tab == .container ? logs.containerErrors : logs.entries
    }

    private var fileBytes: Int64 {
        files.reduce(0) { $0 + $1.size }
    }

    private var fileSizeText: String {
        ByteCountFormatter.string(fromByteCount: fileBytes, countStyle: .file)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 分类 tab 放在 List 外、紧贴导航栏：之前它是 List 的第一个 Section，
            // insetGrouped 会给首个 Section 顶部留一大段默认空白，看起来 tab 离标题很远。
            Picker("分类", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 8)

            List {
                if tab == .files {
                    fileSection
                } else if shown.isEmpty {
                    emptySection
                } else {
                    entrySection
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
        .background(SLTheme.background)
        .navigationTitle("运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // 不随日志条数禁用：日志页一直在收新记录，按钮反复在灰/强调色之间
                // 切换，看起来就是按钮在"灰色过渡"。这里始终可点，空列表点一下也无副作用。
                Button("清空") { clearCurrent() }
            }
        }
        .sheet(item: $detail) { entry in
            detailView(entry)
        }
        .sheet(item: $fileDetail) { file in
            fileDetailView(file)
        }
        .onAppear(perform: reloadFiles)
        .onChange(of: tab) { value in
            if value == .files { reloadFiles() }
        }
        .refreshable { reloadFiles() }
    }

    // MARK: - 内存日志

    private var emptySection: some View {
        Section {
            SLEmptyState(icon: tab == .container ? "exclamationmark.triangle" : "text.alignleft",
                         title: tab == .container ? "暂无容器报错" : "暂无日志",
                         message: tab == .container
                             ? "容器应用启动失败时会自动记录在这里（最多显示最新 5 条）"
                             : "登录、安装、刷新时会产生记录")
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
        }
    }

    private var entrySection: some View {
        Section {
            ForEach(shown) { entry in
                row(entry)
                    .contentShape(Rectangle())
                    .onTapGesture { detail = entry }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            logs.remove(ids: [entry.id])
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
            }
        } header: {
            HStack {
                Text(tab == .container
                     ? "最近 \(shown.count) 条容器报错"
                     : "最近 \(shown.count) 条")
                Spacer()
                Text("左滑删除 · 点击查看全文")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 磁盘日志文件

    private var fileSection: some View {
        Section {
            if files.isEmpty {
                SLEmptyState(icon: "doc.text",
                             title: "暂无日志文件",
                             message: "容器启动、崩溃或多任务运行时会产生日志")
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            } else {
                ForEach(files) { file in
                    fileRow(file)
                        .contentShape(Rectangle())
                        .onTapGesture { fileDetail = file }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                delete(file)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            }
        } header: {
            HStack {
                Text("共 \(files.count) 个 · \(fileSizeText)")
                Spacer()
                Text("左滑删除 · 点击预览")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text("清空会同时删除宿主与各容器里的日志文件，不影响 App 数据。")
        }
    }

    private func fileRow(_ file: DiskLogFile) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(file.kind.title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(SLTheme.accent.opacity(0.12), in: Capsule())
                Text(file.context)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Text(file.url.lastPathComponent)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(Self.time(file.modified))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func reloadFiles() {
        files = LogStore.diskLogFiles()
    }

    private func delete(_ file: DiskLogFile) {
        try? FileManager.default.removeItem(at: file.url)
        if file.url.standardizedFileURL == LogStore.appLogURL.standardizedFileURL {
            logs.clear()
        }
        reloadFiles()
    }

    private func clearCurrent() {
        if tab == .files {
            LogStore.clearDiskLogs()
            reloadFiles()
        } else {
            logs.clear()
        }
    }

    // MARK: - 详情

    @ViewBuilder
    private func detailView(_ entry: LogEntry) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        Text(entry.level.label)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(color(for: entry.level))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(color(for: entry.level).opacity(0.12), in: Capsule())
                        Text(entry.category.label)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(SLTheme.accent.opacity(0.12), in: Capsule())
                        Text(Self.time(entry.date))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text(entry.text)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .background(SLTheme.background)
            .navigationTitle("日志详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = entry.text
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    @ViewBuilder
    private func fileDetailView(_ file: DiskLogFile) -> some View {
        let text = LogStore.tailText(of: file.url)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        Text(file.kind.title)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(SLTheme.accent.opacity(0.12), in: Capsule())
                        Text(file.context)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(Self.time(file.modified))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text(file.url.path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if text.isEmpty {
                        Text("文件为空或已被清理")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(text)
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
            .background(SLTheme.background)
            .navigationTitle(file.url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = text
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func row(_ entry: LogEntry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(entry.level.label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(color(for: entry.level))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(color(for: entry.level).opacity(0.12), in: Capsule())
                if entry.category == .container {
                    Text("容器")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(SLTheme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(SLTheme.accent.opacity(0.12), in: Capsule())
                }
                Text(Self.time(entry.date))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Text(entry.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                // 容器诊断里带整段启动快照，列表里只露前几行，点开看全文
                .lineLimit(tab == .container ? 5 : nil)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .info: return SLTheme.accent
        case .warn: return SLTheme.warning
        case .error: return SLTheme.danger
        }
    }

    private static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}
