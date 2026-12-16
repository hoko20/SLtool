import SwiftUI

/// 追剧 APP 接口设置：列表/详情模板、分类、排序、令牌、站点根地址都可自定义。
struct SLDramaSettingsView: View {
    @StateObject private var store = StoreSettingsStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showResetConfirm = false
    @State private var testResult: String?

    private var settings: StoreSettings { store.settings }

    var body: some View {
        List {
            Section {
                TextField("列表接口模板", text: Binding(
                    get: { store.settings.dramaListTemplate },
                    set: { store.settings.dramaListTemplate = $0 }
                ), axis: .vertical)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(3...6)
                Text("占位符：{id} 分类 · {page} 页码 · {sort} 排序")
                    .font(.system(size: 10)).foregroundStyle(.secondary)

                TextField("详情接口模板", text: Binding(
                    get: { store.settings.dramaDetailTemplate },
                    set: { store.settings.dramaDetailTemplate = $0 }
                ), axis: .vertical)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(3...6)
                Text("占位符：{id} 文章 ID · {token} 访问令牌")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            } header: {
                Text("接口地址")
            } footer: {
                Text("改成你自己的资源站接口即可。返回结构需与原接口一致：code=1、data 内含列表/详情字段。")
            }

            Section("参数") {
                labeledField("分类 ID", text: Binding(
                    get: { store.settings.dramaCategoryID },
                    set: { store.settings.dramaCategoryID = $0 }
                ))
                labeledField("排序", text: Binding(
                    get: { store.settings.dramaSort },
                    set: { store.settings.dramaSort = $0 }
                ))
                labeledField("令牌 Token", text: Binding(
                    get: { store.settings.dramaToken },
                    set: { store.settings.dramaToken = $0 }
                ))
                labeledField("站点根地址", text: Binding(
                    get: { store.settings.dramaBaseURL },
                    set: { store.settings.dramaBaseURL = $0 }
                ))
                Text("站点根地址用于拼接相对封面路径（如 /storage/...）。")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }

            Section {
                Button { Task { await testList() } } label: {
                    HStack {
                        Label("测试列表接口", systemImage: "network")
                        Spacer()
                        if let testResult { Text(testResult).font(.system(size: 11)).foregroundStyle(.secondary) }
                    }
                }
                Button("恢复默认接口") { showResetConfirm = true }
                    .foregroundStyle(SLTheme.danger)
            } footer: {
                Text("测试会按当前配置拉第 1 页，只做连通性校验。")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("追剧接口设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { dismiss() }.fontWeight(.semibold)
            }
        }
        .alert("恢复默认接口？", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("恢复", role: .destructive) { resetDramaSettings() }
        } message: {
            Text("列表/详情模板与分类、排序、令牌、站点地址都会恢复到内置默认值。")
        }
    }

    private func labeledField(_ title: String, text: Binding<String>) -> some View {
        HStack {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(width: 88, alignment: .leading)
            TextField("", text: text)
                .font(.system(size: 12, design: .monospaced))
        }
    }

    private func resetDramaSettings() {
        var s = store.settings
        s.dramaListTemplate = StoreSettings.defaultDramaListTemplate
        s.dramaDetailTemplate = StoreSettings.defaultDramaDetailTemplate
        s.dramaCategoryID = StoreSettings.defaultDramaCategoryID
        s.dramaSort = StoreSettings.defaultDramaSort
        s.dramaToken = StoreSettings.defaultDramaToken
        s.dramaBaseURL = StoreSettings.defaultDramaBaseURL
        store.settings = s
        testResult = nil
    }

    private func testList() async {
        testResult = "测试中…"
        do {
            let page = try await SLDramaService.shared.loadList(page: 1, settings: settings)
            testResult = "成功 · \(page.total) 条"
        } catch {
            testResult = "失败：\(error.localizedDescription)"
        }
    }
}
