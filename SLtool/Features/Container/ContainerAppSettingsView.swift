import SwiftUI
import UIKit

/// 单个容器应用的信息与操作页（相当于 LiveContainer 菜单里的「设置」）。
struct ContainerAppSettingsView: View {
    let app: ContainerApp

    @ObservedObject private var manager = ContainerManager.shared
    @ObservedObject private var model = AppModel.shared
    @Environment(\.dismiss) private var dismiss

    @State private var toast: String?
    @State private var showDataBrowser = false
    /// 清空数据 / 卸载共用一个确认面板
    @State private var confirmAction: DestructiveAction?
    @State private var showModules = false
    @State private var enabledModulesCount = 0
    @State private var noTweaks = false
    @State private var useLCBundleId = false
    /// 这个应用的启动方式；nil = 跟随全局设置
    @State private var launchMode: ContainerLaunchMode?
    /// 启动前是否尝试给宿主启用 JIT（仅经典启动）
    @State private var launchWithJIT = false
    /// 运行兼容性开关（均写在 LCAppInfo.plist）
    @State private var fixFilePicker = false
    @State private var fixLocalNotification = false
    @State private var spoofSDK: UInt32 = 0
    @State private var language: String?
    /// 方向锁定：0 = 跟随应用，1 = 横屏，2 = 竖屏
    @State private var orientationLock = 0
    /// 隐私
    @State private var locked = false
    @State private var hidden = false
    /// 高级
    @State private var hideTrace = false
    @State private var error: String?

    /// 可选的 SDK 伪装版本（dyld 编码：major << 16 | minor << 8）
    private struct SDKOption: Identifiable {
        let id: UInt32
        let name: String
    }

    private struct LanguageOption: Identifiable {
        let code: String
        let name: String
        var id: String { code }
    }

    private static let sdkOptions: [SDKOption] = [
        SDKOption(id: 0, name: "不伪装"),
        SDKOption(id: 0x00110000, name: "iOS 17.0"),
        SDKOption(id: 0x00120000, name: "iOS 18.0"),
        SDKOption(id: 0x001A0000, name: "iOS 26.0")
    ]

    /// 常用的应用语言（写入 LCSelectedLanguage）
    private static let languages: [LanguageOption] = [
        LanguageOption(code: "zh-Hans", name: "简体中文"),
        LanguageOption(code: "zh-Hant", name: "繁体中文"),
        LanguageOption(code: "en", name: "English"),
        LanguageOption(code: "ja", name: "日本語"),
        LanguageOption(code: "ko", name: "한국어"),
        LanguageOption(code: "fr", name: "Français"),
        LanguageOption(code: "de", name: "Deutsch"),
        LanguageOption(code: "es", name: "Español"),
        LanguageOption(code: "pt-BR", name: "Português (Brasil)"),
        LanguageOption(code: "ru", name: "Русский"),
        LanguageOption(code: "ar", name: "العربية"),
        LanguageOption(code: "th", name: "ไทย"),
        LanguageOption(code: "vi", name: "Tiếng Việt"),
        LanguageOption(code: "it", name: "Italiano")
    ]

    private enum DestructiveAction: String, Identifiable {
        case clearData
        case uninstall
        var id: String { rawValue }
    }

    private var identity: (matched: Bool, source: String)? {
        ContainerSigner.hostIdentityMatch(account: model.account)
    }

    private var keychainGroupText: String {
        let group = AppTweakStore.keychainGroupId(for: app)
        return group > 0 ? "group \(group)" : "未分配"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        SLAppIcon(image: ContainerIconStore.image(for: app), size: 52)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.title)
                                .font(.system(size: 16, weight: .semibold))
                                .lineLimit(1)
                            Text("\(app.version)（\(app.buildVersion)）")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section("应用信息") {
                    if app.displayName?.isEmpty == false {
                        infoRow("原始名称", app.name)
                    }
                    infoRow("标识", app.bundleIdentifier, mono: true)
                    infoRow("可执行文件", app.executable.isEmpty ? "—" : app.executable, mono: true)
                    infoRow("占用空间", app.sizeText)
                    infoRow("导入时间", Self.dateText(app.importedAt))
                    infoRow("上次打开", app.lastOpenedAt.map(Self.dateText) ?? "还没有打开过")
                    infoRow("打开次数", "\(app.openCount ?? 0)")
                    infoRow("钥匙串组", keychainGroupText)
                }

