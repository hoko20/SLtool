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

    /// 按 App ID 批量查商店资料。用于「已装应用」检查更新：一次请求最多 50 个 ID，
    /// 分批串行，只保留当前地区结果，避免跨地区串数据。返回以 App ID 为键。
    func lookup(ids: [String], country: String) async throws -> [String: SLStoreApp] {
        let unique = Array(Set(ids.compactMap { UInt64($0).map(String.init) })).sorted()
        guard !unique.isEmpty else { return [:] }
        var result: [String: SLStoreApp] = [:]
        for batch in stride(from: 0, to: unique.count, by: 50) {
            try Task.checkCancellation()
            let slice = Array(unique[batch..<min(batch + 50, unique.count)])
            let url = try endpoint("https://itunes.apple.com/lookup", items: [
                URLQueryItem(name: "id", value: slice.joined(separator: ",")),
                URLQueryItem(name: "country", value: country)
            ])
            let rows = try await jsonRows(url)
            for row in rows {
                let app = Self.mapApp(row)
                guard !app.id.isEmpty, unique.contains(app.id) else { continue }
                result[app.id] = app
            }
        }
        return result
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

    /// Apple 榜单：30 分钟磁盘缓存 + 双接口回退 + 7 天陈旧缓存兜底。
    /// 之前免费榜只打 marketing tools 一个地址，502 时整页空白且每次都要等满 15 秒。
    private func loadChart(_ chart: SLStoreChart, context: SLStoreContext, limit: Int) async throws -> [SLStoreApp] {
        let country = context.country.lowercased()
        let cacheURL = Self.chartCacheURL(chart: chart, country: country, platform: context.platform)
        if let fresh = Self.readChartCache(cacheURL, chart: chart, maxAge: 30 * 60) {
            return fresh
        }

        var lastError: Error?
        for url in Self.chartEndpoints(chart: chart, country: country, limit: min(limit, 100)) {
            do {
                let data = try await fetch(url, timeout: 8)
                let apps = try Self.parseChart(data, chart: chart)
                Self.writeChartCache(data, to: cacheURL)
                return apps
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if lastError == nil { lastError = error }
            }
        }

        // 备用接口也失败：宁可展示最近一次成功结果，也不要空白页。
        if let stale = Self.readChartCache(cacheURL, chart: chart, maxAge: 7 * 24 * 3600) {
            return stale
        }
        throw lastError ?? SLStoreError.network("榜单请求失败")
    }

    /// 主接口 marketing tools，备接口 itunes 老 RSS；任一成功即返回。
    private static func chartEndpoints(chart: SLStoreChart, country: String, limit: Int) -> [URL] {
        let marketingPath: String
        switch chart {
        case .free: marketingPath = "top-free"
        case .paid: marketingPath = "top-paid"
        case .grossing: marketingPath = "top-grossing"
        }
        return [
            "https://rss.applemarketingtools.com/api/v2/\(country)/apps/\(marketingPath)/\(limit)/apps.json",
            "https://itunes.apple.com/\(country)/rss/\(chart.rssType)/limit=\(limit)/json"
        ].compactMap(URL.init(string:))
    }

    /// 兼容两种榜单 JSON 结构：新的 feed.results 与旧的 feed.entry。
    private static func parseChart(_ data: Data, chart: SLStoreChart) throws -> [SLStoreApp] {
        _ = chart
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = obj["feed"] as? [String: Any] else {
            throw SLStoreError.network("榜单返回格式错误")
        }
        let rows: [[String: Any]]
        if let results = feed["results"] as? [[String: Any]] {
            rows = results
        } else if let entries = feed["entry"] as? [[String: Any]] {
            rows = entries.map { normalizeRSS($0) }
        } else {
            throw SLStoreError.network("榜单返回格式错误")
        }
        return dedup(rows.map(mapApp))
    }

    private static func chartCacheURL(chart: SLStoreChart, country: String,
                                      platform: SLStorePlatform) -> URL {
        let name = "chart-\(country)-\(platform.rawValue)-\(chart.rawValue).json"
        return AppPaths.storeMetadata
            .appendingPathComponent("Charts", isDirectory: true)
            .appendingPathComponent(name)
    }

    private static func readChartCache(_ url: URL, chart: SLStoreChart,
                                       maxAge: TimeInterval) -> [SLStoreApp]? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
              let modified = values.contentModificationDate,
              Date().timeIntervalSince(modified) <= maxAge,
              let data = try? Data(contentsOf: url),
              let apps = try? parseChart(data, chart: chart), !apps.isEmpty else { return nil }
        return apps
    }

    private static func writeChartCache(_ data: Data, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: - 详情

    /// 用 App ID 拿最新详情（版本、大小、更新说明）。
    /// 榜单来自 RSS / Apple Marketing Tools，字段比 /search 少；详情统一走 /lookup，
    /// 并按搜索页同样的地区列表回退，避免榜单点进去只剩名字和图标。
    func detail(appID: String, country: String = "CN") async throws -> SLStoreApp? {
        try await lookupAppID(appID, context: SLStoreContext(country: country, platform: .iphone)).first
    }

    // MARK: - 历史版本

    /// 历史版本列表。对齐 ipadn：走用户配置的公开 JSON 来源（默认 Timbrd / Bilin / iosdump），
    /// 多源并发合并 + 缓存，不再抓 Apple 网页（网页本身没有完整历史版本数据）。
    /// country 保留以兼容调用方，来源接口与地区无关。
    func versions(appID: String, country: String = "CN") async throws -> [SLStoreVersion] {
        _ = country
        return try await SLVersionService.shared.versions(
            appID: appID, sources: SLVersionSourceStore.shared.sources
        )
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
}

private extension Array where Element: Hashable {
    func removingDuplicates() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
