import SwiftUI

/// 设置页的「沙盒容器访问」中心。
///
/// 检查、重置缓存、日志原本挂在 WQFiles 首页，但检查的是进程级共享能力
/// （`SandboxAccessService` / App Group / 容器扫描 / 授权），WQFiles、替换文件、
/// 缓存清理都在用。统一放到这里展示一次，工具页不再各自维护检查 UI。
///
/// 卡片、说明、状态全部复用共享组件与 `SandboxHealthStore.shared`；
/// 设置页的共享能力区也直接铺开同一份内容，两处结论永远一致。
struct SandboxAccessView: View {
    @ObservedObject private var store = SandboxHealthStore.shared
    /// 日志弹窗状态放在页面根层，不在 List cell 里，避免刷新时自动关闭。
    @State private var showLog = false

    var body: some View {
        List {
            SandboxHealthContent { showLog = true }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("沙盒容器访问")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await store.refresh(forceScan: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(store.checking)
            }
        }
        .task {
            await store.loadIfNeeded()
        }
        .sheet(isPresented: $showLog) { SandboxAccessLogView() }
        .sandboxHealthHosting(store)
    }
}