                Section {
                    if let uuid = app.dataUUID, !uuid.isEmpty {
                        infoRow("数据容器", uuid.uppercased(), mono: true)
                    } else {
                        infoRow("数据容器", "首次启动后创建")
                    }
                    Button {
                        copy(manager.containerDirectory(for: app).path, hint: "应用目录路径已复制")
                    } label: {
                        Label("复制应用目录路径", systemImage: "doc.on.doc")
                    }
                    Button {
                        if let dir = manager.dataDirectory(for: app) {
                            copy(dir.path, hint: "数据目录路径已复制")
                        }
                    } label: {
                        Label("复制数据目录路径", systemImage: "folder.badge.gearshape")
                    }
                    .disabled(app.dataUUID?.isEmpty ?? true)
                } header: {
                    Text("目录")
                } footer: {
                    Text("应用包与 guest 数据都放在 SLtool 沙盒的 Documents 下，可用「文件」App 直接访问。")
                }

                Section {
                    Button {
                        showModules = true
                    } label: {
                        HStack(spacing: 12) {
                            SLIcon.image("puzzlepiece.extension.fill")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(SLTheme.accent)
                                .frame(width: 30, height: 30)
                                .background(SLTheme.accent.opacity(0.12),
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("注入插件")
                                    .font(.system(size: 14, weight: .medium))
                                Text(enabledModulesCount == 0
                                     ? "选择只对 \(app.title) 生效的插件"
                                     : "已启用 \(enabledModulesCount) 个插件")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 6)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.secondary.opacity(0.4))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("插件")
                } footer: {
                    Text("这里勾选的插件只对当前应用生效，不影响其它容器应用。")
                }

                Section {
                    Toggle(isOn: Binding(get: { noTweaks },
                                         set: { value in
                                             noTweaks = value
                                             if !AppTweakStore.setNoTweaks(value, for: app) {
                                                 error = "无法写入这个应用的 LCAppInfo.plist"
                                             }
                                         })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("无插件启动")
                                .font(.system(size: 14, weight: .medium))
                            Text("启动时完全跳过插件加载器，也不删掉已勾选的插件。应用仍崩溃即可排除插件问题；不崩则说明某个插件有副作用。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(SLTheme.accent)
                } header: {
                    Text("故障排查")
                }

                Section {
                    Toggle(isOn: Binding(get: { launchWithJIT },
                                         set: { value in
                        launchWithJIT = value
                        manager.setLaunchWithJIT(value, for: app)
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("带 JIT 启动")
                                .font(.system(size: 14, weight: .medium))
                            Text("启动前尝试给宿主附加调试器。经典启动会重启进程，附加状态不会带过去，因此容器通常仍走 JITLess；此开关不能保证经典 JIT 生效，也不影响独立窗口。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(SLTheme.accent)

                    LabeledContent("上次启动加载方式") {
                        Text(Self.loadModeText(SLContainerRuntime.guestLoadMode()))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }

                    Picker(selection: Binding(get: { orientationLock },
                                              set: { value in
                        if AppTweakStore.setOrientationLock(value, for: app) {
                            orientationLock = value
                            toast = value == 0
                                ? "已关闭方向锁定"
                                : "下次全屏启动锁定为\(value == 1 ? "横屏" : "竖屏")"
                        } else {
                            error = "无法写入这个应用的 LCAppInfo.plist"
                        }
                    })) {
                        Text("跟随应用").tag(0)
                        Text("竖屏").tag(2)
                        Text("横屏").tag(1)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("方向锁定")
                                .font(.system(size: 14, weight: .medium))
                            Text("把应用固定在指定方向，适合横屏游戏或只支持竖屏的应用。仅在 iPhone 的经典（全屏）启动生效，独立窗口跟随宿主方向。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    Text("运行")
                } footer: {
                    Text("部分应用在 iOS 26 的 A15/M2 设备上要求外部工具注入 JIT；SLtool 内置的 JIT 只在经典启动且条件满足时生效，其余情况按 JITLess 运行。")
                }

                Section {
                    Toggle(isOn: Binding(get: { useLCBundleId },
                                         set: { value in
                        if AppTweakStore.setUseLCBundleId(value, for: app) {
                            useLCBundleId = value
                            // Info.plist 变了，旧签名标记作废；下次启动会自动重签
                            if let bundle = manager.appBundleURL(for: app) {
                                ContainerSigner.invalidate(bundleURL: bundle)
                            }
                            toast = value
                                ? "已切换为宿主 Bundle ID，下次启动会重签生效"
                                : "已恢复原始 Bundle ID，下次启动会重签生效"
                        } else {
                            error = "无法改写这个应用的 Info.plist"
                        }
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("使用宿主 Bundle ID")
                                .font(.system(size: 14, weight: .medium))
                            Text("把 guest 的 CFBundleIdentifier 改成 SLtool 的标识，原标识保存在 LCAppInfo。同一应用装了两份、通知或登录互相顶掉时打开它。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(SLTheme.accent)

                    Picker(selection: Binding(get: { launchMode },
                                              set: { value in
                        launchMode = value
                        manager.setLaunchMode(value, for: app)
                    })) {
                        Text("跟随设置（\(model.settings.launchMode.title)）")
                            .tag(nil as ContainerLaunchMode?)
                        ForEach(ContainerLaunchMode.allCases) { mode in
                            Text(mode.title).tag(mode as ContainerLaunchMode?)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("启动方式")
                                .font(.system(size: 14, weight: .medium))
                            Text("独立窗口会另起一个子进程（可切后台保留），内存占用更高；没有完成首次容器化的应用仍会用经典方式启动。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Toggle(isOn: Binding(get: { fixFilePicker },
                                         set: { value in
                        if AppTweakStore.setFixFilePicker(value, for: app) {
                            fixFilePicker = value
                            toast = value ? "已开启文件选择器修复" : "已关闭文件选择器修复"
                        } else {
                            error = "无法写入这个应用的 LCAppInfo.plist"
                        }
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("修复文件选择器")
                                .font(.system(size: 14, weight: .medium))
                            Text("应用里点「选择文件」没反应、或选完读不到时打开。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(SLTheme.accent)

                    Toggle(isOn: Binding(get: { fixLocalNotification },
                                         set: { value in
                        if AppTweakStore.setFixLocalNotification(value, for: app) {
                            fixLocalNotification = value
                            toast = value ? "已开启本地通知修复" : "已关闭本地通知修复"
                        } else {
                            error = "无法写入这个应用的 LCAppInfo.plist"
                        }
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("修复本地通知")
                                .font(.system(size: 14, weight: .medium))
                            Text("应用里的本地通知不弹、或权限申请异常时打开。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(SLTheme.accent)

                    Picker(selection: Binding(get: { spoofSDK },
                                              set: { value in
                        if AppTweakStore.setSpoofSDKVersion(value, for: app) {
                            spoofSDK = value
                            toast = value == 0
                                ? "已关闭 SDK 版本伪装"
                                : "下次启动按 \(Self.sdkName(value)) 的系统库行为运行"
                        } else {
                            error = "无法写入这个应用的 LCAppInfo.plist"
                        }
                    })) {
                        ForEach(Self.sdkOptions) { item in
                            Text(item.name).tag(item.id)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("SDK 版本伪装")
                                .font(.system(size: 14, weight: .medium))
                            Text("让系统库按指定 SDK 版本的行为工作，部分老应用检测系统版本异常时使用。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Picker(selection: Binding(get: { language },
                                              set: { value in
                        if AppTweakStore.setSelectedLanguage(value, for: app) {
                            language = value
                            toast = value == nil ? "已恢复跟随系统语言" : "下次启动使用所选语言"
                        } else {
                            error = "无法写入这个应用的 LCAppInfo.plist"
                        }
                    })) {
                        Text("跟随系统").tag(nil as String?)
                        ForEach(Self.languages) { item in
                            Text(item.name).tag(item.code as String?)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("应用语言")
                                .font(.system(size: 14, weight: .medium))
                            Text("只对当前应用生效，下次启动时应用；不影响系统语言。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    Text("兼容性")
                } footer: {
                    Text("这些开关都写在应用自己的容器配置文件里，修改后下次启动生效。")
                }

                Section {
                    Toggle(isOn: Binding(get: { locked },
                                         set: { value in
                        locked = value
                        if !value { hidden = false }
                        manager.setLocked(value, for: app)
                        toast = value ? "已开启应用锁" : "已关闭应用锁"
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("应用锁")
                                .font(.system(size: 14, weight: .medium))
                            Text("每次启动前要求设备密码或生物识别，验证失败不会进入应用。设备没有设置密码时无法验证，会直接放行。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(SLTheme.accent)

                    Toggle(isOn: Binding(get: { hidden },
                                         set: { value in
                        hidden = value
                        manager.setHidden(value, for: app)
                        toast = value ? "已从列表隐藏" : "已恢复到列表"
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("在列表中隐藏")
                                .font(.system(size: 14, weight: .medium))
                            Text(locked
                                 ? "隐藏后列表默认不显示，需在列表右上角菜单选择「显示隐藏应用」并验证。"
                                 : "开启应用锁后才能隐藏，避免应用被藏起来又不需要验证。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(SLTheme.accent)
                    .disabled(!locked)
                } header: {
                    Text("隐私")
                } footer: {
                    Text("关闭应用锁会自动取消隐藏，应用重新出现在列表中。")
                }

                Section {
                    Toggle(isOn: Binding(get: { hideTrace },
                                         set: { value in
                        if AppTweakStore.setHideContainerTrace(value, for: app) {
                            hideTrace = value
                            toast = value ? "已开启隐藏容器痕迹" : "已关闭隐藏容器痕迹"
                        } else {
                            error = "无法写入这个应用的 LCAppInfo.plist"
                        }
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("隐藏容器痕迹")
                                .font(.system(size: 14, weight: .medium))
                            Text("让应用内部看不到运行环境里的容器特征。个别依赖真实路径或环境检测的应用可能出现异常，遇到问题时关掉即可。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(SLTheme.accent)
                } header: {
                    Text("高级")
                } footer: {
                    Text("下次启动时生效。")
                }

                Section {
                    if let identity {
                        infoRow("容器证书", identity.source)
                        LabeledContent("与宿主一致") {
                            Text(identity.matched ? "是" : "否")
                                .foregroundStyle(identity.matched ? SLTheme.success : SLTheme.danger)
                        }
                    } else {
                        infoRow("容器证书", "宿主没有证书链（ad-hoc），无法比对")
                    }
                    Button {
                        guard let bundle = manager.appBundleURL(for: app) else {
                            error = "找不到应用包，无法重新签名"
                            return
                        }
                        ContainerSigner.invalidate(bundleURL: bundle)
                        toast = "已清除签名缓存，下次启动会重新签名"
                    } label: {
                        Label("强制重新签名", systemImage: "arrow.triangle.2.circlepath")
                    }
                } header: {
                    Text("签名")
                } footer: {
                    Text("修改应用包或签名异常时，用它清掉签名缓存；下次启动会自动重新签名，首次会慢一些。")
                }

                Section {
                    Button {
                        showDataBrowser = true
                    } label: {
                        Label("打开数据文件夹", systemImage: "folder")
                    }
                    Button {
                        copy(launchURL(for: app).absoluteString, hint: "启动链接已复制")
                    } label: {
                        Label("复制启动链接", systemImage: "link")
                    }
                }

                Section {
                    Button(role: .destructive) {
                        confirmAction = .clearData
                    } label: {
                        Label("清空应用数据", systemImage: "trash.slash")
                    }
                    Button(role: .destructive) {
                        confirmAction = .uninstall
                    } label: {
                        Label("从容器卸载", systemImage: "trash")
                    }
                } footer: {
                    Text("清空数据只删这个应用的数据容器，应用包保留；卸载会把应用包一起删掉。都不会影响已经装到桌面的同名应用。")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("应用设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showModules) {
                SLModulesView(app: app)
            }
            .sheet(isPresented: $showDataBrowser) {
                ContainerDataBrowserView(app: app)
            }
            .onAppear {
                enabledModulesCount = AppTweakStore.enabledModuleNames(for: app).count
                noTweaks = AppTweakStore.isNoTweaks(for: app)
                useLCBundleId = AppTweakStore.usesLCBundleId(for: app)
                launchMode = manager.apps.first(where: { $0.id == app.id })?.launchMode
                launchWithJIT = manager.apps.first(where: { $0.id == app.id })?.launchWithJIT == true
                fixFilePicker = AppTweakStore.fixesFilePicker(for: app)
                fixLocalNotification = AppTweakStore.fixesLocalNotification(for: app)
                spoofSDK = AppTweakStore.spoofSDKVersion(for: app)
                language = AppTweakStore.selectedLanguage(for: app)
                orientationLock = AppTweakStore.orientationLock(for: app)
                hideTrace = AppTweakStore.hidesContainerTrace(for: app)
                let current = manager.apps.first(where: { $0.id == app.id })
                locked = current?.locked == true
                hidden = current?.hidden == true
            }
            // 原生 confirmationDialog 在 iOS 26 会锚定到表单/视图边缘，
            // 看起来离点按位置很远。这里统一换成应用自己的居中玻璃确认面板。
            .fullScreenCover(item: $confirmAction) { action in
                ZStack {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { confirmAction = nil }
                    switch action {
                    case .clearData:
                        SLConfirmDialog(title: "清空 \(app.title) 的数据？",
                                        message: "登录状态、聊天记录、缓存都会被删掉，应用包本身保留。",
                                        confirmTitle: "清空",
                                        confirmRole: .destructive) {
                            confirmAction = nil
                            // 删除在后台跑，这里必须异步等结果，否则界面会冻住十几秒
                            Task {
                                do {
                                    try await manager.clearApplicationData(app)
                                    withAnimation { toast = "数据已清空" }
                                } catch {
                                    self.error = error.localizedDescription
                                }
                            }
                        } onCancel: {
                            confirmAction = nil
                        }
                    case .uninstall:
                        SLConfirmDialog(title: "从容器卸载 \(app.title)？",
                                        message: "只删除本机容器里的副本，不影响已安装到桌面的应用。",
                                        confirmTitle: "卸载",
                                        confirmRole: .destructive) {
                            confirmAction = nil
                            manager.remove(app)
                            // 先让确认面板收起，再关本页；两个 presentation 同时关时
                            // dismiss() 会命中最上层的 panel，页面会留在原地。
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 250_000_000)
                                dismiss()
                            }
                        } onCancel: {
                            confirmAction = nil
                        }
                    }
                }
                .presentationBackground(.clear)
            }
            .overlay(alignment: .top) {
                if let toast {
                    SLToast(text: toast, style: .success)
                        .padding(.top, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .task(id: toast) {
                            try? await Task.sleep(nanoseconds: 1_800_000_000)
                            withAnimation { self.toast = nil }
                        }
                }
            }
            .alert("操作失败", isPresented: Binding(get: { error != nil },
                                                    set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) { error = nil }
            } message: {
                Text(error ?? "")
            }
        }
    }

    private func launchURL(for app: ContainerApp) -> URL {
        var components = URLComponents()
        components.scheme = "sltool"
        components.host = "launch"
        components.queryItems = [URLQueryItem(name: "bundle", value: app.bundleIdentifier)]
        return components.url ?? URL(string: "sltool://launch")!
    }

    private func infoRow(_ title: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.system(size: 13))
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: mono ? 11 : 13, design: mono ? .monospaced : .default))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(3)
                .textSelection(.enabled)
        }
    }

    private func copy(_ text: String, hint: String) {
        UIPasteboard.general.string = text
        withAnimation { toast = hint }
    }

    static func loadModeText(_ mode: Int) -> String {
        switch mode {
        case 0: return "JIT（纯 dyld）"
        case 1: return "JITLess（钩子）"
        case 2: return "JITLess（钩子 + fcntl）"
        default: return "未知（\(mode)）"
        }
    }

    static func sdkName(_ value: UInt32) -> String {
        sdkOptions.first(where: { $0.id == value })?.name ?? "\(value >> 16).0"
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

/// 「添加到主屏幕」引导：iOS 不允许 App 自己往桌面放图标，
/// 但可以用「快捷指令 + 启动链接」做到等价效果，这里把三步讲清楚并复制链接。
struct AddToHomeScreenSheet: View {
    let app: ContainerApp

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var launchLink: String {
        var components = URLComponents()
        components.scheme = "sltool"
        components.host = "launch"
        components.queryItems = [URLQueryItem(name: "bundle", value: app.bundleIdentifier)]
        return components.url?.absoluteString ?? "sltool://launch"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        SLAppIcon(image: ContainerIconStore.image(for: app), size: 52)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.title).font(.system(size: 16, weight: .semibold))
                            Text("用快捷指令做一个桌面图标").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        step(1, "复制下面的启动链接")
                        Text(launchLink)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        Button {
                            UIPasteboard.general.string = launchLink
                            withAnimation { copied = true }
                        } label: {
                            Label(copied ? "已复制" : "复制链接", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        step(2, "打开「快捷指令」→ 新建快捷指令 → 添加动作「打开 URL」，粘贴上面的链接")
                        step(3, "点快捷指令详情 →「添加到主屏幕」，图标和名字自己起")
                    }

                    Button {
                        if let url = URL(string: "shortcuts://") {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("打开快捷指令", systemImage: "arrow.up.forward.app")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .foregroundStyle(.white)
                            .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Text("做好的图标点一下会直接打开 SLtool 并启动 \(app.title)，效果和容器内的启动一致。")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .padding(18)
            }
            .background(SLTheme.background)
            .navigationTitle("添加到主屏幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func step(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text("\(index)")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(SLTheme.accent, in: Circle())
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
