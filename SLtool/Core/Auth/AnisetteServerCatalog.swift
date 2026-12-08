import Foundation
import SideSign

/// 节点分级。上游 #1745 / #1790 实测：Mac 系节点能通过完整 V3 provisioning；
/// Android-ADI 系普遍在 finishMachineProvisioning 报 -29003 environment mismatch。
/// 列表里直接标出来，避免用户在这批节点上反复重试登录。
enum AnisetteServerTier: String {
    case mac
    case androidADI
    case unknown

    var label: String {
        switch self {
        case .mac: return "Mac 节点"
        case .androidADI: return "ADI 节点"
        case .unknown: return "未验证"
        }
    }

    var note: String {
        switch self {
        case .mac: return "社区验证可用，优先选择"
        case .androidADI: return "上游常见 -29003，不建议用于登录"
        case .unknown: return "来源未知，登录失败可先换 Mac 节点"
        }
    }
}

struct AnisetteServer: Codable, Identifiable, Hashable {
    var name: String
    var address: String
    var isCustom: Bool = false

    var id: String { address }

    init(name: String, address: String, isCustom: Bool = false) {
        self.name = name
        self.address = address
        self.isCustom = isCustom
    }

    /// 旧缓存没有 isCustom 字段，缺省按系统节点处理
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        address = try container.decodeIfPresent(String.self, forKey: .address) ?? ""
        isCustom = try container.decodeIfPresent(Bool.self, forKey: .isCustom) ?? false
    }

    var host: String {
        URL(string: address)?.host ?? address
    }

    var tier: AnisetteServerTier { AnisetteServerCatalog.tier(for: address) }
}

/// 服务器列表缓存：从 sidestore 的 servers.json 拉取，支持自定义添加。
final class AnisetteServerCatalog {
    static let shared = AnisetteServerCatalog()

    private let store = Store.shared
    private let key = "anisette.servers"
    private let manager = AnisetteDataManager.shared

    private(set) var servers: [AnisetteServer] = []

    private init() {
        servers = store.read([AnisetteServer].self, from: key) ?? []
    }

    /// 按 host 判定节点类型。只认明确已知的几台，其余一律「未验证」，
    /// 避免把未知节点误标成可用或不可用。
    static func tier(for address: String) -> AnisetteServerTier {
        let host = (URL(string: address)?.host ?? address).lowercased()
        // 服务器列表里同时出现过 mac-ani.jkcoxson.com 与 mac-an.jcxoxson.com 两种写法，
        // 都按 Mac 节点识别，避免标签显示「未验证」误导用户。
        let macHosts = ["mac-ani.jkcoxson.com", "mac-an.jcxoxson.com", "new.ani.sidestore.io", "anisette.lillq.me"]
        if macHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            return .mac
        }
        let adiHosts = ["ani.sidestore.zip", "ani.npeg.us"]
        if adiHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) })
            || host.contains("dadoum") || host.contains("anisette-v3") {
            return .androidADI
        }
        return .unknown
    }

    @discardableResult
    func refresh(settings: Settings) async -> [AnisetteServer] {
        guard let url = URL(string: settings.anisetteListURL), !settings.anisetteListURL.isEmpty else {
            return servers
        }
        do {
            let data = try await manager.fetchServerList(from: url)
            let remote = data.servers
                .filter { !$0.isHidden }
                .map { AnisetteServer(name: $0.name, address: $0.address) }
            let custom = servers.filter(\.isCustom)
            servers = dedupe(remote + custom)
            store.write(servers, to: key)
            LogStore.shared.info("服务器列表已更新：\(servers.count) 台")
        } catch {
            LogStore.shared.warn("服务器列表更新失败：\(error.localizedDescription)")
        }
        return servers
    }

    func addCustom(name: String, address: String) throws {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme,
              scheme == "https" || scheme == "http", url.host != nil else {
            throw SLToolError.message("服务器地址无效，需要以 http(s):// 开头")
        }
        guard !servers.contains(where: { $0.address == trimmed }) else {
            throw SLToolError.message("该服务器已存在")
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        servers.append(AnisetteServer(name: title.isEmpty ? (url.host ?? trimmed) : title,
                                      address: trimmed,
                                      isCustom: true))
        store.write(servers, to: key)
    }

    func remove(_ server: AnisetteServer) {
        guard server.isCustom else { return }
        servers.removeAll { $0.address == server.address }
        store.write(servers, to: key)
    }

    /// 清掉服务器列表缓存（含自定义节点），下次登录会自动重新拉取
    func clearCache() {
        store.remove(key)
        servers = []
        LogStore.shared.info("Anisette 服务器列表缓存已清除")
    }

    func server(for address: String) -> AnisetteServer? {
        servers.first { $0.address == address }
    }

    private func dedupe(_ list: [AnisetteServer]) -> [AnisetteServer] {
        var seen = Set<String>()
        return list.filter { seen.insert($0.address).inserted }
    }
}