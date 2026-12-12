import SwiftUI

/// 应用详情：应用信息 + 历史版本列表 + 下载入口。
/// 版本列表走公开接口；下载 IPA 需要商店账号（登录后可下）。
/// 下载任务由 StoreDownloadCenter 全局持有，退出页面不会中断。
struct StoreAppDetailView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var accountStore = StoreAccountStore.shared
    @StateObject private var downloads = StoreDownloadCenter.shared

    /// 榜单/RSS 模型字段不完整，进入详情后会用 /lookup 补齐；其余入口保留原对象。
    let initialApp: SLStoreApp
    @State private var app: SLStoreApp

    @State private var versions: [SLStoreVersion] = []
    @State private var loadingVersions = false
    @State private var versionError: String?
    @State private var image: UIImage?

    private var currentJob: StoreDownloadCenter.Job? { downloads.latestJob(appID: app.id) }
    private var isBusy: Bool { downloads.isActive(appID: app.id) }

    init(app: SLStoreApp) {
        self.initialApp = app
        _app = State(initialValue: app)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                infoCard
                primaryDownloadCard
                downloadStatusCard
                versionsSection
                SLReviewsCard(appID: app.id, country: StoreSettingsStore.shared.settings.country)
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle(app.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await ensureDetail()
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
                     ? "用当前下载账号获取 IPA，签名/续签账号不受影响；退出本页后下载继续。"
                     : "下载 IPA 需先登录下载账号（商店页 → 登录下载账号）。浏览与查看版本无需登录。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    startDownload(versionID: nil, versionLabel: app.version)
                } label: {
                    HStack {
                        Spacer()
                        if isBusy {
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
                .disabled(isBusy)
            }
        }
    }

    /// 下载状态卡：实时百分比 + 已下载/总大小 + 速度，完成后安装/分享。
    @ViewBuilder
    private var downloadStatusCard: some View {
        if let job = currentJob {
            SLCard {
                VStack(alignment: .leading, spacing: 10) {
                    if job.status == .succeeded, let result = job.result {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(SLTheme.success)
                            Text("已下载 \(result.version)")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        Text(result.fileURL.lastPathComponent)
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                        Text("已存到「商店 → 下载任务 → 已下载」。\(StoreDownloadHUD.bytes(result.size))")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button {
                                Task { await installDownloaded(result) }
                            } label: {
                                Label("用签名账号安装", systemImage: "square.and.arrow.down.on.square")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .buttonStyle(.borderedProminent).controlSize(.small).tint(SLTheme.accent)
                            Button { showShare(result.fileURL) } label: {
                                Label("分享 IPA", systemImage: "square.and.arrow.up")
                                    .font(.system(size: 12))
                            }
                            .buttonStyle(.bordered).controlSize(.small)
                        }
                        Button("清除这条记录") { downloads.remove(id: job.id) }
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    } else if job.status == .failed || job.status == .cancelled {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(job.status == .cancelled ? SLTheme.tertiary : SLTheme.danger)
                            Text(job.status == .cancelled ? "下载已取消" : "下载失败")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        Text(job.error ?? "").font(.system(size: 12)).foregroundStyle(.secondary)
                        if !SLStoreDownloadEngine.shared.lastDiagnostic.isEmpty {
                            Text("诊断：\(SLStoreDownloadEngine.shared.lastDiagnostic)")
                                .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                        }
                        HStack(spacing: 10) {
                            Button("重试") { retry(job) }
                                .font(.system(size: 11))
                            Button("清除记录") { downloads.remove(id: job.id) }
                                .font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.7)
                            Text(job.stage.isEmpty ? "准备中…" : job.stage)
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Button {
                                downloads.cancel(id: job.id)
                            } label: {
                                Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        ProgressView(value: job.fraction ?? 0)
                            .progressViewStyle(.linear)
                        HStack(spacing: 6) {
                            if let fraction = job.fraction {
                                Text(String(format: "%.0f%%", fraction * 100))
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            }
                            Text(progressText(job))
                                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Text("下载在全局任务中运行，退出本页或切换页签都不会中断。")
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
        let versionID = version.id.isEmpty || version.id == app.externalVersionID ? nil : version.id
        let busy = downloads.isActive(appID: app.id, versionID: versionID)
        return HStack(spacing: 10) {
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
                if !version.buildText.isEmpty {
                    HStack(spacing: 5) {
                        Text(version.buildText)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                        Button {
                            UIPasteboard.general.string = version.buildText
                            model.banner = "已复制 \(version.buildText)"
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10))
                        }
                        .buttonStyle(.plain)
                        .tint(SLTheme.accent)
                        .accessibilityLabel("复制构建号")
                    }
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
                startDownload(versionID: versionID, versionLabel: version.version)
            } label: {
                if busy {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Label("下载", systemImage: "arrow.down.circle")
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(SLTheme.accent)
            .disabled(isBusy)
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

    /// 榜单来自 RSS / Apple Marketing Tools，不含描述、Bundle ID、版本、大小等字段；
    /// 搜索与 App ID 查询走 /search 或 /lookup。这里统一用 /lookup 补齐，只填缺失字段。
    private func ensureDetail() async {
        let needsDetail = app.description.isEmpty || app.bundleID.isEmpty || app.version.isEmpty ||
            app.minimumOS.isEmpty || app.size == 0
        guard needsDetail else { return }
        do {
            guard let full = try await SLStoreService.shared.detail(
                appID: app.id,
                country: StoreSettingsStore.shared.settings.country
            ) else { return }
            var merged = app
            if merged.name.isEmpty { merged.name = full.name }
            if merged.bundleID.isEmpty { merged.bundleID = full.bundleID }
            if merged.version.isEmpty { merged.version = full.version }
            if merged.description.isEmpty { merged.description = full.description }
            if merged.category.isEmpty { merged.category = full.category }
            if merged.size == 0 { merged.size = full.size }
            if merged.price.isEmpty { merged.price = full.price }
            if merged.priceValue == nil { merged.priceValue = full.priceValue }
            if merged.currency == nil { merged.currency = full.currency }
            if merged.rating == 0 { merged.rating = full.rating }
            if merged.minimumOS.isEmpty { merged.minimumOS = full.minimumOS }
            if merged.iconURL == nil { merged.iconURL = full.iconURL }
            if merged.externalVersionID == nil { merged.externalVersionID = full.externalVersionID }
            app = merged
        } catch {
            // 公开详情失败不影响浏览与下载入口，保留榜单里已有的字段。
        }
    }

    private func loadVersions() async {
        loadingVersions = true
        versionError = nil
        defer { loadingVersions = false }
        do {
            let country = StoreSettingsStore.shared.settings.country
            versions = try await SLStoreService.shared.versions(appID: app.id, country: country)
            versionError = nil
        } catch {
            versionError = error.localizedDescription
        }
    }

    private func startDownload(versionID: String?, versionLabel: String) {
        guard accountStore.isSignedIn, let account = accountStore.active else {
            model.banner = "请先在「商店」页登录下载账号，再下载 IPA"
            return
        }
        guard account.hasValidSession else {
            model.banner = "下载账号会话已失效，请到「下载账号」重新登录或导入凭证后再下载"
            return
        }
        downloads.enqueue(appID: app.id,
                           appName: app.displayName,
                           versionID: versionID,
                           versionLabel: versionLabel.isEmpty ? (app.version.isEmpty ? "最新版" : app.version) : versionLabel,
                           account: account)
    }

    private func retry(_ job: StoreDownloadCenter.Job) {
        guard accountStore.isSignedIn, let account = accountStore.active else {
            model.banner = "请先登录下载账号"
            return
        }
        downloads.remove(id: job.id)
        downloads.enqueue(appID: job.appID,
                           appName: job.appName,
                           versionID: job.versionID,
                           versionLabel: job.versionLabel,
                           account: account)
    }

    private func progressText(_ job: StoreDownloadCenter.Job) -> String {
        let received = StoreDownloadHUD.bytes(job.received)
        let total = job.expected > 0 ? " / \(StoreDownloadHUD.bytes(job.expected))" : ""
        let speed = job.bytesPerSecond > 0 ? " · \(StoreDownloadHUD.speed(job.bytesPerSecond))" : ""
        return received + total + speed
    }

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
