import SwiftUI
import UniformTypeIdentifiers

/// 容器模块（dylib 注入）管理页。
///
/// 对应 LiveContainer 原版的 LCTweaksView：模块统一放在 ~/Documents/Tweaks，
/// 运行时由 LCBootstrap 设置 LC_GLOBAL_TWEAKS_FOLDER，TweakLoader 在 guest
/// dlopen 之后、进入 main 之前逐个 dlopen。禁用的模块只是把文件名加上
/// `.disabled` 后缀，TweakLoader 会跳过它。
///
/// 两种作用域：
///   - global：全局模块，对**所有**容器 App 生效（禁用加 .disabled 后缀）
///   - app(app)：只对这个 App 生效，勾选状态存在 Tweaks/ByApp/<folder>/ 的符号链接里
///
/// 模块可以按自定义文件夹归类：Tweaks 根目录下除 ByApp 外的子目录都是文件夹。
/// TweakLoader 会加载**全部根目录模块** + 当前 App 选中文件夹里的模块（递归），
/// 所以根目录模块没有「只对这个 App 开」这回事；只有文件夹里的模块能逐项勾选。
struct SLModulesView: View {
    /// nil = 全局模块管理；非 nil = 只管理这个 App 的生效模块
    let app: ContainerApp?
    /// 非 nil = 只看这个自定义文件夹里的模块（从文件夹行点进来）
    var folder: String? = nil

    @ObservedObject private var model = AppModel.shared
    @ObservedObject private var manager = ContainerManager.shared

    @State private var items: [ModuleItem] = []
    /// 当前目录里的非模块文件（资源、配置等），只展示与删除
    @State private var otherFiles: [URL] = []
    /// 自定义文件夹名（Tweaks 根目录下的子目录，排除 ByApp）
    @State private var folders: [String] = []
    @State private var showPicker = false
    @State private var showCreateFolder = false
    @State private var newFolderName = ""
    /// 本次导入的目标文件夹（"" = 根目录）；点菜单里的文件夹名后记录，选完文件即导入到这里
    @State private var importFolder = ""
    @State private var signing = false
    @State private var error: String?
    @State private var toast: String?
    /// 重命名弹窗：记录正在改的条目和新名字
    @State private var renameItem: ModuleItem?
    @State private var renameText = ""
    /// 文件夹重命名
    @State private var renameFolderTarget: String?
    @State private var renameFolderText = ""
    /// 待删除的文件夹（连里面的插件一起删，先确认）
    @State private var pendingDeleteFolder: String?
    /// guest 上一轮加载失败记录：模块文件名 → 错误原因
    @State private var loadErrors: [String: String] = [:]
    /// 每个模块缺失的依赖（相对路径 → 缺失项），后台扫描后回填
    @State private var missingDeps: [String: [ModuleInspector.Dependency]] = [:]
    /// 已扫描过依赖的路径集合：开关/排序不触发重复的 Mach-O 解析
    @State private var dependencyScanned: Set<String> = []
    /// 扫描代次，避免旧任务回填覆盖新列表
    @State private var dependencyGeneration = 0
    /// 每个文件夹里的模块数（含全局禁用项）。之前每行都去 reduce items，
    /// 列表滚动和每次开关都重复算；这里在 reload 时算一次。
    @State private var folderCounts: [String: Int] = [:]
    /// 整组被全局关闭的文件夹：App 作用域下这些开关要禁用并说明原因
    @State private var globallyOffFolders: Set<String> = []
    /// 文件夹级汇总：加载失败数 / 缺依赖数，reload 时一次算好
    @State private var folderFailures: [String: Int] = [:]
    @State private var folderMissing: [String: Int] = [:]
    /// 待删除的单个模块：删除会从全局库移除文件，先确认
    @State private var pendingDeleteItem: ModuleItem?

    /// guest 写出的失败报告结构（TweakLoader.m 的 .load-errors.json）
    private struct LoadReport: Decodable {
        struct Entry: Decodable {
            let module: String
            let error: String
        }
        let time: Double
        let errors: [Entry]
    }

    private static let loadErrorFile = ".load-errors.json"
    /// 点文件夹行后打开的子页面
    @State private var sheetFolder: String?

    private static let root: URL = AppPaths.documents
        .appendingPathComponent("Tweaks", isDirectory: true)
    private static let disabledSuffix = ".disabled"
    /// ByApp 是内部目录，不在模块列表显示
    private static let internalFolder = "ByApp"

    /// 给 APP 页的快捷入口用的默认构造（全局模式）
    init(app: ContainerApp? = nil, folder: String? = nil) {
        self.app = app
        self.folder = folder
    }

    // 拆成独立 Binding：内联的 get/set 闭包会让 SwiftUI 的类型推断在
    // 大 body 里超时（error: unable to type-check this expression in reasonable time）
    private var renameItemBinding: Binding<Bool> {
        Binding(get: { renameItem != nil },
                set: { if !$0 { renameItem = nil; renameText = "" } })
    }

    private var renameFolderBinding: Binding<Bool> {
        Binding(get: { renameFolderTarget != nil },
                set: { if !$0 { renameFolderTarget = nil; renameFolderText = "" } })
    }

    private var deleteFolderBinding: Binding<Bool> {
        Binding(get: { pendingDeleteFolder != nil },
                set: { if !$0 { pendingDeleteFolder = nil } })
    }

    private var sheetFolderBinding: Binding<Bool> {
        Binding(get: { sheetFolder != nil },
                set: { if !$0 { sheetFolder = nil } })
    }

