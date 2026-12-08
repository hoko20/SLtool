import SwiftUI

/// 沙盒检查的可复用内容：检查卡片 + 三条说明。
///
/// 设置页的共享能力区直接铺开这份内容，沙盒检查中心也复用它；
/// 两者绑定同一个 `SandboxHealthStore.shared`，扫描结果与进度只维护一份。
struct SandboxHealthContent: View {
    @ObservedObject private var store = SandboxHealthStore.shared

    var body: some View {
        Section {
            SandboxHealthCard(health: store.health,
                              checking: store.checking,
                              scanProgress: store.animatedProgress,
                              scanFound: store.scanFound,
                              scanTotal: store.scanTotal,
                              onCheck: { Task { await store.refresh() } },
                              onReset: { store.resetCache() },
                              onLog: { store.showLog = true })
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                .listRowBackground(Color.clear)
        } footer: {
            Text("这里检查的是所有工具共用的沙盒访问能力。检查通过后，WQFiles 与替换文件直接复用结果，无需在每个工具里重复检测。")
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
}
