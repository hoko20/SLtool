import Foundation
import Network
import Darwin
import Combine

/// 轻量 HTTP 文件服务器：给同一 Wi-Fi 下的电脑用浏览器上传/下载文件。
/// 只暴露传入的 root 目录，不做目录穿越；可选 Basic Auth。
final class SLWiFiServer: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var port: UInt16 = 0
    @Published private(set) var errorText: String?

    private var listener: NWListener?
    private var root: URL = FileManager.default.temporaryDirectory
    private var password = ""
    private let queue = DispatchQueue(label: "sl.wifi.server")
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    var address: String? {
        guard running, port > 0, let ip = Self.localIPv4() else { return nil }
        return "http://\(ip):\(port)"
    }

    func start(root: URL, password: String) {
        stop()
        self.root = root.standardizedFileURL
        self.password = password
        errorText = nil
        startListener(on: NWEndpoint.Port(rawValue: 8080))
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async { [weak self] in
            self?.connections.values.forEach { $0.cancel() }
            self?.connections.removeAll()
        }
        running = false
        port = 0
    }

    private func startListener(on requested: NWEndpoint.Port?) {
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener: NWListener
            if let requested {
                listener = try NWListener(using: parameters, on: requested)
            } else {
                listener = try NWListener(using: parameters)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self else { return }
                switch state {
                case .ready:
                    DispatchQueue.main.async {
                        self.port = listener?.port?.rawValue ?? 0
                        self.running = true
                    }
                case .failed(let error):
                    if requested != nil {
                        // 8080 被占用时自动换一个随机端口，不让用户去改配置
                        listener?.cancel()
                        self.startListener(on: nil)
                        _ = error
                    } else {
                        DispatchQueue.main.async {
                            self.errorText = "无法启动服务：\(error.localizedDescription)"
                            self.running = false
                        }
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            errorText = "无法启动服务：\(error.localizedDescription)"
            running = false
        }
    }

    // MARK: - 连接与请求

    private func accept(_ connection: NWConnection) {
        connections[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            if case .failed = state, let connection {
                self?.connections.removeValue(forKey: ObjectIdentifier(connection))
            }
        }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data, !data.isEmpty { buffer.append(data) }
            if error != nil {
                connection.cancel()
                return
            }

            guard let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || buffer.count > 4 << 20 {
                    connection.cancel()
                } else {
                    self.receive(connection, buffer: buffer)
                }
                return
            }

            let headerData = buffer[..<headerRange.lowerBound]
            let headerText = String(decoding: headerData, as: UTF8.self)
            let lines = headerText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                self.respond(connection, status: "400 Bad Request", text: "Bad Request")
                return
            }
            let pieces = requestLine.split(separator: " ")
            guard pieces.count >= 2 else {
                self.respond(connection, status: "400 Bad Request", text: "Bad Request")
                return
            }

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }

            let bodyStart = headerRange.upperBound
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            if buffer.count - bodyStart < contentLength && !isComplete {
                self.receive(connection, buffer: buffer)
                return
            }
            if contentLength > 200 << 20 {
                self.respond(connection, status: "413 Payload Too Large", text: "文件超过 200MB")
                return
            }
            let body = buffer.subdata(in: bodyStart..<min(bodyStart + contentLength, buffer.count))

            guard self.authorized(headers) else {
                var extra = ["WWW-Authenticate": "Basic realm=\"SLtool\""]
                extra["Content-Type"] = "text/html; charset=utf-8"
                self.respond(connection, status: "401 Unauthorized",
                             headers: extra,
                             body: Data("需要密码".utf8))
                return
            }

            self.route(connection, method: String(pieces[0]), target: String(pieces[1]),
                       headers: headers, body: body)
        }
    }

    private func authorized(_ headers: [String: String]) -> Bool {
        guard !password.isEmpty else { return true }
        guard let value = headers["authorization"],
              value.lowercased().hasPrefix("basic "),
              let data = Data(base64Encoded: String(value.dropFirst(6))),
              let decoded = String(data: data, encoding: .utf8) else { return false }
        return decoded == "sl:\(password)" || decoded == "\(password):\(password)"
    }

    private func route(_ connection: NWConnection, method: String, target: String,
                       headers: [String: String], body: Data) {
        guard let components = URLComponents(string: "http://localhost\(target)") else {
            respond(connection, status: "400 Bad Request", text: "Bad Request")
            return
        }
        let relative = components.queryItems?.first(where: { $0.name == "p" })?.value ?? ""
        let targetURL = safeURL(relative)

        if method == "GET" && components.path == "/" {
            respondDirectory(connection, directory: targetURL, relative: relative)
        } else if method == "GET" && components.path == "/download" {
            respondFile(connection, url: targetURL)
        } else if method == "POST" && components.path == "/upload" {
            var directory = targetURL
            var isDirectory: ObjCBool = false
            if !FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                directory = root
            }
            let count = saveUploads(body: body, contentType: headers["content-type"] ?? "", to: directory)
            respond(connection, status: "303 See Other",
                    headers: ["Location": "/?p=\(percentEncode(relative))"],
                    body: Data("已上传 \(count) 个文件".utf8))
        } else {
            respond(connection, status: "404 Not Found", text: "Not Found")
        }
    }

    private func safeURL(_ relative: String) -> URL {
        let decoded = relative.removingPercentEncoding ?? relative
        let candidate = root.appendingPathComponent(decoded).standardizedFileURL
        guard candidate.path == root.path || candidate.path.hasPrefix(root.path + "/") else {
            return root
        }
        return candidate
    }

    // MARK: - 目录页面

    private func respondDirectory(_ connection: NWConnection, directory: URL, relative: String) {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: directory,
                                                 includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        let sorted = items.sorted { a, b in
            let aDir = (try? a.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let bDir = (try? b.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if aDir != bDir { return aDir }
            return a.lastPathComponent.localizedCaseInsensitiveCompare(b.lastPathComponent) == .orderedAscending
        }

        var rows = ""
        if !relative.isEmpty {
            let parent = (relative as NSString).deletingLastPathComponent
            rows += "<tr><td colspan=3><a href=\"/?p=\(percentEncode(parent))\">⬑ 返回上级</a></td></tr>"
        }
        for item in sorted {
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let name = item.lastPathComponent
            let child = relative.isEmpty ? name : "\(relative)/\(name)"
            if isDir {
                rows += "<tr><td>📁</td><td><a href=\"/?p=\(percentEncode(child))\">\(escapeHTML(name))</a></td><td>—</td></tr>"
            } else {
                rows += "<tr><td>📄</td><td><a href=\"/download?p=\(percentEncode(child))\">\(escapeHTML(name))</a></td><td>\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))</td></tr>"
            }
        }

        let title = relative.isEmpty ? "SLtool 文件共享" : escapeHTML(relative)
        let html = """
        <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(title)</title>
        <style>
        body{font:15px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;margin:0;background:#f2f3f7;color:#1c1c1e}
        header{background:#5158f7;color:#fff;padding:18px 20px}
        h1{font-size:18px;margin:0}
        main{padding:18px;max-width:860px;margin:0 auto}
        table{width:100%;border-collapse:collapse;background:#fff;border-radius:14px;overflow:hidden}
        td{padding:11px 14px;border-bottom:1px solid #ececf1;font-size:14px}
        tr:last-child td{border-bottom:none}
        a{color:#5158f7;text-decoration:none}
        .upload{margin-top:18px;background:#fff;border-radius:14px;padding:16px}
        button{background:#5158f7;color:#fff;border:none;border-radius:10px;padding:10px 18px;font-size:14px}
        input[type=file]{margin:10px 0}
        </style></head><body>
        <header><h1>\(title)</h1></header>
        <main>
        <table>\(rows.isEmpty ? "<tr><td>这个文件夹是空的</td></tr>" : rows)</table>
        <div class="upload">
        <form action="/upload?p=\(percentEncode(relative))" method="post" enctype="multipart/form-data">
        <div>上传到当前文件夹</div>
        <input type="file" name="files" multiple>
        <div><button type="submit">上传</button></div>
        </form>
        </div>
        </main></body></html>
        """
        respond(connection, status: "200 OK",
                headers: ["Content-Type": "text/html; charset=utf-8"],
                body: Data(html.utf8))
    }

    private func respondFile(_ connection: NWConnection, url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            respond(connection, status: "404 Not Found", text: "文件不存在")
            return
        }
        respond(connection, status: "200 OK",
                headers: ["Content-Type": "application/octet-stream",
                          "Content-Disposition": "attachment; filename=\"\(url.lastPathComponent)\""],
                body: data)
    }

    // MARK: - 上传

    private func saveUploads(body: Data, contentType: String, to directory: URL) -> Int {
        guard let boundaryRange = contentType.range(of: "boundary=") else { return 0 }
        let boundary = "--" + String(contentType[boundaryRange.upperBound...])
            .trimmingCharacters(in: .whitespaces)
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var saved = 0
        let parts = split(body, separator: Data(boundary.utf8))
        for part in parts {
            guard let headerRange = part.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let headerText = String(decoding: part[..<headerRange.lowerBound], as: UTF8.self)
            guard let nameRange = headerText.range(of: "filename=\"") else { continue }
            let rest = headerText[nameRange.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { continue }
            let filename = (String(rest[..<end]) as NSString).lastPathComponent
            guard !filename.isEmpty else { continue }
            var content = part[headerRange.upperBound...]
            // 去掉每个 part 末尾的 \r\n
            if content.count >= 2, Data(content.suffix(2)) == Data("\r\n".utf8) {
                content = content.dropLast(2)
            }
            let destination = SLFileEntry.uniqueURL(for: filename, in: directory)
            try? Data(content).write(to: destination, options: .atomic)
            saved += 1
        }
        return saved
    }

    private func split(_ data: Data, separator: Data) -> [Data] {
        var result: [Data] = []
        var start = data.startIndex
        while let range = data.range(of: separator, in: start..<data.endIndex) {
            result.append(data[start..<range.lowerBound])
            start = range.upperBound
        }
        return result
    }

    // MARK: - 响应

    private func respond(_ connection: NWConnection,
                         status: String,
                         headers: [String: String] = [:],
                         body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        if headers["Content-Type"] == nil {
            head += "Content-Type: text/plain; charset=utf-8\r\n"
        }
        for (key, value) in headers {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { [weak self, weak connection] _ in
            connection?.cancel()
            if let connection {
                self?.connections.removeValue(forKey: ObjectIdentifier(connection))
            }
        })
    }

    private func respond(_ connection: NWConnection, status: String, text: String) {
        respond(connection, status: status, body: Data(text.utf8))
    }

    // MARK: - 工具

    private func percentEncode(_ text: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=?#+")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    private func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func localIPv4() -> String? {
        var address: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(interface.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            guard let addr = interface.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                           &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                address = String(cString: host)
                break
            }
        }
        return address
    }
}