    private var footerHint: String {
        if isAppScope {
            return "只勾选文件夹里的插件才会按本应用生效；根目录的插件对所有应用加载，无法单独关闭。"
                + "要给本应用单独用某个插件，请到「插件」页新建文件夹并导入，再回来勾选。"
                + "标红表示上次加载失败（文件夹行会汇总数量），标黄表示缺运行时依赖。"
        }
        if folder == nil {
            return "根目录的插件是全局的，对所有容器应用生效，不能按应用单独关闭；"
                + "要按应用分组，请先建文件夹再把插件放进去。"
                + "标红＝上次加载失败（文件夹行会汇总数量）；标黄＝缺依赖，多为越狱插件（/var/jb 这类路径本机没有）。"
        }
        return "文件夹里的插件不会自动对所有应用生效：到「应用插件」里勾选这个文件夹后才会加载。"
            + "标红＝上次加载失败；标黄＝缺依赖，多为越狱插件。"
    }

    struct ModuleItem: Identifiable, Hashable, Sendable {
        let fileURL: URL
        /// 相对 Tweaks 的路径（含文件夹前缀），如 "游戏/FLEX.dylib"
        let relativePath: String
        let isFolder: Bool
        let isFramework: Bool
        let isTweak: Bool
        let isEnabled: Bool
        /// 按 App 模式下，这个模块是否被当前 App 勾选
        let enabledForApp: Bool

        var id: String { relativePath }

        var displayName: String {
            let name = fileURL.lastPathComponent
            return isEnabled ? name
                : String(name.dropLast(Self.disabledSuffix.count))
        }

        static let disabledSuffix = ".disabled"

        /// 这个条目里真正需要签名的 Mach-O（LC 的 signTweaks 同样只签二进制）
        var machoPaths: [String] {
            let fm = FileManager.default
            if isTweak { return [fileURL.path] }
            if isFramework {
                let binaryName = fileURL.deletingPathExtension().lastPathComponent
                let binary = fileURL.appendingPathComponent(binaryName)
                return fm.fileExists(atPath: binary.path) ? [binary.path] : []
            }
            return []
        }
    }

    private var isAppScope: Bool { app != nil }

    /// App 作用域下真正能逐项勾选的模块：只有文件夹里的模块。
    /// 根目录模块由 TweakLoader 对**所有**应用全局加载，按 App 建链接只会重复注入。
    /// 全局作用域的根页只列根目录模块，「文件夹」各占一个分区，避免同一批模块重复出现。
    private var selectableItems: [ModuleItem] {
        if isAppScope {
            return items.filter { $0.relativePath.contains("/") }
        }
        if folder == nil {
            return items.filter { !$0.relativePath.contains("/") }
        }
        return items
    }

    /// App 作用域下的全局插件（根目录），只读展示，不能单独关闭。
    private var globalItems: [ModuleItem] {
        guard isAppScope else { return [] }
        return items.filter { !$0.relativePath.contains("/") }
    }

