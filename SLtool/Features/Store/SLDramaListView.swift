import SwiftUI

/// 追剧 APP 资源站列表页。
/// UI：两列封面卡片流，顶部本地筛选 + 刷新，滚动到底自动加载更多。
/// 所有接口地址来自 StoreSettings（可在设置页自定义）。
struct SLDramaListView: View {
    @EnvironmentObject private var theme: AppTheme
    @StateObject private var settingsStore = StoreSettingsStore.shared

    @State private var items: [SLDramaItem] = []
    @State private var coverImages: [Int: UIImage] = [:]
    @State private var page = 1
    @State private var lastPage = 1
    @State private var loading = false
    @State private var loadingMore = false
    @State private var errorMessage: String?
    @State private var searchText = ""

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
            VStack(alignment: .leading, spacing: 14) {
                // 顶部本地筛选 + 刷新
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                        TextField("筛选标题 / 标记…", text: $searchText)
                            .font(.system(size: 13))
                    }
                    .padding(10)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Button { Task { await load(reset: true) } } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(SLTheme.accent)
                }

                if let errorMessage {
                    SLCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("加载失败", systemImage: "exclamationmark.triangle")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(SLTheme.danger)
                            Text(errorMessage).font(.system(size: 11)).foregroundStyle(.secondary)
                            Button("重试") { Task { await load(reset: true) } }
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(SLTheme.accent)
                        }
                    }
                }

                if loading && items.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("加载中…").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 48)
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12)], spacing: 12) {
                        ForEach(filtered) { item in
                            NavigationLink { SLDramaDetailView(item: item) } label: {
                                dramaCard(item)
                            }
                            .buttonStyle(.plain)
                            .task { await loadMoreIfNeeded(current: item) }
                        }
                    }

                    if loadingMore {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("加载更多…").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                    } else if page < lastPage {
                        Button { Task { await loadMore() } } label: {
                            Text("加载更多")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.accent)
                                .frame(maxWidth: .infinity).padding(.vertical, 12)
                                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    } else if !items.isEmpty {
                        Text("已加载全部 · 共 \(items.count) 个")
                            .font(.system(size: 11)).foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity).padding(.vertical, 10)
                    }
                }
            }
            .padding(16)
        }
        .background(SLTheme.background)
        .navigationTitle("追剧 APP")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { SLDramaSettingsView() } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("追剧接口设置")
            }
        }
        .task { await load(reset: true) }
        .refreshable { await load(reset: true) }
    }

    // MARK: - 卡片

    @ViewBuilder
    private func dramaCard(_ item: SLDramaItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                if let image = coverImages[item.id] {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle()
                        .fill(theme.accentSoft)
                        .overlay(
                            Image(systemName: "film")
                                .font(.system(size: 26))
                                .foregroundStyle(theme.accent.opacity(0.5))
                        )
                }
                if !item.notice.isEmpty {
                    Text(item.notice)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(6)
                }
            }
            .frame(height: 104)
            .clipped()

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title.isEmpty ? "未命名" : item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Label("\(item.views)", systemImage: "eye")
                    Label("\(item.downloads)", systemImage: "arrow.down.to.line")
                    Spacer(minLength: 0)
                    if !item.updateTimeText.isEmpty {
                        Text(item.updateTimeText).lineLimit(1)
                    }
                }
                .font(.system(size: 9.5))
                .foregroundStyle(SLTheme.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
        }
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .task {
            guard coverImages[item.id] == nil,
                  let url = settings.dramaCoverURL(item.cover) else { return }
            let img = await SLDramaCoverCache.load(id: item.id, from: url)
            if let img { coverImages[item.id] = img }
        }
    }

    // MARK: - 加载

    private func load(reset: Bool) async {
        guard !loading, !loadingMore else { return }
        if reset { loading = true } else { loadingMore = true }
        defer { loading = false; loadingMore = false }
        errorMessage = nil
        let target = reset ? 1 : page + 1
        do {
            let result = try await SLDramaService.shared.loadList(page: target, settings: settings)
            if reset {
                items = result.items
            } else {
                var seen = Set(items.map(\.id))
                items += result.items.filter { seen.insert($0.id).inserted }
            }
            lastPage = result.lastPage
            page = result.currentPage
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadMore() async { await load(reset: false) }

    /// 滚到当前最后一个可见卡片时自动翻页（用 filtered，筛选态下不误触发）。
    private func loadMoreIfNeeded(current item: SLDramaItem) async {
        guard !loading, !loadingMore, page < lastPage,
              filtered.last?.id == item.id else { return }
        await load(reset: false)
    }
}
