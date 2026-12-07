import SwiftUI
import SideSign

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showSignIn = false
    @State private var confirmSignOut = false

    var body: some View {
        NavigationStack {
            List {
                accountSection
                connectionSection
                installSection
                containerSection
                toolsSection
                sharedCapabilitiesSection

                Section {
                    HStack {
                        Spacer()
                        Text("SLtool \(AppVersion.marketing) (\(AppVersion.build))")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(SLTheme.background)
            .navigationTitle("设置")
            .sheet(isPresented: $showSignIn) { SignInView() }
            .overlay {
                if confirmSignOut {
                    SLConfirmDialog(title: "退出当前 Apple ID？",
                                    message: "已安装的应用仍然保留，但需要重新登录才能刷新。授权文件不会被删除。",
                                    confirmTitle: "退出",
                                    confirmRole: .destructive) {
                        model.signOut()
                        confirmSignOut = false
                    } onCancel: {
                        confirmSignOut = false
                    }
                }
            }
        }
    }

    private var accountSection: some View {
        Section {
            if let account = model.account {
                HStack(spacing: 12) {
                    Image(systemName: "person.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(SLTheme.accent)
                        .frame(width: 30, height: 30)
                        .background(SLTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.displayName)
                            .font(.system(size: 14, weight: .medium))
                        Text(account.account.appleID)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 6)

                    Text(model.sessionCheck.text)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(sessionColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(sessionColor.opacity(0.14), in: Capsule())
                }
                .padding(.vertical, 4)

                teamRow(account: account)

                NavigationLink {
                    AccountCenterView()
                } label: {
                    SLRow(icon: "key.viewfinder",
                          title: "账号与授权",
                          subtitle: "已保存 \(model.vaultEntries.count) 个 Apple ID · 切换 / 导入 / 导出")
                }

                // 添加账号：登录成功后自动存进保险库，当前账号不会丢
                Button {
                    showSignIn = true
                } label: {
                    SLRow(icon: "person.crop.circle.badge.plus",
                          title: "添加其它 Apple ID",
                          subtitle: "登录后自动存入保险库，当前账号仍保留",
                          showsChevron: false)
                }
                .buttonStyle(.plain)

                Button {
                    confirmSignOut = true
                } label: {
                    SLRow(icon: "rectangle.portrait.and.arrow.right",
                          tint: SLTheme.danger,
                          title: "退出登录",
                          showsChevron: false)
                }
                .buttonStyle(.plain)
            } else {
                SLRow(icon: "person.crop.circle",
                      title: "未登录",
                      subtitle: "登录后才能安装与刷新应用",
                      showsChevron: false)

                Button {
                    showSignIn = true
                } label: {
                    SLRow(icon: "person.crop.circle.badge.plus",
                          title: "登录 Apple ID",
                          showsChevron: false)
                }
                .buttonStyle(.plain)

                NavigationLink {
                    AccountCenterView()
                } label: {
                    SLRow(icon: "key.viewfinder",
                          title: "账号与授权",
                          subtitle: "导入已有授权文件，或恢复保存过的账号")
                }
            }
        } header: {
            Text("账号")
        }
    }

    private func teamRow(account: AccountState) -> some View {
        Menu {
            ForEach(account.teams, id: \.identifier) { team in
                Button {
                    model.switchTeam(team)
                } label: {
                    if team.identifier == account.team.identifier {
                        Label(team.name, systemImage: "checkmark")
                    } else {
                        Text(team.name)
                    }
                }
            }
        } label: {
            SLRow(icon: "person.2.fill",
                  title: "开发团队",
                  subtitle: account.team.type == .free ? "免费账号 · 7 天有效期" : "付费账号",
                  value: account.team.name)
        }
    }

    /// 设备、配对、Anisette 与隧道都属于「连设备 / 连 Apple」这条链路，放在同一组。
    private var connectionSection: some View {
        Section("设备与连接") {
            Button {
                Task { await model.connectDevice() }
            } label: {
                SLRow(icon: "iphone.gen3",
                      tint: model.deviceState == .ready ? SLTheme.success : SLTheme.warning,
                      title: "设备连接",
                      subtitle: model.deviceState.text,
                      value: model.deviceUDID.map { String($0.prefix(8)) })
            }
            .buttonStyle(.plain)

            NavigationLink {
                PairingView()
            } label: {
                SLRow(icon: "doc.text.fill",
                      tint: model.pairing == nil ? SLTheme.warning : SLTheme.success,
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
                SLRow(icon: "checkmark.seal.fill",
                      tint: ImportedCertificateStore.load() == nil ? SLTheme.warning : SLTheme.success,
                      title: "证书与容器",
                      subtitle: "创建、导出与身份对齐")
            }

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
            // 多窗口是这一组的总开关，放最前面。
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

            NavigationLink {
                SLModulesView()
            } label: {
                SLRow(icon: "puzzlepiece.extension.fill",
                      title: "插件",
                      subtitle: "导入 dylib / framework，注入所有容器应用")
            }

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
    private var sharedCapabilitiesSection: some View {
        Section {
            capabilityRow(icon: "folder.fill",
                          tint: Color(red: 0.30, green: 0.52, blue: 0.98),
                          title: "文件管理器",
                          detail: "浏览、导入、重命名、压缩、回收站")
            capabilityRow(icon: "doc.text.magnifyingglass",
                          tint: Color(red: 0.20, green: 0.68, blue: 0.60),
                          title: "查看器 / 编辑器",
                          detail: "文本编辑、图片、视频、plist、SQLite")
            capabilityRow(icon: "wifi",
                          tint: Color(red: 0.95, green: 0.52, blue: 0.24),
                          title: "Wi-Fi 共享",
                          detail: "电脑浏览器直接上传、下载")
        } header: {
            Text("共享能力")
        } footer: {
            Text("这些能力位于 Core/FileKit，宿主和任意工具都能直接复用同一套实现。")
                .font(.system(size: 11))
        }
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

    private var toolsSection: some View {
        Section("其他") {
            NavigationLink {
                BackupView()
            } label: {
                SLRow(icon: "archivebox.fill",
                      title: "备份与恢复",
                      subtitle: "导出安装记录与 IPA，不含应用内数据")
            }

            NavigationLink {
                LogsView()
            } label: {
                SLRow(icon: "text.alignleft", title: "运行日志", subtitle: "排查安装与登录问题")
            }

            NavigationLink {
                ErrorGuideView()
            } label: {
                SLRow(icon: "book.closed",
                      title: "错误对照表",
                      subtitle: "按错误码定位原因与处理方式")
            }

            NavigationLink {
                CacheView()
            } label: {
                SLRow(icon: "trash",
                      tint: SLTheme.warning,
                      title: "缓存管理",
                      subtitle: "逐项查看并清理缓存、日志与凭据",
                      value: model.cacheSizeText)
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

            NavigationLink {
                AboutView()
            } label: {
                SLRow(icon: "info.circle", title: "关于 SLtool", subtitle: "版本与说明")
            }
        }
    }
}