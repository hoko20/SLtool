import Foundation

/// 已购项目服务。对齐 ipadn v2.3.5 的 Commerce Purchase History：
/// 用商店下载账号的 dsid / cookie / passwordToken，按年份请求 Apple
/// `/commerce/account/purchases`（JSON:API），解析出发票里的 App 条目。
/// 相比 DMAP 购买库，Commerce 历史能覆盖已下架 / 隐藏 / 被制裁的 App。
///
/// 设计要点：
/// - 先取「今年第一页」完成 pod / cookie 握手（302 + itspod），再并发拉其余年份；
/// - 每年最多 60 页、总量上限，防止大账号拖垮内存；
/// - 结果按 App ID 去重合并，并保留本地旧缓存里的条目（避免同步失败丢历史）；
/// - 全部用脱敏诊断，不打印 cookie / token。
final class SLStorePurchaseService {
    static let shared = SLStorePurchaseService()
    private init() {}

    // MARK: - 模型

    struct PurchasedApp: Codable, Identifiable, Hashable, Sendable {
        var id: String
        var name: String
        var bundleID: String = ""
        var version: String = ""
        var purchaseDate: Date?

        var storeApp: SLStoreApp {
            SLStoreApp(id: id, name: name.isEmpty ? "App \(id)" : name,
                       bundleID: bundleID, version: version)
        }
    }

    private struct Cache: Codable {
        var savedAt: Date = Date()
        var apps: [PurchasedApp] = []
    }

    // MARK: - 常量

    private static let cacheName = "store-owned-apps"
    private static let maxPerYear = 200
    private static let maxPagesPerYear = 60
    private static let oldestYear = 2008

    // MARK: - 缓存

    func cachedApps() -> [PurchasedApp] {
        Store.shared.read(Cache.self, from: Self.cacheName)?.apps ?? []
    }

    func clearCache() {
        Store.shared.remove(Self.cacheName)
    }

    private func save(_ apps: [PurchasedApp]) {
        Store.shared.write(Cache(savedAt: Date(), apps: apps), to: Self.cacheName)
    }

    // MARK: - 对外：同步

    /// 同步已购项目。返回合并后的完整列表（含本地旧缓存里本次未返回的条目）。
    @discardableResult
    func sync(account: StoreAccount) async throws -> [PurchasedApp] {
        guard account.hasValidSession else { throw SLStoreError.network("下载账号未登录或凭据不完整") }

        // 1) 今年第一页：完成 pod / cookie 握手，得到后续请求要用的会话状态。
        let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        var cookie = account.cookie
        var pod = Self.pod(fromCookie: cookie) ?? ""
        var active = account

        let handshake: PageResult
        do {
            let page = try await Self.fetchPage(year: currentYear, page: nil, pod: pod,
                                                cookie: cookie, account: active)
            cookie = Self.absorb(cookiesFrom: page.response, into: cookie)
            pod = Self.capture(podFrom: page.response, current: pod)
            handshake = try Self.parse(page.data)
        } catch {
            // 401/403 且有密码：静默重登换令牌后重试一次（对齐 ipadn 的 allowSessionRefresh）。
            guard Self.isAuthFailure(error), !account.password.isEmpty else {
                throw Self.friendly(error)
            }
            let fresh = try await Self.refresh(account)
            active = fresh
            cookie = fresh.cookie
            pod = Self.pod(fromCookie: cookie) ?? ""
            do {
                let retry = try await Self.fetchPage(year: currentYear, page: nil, pod: pod,
                                                     cookie: cookie, account: active)
                cookie = Self.absorb(cookiesFrom: retry.response, into: cookie)
                pod = Self.capture(podFrom: retry.response, current: pod)
                handshake = try Self.parse(retry.data)
            } catch {
                throw Self.friendly(error)
            }
        }
        try Task.checkCancellation()

        var all = handshake.apps
        var seenOrders = handshake.orderIDs

        // 2) 今年若还有更多页，顺序补齐（依赖上一页的 seen 集合）。
        if !handshake.complete && handshake.newOrders > 0 {
            let rest = try await Self.fetchRemaining(year: currentYear, startingPage: 2,
                                                      pod: pod, cookie: cookie, account: active,
                                                      seenOrders: &seenOrders)
            all.append(contentsOf: rest)
        }

        // 3) 其余年份并发拉取，每年独立分页；数量上限 4。
        let years = (Self.oldestYear..<currentYear).reversed()
        let yearList = Array(years)
        var results = Array(repeating: [PurchasedApp](), count: yearList.count)
        let settledPod = pod
        let settledCookie = cookie
        await withTaskGroup(of: (Int, [PurchasedApp]?).self) { group in
            for (index, year) in yearList.enumerated() {
                group.addTask {
                    do {
                        let apps = try await Self.fetchYear(year, pod: settledPod,
                                                            cookie: settledCookie, account: active)
                        return (index, apps)
                    } catch {
                        return (index, nil)  // 某一年失败不影响其它年份
                    }
                }
            }
            for await (index, apps) in group {
                if let apps { results[index] = apps }
            }
        }
        try Task.checkCancellation()
        for list in results { all.append(contentsOf: list) }

        // 4) 与本地缓存合并：本次没返回的已购（尤其已下架）不丢失。
        let merged = Self.merge(all, cached: cachedApps())
        guard !merged.isEmpty else {
            throw SLStoreError.network("没有读取到已购项目。请确认此账号在 App Store 有下载记录，或稍后重试")
        }
        save(merged)
        return merged
    }

