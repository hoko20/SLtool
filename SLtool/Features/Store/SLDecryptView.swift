import SwiftUI
import ZIPFoundation
import UniformTypeIdentifiers

/// 砸壳解密统一入口：解密产物列表 + 导入 IPA 解密。
/// 右上角「导入 IPA」直接选包解密；列表支持左滑分享 / 重命名 / 删除，
/// 左滑样式与下载账号列表一致（trailing / allowsFullSwipe=false / Label+tint）。
struct SLDecryptView: View {
    @EnvironmentObject private var model: AppModel

    @State private var artifacts: [SLDecryptArtifact] = []
    @State private var deleteTarget: SLDecryptArtifact?
    @State private var renameTarget: SLDecryptArtifact?
    @State private var renameText = ""
    @State private var decryptTarget: StoreDecryptTarget?
    @State private var showIPAImporter = false
    @State private var resignTarget: SLDecryptArtifact?

    var body: some View {
        List {
            Section {
                if artifacts.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("还没有解密产物").font(.system(size: 12, weight: .medium))
                        Text("点右上角「导入 IPA」选择带 FairPlay 加密的安装包；成功后的产物登记在这里，再次解密同一个包会直接复用。")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                ForEach(artifacts) { item in
                    artifactRow(item)
                }
            } header: {
                Text("解密产物（\(artifacts.count)）")
            } footer: {
                Text("产物按源包内容指纹区分，同名不同内容的包各留一份。左滑可分享 / 重命名 / 删除；删除只删产物文件与索引，不影响已安装应用。")
                    .font(.system(size: 10.5))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("砸壳解密")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showIPAImporter = true } label: {
                    Label("导入 IPA", systemImage: "square.and.arrow.down")
                        .font(.system(size: 12.5, weight: .medium))
                }
            }
        }
        .task { reload() }
        .refreshable { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .slCacheDidClean)) { _ in reload() }
        .sheet(item: $decryptTarget) { target in
            StoreDecryptSheet(target: target).environmentObject(model)
        }
        .fileImporter(isPresented: $showIPAImporter,
                      allowedContentTypes: ipaContentTypes,
                      allowsMultipleSelection: false) { result in
            Task { await importIPAForDecrypt(result) }
        }
        .alert("重命名产物", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("文件名（无需 .ipa）", text: $renameText)
            Button("保存") { performRename() }
            Button("取消", role: .cancel) { renameTarget = nil }
        } message: {
            Text("只改产物文件名，内容与安装状态不变。")
        }
        .overlay {
            if let target = deleteTarget {
                SLConfirmDialog(
                    title: "删除解密产物？",
                    message: "将删除「\(target.appName.isEmpty ? target.outputName : target.appName)」的解密 IPA 与索引记录，无法恢复。",
                    confirmTitle: "删除",
                    confirmRole: .destructive
                ) {
                    let url = SLDecryptIndex.outputURL(for: target)
                    try? FileManager.default.removeItem(at: url)
                    SLDecryptIndex.remove(outputName: target.outputName)
                    deleteTarget = nil
                    reload()
                    model.banner = "已删除解密产物"
                } onCancel: { deleteTarget = nil }
            } else if let target = resignTarget {
                SLConfirmDialog(
                    title: "导入到我的应用并重签安装？",
                    message: "这与「我的应用 → + 导入 IPA」是同一套流程：用当前签名证书改写这个已解密的 IPA，Bundle ID 会加上团队后缀，与正版签名不同。需要已登录签名账号并导入配对文件。确认继续吗？",
                    confirmTitle: "重签安装",
                    confirmRole: .destructive
                ) {
                    let url = SLDecryptIndex.outputURL(for: target)
                    resignTarget = nil
                    Task { await resignAndInstall(url) }
                } onCancel: { resignTarget = nil }
            }
        }
    }

    private func reload() {
        artifacts = SLDecryptIndex.reconcile()
    }

    @ViewBuilder
    private func artifactRow(_ item: SLDecryptArtifact) -> some View {
        let url = SLDecryptIndex.outputURL(for: item)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "lock.open.fill")
                    .font(.system(size: 14)).foregroundStyle(SLTheme.success)
                Text(item.appName.isEmpty ? item.outputName : item.appName)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
            }
            Text("\(item.bundleID.isEmpty ? "包名未知" : item.bundleID) · \(item.version.isEmpty ? "版本未知" : item.version)")
                .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            Text("\(item.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: item.outputBytes, countStyle: .file)) · 解密 \(item.decryptedCount) 个二进制")
                .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
            HStack(spacing: 0) {
                fileAction(icon: "square.and.arrow.up", label: "分享", tint: .secondary) {
                    SLSharePresenter.present(SLShareItem([url]))
                }
                fileAction(icon: "app.badge.checkmark", label: "安装", tint: SLTheme.accentDeep) {
                    Task { await install(item) }
                }
                // 已砸壳产物可用当前证书重签，走「我的应用 → +」同一套 InstallPipeline。
                fileAction(icon: "signature", label: "重签", tint: SLTheme.accent) {
                    resignTarget = item
                }
                fileAction(icon: "pencil", label: "重命名", tint: SLTheme.accent) {
                    renameTarget = item
                    renameText = item.outputName
                }
                fileAction(icon: "trash", label: "删除", tint: SLTheme.danger) {
                    deleteTarget = item
                }
            }
        }
        .padding(.vertical, 8)
        // 左滑样式对齐下载账号列表：trailing / 不允许全滑 / Label + tint。
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                SLSharePresenter.present(SLShareItem([url]))
            } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            .tint(SLTheme.accent)

            Button {
                renameTarget = item
                renameText = item.outputName
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(SLTheme.tertiary)

            Button(role: .destructive) {
                deleteTarget = item
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func fileAction(icon: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium)).foregroundStyle(tint)
                Text(label).font(.system(size: 9)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
    }

    private func performRename() {
        guard let target = renameTarget else { return }
        do {
            _ = try SLDecryptIndex.rename(artifact: target, to: renameText)
            model.banner = "已重命名产物"
        } catch {
            model.banner = "重命名失败：\(error.localizedDescription)"
        }
        renameTarget = nil
        reload()
    }

    // MARK: - 导入 IPA 解密

    /// IPA 文件导入类型：优先用系统 .ipa UTI，取不到时用通用 data 兜底。
    private var ipaContentTypes: [UTType] {
        var types: [UTType] = []
        if let ipa = UTType(filenameExtension: "ipa") { types.append(ipa) }
        types.append(.data)
        return types
    }

    /// 从文件 App 导入 IPA：先复制到 storeWork 临时区（安全作用域只在读取期间有效），
    /// 再交给共享的解密 sheet。只认 .ipa 扩展，其它文件直接提示。
    private func importIPAForDecrypt(_ result: Result<[URL], Error>) async {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            guard url.startAccessingSecurityScopedResource() else {
                model.banner = "无法读取所选文件"
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }
            let name = url.lastPathComponent
            guard name.lowercased().hasSuffix(".ipa") else {
                model.banner = "请选择 .ipa 安装包"
                return
            }
            do {
                let dir = AppPaths.storeWork.appendingPathComponent("ImportedForDecrypt", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let dest = dir.appendingPathComponent("\(UUID().uuidString).ipa")
                try FileManager.default.copyItem(at: url, to: dest)
                decryptTarget = StoreDecryptTarget(fileURL: dest, displayName: name, isTemporary: true)
            } catch {
                model.banner = "导入 IPA 失败：\(error.localizedDescription)"
            }
        case .failure(let err):
            model.banner = "导入 IPA 失败：\(err.localizedDescription)"
        }
    }

    // MARK: - 安装

    /// 「安装」按钮按设置里的安装方式分派：原生直装 / 重签侧载。
    private func install(_ artifact: SLDecryptArtifact) async {
        let url = SLDecryptIndex.outputURL(for: artifact)
        switch model.settings.storeInstallMethod {
        case .native:
            await nativeInstall(url)
        case .resign:
            resignTarget = artifact
        }
    }

    /// 重签安装：与「我的应用 → + 导入 IPA」同一套 InstallPipeline。
    private func resignAndInstall(_ url: URL) async {
        do {
            try await model.install(ipa: url)
        } catch {
            model.banner = "重签安装失败：\(error.localizedDescription)"
        }
    }

    private func nativeInstall(_ url: URL) async {
        // 解密产物是原开发者签名，走原生安装（正版直装通道）
        guard await SLNativeInstaller.probeTunnel() else {
            model.banner = SLNativeInstaller.tunnelHint
            return
        }
        guard let pairing = model.pairing else {
            model.banner = "请先导入 RPPairing 远程配对文件"
            return
        }
        guard SLNativeInstaller.isAvailable else {
            model.banner = "当前构建不含原生安装组件，请重新构建"
            return
        }
        guard SLNativeInstaller.isSystemVersionSupported() else {
            model.banner = "原生安装需要 iOS 17.4 及以上"
            return
        }
        do {
            let pairingFile = try SLNativeInstaller.preparePairingFile(pairing.content)
            let outcome = try await SLNativeInstaller.install(package: url,
                                                              bundleID: readBundleID(from: url),
                                                              pairingFile: pairingFile) { _ in }
            model.banner = outcome.upgraded ? "已升级安装" : "原生安装完成"
        } catch {
            model.banner = "原生安装失败：\(error.localizedDescription)"
        }
    }

    private func readBundleID(from ipa: URL) -> String {
        guard let archive = Archive(url: ipa, accessMode: .read),
              let entry = archive.first(where: { $0.path.hasSuffix(".app/Info.plist") }) else { return "" }
        var data = Data()
        _ = try? archive.extract(entry) { data.append($0) }
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let identifier = plist["CFBundleIdentifier"] as? String else { return "" }
        return identifier
    }
}
