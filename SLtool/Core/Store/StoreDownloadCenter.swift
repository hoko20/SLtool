import Foundation
import SwiftUI
import Network

/// 商店 IPA 下载的全局任务中心。
///
/// 下载状态不再挂在 `StoreAppDetailView` 的 @State 上：退出详情页、切换页签、
/// 从已购项目跳走都不会取消任务，回到任意页面都能看到实时进度和结果。
final class StoreDownloadCenter: ObservableObject {
    static let shared = StoreDownloadCenter()

    struct Job: Identifiable, Equatable, Sendable {
        enum Status: String, Sendable {
            case running
            case succeeded
            case failed
            case cancelled
        }

        let id: UUID
        let appID: String
        let appName: String
        let versionID: String?
        let versionLabel: String
        let startedAt: Date
        var status: Status = .running
        var stage: String = "准备下载"
        var fraction: Double?
        var received: Int64 = 0
        var expected: Int64 = 0
        var bytesPerSecond: Int64 = 0
        var error: String?
        var result: SLStoreDownloadEngine.DownloadedIPA?
        /// 只隐藏悬浮进度条，不取消任务。下载完成后随记录一起清理。
        var hiddenFromHUD = false
    }

    @Published private(set) var jobs: [Job] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]

    private init() {
        StoreNetworkMonitor.shared.start()
    }

    private enum CenterError: LocalizedError {
        case wifiRequired
        case unknown

        var errorDescription: String? {
            switch self {
            case .wifiRequired: return "已开启「仅 Wi-Fi 下载」，当前不是 Wi-Fi 网络，下载未开始。"
            case .unknown: return "下载失败，请重试"
            }
        }
    }

    /// 同一个 App + 版本只保留一个进行中的任务，重复点击直接返回已存在的任务 ID。
    @discardableResult
    @MainActor
    func enqueue(appID: String,
                 appName: String,
                 versionID: String?,
                 versionLabel: String,
                 account: StoreAccount) -> UUID {
        if let active = jobs.first(where: {
            $0.appID == appID && $0.versionID == versionID && $0.status == .running
        }) {
            return active.id
        }

        prune()
        let job = Job(id: UUID(), appID: appID, appName: appName,
                      versionID: versionID, versionLabel: versionLabel,
                      startedAt: Date())
        jobs.insert(job, at: 0)
        let id = job.id

        // 不绑定到任何 SwiftUI 视图生命周期：视图退出不会触发取消。
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(id: id, account: account)
        }
        tasks[id] = task
        return id
    }

    @MainActor
    var runningCount: Int { jobs.filter { $0.status == .running }.count }

    @MainActor
    func isActive(appID: String, versionID: String? = nil) -> Bool {
        jobs.contains { job in
            job.appID == appID && job.status == .running &&
            (versionID == nil || job.versionID == versionID)
        }
    }

    @MainActor
    func job(for id: UUID) -> Job? { jobs.first { $0.id == id } }

    /// 详情页展示用：优先进行中，其次最近一次已完成/失败的任务。
    @MainActor
    func latestJob(appID: String) -> Job? { jobs.first { $0.appID == appID } }

    /// X 只收起悬浮条；任务继续跑，可从「商店 → 下载任务」查看。
    @MainActor
    func hideHUD(id: UUID) {
        update(id) { $0.hiddenFromHUD = true }
    }

    @MainActor
    func cancel(id: UUID) {
        guard let job = job(for: id), job.status == .running else { return }
        tasks[id]?.cancel()
        update(id) { job in
            job.stage = "正在取消…"
        }
    }

    @MainActor
    func remove(id: UUID) {
        tasks[id]?.cancel()
        tasks[id] = nil
        jobs.removeAll { $0.id == id }
    }

    @MainActor
    func clearFinished() {
        let finished = jobs.filter { $0.status != .running }
        for job in finished { tasks[job.id] = nil }
        jobs.removeAll { $0.status != .running }
    }

    /// 会话内任务记录限界：避免反复下载把 jobs 数组越攒越大。
    /// 已完成的 IPA 本体由 StoreDownloadLibrary 从目录读取，不依赖这里的记录。
    @MainActor
    private func prune() {
        let finished = jobs.filter { $0.status != .running }
        if finished.count > 20 {
            let keep = Set(finished.suffix(20).map(\.id))
            jobs.removeAll { $0.status != .running && !keep.contains($0.id) }
        }
        if jobs.count > 60 {
            let keep = Set(jobs.prefix(60).map(\.id))
            jobs.removeAll { !keep.contains($0.id) }
        }
    }

    @MainActor
    private func run(id: UUID, account: StoreAccount) async {
        defer { tasks[id] = nil }
        guard job(for: id) != nil else { return }

        do {
            if StoreSettingsStore.shared.settings.wifiOnly && !StoreNetworkMonitor.shared.isWiFi {
                throw CenterError.wifiRequired
            }
            let result = try await performDownload(id: id, account: account)
            update(id) { job in
                job.status = .succeeded
                job.stage = "完成"
                job.fraction = 1
                job.received = result.size
                if job.expected <= 0 { job.expected = result.size }
                job.result = result
                job.error = nil
                job.hiddenFromHUD = true
            }
            if StoreSettingsStore.shared.settings.autoInstall {
                Task { @MainActor in
                    do {
                        try await AppModel.shared.install(ipa: result.fileURL)
                    } catch {
                        AppModel.shared.banner = "下载完成，自动安装失败：\(error.localizedDescription)"
                    }
                }
            }
        } catch is CancellationError {
            update(id) { job in
                job.status = .cancelled
                job.stage = "已取消"
                job.error = "已取消下载"
                job.hiddenFromHUD = true
            }
        } catch {
            update(id) { job in
                job.status = .failed
                job.stage = "失败"
                job.error = error.localizedDescription
                job.hiddenFromHUD = true
            }
        }
    }

    @MainActor
    private func performDownload(id: UUID, account: StoreAccount) async throws -> SLStoreDownloadEngine.DownloadedIPA {
        let attempts = max(1, StoreSettingsStore.shared.settings.retryCount + 1)
        var lastError: Error?
        for attempt in 1...attempts {
            guard let current = job(for: id) else { throw CancellationError() }
            do {
                return try await SLStoreDownloadEngine.shared.download(
                    appID: current.appID,
                    versionID: current.versionID,
                    account: account,
                    onStage: { [weak self] stage in
                        self?.update(id) { job in
                            job.stage = stage.rawValue
                            if stage == .finalizing { job.fraction = 1 }
                        }
                    },
                    onProgress: { [weak self] progress in
                        self?.update(id) { job in
                            if progress.received >= 0 { job.received = progress.received }
                            if progress.expected > 0 { job.expected = progress.expected }
                            if let fraction = progress.fraction { job.fraction = fraction }
                            if progress.bytesPerSecond > 0 { job.bytesPerSecond = progress.bytesPerSecond }
                            if progress.finished {
                                job.fraction = 1
                                job.stage = "写入授权信息"
                            }
                        }
                    }
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                guard attempt < attempts, Self.isRetryable(error) else { throw error }
                update(id) { job in
                    job.stage = "网络波动，正在重试 \(attempt)/\(attempts - 1)"
                    job.fraction = nil
                    job.received = 0
                    job.expected = 0
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
        }
        throw lastError ?? CenterError.unknown
    }

    nonisolated private static func isRetryable(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("http 5") || text.contains("网络") ||
               text.contains("timed out") || text.contains("超时") ||
               text.contains("connection was lost")
    }

    @MainActor
    private func update(_ id: UUID, _ mutate: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        mutate(&jobs[index])
    }
}

/// 常驻的网络类型监测。只在「仅 Wi-Fi 下载」开启时用于前置判断，
/// 不在列表/详情页反复创建 NWPathMonitor，避免无谓的线程和内存开销。
private final class StoreNetworkMonitor {
    static let shared = StoreNetworkMonitor()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var started = false
    private var currentIsWiFi = true

    var isWiFi: Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentIsWiFi
    }

    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            self.currentIsWiFi = path.usesInterfaceType(.wifi)
            self.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "SLtool.StoreNetworkMonitor"))
    }
}

