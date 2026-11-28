import Foundation
import SideSign

/// Anisette 数据获取：服务器列表 + 失败切换 + ADI 持久化（与 SideStore 的做法一致）。
final class AnisetteService {
    static let shared = AnisetteService()

    struct State: Codable {
        var adiBlob: String? = nil
        var lastServer: String? = nil
        var servers: [String] = []
    }

    private let manager = AnisetteDataManager.shared
    private let store = Store.shared
    private let stateKey = "anisette"

    private var state: State {
        get { store.read(State.self, from: stateKey) ?? State() }
        set { store.write(newValue, to: stateKey) }
    }

    var lastServer: String? { state.lastServer }
    var knownServers: [String] { state.servers }

    private var deviceIdentifier: UUID {
        if let value = UserDefaults.standard.string(forKey: "sl.anisette.identifier"),
           let uuid = UUID(uuidString: value) {
            return uuid
        }
        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: "sl.anisette.identifier")
        return uuid
    }

    func fetch(settings: Settings) async throws -> AnisetteData {
        let servers = await resolveServers(settings: settings)
        let urls = servers.compactMap { URL(string: $0) }
        guard !urls.isEmpty else { throw SLToolError.message("没有可用的 Anisette 服务器") }

        var current = state
        current.servers = servers
        store.write(current, to: stateKey)

        let blob = current.adiBlob.flatMap { Data(base64Encoded: $0) }
        let start = urls.firstIndex { $0.absoluteString == current.lastServer } ?? 0

        LogStore.shared.info("Anisette：\(urls.count) 台服务器，从 \(urls[start].host ?? "?") 开始")

        let used = URLBox()
        do {
            let result = try await manager.fetchAnisetteDataWithFailover(
                servers: urls,
                startIndex: start,
                identifier: deviceIdentifier,
                existingAdiBlob: blob,
                headers: nil,
                onError: { error in
                    LogStore.shared.warn("Anisette 服务器失败：\(error.localizedDescription)")
                    return false
                },
                onSuccess: { url in used.value = url }
            )

            var next = state
            next.servers = servers
            if let url = used.value { next.lastServer = url.absoluteString }
            if let newBlob = result.newAdiBlob { next.adiBlob = newBlob.base64EncodedString() }
            store.write(next, to: stateKey)

            LogStore.shared.info("Anisette 获取成功：\(next.lastServer ?? "?")")
            return result.data
        } catch {
            LogStore.shared.error("Anisette 全部失败：\(error.localizedDescription)")
            throw AuthService.localize(error)
        }
    }

    func clearCache() {
        store.remove(stateKey)
        UserDefaults.standard.removeObject(forKey: "sl.anisette.identifier")
        LogStore.shared.info("Anisette 缓存已清除")
    }

    // MARK: - 服务器列表

    private func resolveServers(settings: Settings) async -> [String] {
        var list: [String] = []

        if let url = URL(string: settings.anisetteListURL), !settings.anisetteListURL.isEmpty {
            do {
                let data = try await manager.fetchServerList(from: url)
                list = data.servers.filter { !$0.isHidden }.map(\.address)
                LogStore.shared.info("服务器列表已更新：\(list.count) 台")
            } catch {
                LogStore.shared.warn("获取服务器列表失败：\(error.localizedDescription)")
            }
        }

        if list.isEmpty { list = state.servers }
        if list.isEmpty { list = Settings.fallbackAnisetteServers }

        let manual = settings.anisetteServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty {
            list.removeAll { $0 == manual }
            list.insert(manual, at: 0)
        }

        var seen = Set<String>()
        return list.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

private final class URLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: URL?

    var value: URL? {
        get {
            lock.lock(); defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock(); defer { lock.unlock() }
            storage = newValue
        }
    }
}