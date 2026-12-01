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
/// 模块可以按自定义文件夹归类：Tweaks 根目录下除 ByApp 外的子目录都是文件夹，
/// TweakLoader 只加载根目录的模块 + 当前 App 选中文件夹里的模块（递归）。
struct SLModulesView: View {
    /// nil = 全局模块管理；非 nil = 只管理这个 App 的生效模块
    let app: ContainerApp?

    @ObservedObject private var model = AppModel.shared
    @ObservedObject private var manager = ContainerManager.shared

    @State private var items: [ModuleItem] = []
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

    private static let root: URL = AppPaths.documents
        .appendingPathComponent("Tweaks", isDirectory: true)
    private static let disabledSuffix = ".disabled"
    /// ByApp 是内部目录，不在模块列表显示
    private static let internalFolder = "ByApp"

    /// 给 APP 页的快捷入口用的默认构造（全局模式）
    init(app: ContainerApp? = nil) {
        self.app = app
    }

    struct ModuleItem: Identifiable, Hashable {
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

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if items.isEmpty {
                        SLEmptyState(icon: "building.columns",
                                     title: "还没有模块",
                                     message: isAppScope
                                        ? "点右上角 + 导入模块，导入后在这里勾选对本应用生效"
                                        : "点右上角 + 导入 .dylib 或 .framework，导入后自动用容器证书签名")
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(items) { item in
                            HStack(spacing: 10) {
                                Image(systemName: item.isFramework
                                      ? "shippingbox.fill"
                                      : (item.isTweak ? "building.columns.fill" : "folder.fill"))
                                    .font(.system(size: 15))
                                    .foregroundStyle(SLTheme.accent)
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
                                }

                                Spacer(minLength: 8)

                                Toggle("", isOn: toggleBinding(for: item))
                                    .labelsHidden()
                                    .tint(SLTheme.accent)
                            }
                            .opacity(toggleOn(for: item) ? 1 : 0.45)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    remove(item)
                                } label: {
                                    Label("移除", systemImage: "trash")
                                }
                            }
                            .listRowBackground(Color.clear)
                        }
                    }
                } footer: {
                    Text(isAppScope
                         ? "勾选后只对「\(app?.name ?? "")」生效，模块文件本身仍在全局库里，不会复制。"
                         + "关闭不会删除文件；dylib 必须和 SLtool 用同一张证书签名，导入时会自动签。"
                         : "这里勾选的模块对所有容器应用生效；也可以在单个应用的设置里只给它启用某些模块。"
                         + "禁用不会删除文件；dylib 必须和 SLtool 用同一张证书签名，导入时会自动签。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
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
            .navigationTitle(isAppScope ? "应用模块" : "模块管理")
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
            .toolbar {
                if !isAppScope {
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
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            importFolder = ""
                            showPicker = true
                        } label: {
                            Label("导入文件", systemImage: "doc.badge.plus")
                        }
                        if !folders.isEmpty {
                            Menu("导入到文件夹") {
                                ForEach(folders, id: \.self) { folder in
                                    Button(folder) {
                                        importFolder = folder
                                        showPicker = true
                                    }
                                }
                            }
                        }
                        Button {
                            showCreateFolder = true
                        } label: {
                            Label("创建文件夹", systemImage: "folder.badge.plus")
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
                Text("文件夹建在模块库根目录，可把相关模块归类放一起。创建后可用「文件」App 把模块移进去。")
            }
            .task { reload() }
        }
    }

    private var moduleTypes: [UTType] {
        [UTType(filenameExtension: "dylib"), UTType(filenameExtension: "framework")]
            .compactMap { $0 }
    }

    private func toggleOn(for item: ModuleItem) -> Bool {
        isAppScope ? item.enabledForApp : item.isEnabled
    }

    private func toggleBinding(for item: ModuleItem) -> Binding<Bool> {
        Binding(
            get: { toggleOn(for: item) },
            set: { newValue in
                if isAppScope, let app {
                    let ok = AppTweakStore.set(item.relativePath, enabled: newValue, for: app)
                    if !ok { error = "勾选失败：全局库里找不到 \(item.displayName)" }
                } else {
                    setGlobalEnabled(item, enabled: newValue)
                }
                reload()
            }
        )
    }

    // MARK: - 动作

    private func reload() {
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

        let enabledForApp = app.map { AppTweakStore.enabledModuleNames(for: $0) } ?? []
        // 递归收集：根目录 + 自定义文件夹里的模块（跳过 ByApp 内部目录）
        var found: [ModuleItem] = []
        collect(in: Self.root, relativePrefix: "", fm: fm,
                enabledForApp: enabledForApp, into: &found)
        items = found
            .sorted { $0.relativePath.localizedCaseInsensitiveCompare($1.relativePath) == .orderedAscending }
    }

    /// 递归扫描一个目录，收集 .dylib / .framework，记录相对 Tweaks 的路径
    private func collect(in dir: URL,
                         relativePrefix: String,
                         fm: FileManager,
                         enabledForApp: Set<String>,
                         into result: inout [ModuleItem]) {
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names {
            // 内部目录不显示；.disabled 的模块在所有作用域都被禁用，
            // 从列表里剔除，避免 App 模式勾选后因符号链接名不带 .disabled 被 TweakLoader 重新加载
            if name == Self.internalFolder { continue }
            if name.hasSuffix(ModuleItem.disabledSuffix) { continue }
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
        let newName = enabled ? item.displayName : item.displayName + ModuleItem.disabledSuffix
        let destination = item.fileURL.deletingLastPathComponent().appendingPathComponent(newName)
        do {
            try FileManager.default.moveItem(at: item.fileURL, to: destination)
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
        reload()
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

        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let destination = targetDir.appendingPathComponent(url.lastPathComponent)
            do {
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.copyItem(at: url, to: destination)
            } catch {
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }

        reload()
        if failures.isEmpty {
            await signAll()
        } else {
            error = failures.joined(separator: "\n")
        }
    }

    private func signAll() async {
        let paths = items.flatMap(\.machoPaths)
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
            self.error = error.localizedDescription
        }
    }
}
