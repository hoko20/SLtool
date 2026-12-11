import Foundation

/// 历史版本服务。对齐 ipadn v2.3.5 的 VersionService：
/// - 多来源并发全查（不取第一个响应，避免丢失各源独有版本）
/// - 按 external_identifier 稳定合并，按配置顺序保序、保留更可信版本号
/// - 缓存 TTL：完整 24h / 部分成功 10min，失败回退 7 天内旧缓存
/// - 内存/尺寸限界：单源最多 2000 条、响应 ≤3MB、缓存最多 200 个 key
final class SLVersionService {
    static let shared = SLVersionService()
    private init() {}

    private static let perSourceLimit = 2000
    private static let mergedLimit = 2000
    private static let maxBytes = 3 * 1024 * 1024
    private static let cacheLimit = 200
    private static let cacheName = "store-versions"

    /// 用于「检测来源」的已知热门 App（微信），每个来源都应收录它。
    private static let probeAppID = "414478124"

    private struct CacheEntry: Codable {
        var savedAt: Date
        var versions: [SLStoreVersion]
        var complete: Bool
    }

    // MARK: - 对外接口

    /// 拉取历史版本。sources 传入已配置来源（内部自行过滤 enabled）。
    /// force=true 跳过缓存强制刷新。
    func versions(appID: String, sources: [SLVersionSource], force: Bool = false) async throws -> [SLStoreVersion] {
        guard !appID.isEmpty, appID.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw SLStoreError.badURL
        }
        let enabled = sources.filter(\.enabled)
        guard !enabled.isEmpty else { return [] }

        var cache = Store.shared.read([String: CacheEntry].self, from: Self.cacheName) ?? [:]
        let key = Self.cacheKey(appID: appID, sources: enabled)

        // 缓存命中：完整 24h / 部分成功 10min
        if !force, let entry = cache[key] {
            let ttl: TimeInterval = entry.complete ? 24 * 3600 : 10 * 60
            if Date().timeIntervalSince(entry.savedAt) < ttl { return entry.versions }
        }

        // 并发请求所有来源，全部完成后再合并（避免网络时序导致结果不稳定）。
        // 用外部变量收集，避开 Swift 5.0 模式下元组 returning 的泛型推导问题。
        var lists = Array(repeating: [SLStoreVersion](), count: enabled.count)
        var complete = true
        var failureDetails: [String] = []
        await withTaskGroup(of: (Int, [SLStoreVersion]?, String?).self) { group in
            for (index, source) in enabled.enumerated() {
                group.addTask {
                    do {
                        return (index, try await Self.fetch(appID, source: source), nil)
                    } catch {
                        return (index, nil, "\(source.name)：\(error.localizedDescription)")
                    }
                }
            }
            for await (index, versions, failure) in group {
                if let versions { lists[index] = versions }
                else {
                    complete = false
                    if let failure { failureDetails.append(failure) }
                }
            }
        }
        try Task.checkCancellation()

        let merged = Self.merge(lists)
        guard !merged.isEmpty else {
            // 全部来源暂时不可用：7 天内旧缓存兜底，标注「缓存」。
            if let old = cache[key], Date().timeIntervalSince(old.savedAt) < 7 * 86400 {
                return old.versions.map {
                    var item = $0
                    item.date = item.date.isEmpty ? "缓存" : item.date + "（缓存）"
                    return item
                }
            }
            // 第三方来源全挂时，用 Apple 官方 lookup 兜底「当前版本」一条，
            // id 留空表示最新版本（详情页据此传 nil，不会当成非法版本 ID）。
            if let current = await Self.appleCurrentVersion(appID) { return [current] }
            let detail = failureDetails.isEmpty ? "" : "（" + failureDetails.prefix(3).joined(separator: "；") + "）"
            throw SLStoreError.network("历史版本来源均不可用\(detail)")
        }