    // MARK: - 分页 / 年份

    private static func fetchYear(_ year: Int, pod: String, cookie: String,
                                  account: StoreAccount) async throws -> [PurchasedApp] {
        var apps: [PurchasedApp] = []
        var seenOrders = Set<String>()
        var pageIndex = 1
        while pageIndex <= maxPagesPerYear {
            try Task.checkCancellation()
            let result = try await fetchPage(year: year, page: pageIndex == 1 ? nil : pageIndex,
                                             pod: pod, cookie: cookie, account: account)
            let parsed = try parse(result.data)
            apps.append(contentsOf: parsed.apps)
            let fresh = parsed.orderIDs.subtracting(seenOrders)
            seenOrders.formUnion(parsed.orderIDs)
            if parsed.complete || fresh.isEmpty || apps.count >= maxPerYear { break }
            pageIndex += 1
        }
        return Array(apps.prefix(maxPerYear))
    }

    private static func fetchRemaining(year: Int, startingPage: Int, pod: String, cookie: String,
                                       account: StoreAccount,
                                       seenOrders: inout Set<String>) async throws -> [PurchasedApp] {
        var apps: [PurchasedApp] = []
        var page = startingPage
        while page <= maxPagesPerYear {
            try Task.checkCancellation()
            let result = try await fetchPage(year: year, page: page, pod: pod,
                                             cookie: cookie, account: account)
            // 用外部 seen 去重，但 parse 自己维护发票集合；这里合并结果时按 App ID 去重即可。
            let parsed = try parse(result.data)
            let freshOrders = parsed.orderIDs.subtracting(seenOrders)
            seenOrders.formUnion(parsed.orderIDs)
            apps.append(contentsOf: parsed.apps)
            if parsed.complete || freshOrders.isEmpty || apps.count >= maxPerYear { break }
            page += 1
        }
        return Array(apps.prefix(maxPerYear))
    }

    // MARK: - 单页请求

    private struct PageResult {
        var apps: [PurchasedApp] = []
        var orderIDs: Set<String> = []
        var complete: Bool = true
        var newOrders: Int = 0
    }

