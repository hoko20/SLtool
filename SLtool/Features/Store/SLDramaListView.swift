import SwiftUI

/// 追剧 APP 资源站列表页。
/// - 搜索走导航栏 .searchable（iOS 26 规范），刷新 + 设置放右上角 toolbar。
/// - 所有接口地址来自 StoreSettings（可在设置页自定义）。
/// - 加载用「代次计数」：刷新永远有效，过期请求结果不会覆盖新结果。
struct SLDramaListView: View {
    @EnvironmentObject private var theme: AppTheme
    // 单例不能用 @StateObject 持有（语义错误），应为 @ObservedObject 才能收到设置页改动。
    @ObservedObject private var settingsStore = StoreSettingsStore.shared

    @State private var items: [SLDramaItem] = []
    @State private var coverImages: [Int: UIImage] = [:]
    @State private var page = 1
    @State private var lastPage = 1
    @State private var loading = false
    @State private var loadingMore = false
    @State private var errorMessage: String?
    @State private var searchText = ""
    /// 每次刷新自增；请求回来时代次不符即丢弃，避免旧结果盖掉新结果。
    @State private var loadGeneration = 0

    private var settings: StoreSettings { settingsStore.settings }

    private var filtered: [SLDramaItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.mark.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let errorMessage {
                    errorCard(errorMessage)
                }

                if loading && items.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("加载中…").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 56)
                } else if filtered.isEmpty && !searchText.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text("没有匹配的结果").font(.system(size: 13)).foregroundStyle(.secondary)
                        Text("试试其它关键词").font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 56)
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                                        GridItem(.flexible(), spacing: 14)], spacing: 14) {
                        ForEach(filtered) { item in
                            NavigationLink { SLDramaDetailView(item: item) } label: {
                                dramaCard(item)
                            }
                            .buttonStyle(.plain)
                            .task { await loadMoreIfNeeded(current: item) }
                        }
                    }

                    loadMoreFooter
                }
            }
            .padding(16)
        }
        // 用全局主题背景（纯色底色或用户自定义图片背景），与全 App 保持一致。
        .slPageBackground()
        .navigationTitle("追剧 APP")
        .navigationBarTitleDisplayMode(.inline)
        // 搜索放到导航栏，点击右上角放大镜展开，符合 iOS 26 规范。
        .searchable(text: $searchText, prompt: "搜索标题 / 标记")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { Task { await load(reset: true) } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新列表")
                NavigationLink { SLDramaSettingsView() } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("追剧接口设置")
            }
        }
        .task { await load(reset: true) }
        .refreshable { await load(reset: true) }
    }

    // MARK: - 底部加载状态

    @ViewBuilder
    private var loadMoreFooter: some View {
        if loadingMore {
            HStack(spacing: 8) {
                ProgressView()
                Text("加载更多…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else if page < lastPage {
            Button { Task { await load(reset: false) } } label: {
                Text("加载更多")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.accent)
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        } else if !items.isEmpty && searchText.isEmpty {
            Text("已加载全部 · 共 \(items.count) 个")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity).padding(.vertical, 10)
        }
    }

    private func errorCard(_ message: String) -> some View {
        SLCard(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Label("加载失败", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SLTheme.danger)
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                Button { Task { await load(reset: true) } } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                        Text("重试")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.accent)
                }
            }
        }
    }

    // MARK: - 卡片（iOS 26 风格：大圆角 / 柔和阴影 / 封面角标 / 清晰信息层级）

    @ViewBuilder
    private func dramaCard(_ item: SLDramaItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                if let image = coverImages[item.id] {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(
                        colors: [theme.accent.opacity(0.30), theme.accent.opacity(0.08)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    .overlay {
                        Image(systemName: "film.stack")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(theme.accent.opacity(0.55))
                    }
                }

                // 顶部暗角渐变，保证角标在任意封面上都清晰。
                LinearGradient(colors: [.black.opacity(0.40), .clear],
                               startPoint: .top, endPoint: .bottom)

                if !item.notice.isEmpty {
                    Text(item.notice)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(8)
                }
            }
            .frame(height: 118)
            // 封面顶部两角跟随卡片 18 连续圆角，与整体协调；底部留直角衔接文字区。
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 18,
                                              topTrailingRadius: 18,
                                              style: .continuous))

            VStack(alignment: .leading, spacing: 7) {
                Text(item.title.isEmpty ? "未命名" : item.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .topLeading)

                HStack(spacing: 10) {
                    statChip(systemImage: "eye", value: item.views)
                    statChip(systemImage: "arrow.down.to.line", value: item.downloads)
                    Spacer(minLength: 0)
                    if !item.updateTimeText.isEmpty {
                        Text(item.updateTimeText)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
        .shadow(color: theme.isDark ? Color.black.opacity(0.28) : Color.black.opacity(0.06),
                radius: 8, x: 0, y: 4)
        .task {
            guard coverImages[item.id] == nil,
                  let url = settings.dramaCoverURL(item.cover) else { return }
            let img = await SLDramaCoverCache.load(id: item.id, from: url)
            if let img { coverImages[item.id] = img }
        }
    }

    private func statChip(systemImage: String, value: Int) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
            Text(value >= 10000 ? String(format: "%.1f万", Double(value) / 10000.0) : "\(value)")
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
    }

    // MARK: - 加载

    /// reset=true 刷新（第 1 页，强制重来，不受 loading/loadingMore 限制）；
    /// reset=false 加载下一页。用 loadGeneration 保证只有最新一次请求能写入 items。
    private func load(reset: Bool) async {
        let gen: Int
        if reset {
            loadGeneration += 1
            gen = loadGeneration
            loading = true
            errorMessage = nil
        } else {
            // 刷新进行中不允许加载更多：否则会用旧 page 取数并把结果追加到刚刷新的新列表。
            guard !loading, !loadingMore, page < lastPage else { return }
            gen = loadGeneration
            loadingMore = true
        }
        defer {
            // 只清自己这一代的状态，避免旧请求完成时使用新请求的 loading 标志。
            if gen == loadGeneration {
                loading = false
                loadingMore = false
            }
        }

        let target = reset ? 1 : page + 1
        do {
            let result = try await SLDramaService.shared.loadList(page: target, settings: settings)
            guard gen == loadGeneration else { return }
            if reset {
                items = result.items
                coverImages.removeAll()
            } else {
                var seen = Set(items.map(\.id))
                items += result.items.filter { seen.insert($0.id).inserted }
            }
            lastPage = result.lastPage
            page = result.currentPage
        } catch {
            guard gen == loadGeneration else { return }
            errorMessage = error.localizedDescription
        }
    }

    /// 滚到最后一个可见卡片时自动翻页（用 filtered，筛选态下也能继续加载）。
    private func loadMoreIfNeeded(current item: SLDramaItem) async {
        guard !loading, !loadingMore, page < lastPage,
              filtered.last?.id == item.id else { return }
        await load(reset: false)
    }
}
