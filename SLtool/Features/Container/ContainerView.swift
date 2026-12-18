import SwiftUI
import UIKit
import LocalAuthentication

struct ContainerView: View {
    @ObservedObject private var manager = ContainerManager.shared
    @ObservedObject private var model = AppModel.shared
    /// 订阅主题以驱动重绘（static SLTheme 不构成 SwiftUI 依赖）。
    @EnvironmentObject private var theme: AppTheme

    @State private var showPicker = false
    @State private var error: String?
    /// 错误正文单独存一份，永不清空。
    /// 详情页要靠它显示系统原文、复制、写诊断文件；如果直接读 `error`，
    /// 而 `onDetail` 为了收起弹窗把 `error` 置 nil，详情页拿到的永远是空字符串。
    @State private var errorBody = ""
    @State private var confirmDelete: ContainerApp?
    /// 左滑 / 长按「重命名」：输入框内容与正在改名的应用
    @State private var renameApp: ContainerApp?
    @State private var renameText = ""
    @State private var launching: String?
    @State private var preparingCertificate = false
    @State private var toast: String?
    @State private var showErrorDetail = false
    @State private var showCertificate = false
    /// 身份不一致时拦下的那次操作：现在运行按钮直接禁用，这里只用于导入完成后的引导
    @State private var showAlignPrompt = false
    /// 正在用容器证书重签并重装自身
    @State private var aligning = false
    /// 选好的 IPA 撞上了容器里已有的同一个 bundle id：等用户决定「覆盖」还是「再存一份」
    @State private var duplicateImport: DuplicateImport?
    /// 失败详情面板里可分享的诊断文件（首次打开面板时生成）
    @State private var diagnosticURL: URL?
    /// 触发这次失败的应用，写诊断时带进上下文
    @State private var lastFailureApp: ContainerApp?
    /// 列表搜索词
    @State private var query = ""
    /// 本次会话是否显示隐藏应用。不持久化：每次打开都需要重新验证。
    @State private var revealHidden = false
    /// 长按菜单打开的三个页面
    @State private var settingsApp: ContainerApp?
    @State private var dataBrowserApp: ContainerApp?
    @State private var homeScreenApp: ContainerApp?
    /// APP 页快捷入口：模块管理（全局）与某个 App 的模块选择
    @State private var showModules = false
    @State private var modulesForApp: ContainerApp?
    /// 多任务进程句柄。必须由界面持有：launcher 一旦释放，
    /// 就没人负责 terminate，进程会变成孤儿。
    @State private var multiTaskLaunchers: [LiveProcessLauncher] = []
    /// 正在等系统拉起独立进程。launchd 可能十几秒都不回调，
    /// 没有这个提示用户只会觉得"点了没反应"。
    @State private var multiTaskLaunching: String?
    /// 底部说明卡是否展开（默认收起成一行，只显示数量与占用）
    @AppStorage("container.footerExpanded") private var footerExpanded = false
    /// 列表 / 网格布局。默认列表，老用户升级后观感不变。
    @AppStorage("container.layout") private var layout: ContainerLayout = .list

    /// 应用列表的展示方式
    enum ContainerLayout: String {
        case list
        case grid
    }

    struct DuplicateImport: Identifiable {
        let id = UUID()
        let url: URL
        let name: String
        let version: String
        let existing: ContainerApp
    }

    /// 导入的证书就是宿主本体的签名身份，有它就不必再登录 Apple ID
    /// 只要有一张可用的签名证书就能跑，不一定非要登录
    private var availableCertificate: String? {
        if let imported = ImportedCertificateStore.load(), !imported.isExpired {
            return "导入证书 · \(imported.teamID)"
        }
        if let record = CertificateService.shared.stored(), !record.isExpired {
            return "自建证书 · \(record.teamID)"
        }
        return nil
    }
    private var signedIn: Bool { model.signedIn || availableCertificate != nil }
    private var runtimeReady: Bool { availableCertificate != nil || (model.signedIn && model.certificateReady) }

    /// 身份判定结果：nil 表示宿主没有 CMS 链、无从比对（ad-hoc 安装），此时不拦。
    private var identityDiagnosis: (matched: Bool, source: String)? {
        ContainerSigner.hostIdentityMatch(account: model.account)
    }

    /// 运行按钮是否必须禁用。
    /// 内核比的是 CMS 里那张叶子证书本身 —— 确认不一致时点下去只会闪退一次，
    /// 所以按钮直接灰掉，把「怎么修」摆到列表下方。
    private var launchBlocked: Bool {
        ContainerSigner.shouldBlockLaunch(account: model.account)
    }

