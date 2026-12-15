import SwiftUI

/// 开屏广告缓存锁死页：扫描 App 广告素材目录，清空 + 只读锁死防重建。
/// 遵循主题色规范：功能图标跟随 theme.accent，语义色（成功/警告）保留。
struct SLAdCacheBlockerView: View {
    @EnvironmentObject private var theme: AppTheme

    @State private var entries: [SLAdCacheService.AppEntry] = []
    @State private var scanning = false
    @State private var scanned = false
    @State private var scanDone = 0
    @State private var scanTotal = 0
    @State private var busy = false
    @State private var expanded: Set<String> = []
    @State private var resultText: String?
    @State private var resultIsError = false
    /// 规则管理页（自定义监控路径 / 白名单）
    @State private var showRules = false

    private var totalBytes: Int64 {
        entries.reduce(0) { sum, e in
            sum + e.targets.reduce(0) { $0 + $1.bytes }
        }
    }

    private var targetCount: Int {
        entries.reduce(0) { $0 + $1.targets.count }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                summaryCard

                if let resultText {
                    Label(resultText, systemImage: resultIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(resultIsError ? SLTheme.warning : SLTheme.success)
                        .fixedSize(horizontal: false, vertical: true)
                }

                content
                boundaryNote
            }
            .padding(16)
        }
        .slPageBackground()
        .tint(theme.accent)
        .navigationTitle("开屏广告缓存锁死")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await scan(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(theme.accent)
                }
                .disabled(scanning || busy)
            }
        }
        .task {
            guard !scanned else { return }
            await scan(force: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: SandboxAccessService.didResetNotification)) { _ in
            Task { await scan(force: true) }
        }
        // 规则页增删改后发通知：自定义路径/白名单变更立即重扫生效
        .onReceive(NotificationCenter.default.publisher(for: .adCacheRulesDidChange)) { _ in
            Task { await scan(force: true) }
        }
        .sheet(isPresented: $showRules) {
            SLAdCacheRulesView().environmentObject(theme)
        }
    }

    // MARK: - 顶部汇总

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "hand.raised.app.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("广告素材缓存").font(.system(size: 13, weight: .medium))
                    Text(scanning ? "扫描中… \(scanDone)/\(scanTotal)" : "\(targetCount) 处目标 · \(SLAdCacheService.formatBytes(totalBytes))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                // 自定义监控路径 / 白名单入口
                Button { showRules = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                        Text("规则")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(theme.accent.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                if scanning {
                    ProgressView().scaleEffect(0.8)
                }
            }

            Text("清空广告素材目录并写入只读占位符，阻止广告 SDK 重新落盘。仅处理真实存在的广告缓存，不触碰聊天记录与用户数据。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !entries.isEmpty && !scanning {
                HStack(spacing: 10) {
                    Button {
                        applyAll(.lock)
                    } label: {
                        Label("全部清空并锁死", systemImage: "lock.shield.fill")
                            .font(.system(size: 12, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(theme.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
            }
        }
        .padding(14)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 列表

    @ViewBuilder
    private var content: some View {
        if scanning {
            HStack(spacing: 8) {
                ProgressView()
                Text("正在扫描已安装应用…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 30)
        } else if entries.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 34))
                    .foregroundStyle(theme.accent.opacity(0.5))
                Text("未发现已知广告缓存").font(.system(size: 14, weight: .medium))
                Text("已按 SDK 目录名深度扫描用户 App 的缓存目录，未发现广告素材。系统 App 与无容器访问权限的 App 会跳过——正常只列出真正存在广告缓存的第三方 App，并非设备上的全部应用。若装有国内主流 App 却为空，请确认沙盒访问已授权。")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 34)
        } else {
            LazyVStack(spacing: 10) {
                ForEach(entries) { entry in appCard(entry) }
            }
        }
    }

    private func appCard(_ entry: SLAdCacheService.AppEntry) -> some View {
        let isExpanded = expanded.contains(entry.bundleID)
        let appBytes = entry.targets.reduce(0) { $0 + $1.bytes }
        let lockedCount = entry.targets.filter { $0.lockState == 1 }.count
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if isExpanded { expanded.remove(entry.bundleID) }
                    else { expanded.insert(entry.bundleID) }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "app.badge.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
                        Text("\(entry.targets.count) 处 · \(SLAdCacheService.formatBytes(appBytes))\(lockedCount > 0 ? " · 已锁 \(lockedCount)" : "")")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider().background(theme.hairline)
                ForEach(entry.targets) { target in targetRow(target) }
                HStack(spacing: 8) {
                    smallButton("清空并锁死", icon: "lock.fill") {
                        applyTargets(entry.targets, action: .lock)
                    }
                    smallButton("仅清空", icon: "trash") {
                        applyTargets(entry.targets, action: .clean)
                    }
                    smallButton("解锁", icon: "lock.open") {
                        applyTargets(entry.targets, action: .unlock)
                    }
                }
            }
        }
        .padding(13)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contextMenu {
            Button {
                var items = SLAdWatchRules.shared.whitelist
                guard !items.contains(where: { $0.id == entry.bundleID }) else { return }
                items.append(SLAdWatchRules.WhitelistEntry(raw: entry.bundleID, note: entry.name))
                SLAdWatchRules.shared.whitelist = items
            } label: {
                Label("加白名单：跳过整个 \(entry.name)", systemImage: "app.badge")
            }
        }
    }

    private func targetRow(_ t: SLAdCacheService.Target) -> some View {
        HStack(spacing: 8) {
            Image(systemName: t.isDirectory ? "folder.fill" : "doc.fill")
                .font(.system(size: 13))
                .foregroundStyle(theme.accent.opacity(0.8))
            VStack(alignment: .leading, spacing: 1) {
                Text(t.label).font(.system(size: 11.5)).foregroundStyle(.primary)
                Text(t.relPath).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
            if t.lockState == 1 {
                Text("已锁").font(.system(size: 10, weight: .medium)).foregroundStyle(SLTheme.success)
            } else {
                Text(SLAdCacheService.formatBytes(t.bytes))
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            Button {
                var items = SLAdWatchRules.shared.whitelist
                let raw = t.bundleID + "|" + t.relPath
                guard !items.contains(where: { $0.id == raw }) else { return }
                items.append(SLAdWatchRules.WhitelistEntry(raw: raw, note: t.label))
                SLAdWatchRules.shared.whitelist = items
            } label: {
                Label("加白名单：不再扫描此路径", systemImage: "hand.raised")
            }
            Button {
                var items = SLAdWatchRules.shared.whitelist
                guard !items.contains(where: { $0.id == t.bundleID }) else { return }
                items.append(SLAdWatchRules.WhitelistEntry(raw: t.bundleID, note: t.appName))
                SLAdWatchRules.shared.whitelist = items
            } label: {
                Label("加白名单：跳过整个 \(t.appName)", systemImage: "app.badge")
            }
        }
    }

    private func smallButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10))
                Text(title).font(.system(size: 10.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .foregroundStyle(theme.accent)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    // MARK: - 边界说明

    private var boundaryNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("生效边界", systemImage: "info.circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.accent)
            Text("扫描覆盖用户安装的第三方 App（系统 App 一律跳过）：先按已知 App 专属路径匹配，再对 Documents / Caches / Application Support / tmp 递归浅扫，按 90+ 主流广告 SDK 目录名识别，只列出真正存在广告素材的 App。本功能只清空并锁死本地广告缓存，应用自身的联网广告请求依然存在。依赖 hotd0g 沙盒授权，若系统拒绝 chmod，物料会清空但无法锁死，界面会如实提示。解锁或卸载重装 App 可恢复。点汇总卡的「规则」可添加自定义监控路径（覆盖非主流 SDK）与白名单（按 App 或路径排除误伤），改动后自动重扫；长按 App 卡片或目标行也能快速加白。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(theme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 操作

    private enum Action { case lock, clean, unlock }

    private func applyAll(_ action: Action) {
        applyTargets(entries.flatMap { $0.targets }, action: action)
    }

    private func applyTargets(_ targets: [SLAdCacheService.Target], action: Action) {
        guard !targets.isEmpty else { return }
        busy = true
        resultText = nil
        let ids = Set(targets.map { $0.id })
        Task.detached(priority: .userInitiated) {
            let result: SLAdCacheService.ActionResult
            switch action {
            case .lock: result = SLAdCacheService.lock(targets)
            case .clean: result = SLAdCacheService.clean(targets)
            case .unlock: result = SLAdCacheService.unlock(targets)
            }
            let failed = result.failed
            let summary = "\(action == .unlock ? "解锁" : action == .clean ? "清空" : "清空并锁死")完成：成功 \(result.succeeded) 处" + (failed > 0 ? "，失败 \(failed) 处" : "")
            await MainActor.run {
                self.busy = false
                self.resultText = summary
                self.resultIsError = failed > 0
                // 刷新受影响目标的状态与体积
                self.entries = self.entries.map { entry in
                    var e = entry
                    e.targets = e.targets.map { t in
                        guard ids.contains(t.id) else { return t }
                        var updated = t
                        if action == .lock || action == .unlock {
                            updated.lockState = SLAdCacheService.refreshLockState(t)
                        }
                        if action == .lock || action == .clean {
                            // 物料已清空，体积归零（目录本身保留）
                            updated.bytes = 0
                        }
                        return updated
                    }
                    return e
                }
            }
        }
    }

    private func scan(force: Bool) async {
        scanning = true
        resultText = nil
        let apps = await Task.detached(priority: .userInitiated) {
            SandboxAccessService.scanInstalledApps(refresh: force)
        }.value
        let found = await Task.detached(priority: .userInitiated) {
            SLAdCacheService.scanAll(apps: apps) { done, total in
                DispatchQueue.main.async {
                    self.scanDone = done
                    self.scanTotal = total
                }
            }
        }.value
        await MainActor.run {
            self.entries = found
            self.scanning = false
            self.scanned = true
            self.resultText = "扫描完成：\(found.count) 个 App 存在广告缓存"
            self.resultIsError = false
        }
    }
}
