import SwiftUI
import ZIPFoundation

/// 解密产物索引：列出已砸壳成功、可复用的 IPA 产物。
/// 数据来自 SLDecryptIndex（源包内容指纹 → 产物），不读取 IPA 本体，列出很快。
struct SLDecryptArtifactsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var artifacts: [SLDecryptArtifact] = []
    @State private var deleteTarget: SLDecryptArtifact?

    private var outDir: URL { AppPaths.storeDecrypt }

    var body: some View {
        List {
            Section {
                if artifacts.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("还没有解密产物").font(.system(size: 12, weight: .medium))
                        Text("对带 FairPlay 加密的 IPA 砸壳成功后，产物会登记在这里；再次解密同一个包会直接复用，不重复耗时。")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                ForEach(artifacts) { item in
                    artifactRow(item)
                }
            } header: {
                Text("已解密产物（\(artifacts.count)）")
            } footer: {
                Text("产物按源包内容指纹区分，同名不同内容的包各留一份。再次解密未变化的源包会命中复用。删除只删产物文件与索引，不影响已安装应用。")
                    .font(.system(size: 10.5))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("解密产物")
        .navigationBarTitleDisplayMode(.inline)
        .task { reload() }
        .refreshable { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .slCacheDidClean)) { _ in reload() }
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
                fileAction(icon: "folder.badge.plus", label: "导出", tint: .secondary) {
                    export(url)
                }
                fileAction(icon: "app.badge.checkmark", label: "原生", tint: SLTheme.success) {
                    Task { await nativeInstall(url) }
                }
                fileAction(icon: "trash", label: "删除", tint: SLTheme.danger) {
                    deleteTarget = item
                }
            }
        }
        .padding(.vertical, 8)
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

    private func export(_ url: URL) {
        Task {
            do {
                let saved = try await Task.detached(priority: .utility) {
                    let fm = FileManager.default
                    let dir = AppPaths.documents.appendingPathComponent("SLtool-导出", isDirectory: true)
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    let dest = dir.appendingPathComponent(url.lastPathComponent)
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.copyItem(at: url, to: dest)
                    return dest
                }.value
                model.banner = "已导出到「文件」App：\(saved.lastPathComponent)"
            } catch {
                model.banner = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private func nativeInstall(_ url: URL) async {
        // 解密产物是原开发者签名，走原生安装（正版直装通道）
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
