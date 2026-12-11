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

    /// 内置默认下载地址。托管在独立 Release tag，不会被 CI 的 latest 重建覆盖。
    /// 用户在商店设置里留空即用此地址；填了自定义地址则优先自定义。
    static let builtinRuntimeURL = "https://github.com/hoko20/SLtool/releases/download/sap-runtime-v1/sap-runtime.zip"

    /// 内置默认的 zip SHA256。仅当 zip 内容更新时才需要改这里。
    static let builtinRuntimeSHA256 = "7180f2f4405d253d06b16383f0f53cd49d99bbc4b841a237f8119a9cbc2706c5"

    /// 当前生效的运行时地址：优先用户的自定义地址，其次内置默认。
    static var sapRuntimeURL: String {
        let custom = StoreSettingsStore.shared.settings.trimmedRuntimeURL
        return custom.isEmpty ? builtinRuntimeURL : custom
    }

    /// 当前生效的校验值：自定义校验值优先，否则用内置默认。
    static var effectiveSHA256: String {
        let custom = StoreSettingsStore.shared.settings.runtimeSHA256
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? builtinRuntimeSHA256 : custom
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
        let expected = Self.effectiveSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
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

    /// 设备 GUID：Apple 看到的本机标识，12 位十六进制，持久化。
    /// 与 ipadn 的 LocalResources.guid 对齐；换 GUID 相当于换一台设备。
    private static let guidKey = "sl.storeauth.guid"
    static var deviceGUID: String {
        let defaults = UserDefaults.standard
        if let value = defaults.string(forKey: guidKey), value.count == 12,
           value.allSatisfy({ $0.isASCII && $0.isHexDigit }) { return value }
        let value = (0..<6).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined()
        defaults.set(value, forKey: guidKey)
        return value
    }

    /// 从凭证备份恢复设备 GUID，让 Apple 看到与导出时相同的设备身份，避免会话被判为换机而失效。
    /// 非法值直接忽略，不破坏现有 GUID。
    static func restoreDeviceGUID(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard trimmed.count == 12, trimmed.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return }
        UserDefaults.standard.set(trimmed, forKey: guidKey)
    }

    /// 登录诊断信息（脱敏，只有阶段与安全 token），便于失败排查。
    private(set) var loginDiagnostic = ""

    /// 密码 + 2FA 登录。确保运行时就绪后，走 SAP 设备签名 → Apple authenticate → 落库。
    func signIn(email: String, password: String, code: String? = nil,
                onStage: (Stage) -> Void) async throws -> StoreAccount {
        let appleID = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = (code ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appleID.isEmpty, !password.isEmpty else {
            throw AuthError.message("请填写 Apple 账号和密码")
        }
        guard code.isEmpty || (code.count == 6 && code.allSatisfy({ $0.isASCII && $0.isNumber })) else {
            throw AuthError.message("请输入 6 位数字验证码")
        }

        onStage(.preparing)
        _ = try await ensureRuntime(onStage: onStage)

        let deviceID = Self.deviceGUID
        let signer = SLSAPSigner.shared
        let http = SLStoreHTTPClient.shared

        // 1) 取登录配置 bag，解析 authenticate 端点
        onStage(.authenticating)
        loginDiagnostic = "stage=configuration"
        let endpoint: URL
        do {
            endpoint = try await SLAppleAuthentication.configuration(
                guid: deviceID,
                send: { url in try await http.request(url, headers: ["Accept": "application/xml"]) },
                report: { self.loginDiagnostic = $0 }
            )
        } catch is CancellationError {
            throw AuthError.cancelled
        } catch {
            throw AuthError.message("无法获取 Apple 登录配置，请检查网络后重试。")
        }

        // 2) 构造登录 plist + SAP 签名
        onStage(.verifying2)
        loginDiagnostic = "stage=signing"
        let body = try SLStoreHTTPClient.encodePlist([
            "appleId": appleID,
            "attempt": code.isEmpty ? "1" : "2",
            "guid": deviceID,
            "password": password + code,
            "rmp": "0",
            "why": "signIn"
        ])
        let signature: String
        do {
            signature = try await signer.sign(body, guid: deviceID, useCache: true, cacheSignature: false)
        } catch is CancellationError {
            throw AuthError.cancelled
        } catch let err as SLSAPRuntimeError {
            loginDiagnostic = "stage=signing; " + err.diagnosticCode
            throw AuthError.message(err.localizedDescription)
        }

        var headers = ["Content-Type": "application/x-apple-plist", "X-Apple-ActionSignature": signature]
        if let storefront = Self.phoneNumberStorefront(appleID) {
            headers["X-Apple-Store-Front"] = storefront
        }

        // 3) authenticate（含 X-Apple-AMD 设备证明的供给/供给挑战）
        loginDiagnostic = "stage=authentication"
        let raw: [String: Any]
        let response: HTTPURLResponse
        do {
            let result = try await SLAppleAuthentication.withStoreProof(
                endpoint: endpoint,
                baseHeaders: headers,
                loadProof: { try await signer.storeProofHeaders(guid: deviceID, useCache: true) },
                provisionProof: { challenge in
                    try await signer.provisionStoreProof(challenge: challenge, guid: deviceID, useCache: true)
                },
                resetProof: { await MainActor.run { signer.resetStoreProof(guid: deviceID) } },
                execute: { headerProvider in
                    try await SLAppleAuthentication.authenticate(
                        endpoint: endpoint, body: body,
                        makeHeaders: { try await headerProvider(endpoint) },
                        send: { url, body, headers in
                            try await http.request(url, method: "POST", body: body, headers: headers,
                                                   appleRedirects: true, authentication: true,
                                                   refreshHeaders: headerProvider)
                        },
                        report: { self.loginDiagnostic = $0 }
                    )
                }
            )
            raw = result.0; response = result.1
        } catch is CancellationError {
            throw AuthError.cancelled
        } catch {
            throw AuthError.message(error.localizedDescription)
        }

        // 4) 判定 2FA / 业务失败
        if let failure = Self.loginFailure(raw, submittedCode: !code.isEmpty) {
            if case .verificationRequired = failure { throw AuthError.twoFactorRequired }
            throw AuthError.message(failure.localizedDescription)
        }

        // 5) 解析 dsid / passwordToken / cookie / storefront
        var cookieHeaders: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            cookieHeaders[String(describing: key)] = String(describing: value)
        }
        let cookies = response.url.map { HTTPCookie.cookies(withResponseHeaderFields: cookieHeaders, for: $0) } ?? []
        let cookie = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

        var resolvedDSID = plistString(raw["dsPersonId"])
        if resolvedDSID.isEmpty,
           let headerDSID = response.value(forHTTPHeaderField: "X-Dsid")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !headerDSID.isEmpty, headerDSID.allSatisfy({ $0.isASCII && $0.isNumber }) {
            resolvedDSID = headerDSID
        }
        if resolvedDSID.isEmpty {
            for item in cookies {
                for prefix in ["mz_at0-", "mz_at_ssl-"] where item.name.hasPrefix(prefix) {
                    let candidate = String(item.name.dropFirst(prefix.count))
                    if !candidate.isEmpty, candidate.allSatisfy({ $0.isASCII && $0.isNumber }) {
                        resolvedDSID = candidate; break
                    }
                }
                if !resolvedDSID.isEmpty { break }
            }
        }
        let info = raw["accountInfo"] as? [String: Any] ?? [:]
        let reportedID = plistString(info["appleId"])
        let passwordToken = plistString(raw["passwordToken"])
        let id = reportedID.isEmpty && !resolvedDSID.isEmpty && !passwordToken.isEmpty ? appleID : reportedID
        guard !id.isEmpty else { throw AuthError.message("Apple 未返回完整登录信息，请重试") }
        guard !resolvedDSID.isEmpty, !passwordToken.isEmpty else {
            throw AuthError.message("Apple 返回的登录凭据不完整，请重新登录")
        }

        let address = info["address"] as? [String: Any] ?? [:]
        let name = [plistString(address["firstName"]), plistString(address["lastName"])]
            .filter { !$0.isEmpty }.joined(separator: " ")
        let setStore = response.value(forHTTPHeaderField: "X-Set-Apple-Store-Front")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestStore = response.value(forHTTPHeaderField: "X-Apple-Request-Store-Front")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fullStore = setStore.isEmpty ? requestStore : setStore
        let storeFront = fullStore.split(separator: ",").first.map(String.init) ?? fullStore

        loginDiagnostic += "; result=signed-in"
        onStage(.done)
        return StoreAccount(id: id, name: name.isEmpty ? id : name, password: password,
                            cookie: cookie, dsid: resolvedDSID, passwordToken: passwordToken,
                            storeFront: storeFront, fullStoreFront: fullStore)
    }

    /// 中国大陆/印度手机号 Apple ID 登录时必须带 storefront 提示（对齐 ipadn/ipatool）。
    private static func phoneNumberStorefront(_ appleID: String) -> String? {
        var number = appleID.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "")
        var international = false
        if number.hasPrefix("+") { international = true; number.removeFirst() }
        else if number.hasPrefix("00") { international = true; number.removeFirst(2) }
        guard !number.isEmpty, number.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        if number.count == 13 && number.hasPrefix("861") { return "143465" }
        if number.count == 12 && number.hasPrefix("91") { number.removeFirst(2) }
        else if international { return nil }
        if number.count == 11 && number.hasPrefix("1") { return "143465" }
        if !international && number.count == 11 && number.hasPrefix("0") { number.removeFirst() }
        if number.count == 10, let first = number.first, ("6"..."9").contains(first) { return "143467" }
        return nil
    }

    private enum LoginFailure: LocalizedError {
        case verificationRequired
        case message(String)
        var errorDescription: String? {
            switch self {
            case .verificationRequired: return "请在受信任设备上允许登录，然后输入收到的 6 位验证码。"
            case .message(let m): return m
            }
        }
    }

    private static func loginFailure(_ response: [String: Any], submittedCode: Bool) -> LoginFailure? {
        if let apple = SLStoreHTTPClient.appleFailure(response) {
            return .message(apple.localizedDescription)
        }
        let message = plistString(response["customerMessage"])
        if message == "MZFinance.BadLogin.Configurator_message" {
            return submittedCode
                ? .message("Apple 未接受本次验证，请检查账号密码和最新验证码后重试。")
                : .verificationRequired
        }
        if message.hasPrefix("AMD-Action") { return .message("设备验证未完成，请稍后重试。") }
        if let info = response["accountInfo"] as? [String: Any], !plistString(info["appleId"]).isEmpty { return nil }
        if message.isEmpty, !plistString(response["passwordToken"]).isEmpty { return nil }
        if message.hasPrefix("MZ") { return .message("Apple 暂时无法完成登录，请稍后重试。") }
        return .message(message.isEmpty ? "Apple 未返回登录信息，请检查账号后重试。" : message)
    }
}
