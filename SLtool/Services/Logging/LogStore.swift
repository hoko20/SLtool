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

/// 磁盘上的排障日志文件（不是 LogStore 内存里的条目）。
/// 日志页按分类列出它们；缓存管理的「运行日志」也用同一份清单统计和清理。
struct DiskLogFile: Identifiable {
    enum Kind {
        case app, launch, boot, guest, crash, multitask

        var title: String {
            switch self {
            case .app: return "应用日志"
            case .launch: return "启动快照"
            case .boot: return "启动追踪"
            case .guest: return "容器日记"
            case .crash: return "崩溃日志"
            case .multitask: return "多任务追踪"
            }
        }
    }

    let id: String
    let url: URL
    let kind: Kind
    /// 产生这条日志的上下文：宿主、应用名或容器 UUID
    let context: String
    let size: Int64
    let modified: Date
}

extension LogStore {
    /// log.json 路径（缓存统计与清理共用）
    static var appLogURL: URL { shared.fileURL }

    /// 扫描所有可清理的日志文件。任何一项读不到就跳过，不抛错。
    static func diskLogFiles() -> [DiskLogFile] {
        var result: [DiskLogFile] = []
        var seen = Set<String>()
        let names = guestNames()

        collect(appLogURL, kind: .app, context: "SLtool", into: &result, seen: &seen)
        collect(AppPaths.support.appendingPathComponent("last-launch.txt"),
                kind: .launch, context: "宿主", into: &result, seen: &seen)
        collect(AppPaths.caches.appendingPathComponent("sl-boot-trace.log"),
                kind: .boot, context: "宿主", into: &result, seen: &seen)
        collect(AppPaths.caches.appendingPathComponent("sl-multitask-trace.log"),
                kind: .multitask, context: "宿主", into: &result, seen: &seen)
        collect(AppPaths.caches.appendingPathComponent("sl-guest.log"),
                kind: .guest, context: "宿主", into: &result, seen: &seen)
        collect(AppPaths.caches.appendingPathComponent("sl-crash.log"),
                kind: .crash, context: "宿主", into: &result, seen: &seen)

        // appex 侧的日记写在 App Group，大小写两份都尝试
        if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.hoko20.SLtool") {
            collect(group.appendingPathComponent("Library/Caches/sl-guest.log"),
                    kind: .guest, context: "App Group", into: &result, seen: &seen)
            collect(group.appendingPathComponent("Library/Caches/sl-crash.log"),
                    kind: .crash, context: "App Group", into: &result, seen: &seen)
        }

        // 每个容器 App 的数据目录
        let dataRoot = AppPaths.documents.appendingPathComponent("Data/Application", isDirectory: true)
        let containers = (try? FileManager.default.contentsOfDirectory(at: dataRoot,
                                                                      includingPropertiesForKeys: nil)) ?? []
        for dir in containers {
            let uuid = dir.lastPathComponent
            let name = names[uuid] ?? String(uuid.prefix(8))
            collect(dir.appendingPathComponent("Library/Caches/sl-guest.log"),
                    kind: .guest, context: name, into: &result, seen: &seen)
            collect(dir.appendingPathComponent("Library/Caches/sl-crash.log"),
                    kind: .crash, context: name, into: &result, seen: &seen)
            collect(dir.appendingPathComponent("Library/Application Support/SLtool/last-launch.txt"),
                    kind: .launch, context: name, into: &result, seen: &seen)
        }

        return result.sorted { $0.modified > $1.modified }
    }

    /// 删除全部日志文件，并清空内存里的记录。
    static func clearDiskLogs() {
        for file in diskLogFiles() {
            try? FileManager.default.removeItem(at: file.url)
        }
        shared.clear()
    }

    static func diskLogBytes() -> Int64 {
        diskLogFiles().reduce(0) { $0 + $1.size }
    }

    /// 只读文件尾部，避免打开几百 MB 的旧日志把内存拉满。
    static func tailText(of url: URL, maxBytes: Int = 64 * 1024) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        let start = end > UInt64(maxBytes) ? end - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        // 从中间截断时第一条通常是半行，丢掉
        if start > 0, let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        return text
    }

    private static func collect(_ url: URL,
                                kind: DiskLogFile.Kind,
                                context: String,
                                into result: inout [DiskLogFile],
                                seen: inout Set<String>) {
        let path = url.standardizedFileURL.path
        guard !seen.contains(path) else { return }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return }
        seen.insert(path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attrs[.modificationDate] as? Date) ?? .distantPast
        result.append(DiskLogFile(id: path, url: url, kind: kind,
                                  context: context, size: size, modified: modified))
    }

    /// 容器数据目录 UUID → 应用名，让日志列表能看出是哪个 App 的容器日记。
    private static func guestNames() -> [String: String] {
        var map: [String: String] = [:]
        let manager = FileManager.default
        let dirs = (try? manager.contentsOfDirectory(at: AppPaths.container,
                                                     includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            let children = (try? manager.contentsOfDirectory(at: dir,
                                                             includingPropertiesForKeys: nil)) ?? []
            guard let bundle = children.first(where: { $0.pathExtension == "app" }) else { continue }
            guard let appInfo = NSDictionary(contentsOf: bundle.appendingPathComponent("LCAppInfo.plist")) as? [String: Any],
                  let uuid = appInfo["LCDataUUID"] as? String, !uuid.isEmpty else { continue }
            let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")) as? [String: Any]
            let name = (info?["CFBundleDisplayName"] as? String)
                ?? (info?["CFBundleName"] as? String)
                ?? bundle.deletingPathExtension().lastPathComponent
            map[uuid] = name
        }
        return map
    }
}