    private static func fetchPage(year: Int, page: Int?, pod: String,
                                  cookie: String, account: StoreAccount) async throws -> (data: Data, response: HTTPURLResponse) {
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = pod.isEmpty ? "buy.itunes.apple.com" : "p\(pod)-buy.itunes.apple.com"
        comps.path = "/commerce/account/purchases"
        var items = [
            URLQueryItem(name: "isDeepLink", value: "false"),
            URLQueryItem(name: "isJsonApiFormat", value: "true")
        ]
        if let page, page > 0 { items.append(URLQueryItem(name: "page", value: String(page))) }
        items.append(URLQueryItem(name: "range", value: "\(year)-all"))
        comps.queryItems = items
        guard let url = comps.url else { throw SLStoreError.badURL }

        let headers = commerceHeaders(cookie: cookie, account: account)
        return try await SLStoreHTTPClient.shared.request(
            url, method: "GET", headers: headers, appleRedirects: true,
            retryTransient: true, timeoutInterval: 30
        )
    }

    private static func commerceHeaders(cookie: String, account: StoreAccount) -> [String: String] {
        var headers: [String: String] = [
            "Accept-Language": "en-us",
            "X-Dsid": account.dsid
        ]
        let front = account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront
        if !front.isEmpty { headers["X-Apple-Store-Front"] = front }
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        if !account.passwordToken.isEmpty { headers["X-Token"] = account.passwordToken }
        return headers
    }

    // MARK: - 解析 JSON:API

    private static func parse(_ data: Data) throws -> PageResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let envelope = root["data"] as? [String: Any],
              let attributes = envelope["attributes"] as? [String: Any] else {
            throw SLStoreError.network("购买历史返回格式异常，请稍后重试")
        }
        let complete = (attributes["is-complete"] as? Bool)
            ?? (attributes["isComplete"] as? Bool) ?? true
        let purchases = attributes["purchases"] as? [[String: Any]] ?? []
        var result = PageResult()
        result.complete = complete

