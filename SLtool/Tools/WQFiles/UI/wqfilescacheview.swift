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
    @State private var scanFraction: Double = 0
    @State private var scanFound = 0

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
        .background(SLTheme.background)
        .navigationTitle("缓存清理")
        .navigationBarTitleDisplayMode(.large)
        .task {
            guard !scanned else { return }
            await scan()
        }
        .alert("清理缓存？", isPresented: $confirmClean) {
            Button("取消", role: .cancel) { pending = [] }
            Button("清理", role: .destructive) { clean() }
        } message: {
            Text("将清空 \(pending.count) 个 App 的 Library/Caches 与 tmp，约 \(WQFilesPathText.size(pendingBytes))。清理前建议先关闭对应 App。")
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
        VStack(alignment: .leading, spacing: 12) {
            Text("可释放空间")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            if scanning {
                Text("扫描中")
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                Text(scanFraction <= 0
                     ? "正在扫描容器…"
                     : "正在扫描 \(Int(scanFraction * 100))% · 已找到 \(scanFound) 个容器")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            } else {
                Text(WQFilesPathText.size(totalBytes))
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                Text("\(items.count) 个 App 有可清理的缓存")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                actionCapsule("重新扫描", icon: "arrow.clockwise",
                              color: SLTheme.accent,
                              background: SLTheme.accent.opacity(0.12)) {
                    Task { await scan(force: true) }
                }
                .disabled(scanning || cleaning)

                actionCapsule("全部清理", icon: "trash",
                              color: SLTheme.danger,
                              background: SLTheme.danger.opacity(0.10)) {
                    askClean(items)
                }
                .disabled(scanning || cleaning || items.isEmpty)
            }
            .padding(.top, 2)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func actionCapsule(_ title: String,
                               icon: String,
                               color: Color,
                               background: Color,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(color)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(background, in: Capsule())
        }
        .buttonStyle(.plain)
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
                Text("可清理应用 \(items.count)")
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
        HStack(spacing: 10) {
            Button {
                open(item)
            } label: {
                HStack(spacing: 12) {
                    WQFilesAppIcon(bundleID: item.bundleID, size: 44)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(WQFilesDisplayName.resolve(item.bundleID))
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("缓存 \(WQFilesPathText.size(item.cacheBytes)) · 临时文件 \(WQFilesPathText.size(item.tempBytes))")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(item.containerPath + "/Library/Caches")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .truncationMode(.middle)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    VStack(alignment: .trailing, spacing: 4) {
                        Text(WQFilesPathText.size(item.totalBytes))
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.quaternary)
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
                    .foregroundStyle(SLTheme.danger)
                    .frame(width: 34, height: 34)
                    .background(SLTheme.danger.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(cleaning)
        }
        .padding(12)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("清理前会核对容器身份", systemImage: "checkmark.shield")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
            Text("只清空缓存和临时文件，保留目录本身；符号链接不跟随。App 卸载重装后对应记录会自动跳过。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 2)
    }

    // MARK: - 操作

    private func open(_ item: WQFilesCacheItem) {
        Task.detached(priority: .userInitiated) {
            let ok = WQFilesSandboxService.grant(item.containerPath)
            await MainActor.run {
                if ok {
                    browsing = item
                } else {
                    errorText = WQFilesSandboxService.lastError() ?? "无法打开这个缓存目录"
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
        scanFraction = 0
        scanFound = 0
        items = []

        let list = await Task.detached(priority: .userInitiated) {
            let apps = WQFilesSandboxService.scanInstalledApps(refresh: force) { fraction, found in
                Task { @MainActor in
                    scanFraction = fraction
                    scanFound = max(scanFound, found)
                }
            }
            // 边统计边插入列表，扫描过程中就能看到已发现的 App。
            return WQFilesCacheService.scan(apps: apps, force: force) { item in
                Task { @MainActor in
                    if !items.contains(where: { $0.id == item.id }) {
                        items.append(item)
                    }
                }
            }
        }.value

        items = list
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
