import Foundation
import SwiftUI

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
    }

    @Published private(set) var jobs: [Job] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]

    private init() {}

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

    @MainActor
    private func run(id: UUID, account: StoreAccount) async {
        defer { tasks[id] = nil }
        guard let current = job(for: id) else { return }

        do {
            let result = try await SLStoreDownloadEngine.shared.download(
                appID: current.appID,
                versionID: current.versionID,
                account: account,
                onStage: { [weak self] stage in
                    self?.update(id) { job in
                        job.stage = stage.rawValue
                        if stage == .finalizing {
                            job.fraction = 1
                        }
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
            update(id) { job in
                job.status = .succeeded
                job.stage = "完成"
                job.fraction = 1
                job.received = result.size
                if job.expected <= 0 { job.expected = result.size }
                job.result = result
                job.error = nil
            }
        } catch is CancellationError {
            update(id) { job in
                job.status = .cancelled
                job.stage = "已取消"
                job.error = "已取消下载"
            }
        } catch {
            update(id) { job in
                job.status = .failed
                job.stage = "失败"
                job.error = error.localizedDescription
            }
        }
    }

    @MainActor
    private func update(_ id: UUID, _ mutate: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        mutate(&jobs[index])
    }
}

/// 全局下载悬浮条：离开详情页后仍能看到进度并取消，点按回到商店页。
struct StoreDownloadHUD: View {
    @EnvironmentObject private var center: StoreDownloadCenter

    var body: some View {
        if let job = center.jobs.first(where: { $0.status == .running }) {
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
                        center.cancel(id: job.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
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