        for invoice in purchases {
            let orderID = string(invoice["order-id"] ?? invoice["orderId"])
            if !orderID.isEmpty, !result.orderIDs.insert(orderID).inserted { continue }
            result.newOrders += 1
            let invoiceDate = string(invoice["invoice-date"] ?? invoice["invoiceDate"])
            let items = invoice["items"] as? [[String: Any]] ?? []
            for item in items {
                let kind = string(item["kind"])
                guard isAppKind(kind) else { continue }
                let rawID = string(item["item-id"] ?? item["itemId"])
                guard !rawID.isEmpty, rawID.allSatisfy({ $0.isASCII && $0.isNumber }) else { continue }
                let primary = string(item["item-name"] ?? item["itemName"])
                let fallback = string(item["item-title"] ?? item["itemTitle"])
                let name = primary.isEmpty ? fallback : primary
                let rawDate = string(item["purchase-date"] ?? item["purchaseDate"])
                result.apps.append(PurchasedApp(
                    id: rawID,
                    name: name.isEmpty ? "App \(rawID)" : name,
                    purchaseDate: parseDate(rawDate.isEmpty ? invoiceDate : rawDate)
                ))
            }
        }
        return result
    }

    private static func isAppKind(_ kind: String) -> Bool {
        let normalized = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        if ["ios app", "ipad app", "mac app", "apple tv app", "tvos app", "universal app", "app"].contains(normalized) {
            return true
        }
        return normalized.hasSuffix(" app")
    }

    private static func string(_ value: Any?) -> String {
        if let s = value as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = value as? NSNumber { return n.stringValue }
        return ""
    }

    private static func parseDate(_ raw: String) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = .withInternetDateTime
        if let date = iso.date(from: text) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["yyyy-MM-dd", "MM/dd/yyyy", "dd MMM yyyy", "MMM d, yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    // MARK: - 合并 / cookie / pod / 刷新

    private static func merge(_ fresh: [PurchasedApp], cached: [PurchasedApp]) -> [PurchasedApp] {
        var byID: [String: PurchasedApp] = [:]
        func absorb(_ app: PurchasedApp) {
            guard !app.id.isEmpty else { return }
            guard var current = byID[app.id] else { byID[app.id] = app; return }
            if current.name.isEmpty || (current.name.hasPrefix("App ") && !app.name.hasPrefix("App ")) {
                current.name = app.name
            }
            if current.bundleID.isEmpty { current.bundleID = app.bundleID }
            if current.version.isEmpty { current.version = app.version }
            if let d = app.purchaseDate, current.purchaseDate == nil { current.purchaseDate = d }
            byID[app.id] = current
        }
        cached.forEach(absorb)
        fresh.forEach(absorb)
        return byID.values.sorted {
            let a = $0.purchaseDate ?? .distantPast
            let b = $1.purchaseDate ?? .distantPast
            if a != b { return a > b }
            return $0.id < $1.id
        }
    }

    private static func absorb(cookiesFrom response: HTTPURLResponse, into existing: String) -> String {
        guard let url = response.url else { return existing }
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields { fields[String(describing: key)] = String(describing: value) }
        let received = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !received.isEmpty else { return existing }

        var names: [String] = []
        var values: [String: String] = [:]
        for part in existing.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let equals = pair.firstIndex(of: "=") else { continue }
            let name = String(pair[..<equals])
            if values[name] == nil { names.append(name) }
            values[name] = String(pair[pair.index(after: equals)...])
        }
        let now = Date()
        for cookie in received {
            if cookie.value.isEmpty || (cookie.expiresDate.map { $0 <= now } ?? false) {
                values[cookie.name] = nil
                names.removeAll { $0 == cookie.name }
            } else {
                if values[cookie.name] == nil { names.append(cookie.name) }
                values[cookie.name] = cookie.value
            }
        }
        return names.compactMap { name in values[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
    }

    private static func pod(fromCookie cookie: String) -> String? {
        for part in cookie.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let equals = pair.firstIndex(of: "=") else { continue }
            let name = String(pair[..<equals]).lowercased()
            guard name == "itspod" else { continue }
            let value = String(pair[pair.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }) { return value }
        }
        return nil
    }

    private static func capture(podFrom response: HTTPURLResponse, current: String) -> String {
        if let header = response.value(forHTTPHeaderField: "pod"),
           !header.isEmpty, header.allSatisfy({ $0.isASCII && $0.isNumber }) { return header }
        if let location = response.value(forHTTPHeaderField: "Location"),
           let url = URL(string: location, relativeTo: response.url)?.absoluteURL,
           let host = url.host, let found = pod(fromHost: host) { return found }
        if let host = response.url?.host, let found = pod(fromHost: host) { return found }
        return current
    }

    private static func pod(fromHost host: String) -> String? {
        let lower = host.lowercased()
        guard lower.hasPrefix("p"), lower.hasSuffix("-buy.itunes.apple.com") else { return nil }
        let digits = String(lower.dropFirst().dropLast("-buy.itunes.apple.com".count))
        return (!digits.isEmpty && digits.allSatisfy({ $0.isASCII && $0.isNumber })) ? digits : nil
    }

    private static func isAuthFailure(_ error: Error) -> Bool {
        if let status = error as? SLHTTPStatusError { return status.code == 401 || status.code == 403 }
        return false
    }

    private static func refresh(_ account: StoreAccount) async throws -> StoreAccount {
        guard !account.password.isEmpty else { throw SLStoreError.network("下载账号会话过期，请重新登录") }
        let fresh = try await StoreAuthEngine.shared.signIn(
            email: account.id, password: account.password, onStage: { _ in }
        )
        await MainActor.run { try? StoreAccountStore.shared.replace(fresh) }
        return fresh
    }

    private static func friendly(_ error: Error) -> Error {
        if let status = error as? SLHTTPStatusError {
            return SLStoreError.network("同步已购失败（HTTP \(status.code)）。请在「商店 → 下载账号」用同一 Apple ID 重新登录后重试")
        }
        return error
    }
}
