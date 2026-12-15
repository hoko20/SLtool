import Foundation
import Network
import ZIPFoundation
#if canImport(Darwin)
import Darwin
#endif

/// 原生安装引擎的 Swift 适配层。
///
/// 与 InstallPipeline 的「重签侧载」完全不同：
/// - 重签侧载：解包 → 改 Bundle ID（团队 ID 后缀）→ 本机证书重签 → 安装。
///   因为 Apple 不允许你的账号注册别人的 Bundle ID（9401），才被迫改标识。
/// - 原生安装：把 App Store 下载的 IPA + 购买记录（iTunesMetadata.plist）
///   原样交给系统 installd，保留正版 Bundle ID，不重签，App Store 仍能识别更新。
///
/// 底层是 Rust 静态库导出的 iPadnNative* C 符号，经 SLNativeBridge.h 直接静态链接调用。
/// 之前用 dlsym 按字符串查找，但 iOS 主可执行文件（MH_EXECUTE）在 Release 经
/// STRIP_INSTALLED_PRODUCT 后符号表被 strip，导出 trie 里没有这些符号，dlsym 恒返回 nil，
/// 导致一直误报「当前构建不含原生安装组件」。直接静态链接让链接器在链接期解析符号，
/// 彻底绕开导出表；需要 iOS 17.4+ 与 RPPairing。
enum SLNativeInstaller {

    // MARK: - 数据结构

    struct InstalledApp: Decodable, Equatable, Sendable {
        var installed = false
        var bundleID: String?
        var name: String?
        var version: String?
        var build: String?
        var signer: String?
        var placeholder: Bool?
        var storeItemID: String?
        var storeVersionID: String?
        var hasPurchaseRecord: Bool?
        var manifestInstall: Bool?

        private enum CodingKeys: String, CodingKey {
            case installed, version, build, signer, placeholder, name
            case bundleID = "bundle_id"
            case storeItemID = "store_item_id", storeVersionID = "store_version_id"
            case hasPurchaseRecord = "has_purchase_record"
            case manifestInstall = "manifest_install"
        }

        var recognisedByAppStore: Bool {
            installed && storeItemID != nil && hasPurchaseRecord == true && manifestInstall != true
        }
    }

    struct Outcome: Equatable, Sendable {
        let upgraded: Bool
        let after: InstalledApp?
    }

    enum Phase: Equatable {
        case connecting
        case uploading(Double)
        case installing(Double)
    }

    struct Failure: LocalizedError, Equatable, Sendable {
        let stage: String
        let detail: String
        var errorDescription: String? { SLNativeInstaller.message(stage: stage, detail: detail) }
    }

    // MARK: - C 符号

    // 回调类型直接用桥接头 SLNativeBridge.h 导入的 C typedef，确保与函数签名严格一致。

    /// 配对事件。ready 携带需要广播的端口/标识/TXT；pin 是用户要在「设置」里输入的验证码。
    enum PairEvent: Sendable {
        case ready(port: UInt16, identifier: String, txt: [String: String])
        case connected
        case pin(String)
    }

    /// 原生引擎以静态库直接链接（见 SLNativeBridge.h / build.yml 的 -force_load）。
    /// 只要构建成功，符号就一定在链接产物里——链接器会解析每个直接调用，
    /// 不可能出现「dlsym 运行时找不到」的情况。因此不再做运行时符号探测。
    static let isAvailable = true

    /// 是否支持设备上自助配对（iOS 27+，原生引擎含配对实现）。
    static var pairingIsAvailable: Bool {
        if #available(iOS 27.0, *) { return true }
        return false
    }

