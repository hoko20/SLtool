import SwiftUI

/// 商店页：应用获取链的入口。搜索/榜单/详情走公开接口，未登录即可浏览；
/// 下载 IPA 才需要商店账号（与签名账号隔离，见 StoreAccountStore）。
struct StoreHomeView: View {
    @EnvironmentObject private var model: AppModel
    /// 订阅主题以驱动重绘（static SLTheme 不构成 SwiftUI 依赖）。
    @EnvironmentObject private var theme: AppTheme
    @StateObject private var accountStore = StoreAccountStore.shared
    @StateObject private var settingsStore = StoreSettingsStore.shared
    @StateObject private var downloads = StoreDownloadCenter.shared
    /// Wi-Fi 传输按钮按服务状态着色：未开启时淡一点，运行中满主题色。
    @ObservedObject private var wifiServer = SLWiFiServer.shared

    @State private var searchText = ""
    @State private var country = StoreSettingsStore.shared.settings.country
    @State private var platform: SLStorePlatform = StoreSettingsStore.shared.settings.platform
    @State private var chart: SLStoreChart = .free
    @State private var showAccountSheet = false
    @State private var showAccountImport = false
    @State private var showLogin = false
    @State private var showSettings = false
    @State private var showCache = false
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    accountCard
                    quickActions
                    searchBar
                    contextPicker
                    chartSection
                }
                .padding(18)
            }
            .slPageBackground()
            .tint(theme.accent)
            .navigationTitle("商店")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showCache = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("缓存清理")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        NavigationLink {
                            SLWiFiShareView(root: AppPaths.storeIPAs,
                                            title: "Wi-Fi 传安装包",
                                            intro: "同一 Wi-Fi 下用电脑浏览器下载已下载的 IPA")
                        } label: {
                            Image(systemName: "wifi")
                                // 未开启时主题色减淡，运行中满色——无需额外 tint，
                                // 显式 foregroundStyle 优先于 NavigationStack 的全局 tint。
                                .foregroundStyle(wifiServer.running ? theme.accent : theme.accent.opacity(0.45))
                        }
                        .accessibilityLabel("Wi-Fi 局域网传输")

                        Button {
                            showSettings = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("商店设置")
                    }
                }
            }
            .navigationDestination(for: StoreRoute.self) { route in
                destination(for: route)
            }
            .sheet(isPresented: $showAccountSheet) {
                StoreAccountView().environmentObject(model)
            }
            .sheet(isPresented: $showAccountImport) {
                StoreAccountView(autoOpenImporter: true).environmentObject(model)
            }
            .sheet(isPresented: $showLogin) {
                StoreSignInView().environmentObject(model)
            }
            .sheet(isPresented: $showSettings) {
                StoreSettingsView().environmentObject(model)
            }
            .sheet(isPresented: $showCache) {
                NavigationStack {
                    StoreCacheView().environmentObject(model).slSheetChrome()
                }
            }
            .onAppear {
                consumePendingDownloadsRequest()
            }
            .onChange(of: model.pendingStoreDownloads) { _, newValue in
                if newValue { consumePendingDownloadsRequest() }
            }
        }
    }

    private func consumePendingDownloadsRequest() {
        guard model.pendingStoreDownloads else { return }
        model.pendingStoreDownloads = false
        path.append(StoreRoute.downloads)
    }

    @ViewBuilder
    private func destination(for route: StoreRoute) -> some View {
        switch route {
        case .downloads:
            StoreDownloadsView().environmentObject(model)
        case .search(let query):
            SearchView(initialQuery: query, country: country, platform: platform).environmentObject(model)
        case .delisted:
            DelistedView(country: country).environmentObject(model)
        case .decrypt:
            SLDecryptView().environmentObject(model)
        case .installedApps:
            InstalledAppsView().environmentObject(model)
        case .purchased:
            PurchasedView().environmentObject(model)
        case .drama:
            SLDramaListView().environmentObject(model)
        case .chart(let c, let cty, let p):
            ChartListView(chart: c, country: cty, platform: p).environmentObject(model)
        case .detail(let app):
            StoreAppDetailView(app: app).environmentObject(model)
        }
    }

    // MARK: - 下载账号卡片

    private var accountCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(accountStore.isSignedIn ? SLTheme.success : SLTheme.tertiary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(accountStore.isSignedIn
                             ? (accountStore.active?.displayName ?? "已登录")
                             : "下载账号未登录")
                            .font(.system(size: 14, weight: .semibold))
                        Text(accountStore.isSignedIn
                             ? "\(accountStore.active?.regionLabel ?? "地区未知") · 与续签账号互不干扰"
                             : "浏览无需登录；下载 IPA 前需登录商店账号")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    SLBadge(text: accountStore.isSignedIn ? "已登录" : "未登录",
                            color: accountStore.isSignedIn ? SLTheme.success : SLTheme.tertiary)
                }

                HStack(spacing: 10) {
                    Button {
                        if accountStore.isSignedIn { showAccountSheet = true }
                        else { showLogin = true }
                    } label: {
                        Label(accountStore.isSignedIn ? "管理账号" : "登录下载账号",
                              systemImage: accountStore.isSignedIn ? "person.2" : "person.crop.circle.badge.plus")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(SLTheme.accent)

                    // 未登录时直接给出导入凭证入口：上次备份的登录态恢复就靠它，
                    // 不必先进登录再绕到账号管理页找导入。
                    Button { showAccountImport = true } label: {
                        Label("导入凭证", systemImage: "square.and.arrow.down")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(SLTheme.accent)

                    if accountStore.isSignedIn {
                        Button { path.append(StoreRoute.purchased) } label: {
                            Label("已购项目", systemImage: "bag")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - 功能入口

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "功能")
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                Button { path.append(StoreRoute.downloads) } label: {
                    actionTile(icon: "arrow.down.circle.fill",
                               title: "下载任务",
                               detail: downloads.runningCount > 0 ? "\(downloads.runningCount) 个任务下载中" : "进度 / 已下载 IPA",
                               tint: SLTheme.accent,
                               badge: downloads.runningCount > 0 ? "\(downloads.runningCount)" : nil)
                }
                Button { path.append(StoreRoute.search("")) } label: {
                    actionTile(icon: "magnifyingglass", title: "搜索应用", detail: "名称 / App ID / 链接", tint: SLTheme.accent)
                }
                Button { path.append(StoreRoute.drama) } label: {
                    actionTile(icon: "film", title: "追剧 APP", detail: "资源站 · 可自定义接口", tint: SLTheme.accentDeep)
                }
                Button { path.append(StoreRoute.decrypt) } label: {
                    actionTile(icon: "key.fill", title: "砸壳解密", detail: "导入 IPA / 产物复用", tint: SLTheme.accentDeep)
                }
                Button { path.append(StoreRoute.delisted) } label: {
                    actionTile(icon: "app.dashed", title: "已下架应用", detail: "App ID 找回", tint: SLTheme.accentDeep)
                }
                Button { path.append(StoreRoute.installedApps) } label: {
                    actionTile(icon: "iphone.and.arrow.forward", title: "已装应用", detail: "检查商店更新", tint: theme.accentDeep)
                }
                Button { path.append(StoreRoute.purchased) } label: {
                    actionTile(icon: "bag.fill", title: "已购项目", detail: "含已下架 App", tint: SLTheme.accent)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func actionTile(icon: String, title: String, detail: String, tint: Color, badge: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if let badge {
                        Text(badge)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(SLTheme.danger, in: Capsule())
                            .offset(x: 5, y: -5)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 搜索框

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索应用名称 / App ID / 链接", text: $searchText)
                .font(.system(size: 13))
                .submitLabel(.search)
                .onSubmit(performSearch)
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func performSearch() {
        let text = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        path.append(StoreRoute.search(text))
    }

    // MARK: - 地区/平台

    private var contextPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Picker("地区", selection: $country) {
                    ForEach(SLStoreService.countries, id: \.code) { item in
                        Text(item.name).tag(item.code)
                    }
                }
                .pickerStyle(.menu)

                Picker("平台", selection: $platform) {
                    ForEach(SLStorePlatform.allCases) { p in
                        Text(p.title).tag(p)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
    }

    // MARK: - 榜单预览

    private var chartSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SLSectionTitle(text: "榜单")
                Spacer()
                Picker("榜单", selection: $chart) {
                    ForEach(SLStoreChart.allCases) { c in Text(c.title).tag(c) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            Button { path.append(StoreRoute.chart(chart, country, platform)) } label: {
                HStack {
                    Text("查看完整榜单").font(.system(size: 13, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }
                .padding(14)
                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}
