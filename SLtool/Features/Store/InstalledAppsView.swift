import SwiftUI

/// 本机已装应用：读取系统安装列表，对照商店版本，标出可更新项与不被 App Store 识别的副本。
/// 依赖原生安装组件 + RPPairing（iOS 17.4+）；不可用时给出明确说明而非空白页。
struct InstalledAppsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var apps: [SLNativeInstaller.InstalledApp] = []
    @State private var listings: [String: SLStoreApp] = [:]
    @State private var loading = false
    @State private var loaded = false
    @State private var issue: String?
    @State private var catalogIssue: String?
    @State private var term = ""

    private enum Group: String, CaseIterable {
        case update = "有更新", unrecognised = "App Store 未识别", blocked = "已阻止更新", normal = "其他"

        var symbol: String {
            switch self {
            case .update: return "arrow.up.circle"
            case .unrecognised: return "icloud"
            case .blocked: return "hand.raised"
            case .normal: return "app.fill"
            }
        }
    }

    private var country: String { StoreSettingsStore.shared.settings.country }

    private func listing(for app: SLNativeInstaller.InstalledApp) -> SLStoreApp? {
        guard let id = app.storeItemID, UInt64(id).map({ $0 > 0 }) == true else { return nil }
        return listings[id]
    }

    private func group(of app: SLNativeInstaller.InstalledApp) -> Group {
        let latest = listing(for: app)
        let installed = app.version ?? ""
        if !app.recognisedByAppStore { return .unrecognised }
        if let versionID = app.storeVersionID, let current = latest?.externalVersionID, versionID == current {
            return .blocked
        }
        if let latest, !installed.isEmpty, isUpdate(latest, installed: installed, versionID: app.storeVersionID) {
            return .update
        }
        return .normal
    }

    /// 商店版本更新判断：同 versionID 或仅在已装版本后追加 build 号（10.0.10 vs 10.0.10.105）视为同一版本。
    nonisolated private func isUpdate(_ latest: SLStoreApp, installed: String, versionID: String?) -> Bool {
        if let versionID, let current = latest.externalVersionID, versionID == current { return false }
        if latest.version.hasPrefix(installed + ".") { return false }
        return SLVersionOrder.isNewer(latest.version, than: installed)
    }

    private var filtered: [SLNativeInstaller.InstalledApp] {
        let q = term.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return apps }
        return apps.filter { app in
            (app.name ?? "").lowercased().contains(q) || (app.bundleID ?? "").lowercased().contains(q)
        }
    }

    var body: some View {
        List {
            if let issue {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(issue).font(.system(size: 12)).foregroundStyle(.secondary)
                        Text("此功能需要：iOS 17.4+、已导入 RPPairing 远程配对文件、LocalDevVPN 保持连接。原生安装组件不可用时，仍可用「我的应用」查看侧载应用。")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                        Button("重试") { Task { await load(force: true) } }.font(.system(size: 12))
                    }
                }
            } else if loading {
                Section {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.8)
                        Text("正在读取本机应用…").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
            } else if loaded && apps.isEmpty {
                Section { Text("没有读取到已安装应用。").font(.system(size: 12)).foregroundStyle(.secondary) }
            } else {
                if let catalogIssue {
                    Section {
                        Text("商店资料查询失败：\(catalogIssue)").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                ForEach(Group.allCases, id: \.self) { g in
                    let rows = filtered.filter { group(of: $0) == g }
                    if !rows.isEmpty { section(g, rows) }
                }
            }
        }
        .background(SLTheme.background)
        .navigationTitle("已装应用")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $term, prompt: "搜索名称或 Bundle ID")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await load(force: true) } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(loading)
            }
        }
        .task { await load() }
    }

    @ViewBuilder
    private func section(_ g: Group, _ rows: [SLNativeInstaller.InstalledApp]) -> some View {
        Section {
            ForEach(rows, id: \.identity) { row($0, group: g) }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: g.symbol).font(.system(size: 12))
                Text(g.rawValue)
                Text("\(rows.count)").foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private func row(_ app: SLNativeInstaller.InstalledApp, group g: Group) -> some View {
        let latest = listing(for: app)
        let installed = app.version ?? ""
        NavigationLink {
            InstalledAppInfoView(app: app, listing: latest)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: g.symbol)
                    .font(.system(size: 18))
                    .foregroundStyle(g == .update ? SLTheme.accent : .secondary)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.name ?? app.bundleID ?? "未知应用").font(.system(size: 13, weight: .medium))
                    Text(subtitle(app, latest: latest, group: g, installed: installed))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 4)
                // 不手动加 chevron：NavigationLink 在 List 中已自带 disclosure 箭头，
                // 再画一个会出现两个 ">"。有更新用图标颜色 + 副标题版本号区分即可。
            }
            .padding(.vertical, 2)
        }
    }

    private func subtitle(_ app: SLNativeInstaller.InstalledApp,
                          latest: SLStoreApp?,
                          group g: Group,
                          installed: String) -> String {
        switch g {
        case .update:
            return "已装 \(installed) · 商店 \(latest?.version ?? "")"
        case .unrecognised:
            return "已装 \(installed) · 网页安装或异签，App Store 无法更新"
        case .blocked:
            return "已装 \(installed) · 已阻止 App Store 更新"
        case .normal:
            return installed.isEmpty ? (app.bundleID ?? "") : "已装 \(installed)"
        }
    }

    /// - parameter force: 手动刷新时传 true。自动进入（含从详情返回触发的 .task）在
    ///   已有结果时直接跳过，避免每次返回都闪一下「正在读取本机应用」。
    private func load(force: Bool = false) async {
        guard !loading else { return }
        if loaded && !force { return }
        loading = true
        defer { loading = false }
        issue = nil
        catalogIssue = nil

        guard SLNativeInstaller.isAvailable else {
            issue = "当前构建不包含原生安装组件，无法读取系统安装列表。"
            loaded = true
            return
        }
        guard let pairing = model.pairing else {
            issue = "请先导入 RPPairing 配对文件（设置 → 配对文件）。"
            loaded = true
            return
        }
        // 先探测本机回环隧道，没开就直接说明，避免读列表时长时间卡在「正在读取」。
        guard await SLNativeInstaller.probeTunnel() else {
            issue = SLNativeInstaller.tunnelHint
            loaded = true
            return
        }
        do {
            let file = try SLNativeInstaller.preparePairingFile(pairing.content)
            let found = try await SLNativeInstaller.installedApps(pairingFile: file)
                .filter { $0.placeholder != true }
            try Task.checkCancellation()
            apps = found
            loaded = true
            await loadListings(ids: found.compactMap { $0.storeItemID })
        } catch is CancellationError {
            // 页面退出，保留已有数据即可。
        } catch {
            issue = error.localizedDescription
            loaded = true
        }
    }

    private func loadListings(ids: [String]) async {
        let valid = Array(Set(ids.compactMap { UInt64($0).map(String.init) }))
        guard !valid.isEmpty else { return }
        do {
            let result = try await SLStoreService.shared.lookup(ids: valid, country: country)
            try Task.checkCancellation()
            listings = result
        } catch is CancellationError {
            // 忽略。
        } catch {
            catalogIssue = error.localizedDescription
        }
    }
}

