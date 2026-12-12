import SwiftUI

/// 单条评论：星级、标题、作者与日期、版本、正文。
struct SLReviewRow: View {
    let review: SLAppReview
    var lineLimit: Int? = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { star in
                    Image(systemName: star <= review.rating ? "star.fill" : "star")
                        .font(.system(size: 10))
                        .foregroundStyle(SLTheme.accent)
                }
                Spacer(minLength: 8)
                Text(verbatim: [review.date?.formatted(date: .abbreviated, time: .omitted) ?? "", review.author]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(review.rating) 星")
            if !review.title.isEmpty {
                Text(verbatim: review.title).font(.system(size: 12.5, weight: .semibold))
            }
            Text(verbatim: review.body)
                .font(.system(size: 12)).foregroundStyle(.primary)
                .lineLimit(lineLimit).fixedSize(horizontal: false, vertical: true)
            if !review.version.isEmpty {
                Text("版本 \(review.version)").font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .textSelection(.enabled)
    }
}

/// 详情页的评论卡片：展示最新 3 条 + 进入全部评论。
struct SLReviewsCard: View {
    let appID: String
    let country: String
    @State private var reviews: [SLAppReview] = []
    @State private var loaded = false

    var body: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                SLSectionTitle(text: "评论")
                if !loaded {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.75)
                        Text("正在读取评论…").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                } else if reviews.isEmpty {
                    Text("这个地区暂时没有评论。").font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    ForEach(reviews.prefix(3)) { SLReviewRow(review: $0, lineLimit: 4) }
                }
                NavigationLink {
                    SLReviewsView(appID: appID, initialCountry: country)
                } label: {
                    HStack {
                        Label("全部评论", systemImage: "text.bubble").font(.system(size: 12.5))
                        Spacer()
                        Image(systemName: "chevron.forward").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .task(id: "\(appID)-\(country)") {
            loaded = false
            reviews = (try? await SLReviewService.reviews(appID: appID, country: country, page: 1)) ?? []
            loaded = true
        }
    }
}

/// 全部评论：分页加载 + 星级筛选 + 地区切换。数据只保留当前地区，
/// 切地区即清空，避免多地区累积占用内存。
struct SLReviewsView: View {
    let appID: String
    @State private var country: String
    @State private var reviews: [SLAppReview] = []
    @State private var page = 0
    @State private var finished = false
    @State private var loading = false
    @State private var issue: String?
    @State private var rating = 0

    init(appID: String, initialCountry: String) {
        self.appID = appID
        _country = State(initialValue: initialCountry.uppercased())
    }

    private var shown: [SLAppReview] {
        rating == 0 ? reviews : reviews.filter { $0.rating == rating }
    }

    private var regions: [String] {
        var list = [country]
        for code in SLStoreService.countries.map({ $0.code }) where !list.contains(code) { list.append(code) }
        return list
    }

    var body: some View {
        List {
            Section {
                Picker("评分", selection: $rating) {
                    Text("全部").tag(0)
                    ForEach((1...5).reversed(), id: \.self) { Text("\($0) ★").tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
            }
            if let issue, reviews.isEmpty {
                Section {
                    VStack(spacing: 8) {
                        Text(issue).font(.system(size: 12)).foregroundStyle(.secondary)
                        Button("重试") { Task { await loadMore() } }.font(.system(size: 12))
                    }
                }
            }
            ForEach(shown) { review in
                Section { SLReviewRow(review: review, lineLimit: nil) }
            }
            if !finished {
                Section {
                    Button {
                        Task { await loadMore() }
                    } label: {
                        HStack {
                            Spacer()
                            if loading { ProgressView() } else { Text("加载更多").font(.system(size: 12.5)) }
                            Spacer()
                        }
                    }
                    .disabled(loading)
                }
            } else if reviews.isEmpty {
                Section { Text("这个地区暂时没有评论。").foregroundStyle(.secondary).font(.system(size: 12)) }
            }
        }
        .background(SLTheme.background)
        .navigationTitle("评论")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ForEach(regions, id: \.self) { code in
                        Button {
                            switchTo(code)
                        } label: {
                            if code == country {
                                Label(SLStoreService.countries.first { $0.code == code }?.name ?? code, systemImage: "checkmark")
                            } else {
                                Text(SLStoreService.countries.first { $0.code == code }?.name ?? code)
                            }
                        }
                    }
                } label: {
                    Text(country).font(.system(size: 12, weight: .medium)).frame(minWidth: 40, minHeight: 40)
                }
            }
        }
        .task { if reviews.isEmpty { await loadMore() } }
    }

    private func switchTo(_ code: String) {
        guard code != country else { return }
        country = code
        reviews = []
        page = 0
        finished = false
        issue = nil
        rating = 0
        Task { await loadMore() }
    }

    private func loadMore() async {
        guard !loading, !finished else { return }
        loading = true
        defer { loading = false }
        let next = page + 1
        let requested = country
        do {
            let batch = try await SLReviewService.reviews(appID: appID, country: requested, page: next)
            guard requested == country else { return }
            let known = Set(reviews.map(\.id))
            reviews += batch.filter { !known.contains($0.id) }
            page = next
            finished = batch.isEmpty || next >= SLReviewService.lastPage
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }
}
