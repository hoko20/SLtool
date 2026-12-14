import SwiftUI
import ZIPFoundation

/// 商店下载中心：进行中的任务 + 持久化的已下载 IPA 列表。
/// 任务记录只在本次使用内保留；IPA 本体从目录读取，重启 App 仍能列出、安装、分享。
struct StoreDownloadsView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var downloads = StoreDownloadCenter.shared
    @StateObject private var library = StoreDownloadLibrary.shared
    @StateObject private var accountStore = StoreAccountStore.shared
    @StateObject private var settingsStore = StoreSettingsStore.shared

    @State private var renameTarget: StoreDownloadedFile?
    @State private var renameText = ""
    @State private var deleteTarget: StoreDownloadedFile?
    @State private var showClearConfirm = false
    @State private var decryptTarget: StoreDecryptTarget?
    @State private var otaTarget: StoreDownloadedFile?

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
        .refreshable { library.reload() }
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
            StoreDecryptSheet(target: target).environmentObject(model)
        }
        .sheet(item: $otaTarget) { file in
            LocalOTAView(ipaURL: file.fileURL, title: file.displayName,
                         bundleID: file.bundleID, version: file.versionText)
                .environmentObject(model)
        }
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
                HStack(spacing: 18) {
                    rowButton("取消下载", role: .destructive) { downloads.cancel(id: job.id) }
                }
            } else if job.status == .succeeded, let result = job.result {
                Text("\(StoreDownloadHUD.bytes(result.size)) · \(result.fileURL.lastPathComponent)")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                HStack(spacing: 18) {
                    rowButton("安装") {
                        Task {
                            await nativeInstall(fileURL: result.fileURL,
                                                bundleID: result.bundleID,
                                                name: result.displayName)
                        }
                    }
                    rowButton("分享") { SLSharePresenter.present(SLShareItem([result.fileURL])) }
                    rowButton("移除记录", muted: true) { downloads.remove(id: job.id) }
                }
            } else {
                Text(job.error ?? "下载未完成").font(.system(size: 11)).foregroundStyle(.secondary)
                HStack(spacing: 18) {
                    rowButton("重试") { retry(job) }
                    rowButton("移除记录", muted: true) { downloads.remove(id: job.id) }
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// 行内小按钮：显式 .plain 样式 + 自有 contentShape，把点击区严格限制在按钮自身。
    /// 之前把 .font() 加在 Button 外层、用系统默认样式，List 行内相邻按钮的命中区会互相覆盖，
    /// 点「移除记录」实际命中左边的「重试」——变成"删掉后又重新下载"，与预期完全相反。
    private func rowButton(_ title: String, role: ButtonRole? = nil, muted: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(muted ? Color.secondary
                                 : (role == .destructive ? SLTheme.danger : Color.accentColor))
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
    }

    // MARK: - 已下载文件

    private var filesSection: some View {
        Section {
            if library.files.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("还没有已下载的 IPA")
                        .font(.system(size: 12, weight: .medium))
                    Text("在商店搜索应用或打开已购项目，下载完成后会自动出现在这里。下拉列表可刷新。")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            ForEach(library.files) { file in
                fileRow(file)
            }
        } header: {
            Text("已下载（\(library.files.count)）")
        } footer: {
            Text("文件保存在「设置 → 缓存管理 → 商店下载的包」。清理该项会删除这里的文件，但不会卸载已安装的应用。")
                .font(.system(size: 10.5))
        }
    }

    @ViewBuilder
    private func fileRow(_ file: StoreDownloadedFile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // 文件名一行
            HStack(spacing: 8) {
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(SLTheme.accent)
                Text(file.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .textSelection(.enabled)
            }

            // 时间一行（在下方）
            Text("\(file.downloadedAt.formatted(date: .abbreviated, time: .shortened)) · \(file.versionText) · \(StoreDownloadHUD.bytes(file.size))")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
                .lineLimit(1)

            // 功能一排图标（商店下载的是未砸壳正版包，固定走原生直装，不提供重签）
            HStack(spacing: 0) {
                fileAction(icon: "app.badge.checkmark", label: "安装", tint: SLTheme.accentDeep) {
                    Task { await nativeInstall(file) }
                }
                fileAction(icon: "key.fill", label: "解密", tint: SLTheme.accent) {
                    decryptTarget = StoreDecryptTarget(fileURL: file.fileURL,
                                                       displayName: file.displayName,
                                                       isTemporary: false)
                }
                // OTA 备用安装：仅在配置了 https manifest 网关时显示，避免放出不可用的假入口。
                if settingsStore.settings.otaManifestGateway.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("https") {
                    fileAction(icon: "antenna.radiowaves.left.and.right", label: "OTA", tint: SLTheme.accent.opacity(0.72)) {
                        otaTarget = file
                    }
                }
                fileAction(icon: "square.and.arrow.up", label: "分享", tint: .secondary) {
                    SLSharePresenter.present(SLShareItem([file.fileURL]))
                }
                fileAction(icon: "pencil", label: "重命名", tint: .secondary) {
                    renameTarget = file
                    renameText = file.fileURL.deletingPathExtension().lastPathComponent
                }
                fileAction(icon: "trash", label: "删除", tint: SLTheme.danger) {
                    deleteTarget = file
                }
            }
        }
        .padding(.vertical, 8)
        // 左滑样式对齐下载账号列表：trailing / 不允许全滑 / Label + tint。
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                SLSharePresenter.present(SLShareItem([file.fileURL]))
            } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            .tint(SLTheme.accent)

            Button {
                renameTarget = file
                renameText = file.fileURL.deletingPathExtension().lastPathComponent
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(SLTheme.tertiary)

            Button(role: .destructive) {
                deleteTarget = file
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    /// 文件行下方的单个图标操作按钮。
    private func fileAction(icon: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(tint)
                Text(label)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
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

    /// 原生安装：不走重签，正版 IPA + 购买记录原样交给系统安装器。
    private func nativeInstall(_ file: StoreDownloadedFile) async {
        await nativeInstall(fileURL: file.fileURL, bundleID: file.bundleID, name: file.displayName)
    }

    private func nativeInstall(fileURL: URL, bundleID: String, name: String) async {
        // 安装前先确认本机回环隧道通，避免走到一半才失败。
        guard await SLNativeInstaller.probeTunnel() else {
            model.banner = SLNativeInstaller.tunnelHint
            return
        }
        guard let pairing = model.pairing else {
            model.banner = "请先导入 RPPairing 远程配对文件"
            return
        }
        guard SLNativeInstaller.isAvailable else {
            model.banner = "当前构建不含原生安装组件，请在设置里改用重签安装或重新构建"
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
}
