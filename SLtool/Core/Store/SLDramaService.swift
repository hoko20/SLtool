import Foundation

// MARK: - 追剧 APP 资源站服务
//
// 第三方资源接口（默认 gd.hseon.cn），与 Apple 目录 / 下载账号完全隔离。
// 所有地址/分类/令牌都来自 StoreSettings，用户可在商店设置里改成自己的接口。
// 数据字段按实际返回容错解析：数字可能是 int 或字符串、部分字段可能为 null。

/// 列表项（列表接口 data.data[] 的元素）。
struct SLDramaItem: Identifiable, Hashable, Decodable {
    let id: Int
    let title: String
    let cover: String
    let notice: String
    let mark: String
    let createTimeText: String
    let updateTimeText: String
    let views: Int
    let downloads: Int

    enum CodingKeys: String, CodingKey {
        case id, title, cover, notice, mark
        case createTimeText = "create_time_text"
        case updateTimeText = "update_time_text"
        case views = "red_views"
        case downloads = "red_downloads"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = Self.flexInt(c, .id)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        cover = (try? c.decodeIfPresent(String.self, forKey: .cover)) ?? ""
        notice = (try? c.decodeIfPresent(String.self, forKey: .notice)) ?? ""
        mark = (try? c.decodeIfPresent(String.self, forKey: .mark)) ?? ""
        createTimeText = (try? c.decodeIfPresent(String.self, forKey: .createTimeText)) ?? ""
        updateTimeText = (try? c.decodeIfPresent(String.self, forKey: .updateTimeText)) ?? ""
        views = Self.flexInt(c, .views)
        downloads = Self.flexInt(c, .downloads)
    }

    /// 容错取整数：接口里 id/weigh 有时是 null，red_views 可能是字符串数字。
    private static func flexInt(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Int {
        if let v = try? c.decodeIfPresent(Int.self, forKey: key) { return v }
        if let s = try? c.decodeIfPresent(String.self, forKey: key), let v = Int(s) { return v }
        return 0
    }
}

/// 详情页里的「版本 / 链接 / 食用方式」条目（vers[]）。
struct SLDramaVersion: Identifiable, Hashable, Decodable {
    let key: String
    let value: String
    var id: String { key + "|" + value }

    enum CodingKeys: String, CodingKey { case key, value }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = (try? c.decodeIfPresent(String.self, forKey: .key)) ?? ""
        value = (try? c.decodeIfPresent(String.self, forKey: .value)) ?? ""
    }
}

/// 详情数据（articleDetail 的 data）。
struct SLDramaDetail: Decodable {
    let id: Int
    let title: String
    let cover: String
    let notice: String
    let content: String
    let mark: String
    let createTimeText: String
    let updateTimeText: String
    let versions: [SLDramaVersion]
    let images: [String]
    let files: [String]
    let views: Int
    let downloads: Int

    enum CodingKeys: String, CodingKey {
        case id, title, cover, notice, content, mark, images, files
        case createTimeText = "create_time_text"
        case updateTimeText = "update_time_text"
        case versions = "vers"
        case views = "red_views"
        case downloads = "red_downloads"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(Int.self, forKey: .id)) ?? 0
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        cover = (try? c.decodeIfPresent(String.self, forKey: .cover)) ?? ""
        notice = (try? c.decodeIfPresent(String.self, forKey: .notice)) ?? ""
        content = (try? c.decodeIfPresent(String.self, forKey: .content)) ?? ""
        mark = (try? c.decodeIfPresent(String.self, forKey: .mark)) ?? ""
        createTimeText = (try? c.decodeIfPresent(String.self, forKey: .createTimeText)) ?? ""
        updateTimeText = (try? c.decodeIfPresent(String.self, forKey: .updateTimeText)) ?? ""
        versions = (try? c.decodeIfPresent([SLDramaVersion].self, forKey: .versions)) ?? []
        images = Self.strings(c, .images)
        files = Self.strings(c, .files)
        views = (try? c.decodeIfPresent(Int.self, forKey: .views)) ?? 0
        downloads = (try? c.decodeIfPresent(Int.self, forKey: .downloads)) ?? 0
    }

    /// images/files 可能是字符串数组或对象数组，这里只取字符串；对象数组容错为空。
    private static func strings(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> [String] {
        (try? c.decodeIfPresent([String].self, forKey: key)) ?? []
    }
}

/// 列表分页结果。
struct SLDramaPage {
    let items: [SLDramaItem]
    let currentPage: Int
    let lastPage: Int
    let total: Int

    var hasMore: Bool { currentPage < lastPage }
}

/// 追剧资源站网络错误。
enum SLDramaError: LocalizedError {
    case badURL
    case httpStatus(Int)
    case apiFailed(String)
    case invalidData

    var errorDescription: String? {
        switch self {
        case .badURL: return "接口地址无效，请到商店设置检查"
        case .httpStatus(let code): return "服务器返回 \(code)"
        case .apiFailed(let msg): return msg.isEmpty ? "接口返回失败" : msg
        case .invalidData: return "数据格式无法解析"
        }
    }
}

final class SLDramaService {
    static let shared = SLDramaService()
    private init() {}

    /// 拉一页列表。
    func loadList(page: Int, settings: StoreSettings) async throws -> SLDramaPage {
        guard let url = settings.dramaListURL(page: page) else { throw SLDramaError.badURL }
        let data = try await fetchData(url)
        // 外层：{code,msg,data:{total,per_page,current_page,last_page,data:[...]}}
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw SLDramaError.invalidData
        }
        guard intValue(root["code"]) == 1 else {
            throw SLDramaError.apiFailed(root["msg"] as? String ?? "")
        }
        guard let payload = root["data"] as? [String: Any] else {
            throw SLDramaError.invalidData
        }
        let rows = payload["data"] as? [[String: Any]] ?? []
        let decoder = JSONDecoder()
        let items = rows.compactMap { try? decoder.decode(SLDramaItem.self, fromJSON: $0) }
        let current = intValue(payload["current_page"])
        let last = intValue(payload["last_page"])
        let total = intValue(payload["total"])
        return SLDramaPage(items: items, currentPage: current, lastPage: max(last, current), total: total)
    }

    /// 拉详情。
    func loadDetail(id: Int, settings: StoreSettings) async throws -> SLDramaDetail {
        guard let url = settings.dramaDetailURL(id: id) else { throw SLDramaError.badURL }
        let data = try await fetchData(url)
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw SLDramaError.invalidData
        }
        guard intValue(root["code"]) == 1 else {
            throw SLDramaError.apiFailed(root["msg"] as? String ?? "")
        }
        guard let obj = root["data"] as? [String: Any],
              let detail = try? JSONDecoder().decode(SLDramaDetail.self, fromJSON: obj) else {
            throw SLDramaError.invalidData
        }
        return detail
    }

    // MARK: - 内部

    private func fetchData(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0 (iOS)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else { throw SLDramaError.httpStatus(status) }
        return data
    }

    private func intValue(_ any: Any?) -> Int {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String, let i = Int(s) { return i }
        return 0
    }
}

// MARK: - JSON 容错辅助

private extension JSONDecoder {
    /// 从已解析的 [String: Any] 再解成具体模型（先序列化回 Data）。
    func decode<T: Decodable>(_ type: T.Type, fromJSON object: [String: Any]) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        return try decode(type, from: data)
    }
}
