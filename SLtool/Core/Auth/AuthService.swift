import Foundation
import SideSign

/// 2FA 是否已触发的门闩。进入验证后禁止任何认证层网络重试：
/// 重试会重跑整个 authenticate、再次要验证码，并把 UI 的 continuation 搞乱。
private final class TwoFactorGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    func mark() { lock.lock(); entered = true; lock.unlock() }
    var isEntered: Bool { lock.lock(); defer { lock.unlock() }; return entered }
}

/// Apple ID 登录、2FA、团队列表。
final class AuthService {
    static let shared = AuthService()

    private var portal = DeveloperPortal()

    /// 单次登录的链路计数：定位"这次登录打了几次请求 / 2FA 回调"，不跨次累加。
    private final class AuthMetrics: @unchecked Sendable {
        private let lock = NSLock()
        private var requests = 0
        private var twoFactors = 0
        func bumpRequest() { lock.lock(); requests += 1; lock.unlock() }
        func bumpTwoFactor() { lock.lock(); twoFactors += 1; lock.unlock() }
        func snapshot() -> (Int, Int) { lock.lock(); defer { lock.unlock() }; return (requests, twoFactors) }
    }

    func signIn(appleID: String,
                password: String,
                settings: Settings,
                verification: DeveloperPortal.VerificationHandler?,
                onAuthRetry: (() -> Void)? = nil) async throws -> (account: Account, session: Session) {
        let trimmed = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SLToolError.message("请输入 Apple ID") }
        guard !password.isEmpty else { throw SLToolError.message("请输入密码") }

        let anisette = try await AnisetteService.shared.fetch(settings: settings, scope: .login, forceFresh: true)
        portal = Self.makePortal(settings: settings)
        let gate = TwoFactorGate()
        let metrics = AuthMetrics()
        let guardedVerification: DeveloperPortal.VerificationHandler? = verification.map { base in
            { request in
                gate.mark()
                metrics.bumpTwoFactor()
                return try await base(request)
            }
        }

        func attempt(_ data: AnisetteData) async throws -> AuthSession {
            metrics.bumpRequest()
            return try await Self.withNetworkRetry("Apple 登录", canRetry: { !gate.isEntered }) {
                try await portal.authenticate(appleID: trimmed,
                                              password: password,
                                              anisetteData: data,
                                              xcodeVersion: settings.xcodeVersion,
                                              verificationHandler: guardedVerification)
            }
        }

