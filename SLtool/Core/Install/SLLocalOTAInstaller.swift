import Foundation
import Darwin
import OSLog

/// 本机 OTA 安装兜底通道。
///
/// 场景：原生 installd 安装或重签安装都失败时，作为最后一条备用路径——
/// 在设备本机 127.0.0.1 起一个临时 HTTP 服务提供 IPA 与 plist，
/// 再用 `itms-services://` 交给系统安装器。
///
/// 关键约束（不是实现取舍，是 iOS 硬性要求）：
/// - `itms-services` 的 manifest URL **必须是 https**，本机 http 服务不能直接当 manifest 地址。
///   所以 manifest 走用户可配置的 HTTPS 网关模板（把本机 IPA 地址包装成 https plist）。
///   未配置网关时不会伪造一个能点的假链接，而是明确提示不可用。
/// - 本机服务只监听 127.0.0.1、带随机 token 路径，仅本机进程可达；
///   IPA 本体不经过任何第三方，只有"应用名/包名/版本 + 本机 IPA 地址"这些参数交给用户自选的网关。
/// - itms-services 安装的是原始签名的 IPA：仅对已带有效签名（正版直装或已重签）的包有意义，
///   纯加密未解密的包装不上，UI 会说明。
final class SLLocalOTAInstaller: @unchecked Sendable {
    private struct State {
        var fd: Int32 = -1
        var running = false
        var port: UInt16 = 0
        var ipaURL: URL?
        var bundleID = ""
        var version = "1.0"
        var title = "App"
        var delivered = false
    }

    private let lock = NSLock()
    private var state = State()

    /// 每次启动生成随机 token，路径不可猜，避免本机其它进程误触。
    private(set) var token = ""
    private let slots = DispatchSemaphore(value: 4)
    private let workQueue = DispatchQueue(label: "sl.ota.server", qos: .userInitiated, attributes: .concurrent)

    private func read<T>(_ body: (inout State) -> T) -> T {
        lock.lock(); defer { lock.unlock() }; return body(&state)
    }

    var port: UInt16 { read { $0.port } }
    var isRunning: Bool { read { $0.running } }

    /// 本机 IPA 下载地址（http，仅设备自身可达）。网关拿它去取包。
    var ipaURL: String {
        let p = port
        return "http://127.0.0.1:\(p)/\(token)/app.ipa"
    }

    /// 本机直接提供的 plist（http）。可用于自托管网关 reverse proxy 的源地址说明。
    var localManifestURL: String {
        let p = port
        return "http://127.0.0.1:\(p)/\(token)/manifest.plist"
    }

