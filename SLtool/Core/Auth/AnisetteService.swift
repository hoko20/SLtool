import Foundation
import SideSign
import AnisetteKit

/// Anisette 数据获取：按服务器隔离 ADI、支持指定节点、失败有限次切换，
/// 并支持从服务器同步 clientInfo / userAgent（修复 Apple 侧 503 / 401）。
final class AnisetteService {
    static let shared = AnisetteService()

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

    func fetch(settings: Settings) async throws -> AnisetteData {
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
                LogStore.shared.info("Anisette 获取成功：\(url.host ?? address)")
                return result.data
            } catch {
                // 服务端 ADI 失效（-45061 / GetHeadersError: not provisioned for this server）
                // 不能每次都拿同一个坏 blob 去撞：清掉这份 ADI，立刻空手重试一次，
                // 让客户端走完整 V3 provisioning。否则静默重登必失败，
                // 用户看到的就是 1100 → 自动续期失败 → 安装失败。
                if Self.isReprovisionError(error), blob != nil {
                    LogStore.shared.warn("Anisette 节点 \(url.host ?? address) 的 ADI 已失效，正在重置并重新配置")
                    current.blobs.removeValue(forKey: address)
                    store.write(current, to: stateKey)
                    manager.clearCache()
                    do {
                        let result = try await manager.fetchAnisetteData(mode: .remote(server: url),
                                                                         identifier: deviceIdentifier,
                                                                         existingAdiBlob: nil,
                                                                         headers: headers)
                        if let newBlob = result.newAdiBlob {
                            current.blobs[address] = newBlob.base64EncodedString()
                        }
                        current.lastServer = address
                        store.write(current, to: stateKey)
                        LogStore.shared.info("Anisette 重新配置成功：\(url.host ?? address)")
                        return result.data
                    } catch {
                        lastError = error
                        LogStore.shared.warn("Anisette 重新配置失败 \(url.host ?? address)：\(AuthService.localize(error).localizedDescription)")
                    }
                } else {
                    lastError = error
                    LogStore.shared.warn("Anisette 失败 \(url.host ?? address)：\(AuthService.localize(error).localizedDescription)")
                }
            }
        }

        throw AuthService.localize(lastError ?? SLToolError.message("所有 Anisette 服务器都失败"))
    }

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

    func clearCache() {
        store.remove(stateKey)
        UserDefaults.standard.removeObject(forKey: "sl.anisette.identifier")
        // 内存里还可能留着上一次的 Anisette，不清掉会立刻被下一次请求复用
        manager.clearCache()
        LogStore.shared.info("Anisette 缓存已清除")
    }

    /// 客户端信息是全局覆盖：换指纹后，所有节点当初签发的 ADI 都不再匹配。
    func clearAllBlobs() {
        var current = state
        if !current.blobs.isEmpty {
            current.blobs.removeAll()
            store.write(current, to: stateKey)
        }
        // 即使磁盘上没有 ADI，内存缓存也可能拿到旧指纹的数据
        manager.clearCache()
        LogStore.shared.info("客户端信息已变化，已清空全部节点的 ADI")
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

    /// 从覆盖里取出 User-Agent（用于 SideSign 发往 Apple 的请求）
    static func userAgentOverride(from settings: Settings) -> String? {
        let dict = overrideDictionary(settings)
        return dict["user_agent"] ?? dict["userAgent"] ?? dict["User-Agent"]
    }

    static func clientInfoPreview(from settings: Settings) -> String? {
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
        let dict = overrideDictionary(settings)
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

    // MARK: - 地址解析

    private func resolveAddresses(settings: Settings) async -> [String] {
        let pinned = settings.pinnedAnisetteServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pinned.isEmpty {
            return [pinned]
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