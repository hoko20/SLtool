import Foundation

/// 工具自己的访问日志：只记录检查与授权的结论，方便定位失败原因。
enum SandboxAccessLog {
    private static let limit = 80
    private static let lock = NSLock()
    private static var lines: [String] = []
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func add(_ text: String) {
        lock.lock()
        let line = "[\(formatter.string(from: Date()))] \(text)"
        lines.append(line)
        if lines.count > limit {
            lines.removeFirst(lines.count - limit)
        }
        lock.unlock()
        NSLog("[SandboxAccess] %@", text)
    }

    static var text: String {
        lock.lock()
        defer { lock.unlock() }
        return lines.isEmpty ? "暂无记录" : lines.joined(separator: "\n")
    }

    static func clear() {
        lock.lock()
        lines.removeAll()
        lock.unlock()
    }
}