    /// 依据用户配置的 HTTPS 网关模板生成 itms-services 链接。
    /// 模板约定：用 `{ipa}` 占位符代表本机 IPA 地址；不含占位符时把地址追加为 fetchurl 参数。
    static func itmsLink(gatewayTemplate: String, ipaURL: String,
                         bundleID: String, title: String, version: String) -> String? {
        let text = gatewayTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let base = URL(string: text), let scheme = base.scheme?.lowercased(), scheme == "https" else {
            return nil
        }
        var manifest = text
        if manifest.contains("{ipa}") {
            let encoded = ipaURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ipaURL
            manifest = manifest.replacingOccurrences(of: "{ipa}", with: encoded)
        } else {
            var comps = URLComponents(string: text)
            var items = comps?.queryItems ?? []
            items.append(URLQueryItem(name: "fetchurl", value: ipaURL))
            items.append(URLQueryItem(name: "bundleid", value: bundleID))
            items.append(URLQueryItem(name: "name", value: title))
            items.append(URLQueryItem(name: "version", value: version))
            comps?.queryItems = items
            manifest = comps?.url?.absoluteString ?? text
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = manifest.addingPercentEncoding(withAllowedCharacters: allowed) ?? manifest
        return "itms-services://?action=download-manifest&url=\(encoded)"
    }

    // MARK: - 生命周期

    func start(ipa: URL, bundleID: String, version: String, title: String) throws {
        stop()
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw NSError(domain: "SLLocalOTAInstaller", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "无法生成随机会话标识"])
        }
        let newToken = bytes.map { String(format: "%02x", $0) }.joined()

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError() }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { let e = errno; close(fd); throw posixError(e) }
        guard listen(fd, 8) == 0 else { let e = errno; close(fd); throw posixError(e) }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard getsockname(fd, withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
        }, &len) == 0 else { let e = errno; close(fd); throw posixError(e) }
        let boundPort = UInt16(boundAddr.sin_port.bigEndian)

        lock.lock()
        token = newToken
        state.fd = fd
        state.port = boundPort
        state.ipaURL = ipa
        state.bundleID = bundleID
        state.version = version.isEmpty ? "1.0" : version
        state.title = title.isEmpty ? "App" : title
        state.delivered = false
        state.running = true
        lock.unlock()

        Thread { [weak self] in self?.acceptLoop(fd) }.start()
        os_log("[SLLocalOTA] started on 127.0.0.1:%d", boundPort)
    }

    func stop() {
        lock.lock()
        state.running = false
        let fd = state.fd
        state.fd = -1
        state.port = 0
        state.ipaURL = nil
        state.delivered = false
        lock.unlock()
        if fd >= 0 { close(fd) }
    }

    deinit { stop() }

    private func posixError(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
    }

    // MARK: - HTTP

    private func acceptLoop(_ fd: Int32) {
        while true {
            guard read({ $0.running && $0.fd == fd }) else { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 500) > 0, pfd.revents & Int16(POLLIN) != 0 else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            let f = fcntl(client, F_GETFL, 0)
            guard f >= 0, fcntl(client, F_SETFL, f & ~O_NONBLOCK) == 0 else { close(client); continue }
            var noSig: Int32 = 1
            var rt = timeval(tv_sec: 15, tv_usec: 0)
            var wt = timeval(tv_sec: 30, tv_usec: 0)
            guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &rt, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &wt, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                close(client); continue
            }
            slots.wait()
            workQueue.async { [weak self] in
                defer { self?.slots.signal() }
                guard let self else { close(client); return }
                self.handle(client)
            }
        }
    }

    private func handle(_ fd: Int32) {
        defer { close(fd) }
        var buffer = Data()
        var raw = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(15)
        while buffer.count < 64 * 1024, Date() < deadline {
            let n = recv(fd, &raw, raw.count, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            buffer.append(contentsOf: raw[0..<n])
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)),
              let request = String(data: buffer[..<end.lowerBound], encoding: .utf8) else { return }
        let lines = request.components(separatedBy: "\r\n")
        guard let first = lines.first else { return }
        let parts = first.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3 else { return }
        let method = String(parts[0]).uppercased()
        guard method == "GET" || method == "HEAD" else {
            respond(fd, status: "405 Method Not Allowed", type: "text/plain", body: Data("method not allowed".utf8), head: false)
            return
        }
        let path = String(parts[1]).split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let rangeHeader = lines.dropFirst().compactMap { line -> String? in
            let kv = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "range" else { return nil }
            return String(kv[1]).trimmingCharacters(in: .whitespaces)
        }.first

        lock.lock()
        let t = token
        let ipa = state.ipaURL
        let bundleID = state.bundleID
        let version = state.version
        let title = state.title
        lock.unlock()

        switch path {
        case "/\(t)/app.ipa":
            guard let ipa, FileManager.default.fileExists(atPath: ipa.path) else {
                respond(fd, status: "404 Not Found", type: "text/plain", body: Data("not found".utf8), head: false)
                return
            }
            sendFile(fd, url: ipa, head: method == "HEAD", rangeHeader: rangeHeader)
        case "/\(t)/manifest.plist":
            let plist = self.manifest(bundleID: bundleID, version: version, title: title)
            respond(fd, status: "200 OK", type: "text/xml", body: Data(plist.utf8), head: method == "HEAD")
        case "/\(t)/install", "/\(t)/":
            let html = self.installPage(token: t)
            respond(fd, status: "200 OK", type: "text/html", body: Data(html.utf8), head: method == "HEAD")
        case "/health":
            respond(fd, status: "200 OK", type: "text/plain", body: Data("ok".utf8), head: method == "HEAD")
        default:
            respond(fd, status: "404 Not Found", type: "text/plain", body: Data("not found".utf8), head: false)
        }
    }

    private func respond(_ fd: Int32, status: String, type: String, body: Data, head: Bool, extra: String = "") {
        var h = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        h += extra + "Connection: close\r\n\r\n"
        var out = Data(h.utf8)
        if !head { out.append(body) }
        _ = sendAll(fd, out)
    }

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        var sent = 0
        var ok = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { ok = false; return }
            while sent < data.count {
                let n = send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { ok = false; return }
                sent += n
            }
        }
        return ok
    }

    /// 解析单段 Range（bytes=start-end / start- / -suffix），返回(offset,length,contentRange)。
    private func parseRange(_ header: String?, fileSize: UInt64) -> (UInt64, UInt64, String)? {
        guard let header else { return nil }
        let v = header.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard v.hasPrefix("bytes="), !v.contains(",") else { return nil }
        let spec = String(v.dropFirst(6))
        let p = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard p.count == 2 else { return nil }
        if p[0].isEmpty {
            guard let suffix = UInt64(p[1]), suffix > 0, fileSize > 0 else { return nil }
            let len = min(suffix, fileSize)
            let start = fileSize - len
            return (start, len, "bytes \(start)-\(fileSize - 1)/\(fileSize)")
        }
        guard let start = UInt64(p[0]), start < fileSize else { return nil }
        if p[1].isEmpty {
            return (start, fileSize - start, "bytes \(start)-\(fileSize - 1)/\(fileSize)")
        }
        guard let requestedEnd = UInt64(p[1]), requestedEnd >= start else { return nil }
        let end = min(requestedEnd, fileSize - 1)
        return (start, end - start + 1, "bytes \(start)-\(end)/\(fileSize)")
    }

    private func sendFile(_ fd: Int32, url: URL, head: Bool, rangeHeader: String?) {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let size64 = try? handle.seekToEnd() else {
            respond(fd, status: "500 Internal Server Error", type: "text/plain", body: Data(), head: false)
            return
        }
        defer { try? handle.close() }
        let fileSize = UInt64(size64)
        let range = parseRange(rangeHeader, fileSize: fileSize)
        let offset = range?.0 ?? 0
        let length = range?.1 ?? fileSize
        guard (try? handle.seek(toOffset: offset)) != nil else {
            respond(fd, status: "500 Internal Server Error", type: "text/plain", body: Data(), head: false)
            return
        }
        var h = "HTTP/1.1 \(range == nil ? "200 OK" : "206 Partial Content")\r\n"
        h += "Content-Type: application/octet-stream\r\nContent-Length: \(length)\r\n"
        if let range { h += "Content-Range: \(range.2)\r\n" }
        h += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
        guard sendAll(fd, Data(h.utf8)) else { return }
        if head { return }

        var remaining = length
        while remaining > 0, read({ $0.running }) {
            guard let chunk = try? handle.read(upToCount: Int(min(UInt64(1 << 20), remaining))),
                  !chunk.isEmpty, UInt64(chunk.count) <= remaining, sendAll(fd, chunk) else { break }
            remaining -= UInt64(chunk.count)
        }
        if remaining == 0 {
            let firstDelivery = read { s -> Bool in
                if s.delivered { return false }
                s.delivered = true
                return true
            }
            if firstDelivery { os_log("[SLLocalOTA] IPA delivered") }
        }
    }

    // MARK: - plist / 页面

    private func manifest(bundleID: String, version: String, title: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>items</key><array><dict>
        <key>assets</key><array><dict>
        <key>kind</key><string>software-package</string>
        <key>url</key><string>\(escapeXML(ipaURL))</string>
        </dict></array>
        <key>metadata</key><dict>
        <key>bundle-identifier</key><string>\(escapeXML(bundleID))</string>
        <key>bundle-version</key><string>\(escapeXML(version))</string>
        <key>kind</key><string>software</string>
        <key>title</key><string>\(escapeXML(title))</string>
        </dict></dict></array></dict></plist>
        """
    }

    private func installPage(token: String) -> String {
        """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>安装</title></head><body style="font-family:-apple-system;padding:24px">
        <h3>OTA 备用安装</h3><p>此页用于 itms-services 安装流程。若你看到本页，\
        说明本机服务正常；实际安装请从 App 内点击「用 OTA 安装」按钮。</p></body></html>
        """
    }

    private func escapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
         .replacingOccurrences(of: "'", with: "&apos;")
    }
}
