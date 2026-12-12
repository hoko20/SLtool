import SwiftUI
import UIKit
import CoreImage

/// Wi-Fi 共享：手机开一个小网页，电脑浏览器上传/下载当前工具目录。
struct SLWiFiShareView: View {
    let root: URL
    /// 可选：自定义导航标题与说明（商店 IPA 传输复用本页时传入）。
    var title: String = "Wi-Fi 共享"
    var intro: String = "在同一 Wi-Fi 下用电脑浏览器传文件"

    @StateObject private var server = SLWiFiServer()
    @State private var usePassword = false
    @State private var password = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if server.running {
                    runningCard
                } else {
                    setupCard
                }

                noteCard
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            server.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private var setupCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 14) {
                Label(intro, systemImage: "wifi")
                    .font(.system(size: 13, weight: .semibold))

                Text("共享目录：\(displayRoot)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                Toggle("使用访问密码", isOn: $usePassword)
                    .font(.system(size: 13))

                if usePassword {
                    SecureField("设置密码", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13))
                }

                SLPrimaryButton(title: "启动共享",
                                systemImage: "play.fill",
                                enabled: !usePassword || !password.isEmpty) {
                    server.start(root: root, password: usePassword ? password : "")
                    UIApplication.shared.isIdleTimerDisabled = true
                }

                if let error = server.errorText {
                    Text(error).font(.system(size: 11.5)).foregroundStyle(SLTheme.danger)
                }
            }
        }
    }

    private var runningCard: some View {
        SLCard {
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(SLTheme.success)
                        .frame(width: 8, height: 8)
                    Text("共享已开启")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("端口 \(server.port)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                if let address = server.address {
                    if let qr = qrImage(address) {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 190)
                            .padding(10)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    Text(address)
                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)

                    Text(usePassword ? "密码：\(password)" : "未设置密码")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Text("正在获取局域网地址…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Button {
                    server.stop()
                    UIApplication.shared.isIdleTimerDisabled = false
                } label: {
                    Text("停止共享")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .foregroundStyle(SLTheme.danger)
                        .background(SLTheme.danger.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("使用提示")
                .font(.system(size: 12, weight: .semibold))
            Text("· 手机和电脑必须连同一个 Wi-Fi，首次打开时允许「本地网络」权限。\n· 电脑浏览器打开上面的地址即可浏览目录、下载文件，页面底部可以多选上传。\n· 共享期间请保持 SLtool 在前台，退出本页会自动停止。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }

    private var displayRoot: String {
        let home = NSHomeDirectory()
        let path = root.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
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
