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
    /// 共享服务用单例，离开本页面不停止；只在手动停止或 App 切后台时关闭
    /// （切后台的关闭统一由 RootView 处理，因为离开本页后这里收不到 scenePhase）。
    @ObservedObject private var server = SLWiFiServer.shared
    @State private var usePassword = false
    @State private var password = ""
    @State private var copied = false
    /// 自定义监听端口（默认 8888；留空 = 从 8888 起自动回退）。持久化，下次进入沿用。
    @AppStorage("sl.wifi.port") private var portText = "8888"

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
            .onAppear {
                // 旧版本存过 8088 的用户升级后不提示，静默迁移到新默认 8888。
                if portText == "8088" { portText = "8888" }
            }
        // 不再在 onDisappear 停止：返回其他页签共享继续；
        // 切后台 / 退出 App 时由 RootView 的 scenePhase 统一关闭。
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
                        Text(portStatusText)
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

                portRow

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

    /// 端口设置：未运行时可编辑（留空 = 从 8888 自动回退），运行时只读展示实际端口。
    private var portRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("监听端口")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.ink)
                Spacer(minLength: 8)
                if server.running {
                    Text("\(server.port)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.accent)
                } else {
                    TextField("8888", text: $portText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(theme.ink)
                        .frame(width: 80)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: portText) { _, newValue in
                            // 只允许数字，最多 5 位；非法字符即时剔除。
                            let digits = newValue.filter { $0.isNumber }
                            let capped = String(digits.prefix(5))
                            if capped != newValue { portText = capped }
                        }
                }
            }
            // 文案不使用波浪号/连字符堆数字范围——小字号下会被渲染成一条横线，
            // 读起来也像被划掉。改用中文叙述，留空 / 自定义两种选择一眼能懂。
            Text(server.running
                 ? "共享中不可修改端口，停止后可重新设置。"
                 : "留空默认 8888，或填入 1 至 65535 的端口自定义。修改后需重新开启共享才生效。")
                .font(.system(size: 10.5))
                .foregroundStyle(theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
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
        Text("浏览器直接访问，支持上传 / 下载 / 重命名 / 删除 / 移动。端口留空默认 8888，被占用会自动顺延；也可填入端口自定义。")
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
            Text("· 手机和电脑必须连同一个 Wi-Fi，首次打开时允许「本地网络」权限。\n· 电脑浏览器打开上方地址即可浏览、上传、下载与管理文件，网页支持日间 / 夜间主题。\n· 也可把文件直接拖进网页上传。\n· 返回其他页面共享不会中断；关闭请手动点「停止共享」，或退出 App 后自动停止。")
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

    private var portStatusText: String {
        if server.running { return "监听端口 \(server.port)" }
        return portText.isEmpty ? "监听端口 自动" : "监听端口 \(portText)"
    }

    /// 解析端口输入：0 / 留空 / 非法（>65535）都回退到自动模式 0。
    private var resolvedPort: UInt16 {
        guard let value = Int(portText), value > 0, value <= 65535 else { return 0 }
        return UInt16(value)
    }

    private func startServer() {
        guard !usePassword || !password.isEmpty else { return }
        // 填了数字但超出范围时，明确提示而不是静默回退。
        if let value = Int(portText), !portText.isEmpty, value > 65535 {
            server.setExternalError("端口需在 1 至 65535 之间")
            return
        }
        // 屏幕常亮由 server.start 内部统一管理（单例可能在任意页面启停）。
        server.start(root: root, password: usePassword ? password : "", port: resolvedPort)
    }

    private func stopServer() {
        server.stop()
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
