import SwiftUI
import Foundation

/// 设备上自助配对（iOS 27+）：让本机表现得像一台电脑，用户到
/// 「设置 → 隐私与安全性 → 开发者模式」里选择 SLtool 并输入验证码，
/// 成功后生成 RPPairing 并保存到本机，供原生安装/侧载/刷新复用。
struct OnDevicePairingView: View {
    @EnvironmentObject private var model: AppModel

    @State private var phase: Phase = .idle
    @State private var pin: String?
    @State private var service: NetService?
    @State private var pairTask: Task<Void, Never>?
    @State private var message: String?

    private enum Phase: Equatable {
        case idle, advertising, connected, code, done, failed(String)
    }

    private static let hostName = "SLtool"
    private static let serviceType = "_remotepairing-pairable-host._tcp."

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SLCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "iphone.and.computer").foregroundStyle(SLTheme.accent)
                            Text("设备上自助配对").font(.system(size: 14, weight: .semibold))
                        }
                        Text("不需要电脑，直接在设备上生成远程配对文件。点击下方开始，然后到「设置 → 隐私与安全性 → 开发者模式」里选择「SLtool」，输入下面显示的验证码。")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 12) {
                        SLSectionTitle(text: "配对状态")
                        statusView
                        if let pin {
                            VStack(spacing: 6) {
                                Text("在「设置」里输入这个验证码").font(.system(size: 11)).foregroundStyle(.secondary)
                                Text(Self.formattedPin(pin))
                                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(SLTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        if let message {
                            Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                        }

                        if phase == .idle || phase == .done {
                            SLPrimaryButton(title: "开始配对", systemImage: "play.fill", enabled: SLNativeInstaller.pairingIsAvailable) {
                                start()
                            }
                        } else if phase == .advertising || phase == .connected || phase == .code {
                            Button {
                                cancel()
                            } label: {
                                Text("取消配对")
                                    .font(.system(size: 15, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                                    .foregroundStyle(SLTheme.danger)
                                    .background(SLTheme.danger.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 8) {
                        SLSectionTitle(text: "前置条件")
                        bullet("需要 iOS 27 及以上，且当前安装包含原生配对组件。")
                        bullet("配对期间保持本页在前台；切到「设置」输入验证码时 App 会在后台广播等待。")
                        bullet("生成的配对文件会保存到本机，与电脑导入的配对文件等效，原生安装 / 侧载 / 刷新都会自动使用。")
                    }
                }

                if !SLNativeInstaller.pairingIsAvailable {
                    Text("当前系统或构建不支持设备上自助配对。可在电脑上生成 RPPairing 后到「设置 → 配对文件」导入。")
                        .font(.system(size: 11)).foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("设备上配对")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { cancel() }
    }

    @ViewBuilder
    private var statusView: some View {
        HStack(spacing: 10) {
            Image(systemName: statusIcon).foregroundStyle(statusColor)
            Text(statusText).font(.system(size: 12.5, weight: .medium))
            Spacer()
            if phase == .advertising || phase == .connected || phase == .code {
                ProgressView().scaleEffect(0.8)
            }
        }
    }

    private var statusIcon: String {
        switch phase {
        case .idle: return "circle.dashed"
        case .advertising: return "antenna.radiowaves.left.and.right"
        case .connected: return "link"
        case .code: return "key.fill"
        case .done: return "checkmark.seal.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        switch phase {
        case .done: return SLTheme.success
        case .failed: return SLTheme.danger
        case .code: return SLTheme.accent
        default: return .secondary
        }
    }

    private var statusText: String {
        switch phase {
        case .idle: return "尚未开始"
        case .advertising: return "正在广播，等待在「设置」里选择 SLtool…"
        case .connected: return "设备已连接，正在生成验证码…"
        case .code: return "等待输入验证码"
        case .done: return "配对成功，配对文件已保存"
        case .failed(let msg): return "配对失败：\(msg)"
        }
    }

    private func start() {
        guard SLNativeInstaller.pairingIsAvailable else { return }
        cancel()
        phase = .advertising
        pin = nil
        message = nil
        let name = Self.hostName
        pairTask = Task { @MainActor in
            do {
                let result = try await SLNativeInstaller.pair(name: name) { event in
                    Task { @MainActor in
                        switch event {
                        case .ready(let port, let identifier, let txt):
                            self.advertise(port: port, identifier: identifier, txt: txt)
                        case .connected:
                            self.phase = .connected
                        case .pin(let code):
                            self.pin = code
                            self.phase = .code
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                let url = try SLNativeInstaller.importPairing(base64: result.pairingBase64)
                _ = try PairingService.shared.importFile(at: url)
                // 续签 / 原生安装 / 侧载读的是 AppModel.pairing（PairingService 的快照）。
                // 配对成功必须立刻同步，否则本次会话里这些入口仍认为没有配对文件，
                // 要等重启 App 才生效——正好挡住 iOS 27 自助配对的「配完即用」。
                model.reloadPairing()
                phase = .done
                message = "设备名：\(result.deviceName)。配对文件已保存，续签 / 原生安装 / 侧载会自动复用。"
            } catch is CancellationError {
                phase = .idle
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func cancel() {
        pairTask?.cancel()
        pairTask = nil
        SLNativeInstaller.cancelPairing()
        service?.stop()
        service = nil
        if phase == .advertising || phase == .connected || phase == .code {
            phase = .idle
        }
    }

    /// 把引擎给的端口/TXT 广播到局域网，「设置」才能发现这台可配对的电脑。
    private func advertise(port: UInt16, identifier: String, txt: [String: String]) {
        service?.stop()
        let s = NetService(domain: "local.", type: Self.serviceType, name: identifier, port: Int32(port))
        s.includesPeerToPeer = true
        s.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) }))
        s.publish()
        service = s
    }

    private static func formattedPin(_ raw: String) -> String {
        let digits = raw.filter { $0.isNumber }
        guard digits.count == 6 else { return raw }
        let i = digits.index(digits.startIndex, offsetBy: 3)
        return String(digits[..<i]) + " " + String(digits[i...])
    }

    @ViewBuilder
    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•").foregroundStyle(SLTheme.accent)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
