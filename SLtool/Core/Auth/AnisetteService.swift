import Foundation
import SideSign

/// Anisette 数据获取：按服务器隔离 ADI、支持指定节点、失败有限次切换。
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

        var current = state
        current.servers = addresses

        LogStore.shared.info("Anisette：本次使用 \(attempts.count) 台（共 \(addresses.count) 台）")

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
                                                                 headers: nil)
                if let newBlob = result.newAdiBlob {
                    current.blobs[address] = newBlob.base64EncodedString()
                }
                current.lastServer = address
                store.write(current, to: stateKey)
                LogStore.shared.info("Anisette 获取成功：\(url.host ?? address)")
                return result.data
            } catch {
                lastError = error
                LogStore.shared.warn("Anisette 失败 \(url.host ?? address)：\(AuthService.localize(error).localizedDescription)")
            }
        }

        throw AuthService.localize(lastError ?? SLToolError.message("所有 Anisette 服务器都失败"))
    }

    /// 手动检测单个服务器：只申请 Anisette 数据，不会登录 Apple ID
    func test(_ server: AnisetteServer) async -> TestOutcome {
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
                                                    headers: nil)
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
        LogStore.shared.info("Anisette 缓存已清除")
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