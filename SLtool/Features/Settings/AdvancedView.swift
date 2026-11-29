import SwiftUI

struct AdvancedView: View {
    @EnvironmentObject private var model: AppModel

    @State private var xcodeVersion = ""
    @State private var overrideIP = ""
    @State private var useLocalVPN = true
    @State private var enableEMP = false
    @State private var saved = false
    @State private var cleared = false
    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false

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

                        NavigationLink {
                            AnisetteServersView()
                        } label: {
                            SLRow(icon: "server.rack",
                                  title: "Anisette 服务器",
                                  subtitle: "列表地址、节点选择与检测",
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

                        Text("iOS 17 及以上需要 LocalDevVPN 提供隧道：先打开它、等它显示已连接，再回这里测试。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        Divider()

                        Toggle(isOn: $enableEMP) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("启用 EMProxy（高级）")
                                    .font(.system(size: 14, weight: .semibold))
                                Text("在 App 内起回环代理。SideStore 默认关闭，只有没装 LocalDevVPN 时才需要；开着反而更容易连不上")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tint(SLTheme.accent)

                        Divider()

                        field(title: "覆盖隧道对端 IP", text: $overrideIP, placeholder: "留空自动发现")
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("连接诊断")
                            .font(.system(size: 14, weight: .semibold))
                        Text("会尝试启动隧道并连接本机设备，失败原因直接显示在下面。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        Button {
                            Task { await runDiagnose() }
                        } label: {
                            HStack(spacing: 6) {
                                if testing {
                                    ProgressView().scaleEffect(0.7)
                                } else {
                                    Image(systemName: "stethoscope")
                                }
                                Text(testing ? "测试中…" : "测试设备连接")
                            }
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SLTheme.accent)
                        }
                        .buttonStyle(.plain)
                        .disabled(testing)

                        if let testResult {
                            Text(testResult)
                                .font(.system(size: 11))
                                .fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(testOK ? SLTheme.success : SLTheme.danger)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background((testOK ? SLTheme.success : SLTheme.danger).opacity(0.1),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }

                SLPrimaryButton(title: saved ? "已保存" : "保存设置", systemImage: "checkmark.circle.fill") {
                    model.settings.xcodeVersion = xcodeVersion.trimmingCharacters(in: .whitespaces)
                    model.settings.overrideTunnelPeerIP = overrideIP.trimmingCharacters(in: .whitespaces)
                    model.settings.useLocalVPN = useLocalVPN
                    model.settings.enableEMP = enableEMP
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
            xcodeVersion = model.settings.xcodeVersion
            overrideIP = model.settings.overrideTunnelPeerIP
            useLocalVPN = model.settings.useLocalVPN
            enableEMP = model.settings.enableEMP
        }
    }

    private func runDiagnose() async {
        testing = true
        defer { testing = false }
        testResult = nil

        guard let pairing = model.pairing else {
            testOK = false
            testResult = "还没有导入配对文件"
            return
        }

        DeviceService.shared.reset()
        do {
            let udid = try await DeviceService.shared.connect(pairing: pairing, settings: model.settings)
            testOK = true
            testResult = "连接成功 · \(udid)"
        } catch {
            testOK = false
            testResult = error.localizedDescription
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