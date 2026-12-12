import Foundation

/// 一条 App Store 用户评论。字段对齐 Apple 公开 RSS 评论源，保持精简。
struct SLAppReview: Identifiable, Equatable, Sendable {
    var id: String
    var author: String
    var title: String
    var body: String
    var rating: Int
    var version: String
    var date: Date?
}

/// App Store 公开评论源。只读、无登录、无持久缓存（避免内存与磁盘占用）。
enum SLReviewService {
    /// 评论源最多 10 页，每页 50 条。
    static let lastPage = 10

    enum Failure: LocalizedError {
        case badURL
        case http(Int)
        case invalid

        var errorDescription: String? {
            switch self {
            case .badURL: return "评论地址无效"
            case .http(let code): return "评论请求失败（HTTP \(code)）"
            case .invalid: return "评论返回格式错误"
            }
        }
    }

    /// 取某一地区某页评论（最新优先）。分页由调用方控制，这里不预取多页。
    static func reviews(appID: String, country: String, page: Int) async throws -> [SLAppReview] {
        guard UInt64(appID).map({ $0 > 0 }) == true,
              (1...lastPage).contains(page),
              let url = URL(string: "https://itunes.apple.com/\(country.lowercased())/rss/customerreviews/page=\(page)/id=\(appID)/sortby=mostrecent/json") else {
            return []
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
        guard (200...299).contains(http.statusCode) else { throw Failure.http(http.statusCode) }
        return parse(data)
    }

    /// 把 RSS JSON 转成评论数组。评论源里单条 entry 可能是对象而非数组，需兼容。
    static func parse(_ data: Data) -> [SLAppReview] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = json["feed"] as? [String: Any] else { return [] }
        let entries: [[String: Any]]
        if let list = feed["entry"] as? [[String: Any]] { entries = list }
        else if let one = feed["entry"] as? [String: Any] { entries = [one] }
        else { return [] }

        func label(_ entry: [String: Any], _ key: String) -> String {
            ((entry[key] as? [String: Any])?["label"] as? String) ?? ""
        }
        let dates = ISO8601DateFormatter()
        return entries.compactMap { entry in
            // 评论必定有评分；评论源里 App 自身那条没有评分，过滤掉。
            guard let rating = Int(label(entry, "im:rating")), (1...5).contains(rating) else { return nil }
            let author = (((entry["author"] as? [String: Any])?["name"] as? [String: Any])?["label"] as? String) ?? ""
            let id = label(entry, "id")
            return SLAppReview(id: id.isEmpty ? UUID().uuidString : id,
                               author: author,
                               title: label(entry, "title"),
                               body: label(entry, "content"),
                               rating: rating,
                               version: label(entry, "im:version"),
                               date: dates.date(from: label(entry, "updated")))
        }
    }
}
