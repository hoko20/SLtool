import SwiftUI
import UniformTypeIdentifiers

struct MyAppsView: View {
    @EnvironmentObject private var model: AppModel
    /// 订阅主题：static SLTheme 本身不是 SwiftUI 依赖，读一次 theme.accent 建立刷新链，
    /// 否则改主题后本页 body 不重算，看起来「设置不生效」。
    @EnvironmentObject private var theme: AppTheme

    @State private var confirmDelete: InstalledApp?

    /// 同一个 view 上挂两个 .sheet 会互相顶掉，这里用单一入口
    /// 用一个常驻 sheet 内部切换内容：
    /// 之前用 item 切换会在选择器关闭动画还没结束时被系统忽略，表现就是"选完文件没反应"。
    enum SheetMode: Equatable {
        case none
        case picker
        case pairing
        case signIn
        case quota
        case cache
        case appInfo
    }

    @State private var sheet: SheetMode = .none
    @State private var infoApp: InstalledApp?
    @State private var shareURL: URL?
    @State private var pendingIPA: URL?
    @State private var pendingExtensionCount = 0
    @State private var pendingIsSelf = false
    @State private var showExtensionChoice = false
    @State private var showDeleteConfirm = false
    @State private var showConflictConfirm = false
    /// 正在「从 IPA 重装」的目标应用：选择器回来后用它覆盖安装
    @State private var replaceTarget: InstalledApp?
    /// 正在更换描述文件的目标应用
    @State private var profileTarget: InstalledApp?
    @State private var showProfilePicker = false
    /// 正在导出应用数据的目标（导出期间显示进度）
    @State private var exportingData: String?
    /// 点完「刷新安装」先本地亮起反馈，不等菜单退场 / 异步任务第一次发布状态。
    @State private var pendingRefresh = false

    /// .ipa 不是系统内建类型，动态生成的 UTType 会让文件变灰不可点；
    /// 这里用 Info.plist 声明的 UTI，并保留 public.data 兜底。
    private var ipaTypes: [UTType] {
        var types: [UTType] = []
        if let declared = UTType("com.apple.itunes.ipa") {
            types.append(declared)
        }
        types.append(.data)
        return types
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    hero
                    if !model.signedIn { signInPrompt }
                    if model.installed.isEmpty { emptyCard } else { appList }
                }
                .padding(.horizontal, 18)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .slPageBackground()
            .tint(theme.accent)
            .navigationTitle("应用")
            .task {
                if model.signedIn, model.appIDs.isEmpty {
                    await model.refreshQuota()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        guard model.signedIn else {
                            sheet = .signIn
                            return
                        }
                        sheet = .picker
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .tint(SLTheme.accent)
                }
            }
            .onChange(of: model.pendingImportURL) { _, url in
                guard let url else { return }
                model.pendingImportURL = nil
                Task { await prepareInstall(url) }
            }
            .onChange(of: model.bundleIDConflict?.id) { _, id in
                showConflictConfirm = id != nil
            }
            .onChange(of: infoApp?.id) { _, id in
                if id != nil { sheet = .appInfo }
            }
            .sheet(isPresented: Binding(get: { shareURL != nil },
                                        set: { if !$0 { shareURL = nil } })) {
                if let shareURL {
                    ShareLink(item: shareURL) {
                        Label("分享备份文件", systemImage: "square.and.arrow.up")
                    }
                    .presentationDetents([.medium])
                }
            }
            .sheet(isPresented: Binding(get: { sheet != .none },
                                       set: { if !$0 { sheet = .none; replaceTarget = nil } })) {
                sheetContent
            }
            .overlay {
                if showExtensionChoice {
                    // 三个等价选项：用纵向三按钮组件，文案完整可读；
                    // 之前是「两按钮确认框 + overlay 硬塞第三个」，第三个按钮压在卡片下方，
                    // 与圆角边框错位、层级也乱，视觉上就是布局不协调。
                    SLImportChoiceDialog(title: "这个 IPA 包含 \(pendingExtensionCount) 个应用扩展",
                                         message: pendingIsSelf
                                            ? "这是 SLtool 自身安装包。移除扩展会省 \(pendingExtensionCount) 个 App ID 名额，但移除后不能使用「在新窗口打开」多窗口功能；保留则功能完整。免费账号只有 10 个 App ID，每个扩展各占一个。"
                                            : "免费账号只有 10 个 App ID，每个扩展各占一个。移除后小组件、分享菜单这类功能会失效。",
                                         primaryTitle: "移除扩展安装（省 \(pendingExtensionCount) 个名额）",
                                         secondaryTitle: pendingIsSelf
                                            ? "保留扩展（可用多窗口，占更多名额）"
                                            : "保留扩展（功能完整，占用更多名额）",
                                         onPrimary: {
                        if let url = pendingIPA { startInstall(url, strip: true) }
                        showExtensionChoice = false
                    }, onSecondary: {
                        if let url = pendingIPA { startInstall(url, strip: false) }
                        showExtensionChoice = false
                    }, onCancel: {
                        pendingIPA = nil
                        showExtensionChoice = false
                    })
                } else if showDeleteConfirm, let app = confirmDelete {
                    SLConfirmDialog(title: "移除 \(app.name)？",
                                    message: "会从设备卸载该应用，并删除本地缓存的 IPA。应用数据不会被保留。",
                                    confirmTitle: "移除应用及记录",
                                    confirmRole: .destructive) {
                        dismissDelete(app)
                    } onCancel: {
                        cancelDelete()
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else if showConflictConfirm, let conflict = model.bundleIDConflict {
                    SLConfirmDialog(title: "标识已被其他账号占用",
                                    message: "原始标识 \(conflict.original) 已被占用，无法用当前标识安装。\n\n改用 \(conflict.suggested) 可避开冲突，应用数据不会与旧版共享。",
                                    confirmTitle: "改用团队 ID 标识重装",
                                    confirmRole: .primary) {
                        Task { await model.installWithTeamID() }
                        showConflictConfirm = false
                    } onCancel: {
                        model.bundleIDConflict = nil
                        showConflictConfirm = false
                    }
                }
            }
            .animation(.easeOut(duration: 0.2), value: showDeleteConfirm)
            .animation(.easeOut(duration: 0.2), value: showExtensionChoice)
            .animation(.easeOut(duration: 0.2), value: showConflictConfirm)
            .sheet(isPresented: $showProfilePicker) { profilePickerSheet }
        }
    }