    /// 搜索后的列表（排序交给 manager，界面只负责过滤）
    private var shownApps: [ContainerApp] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // 隐藏应用默认不出现在列表里，需要手动切换并通过验证后才显示。
        let list = revealHidden
            ? manager.visibleApps
            : manager.visibleApps.filter { $0.hidden != true }
        guard !keyword.isEmpty else { return list }
        return list.filter {
            $0.title.localizedCaseInsensitiveContains(keyword)
                || $0.bundleIdentifier.localizedCaseInsensitiveContains(keyword)
        }
    }

    /// 有被隐藏的应用（且当前没展开）时，空列表要提示"去菜单里显示"，而不是"没有匹配"。
    private var hasHiddenApps: Bool {
        manager.apps.contains { $0.hidden == true }
    }

    var body: some View {
        NavigationStack {
            Group {
                if layout == .grid, !shownApps.isEmpty {
                    gridContent
                } else {
                    listContent
                }
            }
            // 行增删统一交给这里做动画：容器包体积大，解包/删除耗时较长，
            // 没有显式动画时 List 会先移除数据再补画一帧，看起来就是"残影"。
            // 用 folder 而不是 bundleIdentifier 作为动画键：
            // 同 ID 的两条记录（旧版本遗留）会让 key 不变，行被 SwiftUI 原地复用 →
            // 删掉一条看着还留在列表里。
            .animation(.snappy(duration: 0.3), value: manager.apps.map(\.folder))
            .animation(.snappy(duration: 0.28), value: manager.sortOrder)
            .animation(.snappy(duration: 0.28), value: layout)
            .slPageBackground()
            .tint(theme.accent)
            .navigationTitle("App")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索")
            .overlay { importOverlay }
            // 顶部卡片样式：贴在「容器」标题/搜索框下方，导入完成后自动消失。
            // dialog 样式下这里渲染 EmptyView，不占空间，不影响原布局。
            .safeAreaInset(edge: .top, spacing: 0) {
                if model.settings.importProgressStyle == .banner { importBanner }
            }
            .overlay(alignment: .top) { toastView }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showPicker = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .tint(SLTheme.accent)
                }
                // 模块管理提到独立图标，点一下直达，不用再进二级菜单找。
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showModules = true } label: {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 16, weight: .semibold))
                    }
                }
                // 统计与排序留在同一个菜单里，列表回归纯应用列表。
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Section {
                            // 菜单项宽度受限，长文案会被系统折成两行。用更短的写法
                            // （「个」紧跟数字、「·」两侧不留空格）压到一行内。
                            Label("\(manager.apps.count)个·\(manager.totalSizeText)",
                                  systemImage: "shippingbox.fill")
                        }
                        Section {
                            ForEach(ContainerSortOrder.allCases) { order in
                                // 系统 Menu 会把自定义 HStack 扁平化：Image 的 .opacity(0)
                                // 在 iOS 26 上被当成"存在"直接画出来（六行全打勾），
                                // 复合 Label 的尾部图标又会被裁掉。
                                // 这里把勾直接写进标题文本：文本一定保留，图标用各自的排序图标，
                                // 既不会全勾，也不会看不出当前选中项。
                                Button {
                                    manager.sortOrder = order
                                } label: {
                                    Label(manager.sortOrder == order
                                              ? "\(order.title)  ✓" : order.title,
                                          systemImage: order.icon)
                                }
                            }
                        }
                        // 布局切换同样把勾写进标题，避免 iOS 26 系统 Menu 的勾选/裁切问题。
                        Section {
                            Button {
                                layout = .list
                            } label: {
                                Label(layout == .list ? "列表布局  ✓" : "列表布局",
                                      systemImage: "list.bullet")
                            }
                            Button {
                                layout = .grid
                            } label: {
                                Label(layout == .grid ? "网格布局  ✓" : "网格布局",
                                      systemImage: "square.grid.2x2")
                            }
                        }
                        if hasHiddenApps {
                            Section {
                                Button {
                                    Task { await toggleHiddenReveal() }
                                } label: {
                                    Label(revealHidden ? "收起隐藏应用" : "显示隐藏应用",
                                          systemImage: revealHidden ? "eye.slash" : "eye")
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 18, weight: .semibold))
                    }
                }
            }
            .fullScreenCover(item: $duplicateImport) { item in
                ZStack {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { duplicateImport = nil }
                    SLImportChoiceDialog(
                        title: "容器里已经有这个应用",
                        message: "\(item.name) \(item.version) 的标识 \(item.existing.bundleIdentifier) 已经在容器里"
                            + "（已装版本 \(item.existing.version)）。\n\n"
                            + "覆盖：替换应用包，登录状态与数据保留。\n"
                            + "再存一份：两份同时存在，各自独立的登录与数据。",
                        primaryTitle: "覆盖现有（保留数据）",
                        secondaryTitle: "再存一份（独立数据）",
                        onPrimary: {
                            let url = item.url
                            let target = item.existing
                            duplicateImport = nil
                            Task {
                                await importApp(url, policy: .overwrite, target: target,
                                                bundleIdentifier: target.bundleIdentifier)
                            }
                        },
                        onSecondary: {
                            let url = item.url
                            duplicateImport = nil
                            Task { await importApp(url, policy: .keepBoth) }
                        },
                        onCancel: { duplicateImport = nil }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
                .presentationBackground(.clear)
            }
            // 重命名：只改列表/窗口显示名，留空恢复 IPA 自带名称。
            .alert("重命名", isPresented: Binding(get: { renameApp != nil },
                                                 set: { if !$0 { renameApp = nil } })) {
                TextField("应用名称", text: $renameText)
                Button("取消", role: .cancel) { renameApp = nil }
                Button("保存") {
                    if let app = renameApp {
                        manager.rename(app, to: renameText)
                    }
                    renameApp = nil
                }
            } message: {
                Text("留空即恢复为 IPA 自带的名称。")
            }
            .sheet(isPresented: $showPicker) {
                DocumentPicker(types: [.data], asCopy: false) { url in
                    showPicker = false
                    Task { await prepareImport(url) }
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showErrorDetail) {
                errorDetailSheet
            }
            .sheet(isPresented: $showCertificate) {
                NavigationStack {
                    CertificateView()
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") { showCertificate = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showModules) {
                SLModulesView(app: nil)
            }
            .sheet(item: $modulesForApp) { app in
                SLModulesView(app: app)
            }
            .sheet(item: $settingsApp) { app in
                ContainerAppSettingsView(app: app)
            }
            .sheet(item: $dataBrowserApp) { app in
                ContainerDataBrowserView(app: app)
            }
            .sheet(item: $homeScreenApp) { app in
                AddToHomeScreenSheet(app: app)
            }
            // 多选项面板也改用 sheet：原生 confirmationDialog 在 iOS 26 会锚到
            // 导航边缘，离触发位置较远，而且这里有两个不能合并的动作。
            .sheet(isPresented: $showAlignPrompt) { alignSheet }
            .task {
                // 从 guest 回到宿主时读取启动错误。用 task 而非只在 row 的 onAppear：
                // guest 失败重拉后 RootView 会把本页切到前台，必须保证错误一定被消费展示。
                if let message = manager.consumeLaunchError() {
                    presentLaunchError(message)
                }
                model.syncContainerCertificateIfAvailable()
                // 登录了却还没有证书时现在补一次：没有证书就判不出「宿主与 guest 是否同一身份」，
                // 运行按钮会停在可点状态，用户点下去又是一次莫名的失败。
                if availableCertificate == nil, model.signedIn {
                    await model.ensureCertificateForContainer()
                    ContainerSigner.invalidateHostIdentityMatch()
                }
                // 冷启动时 URL 已经先到（RootView 收的 onOpenURL），这里补一次
                await consumePendingLaunch()
            }
            .onChange(of: model.pendingLaunchBundle) { _, _ in
                Task { await consumePendingLaunch() }
            }
            // 用原始名字串而不是 ObjC 常量：Swift 会把 …Notification 结尾的常量改名成
            // NSNotification.Name.…（不同 SDK 桥接规则还会变），直接写名字串最稳。
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name(rawValue: "SLGuestRestartDidFail"))) { _ in
                // 「重启进入容器」是异步的：系统拒绝打开 SLtool 时不会杀进程，
                // 而是回到这里。必须把错误补上，否则用户只会看到按钮转一圈又恢复。
                launching = nil
                if let message = manager.consumeLaunchError() {
                    presentLaunchError(message)
                }
            }
            // 删除确认改成独立的 fullScreenCover：
            // 它从 swipeActions 触发，滑动手势尚未收尾时挂在同一视图的 .overlay 上，
            // 会被 List 的手势识别器抢先命中，表现为按钮“看得见但点不动”。
            // 独立 presentation 有自己完整的 hitTest 链，与导入弹窗一致。
            .fullScreenCover(item: $confirmDelete) { app in
                ZStack {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { cancelDelete() }
                    SLConfirmDialog(title: "删除 \(app.title)？",
                                    message: "只删除本机容器里的副本，不影响已安装到桌面的应用。"
                                        + (manager.apps.filter { $0.bundleIdentifier == app.bundleIdentifier }.count > 1
                                           ? "\n同标识的其它副本不会受影响。" : ""),
                                    confirmTitle: "从容器删除",
                                    confirmRole: .destructive) {
                        dismissDelete(removing: app)
                    } onCancel: {
                        cancelDelete()
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
                .presentationBackground(.clear)
            }
            // 启动失败弹窗同样从 .overlay 改为独立 fullScreenCover：
            // 挂在 NavigationStack .overlay 上时，List 的手势识别器会抢先命中触摸，
            // 表现为「查看详情 / 关闭」看得见但点不动。独立 presentation 有完整 hitTest 链。
            .fullScreenCover(isPresented: Binding(get: { error != nil },
                                                  set: { if !$0 { error = nil } })) {
                ZStack {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { error = nil }
                    if let error {
                        SLErrorDialog(title: "容器应用启动失败",
                                      message: error,
                                      onDetail: {
                                          // 先收起全屏弹窗，再弹出详情 sheet，避免被全屏层盖住
                                          self.error = nil
                                          DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                              showErrorDetail = true
                                          }
                                      },
                                      onRetry: lastFailureApp == nil ? nil : {
                                          self.error = nil
                                          guard let app = lastFailureApp else { return }
                                          Task { await performLaunch(app) }
                                      },
                                      onNoTweaksRetry: lastFailureApp == nil ? nil : {
                                          self.error = nil
                                          guard let app = lastFailureApp else { return }
                                          _ = AppTweakStore.setNoTweaks(true, for: app)
                                          toast = "已临时关闭 \(app.title) 的全部插件后重试"
                                          Task { await performLaunch(app) }
                                      },
                                      onClose: { self.error = nil })
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                }
                .presentationBackground(.clear)
            }
        }
    }

    // MARK: - 布局

    /// 列表布局
    /// 是否使用「列表内嵌」导入样式。此样式下不显示居中弹窗与顶部横条，
    /// 改为在列表/网格首位插入一张与真实卡片一致的导入中卡片。
    private var inlineImportStyle: Bool {
        model.settings.importProgressStyle == .inline
    }

    /// 列表内嵌导入卡片（仅 inline 样式 + 正在导入时显示）。
    @ViewBuilder
    private var inlineImportRow: some View {
        if inlineImportStyle && manager.importing {
            ImportingAppCard(name: manager.importingName ?? "",
                             progress: manager.importProgress)
                .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                        removal: .opacity))
        }
    }

    private var listContent: some View {
        List {
            inlineImportRow

            // inline 样式下首个应用正在导入时，列表里已有那张导入中卡片，
            // 不要再在下面叠一条「还没有应用」的空状态，避免自相矛盾。
            if manager.apps.isEmpty && !(inlineImportStyle && manager.importing) {
                SLEmptyState(icon: "shippingbox",
                             title: "容器里还没有应用",
                             message: "点右上角 + 选择 IPA，应用会解包后存放在本机")
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            } else if manager.apps.isEmpty {
                EmptyView()
            } else if shownApps.isEmpty {
                let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let onlyHidden = keyword.isEmpty && !revealHidden && hasHiddenApps
                SLEmptyState(icon: onlyHidden ? "eye.slash" : "magnifyingglass",
                             title: onlyHidden ? "应用已隐藏" : "没有匹配的应用",
                             message: onlyHidden
                                 ? "点右上角菜单里的「显示隐藏应用」，验证后可查看"
                                 : "换个关键字试试，可以搜名称或标识")
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            } else {
                ForEach(shownApps) { app in
                    card(app)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing) {
                            // 绝不能用 Button(role: .destructive)：
                            // SwiftUI 会把 destructive 的 swipe 动作当成"行已被删除"，
                            // 先自行把行从 List 移除再执行闭包。这里只是弹确认框、
                            // 数据源还没动，于是出现「没确认列表就空了 / 取消后行不回来」，
                            // 再次导入时数据源与 List 行数 mismatch 直接 NSInternalInconsistencyException 崩溃。
                            // 用普通 Button + tint(.red) 保留红色语义，不触发系统自动删除。
                            Button {
                                beginRename(app)
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            .tint(SLTheme.accent)
                            Button {
                                presentDelete(app)
                            } label: {
                                Label("卸载", systemImage: "trash")
                            }
                            .tint(.red)
                        }
                        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                                removal: .scale(scale: 0.94).combined(with: .opacity)))
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    /// 网格布局：LazyVGrid 只创建可见的格子，应用再多也不会一次性建满视图。
    private var gridContent: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 18)],
                      alignment: .leading,
                      spacing: 18) {
                // inline 样式 + 正在导入：网格首位放一个带环形进度的格子，
                // 完成 importing=false 后消失，真实 App 格子就地补上。
                if inlineImportStyle && manager.importing {
                    importingGridCell
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
                ForEach(shownApps) { app in
                    gridCell(app)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
    }

    /// 一个桌面图标式格子：图标 + 两行名称，长按与卡片共用同一套菜单。
    private func gridCell(_ app: ContainerApp) -> some View {
        Button {
            Task { await launch(app) }
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    SLAppIcon(image: ContainerIconStore.image(for: app), size: 64)
                    if launching == app.id {
                        RoundedRectangle(cornerRadius: 64 * 0.24, style: .continuous)
                            .fill(Color.black.opacity(0.35))
                            .frame(width: 64, height: 64)
                            .overlay(ProgressView().tint(.white))
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if app.favorite == true {
                        Image(systemName: "star.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.yellow)
                            .padding(3)
                            .background(Circle().fill(Color(uiColor: .systemBackground).opacity(0.9)))
                            .offset(x: 5, y: -5)
                    }
                }

                Text(app.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
            }
            // 身份不一致但能走独立窗口时不淡（点按照样能开）；只有彻底跑不了才淡。
            .opacity(launchBlocked && !(LiveProcessLauncher.isAvailable()
                    && manager.windowLaunchBlocker(for: app) == nil) ? 0.6 : 1)
        }
        .buttonStyle(.plain)
        // 只在自己正在启动时禁用；身份不一致仍允许点按，由 launch() 给出修复引导。
        .disabled(launching == app.id)
        .contextMenu { menuItems(for: app) }
    }

    /// 网格布局下 inline 样式的「导入中」格子：图标 + 环形进度 + 两行名称。
    private var importingGridCell: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 64 * 0.24, style: .continuous)
                    .fill(SLTheme.accent.opacity(0.16))
                    .frame(width: 64, height: 64)
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                if let value = manager.importProgress {
                    Circle()
                        .stroke(SLTheme.accent.opacity(0.28), lineWidth: 3)
                        .frame(width: 64, height: 64)
                    Circle()
                        .trim(from: 0, to: CGFloat(max(0.02, min(value, 1))))
                        .stroke(SLTheme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .frame(width: 64, height: 64)
                        .rotationEffect(.degrees(-90))
                } else {
                    Circle()
                        .stroke(SLTheme.accent.opacity(0.28), lineWidth: 3)
                        .frame(width: 64, height: 64)
                }
            }

            Text(manager.importingName ?? "正在导入")
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)

            Text(percentLabel)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(SLTheme.accent)
                .lineLimit(1)
        }
    }

    /// inline 卡片/格子共用的简短进度文案（用于网格格子副标题）。
    private var percentLabel: String {
        guard let value = manager.importProgress else { return "准备中" }
        return value >= 0.8
            ? "容器化 \(Int(((value - 0.8) / 0.2 * 100).rounded()))%"
            : "解压 \(Int((value / 0.8 * 100).rounded()))%"
    }

    // MARK: - 片段

    /// 一张应用卡片 + 长按菜单
    private func card(_ app: ContainerApp) -> some View {
        // 身份不一致时不再一律灰死：包已完成容器化、且安装包带多窗口组件时，
        // 独立窗口走 JITLess、不校验宿主身份，照样能跑。按钮保留可点，文案改「窗口启动」。
        // 只有连独立窗口都起不来（未容器化 / 无 appex）才彻底禁用并引导对齐。
        let canWindowFallback = launchBlocked
            && LiveProcessLauncher.isAvailable()
            && manager.windowLaunchBlocker(for: app) == nil
        return ContainerAppCard(app: app,
                                launching: launching == app.id,
                                blocked: launchBlocked && !canWindowFallback,
                                windowFallback: canWindowFallback,
                                ready: runtimeReady) {
            Task { await launch(app) }
        }
        .contextMenu { menuItems(for: app) }
    }

    /// 卡片与网格共用的长按菜单
    @ViewBuilder
    private func menuItems(for app: ContainerApp) -> some View {
        // 多窗口默认关闭（每开一个窗口就是一份常驻 guest 运行时）。
        // 入口受设置页「容器 - 多窗口」开关控制；默认启动方式选了独立窗口时也算开启。
        if model.settings.multiTaskEnabled || model.settings.launchMode == .window {
            Button {
                openInNewWindowFromMenu(app)
            } label: {
                Label("在新窗口打开", systemImage: "rectangle.on.rectangle")
            }
        }

        Button {
            beginRename(app)
        } label: {
            Label("重命名", systemImage: "pencil")
        }

        Button {
            modulesForApp = app
        } label: {
            Label("注入插件", systemImage: "puzzlepiece.extension")
        }

        Button {
            manager.toggleFavorite(app)
        } label: {
            Label(app.favorite == true ? "取消收藏" : "收藏",
                  systemImage: app.favorite == true ? "star.slash" : "star")
        }

        Button {
            let enabled = !AppTweakStore.isNoTweaks(for: app)
            if AppTweakStore.setNoTweaks(enabled, for: app) {
                toast = enabled ? "\(app.title) 已切换为无插件启动" : "\(app.title) 已恢复插件"
            }
        } label: {
            Label(AppTweakStore.isNoTweaks(for: app) ? "恢复插件启动" : "无插件启动",
                  systemImage: AppTweakStore.isNoTweaks(for: app) ? "bolt.fill" : "bolt.slash")
        }

        Button {
            dataBrowserApp = app
        } label: {
            Label("打开数据文件夹", systemImage: "folder")
        }

        Button {
            homeScreenApp = app
        } label: {
            Label("添加到主屏幕", systemImage: "plus.app")
        }

        if manager.sortOrder.allowsManualMove {
            Menu {
                Button {
                    manager.move(app, by: -1)
                } label: {
                    Label("上移", systemImage: "arrow.up")
                }
                Button {
                    manager.move(app, by: 1)
                } label: {
                    Label("下移", systemImage: "arrow.down")
                }
            } label: {
                Label("调整顺序", systemImage: "arrow.up.arrow.down")
            }
        }

        Button {
            settingsApp = app
        } label: {
            Label("设置", systemImage: "gear")
        }

        Divider()

        Button(role: .destructive) {
            presentDelete(app)
        } label: {
            Label("卸载", systemImage: "trash")
        }
    }

    /// 统一错误入口：弹窗展示 + 落一条「容器报错」日志。
    /// 之前错误只在列表底部露一下，关掉/滑走就找不回来了。
    private func presentError(_ message: String) {
        // 正文与"是否显示弹窗"分开存：弹窗关掉不能把正文一起丢掉。
        errorBody = message
        withAnimation(.easeOut(duration: 0.2)) { error = message }
        LogStore.shared.containerError(message)
    }

    /// 冷启动时错误来自上一条 guest 日记，`lastFailureApp` 还是空的。
    /// 从启动快照取回上次尝试的 bundle id，让弹窗里的「再试一次」可用。
    private func presentLaunchError(_ message: String) {
        if lastFailureApp == nil,
           let bundle = LaunchDiagnostics.lastGuestBundleID(),
           let app = manager.existingApp(bundleIdentifier: bundle) {
            lastFailureApp = app
        }
        presentError(message)
    }

    /// 身份不一致的引导面板（重签自身 / 导入 p12 / 稍后）。
    private var alignSheet: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showAlignPrompt = false
                        Task { await alignIdentity() }
                    } label: {
                        Label("用自建证书重签并重装 SLtool", systemImage: "signature")
                    }
                    Button {
                        showAlignPrompt = false
                        // 等引导面板收完再打开证书页：同一帧切两个 sheet 会丢一个
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 300_000_000)
                            showCertificate = true
                        }
                    } label: {
                        Label("改为导入宿主同身份的 .p12", systemImage: "square.and.arrow.down")
                    }
                } footer: {
                    Text("经典启动要求容器应用和 SLtool 本体同一张证书，否则被内核拦截。"
                         + "已容器化的应用可直接点「窗口启动」照常使用；想让经典启动也恢复，"
                         + "用「重签自身」把 SLtool 覆盖安装一次，装完两边天然一致。")
                }
            }
            .navigationTitle("签名身份与宿主不一致")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后处理") { showAlignPrompt = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// 底部这张卡默认收起成一行。「已导入几个 / 占多大」是有用的，但签名与续签说明
    /// 只在需要的时候才展开看 —— 之前它常驻在列表下面，把 APP 页挤得很长。
    ///
    /// 例外：出现必须处理的告警（身份不一致、没登录、证书没就绪）时强制展开，
    /// 这种信息不能被折叠藏起来，否则用户只会看到按钮灰着却找不到原因。
    private var footerNeedsAttention: Bool {
        if !model.signedIn || !runtimeReady { return true }
        if let diagnosis = identityDiagnosis, !diagnosis.matched { return true }
        return false
    }

    private var footerIsExpanded: Bool {
        footerNeedsAttention || footerExpanded
    }

    private var footerCard: some View {
        VStack(alignment: .leading, spacing: footerIsExpanded ? 10 : 0) {
            Button {
                guard !footerNeedsAttention else { return }
                withAnimation(.easeInOut(duration: 0.22)) {
                    footerExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SLTheme.accent)

                    Text("已导入 \(manager.apps.count) 个")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .contentTransition(.numericText())

                    Spacer(minLength: 8)

                    Text(manager.totalSizeText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .contentTransition(.numericText())

                    if footerNeedsAttention {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(SLTheme.warning)
                    } else {
                        // 明确的按钮 affordance：点这里展开/收起签名说明
                        Image(systemName: footerIsExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(SLTheme.accent)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!footerNeedsAttention)

            if footerIsExpanded {
                footer
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .animation(.easeInOut(duration: 0.22), value: footerIsExpanded)
    }

    @ViewBuilder
    private var footer: some View {
        if let diagnosis = identityDiagnosis, !diagnosis.matched {
            // 这一条是「点运行就闪退 / 跳回 APP 页」最根本的原因：
            // guest 不是用签宿主本体的那张证书签的，内核会在它真正跑起来时把它掐掉。
            // 运行按钮已按这个结论灰掉，这里负责把唯一的出路摆出来。
            VStack(alignment: .leading, spacing: 10) {
                Label("签名身份与宿主不一致，运行已禁用", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SLTheme.warning)

                Text("当前用的是\(diagnosis.source)，不是安装 SLtool 时的那张证书。"
                     + "内核只认宿主自己那张，点运行一定会被终止，所以按钮已置灰。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    Task { await alignIdentity() }
                } label: {
                    HStack(spacing: 6) {
                        if aligning {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(aligning ? "正在重签并重装 SLtool…" : "一键对齐：用这张证书重签 SLtool 本体")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(aligning || model.isBusy)

                if !model.signedIn {
                    Text("对齐要新建描述文件，需要先登录 Apple ID。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SLTheme.warning)
                } else if model.pairing == nil {
                    Text("对齐是一次覆盖安装，需要先导入配对文件。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SLTheme.warning)
                }

                Button {
                    showCertificate = true
                } label: {
                    Label("改为导入宿主同身份的 .p12", systemImage: "key.fill")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(SLTheme.accent)
                .disabled(aligning)

                Text("重签会覆盖安装 SLtool 本身（同 bundle id，数据与容器应用都保留），装完完全退出重开即生效。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        } else if let certificate = availableCertificate {
            if identityDiagnosis?.matched == true {
                VStack(alignment: .leading, spacing: 4) {
                    Text("容器应用使用 \(certificate) 签名，与宿主一致。")
                    if SelfRenew.isEnabled, let next = SelfRenew.nextDate() {
                        Text("自动续签已开启：\(SelfRenew.dateText(next)) 之后会自动重签自身，到期不会突然打不开。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            } else {
                Text("容器应用使用 \(certificate) 签名；宿主本体的签名里没有被工具重签掉的证书链（ad-hoc），无法做身份比对。可以尝试运行，失败时再看下方报告。")
            }
        } else if !signedIn {
            Text("容器以 JITLess 模式运行，需要先登录 Apple ID。登录后会自动准备签名证书；已导入的应用会保留。")
                .foregroundStyle(SLTheme.warning)
        } else if !runtimeReady {
            VStack(alignment: .leading, spacing: 8) {
                Text(model.certificateError ?? "容器签名证书尚未就绪。证书就绪后即可运行，无需重复导入应用。")
                    .foregroundStyle(SLTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    Task { await prepareCertificate() }
                } label: {
                    if preparingCertificate {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("准备签名证书", systemImage: "key.fill")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(preparingCertificate)
            }
        } else {
            Text("点「启动」会在容器内运行应用；长按卡片可以打开数据文件夹、加桌面图标或卸载。")
        }
    }

    @ViewBuilder
    private var importOverlay: some View {
        if manager.importing && model.settings.importProgressStyle == .dialog {
            ZStack {
                Color.black.opacity(0.22)
                    .ignoresSafeArea()
                    .transition(.opacity)

                VStack(spacing: 13) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(SLTheme.accent.opacity(0.12))
                            .frame(width: 54, height: 54)
                        Image(systemName: "shippingbox.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                    }

                    VStack(spacing: 3) {
                        Text("正在导入")
                            .font(.system(size: 14, weight: .semibold))
                        Text((manager.importProgress ?? 0) >= 0.8
                             ? "容器化与签名（首次启动会更快）…"
                             : (manager.importingName ?? "解压 Payload 并统计体积…"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 200)
                    }

                    VStack(spacing: 5) {
                        if let value = manager.importProgress {
                            ProgressView(value: value)
                                .progressViewStyle(.linear)
                                .tint(SLTheme.accent)
                                .frame(width: 168)
                                .clipShape(Capsule())
                            Text(value >= 0.8
                                 ? "容器化 \(Int(((value - 0.8) / 0.2 * 100).rounded()))%"
                                 : "解压 \(Int((value / 0.8 * 100).rounded()))%")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .tint(SLTheme.accent)
                                .frame(width: 168)
                                .clipShape(Capsule())
                            Text("正在读取 IPA 条目…")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.vertical, 22)
                .padding(.horizontal, 26)
                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.16), radius: 24, y: 10)
                .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: manager.importing)
        }
    }

    /// 顶部横条卡片样式：占用「容器」标题 / 搜索框那一条区域，
    /// 左侧图标 + 文件名 + 阶段文案，右侧百分比，底部一条进度条。
    /// 导入完成后 importing=false，整个卡片连同 safeAreaInset 一起消失。
    @ViewBuilder
    private var importBanner: some View {
        if manager.importing {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(SLTheme.accent.opacity(0.13))
                            .frame(width: 34, height: 34)
                        Image(systemName: "shippingbox.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text("正在导入")
                                .font(.system(size: 13, weight: .semibold))
                            if let value = manager.importProgress {
                                Text(value >= 0.8
                                     ? "容器化 \(Int(((value - 0.8) / 0.2 * 100).rounded()))%"
                                     : "解压 \(Int((value / 0.8 * 100).rounded()))%")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(SLTheme.accent)
                            }
                        }
                        Text((manager.importProgress ?? 0) >= 0.8
                             ? "容器化与签名（首次启动会更快）…"
                             : (manager.importingName ?? "正在读取 IPA 条目…"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }

                if let value = manager.importProgress {
                    ProgressView(value: value)
                        .progressViewStyle(.linear)
                        .tint(SLTheme.accent)
                        .frame(height: 5)
                        .clipShape(Capsule())
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(SLTheme.accent)
                        .frame(height: 5)
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.primary.opacity(0.07), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.10), radius: 10, y: 4)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: manager.importing)
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            SLToast(text: toast, style: .success)
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: toast) {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    withAnimation(.easeInOut(duration: 0.2)) { self.toast = nil }
                }
        } else if let multiTaskLaunching {
            // 常驻到回调/超时，不自动消失，否则"没反应"的观感又回来了
            SLToast(text: "正在新窗口打开 \(multiTaskLaunching)…", style: .info)
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var errorDetailSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("这是什么")
                            .font(.system(size: 13, weight: .semibold))
                        Text("下面这段是系统返回的原始错误。容器应用是把 IPA 主程序加载进当前进程运行，多窗口则是在一个独立进程里运行，两种方式的失败原因都会原样保留在这里。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(errorBody)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    // 失败之后必须能一步重来：连续失败保护会拦住下一次启动，
                    // 而以前它只会在后台悄悄放弃，用户完全不知道该点什么。
                    // 「重置启动保护」不再单独占一个按钮。
                    // 它是"连续失败后系统会拦住下一次启动"的内部机制，
                    // 用户没必要理解，更不该为此多点一次 —— 重试时顺手解除即可。
                    Button {
                        SLContainerRuntime.resetLaunchGuard()
                        showErrorDetail = false
                        guard let app = lastFailureApp else { return }
                        Task { await launch(app) }
                    } label: {
                        Label("再试一次", systemImage: "arrow.clockwise")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(SLTheme.accent)
                    .disabled(lastFailureApp == nil)
                }
                .padding(16)
            }
            .background(SLTheme.background)
            .navigationTitle("启动失败详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { showErrorDetail = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        // 分享一份可直接发出来的 txt：宿主快照 + guest 阶段日记 + 日志，
                        // 比让用户手抄一段错误原文可靠得多。
                        if let diagnosticURL {
                            ShareLink(item: diagnosticURL) {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        Button {
                            UIPasteboard.general.string = errorBody
                            toast = "错误已复制"
                            showErrorDetail = false
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                    }
                }
            }
            .task {
                if diagnosticURL == nil {
                    // 诊断要读 AppModel.shared.account（MainActor 隔离），显式切一次，
                    // 免得 .task 的闭包在别的执行器上被判成跨 actor 访问。
                    diagnosticURL = await MainActor.run {
                        LaunchDiagnostics.write(error: errorBody, app: lastFailureApp)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - 动作

    /// 启动接管结果。
    private enum WindowLaunchOutcome {
        /// 已经接管（成功拉起，或切回已有窗口）
        case started
        /// 条件不具备，可以安全回退到经典启动
        case fallback
        /// 暂时不能启动（有窗口正在拉起 / 已达上限）。
        /// 这时绝不能回退经典 —— 经典启动会 terminateAll 把已有窗口一起杀掉。
        case blocked
    }

    /// 在独立进程里再开一个 guest（多任务）。
    /// 单进程模型下同一个 guest 只能跑一份，这里是另起 LiveProcess 进程，
    /// 二者数据互通（同一个 Data 容器），互不影响 UI。
    /// - Parameter primary: 来自主按钮的启动。此时不受「多窗口」开关限制，
    ///   条件不满足也不弹错误，由返回值告诉调用方是否回退。
    @discardableResult
    private func openInNewWindow(_ app: ContainerApp, primary: Bool = false) -> WindowLaunchOutcome {
        guard primary || model.settings.multiTaskEnabled else {
            presentError("多窗口没有开启。到「设置 - 容器 - 多窗口」打开后再试。")
            return .blocked
        }
        guard LiveProcessLauncher.isAvailable() else {
            if primary {
                toast = "当前安装包没有多任务组件，改用经典方式启动"
            } else {
                presentError("当前安装包里没有多任务组件（PlugIns/LiveProcess.appex）。需要 0.6.89 及以后的版本，并且是用这个包重新安装过的。")
            }
            return .fallback
        }
        // 启动是异步的，登记表要等 appex 回调才写入。连点两下会绕过
        // 「已存在窗口」检查，各起一个进程，多花约 200MB 内存。
        guard multiTaskLaunching == nil else {
            if primary {
                toast = "正在打开另一个窗口，请稍后再试"
            } else {
                presentError("正在打开另一个多窗口，请等它完成后再次操作。")
            }
            return .blocked
        }
        // 同一个应用只允许一个独立窗口。之前重复点会把同一份数据容器起两个进程：
        // 各占约 200MB，快捷栏只能绑定最后一个，前一个变成没人管的孤儿进程。
        let existingEntries = MultiTaskRegistry.shared.entries(forBundleID: app.id)
        if let launcher = multiTaskLaunchers.first(where: { candidate in
            existingEntries.contains(where: { $0.pid == candidate.pid })
        }) {
            launcher.bringToFront()
            withAnimation { toast = "\(app.title) 已在独立窗口运行，已切回该窗口" }
            return .started
        }
        // 登记表里有、但本进程已经没有对应窗口：宿主重启后留下的孤儿进程。
        // 清掉再重新启动，避免用户被“已在运行”卡住又找不到窗口。
        for stale in existingEntries {
            MultiTaskRegistry.shared.terminate(stale)
        }
        // 启动前先卡上限。达到上限时优先回收最小化的后台窗口，
        // 而不是直接把用户挡回去；没有可回收的才提示。
        var liveCount = MultiTaskRegistry.shared.liveEntries().count
        if liveCount >= MultiTaskRegistry.maxConcurrent {
            let reclaimed = SLMultitaskDock.shared.reclaimMinimizedWindows(
                limit: liveCount - MultiTaskRegistry.maxConcurrent + 1)
            if let name = reclaimed.first {
                withAnimation { toast = "已结束后台窗口 \(name) 以腾出内存" }
            }
            liveCount = MultiTaskRegistry.shared.liveEntries().count
        }
        guard liveCount < MultiTaskRegistry.maxConcurrent else {
            if primary {
                toast = "窗口已达上限（\(MultiTaskRegistry.maxConcurrent)），请先结束一个后台窗口"
            } else {
                presentError("最多同时开 \(MultiTaskRegistry.maxConcurrent) 个窗口。请先到「设置 - 容器 - 多窗口」结束一个。")
            }
            return .blocked
        }
        // 多窗口是把 guest 主程序直接 dlopen 进 appex，没有宿主启动路径那套
        // dylibify + 重签兜底。没跑过普通启动的包还是 MH_EXECUTE / 旧签名，
        // 硬拉只会得到一个空转进程。先要求完成一次普通启动。
        if let blocker = manager.windowLaunchBlocker(for: app) {
            if primary {
                toast = "首次启动先完成容器化，正在用经典方式启动"
            } else {
                presentError(blocker)
            }
            return .fallback
        }
        guard let bundle = manager.appBundleURL(for: app),
              let data = manager.dataDirectory(for: app) else {
            if primary {
                toast = "找不到应用包或数据容器，改用经典方式启动"
            } else {
                presentError("找不到 \(app.title) 的应用包或数据容器")
            }
            return .fallback
        }
        let launcher = LiveProcessLauncher()
        // 主按钮进来的窗口直接最大化，和经典启动的观感一致；
        // 长按菜单「在新窗口打开」保留小窗，方便同时看多个应用。
        launcher.launchMaximized = primary
        multiTaskLaunchers.append(launcher)
        withAnimation { multiTaskLaunching = app.title }
        // 和 LiveContainer 一样：点「在新窗口打开」的那一刻就把图标挂到快捷栏，
        // 启动中显示占位（半透明 + 转圈），成功绑定真实进程，失败移除。
        SLMultitaskDock.shared.addPending(id: app.id, name: app.title, icon: ContainerIconStore.data(for: app))
        // Swift 会把 ObjC 的 launchGuestAtBundlePath:containerPath:completion:
        // 按 omit-needless-words 规则导入成 launchGuest(atBundlePath:...)
        launcher.launchGuest(atBundlePath: bundle.path,
                             containerPath: data.path) { pid, error in
            // 两条启动链路都可能十几秒不回调；completion 一到先撤掉"正在打开"，
            // 再由下面分别弹错误或成功提示，避免提示一直挂着。
            withAnimation { multiTaskLaunching = nil }
            if let error {
                let detail = error.localizedDescription
                SLMultitaskDock.shared.remove(id: app.id)
                presentError("多任务启动失败：\(detail)")
                // 记进应用内日志：launchd 的拒绝原因只在 cancellationBlock 里，
                // 之前只 NSLog 到系统日志，用户和排查都看不到。
                LogStore.shared.containerError("多任务启动失败（\(app.title)）：\(detail)")
                multiTaskLaunchers.removeAll { $0 === launcher }
            } else {
                do {
                    try MultiTaskRegistry.shared.register(bundleID: app.id, name: app.title, pid: pid)
                    // 启动成功：把占位图标绑定到真实进程，点它可把窗口重新提到前面。
                    SLMultitaskDock.shared.bind(id: app.id, launcher: launcher)
                    LogStore.shared.info("多任务：\(app.title) 已在独立进程启动 pid=\(pid)")
                    withAnimation { toast = "\(app.title) 已在新窗口启动（PID \(pid)）" }
                } catch {
                    // 登记失败（已达上限）：刚起的这个进程没人管了，立刻收掉
                    SLMultitaskDock.shared.remove(id: app.id)
                    kill(pid, SIGKILL)
                    presentError(error.localizedDescription)
                }
            }
        }
        return .started
    }

    /// 长按菜单的「在新窗口打开」：锁定的应用同样要先验证。
    private func openInNewWindowFromMenu(_ app: ContainerApp) {
        Task {
            if app.locked == true {
                guard await authenticate(reason: "验证以打开 \(app.title)") else {
                    withAnimation { toast = "已取消验证，未打开 \(app.title)" }
                    return
                }
            }
            await manager.prepareTweaksForLaunch(app)
            openInNewWindow(app)
        }
    }

    /// 「显示 / 收起隐藏应用」。展开前需要验证，避免别人拿手机就能看到隐藏内容。
    private func toggleHiddenReveal() async {
        if revealHidden {
            withAnimation { revealHidden = false }
            return
        }
        guard await authenticate(reason: "验证以显示隐藏的应用") else {
            withAnimation { toast = "已取消验证" }
            return
        }
        withAnimation { revealHidden = true }
    }

    /// 设备密码 / 生物识别验证。
    /// 设备没有设置密码或硬件不支持时直接放行：此时验证本身无法完成，
    /// 强行拦下只会把用户永久锁在自己的应用外。
    private func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return true
        }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
                DispatchQueue.main.async {
                    continuation.resume(returning: success)
                }
            }
        }
    }

    private func beginRename(_ app: ContainerApp) {
        // 左滑按钮触发时列表还在收尾，立即弹输入框会被手势吞掉；延后一帧即可。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            renameText = app.title
            renameApp = app
        }
    }

    private func presentDelete(_ app: ContainerApp) {
        // swipe 按钮点下时列表还在收尾，立即切换 presentation 会被系统合并进同一帧，
        // 弹窗虽然出现但 hitTest 仍指向列表。只延后一帧（~16ms）即可，
        // 之前的 0.25s 是拍脑袋定的，点下去明显"卡一下"才弹，观感很慢。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            confirmDelete = app
        }
    }

    private func cancelDelete() {
        confirmDelete = nil
    }

    private func dismissDelete(removing app: ContainerApp) {
        confirmDelete = nil
        // 先让弹窗退场，再驱动行删除：两步同时在一次布局里发生最容易出现残影
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            // 删除走后台任务，缓存统计必须等目录删完再做，否则卸载后
            // 「容器应用副本」还会显示旧体积。
            let model = self.model
            manager.remove(app) {
                model.refreshCacheSize()
            }
        }
    }

    /// 处理 sltool://launch?bundle=…（桌面图标 / 快捷指令用）
    private func consumePendingLaunch() async {
        guard let bundle = model.pendingLaunchBundle, !bundle.isEmpty else { return }
        model.pendingLaunchBundle = nil
        guard let app = manager.apps.first(where: { $0.bundleIdentifier == bundle }) else {
            presentError("容器里没有 \(bundle)，请先导入对应的 IPA")
            return
        }
        await launch(app)
    }

    private func prepareCertificate() async {
        preparingCertificate = true
        defer { preparingCertificate = false }
        // 直接把真实失败原因抛给界面：1100（令牌过期）、证书名额满、团队不符
        // 是三种完全不同的处理方式，统一成「请检查网络」等于什么都没说。
        if let reason = await model.ensureCertificateForContainer() {
            presentError(reason)
        } else {
            error = nil
            withAnimation { toast = "签名证书已就绪" }
        }
    }

    /// 用容器证书重签并覆盖安装 SLtool 本体 —— 让宿主与 guest 天生同一张证书。
    /// 这是 SideStore 对自身做的事：它安装的所有 App（包括它自己）都由它管理的那张证书签。
    private func alignIdentity() async {
        aligning = true
        defer { aligning = false }
        do {
            try await model.alignHostSigningIdentity()
            withAnimation {
                toast = "已重装，完全退出 SLtool 后重新打开再运行"
                error = nil
            }
        } catch {
            presentError(error.localizedDescription)
        }
    }

    private func launch(_ app: ContainerApp) async {
        // 身份不一致：经典启动会被内核 cs_invalid_page() 无信号杀掉，不能硬试。
        // 但如果包已经容器化、安装包也带多窗口组件，独立窗口走 JITLess、不校验宿主
        // 身份，照样能跑 —— 直接帮用户切过去，而不是把「启动」灰掉让他自己找长按菜单。
        if launchBlocked {
            if LiveProcessLauncher.isAvailable(), manager.windowLaunchBlocker(for: app) == nil {
                await manager.prepareTweaksForLaunch(app)
                switch openInNewWindow(app, primary: true) {
                case .started, .blocked:
                    // .blocked 是「已达上限/正在拉起」，openInNewWindow 内部已给出 toast
                    return
                case .fallback:
                    // 拉起中途发现条件不满足（如包状态在点击瞬间变了），退回对齐引导
                    showAlignPrompt = true
                    return
                }
            } else {
                // 连独立窗口都起不来（未容器化 / 无 appex），摆出修复入口
                showAlignPrompt = true
            }
            return
        }
        await performLaunch(app)
    }

    private func performLaunch(_ app: ContainerApp) async {
        // 应用锁：验证不过就不进入应用，也不留任何半启动状态。
        if app.locked == true {
            guard await authenticate(reason: "验证以打开 \(app.title)") else {
                withAnimation { toast = "已取消验证，未打开 \(app.title)" }
                return
            }
        }
        launching = app.id
        lastFailureApp = app
        // 新一轮启动：丢掉上一次的诊断文件，免得分享出来的是旧现场
        diagnosticURL = nil
        defer { launching = nil }
        // 按应用/全局设置选启动方式。只有明确「可以回退」时才走经典启动；
        // 已有窗口正在拉起或已达上限时直接返回，避免经典启动把窗口一起结束。
        if (app.launchMode ?? model.settings.launchMode) == .window {
            // 独立窗口不经过 manager.launch，插件签名检查要在这里补上。
            // 跨容器映射由 jitless_hook_mmap 复制到本地可执行目录兜底，插件在 appex 里也能加载。
            await manager.prepareTweaksForLaunch(app)
            switch openInNewWindow(app, primary: true) {
            case .started, .blocked:
                return
            case .fallback:
                break
            }
        }
        do {
            // 首次运行需要 dylibify + 用证书重签，可能要几秒
            try await manager.launch(app)
            error = nil
            // 正常路径下进程紧接着会被重启进 guest，这句只是过渡提示。
            // 系统拒绝重启时会通过通知把真实错误补上来。
            toast = "正在进入 \(app.title)…"
        } catch {
            presentError(error.localizedDescription)
        }
    }

    /// 选完文件先探一下：撞上已有的 bundle id 就先问「覆盖 / 再存一份」，
    /// 而不是像以前那样直接删掉旧目录 —— 那等于静默覆盖，用户的登录态也会一起没。
    private func prepareImport(_ url: URL) async {
        do {
            let meta = try await Task.detached(priority: .userInitiated) {
                try ContainerManager.probe(url: url)
            }.value
            if let existing = manager.existingApp(bundleIdentifier: meta.bundleIdentifier) {
                // UIDocumentPicker 的关闭动画还在跑时立刻弹窗，弹窗会被压在模态层下面，
                // 看起来是"按钮点了没反应"。等退场结束再弹。
                try? await Task.sleep(nanoseconds: 400_000_000)
                duplicateImport = DuplicateImport(url: url,
                                                  name: meta.name,
                                                  version: meta.version,
                                                  existing: existing)
                return
            }
        } catch {
            // 读不出元信息（包损坏 / 结构不标准）就直接走导入，让真实错误在那一步暴露
            LogStore.shared.warn("读取 IPA 信息失败：\(error.localizedDescription)")
        }
        await importApp(url, policy: .overwrite)
    }

    private func importApp(_ url: URL,
                           policy: ContainerImportPolicy = .overwrite,
                           target: ContainerApp? = nil,
                           bundleIdentifier: String? = nil) async {
        do {
            let record = try await manager.importApp(from: url,
                                                     policy: policy,
                                                     target: target,
                                                     bundleIdentifier: bundleIdentifier)
            error = nil
            model.refreshCacheSize()
            LogStore.shared.info("容器已导入 \(record.name)")
            let notes = manager.lastPreflightWarnings.isEmpty
                ? ""
                : " · 预检：\(manager.lastPreflightWarnings.joined(separator: " "))"
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                toast = (policy == .keepBoth ? "已新建副本 \(record.name)" : "已导入 \(record.name)") + notes
            }

            // 导入就顺手把闭环检查做完，而不是等用户点运行才知道跑不起来：
            //   1. 没有证书 → 现在补（登录后自动签发）；
            //   2. 有证书但和宿主不是同一张 → 立刻引导「重签自身」对齐。
            if availableCertificate == nil, model.signedIn {
                await model.ensureCertificateForContainer()
            }
            ContainerSigner.invalidateHostIdentityMatch()
            if launchBlocked {
                // 导入面板还在退场，立刻再弹 sheet 会被系统丢掉
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    showAlignPrompt = true
                }
            }

            // dylibify + 全包重签已在 ContainerManager.importApp 内、导入进度条的最后
            // 20% 同步完成（对齐 LiveContainer 的导入流程）。这里不再做脱离的后台预热：
            // 那种做法没有进度反馈，还会和用户点"启动"抢同一把锁，表现为"点启动转几秒"。
        } catch {
            presentError(error.localizedDescription)
        }
    }
}
