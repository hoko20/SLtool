import Foundation
import Combine
import UIKit
import Darwin
import Minimuxer
import MinimuxerCommon

/// JIT 启用失败的分类，供 UI 给出针对性提示。
///
/// SLtool 部署目标为 iOS 26，底层走 rppairing 的 debug proxy：
/// attach 前必须能找到目标进程；TXM 机型还需要调试器在 App 运行期间
/// 响应其内存准备断点，单纯的 attach-then-detach 只完成调试附加，
/// 并不等于真正拿到可写可执行内存。
enum JITFailure: LocalizedError {
    /// 目标 App 尚未运行（底层 "App is not running"）。
    case appNotRunning(app: String)
    /// 设备通道 / LocalDevVPN 不可用。
    case tunnel(String)
    /// attach 被系统拒绝或超时。
    case attachRejected(reason: String, requiresTXM: Bool)
    /// 其它未分类错误。
    case unknown(String)

    var errorDescription: String? {
        switch self {
        case .appNotRunning(let app):
            return "「\(app)」还没有运行。请先打开它并切到后台，再点「启用 JIT」。"
        case .tunnel(let text):
            return "设备通道不可用：\(text)。请确认 LocalDevVPN 已连接。"
        case .attachRejected(let reason, let requiresTXM):
            if requiresTXM {
                return "调试器附加失败。本机属于 TXM 机型，必须在 App 启动时由调试器响应内存准备请求；当前轻量 attach 方式无法完成该握手。\(reason)"
            }
            return "系统拒绝了调试附加。请确认开发者模式已开启、配对文件有效、App 带 get-task-allow 签名。\(reason)"
        case .unknown(let text):
            return "JIT 启用失败：\(text)"
        }
    }
}

/// 当前设备是否需要 TXM 的运行期内存准备协议。
///
/// 移植判断用：A15/M2（iPhone14,x / iPad14,x）在 iOS 26 起需要，
/// iOS 27 起除 2020 iPad Pro（iPad8,9~8,12）外都需要。
/// SLtool 部署目标就是 iOS 26，因此不写任何 iOS 25 及以下的分支。
enum JITDeviceCapability {
    static var requiresTXMPreparation: Bool {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        guard let model = machineModel() else { return major >= 27 }
        return requiresTXMPreparation(model: model, osMajorVersion: major)
    }

    static func requiresTXMPreparation(model: String, osMajorVersion: Int) -> Bool {
        let family = model.prefix { $0.isLetter }
        let numbers = model.dropFirst(family.count).split(separator: ",").compactMap { Int($0) }
        guard numbers.count == 2 else { return osMajorVersion >= 27 }
        let (major, minor) = (numbers[0], numbers[1])
        if osMajorVersion >= 27 {
            return !(family == "iPad" && major == 8 && (9...12).contains(minor))
        }
        switch family {
        case "iPhone", "iPad": return major >= 14
        default: return false
        }
    }

    private static func machineModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.machine", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

/// 隧道参数（由 minimuxer 在连接过程中回填）
final class TunnelConfig: @unchecked Sendable {
    var tunnelIfaceIp: String?
    var tunnelIfaceSubnetMask: String?
    var tunnelPeerIp: String?
    var tunnelPeerSubnetMask: String?
    var tunnelPeerReachable = false
    var overrideTunnelPeerIp = ""
    var overrideTunnelPeerReachable = false
    var remoteServerIp = "10.7.0.1"
    var remoteReachable = false
    var useLocalVPN = true
}

/// 设备通道：启动 minimuxer、挂载 DDI、安装/卸载应用。
@MainActor
final class DeviceService: ObservableObject {
    static let shared = DeviceService()

    enum State: Equatable {
        case idle
        case connecting
        case ready
        case failed(String)

