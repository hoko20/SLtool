import SwiftUI

/// 沙盒检查的可复用内容：检查卡片 + 说明。
///
/// 设置页的共享能力区直接铺开这份内容，沙盒检查中心也复用它；
/// 两者绑定同一个 `SandboxHealthStore.shared`，扫描结果与进度只维护一份。
///
/// 日志弹窗、失败提示都是**本视图的局部状态**，不放在共享 store 里：
/// 共享 `showLog` 会让设置页与 WQFiles 检查中心同时响应同一个开关，
/// 出现「一直弹」或「点了不弹」的串台问题。
struct SandboxHealthContent: View {
    @ObservedObject private var store = SandboxHealthStore.shared
    @State private var showLog = false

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
                                  onLog: { showLog = true })
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                    .listRowBackground(Color.clear)
            } header: {
                Text("沙盒容器")
            } footer: {
                Text("沙盒容器访问基于 worse_query（Taj C / forcequitOS，GPL-3.0）实现，支持 iOS 26.0–27.2。iOS 27.3 beta 2 起 Apple 已修复该漏洞，跨 App 容器访问将不可用。")
                    .font(.system(size: 11))
            }

            Section("说明") {
                Label("签名必须保留 App Group，否则无法跨 App 读取容器；失败时先在这里看检查结果与日志。",
                      systemImage: "exclamationmark.shield.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Label("iOS 26 不能直接授权系统容器的父目录，进入子容器时再逐个授权即可。",
                      systemImage: "lock.shield.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Label("扫描结果、名称解析与授权状态在进程内只有一份；重置一次，所有工具同时失效并重新加载。",
                      systemImage: "memorychip.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $showLog) {
            SandboxAccessLogView()
        }
    }
}
