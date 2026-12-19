import Foundation
import SideSign
import AnisetteKit

/// Anisette 数据获取：按服务器隔离 ADI、支持指定节点、失败有限次切换，
/// 并支持从服务器同步 clientInfo / userAgent（修复 Apple 侧 503 / 401）。
final class AnisetteService {
    static let shared = AnisetteService()

    /// 一份 Anisette 只能用于它被取回时的那条链路。
    /// 登录 / 校验 / 续期 / 日常业务各自独立，避免"登录那份被刷新安装复用"。
    enum Scope: String {
        case login
        case verify
        case renew
        case operation
    }

    struct State: Codable {
        /// 旧版全局 ADI，仅用于兼容旧文件，不再复用（跨服务器复用会导致 Apple 侧拒绝）
        var adiBlob: String? = nil
        /// 每个服务器独立的 ADI
        var blobs: [String: String] = [:]
        var lastServer: String? = nil
        var servers: [String] = []
    }

    struct TestOutcome {
        var ok: Bool
        var message: String
        var milliseconds: Int
    }

    struct ClientIdentity {
        var clientInfo: String
        var userAgent: String
        var deviceID: String?
        var localUserID: String?
        var locale: String?
        var timeZone: String?
        var serialNumber: String?
        var routingInfo: String?
        var xcodeVersion: String?
        var raw: [String: String]
    }

    /// 自动模式下每次登录最多尝试的节点数，避免连续请求过多服务器
    private let autoAttemptLimit = 3
    /// 两次尝试之间的间隔，给服务器和网络留出余量
    private let attemptGap: UInt64 = 400_000_000
    /// 手动检测的冷却时间，防止连续点击
    private let testCooldown: TimeInterval = 3

    private let manager = AnisetteDataManager.shared
    private let store = Store.shared
    private let stateKey = "anisette"
    private var lastTestAt: Date?

    /// 短时复用同一份 Anisette。
    ///
    /// 「设置 → 账号 → 校验」成功后紧接着刷新安装，之前仍会再向节点要一份数据；
    /// 这一步既慢又容易撞上网络抖动，用户看到的就是「校验有效，但刷新第一步卡住/报错」。
    /// Apple 只在时间戳偏差几小时后才拒绝，5 分钟内复用是完全安全的，
    /// 而且能省掉一次真实网络请求。清缓存 / 换指纹 / 换节点会立即失效。
    private struct FreshAnisette {
        let data: AnisetteData
        let identity: String
        let at: Date
    }
    private let freshLock = NSLock()
    /// 按 scope 分槽：登录那份不会被校验踢掉，避免用途交替时反复打节点。
    private var freshByScope: [Scope: FreshAnisette] = [:]
    private let freshTTL: TimeInterval = 5 * 60

    /// 本地 ODA provisioning 的总超时。底层 AnisetteKit 连 Apple 的请求没有暴露超时，
    /// 网络到不了 Apple 时会永久挂起。这里套硬上限：到点立即返回，不再阻塞登录界面。
    private static let localProvisionTimeoutSeconds = 30
    /// 本地模式启用前的 Apple 连通性预检超时：连不上就秒退，避免进入 30 秒挂起。
    private static let appleProbeTimeoutSeconds: TimeInterval = 5
    /// 本地 ADI provisioning 连的 Apple 认证域名，用作连通性预检目标。
    private static let appleProbeURL = "https://gsa.apple.com/"

    /// 一次性结果门闩：work / 超时 / 取消三方竞速，先到者写入结果，后续调用忽略。
    /// 保证 continuation 恰好 resume 一次；NSLock 开销可忽略，但能避免重复 resume 崩溃。
    private final class OneShotGate<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var earlyResult: Result<T, Error>?
        private var finished = false

        /// 注册等待方。若结果已提前产生（如取消早于 body 执行），立即 resume。
        func install(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            if let earlyResult {
                lock.unlock()
                continuation.resume(with: earlyResult)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        /// 写入结果，仅第一次生效。
        func finish(_ result: Result<T, Error>) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            if let continuation {
                self.continuation = nil
                lock.unlock()
                continuation.resume(with: result)
            } else {
                earlyResult = result
                lock.unlock()
            }
        }
    }