        var text: String {
            switch self {
            case .idle: return "未连接"
            case .connecting: return "连接中…"
            case .ready: return "已连接"
            case .failed(let reason): return "连接失败：\(reason)"
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var udid: String?

    private let config = TunnelConfig()
    /// 持有通知订阅（替代丢弃 token 的 addObserver），避免重复注册时回调叠加。
    private var cancellables = Set<AnyCancellable>()
    private var didStart = false
    /// 当前连接使用的配对内容，换了配对文件必须重建通道
    private var activePairing: String?
    /// 最近一次成功连接用的配对与设置：注入失败重建通道时直接复用
    private var lastPairing: PairingFile?
    private var lastSettings: Settings?

    private init() {
        // 上一次连接失败的红字不应该一直挂到下次手动重试：
        // 用户切出去打开 LocalDevVPN 再回来时，状态应回到「未连接」，
        // 由下一次连接给出新的结论，而不是继续显示旧错误。
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if case .failed = self.state {
                    self.state = .idle
                    LogStore.shared.info("回到前台，清除上一次设备连接失败状态")
                }
            }
            .store(in: &cancellables)
    }

    var isReady: Bool { state == .ready }

    func connect(pairing: PairingFile, settings: Settings) async throws -> String {
        lastPairing = pairing
        lastSettings = settings

        if activePairing != pairing.content {
            LogStore.shared.info("配对文件已变化，重建设备通道")
            didStart = false
            state = .idle
            self.udid = nil
            activePairing = pairing.content
        }

        if state == .ready, let udid { return udid }
        state = .connecting

        do {
            await bind(settings: settings)
            Minimuxer.shared.set(MinimuxerParams(deviceProbeTimeout: settings.deviceProbeTimeout))

            if !didStart {
                // 之前可能已启动过（换配对 / 退出登录后再连），先彻底停掉再重建
                try? await Minimuxer.shared.core.stop()
                try? await Minimuxer.shared.emproxy.stop()

                // 与 SideStore 一致：默认不启 EMProxy，走 LocalDevVPN 提供的真实隧道；
                // 只有显式打开 enableEMP 时才在本机起回环代理
                if settings.enableEMP {
                    let peer = settings.overrideTunnelPeerIP.isEmpty
                        ? (config.tunnelPeerIp ?? "")
                        : settings.overrideTunnelPeerIP
                    Minimuxer.shared.emproxy.setHandshakeClient(host: peer,
                                                                port: MinimuxerConstants.lockdowndPort,
                                                                enabled: !peer.isEmpty)
                    LogStore.shared.info("启动本机 EMProxy…")
                    try await Minimuxer.shared.emproxy.start()
                } else {
                    LogStore.shared.info("使用 LocalDevVPN 隧道（未启用 EMProxy）")
                }

                LogStore.shared.info("启动设备通道…（\(pairing.modeText)）")
                do {
                    try await Minimuxer.shared.core.start(pairingFile: pairing.content,
                                                          mountPath: AppPaths.documents.path)
                } catch {
                    // 远程配对偶发握手失败，等一秒重试一次（对应 SideStore 的 withRemotePairingRetry）
                    guard pairing.isRemote else { throw error }
                    LogStore.shared.warn("远程配对握手失败，1.5 秒后重试：\(error.localizedDescription)")
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    try await Minimuxer.shared.core.start(pairingFile: pairing.content,
                                                          mountPath: AppPaths.documents.path)
                }
                didStart = true
            }

            try await waitUntilReady()

            let id = try await Minimuxer.shared.core.fetchUDID()
            try await Minimuxer.shared.core.mountDDI(docsPath: AppPaths.documents.path)

            udid = id
            state = .ready
            LogStore.shared.info("设备已连接 UDID \(id)")
            return id
        } catch {
            didStart = false
            let text = describe(error)
            state = .failed(text)
            LogStore.shared.error("设备连接失败：\(text)")
            throw SLToolError.deviceUnavailable(text)
        }
    }

    /// - Parameter onUploaded: IPA 完整上传后、下发安装指令前调用。
    ///   自身覆盖安装要用它在 installd 接管前让出前台；普通安装传 nil。
    func install(ipaData: Data, bundleID: String, onUploaded: (() -> Void)? = nil) async throws {
        LogStore.shared.info("上传 IPA（\(ipaData.count / 1024) KB）")
        try await Minimuxer.shared.core.sendIpaAfc(bundleId: bundleID, ipaBytes: ipaData)
        // 必须等 IPA 完整上传再让出前台。之前用固定 2.5 秒定时挂起：
        // 几十 MB 的包 AFC 上传常常超过 2.5 秒，App 在上传中途被冻住，
        // installd 拿到不完整的包 → "This action could not be completed (-22410)"。
        onUploaded?()
        LogStore.shared.info("设备开始安装 \(bundleID)")
        try await Minimuxer.shared.core.installIpa(bundleId: bundleID)
        LogStore.shared.info("安装完成 \(bundleID)")
    }

    /// 只把描述文件装进设备的 Profile 数据库（misagent），不重装应用。
    /// 这是 Gnoix / SideStore 的经典刷新方式：应用本体和签名都不动。
    func installProvisioningProfile(_ data: Data) async throws {
        LogStore.shared.info("注入描述文件（\(data.count / 1024) KB）")
        do {
            try await Minimuxer.shared.core.installProvisioningProfile(profile: data)
        } catch {
            // iOS 26 上 misagent 的写入会话常常是一次性的：第一次成功后连接还挂着，
            // 但再次写入会被直接拒绝。把整条隧道停掉重建，多数情况下能恢复。
            LogStore.shared.warn("描述文件注入被拒绝，重建通道后重试一次：\(error.localizedDescription)")
            try await reconnectTunnel()
            try await Minimuxer.shared.core.installProvisioningProfile(profile: data)
            LogStore.shared.info("重建通道后描述文件注入成功")
        }
        LogStore.shared.info("描述文件已注入")
    }

    /// 注入失败后的自愈：停掉通道再按上次的配对/设置重新连接。
    /// 只重建通道，不改配对文件；仍失败时由调用方回退到覆盖安装。
    func reconnectTunnel() async throws -> String {
        guard let pairing = lastPairing, let settings = lastSettings else {
            throw SLToolError.deviceUnavailable("没有可重连的设备通道")
        }
        didStart = false
        state = .idle
        udid = nil
        try? await Minimuxer.shared.core.stop()
        try? await Minimuxer.shared.emproxy.stop()
        // 给系统一点时间释放旧的 misagent / RSD 会话，立刻重连容易撞回同一个拒绝。
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        return try await connect(pairing: pairing, settings: settings)
    }

    /// 为已安装应用启用 JIT（attach 调试器后由系统放开内存限制）。
    ///
    /// SLtool 部署目标 iOS 26，底层走 rppairing 的 debug proxy。调用方须先启动目标 App
    /// 并让它留在后台——attach 前底层要按 bundle id 找到运行中的进程，否则会失败。
    /// 通道层保留一次"重建通道重试"（隧道漂移是真实的通道问题，与系统版本无关）。
    ///
    /// 注意：返回的"成功"只代表 debugserver attach 成功。TXM 机型还需要 App 自己在
    /// 运行期发内存准备请求并由调试器应答，当前轻量通道不提供这段会话服务。
    @discardableResult
    func enableJIT(bundleID: String, appName: String = "", waitForProcess: Bool = false) async throws -> Bool {
        // state == .ready 只说明"上次连接成功"，隧道此刻可能已经断了。
        // 用一次轻量探测确认设备真可达；关掉 WiFi-only 检查以兼容数据网。
        switch await Minimuxer.shared.core.isReady(withNetworkCheck: false, withDDIMountCheck: false) {
        case .success(true):
            break
        case .success(false):
            throw JITFailure.tunnel("设备无响应")
        case .failure(let error):
            throw JITFailure.tunnel(error.localizedDescription)
        }

        let requiresTXM = JITDeviceCapability.requiresTXMPreparation
        // 主动 JIT（用户点了按钮，App 刚被拉起）多给两次进程可见性等待；
        // 容器启动里的宿主 attach 仍只做一次通道重建，不拖慢 guest 启动。
        let attempts = waitForProcess ? 3 : 2
        var lastError: Error?
        for attempt in 0..<attempts {
            do {
                try await Minimuxer.shared.core.debugApp(appId: bundleID)
                if requiresTXM {
                    LogStore.shared.warn("\(bundleID) 调试附加完成，但本机需要 TXM 内存准备；当前轻量 JIT 不保证生效")
                } else {
                    LogStore.shared.info("已为 \(bundleID) 启用 JIT（第 \(attempt + 1) 次尝试）")
                }
                return requiresTXM == false
            } catch {
                lastError = error
                let reason = error.localizedDescription
                // 目标进程刚打开时可能还没被 debug proxy 看见；用户主动触发的
                // JIT 流程给几次短暂等待，容器启动的宿主 attach 保持原行为。
                if reason.localizedCaseInsensitiveContains("not running") {
                    if waitForProcess && attempt < attempts - 1 {
                        LogStore.shared.info("\(bundleID) 尚未进入调试可见状态，等待后重试（\(attempt + 1)/\(attempts - 1)）")
                        try? await Task.sleep(nanoseconds: 700_000_000)
                        continue
                    }
                    throw JITFailure.appNotRunning(app: appName.isEmpty ? bundleID : appName)
                }
                guard attempt == 0 else { break }
                LogStore.shared.warn("JIT attach 失败，重建设备通道后重试：\(reason)")
                // 换一条全新的调试通道，规避 RPPairing 端口漂移。
                try? await reconnectTunnel()
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
        }
        // 走到这里说明 attach 两次都失败：归类为系统拒绝 attach。
        throw JITFailure.attachRejected(reason: lastError?.localizedDescription ?? "未知原因",
                                        requiresTXM: requiresTXM)
    }

    /// 当前正在运行的 TXM JIT 会话。切换 App 时可主动结束。
    private var txmJITHandle: SLTXMJITSessionHandle?

    /// 以完整 TXM 协议为 App 启用 JIT：调试器挂起启动 App、保持 attach 并应答
    /// 内存准备请求。仅 TXM 机型调用；会话内部会 kill_existing 再挂起启动，
    /// 因此调用前不要手动 openApp。
    func startTXMJIT(
        bundleID: String,
        appName: String,
        jitProtocol: SLJITProtocol = .universal,
        onEvent: @escaping @Sendable (SLTXMJITEvent) -> Void
    ) async throws {
        switch await Minimuxer.shared.core.isReady(withNetworkCheck: false, withDDIMountCheck: false) {
        case .success(true):
            break
        case .success(false):
            throw JITFailure.tunnel("设备无响应")
        case .failure(let error):
            throw JITFailure.tunnel(error.localizedDescription)
        }
        // 同一时刻只允许一个 TXM 会话：新会话会 kill_existing，旧会话先结束。
        txmJITHandle?.stop()
        txmJITHandle = nil
        let handle = try await Minimuxer.shared.core.startTXMJITSession(
            bundleID: bundleID,
            appName: appName,
            jitProtocol: jitProtocol,
            onEvent: onEvent
        )
        txmJITHandle = handle
        LogStore.shared.info("已为 \(bundleID) 启动 TXM JIT 会话（\(jitProtocol.rawValue)）")
    }

    /// 主动结束当前 TXM JIT 会话（杀掉被调试的 App 让调试器安全 detach）。
    func stopTXMJIT() {
        txmJITHandle?.stop()
        txmJITHandle = nil
    }

    func remove(bundleID: String) async throws {
        try await Minimuxer.shared.core.removeApp(bundleId: bundleID)
        LogStore.shared.info("已卸载 \(bundleID)")
    }

    // MARK: - 应用数据容器（AFC 只读）

    /// 列出某个 App 数据容器里的条目。path 是相对容器根的路径（"" 为根）。
    func listAppData(bundleID: String, path: String) async throws -> [String] {
        try await Minimuxer.shared.core.afcListDirectory(bundleId: bundleID, path: path)
    }

    func readAppData(bundleID: String, path: String) async throws -> Data {
        try await Minimuxer.shared.core.afcReadFile(bundleId: bundleID, path: path)
    }

    func appDataInfo(bundleID: String, path: String) async throws -> (isDirectory: Bool, fileSize: Int64) {
        try await Minimuxer.shared.core.afcGetFileInfo(bundleId: bundleID, path: path)
    }

    func reset() {
        state = .idle
        udid = nil
        didStart = false
        activePairing = nil
    }

    private func waitUntilReady() async throws {
        var lastError = "未知错误"
        for attempt in 0..<6 {
            // 关掉 minimuxer 内部的 withNetworkCheck：它只认 isWifiSatisfied（主路径是 WiFi），
            // 蜂窝数据下即使 LocalDevVPN 的 utun 隧道已建立也会被误判成 noConnection。
            // 真正的设备可达性由 isReady 后面的 endpoint.ip() + testDeviceConnection(ifaddr:)
            // 做 TCP 端口探测，那个才是准确判断；这一步多余的 WiFi 检查会挡住数据网续签。
            let result = await Minimuxer.shared.core.isReady(withNetworkCheck: false, withDDIMountCheck: false)
            switch result {
            case .success(true):
                return
            case .success(false):
                lastError = "设备无响应"
            case .failure(let error):
                lastError = describe(error)
            }
            if attempt < 5 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        throw SLToolError.deviceUnavailable(lastError)
    }

    private func bind(settings: Settings) async {
        config.useLocalVPN = settings.useLocalVPN
        config.overrideTunnelPeerIp = settings.overrideTunnelPeerIP
        config.remoteServerIp = settings.remoteServerIP

        let binding = ConnectionConfigBinding(
            setTunnelIfaceIp: { [config] value in config.tunnelIfaceIp = value },
            setTunnelPeerIp: { [config] value in config.tunnelPeerIp = value },
            setTunnelPeerSubnetMask: { [config] value in config.tunnelPeerSubnetMask = value },
            setTunnelPeerReachable: { [config] value in config.tunnelPeerReachable = value },
            setTunnelIfaceSubnetMask: { [config] value in config.tunnelIfaceSubnetMask = value },
            getRemoteServerIp: { [config] in config.remoteServerIp },
            setRemoteReachable: { [config] value in config.remoteReachable = value },
            getOverrideTunnelPeerIp: { [config] in config.overrideTunnelPeerIp },
            setOverrideTunnelPeerReachable: { [config] value in config.overrideTunnelPeerReachable = value },
            getConnectionMode: { [config] in config.useLocalVPN ? .localVPN : .remoteServer },
            resolveServicePort: nil
        )
        await Minimuxer.shared.core.bindConnectionConfig(binding)
    }

    private func describe(_ error: Error) -> String {
        let raw: String
        if let minimuxerError = error as? MinimuxerError {
            raw = Minimuxer.shared.core.describeError(minimuxerError)
        } else {
            raw = error.localizedDescription
        }

        if raw.contains("NoVPN") || raw.localizedCaseInsensitiveContains("utun interface") {
            return "没有检测到 LocalDevVPN 的隧道。请先打开 LocalDevVPN 并等它连上，再回到这里重试"
        }
        if raw.contains("DownloadImage") || raw.localizedCaseInsensitiveContains("Failed to download file") {
            return "下载开发者磁盘镜像（DDI）失败，通常是访问 GitHub 受限。到「设置 → 连接与高级」把 DDI 镜像切成 ghproxy 或填自定义前缀后重试"
        }
        if raw.contains("NoDevice") || raw.localizedCaseInsensitiveContains("tunnel peer IP") {
            // 隧道其实已经建起来、但对端地址不对时也会报这个错。
            // 提示里同时给出两个检查点，别再让用户以为只是"没开 VPN"。
            return "找不到设备地址 · 确认 LocalDevVPN 隧道已连上、覆盖 IP 为 10.7.0.1 后点重试"
        }
        return raw
    }
}