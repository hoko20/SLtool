import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

/// 通用文件浏览器（共享能力）。宿主、工具页都直接复用：传不同的 root 就是不同的文件空间。
/// 目录内就地浏览、面包屑跳转，文件点开统一走 SLFilePreviewView。
struct SLFileBrowserView: View {
    let root: URL
    var title: String = "文件"
    var allowsEditing: Bool = true
    /// 删除时优先移到这个目录；nil 表示直接删除（会二次确认）
    var trash: URL? = nil
    var initialURL: URL?
    /// 打开文件或进入文件夹时回调，工具页用它记录「最近打开」；共享层不依赖具体工具。
    var onOpen: ((URL) -> Void)?
    /// 以 sheet 形式使用时传关闭动作，顶部会显示「完成」。
    var onClose: (() -> Void)?
    /// Hotdog 传 true：长按文件/文件夹可收藏到首页，便于快速定位应用数据路径。
    var enablesFavorite: Bool = false
    /// 目录选择模式：传了就在工具栏显示「选择此目录」，供替换文件等工具复用。
    var onPickDirectory: ((URL) -> Void)?
    /// 文件选择模式：传了就点文件即回调并关闭，供「从本地文件」导入复用。
    var onPickFile: ((URL) -> Void)?
    /// 根目录白名单：仅在 root 层级显示这些名字的文件夹，隐藏其余同级目录与文件（进入子目录后不限制）。
    /// 用于「选择 IPA」入口：只露出工作文件区的三个目录，不暴露证书 / 配置 / 索引等目录。
    var rootFolderWhitelist: Set<String>?

    @State private var currentURL: URL
    @State private var entries: [SLFileEntry] = []
    /// 目录加载代次：切换目录时递增，丢弃旧目录的异步结果。
    @State private var loadGeneration = 0
    @State private var query = ""
    @State private var searchResults: [SLFileEntry] = []
    @State private var searching = false
    @State private var sort: SLFileSort = .date
    @State private var ascending = false
    @State private var showHidden = false
    @State private var selectMode = false
    @State private var selection: Set<URL> = []
    @State private var preview: PreviewItem?
    @State private var info: SLFileEntry?
    /// 长按「修改权限」进入的信息面板，自动弹出权限编辑器。
    @State private var permissionTarget: SLFileEntry?
    @State private var toast: String?
    /// toast 序号：每次 show() 递增。用递增整数而非文本当 .task id，
    /// 避免连续两次相同文本（如反复删 1 项）时 id 不变导致计时器不重启、toast 卡住不消失。
    @State private var toastSeq = 0
    @State private var errorText: String?
    @State private var busy = false

    @State private var showImporter = false
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var renameTarget: SLFileEntry?
    @State private var renameText = ""
    @State private var confirmDelete = false
    @State private var clipboard: Clipboard?

    struct PreviewItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    struct Clipboard {
        let urls: [URL]
        let cut: Bool
    }