    /// 给可能永久挂起的异步工作套硬超时：超时或取消时立即返回，不等底层 work 结束。
    /// 底层若不响应取消（如本地 ADI provisioning），会留在后台，但不再阻塞登录 UI。
    private static func withHardTimeout<T>(
        seconds: TimeInterval,
        onTimeout: @escaping () -> Error,
        work: @escaping () async throws -> T
    ) async throws -> T {
        let gate = OneShotGate<T>()
        let worker = Task {
            do { gate.finish(.success(try await work())) }
            catch { gate.finish(.failure(error)) }
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            gate.finish(.failure(onTimeout()))
        }
        defer {
            worker.cancel()
            timer.cancel()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
                if Task.isCancelled { gate.finish(.failure(CancellationError())) }
            }
        } onCancel: {
            worker.cancel()
            timer.cancel()
            gate.finish(.failure(CancellationError()))
        }
    }

    /// 本地 provisioning 前的快速连通性预检。底层 ADI 库连的是 Apple gsa 服务，
    /// 这一下都连不上就没必要进入 30 秒挂起等待。拿到任意 HTTP 响应即视为可达。
    private static func probeAppleReachability() async throws -> Bool {
        guard let url = URL(string: appleProbeURL) else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = appleProbeTimeoutSeconds
        request.cachePolicy = .reloadIgnoringCacheData
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return response is HTTPURLResponse
        } catch {
            // 取消要透传，别吞成「连不上」误导上层。
            if error is CancellationError || Task.isCancelled { throw error }
            return false
        }
    }

    private func cachedAnisette(identity: String, scope: Scope) -> AnisetteData? {
        freshLock.lock()
        defer { freshLock.unlock() }
        guard let fresh = freshByScope[scope],
              fresh.identity == identity,
              Date().timeIntervalSince(fresh.at) < freshTTL else { return nil }
        return fresh.data
    }

    private func rememberAnisette(_ data: AnisetteData, identity: String, scope: Scope) {
        freshLock.lock()
        freshByScope[scope] = FreshAnisette(data: data, identity: identity, at: Date())
        freshLock.unlock()
    }

    private func forgetAnisette(scope: Scope? = nil) {
        freshLock.lock()
        if let scope { freshByScope[scope] = nil } else { freshByScope.removeAll() }
        freshLock.unlock()
    }

    /// 认证被 Apple 拒绝（1100 / -22421 / -22411 / -22410）后调用：这份指纹已经
    /// 参与过一次失败认证，继续拿它去请求只会被连环拒绝。
    ///
    /// 只丢**这份内存缓存**，不动磁盘 ADI blob——下次 fetch 会从同一节点取一份
    /// OTP / 时间戳都翻新的数据。这正是「手动点一次校验就能救活续签」的原理：
    /// 校验走的是 `.verify` 那份没被污染的指纹，而续签之前一直复用被拒的 `.renew` 那份。
    /// 不重新 provisioning（不清 blob），避免把后台续签变成「必须连上节点」。
    func discardRejected(scope: Scope) {
        forgetAnisette(scope: scope)
        LogStore.shared.warn("Anisette(\(scope.rawValue)) 认证被拒，已丢弃该指纹，下次将换新的一份")
    }

    /// 客户端信息、固定节点或用途变化后，旧指纹不能再复用。
    private func identityKey(settings: Settings, scope: Scope) -> String {
        let manual = settings.anisetteServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let pinned = settings.pinnedAnisetteServer.trimmingCharacters(in: .whitespacesAndNewlines)
        // 来源（远程节点 / 本地生成）必须进 key：两套机制的设备身份不同，
        // 切换来源后复用旧缓存会被 Apple 判指纹不一致。
        // 新版指纹开关 + 自定义内容都要进 key：它不改 anisetteOverrides（透镜），
        // 不进 key 的话开关切换、或用户改了新版内容，都会命中旧指纹缓存，新版根本不生效。
        let effective = Self.effectiveOverrideDictionary(settings)
        let modernFingerprint = settings.useModernClientInfo
            ? "1|\(effective["client_info"] ?? "")|\(effective["user_agent"] ?? "")" : "0"
        return "\(scope.rawValue)|\(settings.anisetteSource.rawValue)|\(deviceIdentifier.uuidString)|\(manual)|\(pinned)|\(modernFingerprint)|\(settings.anisetteOverrides)"
    }

    /// 本地生成的 ADI blob 与任何远程节点隔离，避免两套设备身份互相污染。
    private static let localBlobKey = "__local_oda__"

    private var state: State {
        get { store.read(State.self, from: stateKey) ?? State() }
        set { store.write(newValue, to: stateKey) }
    }

    var lastServer: String? { state.lastServer }

    private var deviceIdentifier: UUID {
        if let value = UserDefaults.standard.string(forKey: "sl.anisette.identifier"),
           let uuid = UUID(uuidString: value) {
            return uuid
        }
        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: "sl.anisette.identifier")
        return uuid
    }

    // MARK: - 获取数据

    /// - Parameter scope: 本次用途。不同用途的缓存互相隔离：登录那份不会被校验/续期/业务复用。
    /// - Parameter forceFresh: 明确要求换一份（仅登录与被 Apple 拒绝后重试使用）。
    ///   只清当前 scope 的缓存，不影响其他用途已有的那份。
    func fetch(settings: Settings, scope: Scope = .operation, forceFresh: Bool = false) async throws -> AnisetteData {
        let identity = identityKey(settings: settings, scope: scope)
        if forceFresh {
            forgetAnisette(scope: scope)
        } else if let cached = cachedAnisette(identity: identity, scope: scope) {
            LogStore.shared.info("Anisette 命中 5 分钟内的复用缓存，跳过网络请求")
            return cached
        }

        if settings.anisetteSource == .local {
            return try await fetchLocal(identity: identity, scope: scope, settings: settings)
        }
        return try await fetchRemote(identity: identity, scope: scope, settings: settings)
    }

    /// 本地 ODA：用外部导入的 ADI 原生库在设备内直接生成指纹。
    /// 不经过节点列表；ADI blob 用独立 key 存放，与远程节点的 blob 隔离。
    /// provisioning 仍需连 Apple 服务器，网络抖动按瞬时错误处理。
    private func fetchLocal(identity: String, scope: Scope, settings: Settings) async throws -> AnisetteData {
        let local = AnisetteLocalService.shared
        guard local.isReady() else {
            throw SLToolError.message("本地 Anisette 库未就绪，请到 设置 → Anisette → 数据来源 导入库文件")
        }

        // 预检放在重试循环外：网络到不了 Apple 就秒退，不做无意义的重试，也不进入挂起等待。
        let reachable = try await Self.probeAppleReachability()
        guard reachable else {
            throw SLToolError.message("本地生成需要直连 Apple（gsa.apple.com），当前网络连不上。请检查网络/VPN，或到 设置 → Anisette → 数据来源 切回「远程节点」登录。")
        }

        let headers = Self.makeHeaders(settings: settings)
        let identifier = deviceIdentifier
        var current = state
        let blob = current.blobs[Self.localBlobKey].flatMap { Data(base64Encoded: $0) }

        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 600_000_000) }
            do {
                // 硬超时竞速：到点立即抛错返回，不等待底层打不断的请求；
                // 超时文案带 "timed out"，被 isTransientNetworkError 识别为可重试。
                let result = try await Self.withHardTimeout(
                    seconds: TimeInterval(Self.localProvisionTimeoutSeconds),
                    onTimeout: {
                        SLToolError.message("本地 Anisette 连接 Apple 超时（timed out，\(Self.localProvisionTimeoutSeconds) 秒）。请检查网络/VPN，或到 设置 → Anisette → 数据来源 切回「远程节点」登录。")
                    }
                ) {
                    try await local.fetch(identifier: identifier,
                                          existingAdiBlob: attempt == 0 ? blob : nil,
                                          headers: headers)
                }
                if let newBlob = result.newAdiBlob {
                    current.blobs[Self.localBlobKey] = newBlob.base64EncodedString()
                }
                current.lastServer = "本地生成"
                store.write(current, to: stateKey)
                rememberAnisette(result.data, identity: identity, scope: scope)
                LogStore.shared.info("Anisette 本地生成成功（未走远程节点）")
                return result.data
            } catch {
                // 用户取消：直接透传，不重试、不本地化成网络错误，让登录页干净退出。
                if error is CancellationError || Task.isCancelled { throw error }
                // ADI 失效：清掉本地 blob 空手重试一次（与远程分支同策略）。
                if Self.isReprovisionError(error), blob != nil, attempt == 0 {
                    LogStore.shared.warn("本地 Anisette 的 ADI 已失效，正在重置并重新配置")
                    current.blobs.removeValue(forKey: Self.localBlobKey)
                    store.write(current, to: stateKey)
                    manager.clearCache()
                    continue
                }
                if Self.isTransientNetworkError(error), attempt == 0 {
                    LogStore.shared.warn("本地 Anisette 超时或网络抖动，正在重试：\(error.localizedDescription)")
                    continue
                }
                LogStore.shared.warn("本地 Anisette 失败：\(AuthService.localize(error).localizedDescription)")
                throw AuthService.localize(error)
            }
        }
        throw SLToolError.message("本地 Anisette 生成失败")
    }

    private func fetchRemote(identity: String, scope: Scope, settings: Settings) async throws -> AnisetteData {
        let addresses = await resolveAddresses(settings: settings)
        guard !addresses.isEmpty else { throw SLToolError.message("没有可用的 Anisette 服务器") }

        let pinned = !settings.pinnedAnisetteServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let attempts = pinned ? addresses : Array(addresses.prefix(autoAttemptLimit))
        let headers = Self.makeHeaders(settings: settings)

        var current = state
        current.servers = addresses

        LogStore.shared.info("Anisette：本次使用 \(attempts.count) 台（共 \(addresses.count) 台）\(headers == nil ? "" : "，已应用客户端信息覆盖")")

        var lastError: Error?
        for (index, address) in attempts.enumerated() {
            guard let url = URL(string: address) else { continue }
            if index > 0 {
                try? await Task.sleep(nanoseconds: attemptGap)
            }

            // 单节点尝试次数：节点越多，单节点重试越少，保证总体请求预算可控。
            // - ADI 失效：清掉这份 blob，下一次空手重试走完整 V3 provisioning；
            // - 瞬时网络抖动（连接中断 / 超时）：短间隔重试。固定单节点时一次抖动
            //   不该直接报「网络连接已中断」，这里自动重试几次，成功率明显更高。
            // pinned 单节点给 3 次；自动模式有 3 台备用，单节点 2 次即可，避免叠加放大耗时。
            let perNodeTries = pinned ? 3 : 2
            for attempt in 0..<perNodeTries {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 500_000_000 * UInt64(attempt))
                }
                let blob = current.blobs[address].flatMap { Data(base64Encoded: $0) }
                do {
                    let result = try await manager.fetchAnisetteData(mode: .remote(server: url),
                                                                     identifier: deviceIdentifier,
                                                                     existingAdiBlob: blob,
                                                                     headers: headers)
                    if let newBlob = result.newAdiBlob {
                        current.blobs[address] = newBlob.base64EncodedString()
                    }
                    current.lastServer = address
                    store.write(current, to: stateKey)
                    rememberAnisette(result.data, identity: identity, scope: scope)
                    LogStore.shared.info("Anisette 获取成功：\(url.host ?? address)")
                    return result.data
                } catch {
                    lastError = error
                    // ADI 失效：清掉坏 blob，让下一次 attempt 以 nil 重新 provisioning。
                    if Self.isReprovisionError(error), blob != nil {
                        LogStore.shared.warn("Anisette 节点 \(url.host ?? address) 的 ADI 已失效，正在重置并重新配置")
                        current.blobs.removeValue(forKey: address)
                        store.write(current, to: stateKey)
                        manager.clearCache()
                        continue
                    }
                    // 服务端 5xx（502/503/504）：对齐 SideStore failover——同节点重试无意义，
                    // 立即 break 跳到下一台节点。这是本次「固定节点 502 挂死」的直接修复。
                    if Self.isServerFailure(error) {
                        LogStore.shared.warn("Anisette 节点 \(url.host ?? address) 服务端故障，切换到下一台：\(AuthService.localize(error).localizedDescription)")
                        break
                    }
                    // 网络抖动且还有机会：重试同一节点。
                    if Self.isTransientNetworkError(error), attempt < perNodeTries - 1 {
                        LogStore.shared.warn("Anisette 网络抖动 \(url.host ?? address)，正在重试（\(attempt + 1)/\(perNodeTries)）：\(error.localizedDescription)")
                        continue
                    }
                    LogStore.shared.warn("Anisette 失败 \(url.host ?? address)：\(AuthService.localize(error).localizedDescription)")
                    break
                }
            }
        }

        // 所有节点都失败：对齐 SideStore syncOnFailureIfNeeded，触发一次节点列表刷新，
        // 让下次重试能拿到新节点（15 分钟限流，避免密集失败时反复打列表接口）。
        await refreshCatalogOnFailure(settings: settings)
        throw AuthService.localize(lastError ?? SLToolError.message("所有 Anisette 服务器都失败"))
    }

    /// 判断是否为服务端 5xx 故障（节点临时不可用，应切换节点而非同节点重试）。
    private static func isServerFailure(_ error: Error) -> Bool {
        if let anisetteError = error as? SideSign.AnisetteError,
           case .badServerResponse(let code, _) = anisetteError,
           code >= 500 && code < 600 {
            return true
        }
        let raw = error.localizedDescription
        return raw.contains("服务器返回 5") || raw.contains("Bad Gateway")
            || raw.contains("Service Unavailable") || raw.contains("Gateway Timeout")
    }

    /// 所有节点失败后刷新节点列表（对齐 SideStore syncOnFailureIfNeeded）。
    /// 15 分钟限流，避免续签密集失败时反复打列表接口。
    private func refreshCatalogOnFailure(settings: Settings) async {
        let now = Date()
        if let last = lastCatalogRefreshFailure, now.timeIntervalSince(last) < 15 * 60 { return }
        lastCatalogRefreshFailure = now
        let before = AnisetteServerCatalog.shared.servers.count
        await AnisetteServerCatalog.shared.refresh(settings: settings)
        let after = AnisetteServerCatalog.shared.servers.count
        LogStore.shared.info("全节点失败后已刷新节点列表：\(before) → \(after) 台")
    }
    private var lastCatalogRefreshFailure: Date?

    /// 手动检测单个服务器：只申请 Anisette 数据，不会登录 Apple ID
    func test(_ server: AnisetteServer, settings: Settings) async -> TestOutcome {
        if let lastTestAt, Date().timeIntervalSince(lastTestAt) < testCooldown {
            return TestOutcome(ok: false, message: "请等 \(Int(testCooldown)) 秒后再检测", milliseconds: 0)
        }
        lastTestAt = Date()

        guard let url = URL(string: server.address) else {
            return TestOutcome(ok: false, message: "地址无效", milliseconds: 0)
        }
        let started = Date()
        do {
            _ = try await manager.fetchAnisetteData(mode: .remote(server: url),
                                                    identifier: UUID(),
                                                    existingAdiBlob: nil,
                                                    headers: Self.makeHeaders(settings: settings))
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return TestOutcome(ok: true, message: "可用 · \(ms) ms", milliseconds: ms)
        } catch {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return TestOutcome(ok: false,
                               message: AuthService.localize(error).localizedDescription,
                               milliseconds: ms)
        }
    }

    // MARK: - 本地库管理

    /// 外部导入的库是否已就绪（设置页显示用）。
    var isLocalLibsReady: Bool { AnisetteLocalService.shared.isReady() }

    /// 需要的库文件名（设置页显示用，取自 SideSign 常量，不硬编码）。
    var localRequiredNames: [String] { AnisetteLocalService.shared.requiredNames }

    /// 本地库落地目录（设置页显示用）。
    var localLibsDirectory: URL { AnisetteLocalService.shared.libsDirectory }

    /// 从用户选择的文件导入库：放到后台线程做解压/复制，避免卡住 UI。
    func importLocalLibraries(from urls: [URL]) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            try AnisetteLocalService.shared.importLibraries(from: urls)
        }.value
    }

    /// 删除本地库并清掉本地 blob（不动远程节点配置）。
    func removeLocalLibraries() {
        AnisetteLocalService.shared.removeLibraries()
        forgetAnisette()
        var current = state
        current.blobs.removeValue(forKey: Self.localBlobKey)
        store.write(current, to: stateKey)
        manager.clearCache()
        LogStore.shared.info("本地 Anisette 库已删除，本地 blob 已清空")
    }

    /// 检测本地库能否真正生成一份 Anisette 数据（只取数据，不登录 Apple ID）。
    func testLocal(settings: Settings) async -> TestOutcome {
        if let lastTestAt, Date().timeIntervalSince(lastTestAt) < testCooldown {
            return TestOutcome(ok: false, message: "请等 \(Int(testCooldown)) 秒后再检测", milliseconds: 0)
        }
        lastTestAt = Date()
        let started = Date()
        do {
            let result = try await AnisetteLocalService.shared.fetch(
                identifier: UUID(),
                existingAdiBlob: nil,
                headers: Self.makeHeaders(settings: settings))
            _ = result
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return TestOutcome(ok: true, message: "可用 · \(ms) ms", milliseconds: ms)
        } catch {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return TestOutcome(ok: false,
                               message: AuthService.localize(error).localizedDescription,
                               milliseconds: ms)
        }
    }

    func clearCache() {
        forgetAnisette()
        store.remove(stateKey)
        UserDefaults.standard.removeObject(forKey: "sl.anisette.identifier")
        // 内存里还可能留着上一次的 Anisette，不清掉会立刻被下一次请求复用
        manager.clearCache()
        // 注意：只清指纹 blob / 设备标识，不删 AnisetteLocal 库目录 ——
        // 那是用户费劲从外部导入的文件，清缓存不该让它凭空消失。
        LogStore.shared.info("Anisette 缓存已清除（本地库文件保留）")
    }

    /// 登录被 -22421/-22411 拒绝后，用户点「重试登录」时调用。
    /// 与 clearCache 的区别：保留节点清单和上次成功节点（不打断整体配置），
    /// 但清掉全部 ADI blob 并跳过上次失败节点，让 Apple 看到一份真正不同的设备身份。
    /// 仅手动重试调用，不会在后台续期里触发，因此不会莫名其妙要求重新 2FA。
    func resetForLoginRetry() {
        forgetAnisette()
        var current = state
        if !current.blobs.isEmpty {
            current.blobs.removeAll()
        }
        // 上次节点正是返回拒绝的那台，跳过它换一台试
        current.lastServer = nil
        store.write(current, to: stateKey)
        manager.clearCache()
        LogStore.shared.info("登录重试：已重置全部 ADI 并跳过上次节点，将重新配置设备身份")
    }

    /// 客户端信息是全局覆盖：换指纹后，所有节点当初签发的 ADI 都不再匹配。
    func clearAllBlobs() {
        forgetAnisette()
        var current = state
        if !current.blobs.isEmpty {
            current.blobs.removeAll()
            store.write(current, to: stateKey)
        }
        // 即使磁盘上没有 ADI，内存缓存也可能拿到旧指纹的数据
        manager.clearCache()
        LogStore.shared.info("客户端信息已变化，已清空全部节点的 ADI")
    }

    /// 仅切换「远程节点 / 本地生成」来源时调用：只丢内存里的 5 分钟指纹缓存，
    /// 磁盘上的 ADI blob 保留。两套来源的 blob 本就隔离——远程按节点地址存，
    /// 本地用 `__local_oda__` 独立 key——切回来直接复用即可，不需要重新走完整
    /// V3 provisioning。之前这里误用 clearAllBlobs()，导致来回切一次来源就把
    /// 攒了很久的远程 blob 全清空，之后每次续签都重新配置设备身份、明显变慢。
    func clearMemoryCacheForSourceSwitch() {
        forgetAnisette()
        LogStore.shared.info("已切换 Anisette 来源：清掉内存指纹缓存，保留磁盘 ADI blob")
    }

    /// 导入新的本地 ADI 库后调用：新库的机器身份不同，本地那份 blob 必须丢弃；
    /// 远程节点按地址存的 blob 不受影响，无需一起清。
    func clearLocalBlobForRelib() {
        forgetAnisette()
        var current = state
        if current.blobs.removeValue(forKey: Self.localBlobKey) != nil {
            store.write(current, to: stateKey)
        }
        LogStore.shared.info("已更换本地 ADI 库：清掉本地 blob，保留远程节点 blob")
    }

    // MARK: - 客户端信息同步

    /// GET {server}/v3/client_info
    func fetchClientIdentity(from address: String) async throws -> ClientIdentity {
        guard let base = URL(string: address) else {
            throw SLToolError.message("服务器地址无效")
        }
        let url = base.appendingPathComponent("v3").appendingPathComponent("client_info")
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(status) else {
            throw SLToolError.message("该服务器没有提供客户端信息（HTTP \(status)）")
        }
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            throw SLToolError.message("客户端信息格式不正确")
        }

        func value(_ keys: [String]) -> String? {
            keys.compactMap { dict[$0] }.first { !$0.isEmpty }
        }

        guard let clientInfo = value(["client_info", "clientInfo", "X-Mme-Client-Info"]),
              let userAgent = value(["user_agent", "userAgent", "User-Agent"]) else {
            throw SLToolError.message("该服务器没有提供 client_info / user_agent")
        }

        return ClientIdentity(clientInfo: clientInfo,
                              userAgent: userAgent,
                              deviceID: value(["custom_device_id", "customDeviceID", "X-Mme-Device-Id"]),
                              localUserID: value(["custom_local_user_id", "customLocalUserID", "X-Apple-I-MD-LU"]),
                              locale: value(["custom_locale", "customLocale", "X-Apple-Locale"]),
                              timeZone: value(["custom_time_zone", "customTimeZone", "X-Apple-I-TimeZone"]),
                              serialNumber: value(["custom_serial_number", "customSerialNumber", "X-Apple-I-SRL-NO"]),
                              routingInfo: value(["custom_routing_info", "customRoutingInfo", "X-Apple-I-MD-RINFO"]),
                              xcodeVersion: value(["custom_xcode_version", "customXcodeVersion", "X-Xcode-Version"]),
                              raw: dict)
    }

    static func overridesJSON(_ identity: ClientIdentity) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: identity.raw, options: [.sortedKeys]) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// 内置默认的新版 Mac 设备指纹（对齐 iLoader src-tauri/src/account.rs 的 client_info override）。
    /// 节点上报的 client_info 过旧会被 Apple GSA 边缘层返回 503；这份是已知可用的近期版本。
    /// client_info 与 UA 必须成对使用，只换一个会造成指纹不一致，更容易被拒。
    static let defaultModernClientInfo = "<MacBookPro17,1> <Mac OS X;27.2.1;26B131> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    static let defaultModernUserAgent = "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0"

    /// 新版设备信息当前生效的覆盖字典。
    /// - 用户没有自定义（modernClientInfoOverrides 为空）→ 用内置默认值；
    /// - 自定义过 → 解析用户保存的 JSON（client_info + user_agent），缺字段用默认值补齐，
    ///   保证 client_info 与 UA 始终成对，不会因为只改一个造成指纹不一致。
    /// 解析失败一律回退内置默认，绝不让坏数据进请求链路。
    static func modernOverrideDictionary(_ settings: Settings) -> [String: String] {
        let text = settings.modernClientInfoOverrides.trimmingCharacters(in: .whitespacesAndNewlines)
        var dict: [String: String] = [:]
        if !text.isEmpty,
           let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data),
           let parsed = obj as? [String: String] {
            dict = parsed
        }
        let info = dict["client_info"] ?? dict["clientInfo"] ?? ""
        let ua = dict["user_agent"] ?? dict["userAgent"] ?? ""
        return [
            "client_info": info.isEmpty ? defaultModernClientInfo : info,
            "user_agent": ua.isEmpty ? defaultModernUserAgent : ua
        ]
    }

    /// 当前实际生效的设备指纹覆盖字典。
    /// - useModernClientInfo 开：返回新版指纹（内置默认或用户自定义，透镜，不改底层 anisetteOverrides），
    ///   关掉开关立刻恢复用户从节点同步 / 手动编辑的值，两份互不污染。
    /// - 只在「请求链路 + 界面预览」使用；编辑、同步、清除仍直接操作底层 anisetteOverrides。
    static func effectiveOverrideDictionary(_ settings: Settings) -> [String: String] {
        if settings.useModernClientInfo {
            return modernOverrideDictionary(settings)
        }
        return overrideDictionary(settings)
    }

    /// 用户是否已自定义过新版设备信息（用于界面显示「默认 / 自定义」与恢复默认按钮）。
    static func isModernCustomized(_ settings: Settings) -> Bool {
        !settings.modernClientInfoOverrides.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 从覆盖里取出 User-Agent（用于 SideSign 发往 Apple 的请求）
    static func userAgentOverride(from settings: Settings) -> String? {
        let dict = effectiveOverrideDictionary(settings)
        return dict["user_agent"] ?? dict["userAgent"] ?? dict["User-Agent"]
    }

    static func clientInfoPreview(from settings: Settings) -> String? {
        let dict = effectiveOverrideDictionary(settings)
        return dict["client_info"] ?? dict["clientInfo"]
    }

    /// 新版设备信息（内置默认或用户自定义）的 clientInfo，供界面单独显示，
    /// 不受开关状态影响——开关关着也能看到「打开后会用哪份」。
    static func modernClientInfoPreview(from settings: Settings) -> String {
        modernOverrideDictionary(settings)["client_info"] ?? defaultModernClientInfo
    }

    /// 新版设备信息当前生效的 User-Agent，供界面单独显示。
    static func modernUserAgentPreview(from settings: Settings) -> String {
        modernOverrideDictionary(settings)["user_agent"] ?? defaultModernUserAgent
    }

    /// 节点同步那份的 clientInfo（独立于新版那份），
    /// 供「已同步客户端信息」卡片显示，避免开关打开时与下方新版内容串台。
    static func syncedClientInfoPreview(from settings: Settings) -> String? {
        let dict = overrideDictionary(settings)
        return dict["client_info"] ?? dict["clientInfo"]
    }

    /// 上游 2026-11-20 起 Apple GSA 边缘层拒绝 X-Mme-Client-Info 中的 `macOS;`，
    /// 唯一可用写法是 `Mac OS X;`。命中这个旧标签时无论换哪个节点都会 503。
    static func hasLegacyOSLabel(in settings: Settings) -> Bool {
        guard let info = clientInfoPreview(from: settings) else { return false }
        return info.localizedCaseInsensitiveContains("macOS;")
    }

    /// 把 `macOS;` 改成 `Mac OS X;`，设备型号、系统版本、AuthKit 原样保留。
    /// 返回修正后的 overrides JSON；没有需要修的内容时返回 nil。
    static func normalizedOverrides(_ settings: Settings) -> String? {
        let dict = overrideDictionary(settings)
        guard let key = ["client_info", "clientInfo"].first(where: { dict[$0] != nil }),
              let info = dict[key],
              info.localizedCaseInsensitiveContains("macOS;") else { return nil }
        var updated = dict
        updated[key] = info.replacingOccurrences(of: "macOS;", with: "Mac OS X;", options: .caseInsensitive)
        guard let data = try? JSONSerialization.data(withJSONObject: updated, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func overrideDictionary(_ settings: Settings) -> [String: String] {
        guard let data = settings.anisetteOverrides.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return dict
    }

    private static func makeHeaders(settings: Settings) -> AnisetteRequestHeaders? {
        let dict = effectiveOverrideDictionary(settings)
        guard !dict.isEmpty else { return nil }

        func value(_ keys: [String]) -> String? {
            keys.compactMap { dict[$0] }.first { !$0.isEmpty }
        }

        var headers = AnisetteRequestHeaders()
        headers.clientInfo = value(["client_info", "clientInfo"])
        headers.userAgent = value(["user_agent", "userAgent"])
        headers.deviceID = value(["custom_device_id", "customDeviceID"])
        headers.localUserID = value(["custom_local_user_id", "customLocalUserID"])
        headers.locale = value(["custom_locale", "customLocale"])
        headers.timeZone = value(["custom_time_zone", "customTimeZone"])
        headers.serialNumber = value(["custom_serial_number", "customSerialNumber"])
        headers.routingInfo = value(["custom_routing_info", "customRoutingInfo"])
        return headers
    }

    /// 服务端 ADI 失效：必须清空本地 blob 重新走 provisioning，
    /// 单纯换节点只是绕开问题，下次还会踩到同一份失效缓存。
    private static func isReprovisionError(_ error: Error) -> Bool {
        let raw = error.localizedDescription
        return raw.contains("-45061")
            || raw.localizedCaseInsensitiveContains("not provisioned for this server")
            || raw.localizedCaseInsensitiveContains("reprovision")
            || raw.localizedCaseInsensitiveContains("GetHeadersError")
            || raw.localizedCaseInsensitiveContains("no usable account")
    }

    /// 瞬时网络错误：连接被中断、超时、DNS / 网关抖动。
    /// 这类错误重试通常就能成功，不重试会直接把偶发抖动显示成「登录失败」。
    static func isTransientNetworkError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .secureConnectionFailed,
                 .resourceUnavailable, .cannotLoadFromNetwork:
                return true
            default:
                break
            }
            // 用原始错误码兜底：不同 Foundation 版本对部分 URLError.Code 的命名不一致。
            let transientCodes = [-1001, -1003, -1004, -1005, -1009, -1200]
            if transientCodes.contains(urlError.errorCode) { return true }
        }
        // 节点临时故障（502 Bad Gateway / 503 / 504）：对齐 SideStore，
        // 5xx 是服务端短暂不可用，换一台节点通常立刻恢复，必须当作可重试。
        if let anisetteError = error as? SideSign.AnisetteError,
           case .badServerResponse(let code, _) = anisetteError,
           code >= 500 && code < 600 {
            return true
        }
        let raw = error.localizedDescription
        // 文案兜底：错误经 localize 后是「Anisette 服务器返回 502：Bad Gateway」。
        if raw.contains("服务器返回 5") || raw.contains("Bad Gateway")
            || raw.contains("Service Unavailable") || raw.contains("Gateway Timeout") {
            return true
        }
        return raw.localizedCaseInsensitiveContains("network connection")
            || raw.localizedCaseInsensitiveContains("internet connection")
            || raw.localizedCaseInsensitiveContains("timed out")
            || raw.localizedCaseInsensitiveContains("time out")
            || raw.localizedCaseInsensitiveContains("connection reset")
            || raw.localizedCaseInsensitiveContains("econnreset")
            || raw.contains("网络连接已中断")
            || raw.contains("似乎已断开")
    }

    // MARK: - 地址解析

    private func resolveAddresses(settings: Settings) async -> [String] {
        let pinned = settings.pinnedAnisetteServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pinned.isEmpty {
            // 固定节点优先，但保留内置备用节点做 failover——对齐 SideStore：
            // 单台固定节点挂掉（502 / 超时）时能自动切到备用，避免一棵树吊死。
            // 固定节点正常时第一台就成功返回，不会请求备用节点，行为与之前一致。
            var list = [pinned]
            for fallback in Settings.fallbackAnisetteServers where !list.contains(fallback) {
                list.append(fallback)
            }
            return list
        }

        var catalog = AnisetteServerCatalog.shared.servers
        if catalog.isEmpty {
            catalog = await AnisetteServerCatalog.shared.refresh(settings: settings)
        }

        var list = catalog.map(\.address)
        if list.isEmpty { list = state.servers }
        // 远程列表只剩 1 台时也要用内置节点补齐：单节点 ADI 失效会没有第二台可切，
        // 续签就一直卡在同一个错误上。自动尝试取前 autoAttemptLimit 台，
        // 兜底追加在后面，既不改变现有优先级，又保证有备用节点。
        for fallback in Settings.fallbackAnisetteServers where !list.contains(fallback) {
            list.append(fallback)
        }
        if list.isEmpty { list = Settings.fallbackAnisetteServers }

        let manual = settings.anisetteServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty {
            list.removeAll { $0 == manual }
            list.insert(manual, at: 0)
        }

        // 上次成功的节点优先，减少等待
        if let last = state.lastServer, list.contains(last) {
            list.removeAll { $0 == last }
            list.insert(last, at: 0)
        }

        var seen = Set<String>()
        return list.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}