        // 缓存淘汰：只留 7 天内、最多 cacheLimit 个 key。
        cache = cache.filter { Date().timeIntervalSince($0.value.savedAt) < 7 * 86400 }
        if cache.count >= Self.cacheLimit {
            let keep = Set(cache.sorted { $0.value.savedAt > $1.value.savedAt }
                .prefix(Self.cacheLimit - 1).map(\.key))
            cache = cache.filter { keep.contains($0.key) }
        }
        cache[key] = CacheEntry(savedAt: Date(), versions: merged, complete: complete)
        try? Store.shared.write(cache, to: Self.cacheName)
        return merged
    }

    /// 检测单个来源是否可用：返回版本数与耗时。
    func check(_ source: SLVersionSource) async throws -> (count: Int, seconds: Double) {
        let start = Date()
        let versions = try await Self.fetch(Self.probeAppID, source: source)
        guard !versions.isEmpty else { throw SLStoreError.emptyResult }
        return (versions.count, Date().timeIntervalSince(start))
    }

    /// 清空版本缓存。
    func clearCache() {
        Store.shared.remove(Self.cacheName)
    }

    // MARK: - 抓取与解析

    private static func fetch(_ appID: String, source: SLVersionSource) async throws -> [SLStoreVersion] {
        guard let url = source.url(for: appID) else { throw SLStoreError.badURL }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw SLStoreError.network("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        guard data.count <= maxBytes else { throw SLStoreError.network("来源数据过大，已跳过") }

        let object = try JSONSerialization.jsonObject(with: data)
        let value: Any? = source.containerKey.isEmpty
            ? object
            : (object as? [String: Any])?[source.containerKey]
        guard let records = value as? [[String: Any]] else {
            throw SLStoreError.network("来源格式无法识别")
        }

        // reverse=true 的源（Timbrd）是旧→新，取尾部再反转成新→旧。
        let ordered = source.reverse
            ? Array(records.suffix(perSourceLimit).reversed())
            : Array(records.prefix(perSourceLimit))

        var seen = Set<String>()
        var result: [SLStoreVersion] = []
        for record in ordered {
            guard let rawID = scalar(record["external_identifier"]), !rawID.isEmpty,
                  rawID.allSatisfy({ $0.isASCII && $0.isNumber }),
                  seen.insert(rawID).inserted else { continue }
            let version = sanitizedVersion(scalar(record["bundle_version"]), rejectingID: rawID)
            // 默认三来源只给 bundle_version（展示版本），没有 CFBundleVersion。
            // 兼容自定义来源提供的 build / build_version / CFBundleVersion 字段。
            let build = [scalar(record["build_version"]), scalar(record["buildVersion"]),
                         scalar(record["CFBundleVersion"]), scalar(record["build"])]
                .compactMap { $0 }
                .first(where: { value in
                    guard let value, !value.isEmpty else { return false }
                    return value != version && value != rawID
                }) ?? ""
            result.append(SLStoreVersion(
                id: rawID,
                version: version,
                date: scalar(record["created_at"]) ?? "",
                size: Int64(scalar(record["size"]) ?? "") ?? 0,
                build: build
            ))
        }
        return result
    }

    /// 第三方来源全不可用时的兜底：Apple 官方 lookup 只有当前版本，但至少让详情页有可用下载入口。
    private static func appleCurrentVersion(_ appID: String) async -> SLStoreVersion? {
        guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(appID)&entity=software") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let results = object["results"] as? [[String: Any]], let first = results.first else { return nil }
        let version = (first["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !version.isEmpty else { return nil }
        let size = (first["fileSizeBytes"] as? String).flatMap(Int64.init) ?? 0
        return SLStoreVersion(id: "", version: version,
                              date: first["currentVersionReleaseDate"] as? String ?? "", size: size)
    }

    /// 按配置来源顺序合并：先出现的来源决定顺序，同 ID 取更可信的版本号与更完整字段。
    private static func merge(_ sources: [[SLStoreVersion]]) -> [SLStoreVersion] {
        var result: [SLStoreVersion] = []
        var indices: [String: Int] = [:]
        for list in sources {
            for raw in list {
                guard !raw.id.isEmpty else { continue }
                var item = raw
                item.version = sanitizedVersion(item.version, rejectingID: item.id)
                if let index = indices[item.id] {
                    let current = result[index]
                    item.version = preferredVersion(item.version, over: current.version, rejectingID: item.id)
                    if item.date.isEmpty { item.date = current.date }
                    if item.size == 0 { item.size = current.size }
                    if item.build.isEmpty { item.build = current.build }
                    result[index] = item
                } else if result.count < mergedLimit {
                    indices[item.id] = result.count
                    result.append(item)
                }
            }
        }
        return result
    }

    // MARK: - 版本号清洗（对齐 ipadn 的 sanitizedVersion / versionPreference / preferredVersion）

    private static func sanitizedVersion(_ raw: String?, rejectingID id: String) -> String {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text != id,
              !text.contains(where: \.isWhitespace),
              text.contains(where: { $0.isASCII && $0.isNumber }) else { return "" }
        return text
    }

    private static func versionPreference(_ raw: String, rejectingID id: String) -> Int {
        let value = sanitizedVersion(raw, rejectingID: id)
        guard !value.isEmpty else { return 0 }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        let numericSegments = parts.filter { $0.contains(where: { $0.isASCII && $0.isNumber }) }.count
        return parts.count >= 2 && numericSegments >= 2 ? 2 : 1
    }

    private static func preferredVersion(_ candidate: String, over current: String, rejectingID id: String) -> String {
        let next = sanitizedVersion(candidate, rejectingID: id)
        let existing = sanitizedVersion(current, rejectingID: id)
        if versionPreference(next, rejectingID: id) > versionPreference(existing, rejectingID: id) { return next }
        return existing.isEmpty ? next : existing
    }

    private static func scalar(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let str = value as? String { return str.isEmpty ? nil : str }
        if let num = value as? NSNumber { return num.stringValue }
        return nil
    }

    private static func cacheKey(appID: String, sources: [SLVersionSource]) -> String {
        let signature = sources.map { "\($0.name)|\($0.urlTemplate)|\($0.containerKey)|\($0.reverse)" }
            .joined(separator: ";")
        return "v3|\(appID)|\(signature)"
    }
}
