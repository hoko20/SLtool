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
                deviceSection
                installSection
                toolsSection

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
                    AccountCredentialsView()
                } label: {
                    SLRow(icon: "key.fill",
                          title: "账号授权文件",
                          subtitle: "重装后免登录，可浏览 / 导出 / 导入")
                }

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
                    AccountCredentialsView()
                } label: {
                    SLRow(icon: "key.fill",
                          title: "导入账号授权文件",
                          subtitle: "已有 JSON 的话可以免登录恢复")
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

    private var deviceSection: some View {
        Section("设备与配对") {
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
                      title: "配对文件",
                      subtitle: model.pairing == nil ? "未导入" : "已导入 · \(model.pairing?.summary ?? "")")
            }
        }
    }

    private var installSection: some View {
        Section("安装") {
            NavigationLink {
                CertificateView()
            } label: {
                SLRow(icon: "seal.fill",
                      title: "签名证书",
                      subtitle: "创建、查看或重新签发")
            }

            NavigationLink {
                ContainerCertificateView()
            } label: {
                SLRow(icon: "checkmark.seal.fill",
                      tint: ImportedCertificateStore.load() == nil ? SLTheme.warning : SLTheme.success,
                      title: "容器签名证书",
                      subtitle: "用自建证书重签 SLtool，容器应用才能运行",
                      value: ImportedCertificateStore.activeDescription(),
                      showsChevron: true)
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
                      subtitle: "隧道模式、服务器列表、Xcode 版本")
            }
        }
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

    private var toolsSection: some View {
        Section("其他") {
            NavigationLink {
                SLModulesView()
            } label: {
                SLRow(icon: "building.columns.fill",
                      title: "模块管理",
                      subtitle: "导入并启用 dylib 插件，注入所有容器应用")
            }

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
                CacheView()
            } label: {
                SLRow(icon: "trash",
                      tint: SLTheme.warning,
                      title: "缓存管理",
                      subtitle: "逐项查看并清理缓存、日志与凭据",
                      value: model.cacheSizeText,
                      showsChevron: true)
            }

            NavigationLink {
                AboutView()
            } label: {
                SLRow(icon: "info.circle", title: "关于 SLtool", subtitle: "版本与说明")
            }
        }
    }
}