    private var profiles: [(name: String, bundleID: String, expiry: Date, data: Data)] {
        model.availableProfiles()
    }

    /// 描述文件选择改成独立 sheet：原生 confirmationDialog 在 iOS 26 会锚到
    /// 屏幕/视图边缘，离触发按钮很远；描述文件可能有很多个，列表也更好滚动。
    private var profilePickerSheet: some View {
        NavigationStack {
            List {
                Section {
                    if profiles.isEmpty {
                        Text("本机还没有可用的描述文件。先给任意应用刷新一次，拿到 profile 后就能在这里选。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(profiles.enumerated()), id: \.offset) { _, item in
                            Button {
                                if let target = profileTarget {
                                    model.setManualProfile(item.data, for: target)
                                }
                                profileTarget = nil
                                showProfilePicker = false
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .font(.system(size: 14, weight: .medium))
                                    Text("\(item.bundleID) · \(Self.dayText(item.expiry))")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } footer: {
                    Text("选定后会用于该应用的下一次续签/重装，不再按包名向 Apple 申请新的。")
                }

                Section {
                    Button(role: .destructive) {
                        if let target = profileTarget {
                            model.setManualProfile(nil, for: target)
                        }
                        profileTarget = nil
                        showProfilePicker = false
                    } label: {
                        Label("恢复自动申请", systemImage: "arrow.counterclockwise")
                    }
                }
            }
            .navigationTitle("选择描述文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        profileTarget = nil
                        showProfilePicker = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private static func dayText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// 导出应用内部数据（Documents / Library）为 zip
    private func exportData(_ app: InstalledApp) async {
        exportingData = app.bundleIdentifier
        defer { exportingData = nil }
        do {
            let url = try await model.backupAppData(app)
            shareURL = url
            model.banner = "\(app.name) 的应用数据已导出，可保存到「文件」"
        } catch {
            model.banner = "导出应用数据失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 删除动效

    /// 先让确认卡片退场，再真正删数据。
    /// 两件事放在同一帧会同时触发「遮罩淡出 + 行移除」，SwiftUI 会保留一帧旧快照，
    /// 视觉上就是删除后的残影。
    private func dismissDelete(_ app: InstalledApp) {
        withAnimation(.easeOut(duration: 0.16)) {
            showDeleteConfirm = false
        }
        confirmDelete = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            Task { await model.delete(app: app) }
        }
    }

    private func cancelDelete() {
        withAnimation(.easeOut(duration: 0.16)) {
            showDeleteConfirm = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            confirmDelete = nil
        }
    }

    @ViewBuilder
    private var sheetContent: some View {
        switch sheet {
        case .none:
            EmptyView()
        case .picker:
            DocumentPicker(types: ipaTypes, asCopy: false) { url in
                Task { await prepareInstall(url) }
            }
            .ignoresSafeArea()
        case .pairing:
            NavigationStack { PairingView().slSheetChrome() }
        case .signIn:
            SignInView()
        case .quota:
            QuotaView()
        case .cache:
            NavigationStack { CacheView().slSheetChrome() }
        case .appInfo:
            if let infoApp {
                NavigationStack { AppInfoView(app: infoApp).slSheetChrome() }
            }
        }
    }

    private func exportBackup(_ app: InstalledApp) {
        do {
            shareURL = try model.backupApp(app)
        } catch {
            model.banner = "备份失败：\(error.localizedDescription)"
        }
    }

    /// 在同一个 sheet 里直接换成安装进度，不再关闭再打开。
    /// 「续签自身」必须强制换新描述文件：否则仍会复用快到期的旧文件，装完日期不变。
    private func selfRefresh() async {
        do {
            try await model.refreshSelf(forceRenewProfiles: true)
        } catch {
            model.banner = error.localizedDescription
        }
    }

    private func prepareInstall(_ url: URL) async {
        guard model.signedIn else {
            sheet = .signIn
            return
        }
        guard model.pairing != nil else {
            sheet = .pairing
            model.banner = "安装需要配对文件，请先导入"
            return
        }

        sheet = .none

        // 「从 IPA 重装」：同一个选择器，回来后走覆盖安装而不是新建一条记录
        if let target = replaceTarget {
            replaceTarget = nil
            Task { try? await model.reinstallFromIPA(url, previous: target) }
            return
        }

        let count = InstallPipeline.extensionCount(inIPA: url)
        if count > 0 {
            pendingIPA = url
            pendingExtensionCount = count
            // 自身包导入时弹窗额外提示「移除后不能用多窗口」；普通 IPA 保持原文案
            pendingIsSelf = InstallPipeline.isSelfIPA(inIPA: url)
            showExtensionChoice = true
        } else {
            Task { try? await model.install(ipa: url) }
        }
    }

    private func startInstall(_ url: URL, strip: Bool?) {
        pendingIPA = nil
        Task { try? await model.install(ipa: url, stripExtensionsOverride: strip) }
    }

    // MARK: - 顶部

    private var hero: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("SLTOOL")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white.opacity(0.62))
                    Text(model.account?.displayName ?? "未登录")
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(model.account?.account.appleID ?? "登录后开始安装应用")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
                Spacer()
                // 右上角立方体：账号中心快捷入口，点一下直接进「账号与授权」。
                NavigationLink {
                    AccountCenterView()
                } label: {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(12)
                        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                heroPill(icon: "person.2.fill",
                         text: model.account?.team.type == .free ? "免费账号" : (model.account?.team.name ?? "无团队"))
                heroPill(icon: "iphone.gen3",
                         text: model.deviceState == .ready ? "设备已连接" : "设备未连接")
            }

            HStack(spacing: 0) {
                heroStat(value: "\(model.installed.count)", title: "已安装")
                heroDivider
                heroStat(value: "\(model.expiringCount)", title: "即将到期")
                heroDivider
                // 缓存是可点入口：之前只是一块静态数字，想清理还得绕到设置页。
                heroStat(value: model.cacheSizeText, title: "本地缓存 ›") { sheet = .cache }
            }
            .padding(.top, 2)

            HStack(spacing: 8) {
                // 两个 chip 等宽：证书日期变成 2026-12-2 后也不会把 App ID 挤小。
                // 证书临期改用警示图标提示，不再往彩色 hero 上叠固定黄字（红底叠黄发脏）。
                quotaChip(icon: certificateNearExpiry ? "exclamationmark.triangle.fill" : "seal.fill",
                          title: "证书",
                          value: model.certificateCompactText,
                          tint: .white)
                    .frame(maxWidth: .infinity)
                quotaChip(icon: "app.badge.checkmark",
                          title: "App ID",
                          value: model.appIDUsageText,
                          tint: .white)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                // 跟随全局主题强调色（默认松绿），不再写死蓝紫。
                // 保持纯渐变通透：不叠白覆盖——那会把松绿压成灰闷的浅绿，失去质感。
                LinearGradient(colors: [theme.accent, theme.accentDeep],
                               startPoint: .topLeading,
                               endPoint: .bottomTrailing)
                // 双圆层次：一大一小错落，卡片才有通透的立体感（单圆会显得平）。
                Circle()
                    .fill(.white.opacity(0.10))
                    .frame(width: 180, height: 180)
                    .offset(x: 120, y: -90)
                Circle()
                    .fill(.white.opacity(0.06))
                    .frame(width: 120, height: 120)
                    .offset(x: 40, y: 110)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(color: theme.accent.opacity(0.22), radius: 18, y: 10)
    }

    /// 证书是否临近到期（30 天内）。临期只用图标提示，不叠撞色文字。
    private var certificateNearExpiry: Bool {
        guard let expiry = model.certificateExpiry else { return false }
        let days = Calendar.current.dateComponents([.day], from: Date(), to: expiry).day ?? 0
        return days <= 30
    }

    private func quotaChip(icon: String, title: String, value: String, tint: Color) -> some View {
        Button {
            sheet = .quota
        } label: {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.6))
                    Text(value)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func heroPill(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10, weight: .semibold))
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.white.opacity(0.16), in: Capsule())
    }

    @ViewBuilder
    private func heroStat(value: String, title: String, action: (() -> Void)? = nil) -> some View {
        let content = VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.6))
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        if let action {
            Button(action: action) { content }
                .buttonStyle(.plain)
        } else {
            content
        }
    }

    private var heroDivider: some View {
        Rectangle()
            .fill(.white.opacity(0.18))
            .frame(width: 1, height: 26)
            .padding(.horizontal, 10)
    }

    private var signInPrompt: some View {
        Button {
            sheet = .signIn
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "key.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                    .frame(width: 32, height: 32)
                    .background(SLTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("登录 Apple ID")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("安装与刷新都需要账号和证书")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.secondary.opacity(0.4))
            }
            .padding(14)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var emptyCard: some View {
        VStack(spacing: 16) {
            SLEmptyState(icon: "shippingbox",
                         title: "还没有应用",
                         message: "点右上角 + 选择 IPA 文件，安装完成后会出现在这里")
            SLPrimaryButton(title: "选择 IPA 文件", systemImage: "doc.badge.plus", enabled: model.signedIn) {
                if model.signedIn { sheet = .picker } else { sheet = .signIn }
            }
        }
        .padding(18)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var appList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已安装")
                    .font(.system(size: 15, weight: .semibold))
                Text("\(model.installed.count)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(SLTheme.accent.opacity(0.12), in: Capsule())
                Spacer()
                Menu {
                    Button {
                        // 先给即时反馈：菜单退场动画 + Task 启动期间原本是空窗，
                        // 用户会以为点了没反应。
                        pendingRefresh = true
                        Task {
                            await model.refreshAll()
                            pendingRefresh = false
                        }
                    } label: {
                        Label("刷新安装", systemImage: "arrow.down.app")
                    }
                    Button {
                        Task { await model.renewProfiles() }
                    } label: {
                        Label("刷新续签", systemImage: "checkmark.seal")
                    }
                } label: {
                    HStack(spacing: 4) {
                        if pendingRefresh && model.bulkTotal == 0 {
                            ProgressView().scaleEffect(0.6)
                            Text("正在准备…")
                        } else if model.bulkTotal > 0 {
                            ProgressView().scaleEffect(0.6)
                            Text("刷新中 \(model.bulkDone)/\(model.bulkTotal)")
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text("刷新")
                        }
                    }
                    .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.bulkTotal > 0 ? Color.secondary : SLTheme.accent)
                .disabled(model.isBusy || model.bulkTotal > 0 || pendingRefresh)
            }
            .padding(.horizontal, 2)

            if let task = model.activeTask {
                taskCard(task, icon: activeTaskIcon)
                    .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                            removal: .opacity))
            }

            ForEach(model.installed) { app in
                // 正在刷新的应用由上面的任务卡展示进度，隐藏它的普通卡片，
                // 避免同一应用出现两张几乎一样的卡（图3 的 SLtool 自身刷新）。
                if !model.hasTask(for: app) {
                AppCard(app: app,
                        onRefresh: {
                            if model.pairing == nil {
                                sheet = .pairing
                                model.banner = "刷新需要配对文件，请先导入"
                            } else {
                                Task { try? await model.refresh(app: app) }
                            }
                        },
                        isWorking: model.isTaskActive(for: app) || exportingData == app.bundleIdentifier,
                        onOpen: { model.openApp(app) },
                        onJIT: { Task { await model.enableJIT(app) } },
                        onSelfRefresh: { Task { await selfRefresh() } },
                        onResign: { Task { try? await model.resign(app: app) } },
                        onReinstallCache: {
                            guard model.pairing != nil else {
                                sheet = .pairing
                                model.banner = "重装需要配对文件，请先导入"
                                return
                            }
                            Task { try? await model.reinstallFromCache(app) }
                        },
                        onReinstallIPA: {
                            replaceTarget = app
                            sheet = model.signedIn ? .picker : .signIn
                        },
                        onChangeProfile: {
                            profileTarget = app
                            // 等菜单收起再弹 sheet，否则这次 presentation 会被吃掉
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 200_000_000)
                                showProfilePicker = true
                            }
                        },
                        onResetProfile: {
                            model.setManualProfile(nil, for: app)
                        },
                        onDeactivate: { Task { await model.deactivate(app: app) } },
                        onActivate: { Task { try? await model.activate(app: app) } },
                        onBackup: { exportBackup(app) },
                        onBackupData: { Task { await exportData(app) } },
                        onInfo: { infoApp = app },
                        onDelete: { presentDelete(app) },
                        onRemoveRecord: { model.removeRecord(app) })
                    .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                            removal: .scale(scale: 0.92).combined(with: .opacity)))
                }
            }
        }
        .animation(.snappy(duration: 0.3), value: model.installed.map(\.bundleIdentifier))
    }

    private func presentDelete(_ app: InstalledApp) {
        withAnimation(.easeOut(duration: 0.18)) {
            confirmDelete = app
            showDeleteConfirm = true
        }
    }

}

