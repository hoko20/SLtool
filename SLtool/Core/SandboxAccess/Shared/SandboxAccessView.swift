import SwiftUI

/// 设置页的「沙盒容器访问」中心。
///
/// 检查、重置缓存、日志原本挂在 WQFiles 首页，但检查的是进程级共享能力
/// （`SandboxAccessService` / App Group / 容器扫描 / 授权），WQFiles、替换文件、
/// 缓存清理都在用。统一放到这里展示一次，工具页不再各自维护检查 UI。
struct SandboxAccessView: View {
    @State private var health = SandboxHealth.checking
    @State private var checking = true
    @State private var scanFound = 0
    @State private var scanTotal = 0
    /// 原生回调稀疏时用它做平滑推进，避免进度长期停在 0%。
    @State private var progressFloor = 0.0
    @State private var progressPulse = 0.0
    @State private var showLog = false
    @State private var errorText: String?
    /// 返回本页时 SwiftUI 会再次触发 .task；只在首次进入时做检查。
    @State private var didInitialLoad = false

    private let progressTimer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    /// 原生 progress 给出真实下界；心跳只做视觉推进，不会回退也不会假装完成。
    private var animatedProgress: Double? {
        guard checking else { return nil }
        return min(0.99, max(progressFloor, progressFloor + progressPulse))
    }

    var body: some View {
        List {
            Section {
                SandboxHealthCard(health: health,
                                  checking: checking,
                                  scanProgress: animatedProgress,
                                  scanFound: scanFound,
                                  scanTotal: scanTotal,
                                  onCheck: { Task { await refresh() } },
                                  onReset: { resetCache() },
                                  onLog: { showLog = true })
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                    .listRowBackground(Color.clear)
            } footer: {
                Text("这里检查的是所有工具共用的沙盒访问能力。检查通过后，WQFiles 与替换文件直接复用结果，无需在每个工具里重复检测。")
                    .font(.system(size: 11))
            }

            Section("使用这个能力的工具") {
                NavigationLink {
                    WQFilesHomeView()
                } label: {
                    SandboxUsageRow(icon: "folder.fill",
                                    tint: Color(red: 0.30, green: 0.52, blue: 0.98),
                                    title: "WQFiles",
                                    detail: "浏览容器、缓存清理、查看编辑、Wi-Fi 共享")
                }

                NavigationLink {
                    ReplaceFileView()
                } label: {
                    SandboxUsageRow(icon: "arrow.triangle.2.circlepath",
                                    tint: Color(red: 0.72, green: 0.35, blue: 0.30),
                                    title: "替换文件",
                                    detail: "授权目标容器后，用 .aud / .amr 覆盖 .aud_tmp，自动备份")
                }

                NavigationLink {
                    WQFilesCacheView()
                } label: {
                    SandboxUsageRow(icon: "sparkles",
                                    tint: Color(red: 0.42, green: 0.36, blue: 0.86),
                                    title: "缓存清理",
                                    detail: "扫描其他 App 的 Library/Caches 与 tmp")
                }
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
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("沙盒容器访问")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refresh(forceScan: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(checking)
            }
        }
        .task {
            guard !didInitialLoad else { return }
            didInitialLoad = true
            await refresh()
        }
        .onReceive(progressTimer) { _ in
            guard checking else { return }
            progressPulse = min(0.55, progressPulse + 0.012)
        }
        // 重置缓存由 SandboxAccessService 广播；任何页面重置后本页都跟着刷新，
        // 避免设置页还显示上一次的容器数量。
        .onReceive(NotificationCenter.default.publisher(for: SandboxAccessService.didResetNotification)) { _ in
            Task { await refresh() }
        }
        .sheet(isPresented: $showLog) {
            SandboxAccessLogView()
        }
        .alert("操作失败", isPresented: Binding(get: { errorText != nil },
                                                set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    // MARK: - 数据

    private func refresh(forceScan: Bool = false) async {
        checking = true
        health = .checking
        scanFound = 0
        scanTotal = 0
        progressFloor = 0
        progressPulse = 0

        let result = await Task.detached(priority: .userInitiated) {
            let list = SandboxAccessService.scanInstalledApps(refresh: forceScan,
                progress: { fraction, found, _ in
                    Task { @MainActor in
                        self.progressFloor = max(self.progressFloor, fraction)
                        self.progressPulse = 0
                        self.scanFound = max(self.scanFound, found)
                    }
                },
                onAppFound: { _, index, total in
                    Task { @MainActor in
                        self.scanFound = max(self.scanFound, Int(index) + 1)
                        self.scanTotal = max(self.scanTotal, Int(total))
                    }
                })
            return SandboxAccessService.healthCheck(using: list)
        }.value

        health = result
        checking = false
        progressFloor = 0
        progressPulse = 0
    }

    private func resetCache() {
        Task {
            let error = await Task.detached(priority: .userInitiated) {
                SandboxAccessService.resetAccessCache()
            }.value
            // 成功路径由 didResetNotification 统一触发 refresh；
            // 这里只负责显示失败原因，避免同一次重置刷新两遍。
            if let error { errorText = error }
        }
    }
}

/// 共享能力的使用者列表行。
private struct SandboxUsageRow: View {
    let icon: String
    let tint: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
        }
        .padding(.vertical, 2)
    }
}
