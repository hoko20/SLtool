import Foundation

/// 商店浏览服务：只走 Apple 公开目录接口（itunes.apple.com），不需要商店登录。
/// 搜索、详情、榜单、应用图标都能在未登录时可用；真正下载 IPA 才需要 StoreAccountStore 里的商店会话。
final class SLStoreService {
    static let shared = SLStoreService()
    private init() {}

    // MARK: - 地区

    /// 常用地区。搜索时可切换，与账号购买地区无关。
    static let countries: [(code: String, name: String)] = [
        ("CN", "中国大陆"), ("US", "美国"), ("HK", "香港"), ("TW", "台湾"),
        ("JP", "日本"), ("GB", "英国"), ("SG", "新加坡"), ("KR", "韩国"),
        ("CA", "加拿大"), ("AU", "澳大利亚"), ("DE", "德国"), ("FR", "法国")
    ]

    /// App ID 在 selected 地区查不到时依次尝试的地区。
    private static let fallbackCountries = ["US", "CN", "HK", "TW", "JP", "GB", "SG", "CA", "AU", "KR", "DE", "FR"]

    // MARK: - 搜索

    /// 搜索或按 App ID 查询。关键词走 /search，App ID 走 /lookup，失败时跨地区回退。
    func search(_ query: SLStoreQuery, context: SLStoreContext, limit: Int = 50) async throws -> [SLStoreApp] {
        switch query {
        case .keyword(let text):
            return try await searchKeyword(text, context: context, limit: limit)
        case .appID(let id, _):
            return try await lookupAppID(id, context: context)
        case .chart(let chart):
            return try await loadChart(chart, context: context, limit: limit)
        }
    }

    private func searchKeyword(_ text: String, context: SLStoreContext, limit: Int) async throws -> [SLStoreApp] {
        let url = try endpoint("https://itunes.apple.com/search", items: [
            URLQueryItem(name: "term", value: text),
            URLQueryItem(name: "country", value: context.country),
            URLQueryItem(name: "entity", value: context.platform.searchEntity),
            URLQueryItem(name: "explicit", value: "no"),
            URLQueryItem(name: "limit", value: String(limit))
        ])
        let rows = try await jsonRows(url)
        let apps = rows.map(Self.mapApp).filter { !$0.id.isEmpty }
        return Self.dedup(apps)
    }