private extension SLNativeInstaller.InstalledApp {
    /// 稳定标识：优先 bundle ID，其次商店 ID / 名称，全空时用版本号占位（避免 UUID 每次变化导致列表抖动）。
    var identity: String { bundleID ?? storeItemID ?? name ?? version ?? build ?? "(unknown)" }
}

/// 单个已装应用的只读信息，以及查不到商店资料时的说明。
private struct InstalledAppInfoView: View {
    let app: SLNativeInstaller.InstalledApp
    let listing: SLStoreApp?

    var body: some View {
        List {
            Section("本机信息") {
                field("名称", app.name)
                field("Bundle ID", app.bundleID)
                field("版本", app.version)
                field("Build", app.build)
                field("签名标识", app.signer)
                field("商店 App ID", app.storeItemID)
            }
            Section("商店资料") {
                if let listing {
                    NavigationLink {
                        StoreAppDetailView(app: listing)
                    } label: {
                        Text(listing.displayName).font(.system(size: 13))
                    }
                    field("商店版本", listing.version)
                } else {
                    Text("当前地区未查到商店资料。未查到不代表应用已下架，不影响本机信息。")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            if !app.recognisedByAppStore {
                Section {
                    Text("这个副本由网页安装链接或使用其他签名工具安装，App Store 显示为云朵、无法更新。用原生安装重新安装同一个应用即可恢复更新能力，数据会保留。")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(app.name ?? "应用信息")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func field(_ title: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack {
                Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Text(value).font(.system(size: 12)).textSelection(.enabled)
            }
        }
    }
}
