import Foundation

/// 商店登录链专用 HTTP 客户端（从 iPadn HTTPClient 精简移植）。
/// 只保留：HTTPS 请求、受控重定向、plist 编解码、Apple 失败码映射。
/// 不含 IPA 分片下载/安装进度——那是下载引擎的职责。
final class SLStoreHTTPClient: @unchecked Sendable {
    static let shared = SLStoreHTTPClient()
    static let userAgent = "Configurator/2.21 (Macintosh; OS X 15.2; 24C5089c) AppleWebKit/0620.1.16.11.6"

    private let session: URLSession
    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 90
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config)
    }

    static func isTransient(_ error: Error) -> Bool {
        if let status = error as? SLHTTPStatusError { return [408, 429, 500, 502, 503, 504].contains(status.code) }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorCannotConnectToHost,
                NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorSecureConnectionFailed].contains(ns.code)
    }

    func request(_ url: URL, method: String = "GET", body: Data? = nil,
                 headers: [String: String] = [:], appleRedirects: Bool = false,
                 authentication: Bool = false, allowRedirects: Bool = true,
                 retryTransient: Bool? = nil, timeoutInterval: TimeInterval? = nil,
                 refreshHeaders: ((URL) async throws -> [String: String])? = nil) async throws -> (Data, HTTPURLResponse) {
        let retries = (retryTransient ?? (method == "GET")) ? 2 : 0
        var attempt = 0
        var currentHeaders = headers
        while true {
            do {
                return try await requestOnce(url, method: method, body: body, headers: currentHeaders,
                                             appleRedirects: appleRedirects, authentication: authentication,
                                             allowRedirects: allowRedirects, timeoutInterval: timeoutInterval,
                                             refreshHeaders: refreshHeaders)
            } catch {
                guard attempt < retries, Self.isTransient(error), !Task.isCancelled else { throw error }
                attempt += 1
                try await Task.sleep(nanoseconds: UInt64(attempt) * 700_000_000)
                if let refreshHeaders { currentHeaders = try await refreshHeaders(url) }
            }
        }
    }

    private func requestOnce(_ url: URL, method: String, body: Data?,
                             headers: [String: String], appleRedirects: Bool,
                             authentication: Bool, allowRedirects: Bool,
                             timeoutInterval: TimeInterval?,
                             refreshHeaders: ((URL) async throws -> [String: String])?) async throws -> (Data, HTTPURLResponse) {
        guard url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else {
            throw SLToolError.message("链接无效")
        }
        var current = url
        var activeMethod = method
        var activeBody = body
        var activeHeaders = headers
        let initialHost = url.host?.lowercased()
        for _ in 0..<5 {
            try Task.checkCancellation()
            var request = URLRequest(url: current)
            if let timeoutInterval { request.timeoutInterval = timeoutInterval }
            request.httpMethod = activeMethod
            request.httpBody = activeBody
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            activeHeaders.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw SLToolError.message("服务器响应异常，请稍后重试") }
            if [301, 302, 303, 307, 308].contains(response.statusCode) {
                guard allowRedirects else { throw SLHTTPStatusError(code: response.statusCode) }
                guard let location = response.value(forHTTPHeaderField: "Location"),
                      let rawNext = URL(string: location, relativeTo: current)?.absoluteURL,
                      rawNext.scheme?.lowercased() == "https", let host = rawNext.host?.lowercased(),
                      rawNext.user == nil, rawNext.password == nil else {
                    throw SLToolError.message("服务器响应异常，请稍后重试")
                }
                let next: URL
                if authentication {
                    guard [301, 302, 307, 308].contains(response.statusCode),
                          let normalized = SLAppleAuthentication.normalizedEndpoint(rawNext) else {
                        throw SLToolError.message("Apple 返回的登录地址无效，请稍后重试")
                    }
                    next = normalized
                } else if appleRedirects {
                    guard host == "itunes.apple.com" || host.hasSuffix(".itunes.apple.com") else {
                        throw SLToolError.message("服务器响应异常，请稍后重试")
                    }
                    next = rawNext
                    if response.statusCode == 303 && activeMethod != "GET" && activeMethod != "HEAD" {
                        activeMethod = "GET"; activeBody = nil
                        activeHeaders = activeHeaders.filter { $0.key.lowercased() != "content-type" }
                    }
                } else {
                    guard host == initialHost else { throw SLToolError.message("服务器响应异常，请稍后重试") }
                    next = rawNext
                    if response.statusCode == 303 && activeMethod != "GET" && activeMethod != "HEAD" {
                        activeMethod = "GET"; activeBody = nil
                        activeHeaders = activeHeaders.filter { $0.key.lowercased() != "content-type" }
                    }
                }
                if let refreshHeaders {
                    activeHeaders = try await refreshHeaders(next)
                } else if !SLAppleAuthentication.needsStoreProof(next, method: activeMethod) {
                    activeHeaders = activeHeaders.filter {
                        !["x-apple-amd", "x-apple-amd-m"].contains($0.key.lowercased())
                    }
                }
                current = next
                continue
            }
            guard (200..<300).contains(response.statusCode) else { throw SLHTTPStatusError(code: response.statusCode) }
            return (data, response)
        }
        throw SLToolError.message("服务器响应异常，请稍后重试")
    }

    func plist(_ url: URL, body: Data, headers: [String: String], allowRedirects: Bool = true,
               retryTransient: Bool = false,
               refreshHeaders: ((URL) async throws -> [String: String])? = nil) async throws -> ([String: Any], HTTPURLResponse) {
        let (data, response) = try await request(url, method: "POST", body: body, headers: headers,
                                                 appleRedirects: allowRedirects, allowRedirects: allowRedirects,
                                                 retryTransient: retryTransient, refreshHeaders: refreshHeaders)
        do {
            return (try SLApplePropertyList.dictionary(data), response)
        } catch {
            if response.statusCode == 200, SLAppleAuthentication.storeMachineAction(raw: [:], response: response) != nil {
                return ([:], response)
            }
            throw error
        }
    }

    static func encodePlist(_ value: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }

    /// Apple plist 失败码 → 中文提示。不展示原始 customerMessage（含内部本地化键/诊断文本）。
    static func appleFailure(_ response: [String: Any]) -> SLToolError? {
        let code = plistString(response["failureType"])
        let customerMessage = plistString(response["customerMessage"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if customerMessage == "Your account is disabled." {
            return .message("此 Apple 账号已被停用，请先在 Apple 官网或系统设置中恢复后再试。")
        }
        if customerMessage == "Your password has changed." {
            return .message("Apple 账号密码已更改，请重新登录。")
        }
        guard !code.isEmpty else { return nil }
        let messages = [
            "1008": "Apple 登录已过期，请重新登录。",
            "2002": "Apple 账号需要重新登录，请检查当前密码。",
            "5002": "Apple 服务暂时不可用，请稍后再试。",
            "5020": "Apple 账号、密码或验证码有误；若确认无误，请先在系统 App Store 检查账号状态后重试。",
            "2040": "该应用目前无法从 Apple 下载。",
            "-5000": "Apple 账号或密码不正确。",
            "2059": "该应用暂时无法下载，请稍后再试。",
            "1010": "该应用尚未在这个账号所属地区上架。",
            "2034": "Apple 登录已过期，请重新登录。",
            "2042": "Apple 登录已过期，请重新登录。",
            "2019": "付费应用请先通过 App Store 正常购买。",
            "9610": "当前账号没有此应用的下载许可。请先在 App Store 获取应用。"
        ]
        if let mapped = messages[code] { return .message(mapped) }
        let digits = code.hasPrefix("-") ? code.dropFirst() : code[...]
        if !digits.isEmpty, digits.count <= 12, digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return .message("Apple 暂时无法完成该操作，请稍后重试（代码 \(code)）。")
        }
        return .message("Apple 暂时无法完成该操作，请稍后重试。")
    }
}