    var body: some View {
        NavigationStack {
            List {
                // App 作用域下：文件夹整体勾选，一个 App 要一批模块时不用逐个点
                if isAppScope && !folders.isEmpty {
                    Section("整文件夹生效") {
                        ForEach(folders, id: \.self) { folder in
                            folderRow(folder, appScope: true)
                                .listRowBackground(Color.clear)
                        }
                    }
                }

                // 文件夹直接列出来，不用再进菜单里翻。
                // App 作用域不显示这一节（那边已经有「整文件夹生效」的开关列表）。
                if !isAppScope && folder == nil && !folders.isEmpty {
                    Section("文件夹") {
                        ForEach(folders, id: \.self) { name in
                            folderRow(name, appScope: false)
                                .contextMenu {
                                    Button {
                                        renameFolderTarget = name
                                        renameFolderText = name
                                    } label: {
                                        Label("重命名文件夹", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        pendingDeleteFolder = name
                                    } label: {
                                        Label("删除文件夹", systemImage: "trash")
                                    }
                                }
                                .listRowBackground(Color.clear)
                        }
                    }
                }

                Section {
                    if selectableItems.isEmpty {
                        // App 作用域且已有文件夹时，上面已经有文件夹行，不必再显示空状态
                        if !isAppScope || folders.isEmpty {
                            SLEmptyState(icon: "puzzlepiece.extension",
                                         title: !isAppScope && folder == nil ? "还没有全局插件" : "还没有插件",
                                         message: isAppScope
                                            ? "根目录的插件对所有应用生效；新建文件夹并导入插件后，才能在这里单独勾选"
                                            : (folder != nil
                                               ? "这个文件夹里还没有插件，点右上角 + 导入"
                                               : "点右上角 + 导入插件或其它文件；根目录的插件对所有应用生效，要按应用分组请先建文件夹"))
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                        }
                    } else {
                        ForEach(selectableItems) { item in
                            HStack(spacing: 10) {
                                Image(systemName: loadFailure(for: item) != nil
                                      ? "xmark.octagon.fill"
                                      : (item.isFramework ? "shippingbox.fill"
                                                          : (item.isTweak ? "puzzlepiece.extension.fill" : "folder.fill")))
                                    .font(.system(size: 15))
                                    .foregroundStyle(loadFailure(for: item) != nil
                                                     ? SLTheme.danger : SLTheme.accent)
                                    .frame(width: 22)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayName)
                                        .font(.system(size: 13, weight: .medium))
                                        .lineLimit(1)
                                    if item.relativePath.contains("/") {
                                        Text(item.relativePath.dropLast(item.displayName.count + 1))
                                            .font(.system(size: 10))
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                    // 加载失败优先于依赖提示：失败是既成事实，依赖缺失是预测
                                    if let failure = loadFailure(for: item) {
                                        Label(failureSummary(failure), systemImage: "xmark.octagon.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(SLTheme.danger)
                                            .lineLimit(2)
                                    } else if let missing = missingDeps[item.relativePath], !missing.isEmpty {
                                        Label(dependencyHint(missing),
                                              systemImage: "exclamationmark.triangle.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(SLTheme.warning)
                                            .lineLimit(2)
                                    }
                                }

                                Spacer(minLength: 8)

                                Toggle("", isOn: toggleBinding(for: item))
                                    .labelsHidden()
                                    .tint(SLTheme.accent)
                            }
                            .opacity(toggleOn(for: item) ? 1 : 0.45)
                            .contextMenu {
                                // App 作用域下改名会改到全局文件、影响所有 App，只允许改勾选
                                if !isAppScope {
                                    Button {
                                        renameItem = item
                                        renameText = item.displayName
                                    } label: {
                                        Label("重命名", systemImage: "pencil")
                                    }
                                }
                            }
                            // 同样不能用 role: .destructive 的 swipe：会让 SwiftUI
                            // 先自行删行再执行闭包，与数据源不同步。
                            .swipeActions(edge: .trailing) {
                                if isAppScope {
                                    // App 作用域里这一行只是「勾选清单」，删除的却是全局文件：
                                    // 之前右滑「移除」会把所有 App 共用的插件删掉，其他 App 下次启动直接少插件。
                                    // 这里只取消勾选，不动文件。
                                    if toggleOn(for: item) {
                                        Button {
                                            toggleBinding(for: item).wrappedValue = false
                                        } label: {
                                            Label("取消勾选", systemImage: "minus.circle")
                                        }
                                        .tint(SLTheme.accent)
                                    }
                                } else {
                                    Button {
                                        pendingDeleteItem = item
                                    } label: {
                                        Label("移除", systemImage: "trash")
                                    }
                                    .tint(.red)
                                }
                            }
                            .listRowBackground(Color.clear)
                        }
                    }
                } header: {
                    if !isAppScope && folder == nil {
                        Text("全局")
                    }
                } footer: {
                    Text(footerHint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                // 导入的插件资源、配置等非模块文件：只展示和删除，不参与加载/签名
                if !otherFiles.isEmpty {
                    Section {
                        ForEach(otherFiles, id: \.self) { url in
                            HStack(spacing: 10) {
                                Image(systemName: "doc.fill")
                                    .font(.system(size: 15))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22)
                                Text(url.lastPathComponent)
                                    .font(.system(size: 13))
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                            }
                            .swipeActions(edge: .trailing) {
                                Button {
                                    removeOtherFile(url)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                .tint(.red)
                            }
                            .listRowBackground(Color.clear)
                        }
                    } header: {
                        Text("其他文件")
                    } footer: {
                        Text("不是插件，不参与加载和签名；可放在这里供插件读取。")
                    }
                }

                if isAppScope && !globalItems.isEmpty {
                    Section {
                        ForEach(globalItems) { item in
                            HStack(spacing: 10) {
                                Image(systemName: "globe")
                                    .font(.system(size: 15))
                                    .foregroundStyle(SLTheme.accent)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayName)
                                        .font(.system(size: 13, weight: .medium))
                                        .lineLimit(1)
                                    Text("根目录插件 · 对所有应用生效")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.tertiary)
                                    if let failure = loadFailure(for: item) {
                                        Label(failureSummary(failure), systemImage: "xmark.octagon.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(SLTheme.danger)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 8)
                                Text("全局")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.secondary.opacity(0.12),
                                                in: Capsule())
                            }
                            .listRowBackground(Color.clear)
                        }
                    } header: {
                        Text("全局插件")
                    } footer: {
                        Text("根目录的插件会对所有应用加载，不能在这里单独关闭。要给本应用单独用某个插件，请到「插件」页新建文件夹并导入，再回来勾选。")
                    }
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(SLTheme.danger)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(SLTheme.background)
            .navigationTitle(isAppScope ? "应用插件" : (folder ?? "插件"))
            .navigationBarTitleDisplayMode(.inline)
            .overlay(alignment: .top) {
                if let toast {
                    SLToast(text: toast, style: .success)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .task(id: toast) {
                            try? await Task.sleep(nanoseconds: 1_800_000_000)
                            withAnimation { self.toast = nil }
                        }
                }
            }
            .overlay {
                if let item = pendingDeleteItem {
                    SLConfirmDialog(title: "移除「\(item.displayName)」？",
                                    message: "会从全局插件库删除这个文件，所有 App 对它的勾选会一起失效，无法撤销。",
                                    confirmTitle: "移除",
                                    confirmRole: .destructive) {
                        remove(item)
                        pendingDeleteItem = nil
                    } onCancel: {
                        pendingDeleteItem = nil
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if signing {
                        ProgressView().controlSize(.small)
                    } else {
                        Button {
                            Task { await signAll() }
                        } label: {
                            Image(systemName: "signature")
                                .font(.system(size: 14, weight: .semibold))
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        // 在文件夹子页里导入，直接进当前文件夹
                        Button {
                            importFolder = folder ?? ""
                            showPicker = true
                        } label: {
                            Label("导入文件", systemImage: "doc.badge.plus")
                        }
                        if !isAppScope && folder == nil {
                            Button {
                                showCreateFolder = true
                            } label: {
                                Label("创建文件夹", systemImage: "folder.badge.plus")
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .bold))
                    }
                }
            }
            .sheet(isPresented: $showPicker) {
                DocumentPicker(types: moduleTypes,
                               asCopy: true,
                               allowsMultiple: true,
                               onPick: { _ in },
                               onPickMultiple: { urls in
                                   showPicker = false
                                   Task { await install(urls) }
                               })
                .ignoresSafeArea()
            }
            .alert("创建文件夹", isPresented: $showCreateFolder) {
                TextField("文件夹名称", text: $newFolderName)
                Button("创建") { createFolder() }
                Button("取消", role: .cancel) { newFolderName = "" }
            } message: {
                Text("文件夹建在模块库根目录，可把相关模块归类放一起。创建后点进文件夹，用右上角 + 导入的插件会直接放进这里。")
            }
            .alert("重命名插件", isPresented: renameItemBinding) {
                TextField("名称", text: $renameText)
                Button("重命名") {
                    if let item = renameItem { rename(item, to: renameText) }
                    renameItem = nil
                    renameText = ""
                }
                Button("取消", role: .cancel) { renameItem = nil; renameText = "" }
            } message: {
                Text("只改显示名，扩展名（.dylib / .framework）会自动保留；已勾选这个模块的 App 会自动跟着更新。")
            }
            .alert("重命名文件夹", isPresented: renameFolderBinding) {
                TextField("文件夹名称", text: $renameFolderText)
                Button("重命名") {
                    if let old = renameFolderTarget { renameFolder(old, to: renameFolderText) }
                    renameFolderTarget = nil
                    renameFolderText = ""
                }
                Button("取消", role: .cancel) { renameFolderTarget = nil; renameFolderText = "" }
            } message: {
                Text("改名后，已勾选这个文件夹里插件的 App 会自动跟着更新。")
            }
            .alert("删除文件夹", isPresented: deleteFolderBinding) {
                Button("删除", role: .destructive) {
                    if let name = pendingDeleteFolder { deleteFolder(name) }
                    pendingDeleteFolder = nil
                }
                Button("取消", role: .cancel) { pendingDeleteFolder = nil }
            } message: {
                Text("文件夹里的所有插件会一起删除，已勾选它们的 App 会自动取消勾选。此操作不可撤销。")
            }
            .sheet(isPresented: sheetFolderBinding,
                   onDismiss: {
                // 子页导入/移动插件后，父页的「N 个插件」和开关状态必须跟着刷新。
                // 之前子页只刷新自己的 items，关回来数量还是 0，看起来像没导入。
                reload(forceDependencyScan: true)
            }) {
                if let sheetFolder {
                    SLModulesView(folder: sheetFolder)
                }
            }
            .task { reload(forceDependencyScan: true) }
        }
    }

    /// 文件夹里的模块数（含全局禁用项）。用 reload 时算好的表，body 里 O(1)。
    private func moduleCount(in folder: String) -> Int {
        folderCounts[folder] ?? 0
    }

    /// 文件夹行：文件夹开关按「整组」批量勾选/禁用，和单个插件的勾选互不影响。
    @ViewBuilder
    private func folderRow(_ name: String, appScope: Bool) -> some View {
        let count = moduleCount(in: name)
        let failures = folderFailureCount(name)
        let missing = folderMissingCount(name)
        // 整组被全局关闭时，逐 App 的开关没有链接可建，点亮后会立刻弹回，直接禁用并说明原因
        let globallyOff = appScope && globallyOffFolders.contains(name)

        HStack(spacing: 10) {
            if appScope {
                folderIcon
                folderTitle(name, count: count, failures: failures, missing: missing, globallyOff: globallyOff)
                Spacer(minLength: 8)
                Toggle("", isOn: folderToggleBinding(name))
                    .labelsHidden()
                    .tint(SLTheme.accent)
                    .disabled(globallyOff)
            } else {
                Button { sheetFolder = name } label: {
                    HStack(spacing: 10) {
                        folderIcon
                        folderTitle(name, count: count, failures: failures, missing: missing, globallyOff: false)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                Toggle("", isOn: folderGlobalToggleBinding(name))
                    .labelsHidden()
                    .tint(SLTheme.accent)
            }
        }
    }

    private var folderIcon: some View {
        Image(systemName: "folder.fill")
            .font(.system(size: 15))
            .foregroundStyle(SLTheme.accent)
            .frame(width: 22)
    }

    @ViewBuilder
    private func folderTitle(_ name: String,
                             count: Int,
                             failures: Int,
                             missing: Int,
                             globallyOff: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            HStack(spacing: 6) {
                // 空文件夹也保留开关：先设好意愿，导入插件时自动兑现
                Text(count == 0 ? "空文件夹 · 导入后生效" : "\(count) 个插件")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                if globallyOff {
                    Text("已全局关闭")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SLTheme.warning)
                } else if failures > 0 {
                    Label("\(failures) 个失败", systemImage: "xmark.octagon.fill")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SLTheme.danger)
                } else if missing > 0 {
                    Label("\(missing) 个缺依赖", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SLTheme.warning)
                }
            }
        }
    }

    private func folderFailureCount(_ name: String) -> Int {
        folderFailures[name] ?? 0
    }

    private func folderMissingCount(_ name: String) -> Int {
        folderMissing[name] ?? 0
    }

    private func isItemVisible(_ item: ModuleItem) -> Bool {
        guard item.isEnabled else { return false }
        guard isAppScope else { return true }
        // 根目录模块由 TweakLoader 全局加载，对当前 App 同样生效，失败也要显示
        if !item.relativePath.contains("/") { return true }
        return toggleOn(for: item)
    }

    /// 允许任意文件：插件之外还可能导入资源/配置（非 Mach-O 不会参与签名）
    private var moduleTypes: [UTType] { [.item] }

    private func toggleOn(for item: ModuleItem) -> Bool {
        isAppScope ? item.enabledForApp : item.isEnabled
    }

    private func toggleBinding(for item: ModuleItem) -> Binding<Bool> {
        Binding(
            get: { toggleOn(for: item) },
            set: { newValue in
                if isAppScope, let app {
                    guard item.relativePath.contains("/") else {
                        error = "根目录插件对所有应用生效；如需单独控制，请把它放进文件夹"
                        return
                    }
                    let ok = AppTweakStore.set(item.relativePath, enabled: newValue, for: app)
                    if !ok { error = "勾选失败：全局库里找不到 \(item.displayName)" }
                } else {
                    setGlobalEnabled(item, enabled: newValue)
                }
                reload()
            }
        )
    }

    /// 文件夹整体勾选：一次把文件夹里所有模块对这个 App 生效/失效
    private func folderToggleBinding(_ folder: String) -> Binding<Bool> {
        Binding(
            get: { app.map { AppTweakStore.isFolderEnabled(folder, for: $0) } ?? false },
            set: { newValue in
                guard let app else { return }
                let ok = AppTweakStore.setFolder(folder, enabled: newValue, for: app)
                if !ok { error = "操作失败：文件夹「\(folder)」的开关没有写入" }
                reload()
            }
        )
    }

    /// 全局作用域：文件夹整体启用/禁用（批量加/去 .disabled 后缀）
    private func folderGlobalToggleBinding(_ folder: String) -> Binding<Bool> {
        Binding(
            get: { AppTweakStore.isFolderGloballyEnabled(folder) },
            set: { newValue in
                let ok = AppTweakStore.setFolderGlobally(folder, enabled: newValue)
                if !ok { error = "操作失败：文件夹「\(folder)」的开关没有写入" }
                reload()
            }
        )
    }

    /// 重命名文件夹，并迁移各 App 对它里面模块的勾选
    private func renameFolder(_ old: String, to raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if AppTweakStore.renameFolder(from: old, to: name) {
            error = nil
            withAnimation { toast = "文件夹已重命名为「\(name)」" }
        } else {
            error = "重命名失败：同名文件夹已存在，或名称含有非法字符"
        }
        reload(forceDependencyScan: true)
    }

    /// 删除文件夹（连里面的插件一起），悬空链接由 AppTweakStore 清理
    private func deleteFolder(_ name: String) {
        if AppTweakStore.removeFolder(name) {
            error = nil
            withAnimation { toast = "已删除文件夹「\(name)」及其中的插件" }
        } else {
            error = "删除文件夹失败：\(name)"
        }
        reload(forceDependencyScan: true)
    }

    // MARK: - 动作

    private func reload(forceDependencyScan: Bool = false) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: Self.root.path) {
            try? fm.createDirectory(at: Self.root, withIntermediateDirectories: true)
        }
        // 自定义文件夹 = 根目录下除 ByApp 外的子目录
        folders = (try? fm.contentsOfDirectory(atPath: Self.root.path))?
            .filter { name in
                guard name != Self.internalFolder else { return false }
                var isDirectory: ObjCBool = false
                return fm.fileExists(atPath: Self.root.appendingPathComponent(name).path,
                                     isDirectory: &isDirectory) && isDirectory.boolValue
            }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            ?? []
        // 只有根列表会显示文件夹行；文件夹子页不需要再扫一遍所有文件夹
        if folder == nil {
            let stats = AppTweakStore.folderStats()
            folderCounts = stats.counts
            globallyOffFolders = stats.globallyOff
        }

        let enabledForApp = app.map { AppTweakStore.enabledModuleNames(for: $0) } ?? []
        // 递归收集：根目录 + 自定义文件夹里的模块（跳过 ByApp 内部目录）。
        // 进入某个文件夹时只扫它，但相对路径仍以 Tweaks 根为基准，
        // 这样 AppTweakStore 的符号链接标识不变。
        var found: [ModuleItem] = []
        let scanRoot = folder.map { Self.root.appendingPathComponent($0, isDirectory: true) } ?? Self.root
        collect(in: scanRoot, relativePrefix: folder ?? "", fm: fm,
                enabledForApp: enabledForApp, into: &found)
        items = found
            .sorted { $0.relativePath.localizedCaseInsensitiveCompare($1.relativePath) == .orderedAscending }
        otherFiles = listOtherFiles(in: scanRoot)
        reloadLoadErrors()
        checkDependencies(force: forceDependencyScan)
    }

    /// 当前目录里的非模块文件（插件资源、配置等），只展示与删除
    private func listOtherFiles(in dir: URL) -> [URL] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(at: dir,
                                                 includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return names.filter { url in
            let name = url.lastPathComponent
            guard !name.hasPrefix(".") else { return false }
            // 插件本体（含全局禁用项）由模块列表管理
            guard !name.hasSuffix(".dylib"),
                  !name.hasSuffix(ModuleItem.disabledSuffix) else { return false }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            return values?.isDirectory != true
        }
        .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// 读 guest 上一轮写下的失败记录（TweakLoader.m 的 .load-errors.json）。
    /// TweakLoader 现在写的是相对 Tweaks 根的路径；App 作用域扫到的是 ByApp 里的
    /// 链接名（`文件夹__插件.dylib`），这里统一还原成相对路径，才能和 items 对上。
    private func reloadLoadErrors() {
        let url = Self.root.appendingPathComponent(Self.loadErrorFile)
        guard let data = try? Data(contentsOf: url),
              let report = try? JSONDecoder().decode(LoadReport.self, from: data) else {
            loadErrors = [:]
            folderFailures = [:]
            return
        }
        let known = Set(items.map(\.relativePath))
        var map: [String: String] = [:]
        for entry in report.errors {
            var key = entry.module
            if key.hasSuffix(".disabled") { key = String(key.dropLast(9)) }
            if !key.contains("/") && key.contains("__") {
                key = key.replacingOccurrences(of: "__", with: "/")
            }
            if known.contains(key) {
                map[key] = entry.error
            } else if let hit = items.first(where: {
                $0.fileURL.lastPathComponent == (key as NSString).lastPathComponent
            }) {
                // 兼容旧 journal/旧链接名：按文件名兜底，避免整个文件夹都显示不了错误
                map[hit.relativePath] = entry.error
            }
        }
        loadErrors = map
        let visible = Set(items.filter(isItemVisible).map(\.relativePath))
        var counts: [String: Int] = [:]
        for key in map.keys where visible.contains(key) {
            guard let slash = key.firstIndex(of: "/") else { continue }
            counts[String(key[..<slash]), default: 0] += 1
        }
        folderFailures = counts
    }

    /// 后台解析每个模块的 LC_LOAD_DYLIB，标出缺失的依赖。
    /// 只读头部几 KB（见 ModuleInspector），模块再多也不会把内存顶起来。
    private func checkDependencies(force: Bool = false) {
        let snapshot = items
        guard !snapshot.isEmpty else {
            missingDeps = [:]
            folderMissing = [:]
            dependencyScanned = []
            return
        }
        let expected = Set(snapshot.map(\.relativePath))
        // 开关、排序、切换作用域都不会改文件，没必要每次重扫 Mach-O；
        // 只有导入/删除/改名（或显式 force）才需要重新检查。
        if !force && expected == dependencyScanned { return }
        dependencyScanned = expected
        dependencyGeneration += 1
        let generation = dependencyGeneration
        Task.detached(priority: .utility) {
            var result: [String: [ModuleInspector.Dependency]] = [:]
            for item in snapshot {
                let missing = ModuleInspector.missingDependencies(forModuleAt: item.fileURL,
                                                                  isFramework: item.isFramework)
                if !missing.isEmpty { result[item.relativePath] = missing }
            }
            let final = result
            await MainActor.run {
                guard self.dependencyGeneration == generation else { return }
                self.missingDeps = final
                let visible = Set(self.items.filter(self.isItemVisible).map(\.relativePath))
                var counts: [String: Int] = [:]
                for key in final.keys where visible.contains(key) {
                    guard let slash = key.firstIndex(of: "/") else { continue }
                    counts[String(key[..<slash]), default: 0] += 1
                }
                self.folderMissing = counts
            }
        }
    }

    private func loadFailure(for item: ModuleItem) -> String? {
        guard isItemVisible(item) else { return nil }
        return loadErrors[item.relativePath] ?? loadErrors[item.displayName]
    }

    /// 把 dlopen 原文压成一行，并补一句能操作的建议
    private func failureSummary(_ text: String) -> String {
        let short = shortError(text)
        let lower = text.lowercased()
        let hint: String?
        if lower.contains("code signature") || lower.contains("invalid signature")
            || lower.contains("cs_invalid") {
            hint = "签名无效，重新导入或点右上角签名"
        } else if lower.contains("image not found") || lower.contains("library not loaded") {
            hint = "缺依赖，见黄色提示"
        } else if lower.contains("sandbox") || lower.contains("not permitted")
            || lower.contains("permission") || lower.contains("mmap") {
            hint = "内核不接受这个签名：重签仍失败说明证书不是签 SLtool 本体的那张，请到「设置 → 容器签名证书」一键对齐"
        } else {
            hint = nil
        }
        return hint.map { "\(short)（\($0)）" } ?? short
    }

    private func shortError(_ text: String) -> String {
        let first = text.split(separator: "\n").first.map(String.init) ?? text
        return first.count > 120 ? String(first.prefix(120)) + "…" : first
    }

    private func dependencyHint(_ missing: [ModuleInspector.Dependency]) -> String {
        guard let head = missing.first else { return "" }
        let prefix = missing.count > 1 ? "缺 \(missing.count) 个依赖：" : "缺依赖："
        let suffix = head.isJailbreakOnly ? "（需越狱环境）" : ""
        let more = missing.count > 1 ? " 等" : ""
        return prefix + head.shortPath + suffix + more
    }

    /// 递归扫描一个目录，收集 .dylib / .framework，记录相对 Tweaks 的路径
    private func collect(in dir: URL,
                         relativePrefix: String,
                         fm: FileManager,
                         enabledForApp: Set<String>,
                         into result: inout [ModuleItem]) {
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names {
            if name == Self.internalFolder { continue }
            // 禁用（.disabled）的模块只在 App 作用域隐藏：那个模式下列表是"可勾选清单"，
            // 显示一个已全局关闭的模块会让符号链接绕过禁用状态。
            // 全局作用域必须保留它并置灰，否则关掉之后模块从列表消失，
            // 用户再也点不回来，只能去「文件」App 手工改文件名。
            if name.hasSuffix(ModuleItem.disabledSuffix) && isAppScope { continue }
            let url = dir.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }

            if isDirectory.boolValue && !name.hasSuffix(".framework") {
                // 自定义文件夹：递归进去，路径前缀累加
                let childPrefix = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
                collect(in: url, relativePrefix: childPrefix, fm: fm,
                        enabledForApp: enabledForApp, into: &result)
                continue
            }

            let enabled = !name.hasSuffix(ModuleItem.disabledSuffix)
            let baseName = enabled ? name : String(name.dropLast(ModuleItem.disabledSuffix.count))
            let isFramework = isDirectory.boolValue && baseName.hasSuffix(".framework")
            let isTweak = !isDirectory.boolValue && baseName.hasSuffix(".dylib")
            guard isFramework || isTweak else { continue }

            let relativePath = relativePrefix.isEmpty ? baseName : "\(relativePrefix)/\(baseName)"
            result.append(ModuleItem(fileURL: url,
                                     relativePath: relativePath,
                                     isFolder: isDirectory.boolValue,
                                     isFramework: isFramework,
                                     isTweak: isTweak,
                                     isEnabled: enabled,
                                     enabledForApp: enabledForApp.contains(relativePath)))
        }
    }

    private func setGlobalEnabled(_ item: ModuleItem, enabled: Bool) {
        guard item.isEnabled != enabled else { return }
        let fm = FileManager.default
        let newName = enabled ? item.displayName : item.displayName + ModuleItem.disabledSuffix
        let destination = item.fileURL.deletingLastPathComponent().appendingPathComponent(newName)
        do {
            // 历史遗留的同名两份（同一个 dylib 在根目录和某个文件夹各放一份）会让
            // move 直接抛「已存在同名项目」。开关以当前这行为准，先清掉目标再改名。
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: item.fileURL, to: destination)
            // 这里不清理各 App 的链接：文件只是临时改名成 .disabled，
            // 链接目标会在重新启用后恢复，保留链接等于保留各 App 的勾选。
            // 悬空链接在启动时会被 launchModuleBinaries 跳过，不影响加载；
            // 真正删除文件时（remove）才统一清理。
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func remove(_ item: ModuleItem) {
        do {
            try FileManager.default.removeItem(at: item.fileURL)
            AppTweakStore.pruneBrokenLinks()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        reload(forceDependencyScan: true)
    }

    /// 删除非模块文件（资源、配置等），不涉及插件勾选
    private func removeOtherFile(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        reload()
    }

    /// 重命名模块：AppTweakStore 会同步把所有 App 指向它的符号链接迁到新路径。
    /// displayName 在全局禁用时已去掉 .disabled 后缀，所以传 relativePath（同样不含后缀）。
    private func rename(_ item: ModuleItem, to rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard name != "ByApp", !name.contains("/") else {
            error = "名称不能是 ByApp，也不能包含 /"
            return
        }
        // 扩展名必须保留，否则 TweakLoader 扫不到这个模块
        let requiredExt = item.isFramework ? ".framework" : ".dylib"
        let finalName = name.hasSuffix(requiredExt) ? name : name + requiredExt
        // 保留原文件夹前缀：文件夹里的模块重命名后仍留在原文件夹
        let prefix = item.relativePath.contains("/")
            ? String(item.relativePath.dropLast(item.displayName.count + 1)) : ""
        let newRelative = prefix.isEmpty ? finalName : "\(prefix)/\(finalName)"
        if AppTweakStore.rename(from: item.relativePath, to: newRelative) {
            error = nil
            withAnimation { toast = "已重命名为 \(name)" }
        } else {
            error = "重命名失败：同名插件已存在或文件不可写"
        }
        reload(forceDependencyScan: true)
    }

    /// 创建文件夹（替代原来会闪退的 UIDocumentPicker 选目录）
    private func createFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        newFolderName = ""
        guard !name.isEmpty else { return }
        guard name != Self.internalFolder, !name.contains("/") else {
            error = "文件夹名不能是 \(Self.internalFolder)，也不能包含 /"
            return
        }
        let dir = Self.root.appendingPathComponent(name, isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) {
            error = "文件夹「\(name)」已经存在"
            return
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            error = nil
            withAnimation { toast = "已创建文件夹「\(name)」" }
        } catch {
            self.error = error.localizedDescription
        }
        reload()
    }

    private func install(_ urls: [URL]) async {
        let fm = FileManager.default
        // 导入到选定文件夹（或根目录）
        let targetDir = importFolder.isEmpty
            ? Self.root
            : Self.root.appendingPathComponent(importFolder, isDirectory: true)
        try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        defer { importFolder = "" }
        var failures: [String] = []
        var imported: [String] = []
        var moved: [String] = []
        let targetLabel = importFolder.isEmpty ? "根目录" : importFolder

        for url in urls {
            // 先拿访问权限：后面要读文件内容判断「是不是同一个文件」
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            let fileName = url.lastPathComponent
            let targetRelative = importFolder.isEmpty ? fileName : "\(importFolder)/\(fileName)"
            let matches = AppTweakStore.findModules(named: fileName)

            do {
                if let existing = matches.first(where: { $0.relativePath == targetRelative }) {
                    // 目标位置已有同名文件：只替换这一份
                    let destination = targetDir.appendingPathComponent(fileName)
                    if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                    // 旧文件可能带 .disabled，路径和 destination 不同，一并清掉
                    if existing.url.path != destination.path,
                       fm.fileExists(atPath: existing.url.path) {
                        try fm.removeItem(at: existing.url)
                    }
                    try fm.copyItem(at: url, to: destination)
                    imported.append(fileName)
                } else if let identical = matches.first(where: {
                    fm.contentsEqual(atPath: url.path, andPath: $0.url.path)
                }) {
                    if isAppScope {
                        // App 作用域只勾选、不搬文件：这个文件可能同时被别的 App 使用。
                        // 根目录模块是全局的，无法按 App 勾选，这里直接说明。
                        if !identical.relativePath.contains("/") {
                            withAnimation { toast = "「\(fileName)」已在全局库根目录，对所有应用生效" }
                        } else if let app,
                                  AppTweakStore.set(identical.relativePath, enabled: true, for: app) {
                            withAnimation { toast = "「\(fileName)」已在库里，已为当前 App 勾选" }
                        }
                    } else if importFolder.isEmpty {
                        // 单独导入的同内容文件：保持原位置不动，避免把文件夹里的插件挪出来
                        withAnimation { toast = "「\(fileName)」已在库里（\(identical.relativePath)），未重复导入" }
                    } else if AppTweakStore.moveModule(relativePath: identical.relativePath, toFolder: importFolder) {
                        // 用户在文件夹页重新选了库里的同一个文件：按「归类」搬过去
                        moved.append(identical.relativePath)
                    } else {
                        failures.append("「\(fileName)」从 \(identical.relativePath) 移到\(targetLabel)失败")
                    }
                } else if !matches.isEmpty {
                    // 同名但内容不同：别处的插件保持不动，这份另存一个名字
                    let unique = uniqueFileName(fileName, in: targetDir)
                    try fm.copyItem(at: url, to: targetDir.appendingPathComponent(unique))
                    imported.append(unique)
                } else {
                    // 任意文件：目标位置已有同名文件时，内容相同就跳过，不同则另存
                    let destination = targetDir.appendingPathComponent(fileName)
                    if fm.fileExists(atPath: destination.path) {
                        if fm.contentsEqual(atPath: url.path, andPath: destination.path) {
                            withAnimation { toast = "「\(fileName)」已在库里，未重复导入" }
                        } else {
                            let unique = uniqueFileName(fileName, in: targetDir)
                            try fm.copyItem(at: url, to: targetDir.appendingPathComponent(unique))
                            imported.append(unique)
                        }
                    } else {
                        try fm.copyItem(at: url, to: destination)
                        imported.append(fileName)
                    }
                }
            } catch {
                failures.append("\(fileName)：\(error.localizedDescription)。可尝试在「文件」App 里重新导出后再导入")
            }
        }

        // App 作用域从「应用插件」页导入：只有导入到文件夹的模块才能单独勾选；
        // 导入到根目录的模块是全局的，对所有应用生效，这里只做提示。
        var importedGlobally = false
        if isAppScope, let app {
            for name in imported where name.hasSuffix(".dylib") || name.hasSuffix(".framework") {
                let relative = importFolder.isEmpty ? name : "\(importFolder)/\(name)"
                if relative.contains("/") {
                    _ = AppTweakStore.set(relative, enabled: true, for: app)
                } else {
                    importedGlobally = true
                }
            }
        }
        // 兑现文件夹开关：之前在空文件夹上关过，新导入的插件必须继承那个状态。
        // 根目录导入不碰文件夹偏好，避免"单独导入的插件"被别的文件夹状态影响。
        if !importFolder.isEmpty {
            AppTweakStore.applyFolderPreferences(in: importFolder)
        }
        reload(forceDependencyScan: true)

        var messages: [String] = []
        if !moved.isEmpty {
            messages.append("已将 \(moved.joined(separator: "、")) 移到\(targetLabel)")
        }
        if !imported.isEmpty {
            messages.append("已导入 \(imported.count) 个文件")
        }
        if importedGlobally {
            messages.append("根目录插件对所有应用生效")
        }
        if !messages.isEmpty {
            withAnimation { toast = messages.joined(separator: "；") }
        }

        // 部分失败时，成功的那些仍然要签名，不能因为一个坏文件整批不签
        if !imported.isEmpty {
            await signAll(only: Set(imported))
        }
        if !failures.isEmpty {
            error = failures.joined(separator: "\n")
        }
    }

    /// 目标文件夹已有同名文件时，生成 `name-2.dylib` 这样的可用名字。
    private func uniqueFileName(_ fileName: String, in dir: URL) -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent(fileName).path) else { return fileName }
        let ns = fileName as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            if !fm.fileExists(atPath: dir.appendingPathComponent(candidate).path) { return candidate }
            index += 1
        }
    }

    private func signAll(only fileNames: Set<String>? = nil) async {
        let targets: [ModuleItem]
        if let fileNames {
            targets = items.filter {
                fileNames.contains($0.displayName) || fileNames.contains($0.fileURL.lastPathComponent)
            }
        } else {
            targets = items
        }
        let paths = targets.flatMap(\.machoPaths)
        guard !paths.isEmpty else {
            withAnimation { toast = "没有需要签名的模块" }
            return
        }
        signing = true
        defer { signing = false }
        do {
            try await ModuleSigner.sign(paths: paths, account: model.account)
            error = nil
            withAnimation { toast = "已用容器证书签名 \(paths.count) 个模块" }
        } catch {
            let message = "签名失败：\(error.localizedDescription)"
            if let existing = self.error, !existing.isEmpty {
                self.error = existing + "\n" + message
            } else {
                self.error = message
            }
        }
    }
}
