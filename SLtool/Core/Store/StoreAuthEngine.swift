import Foundation
import CryptoKit
import ZIPFoundation

/// 商店登录引擎（接口层 + SAP 运行时准备）。
///
/// 真正的 Apple 登录要过 SAP 设备验证：在 WKWebView 里跑一套 WASM 运行时（约 55MB），
/// 由它生成设备证明，再调用 Apple 的 authenticate 接口换 dsid + passwordToken。
/// 该运行时体积大，按用户选择「首次登录时联网下载」，不打包进 App。
///
/// 本文件负责：运行时地址的解析、下载、SHA256 校验、解压到持久目录，
/// 并定义登录接口供 UI 调用；具体的 SAP/WASM 签名与 Apple 鉴权在后续接入。
final class StoreAuthEngine {
    static let shared = StoreAuthEngine()
    private init() {}

    // MARK: - 运行时地址

    /// 内置默认下载地址。留空表示必须由用户在商店设置里填自定义地址。
    /// 用户建好 GitHub Release 后，也可以在源码里填这里作为开箱即用的默认值。
    static let builtinRuntimeURL = ""

    /// 当前生效的运行时地址：优先用户的自定义地址，其次内置默认。
    static var sapRuntimeURL: String {
        let custom = StoreSettingsStore.shared.settings.trimmedRuntimeURL
        return custom.isEmpty ? builtinRuntimeURL : custom
    }

    /// 运行时解压后的落点（持久，可手动清理）。
    static var sapRuntimeDirectory: URL {
        AppPaths.store.appendingPathComponent("SAPRuntime", isDirectory: true)
    }

    /// 运行时下载中的临时 zip（StoreWork，冷启动会清）。
    private static var runtimeZipURL: URL {
        AppPaths.storeWork.appendingPathComponent("sap-runtime.zip")
    }

