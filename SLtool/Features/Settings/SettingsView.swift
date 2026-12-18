import SwiftUI
import SideSign

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    /// 订阅主题以驱动重绘（static SLTheme 不构成 SwiftUI 依赖）。
    @EnvironmentObject private var theme: AppTheme
    /// 「账号」标题右侧的添加账号按钮：直接拉起登录，登录后自动存入保险库。
    @State private var showSignIn = false
    /// 沙盒访问日志弹窗：状态放在稳定的根视图，避免 List cell 重建导致弹出后自动关闭。
    @State private var showSandboxLog = false

    var body: some View {
        NavigationStack {
            List {
                accountSection
                themeSection
                connectionSection
                installSection
                containerSection
                maintenanceSection
                sharedCapabilitiesSection
                sandboxHealthSection
                aboutSection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .slPageBackground()
            .tint(theme.accent)
            .navigationTitle("设置")
            .sheet(isPresented: $showSignIn) { SignInView() }
            .sheet(isPresented: $showSandboxLog) { SandboxAccessLogView() }
            .sandboxHealthHosting(SandboxHealthStore.shared)
            .task {
                await SandboxHealthStore.shared.loadIfNeeded()
            }
        }
    }

    /// 账号只保留一张卡片：点击直接进「账号与授权」。
    /// 登录 / 添加账号 / 切换团队 / 退出登录都在那一页完成，设置页不再平铺这些按钮。
    private var accountSection: some View {
        Section {
            NavigationLink {
                AccountCenterView()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(SLTheme.accent)
                        .frame(width: 30, height: 30)
                        .background(SLTheme.accent.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.account?.displayName ?? "未登录")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                        Text(model.account?.account.appleID ?? "登录后才能安装与刷新应用")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 6)

                    if model.account != nil {
                        Text(model.sessionCheck.text)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(sessionColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(sessionColor.opacity(0.14), in: Capsule())
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            HStack {
                Text("账号")
                Spacer(minLength: 8)
                Button {
                    showSignIn = true
                } label: {
                    Image(systemName: "person.crop.circle.badge.plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SLTheme.accent)
                        .frame(width: 26, height: 26)
                        .background(SLTheme.accent.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 软件主题：归入「外观设置」分类，全局强调色 / 底色 / 图片背景 / 应用图标一处设置全局生效。
    private var themeSection: some View {
        Section("外观设置") {
            NavigationLink {
                ThemeSettingsView()
            } label: {
                SLRow(icon: "paintbrush.fill",
                      tint: theme.accent,
                      title: "软件主题",
                      subtitle: "强调色、底色、图片背景与应用图标（全局生效）")
            }
        }
    }

    /// 设备、配对、Anisette 与隧道都属于「连设备 / 连 Apple」这条链路，放在同一组。
    private var connectionSection: some View {
        Section("设备与连接") {
            Button {
                Task { await model.connectDevice() }
            } label: {
                SLRow(icon: "iphone.gen3",
                      tint: theme.accent,
                      title: "设备连接",
                      subtitle: model.deviceState.text,
                      value: model.deviceUDID.map { String($0.prefix(8)) })
            }
            .buttonStyle(.plain)

            NavigationLink {
                PairingView()
            } label: {
                SLRow(icon: "doc.text.fill",
                      tint: theme.accent,
                      title: "配对文件",
                      subtitle: model.pairing == nil
                          ? "未导入 · 安装/刷新前必须导入"
                          : "已导入 · \(model.pairing?.summary ?? "")")
            }

            NavigationLink {
                AnisetteServersView()
            } label: {
                SLRow(icon: "server.rack",
                      title: "Anisette 服务器",
                      subtitle: anisetteText)
            }

            NavigationLink {
                AdvancedView()
            } label: {
                SLRow(icon: "gearshape.2.fill",
                      title: "连接与高级",
                      subtitle: "隧道、DDI 镜像与连接诊断")
            }
        }
    }

    private var installSection: some View {
        Section("安装") {
            // 证书只有一个身份：创建/导出、对齐容器、自动续签都在同一页完成。
            // 之前分成「签名证书」和「容器签名证书」两页，信息重复且用户分不清去哪改。
            NavigationLink {
                CertificateView()
            } label: {
                // 图标统一跟随主题色，不因「是否已导入证书」而变淡——状态信息交给副标题表达。
                SLRow(icon: "checkmark.seal.fill",
                      tint: theme.accent,
                      title: "证书与容器",
                      subtitle: "创建、导出与身份对齐")
            }

            // 商店安装方式已移到「商店设置」（商店页右上角齿轮），与下载偏好放一起。

            // 快捷指令「续签全部应用」只换描述文件，按剩余天数决定给谁续。
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("快捷指令续签提前天数")
                        .font(.system(size: 14, weight: .medium))
                    Text("剩余天数不超过该值才续签；留空表示每次执行都续签")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                TextField("不限", text: shortcutDaysBinding)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 54)
                Text("天")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    /// 天数输入：空串 = -1（不限制）。只接受数字，避免输入过程把值清成非法状态。
    private var shortcutDaysBinding: Binding<String> {
        Binding(get: {
            let value = model.settings.shortcutRenewDays
            return value >= 0 ? String(value) : ""
        }, set: { text in
            let digits = text.filter(\.isNumber)
            model.settings.shortcutRenewDays = digits.isEmpty
                ? -1
                : min(365, max(0, Int(digits) ?? 0))
            model.saveSettings()
        })
    }

    private var sessionColor: Color {
        switch model.sessionCheck {
        case .valid: return SLTheme.success
        case .invalid: return SLTheme.danger
        case .checking: return SLTheme.warning
        case .unknown: return .secondary
        }
    }

    private var anisetteText: String {
        if model.settings.pinnedAnisetteServer.isEmpty {
            if let last = AnisetteService.shared.lastServer, let host = URL(string: last)?.host {
                return "自动选择 · 最近 \(host)"
            }
            return "自动选择"
        }
        return "已固定 · \(URL(string: model.settings.pinnedAnisetteServer)?.host ?? model.settings.pinnedAnisetteServer)"
    }

    /// 容器相关的功能单独成组。
    /// 插件（dylib 注入）本质是"往容器里塞东西"，和登录、安装、设备不是一类，
    /// 放在"其他"里用户根本找不到。
    private var containerSection: some View {
        Section {
            // 插件是容器组最常用的入口，放最前面。
            NavigationLink {
                SLModulesView()
            } label: {
                SLRow(icon: "puzzlepiece.extension.fill",
                      title: "插件",
                      subtitle: "导入 dylib / framework，注入所有容器应用")
            }

            Toggle(isOn: binding(\.multiTaskEnabled)) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("多窗口")
                        .font(.system(size: 14, weight: .medium))
                    Text("为同一个应用另起一个独立进程并行运行。每个窗口都会常驻一份完整运行时（内存 200MB 起），切后台只是挂起、不会退出，不用时建议关闭。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
            .tint(SLTheme.accent)

            // 单应用的启动方式可以在应用设置页单独覆盖。
            VStack(alignment: .leading, spacing: 8) {
                Text("默认启动方式")
                    .font(.system(size: 14, weight: .medium))
                Picker("默认启动方式", selection: binding(\.launchMode)) {
                    ForEach(ContainerLaunchMode.allCases) { mode in
                        Text(mode == .classic ? "经典" : "独立窗口").tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("经典：全屏运行，只在宿主进程里跑；独立窗口：每个应用一个子进程，可切后台保留。还没完成首次容器化的应用会自动改用经典方式。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)

            // 导入进度样式：居中弹窗 / 顶部横条卡片 / 列表内嵌卡片
            VStack(alignment: .leading, spacing: 8) {
                Text("导入进度样式")
                    .font(.system(size: 14, weight: .medium))
                Picker("导入进度样式", selection: binding(\.importProgressStyle)) {
                    ForEach(ImportProgressStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(ImportProgressStyle.allCases.first(where: { $0 == model.settings.importProgressStyle })?.subtitle
                     ?? ImportProgressStyle.dialog.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 8) {
                Text("窗口上限")
                    .font(.system(size: 14, weight: .medium))
                Picker("窗口上限", selection: binding(\.multiTaskLimit)) {
                    ForEach(1...4, id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("达到上限时优先回收最小化的后台窗口。每个窗口常驻一份完整运行时，按设备内存选择。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)

            // 正在跑的多窗口：能看见、能单独结束。没有这一块，
            // 用户开了窗口之后既不知道占了多少，也没有地方关。
            if model.settings.multiTaskEnabled, !runningMultiTasks.isEmpty {
                ForEach(runningMultiTasks) { entry in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.name)
                                .font(.system(size: 13, weight: .medium))
                            Text("pid \(entry.pid) · 已运行 \(Self.durationText(entry.startedAt))")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("结束") {
                            MultiTaskRegistry.shared.terminate(entry)
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SLTheme.danger)
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }

                Button(role: .destructive) {
                    MultiTaskRegistry.shared.terminateAll()
                } label: {
                    Text("结束全部窗口")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SLTheme.danger)
                }
            }
        } header: {
            Text("容器")
        } footer: {
            Text("多窗口会为每个窗口常驻一份完整运行时（200MB 起），切后台只是挂起、内存不释放；内存紧张时系统会直接杀掉，进度可能丢失。窗口上限可在上方调整（1–4 个）。")
        }
    }

    private var runningMultiTasks: [MultiTaskRegistry.Entry] {
        model.settings.multiTaskEnabled ? MultiTaskRegistry.shared.liveEntries() : []
    }

    private static func durationText(_ since: Date) -> String {
        let minutes = max(0, Int(Date().timeIntervalSince(since) / 60))
        if minutes < 1 { return "不到 1 分钟" }
        if minutes < 60 { return "\(minutes) 分钟" }
        return "\(minutes / 60) 小时 \(minutes % 60) 分钟"
    }

    private func binding<T>(_ keyPath: WritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: keyPath] },
                set: { model.settings[keyPath: keyPath] = $0
                       model.saveSettings() })
    }

    /// 文件管理 / 查看编辑 / Wi-Fi 共享位于 Core/FileKit，
    /// 宿主和任意工具都复用同一套实现，因此放在设置页统一说明。
    /// 沙盒检查卡片与说明也直接铺开在这里（不再单独点进子页），
    /// 因为检查的是进程级共享能力，Hotdog / 替换文件都复用这一份结果。
    private var sharedCapabilitiesSection: some View {
        Section {
            // 统一到主题色系：强调色 + 深浅同调辅助色，避免五颜六色与主题割裂。
            capabilityRow(icon: "folder.fill",
                          tint: theme.accent,
                          title: "文件管理器",
                          detail: "浏览、导入、重命名、压缩、回收站")
            // 本组四行图标色统一为 theme.accent，深浅一致不割裂。
            capabilityRow(icon: "doc.text.magnifyingglass",
                          tint: theme.accent,
                          title: "查看器 / 编辑器",
                          detail: "文本编辑、图片、音频、视频、plist、SQLite")
            capabilityRow(icon: "wifi",
                          tint: theme.accent,
                          title: "Wi-Fi 共享",
                          detail: "电脑浏览器直接上传、下载")
            // 只保留这一行展示「沙盒容器访问」这项共享能力；
            // 具体工具（Hotdog / 替换文件）在工具页已有入口，这里不再重复加跳转。
            capabilityRow(icon: "shippingbox.fill",
                          tint: theme.accent,
                          title: "沙盒容器访问",
                          detail: "检查 / 重置 / 日志 · 沙盒APP应用与语音转发共用")
        } header: {
            Text("共享能力")
        } footer: {
            Text("这些能力位于 Core（FileKit / SandboxAccess），宿主和任意工具复用同一份实现与缓存。下方的沙盒检查是所有工具共用的一份结果，工具页不再重复检测。")
                .font(.system(size: 11))
        }
    }

    /// 沙盒检查卡片 + 说明：直接铺在设置页，和检查中心复用同一份状态。
    private var sandboxHealthSection: some View {
        SandboxHealthContent { showSandboxLog = true }
    }


    private func capabilityRow(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
        }
        .padding(.vertical, 2)
    }

    /// 维护类功能：备份、缓存、日志、宿主沙盒浏览。
    /// 错误对照表已移除（与错误文案提示重复），关于移到最下方独立成组。
    private var maintenanceSection: some View {
        Section("维护") {
            NavigationLink {
                BackupView()
            } label: {
                SLRow(icon: "archivebox.fill",
                      title: "备份与恢复",
                      subtitle: "导出安装记录与 IPA，不含应用内数据")
            }

            NavigationLink {
                CacheView()
            } label: {
                SLRow(icon: "trash",
                      tint: theme.accent,
                      title: "缓存管理",
                      subtitle: "逐项查看并清理缓存、日志与凭据",
                      value: model.cacheSizeText)
            }

            NavigationLink {
                LogsView()
            } label: {
                SLRow(icon: "text.alignleft", title: "运行日志", subtitle: "排查安装与登录问题")
            }

            NavigationLink {
                // 宿主复用 Core/FileKit 的通用浏览器（只读模式），不再维护第二套沙盒浏览逻辑。
                SLFileBrowserView(root: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
                                  title: "沙盒",
                                  allowsEditing: false)
            } label: {
                SLRow(icon: "folder.badge.gearshape",
                      title: "沙盒文件",
                      subtitle: "浏览 Documents、Library、缓存与日志")
            }
        }
    }

    /// 关于固定在最下方。版本号放 footer，不再占一个 cell，
    /// 避免版本号那行与卡片之间出现割裂和多余的分隔线。
    private var aboutSection: some View {
        Section {
            NavigationLink {
                AboutView()
            } label: {
                SLRow(icon: "info.circle", title: "关于 SLtool", subtitle: "版本与说明")
            }
        } header: {
            Text("关于")
        } footer: {
            HStack {
                Spacer()
                Text("SLtool \(AppVersion.marketing) (\(AppVersion.build))")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer()
            }
        }
    }
}