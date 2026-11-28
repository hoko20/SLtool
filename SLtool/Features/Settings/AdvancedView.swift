import SwiftUI

struct AdvancedView: View {
    @EnvironmentObject private var model: AppModel

    @State private var anisetteList = ""
    @State private var xcodeVersion = ""
    @State private var overrideIP = ""
    @State private var useLocalVPN = true
    @State private var saved = false
    @State private var cleared = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SLCard {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Anisette")
                            .font(.system(size: 14, weight: .semibold))
                        Text("登录前需要向 Anisette 服务器申请设备数据。默认从 SideStore 的服务器列表里自动挑选可用节点，失败会自动切换。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        field(title: "服务器列表地址", text: $anisetteList, placeholder: "https://servers.sidestore.io/servers.json")

                        NavigationLink {
                            AnisetteServersView()
                        } label: {
                            SLRow(icon: "server.rack",
                                  title: "Anisette 服务器",
                                  subtitle: "从列表中选择或测试节点",
                                  value: model.settings.pinnedAnisetteServer.isEmpty ? "自动" : "已固定")
                        }

                        field(title: "Xcode 版本标识", text: $xcodeVersion, placeholder: "26.0 (26A242)")

                        HStack(spacing: 8) {
                            Text("最近可用：")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text(AnisetteService.shared.lastServer ?? "尚未成功连接")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(SLTheme.accent)
                                .lineLimit(1)
                        }

                        Button {
                            AnisetteService.shared.clearCache()
                            cleared = true
                        } label: {
                            Label(cleared ? "Anisette 缓存已清除" : "清除 Anisette 缓存",
                                  systemImage: "arrow.counterclockwise")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(SLTheme.danger)
                        }
                        .buttonStyle(.plain)
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(isOn: $useLocalVPN) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("使用本机隧道")
                                    .font(.system(size: 14, weight: .semibold))
                                Text("通过 127.0.0.1 回环通道连接设备")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tint(SLTheme.accent)

                        Text("iOS 26 需要设备端存在可用的隧道接口。若连接一直失败，请先打开 LocalDevVPN 之类的隧道应用再试。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        Divider()

                        field(title: "覆盖隧道对端 IP", text: $overrideIP, placeholder: "留空自动发现")
                    }
                }

                SLPrimaryButton(title: saved ? "已保存" : "保存设置", systemImage: "checkmark.circle.fill") {
                    model.settings.anisetteListURL = anisetteList.trimmingCharacters(in: .whitespaces)
                    model.settings.xcodeVersion = xcodeVersion.trimmingCharacters(in: .whitespaces)
                    model.settings.overrideTunnelPeerIP = overrideIP.trimmingCharacters(in: .whitespaces)
                    model.settings.useLocalVPN = useLocalVPN
                    model.saveSettings()
                    DeviceService.shared.reset()
                    saved = true
                }
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("连接与高级")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            anisetteList = model.settings.anisetteListURL
            xcodeVersion = model.settings.xcodeVersion
            overrideIP = model.settings.overrideTunnelPeerIP
            useLocalVPN = model.settings.useLocalVPN
        }
    }

    private func field(title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.system(size: 12, design: .monospaced))
                .padding(11)
                .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}