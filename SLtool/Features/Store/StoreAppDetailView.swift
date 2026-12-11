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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                infoCard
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
                        Text("完整版本列表需要商店账号；登录后可重新获取。")
                            .font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                }
            } else if versions.isEmpty && !loadingVersions {
                SLCard {
                    Text("暂未获取到历史版本").font(.system(size: 12)).foregroundStyle(.secondary)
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
            versions = try await SLStoreService.shared.versions(appID: app.id)
        } catch {
            versionError = error.localizedDescription
        }
    }

    /// 下载 IPA。完整实现依赖商店会话与 SAP 签名（下载引擎第二批），
    /// 这里先做前置校验：必须登录商店账号，否则明确告知。
    private func download(version: SLStoreVersion) async {
        guard accountStore.isSignedIn else {
            model.banner = "请先在「商店」页登录下载账号，再下载 IPA"
            return
        }
        downloadingVersion = version.id
        defer { downloadingVersion = nil }
        // 下载引擎在下一批接入；此处保留入口与状态，避免 UI 反复重构。
        model.banner = "下载引擎接入中：版本 \(version.version)"
    }
}
