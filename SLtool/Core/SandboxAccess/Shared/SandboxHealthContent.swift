import SwiftUI

/// 沙盒检查的可复用内容：检查卡片 + 说明。
///
/// 设置页的共享能力区直接铺开这份内容，沙盒检查中心也复用它；
/// 两者绑定同一个 `SandboxHealthStore.shared`，扫描结果与进度只维护一份。
///
/// 日志弹窗由承载页面提供 `onLog` 回调：
/// 不能把 sheet 的 `@State` 放在本视图里——它被嵌进 `List` 的 cell，
/// 检查心跳刷新时 cell 会被重建、`@State` 归零，表现为「点日志弹出后又自己关」。
/// 状态提到稳定的承载页后，两个入口各自独立，也不会串台。
struct SandboxHealthContent: View {
    @ObservedObject private var store = SandboxHealthStore.shared
    var onLog: (() -> Void)? = nil

    var body: some View {
        Group {
            Section {
                SandboxHealthCard(health: store.health,
                                  checking: store.checking,
                                  scanProgress: store.animatedProgress,
                                  scanFound: store.scanFound,
                                  scanTotal: store.scanTotal,
                                  onCheck: { Task { await store.refresh() } },
                                  onReset: { store.resetCache() },
                                  onLog: { onLog?() })
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                    .listRowBackground(Color.clear)
            } header: {
                Text("沙盒容器")
            } footer: {
                Text("沙盒容器访问基于 hotd0g（lost_fnm，GPL-3.0），不需要 App Group 或特殊权限，免费签名即可，支持 iOS 15–27。")
                    .font(.system(size: 11))
            }

            Section("hotd0g") {
                NavigationLink {
                    HotdogSetupView()
                } label: {
                    Label("本地设置与服务状态", systemImage: "shield.checkered")
                }

                Label("iOS 18 / 27 需要先在「文件」App 选一个「我的 iPhone」下的文件夹作为 carrier；iOS 15–17 不需要。",
                      systemImage: "folder.badge.questionmark")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section("说明") {
                Label("hotd0g 只能访问 /private/var/mobile 及其 Containers / Media / Library；App 包与系统数据不在范围内。",
                      systemImage: "exclamationmark.shield.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Label("Siri Shortcuts 服务若卡死或重启，按本地设置里的提示重启设备即可恢复。",
                      systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Label("扫描结果、名称解析与授权状态在进程内只有一份；重置一次，所有工具同时失效并重新加载。",
                      systemImage: "memorychip.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
