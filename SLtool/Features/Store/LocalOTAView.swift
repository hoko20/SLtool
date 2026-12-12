import SwiftUI
import UIKit

/// OTA 备用安装页：把已下载/已解密的 IPA 通过本机服务 + itms-services 交给系统安装器。
/// 仅当用户在商店设置里配置了 https manifest 网关时才可使用。
struct LocalOTAView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel

    let ipaURL: URL
    let title: String
    let bundleID: String
    let version: String

    @State private var gateway: String
    @State private var running = false
    @State private var serverIP: String = ""
    @State private var message = ""

    private let server = SLLocalOTAInstaller()

    init(ipaURL: URL, title: String, bundleID: String, version: String) {
        self.ipaURL = ipaURL
        self.title = title
        self.bundleID = bundleID
        self.version = version
        _gateway = State(initialValue: StoreSettingsStore.shared.settings.otaManifestGateway)
    }

    private var itmsLink: String? {
        SLLocalOTAInstaller.itmsLink(gatewayTemplate: gateway,
                                     ipaURL: server.ipaURL,
                                     bundleID: bundleID, title: title, version: version)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    boundaryCard

                    VStack(alignment: .leading, spacing: 6) {
                        Text("HTTPS manifest 网关").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                        TextField("https://your.domain/genPlist?url={ipa}", text: $gateway)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.system(size: 12))
                            .padding(10)
                            .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        Text("修改会即时保存。{ipa} 占位符会被替换为本机 IPA 地址。")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }

                    if running {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("本机服务已启动", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(SLTheme.success)
                            Text("IPA 地址（仅本机可达）：\(server.ipaURL)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .padding(12)
                        .background(SLTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    if !message.isEmpty {
                        Text(message)
                            .font(.system(size: 11.5))
                            .foregroundStyle(message.contains("失败") || message.contains("需要") ? SLTheme.danger : SLTheme.success)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)
                }
                .padding(18)
            }
            .background(SLTheme.background)
            .navigationTitle("OTA 备用安装")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { close() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !running {
                        Button("启动服务") { start() }
                    } else {
                        Button("用 OTA 安装") { install() }
                    }
                }
            }
            .onDisappear { server.stop() }
        }
        .presentationDetents([.medium, .large])
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 16, weight: .semibold))
            Text("\(bundleID) · \(version)")
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            Text(ipaURL.lastPathComponent)
                .font(.system(size: 10)).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.middle)
        }
    }

    private var boundaryCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("使用边界").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Text("• 这是最后一条备用通道：原生安装（installd）与重签安装都失败时才建议尝试。")
            Text("• iOS 要求 itms-services 的 manifest 必须是 https 地址，因此需你自备网关；App 不内置也不指定任何第三方服务。")
            Text("• 本机 IPA 只监听 127.0.0.1、路径带随机 token，IPA 本体不经过网关；仅应用名/包名/版本/本机地址会发给网关用于生成 plist。")
            Text("• itms-services 只能安装带有效签名的包：正版直装包或已重签的包；FairPlay 加密未解密的原包装不上。")
            Text("• 安装会跳到 Safari 完成；装完回到 App 即可，服务在关闭本页时自动停止。")
        }
        .font(.system(size: 10.5)).foregroundStyle(.tertiary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func start() {
        guard FileManager.default.fileExists(atPath: ipaURL.path) else {
            message = "启动失败：IPA 文件不存在"
            return
        }
        do {
            try server.start(ipa: ipaURL, bundleID: bundleID, version: version, title: title)
            running = true
            message = "本机服务已就绪，点右上角「用 OTA 安装」继续。"
        } catch {
            message = "启动失败：\(error.localizedDescription)"
        }
    }

    private func install() {
        guard let link = itmsLink else {
            message = "需要先在商店设置里填写合法的 https manifest 网关地址（需以 https 开头）。"
            return
        }
        guard let url = URL(string: link), UIApplication.shared.canOpenURL(url) else {
            message = "无法打开安装链接，请检查网关地址。"
            return
        }
        UIApplication.shared.open(url, options: [:]) { success in
            DispatchQueue.main.async {
                self.message = success
                    ? "已跳转到 Safari，请按提示完成安装。返回本页后点「关闭」停止本机服务。"
                    : "无法打开 Safari，请重试。"
            }
        }
    }

    private func close() {
        server.stop()
        dismiss()
    }
}
