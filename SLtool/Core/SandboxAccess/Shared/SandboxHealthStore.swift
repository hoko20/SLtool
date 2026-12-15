import SwiftUI
import Combine

/// 沙盒检查的共享状态与检查动作。
///
/// 进程内只维护一份检查结果：设置页的共享能力区与沙盒检查中心都绑定同一个 store，
/// 进哪个页面看到的都是同一份扫描进度与结论，不再各自维护一套 @State。
@MainActor
final class SandboxHealthStore: ObservableObject {
    static let shared = SandboxHealthStore()

    @Published var health: SandboxHealth = .checking
    @Published var checking = true
    @Published var scanFound = 0
    @Published var scanTotal = 0
    /// 原生回调稀疏时用它做平滑推进，避免进度长期停在 0%。
    @Published var progressFloor = 0.0
    @Published var progressPulse = 0.0
    @Published var errorText: String?
    /// 返回本页时 SwiftUI 会再次触发 .task；只在首次进入时做检查。
    private var didInitialLoad = false

    /// 进度心跳：原生回调稀疏时平滑推进，不需要每个承载页面各挂一个 Timer。
    /// 只在 checking 期间运行——空闲时不空转，避免常驻 4Hz 定时器白耗电。
    private let progressTimer = Timer.publish(every: 0.25, on: .main, in: .common)
    private var timerCancellable: AnyCancellable?
    private var checkingCancellable: AnyCancellable?

    init() {
        checkingCancellable = $checking
            .receive(on: RunLoop.main)
            .sink { [weak self] checking in
                guard let self else { return }
                if checking {
                    guard self.timerCancellable == nil else { return }
                    self.timerCancellable = self.progressTimer
                        .autoconnect()
                        .sink { [weak self] _ in self?.tick() }
                } else {
                    self.timerCancellable?.cancel()
                    self.timerCancellable = nil
                }
            }
    }

    /// 原生 progress 给出真实下界；心跳只做视觉推进，不会回退也不会假装完成。
    var animatedProgress: Double? {
        guard checking else { return nil }
        return min(0.99, max(progressFloor, progressFloor + progressPulse))
    }

    func tick() {
        guard checking else { return }
        progressPulse = min(0.55, progressPulse + 0.012)
    }

    /// 首次进入只做秒级的后端探测，不阻塞等全盘容器枚举。
    /// 全量扫描（含抽样授权）只在用户点「快速检查」或重置后触发；
    /// 容器数量则在真正进容器列表页时按需统计。冷启动首屏不再转圈。
    func loadIfNeeded() async {
        guard !didInitialLoad else { return }
        didInitialLoad = true
        let result = await Task.detached(priority: .userInitiated) {
            SandboxAccessService.quickHealth()
        }.value
        health = result
        checking = false
    }

    func refresh(forceScan: Bool = false) async {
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

    func resetCache() {
        Task { @MainActor in
            let error = await Task.detached(priority: .userInitiated) {
                SandboxAccessService.resetAccessCache()
            }.value
            // 成功路径由 didResetNotification 统一触发 refresh；
            // 这里只负责显示失败原因，避免同一次重置刷新两遍。
            if let error { errorText = error }
        }
    }

    /// 缓存重置广播后强制重扫，保证卡片上的容器数量是最新的。
    func handleResetNotification() async {
        await refresh(forceScan: true)
    }
}

/// 承载沙盒检查的页面统一挂上失败提示与重置广播刷新。
/// 日志弹窗是 `SandboxHealthContent` 的局部状态，不放这里——
/// 否则设置页与检查中心会各挂一个 sheet 绑同一个开关，出现「一直弹 / 点了不弹」。
extension View {
    @MainActor
    @ViewBuilder
    func sandboxHealthHosting(_ store: SandboxHealthStore) -> some View {
        self
            .alert("操作失败", isPresented: Binding(get: { store.errorText != nil },
                                                    set: { if !$0 { store.errorText = nil } })) {
                Button("好", role: .cancel) { store.errorText = nil }
            } message: {
                Text(store.errorText ?? "")
            }
            .onReceive(NotificationCenter.default.publisher(for: SandboxAccessService.didResetNotification)) { _ in
                Task { await store.handleResetNotification() }
            }
    }
}
