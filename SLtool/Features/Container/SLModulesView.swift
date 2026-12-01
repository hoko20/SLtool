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
struct SLModulesView: View {
    /// nil = 全局模块管理；非 nil = 只管理这个 App 的生效模块
    let app: ContainerApp?

    @ObservedObject private var model = AppModel.shared
    @ObservedObject private var manager = ContainerManager.shared

    @State private var items: [ModuleItem] = []
    @State private var showPicker = false
    @State private var showFolderPicker = false
    @State private var signing = false
    @State private var error: String?
    @State private var toast: String?

    private static let root: URL = AppPaths.documents
        .appendingPathComponent("Tweaks", isDirectory: true)
    private static let disabledSuffix = ".disabled"

    /// 给 APP 页的快捷入口用的默认构造（全局模式）
    init(app: ContainerApp? = nil) {
        self.app = app
    }

    struct ModuleItem: Identifiable, Hashable {
        let fileURL: URL
        let isFolder: Bool
        let isFramework: Bool
        let isTweak: Bool
        let isEnabled: Bool
        /// 按 App 模式下，这个模块是否被当前 App 勾选
        let enabledForApp: Bool

        var id: String { fileURL.path }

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
                                      : (item.isTweak ? "building.columns.fill" : "doc.fill"))
                                    .font(.system(size: 15))
                                    .foregroundStyle(SLTheme.accent)
                                    .frame(width: 22)

                                Text(item.displayName)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)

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
                            showPicker = true
                        } label: {
                            Label("选择文件", systemImage: "doc.badge.plus")
                        }
                        Button {
                            showFolderPicker = true
                        } label: {
                            Label("选择文件夹", systemImage: "folder.badge.plus")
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
            .sheet(isPresented: $showFolderPicker) {
                // UTType.folder 让 UIDocumentPicker 进入目录选择模式
                DocumentPicker(types: [.folder], asCopy: true, onPick: { url in
                    showFolderPicker = false
                    Task { await installFolder(url) }
                })
                .ignoresSafeArea()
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
                    let ok = AppTweakStore.set(item.displayName, enabled: newValue, for: app)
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
        let enabledForApp = app.map { AppTweakStore.enabledModuleNames(for: $0) } ?? []
        let names = (try? fm.contentsOfDirectory(atPath: Self.root.path)) ?? []
        items = names.compactMap { name in
            // ByApp 是内部目录，不在模块列表里显示
            guard name != "ByApp" else { return nil }
            let url = Self.root.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
            let enabled = !name.hasSuffix(ModuleItem.disabledSuffix)
            let baseName = enabled ? name : String(name.dropLast(ModuleItem.disabledSuffix.count))
            return ModuleItem(fileURL: url,
                              isFolder: isDirectory.boolValue,
                              isFramework: isDirectory.boolValue && baseName.hasSuffix(".framework"),
                              isTweak: !isDirectory.boolValue && baseName.hasSuffix(".dylib"),
                              isEnabled: enabled,
                              enabledForApp: enabledForApp.contains(baseName))
        }
        .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private func setGlobalEnabled(_ item: ModuleItem, enabled: Bool) {
        guard item.isEnabled != enabled else { return }
        let newName = enabled ? item.displayName : item.displayName + ModuleItem.disabledSuffix
        let destination = Self.root.appendingPathComponent(newName)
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

    private func install(_ urls: [URL]) async {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.root, withIntermediateDirectories: true)
        var failures: [String] = []

        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let destination = Self.root.appendingPathComponent(url.lastPathComponent)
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

    /// 从文件夹导入：把里面的 .dylib / .framework 逐个复制到全局库（只取一层，避免嵌套过深）
    private func installFolder(_ url: URL) async {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.root, withIntermediateDirectories: true)
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let children = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        let modules = children.filter { child in
            child.pathExtension.lowercased() == "dylib" || child.pathExtension.lowercased() == "framework"
        }
        guard !modules.isEmpty else {
            error = "这个文件夹里没有找到 .dylib 或 .framework"
            return
        }

        var failures: [String] = []
        for child in modules {
            let destination = Self.root.appendingPathComponent(child.lastPathComponent)
            do {
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.copyItem(at: child, to: destination)
            } catch {
                failures.append("\(child.lastPathComponent)：\(error.localizedDescription)")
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
