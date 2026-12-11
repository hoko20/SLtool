import SwiftUI

/// 商店搜索页。输入关键词 / App ID，调用公开接口；结果点击进详情。
struct SearchView: View {
    @EnvironmentObject private var model: AppModel
    let initialQuery: String
    let country: String
    let platform: SLStorePlatform

    @State private var query: String
    @State private var results: [SLStoreApp] = []
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var searched = false

    init(initialQuery: String, country: String, platform: SLStorePlatform) {
        self.initialQuery = initialQuery
        self.country = country
        self.platform = platform
        _query = State(initialValue: initialQuery)
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    TextField("名称 / App ID / 链接", text: $query)
                        .font(.system(size: 13))
                        .submitLabel(.search)
                        .onSubmit { Task { await runSearch() } }
                    Button {
                        Task { await runSearch() }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .buttonStyle(.plain)
                    .tint(SLTheme.accent)
                    .disabled(loading)
                }
            }

            if loading {
                Section {
                    HStack { Spacer(); ProgressView(); Spacer() }
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.danger)
                }
            }

            if searched && !loading && results.isEmpty && errorMessage == nil {
                Section {
                    Text("没有找到应用").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }

            Section("结果 \(results.count)") {
                ForEach(results) { app in
                    NavigationLink {
                        StoreAppDetailView(app: app).environmentObject(model)
                    } label: {
                        StoreAppRow(app: app)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("搜索")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !initialQuery.isEmpty { await runSearch() }
        }
    }

    private func runSearch() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        loading = true
        searched = true
        errorMessage = nil
        defer { loading = false }
        let q = SLStoreQuery.parse(text) ?? .keyword(text)
        let context = SLStoreContext(country: country, platform: platform)
        do {
            results = try await SLStoreService.shared.search(q, context: context)
        } catch {
            errorMessage = error.localizedDescription
            results = []
        }
    }
}
