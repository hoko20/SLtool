import SwiftUI
import ZIPFoundation
import UniformTypeIdentifiers

/// 砸壳解密的目标：既可以是商店已下载的 IPA，也可以是用户从文件 App 导入的 IPA。
/// `isTemporary` 为 true 时解密结束后删除源副本（外部导入放进 storeWork 的临时文件）。
private struct DecryptTarget: Identifiable {
    let id = UUID()
    let fileURL: URL
    let displayName: String
    let isTemporary: Bool
}

/// 商店下载中心：进行中的任务 + 持久化的已下载 IPA 列表。
/// 任务记录只在本次使用内保留；IPA 本体从目录读取，重启 App 仍能列出、安装、分享。
struct StoreDownloadsView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var downloads = StoreDownloadCenter.shared
    @StateObject private var library = StoreDownloadLibrary.shared
    @StateObject private var accountStore = StoreAccountStore.shared

    @State private var renameTarget: StoreDownloadedFile?
    @State private var renameText = ""
    @State private var deleteTarget: StoreDownloadedFile?
    @State private var showClearConfirm = false
    @State private var decryptTarget: DecryptTarget?
    @State private var decryptProgress: SLDecryptProgress?
    @State private var decryptLog: [SLDecryptLine] = []
    @State private var decryptRunning = false
    @State private var showIPAImporter = false

    var body: some View {
        List {
            tasksSection
            filesSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("下载任务")
        .navigationBarTitleDisplayMode(.inline)
        .task { library.reload() }
        .onReceive(NotificationCenter.default.publisher(for: .slCacheDidClean)) { _ in
            library.reload()
        }
        .overlay {
            if let target = deleteTarget {
                SLConfirmDialog(
                    title: "删除 IPA？",
                    message: "将删除「\(target.displayName)」的 IPA 文件和索引，无法恢复。已安装到设备上的应用不受影响。",
                    confirmTitle: "删除",
                    confirmRole: .destructive
                ) {
                    library.delete(target)
                    deleteTarget = nil
                    model.banner = "已删除 IPA"
                } onCancel: {
                    deleteTarget = nil
                }
            } else if showClearConfirm {
                SLConfirmDialog(
                    title: "清除任务记录？",
                    message: "只清除本次使用中的已完成/失败记录，不影响下方已下载的 IPA 文件。",
                    confirmTitle: "清除",
                    confirmRole: .destructive
                ) {
                    downloads.clearFinished()
                    showClearConfirm = false
                } onCancel: {
                    showClearConfirm = false
                }
            }
        }
        .alert("重命名 IPA", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("文件名（无需 .ipa）", text: $renameText)
            Button("保存") { performRename() }
            Button("取消", role: .cancel) { renameTarget = nil }
        } message: {
            Text("只改文件名，IPA 内容与安装状态不变。")
        }
        .sheet(item: $decryptTarget) { target in
            decryptSheet(target)
        }
        .fileImporter(isPresented: $showIPAImporter,
                      allowedContentTypes: ipaContentTypes,
                      allowsMultipleSelection: false) { result in
            Task { await importIPAForDecrypt(result) }
        }
    }

    private func decryptSheet(_ target: DecryptTarget) -> some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("砸壳解密").font(.system(size: 17, weight: .semibold))
                Text(target.displayName).font(.system(size: 12)).foregroundStyle(.secondary)
                if let progress = decryptProgress {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear).tint(SLTheme.accent)
                    Text("\(progress.phase) · \(progress.detail)")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("适用边界").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Text("• 只对从 App Store 下载、带 FairPlay 加密的 IPA 有效；已解密或自签的包会原样复制，不会损坏。")
                    Text("• 需要下载该 App 的 Apple ID 曾在系统「App Store」登录过一次，否则系统 fairplayd 没有解密授权，会失败。")
                    Text("• 需要 iOS 17.4+、已导入 RPPairing 配对文件，且当前签名带 App Group 权限。")
                    Text("• 解密只去掉加密，产物仍是原开发者的签名，安装仍需原生安装或重签。")
                    Text("• 解密过程需联网向系统取授权，请保持 LocalDevVPN 连接。产物在「解密记录与结果」目录，可在缓存管理清理。")
                }
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(decryptLog.enumerated()), id: \.offset) { _, line in
                            Text(line.text).font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(line.kind == .fail ? SLTheme.danger : .secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer()
            }
            .padding(16)
            .navigationTitle("砸壳解密")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismissDecrypt() }.disabled(decryptRunning)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !decryptRunning {
                        Button("开始") { Task { await runDecrypt(target) } }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - 任务记录

    @ViewBuilder
    private var tasksSection: some View {
        if !downloads.jobs.isEmpty {
            Section {
                ForEach(downloads.jobs) { job in
                    taskRow(job)
                }
            } header: {
                HStack {
                    Text("本次任务（\(downloads.jobs.count)）")
                    Spacer()
                    if downloads.jobs.contains(where: { $0.status != .running }) {
                        Button("清除已结束") { showClearConfirm = true }
                            .font(.system(size: 11))
                    }
                }
            } footer: {
                Text("任务运行在全局下载中心：退出详情页、切换页签都不会中断。开始下载时顶部会提示一次，进度统一在这里查看。")
                    .font(.system(size: 10.5))
            }
        }
    }

    @ViewBuilder
    private func taskRow(_ job: StoreDownloadCenter.Job) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: statusIcon(job.status))
                    .foregroundStyle(statusColor(job.status))
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.appName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text("\(job.versionLabel) · \(job.startedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                SLBadge(text: statusText(job.status), color: statusColor(job.status))
            }

            if job.status == .running {
                ProgressView(value: job.fraction ?? 0)
                    .progressViewStyle(.linear)
                    .tint(SLTheme.accent)
                Text(progressText(job))
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 10) {
                    Button("取消下载", role: .destructive) { downloads.cancel(id: job.id) }
                        .font(.system(size: 11))
                }
            } else if job.status == .succeeded, let result = job.result {
                Text("\(StoreDownloadHUD.bytes(result.size)) · \(result.fileURL.lastPathComponent)")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                HStack(spacing: 10) {
                    Menu("安装") {
                        Button("重签安装") { Task { await install(result.fileURL) } }
                        Button("原生安装（正版）") {
                            Task {
                                await nativeInstall(fileURL: result.fileURL,
                                                    bundleID: result.bundleID,
                                                    name: result.displayName)
                            }
                        }
                    }.font(.system(size: 11))
                    Button("分享") { SLSharePresenter.present(SLShareItem([result.fileURL])) }
                        .font(.system(size: 11))
                    Button("移除记录") { downloads.remove(id: job.id) }
                        .font(.system(size: 11)).foregroundStyle(.tertiary)
                }
            } else {
                Text(job.error ?? "下载未完成").font(.system(size: 11)).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("重试") { retry(job) }.font(.system(size: 11))
                    Button("移除记录") { downloads.remove(id: job.id) }
                        .font(.system(size: 11)).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - 已下载文件

    private var filesSection: some View {
        Section {
            Button {
                showIPAImporter = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "lock.open")
                        .font(.system(size: 16)).foregroundStyle(SLTheme.accent)
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("导入 IPA 解密").font(.system(size: 12.5, weight: .medium))
                        Text("解密本机任意 App Store 加密包，不依赖商店下载")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.forward").font(.system(size: 11)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            NavigationLink {
                SLWiFiShareView(root: AppPaths.storeIPAs,
                                title: "Wi-Fi 传安装包",
                                intro: "同一 Wi-Fi 下用电脑浏览器下载已下载的 IPA")
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "wifi")
                        .font(.system(size: 16)).foregroundStyle(SLTheme.accent)
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Wi-Fi 局域网传输").font(.system(size: 12.5, weight: .medium))
                        Text("浏览器下载已下载的 IPA，可设访问密码")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.forward").font(.system(size: 11)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if library.files.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("还没有已下载的 IPA")
                        .font(.system(size: 12, weight: .medium))
                    Text("在商店搜索应用或打开已购项目，下载完成后会自动出现在这里。")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            ForEach(library.files) { file in
                fileRow(file)
            }
        } header: {
            HStack {
                Text("已下载（\(library.files.count)）")
                Spacer()
                Button("刷新") { library.reload() }.font(.system(size: 11))
            }
        } footer: {
            Text("文件保存在「设置 → 缓存管理 → 商店下载的包」。清理该项会删除这里的文件，但不会卸载已安装的应用。")
                .font(.system(size: 10.5))
        }
    }

    @ViewBuilder
    private func fileRow(_ file: StoreDownloadedFile) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.zipper")
                .font(.system(size: 18))
                .foregroundStyle(SLTheme.accent)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 3) {
                Text(file.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text("\(file.versionText) · \(StoreDownloadHUD.bytes(file.size))")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("\(file.downloadedAt.formatted(date: .abbreviated, time: .shortened)) · \(file.fileURL.lastPathComponent)")
                    .font(.system(size: 9.5)).foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Menu {
                Button {
                    Task { await install(file.fileURL) }
                } label: {
                    Label("重签安装（本机证书）", systemImage: "signature")
                }
                Button {
                    Task { await nativeInstall(file) }
                } label: {
                    Label("原生安装（正版直装）", systemImage: "app.badge.checkmark")
                }
                Divider()
                Button {
                    decryptTarget = DecryptTarget(fileURL: file.fileURL, displayName: file.displayName, isTemporary: false)
                    decryptLog = []
                    decryptProgress = nil
                } label: {
                    Label("砸壳解密", systemImage: "lock.open")
                }
            } label: {
                Image(systemName: "square.and.arrow.down.on.square")
                    .font(.system(size: 14))
            }
            .buttonStyle(.plain)
            .tint(SLTheme.accent)
            .accessibilityLabel("安装方式 \(file.displayName)")

            Menu {
                Button { SLSharePresenter.present(SLShareItem([file.fileURL])) } label: {
                    Label("分享 IPA", systemImage: "square.and.arrow.up")
                }
                Button { export(file) } label: {
                    Label("导出到「文件」", systemImage: "folder.badge.plus")
                }
                Button {
                    renameTarget = file
                    renameText = file.fileURL.deletingPathExtension().lastPathComponent
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                Divider()
                Button(role: .destructive) { deleteTarget = file } label: {
                    Label("删除", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 5)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { deleteTarget = file } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                renameTarget = file
                renameText = file.fileURL.deletingPathExtension().lastPathComponent
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.orange)
        }
    }

    // MARK: - 动作

    private func statusIcon(_ status: StoreDownloadCenter.Job.Status) -> String {
        switch status {
        case .running: return "arrow.down.circle"
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        }
    }

    private func statusColor(_ status: StoreDownloadCenter.Job.Status) -> Color {
        switch status {
        case .running: return SLTheme.accent
        case .succeeded: return SLTheme.success
        case .failed: return SLTheme.danger
        case .cancelled: return .secondary
        }
    }

    private func statusText(_ status: StoreDownloadCenter.Job.Status) -> String {
        switch status {
        case .running: return "下载中"
        case .succeeded: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    private func progressText(_ job: StoreDownloadCenter.Job) -> String {
        let received = StoreDownloadHUD.bytes(job.received)
        let total = job.expected > 0 ? " / \(StoreDownloadHUD.bytes(job.expected))" : ""
        let speed = job.bytesPerSecond > 0 ? " · \(StoreDownloadHUD.speed(job.bytesPerSecond))" : ""
        return "\(job.stage) · \(received)\(total)\(speed)"
    }

    private func install(_ url: URL) async {
        do {
            try await model.install(ipa: url)
        } catch {
            model.banner = "安装失败：\(error.localizedDescription)"
        }
    }

    /// 原生安装：不走重签，正版 IPA + 购买记录原样交给系统安装器。
    private func nativeInstall(_ file: StoreDownloadedFile) async {
        await nativeInstall(fileURL: file.fileURL, bundleID: file.bundleID, name: file.displayName)
    }

    private func nativeInstall(fileURL: URL, bundleID: String, name: String) async {
        guard let pairing = model.pairing else {
            model.banner = "请先导入 RPPairing 远程配对文件"
            return
        }
        guard SLNativeInstaller.isAvailable else {
            model.banner = "当前构建不含原生安装组件，请用「重签安装」或重新构建"
            return
        }
        guard SLNativeInstaller.isSystemVersionSupported() else {
            model.banner = "原生安装需要 iOS 17.4 及以上"
            return
        }
        do {
            let pairingFile = try SLNativeInstaller.preparePairingFile(pairing.content)
            let resolvedID = bundleID.isEmpty ? (try? readBundleID(from: fileURL)) ?? "" : bundleID
            model.banner = "\(name) 正在原生安装，请保持 LocalDevVPN 连接…"
            let outcome = try await SLNativeInstaller.install(package: fileURL,
                                                              bundleID: resolvedID,
                                                              pairingFile: pairingFile) { phase in
                switch phase {
                case .connecting: break
                case .uploading(let f): LogStore.shared.info("原生安装上传 \(Int(f * 100))%")
                case .installing(let f): LogStore.shared.info("原生安装中 \(Int(f * 100))%")
                }
            }
            model.banner = outcome.upgraded ? "\(name) 已升级安装" : "\(name) 原生安装完成"
        } catch {
            model.banner = "原生安装失败：\(error.localizedDescription)"
        }
    }

    /// 从 IPA 的 Info.plist 读 Bundle ID（只在 sidecar 缺失时用）。
    private func readBundleID(from ipa: URL) throws -> String {
        guard let archive = Archive(url: ipa, accessMode: .read),
              let entry = archive.first(where: { $0.path.hasSuffix(".app/Info.plist") }) else {
            return ""
        }
        var data = Data()
        _ = try archive.extract(entry) { data.append($0) }
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let identifier = plist["CFBundleIdentifier"] as? String else { return "" }
        return identifier
    }

    /// IPA 文件导入类型：优先用系统 .ipa UTI，取不到时用通用 data 兜底。
    private var ipaContentTypes: [UTType] {
        var types: [UTType] = []
        if let ipa = UTType(filenameExtension: "ipa") { types.append(ipa) }
        types.append(.data)
        return types
    }

    /// 砸壳解密：把加密 IPA 解密成可重签的明文包。目标可以是已下载文件或外部导入的临时副本。
    private func runDecrypt(_ target: DecryptTarget) async {
        decryptRunning = true
        defer { decryptRunning = false }
        do {
            let outcome = try await Task.detached(priority: .utility) {
                try SLFairPlayDecryptor.decrypt(ipaURL: target.fileURL,
                                                isCancelled: { Task.isCancelled },
                                                report: { progress in
                                                    Task { @MainActor in self.decryptProgress = progress }
                                                },
                                                log: { line in
                                                    Task { @MainActor in self.decryptLog.append(line) }
                                                })
            }.value
            model.banner = outcome.partial
                ? "解密完成（部分文件失败）：\(outcome.outputURL.lastPathComponent)"
                : "解密完成：\(outcome.outputURL.lastPathComponent)"
            dismissDecrypt()
        } catch {
            model.banner = "解密失败：\(error.localizedDescription)"
        }
    }

    /// 关闭解密页并清理外部导入的临时副本；商店已下载文件不删。
    private func dismissDecrypt() {
        if let target = decryptTarget, target.isTemporary {
            try? FileManager.default.removeItem(at: target.fileURL)
        }
        decryptTarget = nil
    }

    /// 从文件 App 导入 IPA：先复制到 storeWork 临时区（安全作用域只在读取期间有效），
    /// 再交给统一的解密 sheet。只认 .ipa 扩展，其它文件直接提示。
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
                decryptLog = []
                decryptProgress = nil
                decryptTarget = DecryptTarget(fileURL: dest, displayName: name, isTemporary: true)
            } catch {
                model.banner = "导入 IPA 失败：\(error.localizedDescription)"
            }
        case .failure(let err):
            model.banner = "导入 IPA 失败：\(err.localizedDescription)"
        }
    }

    private func retry(_ job: StoreDownloadCenter.Job) {
        guard let account = accountStore.active, account.hasValidSession else {
            model.banner = "请先在商店页登录有效的下载账号"
            return
        }
        downloads.remove(id: job.id)
        downloads.enqueue(appID: job.appID, appName: job.appName,
                           versionID: job.versionID, versionLabel: job.versionLabel,
                           account: account)
    }

    private func performRename() {
        guard let target = renameTarget else { return }
        do {
            _ = try library.rename(target, to: renameText)
            model.banner = "已重命名为 \(renameText)"
        } catch {
            model.banner = "重命名失败：\(error.localizedDescription)"
        }
        renameTarget = nil
    }

    private func export(_ file: StoreDownloadedFile) {
        Task {
            do {
                let url = try await Task.detached(priority: .utility) {
                    try StoreDownloadLibrary.shared.export(file)
                }.value
                model.banner = "已导出到「文件」App：\(url.lastPathComponent)"
            } catch {
                model.banner = "导出失败：\(error.localizedDescription)"
            }
        }
    }
}
