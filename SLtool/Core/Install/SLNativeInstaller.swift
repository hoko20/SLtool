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
/// 底层是 Rust 静态库导出的 iPadnNative* 符号，通过 dlsym 解析。库不存在时
/// isAvailable = false，界面给出明确提示而不是崩溃。需要 iOS 17.4+ 与 RPPairing。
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

    private typealias ProgressFunction = @convention(c) (UnsafeMutableRawPointer?, Int32, UInt64, UInt64) -> Void
    private typealias InstallFunction = @convention(c) (UnsafePointer<CChar>, ProgressFunction?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?
    private typealias LookupFunction = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias CancelFunction = @convention(c) () -> Void
    private typealias FreeFunction = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    private typealias PairEventFunction = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Void
    private typealias PairFunction = @convention(c) (UnsafePointer<CChar>, PairEventFunction?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?

    /// 配对事件。ready 携带需要广播的端口/标识/TXT；pin 是用户要在「设置」里输入的验证码。
    enum PairEvent: Sendable {
        case ready(port: UInt16, identifier: String, txt: [String: String])
        case connected
        case pin(String)
    }

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle = dlopen(nil, RTLD_NOW), let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    private static let installFunction = symbol("iPadnNativeInstall", as: InstallFunction.self)
    private static let lookupFunction = symbol("iPadnNativeLookup", as: LookupFunction.self)
    private static let listFunction = symbol("iPadnNativeList", as: LookupFunction.self)
    private static let cancelFunction = symbol("iPadnNativeCancel", as: CancelFunction.self)
    private static let freeFunction = symbol("iPadnNativeFree", as: FreeFunction.self)
    private static let pairFunction = symbol("iPadnNativePair", as: PairFunction.self)
    private static let pairCancelFunction = symbol("iPadnNativePairCancel", as: CancelFunction.self)

    /// 当前构建是否包含原生安装引擎。
    /// 只依赖核心必需符号 install + lookup。cancel/free 是可选辅助符号：
    /// free 缺失仅影响 reply 内存释放（泄漏一个 C 字符串，不崩溃），
    /// cancel 缺失仅影响中途取消，均不影响安装本身。
    /// 若把这两个辅助符号也算作必需，链接器一旦裁掉它们，整个原生安装会被误判为不可用。
    static var isAvailable: Bool {
        installFunction != nil && lookupFunction != nil
    }

    /// 是否支持设备上自助配对（iOS 27+，原生引擎含配对符号）。
    static var pairingIsAvailable: Bool {
        guard #available(iOS 27.0, *) else { return false }
        return pairFunction != nil && pairCancelFunction != nil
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

    // MARK: - 端口发现

    /// 系统远程配对服务在启动时由 Bonjour 通告，端口不固定。
    /// 先看本机 loopback 上的 _remotepairing._tcp，超时回退到 49152。
    private static func resolvePort(timeout: TimeInterval = 2.5) async -> UInt16 {
        await withCheckedContinuation { continuation in
            let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: .tcp)
            var finished = false
            let finish: (UInt16) -> Void = { port in
                guard !finished else { return }
                finished = true
                browser.cancel()
                continuation.resume(returning: port)
            }
            browser.browseResultsChangedHandler = { results, _ in
                // 优先选 loopback 接口上的记录，那才是「本机」的配对服务，
                // 同一局域网里别处的设备也通告同名服务。
                let services = results.filter { if case .service = $0.endpoint { return true }; return false }
                let own = services.first { $0.interfaces.contains { $0.type == .loopback } }
                guard let first = own ?? services.first else { return }
                let connection = NWConnection(to: first.endpoint, using: .tcp)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready, .waiting, .preparing:
                        if let endpoint = connection.currentPath?.remoteEndpoint,
                           case .hostPort(_, let port) = endpoint {
                            finish(port.rawValue)
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: .global())
                // 连接拿不到 hostPort 时用 service 记录里的端口兜底。
                // NWEndpoint.service 不直接带端口，这里给一次短延迟后交给超时回退。
                _ = first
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
        defer { freeFunction?(pointer) }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(String(cString: pointer).utf8)) else {
            throw Failure(stage: "reply", detail: "无法解析引擎返回数据")
        }
        if !reply.ok {
            if reply.stage == "cancelled" { throw CancellationError() }
            throw Failure(stage: reply.stage ?? "unknown", detail: reply.message ?? "")
        }
        return reply
    }

    /// 阻塞的 Rust FFI 放到独立线程：Swift 协作线程池栈较小，
    /// userspace TCP tunnel 建立时会溢出；同时也避免卡住主线程。
    private static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
            thread.name = "SLtool.NativeInstaller"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 4 * 1024 * 1024
            thread.start()
        }
    }

    // MARK: - 操作

    /// 查询系统里某个 Bundle ID 的安装状态，也用作通道连通性检查。
    static func lookup(bundleID: String, pairingFile: URL) async throws -> InstalledApp {
        let port = await resolvePort()
        let body = try request(bundleID: bundleID, pairingFile: pairingFile, port: port)
        return try await runBlocking {
            guard let lookupFunction else { throw Failure(stage: "unavailable", detail: "原生组件不可用") }
            let reply = try decode(body.withCString { lookupFunction($0) })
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
        return try await runBlocking {
            guard let listFunction else { throw Failure(stage: "unavailable", detail: "原生组件不可用") }
            let reply = try decode(body.withCString { listFunction($0) })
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

    private static let pairTrampoline: PairEventFunction = { context, kind, payload in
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
            guard let pairFunction else { throw Failure(stage: "unavailable", detail: "原生配对组件不可用") }
            let reply = try decode(body.withCString { pairFunction($0, pairTrampoline, box.toOpaque()) })
            return PairResult(pairingBase64: reply.pairingBase64 ?? "", deviceName: reply.deviceName ?? "")
        }
    }

    /// 中止正在等待的配对。
    static func cancelPairing() { pairCancelFunction?() }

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
            guard let installFunction else { throw Failure(stage: "unavailable", detail: "原生组件不可用") }
            let callback: ProgressFunction = { context, phase, done, total in
                guard let context else { return }
                let fraction = total > 0 ? min(1, Double(done) / Double(total)) : 0
                let handler = Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue().handler
                switch phase {
                case 1: handler(.uploading(fraction))
                case 2: handler(.installing(fraction))
                default: handler(.connecting)
                }
            }
            let reply = try decode(body.withCString { installFunction($0, callback, box.toOpaque()) })
            return Outcome(upgraded: reply.upgraded ?? false, after: reply.after)
        }
    }

    static func cancel() { cancelFunction?() }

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
