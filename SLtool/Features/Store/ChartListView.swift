import SwiftUI

/// 榜单列表：免费/付费/畅销，走公开 RSS 接口。
struct ChartListView: View {
    @EnvironmentObject private var model: AppModel
    let chart: SLStoreChart
    let country: String
    let platform: SLStorePlatform

    @State private var apps: [SLStoreApp] = []
    @State private var loading = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            if loading {
                Section { HStack { Spacer(); ProgressView(); Spacer() } }
            }
            if let errorMessage {
                Section {
                    Text(errorMessage).font(.system(size: 12)).foregroundStyle(SLTheme.danger)
                    Button("重试") { Task { await load() } }
                        .font(.system(size: 12))
                }
            }
            if !loading && apps.isEmpty && errorMessage == nil {
                Section { Text("榜单暂时为空").font(.system(size: 12)).foregroundStyle(.secondary) }
            }
            Section("\(chart.title) · \(SLStoreService.countries.first { $0.code == country }?.name ?? country)") {
                ForEach(apps) { app in
                    NavigationLink {
                        StoreAppDetailView(app: app).environmentObject(model)
                    } label: {
                        StoreAppRow(app: app)
                    }
                }
            }
            Section {
                Text("榜单做了 30 分钟本地缓存；网络失败时最多回退 7 天内的结果，图标只做内存复用。")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle(chart.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        let context = SLStoreContext(country: country, platform: platform)
        do {
            apps = try await SLStoreService.shared.search(.chart(chart), context: context)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