private extension MyAppsView {
    /// 任务对应的应用图标。selfRefresh 没有独立记录，取「本机自身」那一条。
    var activeTaskIcon: Data? {
        guard let task = model.activeTask else { return nil }
        switch task.kind {
        case .selfRefresh:
            return model.installed.first(where: { $0.isCurrentApp })?.icon
        case .refresh(let target), .resign(let target), .reinstall(let target):
            // 优先用任务快照里的图标；快照可能是早期构造的（icon 还没回填），
            // 再按标识回列表里取一次实时记录，避免任务卡掉回灰色占位。
            if let icon = target.icon { return icon }
            return model.installed.first(where: { $0.bundleIdentifier == target.bundleIdentifier })?.icon
        case .install:
            return nil
        }
    }

    @ViewBuilder
    func taskCard(_ task: InstallTask, icon: Data? = nil) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                // 有真实图标就显示图标，状态叠在右下角；
                // 只有拿不到图标（新装、还没写记录）时才用灰底占位。
                ZStack(alignment: .bottomTrailing) {
                    // 拿不到图标也用 SLAppIcon：它会画渐变底，
                    // 比一块纯灰色方块更像"图标没加载出来"而不是"坏了"
                    SLAppIcon(data: icon, size: 46)
                    if task.running {
                        ProgressView()
                            .scaleEffect(0.55)
                            .frame(width: 18, height: 18)
                            .background(.regularMaterial, in: Circle())
                            .offset(x: 4, y: 4)
                    } else if task.error != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(SLTheme.danger)
                            .frame(width: 18, height: 18)
                            .background(.regularMaterial, in: Circle())
                            .offset(x: 4, y: 4)
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(SLTheme.success)
                            .frame(width: 18, height: 18)
                            .background(.regularMaterial, in: Circle())
                            .offset(x: 4, y: 4)
                    }
                }
                .frame(width: 46, height: 46)

                VStack(alignment: .leading, spacing: 3) {
                    Text(task.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(task.error ?? task.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(task.error == nil ? Color.secondary : SLTheme.danger)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Text("\(Int(task.progress * 100))%")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            ProgressView(value: task.progress)
                .tint(task.error == nil ? SLTheme.accent : SLTheme.danger)
                .animation(.easeOut(duration: 0.35), value: task.progress)

            if let _ = task.error {
                HStack(spacing: 10) {
                    Button("关闭") { model.dismissTask() }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重试") { Task { await model.retryTask() } }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SLTheme.accent)
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .background(SLTheme.card.opacity(0.65), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke((task.error == nil ? Color.primary : SLTheme.danger).opacity(0.12), lineWidth: 1)
        )
        .opacity(task.running ? 0.85 : 1)
        .animation(.easeInOut(duration: 0.25), value: task.running)
        .animation(.easeInOut(duration: 0.25), value: task.error)
    }
}

private struct AppCard: View {
    /// 订阅主题：卡片内的天数/进度条常态色跟随强调色，不能读 static 色。
    @EnvironmentObject private var theme: AppTheme

    let app: InstalledApp
    let onRefresh: () -> Void
    var isWorking: Bool = false
    let onOpen: () -> Void
    let onJIT: () -> Void
    let onSelfRefresh: () -> Void
    let onResign: () -> Void
    /// 从缓存重装（强制重新申请描述文件，完全重建）
    let onReinstallCache: () -> Void
    /// 从本地 IPA 重装（会弹文件选择器）
    let onReinstallIPA: () -> Void
    let onChangeProfile: () -> Void
    let onResetProfile: () -> Void
    let onDeactivate: () -> Void
    let onActivate: () -> Void
    let onBackup: () -> Void
    let onBackupData: () -> Void
    let onInfo: () -> Void
    let onDelete: () -> Void
    let onRemoveRecord: () -> Void

    /// 剩余天数配色：常态跟随主题强调色，只在真正临期时才亮警示色。
    /// 之前常态固定用 success 绿，和红色主题形成红绿撞色（互补色最刺眼）。
    private var expiryColor: Color {
        if app.daysLeft <= 1 { return SLTheme.danger }
        if app.isExpiringSoon { return SLTheme.warning }
        return theme.accent
    }

    /// 淡红色：剩余 2 天及以内提示用
    private var urgentColor: Color {
        Color(red: 0.91, green: 0.44, blue: 0.42)
    }

    private static let expiryFormatter: DateFormatter = {
        let formatter = DateFormatter()
        // 显式钉住日历与时区：否则佛历/和历设备上年份会错，
        // 只显示日期也容易和"剩余天数"对不上（截止到当天具体几点看不出来）。
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private static func expiryDateText(_ date: Date) -> String {
        expiryFormatter.string(from: date)
    }

    private var progress: CGFloat {
        min(1, max(0.02, CGFloat(app.daysLeft) / 7))
    }

    /// 菜单入口做成带文字的胶囊。
    /// 之前只有一个 28pt 的「⋯」圆点，用户根本不知道卡片上有菜单 ——
    /// 这里显式写出「管理」，同一个菜单也挂到长按（contextMenu）上，两条路都能进。
    private var menuLabel: some View {
        HStack(spacing: 3) {
            Text("管理")
                .font(.system(size: 11, weight: .semibold))
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .bold))
        }
        .foregroundStyle(SLTheme.accent)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(SLTheme.accent.opacity(0.12), in: Capsule())
    }

    /// 菜单内容：与 SideStore 应用卡片一一对应
    /// 打开 / 刷新 / 重签 / 重新安装 / 描述文件 / JIT / 备份 / 信息 / 停用 / 删除
    @ViewBuilder
    private var menuItems: some View {
        if app.isCurrentApp {
            Label("当前运行的 SLtool", systemImage: "checkmark.seal")
            Button { onSelfRefresh() } label: { Label("续签自身", systemImage: "arrow.clockwise") }
            Button { onOpen() } label: { Label("打开", systemImage: "arrow.up.forward.app") }
            Button { onInfo() } label: { Label("应用信息", systemImage: "info.circle") }
        } else if app.deactivated {
            // 已停用：只提供激活 / 信息 / 移除记录
            Section("已停用（不占用设备名额）") {
                Button { onActivate() } label: { Label("激活（重新安装）", systemImage: "checkmark.circle") }
            }
            Section {
                Button { onInfo() } label: { Label("应用信息", systemImage: "info.circle") }
                Button(role: .destructive) { onRemoveRecord() } label: { Label("移除记录", systemImage: "trash") }
            }
        } else {
            Section {
                Button { onOpen() } label: { Label("打开", systemImage: "arrow.up.forward.app") }
                Button { onRefresh() } label: { Label("刷新签名", systemImage: "arrow.clockwise") }
                Button { onResign() } label: { Label("重签（换证书）", systemImage: "signature") }
            }
            Section {
                Menu {
                    Button { onReinstallCache() } label: { Label("从缓存重装", systemImage: "internaldrive") }
                    Button { onReinstallIPA() } label: { Label("从 IPA 重装…", systemImage: "doc.badge.plus") }
                } label: {
                    Label("重新安装", systemImage: "arrow.triangle.2.circlepath")
                }

                Menu {
                    Button { onChangeProfile() } label: { Label("更换描述文件…", systemImage: "doc.text") }
                    Button { onResetProfile() } label: { Label("恢复自动申请", systemImage: "arrow.uturn.backward") }
                } label: {
                    Label("Provisioning Profile", systemImage: "checkmark.seal.text.page")
                }

                Button { onJIT() } label: { Label("启用 JIT", systemImage: "bolt.fill") }
            }
            Section {
                Menu {
                    Button { onBackup() } label: { Label("备份 IPA + 记录", systemImage: "shippingbox") }
                    Button { onBackupData() } label: { Label("导出应用数据", systemImage: "externaldrive.badge.timemachine") }
                } label: {
                    Label("备份", systemImage: "archivebox")
                }
                Button { onInfo() } label: { Label("应用信息", systemImage: "info.circle") }
                Button { onDeactivate() } label: { Label("停用（释放名额）", systemImage: "xmark.circle") }
            }
            Section {
                Button(role: .destructive) { onDelete() } label: { Label("删除应用", systemImage: "trash") }
                Button { onRemoveRecord() } label: { Label("仅移除记录（保留 App）", systemImage: "trash.slash") }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 13) {
                SLAppIcon(data: app.icon, size: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                        Text("v\(app.version)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        if app.isCurrentApp {
                            SLBadge(text: "本机")
                        }
                        if app.deactivated {
                            SLBadge(text: "已停用", color: SLTheme.warning)
                        }
                    }
                    Text(app.bundleIdentifier)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    // 签名到期时间：剩余 2 天及以内用淡红色提示
                    HStack(spacing: 4) {
                        Image(systemName: app.daysLeft <= 2 ? "exclamationmark.circle.fill" : "calendar")
                            .font(.system(size: 9, weight: .semibold))
                        Text("到期 \(Self.expiryDateText(app.expiresAt))")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                        Text(app.daysLeft >= 2
                             ? "· 剩 \(app.daysLeft) 天"
                             : "· 剩 \(app.hoursLeft) 小时")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(app.daysLeft <= 2 ? urgentColor : Color.secondary.opacity(0.75))
                }

                Spacer(minLength: 4)

                Menu {
                    menuItems
                } label: {
                    menuLabel
                }
                .menuOrder(.fixed)
            }

            HStack(spacing: 8) {
                Text(app.daysLeft >= 2 ? "剩余 \(app.daysLeft) 天" : "剩余 \(app.hoursLeft) 小时")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(expiryColor)
                    .frame(width: 62, alignment: .leading)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.07))
                        Capsule()
                            .fill(expiryColor)
                            .frame(width: max(6, geo.size.width * progress))
                    }
                }
                .frame(height: 5)
            }
        }
        .padding(14)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .contextMenu { menuItems }
        .opacity(isWorking ? 0.55 : 1)
        .animation(.easeInOut(duration: 0.2), value: isWorking)
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.primary.opacity(0.04), lineWidth: 1)
        )
    }
}