    init(root: URL,
         title: String = "文件",
         allowsEditing: Bool = true,
         trash: URL? = nil,
         initialURL: URL? = nil,
         onOpen: ((URL) -> Void)? = nil,
         onClose: (() -> Void)? = nil,
         enablesFavorite: Bool = false,
         onPickDirectory: ((URL) -> Void)? = nil,
         onPickFile: ((URL) -> Void)? = nil,
         rootFolderWhitelist: Set<String>? = nil) {
        self.root = root
        self.title = title
        // 文件选择模式仍保留编辑（用户可先把系统文件导入本目录再选），单击文件即回调选中
        self.allowsEditing = allowsEditing
        self.trash = trash
        self.initialURL = initialURL
        self.onOpen = onOpen
        self.onClose = onClose
        self.enablesFavorite = enablesFavorite
        self.onPickDirectory = onPickDirectory
        self.onPickFile = onPickFile
        self.rootFolderWhitelist = rootFolderWhitelist
        _currentURL = State(initialValue: initialURL ?? root)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                pathSection

                if searching {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在搜索…").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }

                if query.isEmpty && currentURL != root {
                    Button { goUp() } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(SLTheme.accent)
                                .frame(width: 22)
                            Text("返回上级").font(.system(size: 13, weight: .medium))
                            Spacer(minLength: 6)
                            Text(currentURL.deletingLastPathComponent().lastPathComponent)
                                .font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(HDPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                if shownEntries.isEmpty {
                    SLEmptyState(icon: query.isEmpty ? "folder" : "magnifyingglass",
                                 title: query.isEmpty ? "这里还没有文件" : "没有匹配",
                                 message: query.isEmpty
                                     ? (allowsEditing ? "点右上角「+」导入文件，或新建文件夹" : "这个目录是空的")
                                     : "换个关键词试试，搜索会包含子目录")
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(shownEntries) { entry in
                            row(entry)
                        }
                    }
                }

                if allowsEditing {
                    Text(trash == nil
                         ? "删除前会二次确认，删除后无法恢复。长按文件可以重命名、压缩、复制或查看信息。"
                         : "删除会先移到回收站，7 天后自动清理。长按文件可以重命名、压缩、复制或查看信息。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let errorText {
                    Text(errorText).font(.system(size: 12)).foregroundStyle(SLTheme.danger)
                }

                Spacer(minLength: 60)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
        .background(HDPalette.background)
        .navigationTitle(query.isEmpty ? currentTitle : "搜索")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索文件")
        .task(id: query) { await runSearch() }
        .toolbar { toolbar }
        .safeAreaInset(edge: .bottom) { selectionBar }
        .overlay(alignment: .top) { toastView }
        .overlay { busyOverlay }
        .sheet(item: $preview) { item in
            SLFilePreviewView(url: item.url) {
                reload()
            }
        }
        .sheet(item: $info) { entry in
            SLFileInfoView(entry: entry) {
                reload()
            }
        }
        .sheet(item: $permissionTarget) { entry in
            SLFileInfoView(entry: entry, onPermissionChanged: { reload() },
                           autoOpenPermission: true)
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): importFiles(urls)
            case .failure(let error): show(error.localizedDescription)
            }
        }
        .alert("新建文件夹", isPresented: $showNewFolder) {
            TextField("名称", text: $newFolderName)
            Button("创建") { createFolder() }
            Button("取消", role: .cancel) { newFolderName = "" }
        }
        .alert("重命名", isPresented: Binding(get: { renameTarget != nil },
                                             set: { if !$0 { renameTarget = nil } })) {
            TextField("名称", text: $renameText)
            Button("保存") { rename() }
            Button("取消", role: .cancel) { renameTarget = nil }
        }
        .alert(trash == nil ? "删除选中的 \(selection.count) 项？" : "移到回收站？",
               isPresented: $confirmDelete) {
            Button("取消", role: .cancel) {}
            Button(trash == nil ? "删除" : "移到回收站", role: .destructive) { deleteSelection() }
        } message: {
            Text(trash == nil ? "删除后无法恢复。" : "文件会移到回收站，7 天后自动清理。")
        }
        .onAppear {
            if entries.isEmpty { reload() }
        }
    }

    // MARK: - 顶部路径

    private var pathSection: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                    UIPasteboard.general.string = currentURL.path
                    show("路径已复制")
                } label: {
                    Image(systemName: "doc.on.doc").font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderless)
            }

            breadcrumb
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HDPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var breadcrumb: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                Button("根目录") { jump(to: root) }
                    .font(.system(size: 10.5, weight: .medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(SLTheme.accent)

                ForEach(Array(components.enumerated()), id: \.offset) { index, item in
                    Image(systemName: "chevron.right")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.quaternary)
                    Button(item.0) { jump(to: item.1) }
                        .font(.system(size: 10.5, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(index == components.count - 1 ? Color.primary : SLTheme.accent)
                        .lineLimit(1)
                }
            }
        }
    }

    private var components: [(String, URL)] {
        let rootPath = root.standardizedFileURL.path
        let current = currentURL.standardizedFileURL
        guard current.path.hasPrefix(rootPath), current.path != rootPath else { return [] }
        let relative = current.path.dropFirst(rootPath.count)
        var url = root
        return relative.split(separator: "/").map { part in
            url = url.appendingPathComponent(String(part), isDirectory: true)
            return (String(part), url)
        }
    }

    // MARK: - 行

    @ViewBuilder
    private func row(_ entry: SLFileEntry) -> some View {
        Button { tap(entry) } label: {
            HStack(spacing: 12) {
                if selectMode {
                    Image(systemName: selection.contains(entry.url) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .foregroundStyle(selection.contains(entry.url) ? SLTheme.accent : HDPalette.tertiary)
                        .frame(width: 20)
                }

                // 与 HDtool 的 EntryCard 一致：圆角方块包住类型图标。
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(entry.isDirectory ? HDPalette.selected : HDPalette.placeholder)
                    Image(systemName: entry.icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(entry.isDirectory ? HDPalette.ink : HDPalette.secondary)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(HDPalette.ink)
                        .lineLimit(2)
                    if query.isEmpty {
                        Text(entry.detailText)
                            .font(.system(size: 11))
                            .foregroundStyle(HDPalette.tertiary)
                            .lineLimit(1)
                    } else {
                        Text(relativeParent(of: entry.url))
                            .font(.system(size: 11))
                            .foregroundStyle(HDPalette.tertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                if !entry.isDirectory {
                    Text(entry.sizeText)
                        .font(.system(size: 12))
                        .foregroundStyle(HDPalette.secondary)
                        .lineLimit(1)
                }
                if entry.isDirectory && !selectMode {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HDPalette.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(HDPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: Color.black.opacity(0.03), radius: 8, x: 0, y: 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { contextMenu(entry) }
        .swipeActions(edge: .trailing) {
            if allowsEditing {
                Button(role: .destructive) {
                    selection = [entry.url]
                    confirmDelete = true
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private func contextMenu(_ entry: SLFileEntry) -> some View {
        if enablesFavorite {
            Button {
                let added = HotdogFavoriteStore.toggle(path: entry.url.path, title: entry.name)
                show(added ? "已收藏，可在沙盒APP应用首页快速打开" : "已取消收藏")
            } label: {
                Label(HotdogFavoriteStore.contains(entry.url.path) ? "取消收藏" : "收藏路径",
                      systemImage: HotdogFavoriteStore.contains(entry.url.path) ? "star.slash" : "star")
            }
            Divider()
        }

        Button {
            info = entry
        } label: {
            Label("信息", systemImage: "info.circle")
        }

        if allowsEditing {
            Button {
                permissionTarget = entry
            } label: {
                Label("修改权限", systemImage: "key")
            }

            Button {
                renameTarget = entry
                renameText = entry.name
            } label: {
                Label("重命名", systemImage: "pencil")
            }

            Button {
                clipboard = Clipboard(urls: [entry.url], cut: false)
                show("已复制，进入目标文件夹后点「粘贴」")
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }

            Button {
                clipboard = Clipboard(urls: [entry.url], cut: true)
                show("已剪切，进入目标文件夹后点「粘贴」")
            } label: {
                Label("剪切", systemImage: "scissors")
            }

            if entry.url.pathExtension.lowercased() == "zip" {
                Button {
                    extract(entry.url)
                } label: {
                    Label("解压到当前目录", systemImage: "doc.zipper")
                }
            } else if !entry.isDirectory {
                Button {
                    compress([entry.url])
                } label: {
                    Label("压缩为 ZIP", systemImage: "archivebox")
                }
            }

            Button(role: .destructive) {
                selection = [entry.url]
                confirmDelete = true
            } label: {
                Label("删除", systemImage: "trash")
            }
        }

        Button {
            UIPasteboard.general.string = entry.url.path
            show("路径已复制")
        } label: {
            Label("复制路径", systemImage: "link")
        }

        Button {
            share([entry.url])
        } label: {
            Label("分享", systemImage: "square.and.arrow.up")
        }
    }

    // MARK: - 工具栏

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if let onClose {
                // 目录选择模式下「完成」直接确认当前目录，不再只是关闭；
                // 这样左上角这个最顺手的按钮就是「确定」，不需要去找右上角无文字的勾。
                Button("完成") {
                    if let onPickDirectory {
                        onPickDirectory(currentURL)
                    } else {
                        onClose()
                    }
                }
            }
        }

        ToolbarItem(placement: .topBarTrailing) {
            HStack(spacing: 14) {
                // 确认入口已统一到左上角「完成」和底部常驻按钮，
                // 这里不再重复放置一个没有文字、含义不明的勾。
                if allowsEditing {
                    Button {
                        withAnimation { selectMode.toggle(); selection.removeAll() }
                    } label: {
                        Image(systemName: selectMode ? "checkmark.circle.fill" : "checkmark.circle")
                    }
                }

                Menu {
                    if allowsEditing {
                        Button {
                            newFolderName = ""
                            showNewFolder = true
                        } label: {
                            Label("新建文件夹", systemImage: "folder.badge.plus")
                        }
                        Button {
                            showImporter = true
                        } label: {
                            Label("导入文件", systemImage: "square.and.arrow.down")
                        }
                        if let clipboard, !selectMode {
                            Button {
                                paste(clipboard)
                            } label: {
                                Label(clipboard.cut ? "粘贴（移动）" : "粘贴（复制）",
                                      systemImage: "doc.on.clipboard")
                            }
                        }
                        Button {
                            compress([currentURL])
                        } label: {
                            Label("压缩当前文件夹", systemImage: "archivebox")
                        }
                        Divider()
                    }

                    Menu {
                        // 用 Picker 代替手写 ✓，避免菜单里同时出现两个勾选状态。
                        Picker("排序方式", selection: $sort) {
                            ForEach(SLFileSort.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.inline)

                        Button {
                            ascending.toggle()
                            reload()
                        } label: {
                            Label(ascending ? "改为降序" : "改为升序",
                                  systemImage: ascending ? "arrow.down" : "arrow.up")
                        }
                    } label: {
                        Label("排序", systemImage: "arrow.up.arrow.down")
                    }

                    Button {
                        showHidden.toggle()
                        reload()
                    } label: {
                        Label(showHidden ? "隐藏隐藏文件" : "显示隐藏文件",
                              systemImage: showHidden ? "eye.slash" : "eye")
                    }

                    Button {
                        UIPasteboard.general.string = currentURL.path
                        show("路径已复制")
                    } label: {
                        Label("复制当前路径", systemImage: "doc.on.doc")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }

    private var selectionBar: some View {
        Group {
            if let onPickDirectory {
                // 目录选择模式：底部常驻醒目的确认按钮，浏览到第几层都能一键确定当前目录。
                Button {
                    onPickDirectory(currentURL)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                        Text("选择此目录")
                            .font(.system(size: 15, weight: .semibold))
                        Spacer(minLength: 4)
                        Text(currentURL.lastPathComponent.isEmpty ? "/" : currentURL.lastPathComponent)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                    .frame(maxWidth: .infinity)
                    .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
            } else if !selection.isEmpty && allowsEditing {
                HStack(spacing: 10) {
                    actionButton("删除", "trash", tint: SLTheme.danger) { confirmDelete = true }
                    actionButton("压缩", "archivebox") { compress(Array(selection)) }
                    actionButton("复制", "doc.on.doc") { clipboard = Clipboard(urls: Array(selection), cut: false); show("已复制") }
                    actionButton("剪切", "scissors") { clipboard = Clipboard(urls: Array(selection), cut: true); show("已剪切") }
                    actionButton("分享", "square.and.arrow.up") { share(Array(selection)) }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.bar)
            }
        }
    }

    private func actionButton(_ title: String, _ icon: String,
                              tint: Color = .primary,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 17))
                Text(title).font(.system(size: 10))
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 数据

    private var shownEntries: [SLFileEntry] {
        var list = query.isEmpty ? entries : searchResults
        // 根目录白名单：只露出工作文件区目录；进入子目录或搜索时不过滤。
        if query.isEmpty,
           let whitelist = rootFolderWhitelist,
           currentURL.standardizedFileURL == root.standardizedFileURL {
            list = list.filter { $0.isDirectory && whitelist.contains($0.name) }
        }
        let sorted = list.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            switch sort {
            case .name:
                let result = a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                return ascending ? result : !result
            case .date:
                let result = (a.modified ?? .distantPast) > (b.modified ?? .distantPast)
                return ascending ? !result : result
            case .size:
                let result = a.size > b.size
                return ascending ? !result : result
            }
        }
        return sorted
    }

    private var currentTitle: String {
        if currentURL.standardizedFileURL == root.standardizedFileURL { return title }
        return currentURL.lastPathComponent.isEmpty ? title : currentURL.lastPathComponent
    }

    private var displayPath: String {
        let home = NSHomeDirectory()
        let path = currentURL.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// 打开回调。共享层不关心用途，工具页可在这里记录最近打开。
    private func recordRecent(_ url: URL) {
        onOpen?(url)
    }

    private func relativeParent(of url: URL) -> String {
        let parent = url.deletingLastPathComponent().path
        let rootPath = root.path
        guard parent.hasPrefix(rootPath) else { return "" }
        let text = String(parent.dropFirst(rootPath.count))
        return text.isEmpty ? "根目录" : text
    }

    /// 目录读取（含文件夹递归算大小）放到后台线程，避免进目录时卡主线程。
    /// generation 防止快速切换目录时旧结果覆盖新结果。
    private func reload() {
        let url = currentURL
        let hidden = showHidden
        loadGeneration += 1
        let generation = loadGeneration
        Task.detached(priority: .userInitiated) {
            var loaded: [SLFileEntry] = []
            var failure: String?
            do {
                loaded = try SLFileEntry.load(in: url, showHidden: hidden)
            } catch {
                failure = error.localizedDescription
            }
            await MainActor.run {
                guard generation == self.loadGeneration else { return }
                self.entries = loaded
                self.errorText = failure
            }
        }
    }

    private func runSearch() async {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else {
            searchResults = []
            searching = false
            return
        }
        searching = true
        let found = await Task.detached(priority: .userInitiated) {
            SLFileEntry.search(keyword: keyword, in: currentURL)
        }.value
        if query.trimmingCharacters(in: .whitespacesAndNewlines) == keyword {
            searchResults = found
            searching = false
        }
    }

    // MARK: - 操作

    private func tap(_ entry: SLFileEntry) {
        if selectMode {
            if selection.contains(entry.url) { selection.remove(entry.url) }
            else { selection.insert(entry.url) }
            return
        }
        if entry.isDirectory {
            recordRecent(entry.url)
            jump(to: entry.url)
        } else if let onPickFile {
            // 文件选择模式：点文件即回调并关闭，不走预览
            onPickFile(entry.url)
            onClose?()
        } else {
            recordRecent(entry.url)
            preview = PreviewItem(url: entry.url)
        }
    }

    private func jump(to url: URL) {
        currentURL = url
        query = ""
        selection.removeAll()
        reload()
    }

    private func goUp() {
        let parent = currentURL.deletingLastPathComponent().standardizedFileURL
        guard parent.path.hasPrefix(root.standardizedFileURL.path) else { return }
        jump(to: parent)
    }

    private func createFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let url = SLFileEntry.uniqueURL(for: name, in: currentURL)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            show("已创建 \(url.lastPathComponent)")
            reload()
        } catch {
            show(error.localizedDescription)
        }
        newFolderName = ""
    }

    private func rename() {
        guard let target = renameTarget else { return }
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != target.name else { renameTarget = nil; return }
        let destination = target.url.deletingLastPathComponent().appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: target.url, to: destination)
            show("已重命名")
            reload()
        } catch {
            show(error.localizedDescription)
        }
        renameTarget = nil
    }

    private func deleteSelection() {
        let fm = FileManager.default
        let targets = Array(selection)
        busy = true
        Task {
            var failed = 0
            for url in targets {
                do {
                    if let trash {
                        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
                        let stamp = ISO8601DateFormatter().string(from: Date())
                            .replacingOccurrences(of: ":", with: "-")
                        let destination = SLFileEntry.uniqueURL(for: "\(stamp)__\(url.lastPathComponent)",
                                                                in: trash)
                        try fm.moveItem(at: url, to: destination)
                    } else {
                        try fm.removeItem(at: url)
                    }
                } catch {
                    failed += 1
                }
            }
            await MainActor.run {
                busy = false
                selection.removeAll()
                selectMode = false
                show(failed == 0 ? "已删除 \(targets.count) 项" : "有 \(failed) 项删除失败")
                reload()
            }
        }
    }

    private func importFiles(_ urls: [URL]) {
        busy = true
        Task {
            var failed = 0
            for source in urls {
                let scoped = source.startAccessingSecurityScopedResource()
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                let destination = SLFileEntry.uniqueURL(for: source.lastPathComponent, in: currentURL)
                do {
                    try FileManager.default.copyItem(at: source, to: destination)
                } catch {
                    failed += 1
                }
            }
            await MainActor.run {
                busy = false
                show(failed == 0 ? "已导入 \(urls.count) 项" : "有 \(failed) 项导入失败")
                reload()
            }
        }
    }

    private func paste(_ clipboard: Clipboard) {
        let fm = FileManager.default
        busy = true
        Task {
            var failed = 0
            for source in clipboard.urls {
                let destination = SLFileEntry.uniqueURL(for: source.lastPathComponent, in: currentURL)
                do {
                    if clipboard.cut {
                        do {
                            try fm.moveItem(at: source, to: destination)
                        } catch {
                            // 跨卷时 move 会失败，退化为复制再删源
                            try fm.copyItem(at: source, to: destination)
                            try? fm.removeItem(at: source)
                        }
                    } else {
                        try fm.copyItem(at: source, to: destination)
                    }
                } catch {
                    failed += 1
                }
            }
            await MainActor.run {
                busy = false
                if clipboard.cut { self.clipboard = nil }
                show(failed == 0 ? "已粘贴" : "有 \(failed) 项粘贴失败")
                reload()
            }
        }
    }

    private func compress(_ urls: [URL]) {
        guard let source = urls.first else { return }
        busy = true
        Task {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let base = urls.count == 1 ? source.deletingPathExtension().lastPathComponent
                                       : "Archive-\(formatter.string(from: Date()))"
            let destination = SLFileEntry.uniqueURL(for: "\(base).zip", in: currentURL)
            do {
                try FileManager.default.zipItem(at: source, to: destination, shouldKeepParent: false)
                await MainActor.run {
                    busy = false
                    show("已压缩 \(destination.lastPathComponent)")
                    reload()
                }
            } catch {
                await MainActor.run {
                    busy = false
                    show("压缩失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func extract(_ url: URL) {
        busy = true
        Task {
            let folder = SLFileEntry.uniqueURL(for: url.deletingPathExtension().lastPathComponent,
                                               in: currentURL)
            do {
                try FileManager.default.unzipItem(at: url, to: folder)
                await MainActor.run {
                    busy = false
                    show("已解压到 \(folder.lastPathComponent)")
                    reload()
                }
            } catch {
                await MainActor.run {
                    busy = false
                    show("解压失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// 先把文件导出到临时目录再分享：其他 App 沙盒的路径对分享扩展不可见。
    private func share(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        busy = true
        Task.detached(priority: .userInitiated) {
            let exported = SLShareExport.prepare(urls)
            await MainActor.run {
                busy = false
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
        // 先递增序号再改文本：即使两次文本相同，.task(id:) 也会因序号变化而重启计时器。
        toastSeq += 1
        withAnimation { toast = message }
    }

    private var toastView: some View {
        Group {
            if let toast {
                SLToast(text: toast)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .task(id: toastSeq) {
                        let seq = toastSeq
                        // sleep 被取消（视图重建/新 toast 到来）时不清，交给新 task 处理；
                        // 正常睡满 2 秒后，只有仍是本轮的序号才置 nil，避免旧 task 误清新 toast。
                        guard (try? await Task.sleep(nanoseconds: 2_000_000_000)) != nil else { return }
                        guard seq == toastSeq else { return }
                        withAnimation { self.toast = nil }
                    }
            }
        }
    }

    private var busyOverlay: some View {
        Group {
            if busy {
                ZStack {
                    Color.black.opacity(0.18).ignoresSafeArea()
                    ProgressView().tint(.white)
                        .padding(18)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
    }
}
