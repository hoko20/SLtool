import SwiftUI
import UniformTypeIdentifiers

/// 容器模块（dylib 注入）管理页。
///
/// 对应 LiveContainer 原版的 LCTweaksView：模块统一放在 ~/Documents/Tweaks，
/// 运行时由 LCBootstrap 设置 LC_GLOBAL_TWEAKS_FOLDER，TweakLoader 在 guest
/// dlopen 之后、进入 main 之前逐个 dlopen。禁用的模块只是把文件名加上
/// `.disabled` 后缀，TweakLoader 会跳过它。
struct SLModulesView: View {
    @ObservedObject private var model = AppModel.shared

    @State private var items: [ModuleItem] = []
    @State private var showPicker = false
    @State private var signing = false
    @State private var error: String?
    @State private var toast: String?

    private static let root: URL = AppPaths.documents
        .appendingPathComponent("Tweaks", isDirectory: true)
    private static let disabledSuffix = ".disabled"

    struct ModuleItem: Identifiable, Hashable {
        let fileURL: URL
        let isFolder: Bool
        let isFramework: Bool
        let isTweak: Bool
        let isEnabled: Bool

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

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if items.isEmpty {
                        SLEmptyState(icon: "building.columns",
                                     title: "还没有模块",
                                     message: "点右上角 + 导入 .dylib 或 .framework，导入后自动用容器证书签名")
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

                                Toggle("", isOn: Binding(
                                    get: { item.isEnabled },
                                    set: { setEnabled(item, enabled: $0) }
                                ))
                                .labelsHidden()
                                .tint(SLTheme.accent)
                            }
                            .opacity(item.isEnabled ? 1 : 0.45)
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
                    Text("模块在容器应用启动时注入，对所有容器应用生效。禁用不会删除文件；"
                         + "dylib 必须和 SLtool 用同一张证书签名，导入时会自动签。")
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
            .navigationTitle("模块管理")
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
                    Button {
                        showPicker = true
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
            .task { reload() }
        }
    }

    private var moduleTypes: [UTType] {
        [UTType(filenameExtension: "dylib"), UTType(filenameExtension: "framework")]
            .compactMap { $0 }
    }

    // MARK: - 动作

    private func reload() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: Self.root.path) {
            try? fm.createDirectory(at: Self.root, withIntermediateDirectories: true)
        }
        let names = (try? fm.contentsOfDirectory(atPath: Self.root.path)) ?? []
        items = names.compactMap { name in
            let url = Self.root.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
            let enabled = !name.hasSuffix(ModuleItem.disabledSuffix)
            let baseName = enabled ? name : String(name.dropLast(ModuleItem.disabledSuffix.count))
            return ModuleItem(fileURL: url,
                              isFolder: isDirectory.boolValue,
                              isFramework: isDirectory.boolValue && baseName.hasSuffix(".framework"),
                              isTweak: !isDirectory.boolValue && baseName.hasSuffix(".dylib"),
                              isEnabled: enabled)
        }
        .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private func setEnabled(_ item: ModuleItem, enabled: Bool) {
        guard item.isEnabled != enabled else { return }
        let newName = enabled ? item.displayName : item.displayName + ModuleItem.disabledSuffix
        let destination = Self.root.appendingPathComponent(newName)
        do {
            try FileManager.default.moveItem(at: item.fileURL, to: destination)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        reload()
    }

    private func remove(_ item: ModuleItem) {
        do {
            try FileManager.default.removeItem(at: item.fileURL)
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
