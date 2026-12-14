import SwiftUI
import UIKit
import CoreImage

/// Wi-Fi 局域网文件传输：手机起一个网页服务，电脑浏览器管理共享目录。
/// 设置页造型参考图2，配色跟随全局主题，运行时展示地址/二维码与文件管理说明。
struct SLWiFiShareView: View {
    let root: URL
    /// 自定义导航标题与说明（商店 IPA 传输复用本页时传入）。
    var title: String = "Wi-Fi 共享"
    var intro: String = "在同一 Wi-Fi 下用电脑浏览器传文件"

    @EnvironmentObject private var theme: AppTheme
    @StateObject private var server = SLWiFiServer()
    @State private var usePassword = false
    @State private var password = ""
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                httpHeader
                statusCard
                httpFooter

                if !server.running {
                    passwordCard
                }

                if server.running, let address = server.address {
                    qrCard(address: address)
                }

                noteCard
            }
            .padding(18)
        }
        .slPageBackground()
        .tint(theme.accent)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear(perform: stopServer)
    }

    // MARK: - 区块

    private var httpHeader: some View {
        Text("HTTP 文件传输")
            .font(.system(size: 20, weight: .bold, design: .rounded))
            .foregroundStyle(theme.ink)
            .padding(.horizontal, 4)
    }

    private var statusCard: some View {
        SLCard(padding: 16) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(theme.accentSoft)
                        Image(systemName: "globe")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(theme.accent)
                    }
                    .frame(width: 38, height: 38)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(server.running ? SLTheme.success : theme.secondary)
                                .frame(width: 7, height: 7)
                            Text(server.running ? "运行中" : "未运行")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(theme.ink)
                        }
                        Text(server.running
                             ? "监听端口 \(server.port)"
                             : "监听端口 \(SLWiFiServer.firstPort)~\(SLWiFiServer.lastPort)")
                            .font(.system(size: 11))
                            .foregroundStyle(theme.secondary)
                    }

                    Spacer(minLength: 8)

                    Toggle("", isOn: Binding(
                        get: { server.running },
                        set: { on in
                            if on {
                                startServer()
                            } else {
                                stopServer()
                            }
                        }
                    ))
                    .labelsHidden()
                    .tint(theme.accent)
                    .disabled(!server.running && usePassword && password.isEmpty)
                }
                .padding(.vertical, 2)
                .padding(.bottom, 14)

                Divider().background(theme.hairline)

                infoRow(title: intro, value: displayRoot, valueMonospaced: true)

                Divider().background(theme.hairline)

                infoRow(title: "端口", value: server.running ? "\(server.port)" : "自动回退")

                if server.running, let address = server.address {
                    Divider().background(theme.hairline)
                    addressRow(address)
                }

                if let error = server.errorText {
                    Divider().background(theme.hairline)
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SLTheme.danger)
                        .padding(.top, 12)
                }
            }
        }
    }

    private func infoRow(title: String, value: String, valueMonospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.ink)
            Text(value)
                .font(.system(size: 10.5, design: valueMonospaced ? .monospaced : .default))
                .foregroundStyle(theme.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    private func addressRow(_ address: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "link")
                .font(.system(size: 13))
                .foregroundStyle(theme.accent)
            Text(address)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .textSelection(.enabled)
            Spacer(minLength: 4)
            Button {
                UIPasteboard.general.string = address
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Image(systemName: copied ? "checkmark.circle.fill" : "doc.on.doc")
                    .font(.system(size: 17))
                    .foregroundStyle(theme.accent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("复制地址")
        }
        .padding(.vertical, 12)
    }

    private var passwordCard: some View {
        SLCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("使用访问密码", isOn: $usePassword)
                    .font(.system(size: 13))
                    .tint(theme.accent)

                if usePassword {
                    SecureField("设置密码", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13))

                    Text("开启后，浏览器访问需要输入密码。")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                }
            }
        }
    }

    private func qrCard(address: String) -> some View {
        SLCard(padding: 16) {
            VStack(spacing: 12) {
                if let qr = qrImage(address) {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 180)
                        .padding(10)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                Text("同网段设备扫码打开")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.secondary)

                Button {
                    stopServer()
                } label: {
                    Text("停止共享")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .foregroundStyle(SLTheme.danger)
                        .background(SLTheme.danger.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var httpFooter: some View {
        Text("浏览器直接访问，支持上传 / 下载 / 重命名 / 删除 / 移动。端口被占用时会自动回退到 8088~8098 段。")
            .font(.system(size: 11))
            .foregroundStyle(theme.secondary)
            .padding(.horizontal, 4)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("使用提示")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.ink)
            Text("· 手机和电脑必须连同一个 Wi-Fi，首次打开时允许「本地网络」权限。\n· 电脑浏览器打开上方地址即可浏览、上传、下载与管理文件，网页支持日间 / 夜间主题。\n· 也可把文件直接拖进网页上传。\n· 共享期间请保持 SLtool 在前台，退出本页会自动停止。")
                .font(.system(size: 11))
                .foregroundStyle(theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }

    // MARK: - 逻辑

    private var displayRoot: String {
        let home = NSHomeDirectory()
        let path = root.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func startServer() {
        guard !usePassword || !password.isEmpty else { return }
        server.start(root: root, password: usePassword ? password : "")
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func stopServer() {
        server.stop()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter(name: "CIQRCodeGenerator")
        filter?.setValue(Data(text.utf8), forKey: "inputMessage")
        filter?.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter?.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