/// 全局下载悬浮条：点 X 只收起进度，任务继续在后台跑并可从下载列表查看。
struct StoreDownloadHUD: View {
    @EnvironmentObject private var center: StoreDownloadCenter
    @EnvironmentObject private var model: AppModel
    var onOpenDownloads: () -> Void = {}

    private var running: [StoreDownloadCenter.Job] {
        center.jobs.filter { $0.status == .running }
    }

    var body: some View {
        if let job = running.first(where: { !$0.hiddenFromHUD }) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(SLTheme.accent)
                    Text(job.appName).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    if let fraction = job.fraction {
                        Text(String(format: "%.0f%%", fraction * 100))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            center.hideHUD(id: job.id)
                        }
                        model.banner = "已在后台任务下载，到「商店 → 下载任务」查看进度"
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("收起进度条，后台继续下载")
                }
                ProgressView(value: job.fraction ?? 0)
                    .progressViewStyle(.linear)
                    .tint(SLTheme.accent)
                Text(Self.detail(job))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(SLTheme.accent.opacity(0.18), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
            .padding(.horizontal, 18)
            .padding(.bottom, 82)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if !running.isEmpty {
            // 已收起进度：只保留一枚小胶囊作为入口，不遮挡内容。
            Button { onOpenDownloads() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle")
                    Text(running.count > 1 ? "\(running.count) 个后台下载 · 查看" : "后台下载中 · 查看")
                        .font(.system(size: 11, weight: .medium))
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay {
                    Capsule().stroke(SLTheme.accent.opacity(0.18), lineWidth: 1)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .shadow(color: .black.opacity(0.10), radius: 10, y: 4)
            .padding(.bottom, 82)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    static func detail(_ job: StoreDownloadCenter.Job) -> String {
        let parts: [String] = [
            job.stage,
            Self.bytes(job.received),
            job.expected > 0 ? "/ \(Self.bytes(job.expected))" : "",
            job.bytesPerSecond > 0 ? "· \(Self.speed(job.bytesPerSecond))" : ""
        ]
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func bytes(_ value: Int64) -> String {
        guard value >= 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func speed(_ value: Int64) -> String {
        guard value > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file) + "/s"
    }
}
