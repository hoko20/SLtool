import SwiftUI

/// 已购项目：拉取购买历史，批量备份 IPA 与导出表格（功能 4）。
/// 完整实现需要商店会话 + 下载引擎；这里先做登录前置与界面骨架。
struct PurchasedView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var accountStore = StoreAccountStore.shared

    @State private var items: [SLStoreApp] = []
    @State private var loading = false

    var body: some View {
        Group {
            if accountStore.isSignedIn {
                List {
                    Section {
                        Button { Task { await load() } } label: {
                            HStack {
                                Label("同步已购项目", systemImage: "arrow.triangle.2.circlepath")
                                Spacer()
                                if loading { ProgressView() }
                            }
                        }
                        .buttonStyle(.plain).tint(SLTheme.accent)
                        .disabled(loading)
                    } footer: {
                        Text("列出这个下载账号购买过的 App，包括已下架但仍可下载的。可批量备份 IPA 或导出表格。")
                            .font(.system(size: 11))
                    }

                    Section("已购 \(items.count)") {
                        ForEach(items) { app in
                            NavigationLink {
                                StoreAppDetailView(app: app).environmentObject(model)
                            } label: {
                                StoreAppRow(app: app)
                            }
                        }
                    }
                    if items.isEmpty && !loading {
                        Section {
                            Text("点上方「同步已购项目」开始拉取").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "bag").font(.system(size: 40)).foregroundStyle(SLTheme.tertiary)
                    Text("需要登录下载账号").font(.system(size: 15, weight: .semibold))
                    Text("已购项目属于商店账号数据，请先登录下载账号。")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(40)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("已购项目")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        // 已购同步需要商店会话请求（DMAP），在下载引擎批次接入。
        model.banner = "已购同步正在接入中，请稍后更新版本"
    }
}
