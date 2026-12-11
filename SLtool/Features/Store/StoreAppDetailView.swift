import SwiftUI

/// 应用详情：应用信息 + 历史版本列表 + 下载入口。
/// 版本列表走公开接口；下载 IPA 需要商店账号（登录后可下）。
struct StoreAppDetailView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var accountStore = StoreAccountStore.shared

    let app: SLStoreApp

    @State private var versions: [SLStoreVersion] = []
    @State private var loadingVersions = false
    @State private var versionError: String?
    @State private var image: UIImage?
    @State private var downloadingVersion: String?
    @State private var downloadStage = ""
    @State private var downloadProgress: Double?
    @State private var downloadError: String?
    @State private var downloadedIPA: SLStoreDownloadEngine.DownloadedIPA?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                infoCard
                primaryDownloadCard
                downloadStatusCard
                versionsSection
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle(app.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let url = app.iconURL {
                image = await SLStoreIconCache.load(appID: app.id, from: url)
            }
            await loadVersions()
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14).fill(SLTheme.accent.opacity(0.10))
                        Image(systemName: "app.fill").foregroundStyle(SLTheme.accent.opacity(0.6))
                    }
                }
            }
            .frame(width: 76, height: 76)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(app.displayName).font(.system(size: 17, weight: .semibold))
                if !app.bundleID.isEmpty {
                    Text(app.bundleID).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    SLBadge(text: app.version.isEmpty ? "—" : app.version, color: SLTheme.accent)
                    SLBadge(text: app.priceLabel, color: app.isFree ? SLTheme.success : SLTheme.warning)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var infoCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 8) {
                if !app.category.isEmpty { infoLine("类别", app.category) }
                if !app.sizeText.isEmpty { infoLine("大小", app.sizeText) }
                if app.rating > 0 { infoLine("评分", String(format: "%.1f", app.rating)) }
                if !app.minimumOS.isEmpty { infoLine("系统", "iOS \(app.minimumOS) 及以上") }
                if !app.description.isEmpty {
                    Divider().padding(.vertical, 2)
                    Text(app.description)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(6)
                }
            }
        }
    }

    /// 主下载入口：独立于历史版本列表，任何情况下都能下载当前/最新版本。
    /// 历史版本解析失败也不会导致「没有下载按钮」。
    private var primaryDownloadCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.app.fill").foregroundStyle(SLTheme.accent)
                    Text("下载应用").font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 4)
                    if !app.version.isEmpty {
                        SLBadge(text: app.version, color: SLTheme.accent)
                    }
                }
                Text(accountStore.isSignedIn
                     ? "用当前下载账号获取 IPA，签名/续签账号不受影响。"
                     : "下载 IPA 需先登录下载账号（商店页 → 登录下载账号）。浏览与查看版本无需登录。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    Task { await downloadCurrent() }
                } label: {
                    HStack {
                        Spacer()
                        if downloadingVersion != nil {
                            ProgressView().tint(.white)
                        } else {
                            Label("下载当前版本", systemImage: "arrow.down.circle.fill")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        Spacer()
                    }
                    .padding(.vertical, 10)
                    .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(downloadingVersion != nil)
            }
        }
    }

    /// 下载状态卡：进度 + 分步诊断 + 完成后安装入口。
    @ViewBuilder
    private var downloadStatusCard: some View {
        if downloadingVersion != nil || downloadError != nil || downloadedIPA != nil {
            SLCard {
                VStack(alignment: .leading, spacing: 10) {
                    if let result = downloadedIPA {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(SLTheme.success)
                            Text("已下载 \(result.version)")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        Text(result.fileURL.lastPathComponent)
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                        Text("已存到 设置 → 缓存管理 → 商店 IPA。\(ByteCountFormatter.string(fromByteCount: result.size, countStyle: .file))")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Button {
                            Task { await installDownloaded(result) }
                        } label: {
                            Label("用签名账号安装", systemImage: "square.and.arrow.down.on.square")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.borderedProminent).controlSize(.small).tint(SLTheme.accent)
                        Button {
                            showShare(result.fileURL)
                        } label: {
                            Label("分享 IPA", systemImage: "square.and.arrow.up")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                    } else if let error = downloadError {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(SLTheme.danger)
                            Text("下载失败").font(.system(size: 13, weight: .semibold))
                        }
                        Text(error).font(.system(size: 12)).foregroundStyle(.secondary)
                        if !SLStoreDownloadEngine.shared.lastDiagnostic.isEmpty {
                            Text("诊断：\(SLStoreDownloadEngine.shared.lastDiagnostic)")
                                .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.7)
                            Text(downloadStage.isEmpty ? "准备中…" : downloadStage)
                                .font(.system(size: 12, weight: .medium))
                        }
                        if let progress = downloadProgress {
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                            Text(String(format: "%.0f%%", progress * 100))
                                .font(.system(size: 10)).foregroundStyle(.tertiary)
                        }
                        Text("请勿关闭页面，首次需下载验证组件并进行设备验证。")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private var versionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SLSectionTitle(text: "历史版本")
                Spacer()
                if loadingVersions { ProgressView().scaleEffect(0.7) }
                else {
                    Button { Task { await loadVersions() } } label: {
                        Image(systemName: "arrow.clockwise").font(.system(size: 13))
                    }
                    .buttonStyle(.plain).tint(SLTheme.accent)
                }
            }

            if let versionError {
                SLCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(versionError).font(.system(size: 12)).foregroundStyle(.secondary)
                        Text("历史版本来源全部失败时会回退到 Apple 官方的当前版本。可到「商店设置 → 历史版本来源」检测并更换来源；上面的「下载当前版本」始终可用。")
                            .font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                }
            } else if versions.isEmpty && !loadingVersions {
                SLCard {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("未获取到历史版本，可直接用上方按钮下载当前版本。")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                        Text("可在「商店设置 → 历史版本来源」启用更多来源或检测连通性；也可在搜索框输入「App ID 版本ID」指定旧版本。")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }
                }
            } else {
                SLCard {
                    ForEach(versions) { v in
                        versionRow(v)
                    }
                }
            }
        }
    }

    private func versionRow(_ version: SLStoreVersion) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(version.version).font(.system(size: 13, weight: .semibold))
                    if version.id == app.externalVersionID {
                        SLBadge(text: "最新", color: SLTheme.success)
                    }
                }
                if !version.date.isEmpty {
                    Text(version.date).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                if !version.sizeText.isEmpty {
                    Text(version.sizeText).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }
                if !version.releaseNotes.isEmpty {
                    Text(version.releaseNotes)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            Button {
                Task { await download(version: version) }
            } label: {
                if downloadingVersion == version.id {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Label("下载", systemImage: "arrow.down.circle")
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(SLTheme.accent)
            .disabled(downloadingVersion != nil)
        }
        .padding(.vertical, 6)
    }

    private func infoLine(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
            Text(value).font(.system(size: 12)).textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func loadVersions() async {
        loadingVersions = true
        versionError = nil
        defer { loadingVersions = false }
        do {
            // 用当前 App 所在地区的商店页面抓取，命中率高于固定 cn。
            let country = StoreSettingsStore.shared.settings.country
            versions = try await SLStoreService.shared.versions(appID: app.id, country: country)
            versionError = nil
        } catch {
            versionError = error.localizedDescription
        }
    }

    /// 下载当前/最新版本（版本列表缺失时的主入口）。
    private func downloadCurrent() async {
        await performDownload(versionID: nil, busyID: "__current__")
    }

    /// 下载指定历史版本。
    private func download(version: SLStoreVersion) async {
        // 空 id 是 Apple lookup 兜底出来的「当前版本」条目，按最新版下载。
        let versionID = version.id.isEmpty || version.id == app.externalVersionID ? nil : version.id
        await performDownload(versionID: versionID, busyID: version.id.isEmpty ? "__current__" : version.id)
    }

    /// 下载 IPA：真实走 SAP 设备验证 + Apple 商店下载链。
    private func performDownload(versionID: String?, busyID: String) async {
        guard accountStore.isSignedIn, let account = accountStore.active else {
            downloadError = "请先在「商店」页登录下载账号，再下载 IPA"
            return
        }
        guard account.hasValidSession else {
            downloadError = "下载账号会话已失效，请到「下载账号」重新登录或导入凭证后再下载"
            return
        }

        downloadedIPA = nil
        downloadError = nil
        downloadProgress = nil
        downloadStage = "准备下载"
        downloadingVersion = busyID
        defer { downloadingVersion = nil }

        do {
            let result = try await SLStoreDownloadEngine.shared.download(
                appID: app.id,
                versionID: versionID,
                account: account,
                onStage: { stage in
                    Task { @MainActor in downloadStage = stage.rawValue }
                },
                onProgress: { progress in
                    Task { @MainActor in downloadProgress = progress }
                }
            )
            downloadStage = "完成"
            downloadedIPA = result
            model.banner = "已下载 \(app.displayName) \(result.version)"
        } catch is CancellationError {
            downloadError = "已取消下载"
        } catch {
            downloadError = error.localizedDescription
        }
    }

    /// 下载完成后用签名账号安装（与下载账号隔离）。
    private func installDownloaded(_ result: SLStoreDownloadEngine.DownloadedIPA) async {
        do {
            try await model.install(ipa: result.fileURL)
        } catch {
            model.banner = "安装失败：\(error.localizedDescription)"
        }
    }

    private func showShare(_ url: URL) {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) else { return }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        activity.popoverPresentationController?.sourceView = window
        activity.popoverPresentationController?.sourceRect = CGRect(x: window.bounds.midX,
                                                                    y: window.bounds.midY, width: 1, height: 1)
        window.rootViewController?.present(activity, animated: true)
    }
}
