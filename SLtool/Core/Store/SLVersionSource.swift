import Foundation
import Combine

/// 历史版本来源：一个返回版本数组的公开 JSON 接口模板。
/// 对齐 ipadn v2.3.5 的 VersionSource：默认三个来源，支持 {id}/{appId} 占位符，
/// 用户可在商店设置里启停、改地址、增删。
struct SLVersionSource: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    /// 接口模板，必须含 {id} / {appId} 占位符之一，且为 https。
    var urlTemplate: String
    /// 版本数组的容器键；空串表示响应根就是数组。
    var containerKey: String
    /// 源按「旧→新」返回时为 true（取尾部再反转成新→旧）。
    var reverse: Bool
    var enabled: Bool

    init(id: UUID = UUID(), name: String, urlTemplate: String,
         containerKey: String = "", reverse: Bool = false, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.urlTemplate = urlTemplate
        self.containerKey = containerKey
        self.reverse = reverse
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, urlTemplate, containerKey, reverse, enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        urlTemplate = try c.decodeIfPresent(String.self, forKey: .urlTemplate) ?? ""
        containerKey = try c.decodeIfPresent(String.self, forKey: .containerKey) ?? ""
        reverse = try c.decodeIfPresent(Bool.self, forKey: .reverse) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    static let placeholders = ["{id}", "{appId}", "{appid}", "{APPID}"]

    /// 三个默认公开来源，与 ipadn v2.3.5 保持一致。
    static let defaults: [SLVersionSource] = [
        SLVersionSource(name: "Timbrd",
                        urlTemplate: "https://api.timbrd.com/apple/app-version/index.php?id={id}",
                        containerKey: "", reverse: true),
        SLVersionSource(name: "Bilin",
                        urlTemplate: "https://apis.bilin.eu.org/history/{id}",
                        containerKey: "data", reverse: false),
        SLVersionSource(name: "iosdump",
                        urlTemplate: "https://iosdump.apdoilaan.work/history/{appId}",
                        containerKey: "data", reverse: false),
    ]

    var hasPlaceholder: Bool { Self.placeholders.contains { urlTemplate.contains($0) } }

    /// 用 App ID 填充模板得到请求地址；无占位符或非 https 返回 nil。
    func url(for appID: String) -> URL? {
        guard hasPlaceholder else { return nil }
        let filled = Self.placeholders.reduce(
            urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        ) { text, token in text.replacingOccurrences(of: token, with: appID) }
        guard let url = URL(string: filled), url.scheme?.lowercased() == "https", url.host != nil else {
            return nil
        }
        return url
    }
}

/// 版本来源的独立仓库。单独存一个 key，不改 StoreSettings 的存档结构（零迁移风险）。
final class SLVersionSourceStore: ObservableObject {
    static let shared = SLVersionSourceStore()
    private static let storeName = "store-version-sources"

    @Published var sources: [SLVersionSource] {
        didSet { Store.shared.write(sources, to: Self.storeName) }
    }

    private init() {
        let loaded = Store.shared.read([SLVersionSource].self, from: Self.storeName)
        sources = (loaded?.isEmpty == false) ? loaded! : SLVersionSource.defaults
    }

    func reset() { sources = SLVersionSource.defaults }

    /// 按稳定 ID 删除，避免调用方持有已失效的数组下标导致越界崩溃。
    func remove(id: UUID) { sources.removeAll { $0.id == id } }

    /// 按稳定 ID 更新，读写都以当前数组为准，不用调用方传入的下标。
    func update(id: UUID, _ mutate: (inout SLVersionSource) -> Void) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        var all = sources
        mutate(&all[index])
        sources = all
    }
}
