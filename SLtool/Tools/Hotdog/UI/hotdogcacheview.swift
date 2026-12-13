import SwiftUI
import UIKit

/// 缓存清理页：扫描每个 App 的 `Library/Caches` 与 `tmp`。
/// 点按行进入该 App 的缓存目录；右侧垃圾桶单独清理这个 App。
struct HotdogCacheView: View {
    @State private var items: [HotdogCacheItem] = []
    @State private var scanning = true
    @State private var cleaning = false
    @State private var cleaningCount = 0
    /// 正在清理的单个 App（nil = 全部清理或未清理）；用于在对应按钮上显示 loading。
    @State private var cleaningID: String?
    @State private var scanned = false
    @State private var pending: [HotdogCacheItem] = []
    @State private var confirmClean = false
    @State private var browsing: HotdogCacheItem?
    @State private var resultText: String?
    @State private var errorText: String?
    @State private var scanFound = 0
    /// 正在统计缓存的 App 数 / 本轮扫描发现的 App 总数。
    @State private var scanDone = 0
    @State private var scanTotal = 0

    private var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.totalBytes }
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

                content
                footer
            }
            .padding(16)
        }
        .background(HDPalette.background)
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
            Text("将清空 \(pending.count) 个 App 的 Library/Caches 与 tmp，约 \(HotdogPathText.size(pendingBytes))。清理前建议先关闭对应 App。")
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
                .foregroundStyle(HDPalette.secondary)

            Text(scanning ? "扫描中" : HotdogPathText.size(totalBytes))
                .font(.system(size: 46, weight: .bold, design: .rounded))
                .foregroundStyle(HDPalette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            Text(cleaning
                 ? "正在清理 \(cleaningCount) 个应用…"
                 : scanning
                 ? "正在扫描 \(scanDone)/\(max(scanTotal, 1))"
                 : "\(items.count) 个应用 · 缓存 / 临时文件 / 日志")
                .font(.system(size: 14))
                .foregroundStyle(HDPalette.secondary)
                .lineLimit(1)

            HStack(spacing: 10) {
                SmallAction(system: "arrow.clockwise", title: "重新扫描") {
                    Task { await scan(force: true) }
                }
                .disabled(scanning || cleaning)

                SmallAction(system: "trash", title: "全部清理", tint: HDPalette.danger,
                            loading: cleaning && cleaningID == nil) {
                    askClean(items)
                }
                .disabled(scanning || cleaning || items.isEmpty)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HDPalette.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: Color.black.opacity(0.035), radius: 14, x: 0, y: 5)
    }

    private struct SmallAction: View {
        let system: String
        let title: String
        let tint: Color
        var loading: Bool = false
        let action: () -> Void

        init(system: String, title: String, tint: Color = HDPalette.ink,
             loading: Bool = false, action: @escaping () -> Void) {
            self.system = system
            self.title = title
            self.tint = tint
            self.loading = loading
            self.action = action
        }

        var body: some View {
            Button(action: action) {
                HStack(spacing: 5) {
                    if loading {
                        ProgressView().controlSize(.mini).tint(tint)
                    } else {
                        Image(systemName: system).font(.system(size: 12, weight: .semibold))
                    }
                    Text(loading ? "清理中…" : title).font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(tint.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(loading)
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

    private func row(_ item: HotdogCacheItem) -> some View {
        HStack(spacing: 12) {
            Button {
                open(item)
            } label: {
                HStack(spacing: 14) {
                    HotdogAppIcon(bundleID: item.bundleID, size: 50)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(SandboxDisplayName.resolve(item.bundleID))
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(HDPalette.ink)
                            .lineLimit(1)
                        Text("缓存 \(HotdogPathText.size(item.cacheBytes)) · 临时文件 \(HotdogPathText.size(item.tempBytes))")
                            .font(.system(size: 12))
                            .foregroundStyle(HDPalette.secondary)
                            .lineLimit(1)
                        Text(item.containerPath + "/Library/Caches")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(HDPalette.tertiary)
                            .truncationMode(.middle)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    VStack(alignment: .trailing, spacing: 5) {
                        Text(HotdogPathText.size(item.totalBytes))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(HDPalette.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(HDPalette.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(cleaning)

            Button {
                askClean([item])
            } label: {
                Group {
                    if cleaningID == item.id {
                        ProgressView().controlSize(.small).tint(HDPalette.danger)
                    } else {
                        Image(systemName: "trash")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(HDPalette.danger)
                    }
                }
                .frame(width: 36, height: 36)
                .background(HDPalette.placeholder, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(cleaning)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(HDPalette.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: Color.black.opacity(0.035), radius: 10, x: 0, y: 3)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("清理前会核对容器身份", systemImage: "checkmark.shield")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
            Text("这里只清理其他 App 的缓存与临时文件，保留目录本身，符号链接不跟随。App 卸载重装后对应记录会自动跳过。本工具自身产生的缓存（音频转换输出、语音解码 WAV）请到「设置 → 维护 → 缓存管理」清理。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 2)
    }

    // MARK: - 操作

    private func open(_ item: HotdogCacheItem) {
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

    private func askClean(_ list: [HotdogCacheItem]) {
        guard !list.isEmpty else { return }
        pending = list
        confirmClean = true
    }

    private func scan(force: Bool = false) async {
        scanning = true
        scanned = true
        resultText = nil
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
            var items: [HotdogCacheItem]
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
            var snapshot: [HotdogCacheItem] = []

            HotdogCacheService.scanAll(apps,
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
        // 单条清理时记住 id，只在这一个按钮上转圈；全部清理时 cleaningID=nil，汇总按钮转圈。
        let singleID = targets.count == 1 ? targets[0].id : nil
        cleaningCount = targets.count
        cleaningID = singleID
        cleaning = true

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                HotdogCacheService.clean(targets)
            }.value

            var text = "已释放 \(HotdogPathText.size(result.freed))"
            if !result.failures.isEmpty {
                text += "；\(result.failures.count) 项失败"
            }
            if let firstFailure = result.failures.first, result.freed == 0 {
                errorText = firstFailure
            }

            if let singleID {
                // 单条清理：只重新统计这一个容器，不整页重扫 500 多个 App。
                let refreshed = await Task.detached(priority: .userInitiated) {
                    HotdogCacheService.remeasure(targets[0])
                }.value
                if let refreshed {
                    if let idx = items.firstIndex(where: { $0.id == refreshed.id }) {
                        items[idx] = refreshed
                    }
                } else {
                    // 缓存已掉到 64KB 以下或容器失效：移除这一行。
                    items.removeAll { $0.id == singleID }
                }
            } else {
                // 全部清理：条目都变了，仍需整页重扫。
                await scan(force: true)
            }

            cleaning = false
            cleaningCount = 0
            cleaningID = nil
            resultText = text
        }
    }
}
