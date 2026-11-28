import SwiftUI

struct AdvancedView: View {
    @EnvironmentObject private var model: AppModel

    @State private var anisette = ""
    @State private var overrideIP = ""
    @State private var useLocalVPN = true
    @State private var saved = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SLCard {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Anisette")
                            .font(.system(size: 14, weight: .semibold))
                        Text("登录时需要 Anisette 数据。默认使用 SideStore 公共服务器，也可换成自建地址。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        TextField("https://ani.sidestore.io", text: $anisette)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.system(size: 13, design: .monospaced))
                            .padding(11)
                            .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

                        Text("iOS 17 及以上需要系统中存在可用的隧道接口。若连接一直失败，请安装 LocalDevVPN 并开启后再试。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        Divider()

                        Text("覆盖隧道对端 IP")
                            .font(.system(size: 13, weight: .medium))
                        TextField("留空自动发现", text: $overrideIP)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.numbersAndPunctuation)
                            .font(.system(size: 13, design: .monospaced))
                            .padding(11)
                            .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }

                SLPrimaryButton(title: saved ? "已保存" : "保存设置", systemImage: "checkmark.circle.fill") {
                    model.settings.anisetteServer = anisette.trimmingCharacters(in: .whitespaces)
                    model.settings.overrideTunnelPeerIP = overrideIP.trimmingCharacters(in: .whitespaces)
                    model.settings.useLocalVPN = useLocalVPN
                    model.saveSettings()
                    DeviceService.shared.reset()
                    saved = true
                }

                Text("修改连接设置后，设备连接会在下次安装时重新建立。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("连接与高级")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            anisette = model.settings.anisetteServer
            overrideIP = model.settings.overrideTunnelPeerIP
            useLocalVPN = model.settings.useLocalVPN
        }
    }
}