import SwiftUI
import SideSign

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showSignIn = false
    @State private var confirmSignOut = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    accountSection
                    deviceSection
                    installSection
                    toolsSection
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            .background(SLTheme.background)
            .sheet(isPresented: $showSignIn) { SignInView() }
            .confirmationDialog("退出当前 Apple ID？", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("退出", role: .destructive) { model.signOut() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("已安装的应用仍然保留，但需要重新登录才能刷新。")
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("设置")
                .font(.system(size: 28, weight: .bold))
            Text("SLtool \(AppVersion.marketing) (\(AppVersion.build))")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SLSectionTitle(text: "账号")

            SLCard {
                if let account = model.account {
                    VStack(spacing: 4) {
                        SLRow(icon: "person.fill",
                              title: account.displayName,
                              subtitle: account.account.appleID,
                              showsChevron: false)

                        Divider().padding(.leading, 42)

                        teamRow(account: account)

                        Divider().padding(.leading, 42)

                        NavigationLink {
                            AccountCredentialsView()
                        } label: {
                            SLRow(icon: "key.horizontal.fill",
                                  title: "账号授权文件",
                                  subtitle: "重装后免登录，可浏览 / 导出 / 导入")
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.leading, 42)

                        Button {
                            confirmSignOut = true
                        } label: {
                            SLRow(icon: "rectangle.portrait.and.arrow.right",
                                  tint: SLTheme.danger,
                                  title: "退出登录",
                                  showsChevron: false)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    VStack(spacing: 12) {
                        SLRow(icon: "person.crop.circle",
                              title: "未登录",
                              subtitle: "登录后才能安装与刷新应用",
                              showsChevron: false)
                        SLPrimaryButton(title: "登录 Apple ID", systemImage: "person.badge.key") {
                            showSignIn = true
                        }
                    }
                }
            }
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
        VStack(alignment: .leading, spacing: 8) {
            SLSectionTitle(text: "设备与配对")

            SLCard {
                VStack(spacing: 4) {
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

                    Divider().padding(.leading, 42)

                    NavigationLink {
                        PairingView()
                    } label: {
                        SLRow(icon: "doc.badge.key",
                              title: "配对文件",
                              subtitle: model.pairing == nil ? "未导入" : "已导入 · \(model.pairing?.summary ?? "")",
                              value: nil)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var installSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SLSectionTitle(text: "安装")

            SLCard {
                VStack(spacing: 4) {
                    NavigationLink {
                        CertificateView()
                    } label: {
                        SLRow(icon: "seal.fill",
                              title: "签名证书",
                              subtitle: "创建、查看或重新签发")
                    }
                    .buttonStyle(.plain)

                    Divider().padding(.leading, 42)

                    NavigationLink {
                        AdvancedView()
                    } label: {
                        SLRow(icon: "gearshape.2.fill",
                              title: "连接与高级",
                              subtitle: "Anisette 服务器、隧道模式")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SLSectionTitle(text: "其他")

            SLCard {
                VStack(spacing: 4) {
                    NavigationLink {
                        LogsView()
                    } label: {
                        SLRow(icon: "text.alignleft", title: "运行日志", subtitle: "排查安装与签名问题")
                    }
                    .buttonStyle(.plain)

                    Divider().padding(.leading, 42)

                    Button {
                        model.clearCache()
                    } label: {
                        SLRow(icon: "trash",
                              tint: SLTheme.warning,
                              title: "清理本地缓存",
                              subtitle: "缓存的 IPA 与安装记录",
                              value: model.cacheSizeText,
                              showsChevron: false)
                    }
                    .buttonStyle(.plain)

                    Divider().padding(.leading, 42)

                    NavigationLink {
                        AboutView()
                    } label: {
                        SLRow(icon: "info.circle", title: "关于 SLtool", subtitle: "版本与说明")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}