    static let minimumSystemVersion = OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 0)

    static func isSystemVersionSupported(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        if version.majorVersion != minimumSystemVersion.majorVersion {
            return version.majorVersion > minimumSystemVersion.majorVersion
        }
        if version.minorVersion != minimumSystemVersion.minorVersion {
            return version.minorVersion > minimumSystemVersion.minorVersion
        }
        return version.patchVersion >= minimumSystemVersion.patchVersion
    }

    /// 设备地址：LocalDevVPN 把本机映射到 10.7.0.1，系统 installd 从这里取包。
    private static let deviceAddress = "10.7.0.1"
    private static let fallbackPort: UInt16 = 49152

    // MARK: - 配对文件

    /// 原生安装只接受 RPPairing（private_key / public_key / identifier）。
    /// SLtool 的 PairingService 已经导入过同一份文件，这里只校验内容再把
    /// 它写到引擎能读的临时路径，用户无需重复导入。
    static func validatePairing(_ content: String) throws {
        guard let data = content.data(using: .utf8),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            throw Failure(stage: "pairing_file", detail: "配对文件不是有效的 plist")
        }
        if plist["HostCertificate"] != nil || plist["DeviceCertificate"] != nil {
            throw Failure(stage: "pairing_file", detail: "这是旧格式的本机配对文件，原生安装需要远程配对（RPPairing）。请在电脑上用 idevice_pair 生成远程配对文件")
        }
        guard (plist["public_key"] as? Data)?.count == 32,
              (plist["private_key"] as? Data)?.count == 32,
              let identifier = plist["identifier"] as? String, !identifier.isEmpty else {
            throw Failure(stage: "pairing_file", detail: "不是有效的远程配对文件：需要 32 字节的 public_key / private_key 和非空 identifier")
        }
    }

    /// 把已导入的 RPPairing 内容写到引擎读取的路径（带文件保护、排除备份）。
    static func preparePairingFile(_ content: String) throws -> URL {
        try validatePairing(content)
        let dir = AppPaths.storeWork.appendingPathComponent("NativeInstall", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("pairing.plist")
        try content.write(to: url, atomically: true, encoding: .utf8)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        try? mutable.setResourceValues(values)
        return url
    }

    // MARK: - 隧道探测

    /// 原生安装前的前置检查：本机回环隧道（LocalDevVPN）是否真的通。
    /// 用短超时 TCP 连设备地址的可达性来判定，隧道没开时立即给出明确提示，
    /// 而不是让用户等一次完整的安装流程走到 connect 阶段才失败。
    /// 注意：这里只判断「隧道通不通」，不判断配对是否有效；配对错误由引擎阶段返回。
    static func probeTunnel(timeout: TimeInterval = 2.0) async -> Bool {
        let port = await resolvePort(timeout: min(timeout, 2.5))
        return await withCheckedContinuation { continuation in
            // Port(rawValue:) 对越界取值返回 nil；单测/异常端口下不能靠 ! 崩溃。
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                continuation.resume(returning: false)
                return
            }
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(deviceAddress),
                                               port: nwPort)
            let connection = NWConnection(to: endpoint, using: .tcp)
            var finished = false
            let finish: (Bool) -> Void = { reachable in
                guard !finished else { return }
                finished = true
                connection.cancel()
                continuation.resume(returning: reachable)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed:
                    finish(false)
                default:
                    break
                }
            }
            connection.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }

    /// 隧道未就绪时的统一提示文案。
    static var tunnelHint: String {
        "没有检测到本机回环隧道（LocalDevVPN）。请先打开 LocalDevVPN，等隧道连上后再重试安装。"
    }

    // MARK: - 端口发现

    /// 系统远程配对服务在启动时由 Bonjour 通告，端口不固定。
    /// 先看本机 loopback 上的 _remotepairing._tcp，超时回退到 49152。
    private static func resolvePort(timeout: TimeInterval = 2.5) async -> UInt16 {
        await withCheckedContinuation { continuation in
            let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: .tcp)
            var finished = false
            var probed = false
            var probe: NWConnection?
            let finish: (UInt16) -> Void = { port in
                guard !finished else { return }
                finished = true
                // 断开双向捕获环（handler -> finish -> browser/probe），并主动取消在途对象。
                browser.browseResultsChangedHandler = nil
                probe?.stateUpdateHandler = nil
                probe?.cancel()
                browser.cancel()
                continuation.resume(returning: port)
            }
            browser.browseResultsChangedHandler = { results, _ in
                // 回调会随结果增减少次触发，只探测一次，避免每次都新建连接造成泄漏。
                guard !probed else { return }
                // 优先选 loopback 接口上的记录，那才是「本机」的配对服务，
                // 同一局域网里别处的设备也通告同名服务。
                let services = results.filter { if case .service = $0.endpoint { return true }; return false }
                let own = services.first { $0.interfaces.contains { $0.type == .loopback } }
                guard let first = own ?? services.first else { return }
                probed = true
                let connection = NWConnection(to: first.endpoint, using: .tcp)
                probe = connection
                connection.stateUpdateHandler = { [weak connection] state in
                    switch state {
                    case .ready, .waiting, .preparing:
                        if let endpoint = connection?.currentPath?.remoteEndpoint,
                           case .hostPort(_, let port) = endpoint {
                            finish(port.rawValue)
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: .global())
            }
            browser.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(fallbackPort) }
        }
    }

    // MARK: - 请求构造

    private static func request(bundleID: String,
                                pairingFile: URL,
                                port: UInt16,
                                package: URL? = nil,
                                metadata: Data? = nil) throws -> String {
        guard isAvailable else { throw Failure(stage: "unavailable", detail: "当前构建不包含原生安装组件") }
        guard isSystemVersionSupported() else { throw Failure(stage: "os", detail: "原生安装需要 iOS 17.4 及以上") }
        guard FileManager.default.fileExists(atPath: pairingFile.path) else {
            throw Failure(stage: "pairing_file", detail: "找不到配对文件，请重新导入")
        }
        guard !bundleID.isEmpty else { throw Failure(stage: "package", detail: "安装包缺少 Bundle ID") }

        var body: [String: Any] = [
            "pairing_file": pairingFile.path,
            "host": deviceAddress,
            "port": Int(port),
            "bundle_id": bundleID,
            "hostname": "SLtool"
        ]
        if let package { body["ipa"] = package.path }
        if let metadata { body["metadata"] = metadata.base64EncodedString() }
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private struct Reply: Decodable {
        let ok: Bool
        let stage: String?
        let message: String?
        let upgraded: Bool?
        let app: InstalledApp?
        let apps: [InstalledApp]?
        let after: InstalledApp?
        let pairingBase64: String?
        let deviceName: String?

        private enum CodingKeys: String, CodingKey {
            case ok, stage, message, upgraded, app, apps, after
            case pairingBase64 = "pairing_file"
            case deviceName = "device_name"
        }
    }

    private static func decode(_ pointer: UnsafeMutablePointer<CChar>?) throws -> Reply {
        guard let pointer else { throw Failure(stage: "reply", detail: "引擎没有返回数据") }
        defer { iPadnNativeFree(pointer) }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(String(cString: pointer).utf8)) else {
            throw Failure(stage: "reply", detail: "无法解析引擎返回数据")
        }
        if !reply.ok {
            if reply.stage == "cancelled" { throw CancellationError() }
            throw Failure(stage: reply.stage ?? "unknown", detail: reply.message ?? "")
        }
        return reply
    }

    /// 一次性 continuation 包装：阻塞线程与超时定时器可能同时完成，
    /// 用锁确保只 resume 一次，避免重复 resume 直接崩溃。
    private final class OnceBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
        func resolve(_ result: Result<T, Error>) {
            lock.lock()
            guard let c = continuation else { lock.unlock(); return }
            continuation = nil
            lock.unlock()
            switch result {
            case .success(let value): c.resume(returning: value)
            case .failure(let error): c.resume(throwing: error)
            }
        }
    }

    /// 阻塞的 Rust FFI 放到独立线程：Swift 协作线程池栈较小，
    /// userspace TCP tunnel 建立时会溢出；同时也避免卡住主线程。
    /// `timeout` 用于只读查询（如列出已装应用）：Rust 侧某些情况下会一直阻塞，
    /// 加超时后界面能给出明确提示而不是永远转圈。安装本身不加超时（大包上传本来就慢）。
    private static func runBlocking<T: Sendable>(timeout: TimeInterval? = nil,
                                                  _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let box = OnceBox<T>(continuation)
            let thread = Thread {
                do { box.resolve(.success(try work())) }
                catch { box.resolve(.failure(error)) }
            }
            thread.name = "SLtool.NativeInstaller"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 4 * 1024 * 1024
            thread.start()
            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    box.resolve(.failure(Failure(stage: "timeout", detail: "查询超时")))
                }
            }
        }
    }

    // MARK: - 操作

    /// 查询系统里某个 Bundle ID 的安装状态，也用作通道连通性检查。
    static func lookup(bundleID: String, pairingFile: URL) async throws -> InstalledApp {
        let port = await resolvePort()
        let body = try request(bundleID: bundleID, pairingFile: pairingFile, port: port)
        return try await runBlocking {
            let reply = try decode(body.withCString { iPadnNativeLookup($0) })
            guard let app = reply.app else { throw Failure(stage: "reply", detail: "缺少应用信息") }
            return app
        }
    }

    /// 把购买记录的 softwareVersionExternalIdentifier 抬高到无法匹配的版本号，
    /// 让 App Store 认为已安装版本最新，从而阻止自动更新覆盖侧载版本。
    static func blockedMetadata(of package: URL) -> Data? {
        guard let archive = try? Archive(url: package, accessMode: .read),
              let entry = archive["iTunesMetadata.plist"],
              entry.uncompressedSize < 4 * 1024 * 1024 else { return nil }
        var data = Data()
        _ = try? archive.extract(entry) { data.append($0) }
        guard var record = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return nil }
        record["softwareVersionExternalIdentifier"] = 2_000_000_000
        return try? PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
    }

    /// 读取本机已安装应用（只读，不改变任何东西）。需要原生组件 + RPPairing。
    static func installedApps(pairingFile: URL) async throws -> [InstalledApp] {
        let port = await resolvePort()
        let body = try request(bundleID: "*", pairingFile: pairingFile, port: port)
        return try await runBlocking(timeout: 15) {
            let reply = try decode(body.withCString { iPadnNativeList($0) })
            guard let apps = reply.apps else { throw Failure(stage: "reply", detail: "缺少应用列表") }
            return apps
        }
    }

    // MARK: - 设备上自助配对（iOS 27+）

    /// 配对结果：base64 编码的 RPPairing plist + 设备名。
    struct PairResult: Sendable {
        let pairingBase64: String
        let deviceName: String
    }

    private final class PairCallbackBox: @unchecked Sendable {
        let handler: @Sendable (PairEvent) -> Void
        init(_ handler: @escaping @Sendable (PairEvent) -> Void) { self.handler = handler }
    }

    private static let pairTrampoline: SLNativePairEventCallback = { context, kind, payload in
        guard let context else { return }
        let box = Unmanaged<PairCallbackBox>.fromOpaque(context).takeUnretainedValue()
        let text = payload.map { String(cString: $0) } ?? ""
        switch kind {
        case 0: // ready
            guard let data = text.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            let port = (obj["port"] as? NSNumber)?.uint16Value ?? 0
            let identifier = obj["identifier"] as? String ?? ""
            let txt = (obj["txt"] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
            box.handler(.ready(port: port, identifier: identifier, txt: txt))
        case 1: box.handler(.connected)
        case 2: box.handler(.pin(text))
        default: break
        }
    }

    /// 让本机作为「电脑」被系统「设置 → 隐私与安全性 → 开发者模式」配对，生成 RPPairing。
    /// 阻塞直到配对完成/取消/超时（引擎 300 秒）。事件通过 onEvent 回传（可能来自非主线程）。
    static func pair(name: String, onEvent: @escaping @Sendable (PairEvent) -> Void) async throws -> PairResult {
        guard pairingIsAvailable else {
            throw Failure(stage: "unavailable", detail: "设备上自助配对需要 iOS 27 及以上，且包含原生配对组件")
        }
        let body = String(decoding: try JSONSerialization.data(withJSONObject: ["name": name]), as: UTF8.self)
        let box = Unmanaged.passRetained(PairCallbackBox(onEvent))
        defer { box.release() }
        return try await runBlocking {
            let reply = try decode(body.withCString { iPadnNativePair($0, pairTrampoline, box.toOpaque()) })
            return PairResult(pairingBase64: reply.pairingBase64 ?? "", deviceName: reply.deviceName ?? "")
        }
    }

    /// 中止正在等待的配对。
    static func cancelPairing() { iPadnNativePairCancel() }

    /// 把配对生成的 RPPairing plist 数值写入本地并导入到账号体系。
    /// 返回的 URL 可直接供原生安装 / 侧载复用。
    static func importPairing(base64: String) throws -> URL {
        guard let data = Data(base64Encoded: base64), !data.isEmpty else {
            throw Failure(stage: "pairing_file", detail: "配对结果是空的")
        }
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            // 引擎给的是 plist 字节（binary/XML），直接落盘也行，但仍校验一下是 plist。
            throw Failure(stage: "pairing_file", detail: "配对结果不是有效的 plist")
        }
        guard (plist["public_key"] as? Data)?.count == 32,
              (plist["private_key"] as? Data)?.count == 32 else {
            throw Failure(stage: "pairing_file", detail: "配对结果缺少有效的密钥")
        }
        let dir = AppPaths.storeWork.appendingPathComponent("NativeInstall", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("pairing.plist")
        try data.write(to: url, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        try? mutable.setResourceValues(values)
        return url
    }

    /// 原生安装：正版 IPA + 购买记录原样交给系统 installd，不重签。
    static func install(package: URL,
                        bundleID: String,
                        pairingFile: URL,
                        blockUpdates: Bool = false,
                        progress: @escaping @Sendable (Phase) -> Void) async throws -> Outcome {
        let port = await resolvePort()
        let metadata = blockUpdates ? blockedMetadata(of: package) : nil
        let body = try request(bundleID: bundleID, pairingFile: pairingFile, port: port,
                               package: package, metadata: metadata)

        final class ProgressBox: @unchecked Sendable {
            let handler: @Sendable (Phase) -> Void
            init(_ handler: @escaping @Sendable (Phase) -> Void) { self.handler = handler }
        }
        let box = Unmanaged.passRetained(ProgressBox(progress))
        defer { box.release() }

        return try await runBlocking {
            let callback: SLNativeProgressCallback = { context, phase, done, total in
                guard let context else { return }
                let fraction = total > 0 ? min(1, Double(done) / Double(total)) : 0
                let handler = Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue().handler
                switch phase {
                case 1: handler(.uploading(fraction))
                case 2: handler(.installing(fraction))
                default: handler(.connecting)
                }
            }
            let reply = try decode(body.withCString { iPadnNativeInstall($0, callback, box.toOpaque()) })
            return Outcome(upgraded: reply.upgraded ?? false, after: reply.after)
        }
    }

    static func cancel() { iPadnNativeCancel() }

    // MARK: - 错误文案

    static func message(stage: String, detail: String) -> String {
        let lower = detail.lowercased()
        switch stage {
        case "unavailable":
            return "当前版本不包含原生安装组件。请在 GitHub Actions 重新构建，或在设置里改用重签安装。"
        case "os":
            return "原生安装需要 iOS 17.4 及以上系统。当前系统请改用重签安装。"
        case "connect", "pairing_file", "pairing", "tunnel":
            if lower.contains("pair") || lower.contains("srp") || lower.contains("auth") {
                return "配对没有完成，请确认配对文件有效后重试。"
            }
            return "无法连接本机安装通道：请连接 LocalDevVPN、保持 Wi-Fi 开启，然后重试。若在其他代理/VPN 下，需先切换到 LocalDevVPN。"
        case "timeout":
            return "读取本机应用超时。请确认 LocalDevVPN 隧道已连上、配对文件有效，然后点右上角重试。"
        case "package":
            return "无法读取安装包，请重新下载。"
        case "upload":
            return lower.contains("nospace") || lower.contains("no space")
                ? "设备存储空间不足，无法安装。"
                : "安装包传输中断，请保持 LocalDevVPN 连接后重试。"
        case "install":
            if lower.contains("applicationverificationfailed") || lower.contains("verification") {
                return "系统无法验证这个安装包：请用下载该 App 的 Apple ID 在系统「App Store」登录一次，然后重试。"
            }
            if lower.contains("downgrade") { return "设备上已安装更新版本，系统不允许降级覆盖。" }
            if lower.contains("notenoughspace") || lower.contains("no space") { return "设备存储空间不足，无法安装。" }
            return detail.isEmpty ? "系统安装失败：未知错误" : "系统安装失败：\(String(detail.prefix(160)))"
        default:
            return detail.isEmpty ? "原生安装失败（\(stage)）" : "原生安装失败（\(stage)）：\(String(detail.prefix(160)))"
        }
    }
}
