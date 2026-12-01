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

/// 日志分类。容器启动失败是独立的一类：用户排障时只想看这一种，
/// 不想在几百条安装/登录记录里翻。
enum LogCategory: String, Codable {
    case general
    case container

    var label: String {
        switch self {
        case .general: return "通用"
        case .container: return "容器"
        }
    }
}

struct LogEntry: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var level: LogLevel
    var text: String
    /// 老日志没有这个字段，解码时兜底为 .general
    var category: LogCategory = .general

    private enum CodingKeys: String, CodingKey { case id, date, level, text, category }

    init(level: LogLevel, text: String, category: LogCategory = .general) {
        self.level = level
        self.text = text
        self.category = category
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        level = try c.decodeIfPresent(LogLevel.self, forKey: .level) ?? .info
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        category = try c.decodeIfPresent(LogCategory.self, forKey: .category) ?? .general
    }
}

/// 全局日志，存内存 + 落盘，最多保留 100 条。
final class LogStore: ObservableObject {
    static let shared = LogStore()

    @Published private(set) var entries: [LogEntry] = []

    private let maxCount = 100
    private let fileURL = AppPaths.support.appendingPathComponent("log.json")
    private let persistQueue = DispatchQueue(label: "com.hoko20.SLtool.logpersist", qos: .utility)
    private var pendingPersist: DispatchWorkItem?

    /// 容器报错：entries 本身按新→旧排列，这里只取最新 5 条。
    /// @Published entries 一变，依赖它的视图会跟着刷新。
    var containerErrors: [LogEntry] {
        Array(entries.filter { $0.category == .container && $0.level == .error }.prefix(5))
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder.sl.decode([LogEntry].self, from: data) {
            entries = Array(list.prefix(maxCount))
        }
    }

    func info(_ text: String) { append(.info, text, category: .general) }
    func warn(_ text: String) { append(.warn, text, category: .general) }
    func error(_ text: String) { append(.error, text, category: .general) }
    /// 容器启动/导入失败的完整诊断：单独打上分类，供日志页「容器报错」tab 直接读取。
    func containerError(_ text: String) { append(.error, text, category: .container) }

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

    private func append(_ level: LogLevel, _ text: String, category: LogCategory) {
        let entry = LogEntry(level: level, text: text, category: category)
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