        LogStore.shared.info("开始登录 \(trimmed)（Xcode \(settings.xcodeVersion)）")
        do {
            let auth = try await attempt(anisette)
            let (requests, callbacks) = metrics.snapshot()
            LogStore.shared.info("登录成功：\(auth.account.appleID) · 认证请求 \(requests) 次 / 2FA 回调 \(callbacks) 次")
            return (auth.account, auth.session)
        } catch {
            // 不再自动换 Anisette 重跑：重跑必然再次触发 2FA，既重置了用户刚输的验证码，
            // 又让 UI 的 continuation 收到"验证请求已更新"。把决定权交还用户，由失败卡片的
            // 「重试登录」显式重置设备身份后重新走一遍，行为可预期。
            if Self.isAuthRetryable(error) {
                let (requests, callbacks) = metrics.snapshot()
                LogStore.shared.warn("Apple 暂时拒绝本次认证（认证请求 \(requests) 次 / 2FA 回调 \(callbacks) 次），交由用户重试：\(error.localizedDescription)")
                if let onAuthRetry { await MainActor.run { onAuthRetry() } }
            } else {
                LogStore.shared.error("登录失败：\(error.localizedDescription)")
            }
            throw Self.localize(error)
        }
    }

    func teams(for account: Account, session: Session) async throws -> [Team] {
        let list = try await portal.fetchTeams(for: account, session: session)
        LogStore.shared.info("获取到 \(list.count) 个团队")
        return list
    }

    func refreshAccount(session: Session) async throws -> Account {
        try await portal.fetchAccount(session: session)
    }

    /// 校验已保存的会话。
    ///
    /// 用 `.verify` scope 复用 5 分钟内的 Anisette：Apple 容忍小时级时间戳偏差，
    /// 短时复用是安全的，还能避开节点抖动。scope 隔离保证不会拿到登录/续期那几份
    /// 已被拒绝过的数据。真正的省请求手段在上层（`AppModel.renewedAccount` 的节流）。
    func verify(account: Account, session: Session, settings: Settings) async throws -> (account: Account, session: Session) {
        portal = Self.makePortal(settings: settings)
        let anisette = try await AnisetteService.shared.fetch(settings: settings, scope: .verify)

        var renewed = session
        renewed.anisetteData = anisette

        do {
            let fresh = try await Self.withNetworkRetry("账号授权校验") {
                try await portal.fetchAccount(session: renewed)
            }
            LogStore.shared.info("会话校验通过：\(fresh.appleID)")
            return (fresh, renewed)
        } catch {
            LogStore.shared.warn("会话校验失败：\(error.localizedDescription)")
            throw Self.localize(error)
        }
    }

    /// 令牌过期时的统一续期入口。
    ///
    /// 顺序对齐 Gnoix / SideStore：
    ///   1. **长效票据**（`idmsToken + sk + c`）直接换新 App Token —— 0 密码、0 SRP、0 2FA，
    ///      后台和快捷指令都能完成；
    ///   2. 票据缺失或被 Apple 拒绝，才降级用本机保存的密码静默重登；
    ///   3. 两者都不行，再把「需要重新验证」交给界面。
    func renew(account: Account, session: Session, settings: Settings) async throws -> (account: Account, session: Session) {
        portal = Self.makePortal(settings: settings)

        // ★ 根因修复（对齐 SideStore / LS 二合一）：
        // 一份 Anisette 一旦参与过一次失败的认证，Apple 会把「这次设备指纹 + 认证会话」
        // 临时拉黑，后续 -22411 / -22410 都是对同一份指纹的连环拒绝。旧实现把同一份
        // anisette 从预检一直用到票据、密码重登，且被拒后仍留在 5 分钟缓存里，
        // 于是「快捷指令续签」连续失败；而手动「校验」走 .verify 那份没被污染的指纹，
        // 成功后再 applySession 落盘新会话，续签才恢复正常——这正是用户看到的现象。
        //
        // 现在：每一步认证失败且判定为「指纹被拒」时，丢弃这份指纹并换新的一份重试一次。
        // 只在失败时换，正常路径零额外请求；不清磁盘 ADI（不重新 provisioning），
        // 所以后台续签不依赖「必须连上节点」，失败换指纹也不要求用户输入验证码。
        func freshAnisette() async throws -> AnisetteData {
            try await AnisetteService.shared.fetch(settings: settings, scope: .renew, forceFresh: true)
        }
        func isFingerprintRejected(_ error: Error) -> Bool {
            guard let code = Self.serverErrorCode(error) else { return false }
            return code == -22421 || code == -22411 || code == -22410
        }

        var anisette = try await AnisetteService.shared.fetch(settings: settings, scope: .renew)

        // 1) 先用「Anisette + 原令牌」真校验一次（对齐手动「校验」）。
        //    探活只试一次：失败立刻降级，不在同一份指纹上反复送检。
        //    若判定为指纹被拒，换新指纹再校验一次——即使用户没手动点校验也能自愈。
        var probe = session
        probe.anisetteData = anisette
        do {
            let stillValid = try await Self.withNetworkRetry("令牌续期预检", attempts: 1) {
                try await portal.fetchAccount(session: probe)
            }
            LogStore.shared.info("令牌预检通过（新 Anisette）：原令牌仍有效，跳过重登，无需验证码")
            return (stillValid, probe)
        } catch {
            LogStore.shared.warn("令牌续期预检未通过，继续票据/密码重登：\(error.localizedDescription)")
            // ★ 关键：Apple 常把「这份指纹被临时拒绝」伪装成 1100（session has expired）。
            // 用户手动点「校验」之所以成功，正是因为它换了 .verify 那份没被污染的指纹。
            // 因此 1100 也必须触发换指纹重试——等价于后台自动做了一次手动校验。
            // 若 token 真的过期，换指纹重试仍会 1100，随后照常降级票据/密码链路，无副作用。
            if isFingerprintRejected(error) || Self.isSessionExpired(error) {
                AnisetteService.shared.discardRejected(scope: .renew)
                if let fresh = try? await freshAnisette() {
                    anisette = fresh
                    var retry = session
                    retry.anisetteData = fresh
                    do {
                        let stillValid = try await Self.withNetworkRetry("令牌续期预检(换指纹)", attempts: 1) {
                            try await portal.fetchAccount(session: retry)
                        }
                        LogStore.shared.info("令牌预检通过（换指纹后）：原令牌仍有效，无需验证码")
                        return (stillValid, retry)
                    } catch {
                        LogStore.shared.warn("换指纹后令牌预检仍未通过，继续票据/密码重登：\(error.localizedDescription)")
                    }
                }
            }
        }

        // 2) 长效票据续期：免密码、免验证码。票据刷新同样带指纹，被拒就换一份重试一次。
        if session.hasGrandSlamTicket {
            do {
                let renewed = try await Self.withNetworkRetry("长效票据续期") {
                    try await portal.refreshSession(session,
                                                    anisetteData: anisette,
                                                    xcodeVersion: settings.xcodeVersion)
                }
                LogStore.shared.info("长效票据续期成功（免密码、免验证码）")
                return (account, renewed)
            } catch {
                LogStore.shared.warn("长效票据续期失败，降级为密码重登：\(error.localizedDescription)")
                if isFingerprintRejected(error) || AuthService.isSessionExpired(error) {
                    AnisetteService.shared.discardRejected(scope: .renew)
                    if let fresh = try? await freshAnisette() {
                        anisette = fresh
                        do {
                            let renewed = try await Self.withNetworkRetry("长效票据续期(换指纹)") {
                                try await portal.refreshSession(session,
                                                                anisetteData: fresh,
                                                                xcodeVersion: settings.xcodeVersion)
                            }
                            LogStore.shared.info("长效票据续期成功（换指纹后）")
                            return (account, renewed)
                        } catch {
                            LogStore.shared.warn("换指纹后长效票据续期仍失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
        }

        guard let saved = CredentialVault.load(preferredAppleID: account.appleID) else {
            throw SLToolError.message("""
            Apple 会话已过期，本机没有可用的长效票据，也没有保存密码。
            请到「设置 → 账号与授权」用同一 Apple ID 重新登录一次并完成验证码，
            登录时凭据会自动保存到本机，之后过期就能自动续期。账号、证书和已安装应用都不会丢。
            """)
        }

        // 3) 密码静默重登（最后一道）。-22410/-22411 是对指纹的临时拒绝，
        //    换新指纹重试一次常能直接成功，不必把用户踢去重新登录。
        LogStore.shared.info("令牌已过期，用本机凭据静默续期：\(saved.appleID)")
        do {
            let auth = try await Self.withNetworkRetry("静默续期") {
                try await portal.authenticate(appleID: saved.appleID,
                                              password: saved.password,
                                              anisetteData: anisette,
                                              xcodeVersion: settings.xcodeVersion,
                                              verificationHandler: nil)
            }
            LogStore.shared.info("静默续期成功：\(auth.account.appleID)")
            return (auth.account, auth.session)
        } catch {
            LogStore.shared.warn("静默续期失败：\(error.localizedDescription)")
            if isFingerprintRejected(error) || AuthService.isSessionExpired(error) {
                AnisetteService.shared.discardRejected(scope: .renew)
                if let fresh = try? await freshAnisette() {
                    do {
                        let auth = try await Self.withNetworkRetry("静默续期(换指纹)") {
                            try await portal.authenticate(appleID: saved.appleID,
                                                          password: saved.password,
                                                          anisetteData: fresh,
                                                          xcodeVersion: settings.xcodeVersion,
                                                          verificationHandler: nil)
                        }
                        LogStore.shared.info("静默续期成功（换指纹后）：\(auth.account.appleID)")
                        return (auth.account, auth.session)
                    } catch {
                        LogStore.shared.warn("换指纹后静默续期仍失败：\(error.localizedDescription)")
                        throw Self.localize(error)
                    }
                }
            }
            throw Self.localize(error)
        }
    }

    /// 从 Apple / SideSign 的错误里取出底层错误码。
    /// `ServerError.underlyingError` 的文案形如 "This action could not be completed. Try again. (-22421)"，
    /// 所以既要认枚举，也要能从文案尾巴兜底解析。
    private static func serverErrorCode(_ error: Error) -> Int? {
        if let serverError = error as? ServerError,
           case .underlyingError(let code, _) = serverError {
            return code
        }
        let raw = error.localizedDescription
        guard let range = raw.range(of: #"\((-?\d+)\)\s*$"#, options: .regularExpression) else { return nil }
        return Int(String(raw[range].dropFirst().dropLast()))
    }

    /// Apple 对当前认证会话 / 设备指纹的临时拒绝，换一份 Anisette 值得重试一次。
    private static func isAuthRetryable(_ error: Error) -> Bool {
        guard let code = serverErrorCode(error) else { return false }
        return code == -22421 || code == -22411 || code == -22410
    }

    /// 这条错误是不是「令牌过期」。
    /// Apple 的原文是 `1100` / `session has expired`，中文是我们自己转换过的版本，
    /// 三种都要认，否则自动续期永远触发不了。
    static func isSessionExpired(_ error: Error) -> Bool {
        let raw = error.localizedDescription
        return raw.contains("1100")
            || raw.localizedCaseInsensitiveContains("session has expired")
            || raw.contains("会话已过期")
            || raw.contains("会话已失效")
    }

    /// 换新一份 Anisette，不动令牌。
    ///
    /// Apple 会核对 `X-Apple-I-MD*` 里的时间戳与机器标识；几小时前的那份拿去请求
    /// 开发者接口容易被判 1100。这里只把这份一次性数据换新，不校验令牌、也不重登。
    /// 按 `.operation` scope 复用 5 分钟：批量刷新由上层 120 秒会话缓存再兜一层，
    /// 既不重复请求节点，也不会拿到登录/校验那几份已被拒绝的数据。
    func freshen(_ session: Session, settings: Settings) async throws -> Session {
        var renewed = session
        renewed.anisetteData = try await AnisetteService.shared.fetch(settings: settings, scope: .operation)
        return renewed
    }

    /// Apple 认证请求也做有限次瞬时网络重试。
    ///
    /// 之前只有 Anisette 节点会重试，真正登录 / 校验那一下遇到连接重置就直接报错，
    /// 于是日志里写着「已自动重试」，用户却仍然失败。这里把重试补到业务请求上，
    /// 只对连接中断 / 超时生效，账号密码错误或 2FA 不会重复提交。
    private static func withNetworkRetry<T>(_ label: String,
                                            attempts: Int = 3,
                                            canRetry: () -> Bool = { true },
                                            _ body: () async throws -> T) async throws -> T {
        var lastError: Error?
        let maxAttempts = max(1, attempts)
        for attempt in 0..<maxAttempts {
            do {
                return try await body()
            } catch {
                lastError = error
                // 已进入 2FA 后绝不重试：重跑会重新要验证码、重置 UI 的 continuation。
                guard isTransientNetwork(error), attempt < maxAttempts - 1, canRetry() else { throw error }
                LogStore.shared.warn("\(label) 遇到网络抖动，正在重试（\(attempt + 1)/\(maxAttempts - 1)）：\(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 600_000_000 * UInt64(attempt + 1))
            }
        }
        throw lastError ?? SLToolError.message("\(label)失败")
    }

    private static func isTransientNetwork(_ error: Error) -> Bool {
        AnisetteService.isTransientNetworkError(error)
    }

    /// 若同步过客户端信息，就用同一套 User-Agent 发往 Apple，保持指纹一致
    private static func makePortal(settings: Settings) -> DeveloperPortal {
        guard let userAgent = AnisetteService.userAgentOverride(from: settings) else {
            return DeveloperPortal()
        }
        var headers = SideSignHeaders()
        headers.grandSlam.userAgent = userAgent
        headers.appleAuth.userAgent = userAgent
        headers.developerServices.userAgent = userAgent
        return DeveloperPortal(customHeaders: headers)
    }

    /// 免费账号优先，其余取第一个
    static func preferredTeam(from teams: [Team]) -> Team? {
        teams.first(where: { $0.type == .free }) ?? teams.first
    }

    // MARK: - 错误转中文

    static func localize(_ error: Error) -> Error {
        let raw = error.localizedDescription
        if let code = serverErrorCode(error), code == -22421 || code == -22411 || code == -22410 {
            return SLToolError.message("""
            Apple 暂时拒绝了这次登录（\(code)）。账号密码没有错，不用改。
            程序已自动换设备信息重试过；若仍失败，等 1–2 分钟、换网络或到「Anisette 服务器」更换节点后重试。
            """)
        }
        if raw.contains("1100") || raw.localizedCaseInsensitiveContains("session has expired") {
            return SLToolError.message("Apple 判定会话已过期（1100）：令牌对账号接口失效，需要重新登录")
        }
        if raw.contains("503") || raw.localizedCaseInsensitiveContains("<html") || raw.localizedCaseInsensitiveContains("unparseable") {
            return SLToolError.message("Apple 认证服务暂时不可用（503）。到「Anisette 服务器 → 客户端信息」点一次同步，或换节点后等几分钟再试")
        }
        if raw.contains("401") {
            return SLToolError.message("该 Anisette 服务器被 Apple 拒绝（401），换一个节点重试")
        }
        if raw.contains("-45061") || raw.localizedCaseInsensitiveContains("not provisioned for this server") {
            return SLToolError.message("Anisette 节点的设备配置（-45061）已失效。程序已自动重置重试；若仍失败，到「Anisette 服务器」换节点，或取消固定节点后重试")
        }
        // 瞬时网络抖动：程序内已自动重试 3 次，仍失败才提示用户检查链路。
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .cannotLoadFromNetwork:
                return SLToolError.message("到 Apple / Anisette 节点的链路被当前网络中断，已自动重试仍未成功。开 VPN 后可以成功，说明是本地网络到苹果服务不稳定：请连接 VPN 或换网络重试；若固定了 Anisette 节点，也可到「Anisette 服务器」取消固定后重试")
            default:
                break
            }
        }
        if raw.contains("网络连接已中断") || raw.contains("似乎已断开") {
            return SLToolError.message("到 Apple / Anisette 节点的链路被当前网络中断，已自动重试仍未成功。开 VPN 后可以成功，说明是本地网络到苹果服务不稳定：请连接 VPN 或换网络重试；若固定了 Anisette 节点，也可到「Anisette 服务器」取消固定后重试")
        }
        if let error = error as? DeveloperPortalError {
            return SLToolError.message(message(for: error))
        }
        if let error = error as? AnisetteError {
            return SLToolError.message(message(for: error))
        }
        return SLToolError.message(error.localizedDescription)
    }

    private static func message(for error: DeveloperPortalError) -> String {
        switch error {
        case .incorrectCredentials:
            return "Apple ID 或密码不正确"
        case .requiresTwoFactorAuthentication:
            return "该账号需要双重验证"
        case .incorrectVerificationCode:
            return "验证码不正确，请重新输入"
        case .tooManyAttempts(let cause):
            return "尝试次数过多：\(cause)"
        case .tooManyCertificates(let cause):
            return "证书数量已达上限：\(cause)"
        case .noTeams:
            return "该账号没有任何开发团队"
        case .appSpecificPasswordRequired:
            return "该账号需要 App 专用密码（在 appleid.apple.com 生成）"
        case .invalidAnisetteData(let cause):
            return "Anisette 数据无效：\(cause)"
        case .authenticationHandshakeFailed(let cause):
            return "认证握手失败：\(cause)"
        case .accountRepairRequired(_, let message):
            return "账号需要修复：\(message)"
        case .invalid2FAResponse(let cause):
            return "双重验证响应无效：\(cause ?? "未知原因")"
        case .userCancelled:
            return "已取消登录"
        case .maximumAppIDLimitReached(let cause):
            return "App ID 数量已达上限：\(cause)"
        case .bundleIdentifierUnavailable(let cause):
            return "Bundle ID 已被占用：\(cause)"
        default:
            return error.errorDescription ?? "登录失败"
        }
    }

    private static func message(for error: AnisetteError) -> String {
        switch error {
        case .noServersConfigured:
            return "没有配置 Anisette 服务器"
        case .allServersFailed:
            return "所有 Anisette 服务器都不可用，请检查网络后重试"
        case .outdatedV1Server(let server, _):
            return "Anisette 服务器版本过旧：\(server.absoluteString)"
        case .badServerResponse(let code, let payload):
            return "Anisette 服务器返回 \(code)：\(payload.prefix(140))"
        case .serverListFetchFailed(let reason):
            return "获取 Anisette 服务器列表失败：\(reason)"
        case .invalidAnisetteData:
            return "Anisette 数据无效，请在高级设置中清除缓存后重试"
        default:
            return error.errorDescription ?? "Anisette 请求失败"
        }
    }
}