    private func lookupAppID(_ id: String, context: SLStoreContext) async throws -> [SLStoreApp] {
        let candidates = ([context.country] + Self.fallbackCountries)
            .compactMap { $0.uppercased() }
            .removingDuplicates()
        var answered = false
        var firstError: Error?
        for country in candidates {
            try Task.checkCancellation()
            let url = try endpoint("https://itunes.apple.com/lookup", items: [
                URLQueryItem(name: "id", value: id),
                URLQueryItem(name: "country", value: country)
            ])
            do {
                let rows = try await jsonRows(url)
                answered = true
                let matches = rows.filter { Self.string($0["trackId"]) == id || $0["bundleId"] != nil }
                let apps = matches.map(Self.mapApp).filter { !$0.id.isEmpty }
                if !apps.isEmpty { return Self.dedup(apps) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
                // 离线时其它地区也会同样失败，别慢慢试完
                if (error as NSError).domain == NSURLErrorDomain { break }
            }
        }
        if !answered, let firstError { throw firstError }
        return []
    }

    // MARK: - 榜单

    /// Apple RSS 榜单。country 用两位码（如 cn/us），平台决定 genre 与 limit。
    private func loadChart(_ chart: SLStoreChart, context: SLStoreContext, limit: Int) async throws -> [SLStoreApp] {
        let country = context.country.lowercased()
        let urlString = "https://rss.applemarketingtools.com/api/v2/\(country)/apps/top-free/\(min(limit, 100))/apps.json"
        // 付费榜/畅销榜走 itunes RSS 的旧接口；免费榜用新的 marketing tools，数据更稳
        let url: URL
        if chart == .free {
            url = try endpoint(urlString, items: [])
        } else {
            url = try endpoint("https://itunes.apple.com/\(country)/rss/\(chart.rssType)/limit=\(min(limit, 100))/json", items: [])
        }
        let data = try await fetch(url)
        let rows: [[String: Any]]
        if chart == .free {
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let feed = obj["feed"] as? [String: Any],
                  let results = feed["results"] as? [[String: Any]] else { return [] }
            rows = results
        } else {
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let feed = obj["feed"] as? [String: Any],
                  let entries = feed["entry"] as? [[String: Any]] else { return [] }
            rows = entries.map { Self.normalizeRSS($0) }
        }
        return Self.dedup(rows.map(Self.mapApp))
    }

    // MARK: - 详情

    /// 用 App ID 拿最新详情（版本、大小、更新说明）。
    func detail(appID: String, country: String = "CN") async throws -> SLStoreApp? {
        let url = try endpoint("https://itunes.apple.com/lookup", items: [
            URLQueryItem(name: "id", value: appID),
            URLQueryItem(name: "country", value: country)
        ])
        let rows = try await jsonRows(url)
        return rows.first.map(Self.mapApp)
    }

    // MARK: - 历史版本

    /// 历史版本列表。优先用公开可访问的 version 接口；失败时返回空数组，
    /// UI 会提示「需要商店登录」并引导用户走下载账号（功能 1 的完整能力依赖商店会话）。
    func versions(appID: String) async throws -> [SLStoreVersion] {
        // 这个接口是 Apple 内部目录页的一部分，无需登录即可读取版本历史；
        // 若某地区返回空，交由 UI 提示登录后再试。
        let url = try endpoint("https://apps.apple.com/cn/app/id\(appID)", items: [])
        let data = try await fetch(url)
        guard let html = String(data: data, encoding: .utf8) else { return [] }
        return Self.parseVersions(from: html)
    }

    // MARK: - 底层请求（带超时，走系统 URLSession）

    private func fetch(_ url: URL, timeout: TimeInterval = 15) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw SLStoreError.network("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        return data
    }

    private func jsonRows(_ url: URL) async throws -> [[String: Any]] {
        let data = try await fetch(url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SLStoreError.network("返回格式错误")
        }
        return obj["results"] as? [[String: Any]] ?? []
    }

    private func endpoint(_ base: String, items: [URLQueryItem]) throws -> URL {
        guard var comps = URLComponents(string: base) else { throw SLStoreError.badURL }
        if !items.isEmpty { comps.queryItems = items }
        guard let url = comps.url else { throw SLStoreError.badURL }
        return url
    }

    // MARK: - 解析

    private static func mapApp(_ raw: [String: Any]) -> SLStoreApp {
        let id = string(raw["trackId"]) ?? string(raw["id"]) ?? ""
        let icon = (string(raw["artworkUrl512"]) ?? string(raw["artworkUrl100"]))
            .flatMap(URL.init(string:)).map(sharpArtwork)
        return SLStoreApp(
            id: id,
            name: string(raw["trackName"]) ?? string(raw["name"]) ?? "",
            bundleID: string(raw["bundleId"]) ?? "",
            version: string(raw["version"]) ?? "",
            iconURL: icon,
            description: string(raw["description"]) ?? "",
            category: string(raw["primaryGenreName"]) ?? "",
            size: Int64(string(raw["fileSizeBytes"]) ?? "") ?? 0,
            price: string(raw["formattedPrice"]) ?? "",
            priceValue: (raw["price"] as? NSNumber)?.doubleValue,
            currency: string(raw["currency"]),
            rating: (raw["averageUserRating"] as? NSNumber)?.doubleValue ?? 0,
            minimumOS: string(raw["minimumOsVersion"]) ?? "",
            sellerURL: (string(raw["sellerUrl"])).flatMap(URL.init(string:))
        )
    }

    /// RSS entry -> lookup 风格的字典，复用 mapApp。
    private static func normalizeRSS(_ entry: [String: Any]) -> [String: Any] {
        func dict(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
        func label(_ value: Any?) -> String? {
            guard let d = value as? [String: Any] else { return nil }
            return d["label"] as? String
        }

        var out: [String: Any] = [:]
        let idDict = dict(entry["id"])
        out["trackId"] = idDict?["label"] ?? entry["id"]
        out["trackName"] = label(entry["name"]) ?? label(entry["im:name"])
        if let idDict, let attributes = idDict["attributes"] as? [String: Any] {
            out["bundleId"] = attributes["im:id"]
        }
        if let img = entry["im:image"] as? [[String: Any]], let last = img.last {
            out["artworkUrl100"] = last["label"]
        }
        if let category = dict(entry["category"]), let attributes = category["attributes"] as? [String: Any] {
            out["primaryGenreName"] = label(attributes)
        }
        out["formattedPrice"] = label(entry["im:price"])
        let priceDict = dict(entry["im:price"])
        let priceAttrs = priceDict.flatMap { $0["attributes"] as? [String: Any] }
        out["price"] = priceAttrs?["amount"] ?? priceDict?["amount"]
        out["currency"] = priceAttrs?["currency"] ?? priceDict?["currency"]
        return out
    }

    private static func string(_ value: Any?) -> String? {
        guard let value else { return nil }
        let text: String
        if let str = value as? String { text = str }
        else if let num = value as? NSNumber { text = num.stringValue }
        else { text = "\(value)" }
        return text.isEmpty ? nil : text
    }

    /// Apple CDN 的 100px 图标换成 512px。
    private static func sharpArtwork(_ url: URL) -> URL {
        guard let host = url.host?.lowercased(), host.hasSuffix(".mzstatic.com"),
              url.path.contains("/image/thumb/") else { return url }
        let last = url.lastPathComponent
        guard let size = Int(last.prefix(while: { $0.isNumber })), size < 512 else { return url }
        return url.deletingLastPathComponent().appendingPathComponent("512x512bb.png")
    }

    private static func dedup(_ apps: [SLStoreApp]) -> [SLStoreApp] {
        var seen = Set<String>()
        return apps.filter { seen.insert($0.id).inserted }
    }

    /// 从 App Store 网页里粗略解析版本历史。结构随 Apple 改版会变，
    /// 解析不到时不报错，交给 UI 提示用商店登录拿完整版本列表。
    private static func parseVersions(from html: String) -> [SLStoreVersion] {
        var result: [SLStoreVersion] = []
        // 页面里版本记录以 JSON 片段内嵌，抓 "version":"x" 与 "releaseNotes" 的组合
        let pattern = #""version(?:String)?":"([^"]{1,40})".{0,600}?"releaseNotes":"((?:[^"\\]|\\.)*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            guard match.numberOfRanges >= 3 else { continue }
            let version = ns.substring(with: match.range(at: 1))
            let notesRaw = ns.substring(with: match.range(at: 2))
            let notes = notesRaw.replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\\"", with: "\"")
            let id = "\(version)-\(notes.count)"
            if !result.contains(where: { $0.version == version }) {
                result.append(SLStoreVersion(id: id, version: version, date: "", releaseNotes: notes))
            }
        }
        return result
    }
}

private extension Array where Element: Hashable {
    func removingDuplicates() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
