import SwiftUI

enum RootTab: String, CaseIterable, Identifiable {
    case apps, container, store, tools, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apps: return "应用"
        case .container: return "App"
        case .store: return "商店"
        case .tools: return "工具"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .apps: return "square.stack.3d.up.fill"
        case .container: return "shippingbox.fill"
        case .store: return "bag.fill"
        case .tools: return "wrench.and.screwdriver.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var theme: AppTheme
    @Environment(\.scenePhase) private var scenePhase
    /// 当前系统实际生效的配色方案（已含 preferredColorScheme 的强制结果），
    /// 用于回填 theme.isDark，让 AppTheme 的深浅派生色（卡片/文字/分隔线）跟随外观模式。
    @Environment(\.colorScheme) private var colorScheme
    /// 记住上次停留的页签。容器启动必然会让进程重启一次，若不记住，
    /// 用户点完「运行」再回来会莫名其妙落在「应用」页 —— 看起来就像
    /// 「点启动之后被跳转到了另一个页面」。
    @AppStorage("root.tab") private var tabRaw: String = RootTab.apps.rawValue
    @State private var tab: RootTab = .apps

    var body: some View {
        TabView(selection: $tab) {
            Tab(RootTab.apps.title, systemImage: RootTab.apps.icon, value: .apps) {
                MyAppsView()
            }
            Tab(RootTab.container.title, systemImage: RootTab.container.icon, value: .container) {
                ContainerView()
            }
            Tab(RootTab.store.title, systemImage: RootTab.store.icon, value: .store) {
                StoreHomeView()
            }
            Tab(RootTab.tools.title, systemImage: RootTab.tools.icon, value: .tools) {
                ToolsView()
            }
            Tab(RootTab.settings.title, systemImage: RootTab.settings.icon, value: .settings) {
                SettingsView()
            }
        }
        // 读 theme.accent 建立依赖，主题变化时 RootView.body 重求值：
        // 各 tab 根视图（MyApps/Container/StoreHome/Tools/Settings）都已订阅 theme、
        // 并在 body 里读 theme.accent，主题一变它们会就地重绘，无需重建整棵树。
        // 这里刻意不加 .id(theme.revision)：那样会在改色时销毁并重建 TabView，
        // 导致所有页签的 NavigationStack 导航栈被清空——在设置页选底色会弹回设置首页、
        // 沙盒页停留时改色会弹回工具页。局部订阅已能保证实时生效，不必牺牲导航状态。
        .tint(theme.accent)
        .onAppear {
            // 回填当前实际深浅（外观 auto 时随系统，light/dark 时为强制值）。
            theme.syncIsDark(colorScheme == .dark)
            // 恢复上次页签（进程被容器启动重启过也一样），再处理启动失败
            tab = RootTab(rawValue: tabRaw) ?? .apps
        }
        .onChange(of: colorScheme) { _, new in
            // 系统深浅变化（含外观切换触发的 preferredColorScheme）时同步给主题。
            theme.syncIsDark(new == .dark)
        }
        .onChange(of: tab) { _, newValue in
            tabRaw = newValue.rawValue
        }
        .overlay(alignment: .top) {
            if let banner = model.banner {
                SLToast(text: banner)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    // 用 task(id:) 而不是 onChange：banner 可能在视图出现之前就被赋值
                    // （例如冷启动 load() 里的「已续签」提示），onChange 收不到那次变化，
                    // 提示就会一直挂在顶部不消失。
                    .task(id: banner) {
                        try? await Task.sleep(nanoseconds: 2_600_000_000)
                        withAnimation(.easeInOut(duration: 0.2)) { model.banner = nil }
                    }
            }
        }
        .onAppear {
            // guest 启动失败后进程被系统重拉，默认落在「应用」页。
            // 检测到失败标记就自动切回「容器」页，让 ContainerView 显示 LiveContainer 返回的具体错误。
            if SLContainerRuntime.guestLaunchDidFail() {
                tab = .container
            }
            // 冷启动也检查一次：身份不一致就自动对齐，描述文件快到期就自动续签。
            // 「跟 SideStore 一样」靠的就是这里 + 下面的回到前台。
            model.autoMaintainSigning(force: true)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                model.autoMaintainSigning()
            case .background:
                // 记录「宿主自己切过后台」。用户从多任务里划掉宿主时 guest 会一起被杀，
                // 下次启动不能把它当成 amfid 强杀误报，也不能因此升级加载策略。
                slHostSessionMarkBackgrounded()
                // Wi-Fi 共享退到后台即关闭（App 内切页签不触发，共享继续）。
                // 常驻根视图统一处理：离开共享页后这里仍能收到 scenePhase。
                SLWiFiServer.shared.stop()
            default:
                break
            }
        }
        .overlay { autoMaintainOverlay }
        .overlay { signingMismatchNoticeOverlay }
        .onOpenURL { url in
            if url.isFileURL {
                model.pendingImportURL = url
                return
            }
            // sltool://launch?bundle=<bundleID>：桌面图标 / 快捷指令用来一键启动容器应用
            guard url.scheme == "sltool", url.host == "launch" else { return }
            let bundle = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name == "bundle" })?
                .value
            guard let bundle, !bundle.isEmpty else { return }
            model.pendingLaunchBundle = bundle
            tab = .container
        }
        .animation(.easeInOut(duration: 0.2), value: model.banner)
    }

    /// 自动续签时会重装自身，装完进程可能被杀掉重开。
    /// 给一个明确的遮罩，别让用户以为「点开就白屏」。
    @ViewBuilder
    private var autoMaintainOverlay: some View {
        if let note = model.selfRenewNote {
            ZStack {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(SLTheme.accent)
                        Text("正在续签自身")
                            .font(.system(size: 15, weight: .semibold))
                    }

                    Text(note)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("这是覆盖安装自身，请保持 SLtool 在前台。完成后会自动重开，容器里已导入的应用不会丢。")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(18)
                .frame(maxWidth: 340, alignment: .leading)
                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
            }
            .transition(.opacity)
        }
    }

    /// 签名身份不一致时的告知弹窗。
    /// 不自动重签/覆盖安装（那要开 LocalDevVPN 隧道、耗时长），只告诉用户问题与解决路径：
    /// 手动「续签自身」会用当前证书重装 SLtool，顺带把宿主和容器对齐到同一张证书。
    @ViewBuilder
    private var signingMismatchNoticeOverlay: some View {
        if model.signingMismatchNotice {
            ZStack {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("签名身份不一致")
                            .font(.system(size: 15, weight: .semibold))
                    }

                    Text("SLtool 本体和容器应用不是同一张证书签的，经典启动会被系统拦截。已容器化的应用仍可点「窗口启动」正常运行。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("想彻底修复：连接 LocalDevVPN 隧道后，到「应用 → 续签自身」续签一次，用同一张证书重装 SLtool，两边对齐后所有启动方式都可用。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            model.dismissSigningMismatchNotice()
                        }
                    } label: {
                        Text("知道了")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(SLTheme.accent)
                    .padding(.top, 2)
                }
                .padding(18)
                .frame(maxWidth: 340, alignment: .leading)
                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
            }
            .transition(.opacity)
        }
    }

}