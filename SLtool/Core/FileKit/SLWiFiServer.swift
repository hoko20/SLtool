import Foundation
import Network
import Darwin
import Combine
import UIKit

/// 轻量 HTTP 文件服务器：同一 Wi-Fi 下用浏览器管理 root 目录。
/// 提供静态网页 + JSON API（list/create/move/delete/upload/download），只暴露 root，防目录穿越。
/// 端口从 8088 起顺序回退到 8098，全占用时用系统随机端口；可选 Basic Auth。
final class SLWiFiServer: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var port: UInt16 = 0
    @Published private(set) var errorText: String?

    private var listener: NWListener?
    private var root: URL = FileManager.default.temporaryDirectory
    private var password = ""
    private let queue = DispatchQueue(label: "sl.wifi.server")
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    static let firstPort: UInt16 = 8088
    static let lastPort: UInt16 = 8098

    var address: String? {
        guard running, port > 0, let ip = Self.localIPv4() else { return nil }
        return "http://\(ip):\(port)"
    }

    // MARK: - 生命周期

    func start(root: URL, password: String) {
        stop()
        self.root = root.standardizedFileURL
        self.password = password
        errorText = nil
        startListener(on: Self.firstPort, isRandom: false)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async { [weak self] in
            guard let self else { return }
            self.connections.values.forEach { $0.cancel() }
            self.connections.removeAll()
        }
        DispatchQueue.main.async { [weak self] in
            self?.running = false
            self?.port = 0
        }
    }

    private func setError(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.errorText = message
            self?.running = false
        }
    }

    private func startListener(on requested: UInt16, isRandom: Bool) {
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            // Port(rawValue:) 返回可选；0（随机端口）等取值会返回 nil，
            // 此时走不带 on: 的初始化让系统自动分配端口。
            let listener: NWListener
            if let endpoint = NWEndpoint.Port(rawValue: requested) {
                listener = try NWListener(using: parameters, on: endpoint)
            } else {
                listener = try NWListener(using: parameters)
            }

            listener.stateUpdateHandler = { [weak self, weak listener] (state: NWListener.State) in
                guard let self else { return }
                switch state {
                case .ready:
                    DispatchQueue.main.async {
                        self.port = listener?.port?.rawValue ?? 0
                        self.running = true
                        self.errorText = nil
                    }
                case .failed(let error):
                    listener?.cancel()
                    if !isRandom {
                        // 8088 被占用则顺序试到 8098，再退随机端口
                        let next = requested + 1
                        if next <= Self.lastPort {
                            self.startListener(on: next, isRandom: false)
                        } else {
                            self.startListener(on: 0, isRandom: true)
                        }
                    } else {
                        self.setError("无法启动服务：\(error.localizedDescription)")
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            if !isRandom && requested < Self.lastPort {
                startListener(on: requested + 1, isRandom: false)
            } else if !isRandom {
                startListener(on: 0, isRandom: true)
            } else {
                setError("无法启动服务：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 连接与请求

    private func accept(_ connection: NWConnection) {
        connections[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            if case .failed = state, let connection {
                self?.remove(connection)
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
                self.remove(connection)
                return
            }

            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || buffer.count > 4 << 20 {
                    self.remove(connection)
                } else {
                    self.receive(connection, buffer: buffer)
                }
                return
            }

            let headerText = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
            let lines = headerText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                self.respondText(connection, status: "400 Bad Request", text: "Bad Request")
                return
            }
            let pieces = requestLine.split(separator: " ")
            guard pieces.count >= 2 else {
                self.respondText(connection, status: "400 Bad Request", text: "Bad Request")
                return
            }

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }

            let bodyStart = headerEnd.upperBound
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            if buffer.count - bodyStart < contentLength && !isComplete {
                self.receive(connection, buffer: buffer)
                return
            }
            if contentLength > 500 << 20 {
                self.respondText(connection, status: "413 Payload Too Large", text: "文件超过 500MB")
                return
            }
            let body = buffer.subdata(in: bodyStart..<min(bodyStart + contentLength, buffer.count))

            guard self.authorized(headers) else {
                let extra = ["WWW-Authenticate": "Basic realm=\"SLtool\""]
                self.respond(connection, status: "401 Unauthorized", headers: extra,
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
            respondText(connection, status: "400 Bad Request", text: "Bad Request")
            return
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value { query[item.name] = value }
        }
        let fields = method == "POST" ? formFields(body, contentType: headers["content-type"] ?? "") : [:]

        switch (method, components.path) {
        case ("GET", "/"):
            respondPage(connection)

        case ("GET", "/list"):
            respondList(connection, path: query["path"] ?? "/")

        case ("GET", "/download"):
            respondFile(connection, path: query["path"] ?? "/")

        case ("POST", "/upload"):
            handleUpload(connection, fields: fields, headers: headers, body: body)

        case ("POST", "/create"):
            handleCreate(connection, path: query["path"] ?? fields["path"] ?? "")

        case ("POST", "/move"):
            handleMove(connection, from: fields["oldPath"] ?? "", to: fields["newPath"] ?? "")

        case ("POST", "/delete"):
            handleDelete(connection, path: fields["path"] ?? query["path"] ?? "")

        default:
            respondText(connection, status: "404 Not Found", text: "Not Found")
        }
    }

    // MARK: - 路径安全

    /// 前端传来的 path 形如 "/Sub/Dir"，映射为 root 下安全 URL。
    /// path 来自已解码的 queryItems 或原始表单字段，此处不得再次 percent 解码，
    /// 否则文件名里的字面 "%2F" 会被误当成编码斜杠。
    private func safeURL(_ path: String) -> URL {
        var relative = path
        while relative.hasPrefix("/") { relative.removeFirst() }
        guard !relative.isEmpty else { return root }
        let candidate = root.appendingPathComponent(relative).standardizedFileURL
        guard candidate.path == root.path || candidate.path.hasPrefix(root.path + "/") else { return root }
        return candidate
    }

    /// 返回相对 root 的展示路径，统一以 "/" 开头、目录以 "/" 结尾。
    private func relativePath(of url: URL, isDirectory: Bool) -> String {
        var rel = url.path
        if rel.hasPrefix(root.path) { rel.removeFirst(root.path.count) }
        var result = "/" + rel
        if isDirectory, !result.hasSuffix("/") { result += "/" }
        return result
    }

    private func isDirectory(_ url: URL) -> Bool {
        var flag: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &flag) && flag.boolValue
    }

    // MARK: - 页面与目录

    private func respondPage(_ connection: NWConnection) {
        let html = SLWiFiWebUI.page(deviceName: UIDevice.current.name)
        respond(connection, status: "200 OK",
                headers: ["Content-Type": "text/html; charset=utf-8"],
                body: Data(html.utf8))
    }

    private struct ListItem: Encodable {
        let name: String
        let size: Int64?
        let path: String
    }

    private func respondList(_ connection: NWConnection, path: String) {
        let directory = safeURL(path)
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles])) ?? []

        let items: [ListItem] = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { return nil }
            let dir = values.isDirectory ?? false
            return ListItem(name: url.lastPathComponent,
                            size: dir ? nil : Int64(values.fileSize ?? 0),
                            path: relativePath(of: url, isDirectory: dir))
        }.sorted { a, b in
            let aDir = a.size == nil
            let bDir = b.size == nil
            if aDir != bDir { return aDir }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        let payload = (try? JSONEncoder().encode(["items": items])) ?? Data("{\"items\":[]}".utf8)
        respond(connection, status: "200 OK",
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body: payload)
    }

    // MARK: - 下载（流式，避免大 IPA 一次性加载内存）

    private func respondFile(_ connection: NWConnection, path: String) {
        let url = safeURL(path)
        guard !isDirectory(url),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let file = try? FileHandle(forReadingFrom: url) else {
            respondJSONError(connection, status: "404 Not Found", message: "文件不存在")
            return
        }
        let size = values.fileSize ?? 0
        let filename = url.lastPathComponent
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Length: \(size)\r\n"
        head += "Content-Type: application/octet-stream\r\n"
        head += "Content-Disposition: attachment; filename=\"\(filename)\"\r\n"
        head += "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self, weak connection] error in
            guard error == nil, let connection else {
                try? file.close()
                return
            }
            self?.sendFileChunk(connection, handle: file)
        })
    }

    private func sendFileChunk(_ connection: NWConnection, handle: FileHandle) {
        let chunk = (try? handle.read(upToCount: 64 * 1024)) ?? nil
        guard let chunk, !chunk.isEmpty else {
            try? handle.close()
            remove(connection)
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self, weak connection] error in
            guard error == nil, let connection else {
                try? handle.close()
                return
            }
            self?.sendFileChunk(connection, handle: handle)
        })
    }

    // MARK: - 写操作

    private func handleCreate(_ connection: NWConnection, path: String) {
        let name = (path as NSString).lastPathComponent
        let parent = safeURL((path as NSString).deletingLastPathComponent)
        guard !name.isEmpty, name != "/", name != "." && name != ".." else {
            respondJSONError(connection, status: "400 Bad Request", message: "名称无效")
            return
        }
        let target = parent.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            respondJSONError(connection, status: "409 Conflict", message: "同名项目已存在")
            return
        }
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            respondJSONOK(connection)
        } catch {
            respondJSONError(connection, status: "500 Internal Server Error", message: error.localizedDescription)
        }
    }

    private func handleMove(_ connection: NWConnection, from: String, to: String) {
        let source = safeURL(from)
        let destination = safeURL(to)
        guard source.path != root.path, destination.path != root.path,
              FileManager.default.fileExists(atPath: source.path) else {
            respondJSONError(connection, status: "404 Not Found", message: "源文件或目标无效")
            return
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            respondJSONError(connection, status: "409 Conflict", message: "目标位置已存在同名项目")
            return
        }
        do {
            try FileManager.default.moveItem(at: source, to: destination)
            respondJSONOK(connection)
        } catch {
            respondJSONError(connection, status: "500 Internal Server Error", message: error.localizedDescription)
        }
    }

    private func handleDelete(_ connection: NWConnection, path: String) {
        let target = safeURL(path)
        guard target.path != root.path, FileManager.default.fileExists(atPath: target.path) else {
            respondJSONError(connection, status: "404 Not Found", message: "项目不存在")
            return
        }
        do {
            try FileManager.default.removeItem(at: target)
            respondJSONOK(connection)
        } catch {
            respondJSONError(connection, status: "500 Internal Server Error", message: error.localizedDescription)
        }
    }

    // MARK: - 上传

    private func handleUpload(_ connection: NWConnection, fields: [String: String],
                              headers: [String: String], body: Data) {
        let directory = safeURL(fields["path"] ?? "")
        if !isDirectory(directory) {
            respondJSONError(connection, status: "400 Bad Request", message: "目标目录不存在")
            return
        }
        let count = saveUploads(body: body, contentType: headers["content-type"] ?? "", to: directory)
        guard count > 0 else {
            respondJSONError(connection, status: "400 Bad Request", message: "没有解析到文件")
            return
        }
        respondJSONOK(connection)
    }

    private func saveUploads(body: Data, contentType: String, to directory: URL) -> Int {
        guard let marker = contentType.range(of: "boundary=") else { return 0 }
        var boundary = String(contentType[marker.upperBound...]).trimmingCharacters(in: .whitespaces)
        if boundary.hasPrefix("\"") && boundary.hasSuffix("\"") {
            boundary = String(boundary.dropFirst().dropLast())
        }
        guard !boundary.isEmpty else { return 0 }
        let delimiter = Data("--\(boundary)".utf8)
        let fm = FileManager.default

        var saved = 0
        for part in split(body, separator: delimiter) {
            guard let headerEnd = part.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let headerText = String(decoding: part[..<headerEnd.lowerBound], as: UTF8.self)
            guard headerText.lowercased().contains("filename=") else { continue }
            guard let nameStart = headerText.range(of: "filename=\"") else { continue }
            let rest = headerText[nameStart.upperBound...]
            guard let nameEnd = rest.firstIndex(of: "\"") else { continue }
            let filename = (String(rest[..<nameEnd]) as NSString).lastPathComponent
            guard !filename.isEmpty else { continue }

            var content = part[headerEnd.upperBound...]
            // 每 part 末尾的 \r\n 属于分隔符，去掉
            if content.count >= 2, Data(content.suffix(2)) == Data("\r\n".utf8) {
                content = content.dropLast(2)
            }
            let destination = SLFileEntry.uniqueURL(for: filename, in: directory)
            do {
                try Data(content).write(to: destination, options: .atomic)
                saved += 1
            } catch {
                // 单个文件失败不影响其它文件
            }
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
        if start < data.endIndex { result.append(data[start...]) }
        return result
    }

    private func formFields(_ body: Data, contentType: String) -> [String: String] {
        if contentType.lowercased().contains("multipart/form-data") {
            var fields: [String: String] = [:]
            guard let marker = contentType.range(of: "boundary=") else { return fields }
            var boundary = String(contentType[marker.upperBound...]).trimmingCharacters(in: .whitespaces)
            if boundary.hasPrefix("\"") && boundary.hasSuffix("\"") {
                boundary = String(boundary.dropFirst().dropLast())
            }
            for part in split(body, separator: Data("--\(boundary)".utf8)) {
                guard let headerEnd = part.range(of: Data("\r\n\r\n".utf8)) else { continue }
                let headerText = String(decoding: part[..<headerEnd.lowerBound], as: UTF8.self)
                guard headerText.lowercased().contains("filename=") == false,
                      let nameStart = headerText.range(of: "name=\"") else { continue }
                let rest = headerText[nameStart.upperBound...]
                guard let nameEnd = rest.firstIndex(of: "\"") else { continue }
                let key = String(rest[..<nameEnd])
                var value = part[headerEnd.upperBound...]
                if value.count >= 2, Data(value.suffix(2)) == Data("\r\n".utf8) {
                    value = value.dropLast(2)
                }
                fields[key] = String(decoding: value, as: UTF8.self)
            }
            return fields
        }
        let text = String(decoding: body, as: UTF8.self)
        var fields: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            let raw = String(kv[1])
            fields[key] = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? raw
        }
        return fields
    }

    // MARK: - 响应

    private func respondJSONOK(_ connection: NWConnection) {
        respond(connection, status: "200 OK",
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body: Data("{\"ok\":true}".utf8))
    }

    private func respondJSONError(_ connection: NWConnection, status: String, message: String) {
        let escaped = message.replacingOccurrences(of: "\"", with: "\\\"")
        respond(connection, status: status,
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body: Data("{\"error\":\"\(escaped)\"}".utf8))
    }

    private func respondText(_ connection: NWConnection, status: String, text: String) {
        respond(connection, status: status, body: Data(text.utf8))
    }

    private func respond(_ connection: NWConnection, status: String,
                         headers: [String: String] = [:], body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        if headers["Content-Type"] == nil {
            head += "Content-Type: text/plain; charset=utf-8\r\n"
        }
        for (key, value) in headers { head += "\(key): \(value)\r\n" }
        head += "\r\n"

        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { [weak self, weak connection] _ in
            if let connection { self?.remove(connection) }
        })
    }

    private func remove(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    // MARK: - 工具

    static func localIPv4() -> String? {
        var address: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(interface.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            guard let addr = interface.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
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
