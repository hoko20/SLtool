import Foundation
import Combine

enum LogLevel: String, Codable {
    case info, warn, error

    var label: String {
        switch self {
        case .info: return "信息"
        case .warn: return "警告"
        case .error: return "错误"
        }
    }
}

struct LogEntry: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var level: LogLevel
    var text: String
}

/// 全局日志，存内存 + 落盘，最多保留 500 条。
final class LogStore: ObservableObject {
    static let shared = LogStore()

    @Published private(set) var entries: [LogEntry] = []

    private let maxCount = 500
    private let fileURL = AppPaths.support.appendingPathComponent("log.json")
    private let persistQueue = DispatchQueue(label: "com.hoko20.SLtool.logpersist", qos: .utility)
    private var pendingPersist: DispatchWorkItem?

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder.sl.decode([LogEntry].self, from: data) {
            entries = list
        }
    }

    func info(_ text: String) { append(.info, text) }
    func warn(_ text: String) { append(.warn, text) }
    func error(_ text: String) { append(.error, text) }

    func clear() {
        DispatchQueue.main.async {
            self.pendingPersist?.cancel()
            self.pendingPersist = nil
            self.entries = []
            try? FileManager.default.removeItem(at: self.fileURL)
        }
    }

    func remove(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        DispatchQueue.main.async {
            self.entries.removeAll { ids.contains($0.id) }
            self.schedulePersist()
        }
    }

    private func append(_ level: LogLevel, _ text: String) {
        let entry = LogEntry(level: level, text: text)
        DispatchQueue.main.async {
            self.entries.insert(entry, at: 0)
            if self.entries.count > self.maxCount {
                self.entries.removeLast(self.entries.count - self.maxCount)
            }
            self.schedulePersist()
        }
    }

    /// 密集日志合并写入：0.4 秒内的多次追加只落盘一次，编码放到后台队列，避免主线程 IO 放大
    private func schedulePersist() {
        pendingPersist?.cancel()
        let snapshot = entries.prefix(maxCount).map { $0 }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard let data = try? JSONEncoder.sl.encode(snapshot) else { return }
            try? data.write(to: self.fileURL, options: .atomic)
        }
        pendingPersist = item
        persistQueue.asyncAfter(deadline: .now() + 0.4, execute: item)
    }
}