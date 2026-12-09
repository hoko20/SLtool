import SwiftUI
import UIKit

/// 缓存清理页：扫描每个 App 的 `Library/Caches` 与 `tmp`。
/// 点按行进入该 App 的缓存目录；右侧垃圾桶单独清理这个 App。
struct WQFilesCacheView: View {
    @State private var items: [WQFilesCacheItem] = []
    @State private var scanning = true
    @State private var cleaning = false
    @State private var scanned = false
    @State private var pending: [WQFilesCacheItem] = []
    @State private var confirmClean = false
    @State private var browsing: WQFilesCacheItem?
    @State private var resultText: String?
    @State private var errorText: String?
    @State private var scanFound = 0
    /// 正在统计缓存的 App 数 / 本轮扫描发现的 App 总数。
    @State private var scanDone = 0
    @State private var scanTotal = 0
    /// 本工具自身产生的缓存：按功能展示，说明属于哪个工具。
    @State private var toolCaches: [ToolCacheItem] = []
    @State private var pendingToolCache: ToolCacheItem?
    @State private var confirmToolCacheClean = false
    @State private var toolResultText: String?

    private var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.totalBytes }
            + toolCaches.reduce(0) { $0 + $1.bytes }
    }

    private var pendingBytes: Int64 {
        pending.reduce(0) { $0 + $1.totalBytes }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                summaryCard

                if let resultText {
                    Label(resultText, systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.success)
                        .fixedSize(horizontal: false, vertical: true)
                }

                toolCacheSection
                content
                footer
            }
            .padding(16)
        }
        .background(WQPalette.background)
        .navigationTitle("缓存清理")
        .navigationBarTitleDisplayMode(.large)
        .task {
            guard !scanned else { return }
            await scan()
        }
        // 首页重置访问缓存后，这里跟着重扫，避免列表还停留在旧容器数据。
        .onReceive(NotificationCenter.default.publisher(for: SandboxAccessService.didResetNotification)) { _ in
            Task { await scan(force: true) }
        }
        .alert("清理缓存？", isPresented: $confirmClean) {
            Button("取消", role: .cancel) { pending = [] }
            Button("清理", role: .destructive) { clean() }
        } message: {
            Text("将清空 \(pending.count) 个 App 的 Library/Caches 与 tmp，约 \(WQFilesPathText.size(pendingBytes))。清理前建议先关闭对应 App。")
        }
        .alert("清理工具缓存？", isPresented: $confirmToolCacheClean) {
            Button("取消", role: .cancel) { pendingToolCache = nil }
            Button("清理", role: .destructive) {
                if let item = pendingToolCache {
                    let freed = ToolCacheRegistry.clean(item)
                    toolResultText = "已清理「\(item.name)」缓存，释放 \(WQFilesPathText.size(freed))"
                    toolCaches = ToolCacheRegistry.items
                }
                pendingToolCache = nil
            }
        } message: {
            Text("将清理「\(pendingToolCache?.name ?? "")」产生的缓存文件。\(pendingToolCache?.detail ?? "")")
        }
        .alert("操作失败", isPresented: Binding(get: { errorText != nil },
                                             set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
        .sheet(item: $browsing) { item in
            NavigationStack {
                SLFileBrowserView(root: URL(fileURLWithPath: item.containerPath + "/Library/Caches"),
                                  title: "\(item.name) · Caches",
                                  allowsEditing: true,
                                  onClose: { browsing = nil })
            }
        }
    }

    // MARK: - 顶部汇总

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("可释放空间")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WQPalette.secondary)

            Text(scanning ? "扫描中" : WQFilesPathText.size(totalBytes))
                .font(.system(size: 46, weight: .bold, design: .rounded))
                .foregroundStyle(WQPalette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            Text(scanning
                 ? "正在扫描 \(scanDone)/\(max(scanTotal, 1))"
                 : "\(items.count) 个应用 · \(toolCaches.count) 项工具缓存")
                .font(.system(size: 14))
                .foregroundStyle(WQPalette.secondary)
                .lineLimit(1)

            HStack(spacing: 10) {
                SmallAction(system: "arrow.clockwise", title: "重新扫描") {
                    Task { await scan(force: true) }
                }
                .disabled(scanning || cleaning)

                SmallAction(system: "trash", title: "全部清理", tint: WQPalette.danger) {
                    askClean(items)
                }
                .disabled(scanning || cleaning || items.isEmpty)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WQPalette.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: Color.black.opacity(0.035), radius: 14, x: 0, y: 5)
    }

    private struct SmallAction: View {
        let system: String
        let title: String
        let tint: Color
        let action: () -> Void

        init(system: String, title: String, tint: Color = WQPalette.ink, action: @escaping () -> Void) {
            self.system = system
            self.title = title
            self.tint = tint
            self.action = action
        }

        var body: some View {
            Button(action: action) {
                HStack(spacing: 5) {
                    Image(systemName: system).font(.system(size: 12, weight: .semibold))
                    Text(title).font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(tint.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 工具自身缓存

    private var toolCacheSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("工具缓存")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            if let toolResultText {
                Label(toolResultText, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(SLTheme.success)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(toolCaches) { item in
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(SLTheme.accent.opacity(0.12))
                        Image(systemName: item.id == "audio-convert" ? "waveform" : "waveform.circle")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                    }
                    .frame(width: 38, height: 38)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(item.name)
                                .font(.system(size: 14, weight: .semibold))
                            Text(WQFilesPathText.size(item.bytes))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        Text(item.detail)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 4)

                    Button {
                        pendingToolCache = item
                        confirmToolCacheClean = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WQPalette.danger)
                            .frame(width: 32, height: 32)
                            .background(WQPalette.placeholder,
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(item.bytes <= 0)
                }
                .padding(12)
                .background(WQPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    // MARK: - 列表

    @ViewBuilder
    private var content: some View {
        if items.isEmpty {
            if !scanning {
                Text("没有超过 64KB 的缓存。也可能是当前签名无法访问其他 App 的容器，可以回首页重新检查访问状态。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text(scanning
                     ? "可清理应用 \(items.count) · 已发现容器 \(scanFound)"
                     : "可清理应用 \(items.count)")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)

                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(items) { item in
                        row(item)
                    }
                }
            }
        }
    }

    private func row(_ item: WQFilesCacheItem) -> some View {
        HStack(spacing: 12) {
            Button {
                open(item)
            } label: {
                HStack(spacing: 14) {
                    WQFilesAppIcon(bundleID: item.bundleID, size: 50)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(SandboxDisplayName.resolve(item.bundleID))
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(WQPalette.ink)
                            .lineLimit(1)
                        Text("缓存 \(WQFilesPathText.size(item.cacheBytes)) · 临时文件 \(WQFilesPathText.size(item.tempBytes))")
                            .font(.system(size: 12))
                            .foregroundStyle(WQPalette.secondary)
                            .lineLimit(1)
                        Text(item.containerPath + "/Library/Caches")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(WQPalette.tertiary)
                            .truncationMode(.middle)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    VStack(alignment: .trailing, spacing: 5) {
                        Text(WQFilesPathText.size(item.totalBytes))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(WQPalette.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WQPalette.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(cleaning)

            Button {
                askClean([item])
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WQPalette.danger)
                    .frame(width: 36, height: 36)
                    .background(WQPalette.placeholder, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(cleaning)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(WQPalette.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: Color.black.opacity(0.035), radius: 10, x: 0, y: 3)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("清理前会核对容器身份", systemImage: "checkmark.shield")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
            Text("上面「工具缓存」按功能列出本工具产生的文件（音频转换输出、语音解码 WAV），可单独清理；下面是其他 App 的缓存与临时文件。只清空内容、保留目录本身，符号链接不跟随。App 卸载重装后对应记录会自动跳过。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 2)
    }

    // MARK: - 操作

    private func open(_ item: WQFilesCacheItem) {
        Task.detached(priority: .userInitiated) {
            let ok = SandboxAccessService.grant(item.containerPath)
            await MainActor.run {
                if ok {
                    browsing = item
                } else {
                    errorText = SandboxAccessService.lastError() ?? "无法打开这个缓存目录"
                }
            }
        }
    }

    private func askClean(_ list: [WQFilesCacheItem]) {
        guard !list.isEmpty else { return }
        pending = list
        confirmClean = true
    }

    private func scan(force: Bool = false) async {
        scanning = true
        scanned = true
        resultText = nil
        toolCaches = ToolCacheRegistry.items
        scanFound = 0
        scanDone = 0
        scanTotal = 0
        items = []

        // 分两步，避免和共享检查的进度回调串台：
        // 1) 先拿完整 App 列表（命中进程内缓存时直接返回，不发回调）；
        // 2) 再有界并发 grant + 统计缓存，进度由本页自己的回调驱动。
        // 之前串行逐个 scanOne，515 个容器每次都 grant + 两次递归遍历，
        // 进度会长时间卡在几十；改成 4 路并发并给目录遍历加预算后明显加快。
        struct ScanResult {
            var items: [WQFilesCacheItem]
            var total: Int
            var error: String?
        }

        let result = await Task.detached(priority: .userInitiated) { () -> ScanResult in
            let apps = SandboxAccessService.scanInstalledApps(refresh: force)
            guard !apps.isEmpty else {
                let reason = SandboxAccessService.lastError()
                    ?? SandboxAccessService.unavailableReason()
                    ?? "没有找到可访问的 App 容器。请到「设置 → 沙盒容器」检查访问状态后重试。"
                return ScanResult(items: [], total: 0, error: reason)
            }

            let total = apps.count
            let listLock = NSLock()
            var snapshot: [WQFilesCacheItem] = []

            WQFilesCacheService.scanAll(apps,
                onItem: { item in
                    listLock.lock()
                    snapshot.append(item)
                    let current = snapshot.sorted { $0.totalBytes > $1.totalBytes }
                    listLock.unlock()
                    Task { @MainActor in items = current }
                },
                onProgress: { done, all in
                    Task { @MainActor in
                        scanDone = done
                        scanTotal = all
                        scanFound = all
                    }
                })

            listLock.lock()
            let final = snapshot.sorted { $0.totalBytes > $1.totalBytes }
            listLock.unlock()
            return ScanResult(items: final, total: total, error: nil)
        }.value

        if let error = result.error { errorText = error }
        items = result.items
        scanDone = result.total
        scanTotal = result.total
        scanFound = result.total
        scanning = false
    }

    private func clean() {
        let targets = pending
        guard !targets.isEmpty else { return }
        pending = []
        cleaning = true

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                WQFilesCacheService.clean(targets)
            }.value

            var text = "已释放 \(WQFilesPathText.size(result.freed))"
            if !result.failures.isEmpty {
                text += "；\(result.failures.count) 项失败"
            }
            if let firstFailure = result.failures.first, result.freed == 0 {
                errorText = firstFailure
            }

            cleaning = false
            await scan(force: true)
            resultText = text
        }
    }
}