    /// 运行时是否就绪：关键文件齐全才算。
    static var runtimeReady: Bool {
        let fm = FileManager.default
        let dir = sapRuntimeDirectory
        let required = ["sap.wasm", "unicorn_x86.js", "wasm_exec.js",
                        "libCoreADI.so", "libstoreservicescore.so", "sap-signer.js"]
        return required.allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// 已就绪运行时的体积（给用户显示用）。
    static var runtimeSize: Int64 { AppPaths.sizeOfDirectory(sapRuntimeDirectory) }

    // MARK: - 状态

    enum Stage: String {
        case preparing = "准备验证环境"
        case downloading = "下载验证组件（首次约 55MB）"
        case verifying = "校验组件完整性"
        case extracting = "安装验证组件"
        case authenticating = "连接 Apple"
        case verifying2 = "设备验证"
        case twoFactor = "需要验证码"
        case done = "完成"
    }

    enum AuthError: LocalizedError {
        case runtimeNotConfigured
        case runtimeChecksumMismatch
        case runtimeIncomplete
        case invalidCredentials
        case cancelled
        case twoFactorRequired
        case message(String)

        var errorDescription: String? {
            switch self {
            case .runtimeNotConfigured:
                return "尚未配置验证组件下载地址。请到「商店 → 右上角设置 → 验证组件地址」填写 zip 直链。"
            case .runtimeChecksumMismatch:
                return "验证组件校验失败（SHA256 不符），文件可能下载损坏或被替换。请重新下载或更换地址。"
            case .runtimeIncomplete:
                return "验证组件不完整，缺少必要文件。请删除后重新下载。"
            case .invalidCredentials: return "Apple ID 或密码错误"
            case .cancelled: return "已取消登录"
            case .twoFactorRequired: return "需要输入验证码"
            case .message(let m): return m
            }
        }
    }

    // MARK: - 运行时准备（下载 / 校验 / 解压）

    /// 确保运行时就绪。已就绪直接返回；否则按设置地址下载并解压。
    /// - Parameter force: true 表示忽略现有文件重新下载（用于「重新下载」按钮）。
    @discardableResult
    func ensureRuntime(force: Bool = false, onStage: (Stage) -> Void) async throws -> URL {
        if !force && Self.runtimeReady { return Self.sapRuntimeDirectory }

        let address = Self.sapRuntimeURL
        guard !address.isEmpty, let url = URL(string: address) else {
            throw AuthError.runtimeNotConfigured
        }

        let settings = StoreSettingsStore.shared.settings
        let fm = FileManager.default
        try? fm.createDirectory(at: AppPaths.storeWork, withIntermediateDirectories: true)
        try? fm.createDirectory(at: AppPaths.store, withIntermediateDirectories: true)

        onStage(.downloading)
        let (tempURL, totalBytes) = try await download(url, timeout: TimeInterval(max(10, settings.timeoutSeconds)))
        _ = totalBytes

        // 下载完成后挪到固定的 zip 路径，便于校验与续传
        try? fm.removeItem(at: Self.runtimeZipURL)
        try fm.moveItem(at: tempURL, to: Self.runtimeZipURL)

        onStage(.verifying)
        let expected = settings.runtimeSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
        if !expected.isEmpty {
            let actual = sha256(of: Self.runtimeZipURL)
            guard actual.lowercased() == expected.lowercased() else {
                try? fm.removeItem(at: Self.runtimeZipURL)
                throw AuthError.runtimeChecksumMismatch
            }
        }

        onStage(.extracting)
        // 解压到临时目录，成功后再整体替换，避免中途失败留下半套文件
        let staging = AppPaths.storeWork.appendingPathComponent("SAPRuntime-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try fm.unzipItem(at: Self.runtimeZipURL, to: staging)

        guard Self.looksLikeRuntime(at: staging) else {
            throw AuthError.runtimeIncomplete
        }

        // 关键文件二次校验：任一缺失就拒绝替换现有可用版本
        let required = ["sap.wasm", "unicorn_x86.js", "wasm_exec.js",
                        "libCoreADI.so", "libstoreservicescore.so", "sap-signer.js"]
        guard required.allSatisfy({ fm.fileExists(atPath: staging.appendingPathComponent($0).path) }) else {
            throw AuthError.runtimeIncomplete
        }

        if fm.fileExists(atPath: Self.sapRuntimeDirectory.path) {
            try fm.removeItem(at: Self.sapRuntimeDirectory)
        }
        try fm.moveItem(at: staging, to: Self.sapRuntimeDirectory)
        try? fm.removeItem(at: Self.runtimeZipURL)

        onStage(.done)
        return Self.sapRuntimeDirectory
    }

    /// 下载 zip。返回临时文件与字节数。用 URLSession async API，天然支持取消。
    private func download(_ url: URL, timeout: TimeInterval) async throws -> (URL, Int64) {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("SLtool/1.0", forHTTPHeaderField: "User-Agent")
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw AuthError.message("下载失败（HTTP \(code)）")
        }
        let size = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        return (tempURL, size)
    }

    /// 判断某目录是否是 SAP 运行时包（兼容 zip 内带一层根目录的情况）。
    private static func looksLikeRuntime(at url: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.appendingPathComponent("sap.wasm").path) { return true }
        guard let children = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return false }
        return children.contains { child in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: child.path, isDirectory: &isDir) &&
                   isDir.boolValue &&
                   fm.fileExists(atPath: child.appendingPathComponent("sap.wasm").path)
        }
    }

    /// 流式计算文件 SHA256，避免一次性把 28MB 读进内存。
    private func sha256(of url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 删除已安装的运行时（设置页「清除」用）。
    static func removeRuntime() {
        try? FileManager.default.removeItem(at: sapRuntimeDirectory)
        try? FileManager.default.removeItem(at: runtimeZipURL)
    }

    // MARK: - 登录

    /// 密码 + 2FA 登录。会先确保运行时就绪，再做 SAP 签名与 Apple 鉴权（后续接入）。
    /// - Parameters:
    ///   - email: Apple ID
    ///   - password: 密码
    ///   - code: 验证码（两步验证时二次提交）
    ///   - onStage: 进度回调
    /// - Returns: 登录成功后的下载账号
    func signIn(email: String, password: String, code: String? = nil,
                onStage: (Stage) -> Void) async throws -> StoreAccount {
        onStage(.preparing)
        _ = try await ensureRuntime(onStage: onStage)
        onStage(.authenticating)
        // 运行时已在 WKWebView 就绪；WKWebView 签名与 Apple authenticate 在下一步接入。
        throw AuthError.message("验证组件已就绪，Apple 登录交互正在接入中")
    }
}
