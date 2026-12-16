import SwiftUI

/// 追剧 APP 详情页：大封面 + 版本/链接清单（可打开或复制）+ 内容说明 + 图片/文件。
struct SLDramaDetailView: View {
    @EnvironmentObject private var theme: AppTheme
    @StateObject private var settingsStore = StoreSettingsStore.shared

    let item: SLDramaItem

    @State private var detail: SLDramaDetail?
    @State private var cover: UIImage?
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var toast: String?

    private var settings: StoreSettings { settingsStore.settings }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                hero
                if loading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("加载详情…").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 28)
                } else if let errorMessage {
                    SLCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("加载失败", systemImage: "exclamationmark.triangle")
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(SLTheme.danger)
                            Text(errorMessage).font(.system(size: 11)).foregroundStyle(.secondary)
                            Button("重试") { Task { await load() } }
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(theme.accent)
                        }
                    }
                } else if let detail {
                    statsCard(detail)
                    if !detail.versions.isEmpty { versionsSection(detail) }
                    if !detail.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        contentCard(detail.content)
                    }
                    if !detail.images.isEmpty { imagesSection(detail) }
                    if !detail.files.isEmpty { filesSection(detail) }
                }
            }
            .padding(16)
        }
        .background(SLTheme.background)
        .navigationTitle("详情")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .overlay(alignment: .top) {
            if let toast {
                SLToast(text: toast)
                    .padding(.horizontal, 16).padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task {
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        withAnimation { self.toast = nil }
                    }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
    }

    // MARK: - 顶部

    private var hero: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomLeading) {
                if let image = cover ?? SLDramaCoverCache.cached(id: item.id) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Rectangle().fill(theme.accentSoft)
                        .overlay(Image(systemName: "film").font(.system(size: 44)).foregroundStyle(theme.accent.opacity(0.5)))
                }
                if !item.notice.isEmpty {
                    Text(item.notice)
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(12)
                }
            }
            .frame(height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

            HStack(alignment: .firstTextBaseline) {
                Text(item.title.isEmpty ? "未命名" : item.title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color.primary)
                if !item.mark.isEmpty {
                    SLBadge(text: item.mark, color: theme.accent)
                }
            }
            if !item.updateTimeText.isEmpty {
                Text("更新于 \(item.updateTimeText)")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
    }

    private func statsCard(_ d: SLDramaDetail) -> some View {
        HStack(spacing: 0) {
            stat(value: "\(d.views)", label: "浏览", icon: "eye")
            Divider().frame(height: 30)
            stat(value: "\(d.downloads)", label: "下载", icon: "arrow.down.to.line")
            Divider().frame(height: 30)
            stat(value: "\(d.versions.count)", label: "版本", icon: "square.stack")
        }
        .padding(.vertical, 12)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func stat(value: String, label: String, icon: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 14)).foregroundStyle(theme.accent)
            Text(value).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.primary)
            Text(label).font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 版本与链接

    private func versionsSection(_ d: SLDramaDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "版本与链接")
            ForEach(d.versions) { v in
                versionRow(v)
            }
        }
    }

    private func versionRow(_ v: SLDramaVersion) -> some View {
        let linkURL = Self.openableURL(v.value)
        return SLCard(padding: 13) {
            VStack(alignment: .leading, spacing: 8) {
                Text(v.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "链接" : v.key)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Text(v.value.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                HStack(spacing: 10) {
                    Button {
                        UIPasteboard.general.string = v.value.trimmingCharacters(in: .whitespacesAndNewlines)
                        showToast("已复制")
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(theme.accent)

                    if let linkURL {
                        Button {
                            UIApplication.shared.open(linkURL)
                        } label: {
                            Label("打开链接", systemImage: "safari")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(theme.accent)
                    }
                }
            }
        }
    }

    /// 接口里的 value 可能是「apps.apple.com/...」「pan.quark.cn/...」这类无协议域名，
    /// 也可能是纯文字说明。只有看起来像域名/网址时才给「打开链接」按钮。
    private static func openableURL(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" "), text.contains(".") else { return nil }
        let withScheme = text.contains("://") ? text : "https://" + text
        guard let encoded = withScheme.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
              let url = URL(string: encoded), url.scheme?.hasPrefix("http") == true else { return nil }
        return url
    }

    // MARK: - 其它区块

    private func contentCard(_ content: String) -> some View {
        SLCard {
            VStack(alignment: .leading, spacing: 6) {
                SLSectionTitle(text: "说明")
                Text(content)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.primary)
                    .textSelection(.enabled)
            }
        }
    }

    private func imagesSection(_ d: SLDramaDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "截图")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(d.images, id: \.self) { path in
                        if let url = settings.dramaCoverURL(path) {
                            AsyncImage(url: url) { phase in
                                if case .success(let img) = phase {
                                    img.resizable().scaledToFill()
                                } else {
                                    Rectangle().fill(theme.accentSoft)
                                        .overlay(ProgressView())
                                }
                            }
                            .frame(width: 130, height: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    private func filesSection(_ d: SLDramaDetail) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "文件")
            ForEach(d.files, id: \.self) { path in
                SLCard(padding: 12) {
                    HStack {
                        Image(systemName: "doc").foregroundStyle(theme.accent)
                        Text(path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = settings.dramaCoverURL(path)?.absoluteString ?? path
                            showToast("已复制地址")
                        } label: {
                            Image(systemName: "doc.on.doc").foregroundStyle(theme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - 加载与提示

    private func load() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            detail = try await SLDramaService.shared.loadDetail(id: item.id, settings: settings)
            if let url = settings.dramaCoverURL(detail?.cover ?? item.cover) {
                cover = await SLDramaCoverCache.load(id: item.id, from: url)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toast = text }
    }
}
