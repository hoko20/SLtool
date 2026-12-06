import Foundation

/// 一条容器 App 的数据备份。只包含 Documents 与 Library（跳过 Library/Caches），
/// tmp 不备份 —— 它本来就是系统随时可清的临时目录。
struct WQFilesAppBackup: Identifiable, Hashable {
    let url: URL
    let createdAt: Date
    let parts: [String]
    let size: Int64

    var id: String { url.path }

    var dateText: String {
        createdAt.formatted(date: .numeric, time: .shortened)
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

/// 容器 App 的备份与恢复。
///
/// 全部在宿主自己的沙盒里完成：数据容器是 `Documents/Data/Application/<UUID>`，
/// 备份放在 `Documents/Tools/WQFiles/AppBackups/<folder>/<时间戳>/`，不依赖设备连接，
/// 也不会写入宿主自己的 Documents 根目录。
enum WQFilesBackupTool {
    enum BackupError: LocalizedError {
        case noData
        case missingBackup
        case restoreFailed(String)

        var errorDescription: String? {
            switch self {
            case .noData:
                return "这个 App 还没有数据可备份。先启动一次，让它写出 Documents 或 Library。"
            case .missingBackup:
                return "备份内容不完整，可能已被移动或删除"
            case .restoreFailed(let message):
                return "恢复失败：\(message)"
            }
        }
    }

    static var root: URL {
        WQFilesTool.root.appendingPathComponent("AppBackups", isDirectory: true)
    }

    /// 恢复前的现场副本，不显示在备份列表里；每个 App 只保留最近一份。
    static var safetyRoot: URL {
        root.appendingPathComponent(".safety", isDirectory: true)
    }

    static func folder(for app: ContainerApp) -> URL {
        root.appendingPathComponent(app.folder, isDirectory: true)
    }

    // MARK: - 查询

    static func backups(for app: ContainerApp) -> [WQFilesAppBackup] {
        let fm = FileManager.default
        let parent = folder(for: app)
        guard let children = try? fm.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return children.compactMap { url -> WQFilesAppBackup? in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            let info = NSDictionary(contentsOf: url.appendingPathComponent("Info.plist")) as? [String: Any]
            let created = info?["CreatedAt"] as? Date
                ?? ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            let parts = info?["Parts"] as? [String] ?? ["Documents", "Library"]
            return WQFilesAppBackup(url: url,
                                    createdAt: created,
                                    parts: parts,
                                    size: AppPaths.sizeOfDirectory(url))
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    /// 列表页用的汇总：备份份数、最近时间、占用大小。
    static func summary(for app: ContainerApp) -> (count: Int, latest: Date?, size: Int64) {
        let items = backups(for: app)
        return (items.count, items.first?.createdAt, items.reduce(0) { $0 + $1.size })
    }

    // MARK: - 备份

    static func createBackup(for app: ContainerApp, dataDirectory: URL) throws -> WQFilesAppBackup {
        let fm = FileManager.default
        let parent = folder(for: app)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())

        let temp = parent.appendingPathComponent(".tmp-\(stamp)", isDirectory: true)
        try? fm.removeItem(at: temp)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)

        do {
            var parts: [String] = []
            for part in ["Documents", "Library"] {
                let source = dataDirectory.appendingPathComponent(part)
                guard fm.fileExists(atPath: source.path) else { continue }
                let destination = temp.appendingPathComponent(part, isDirectory: true)
                try copyTree(source,
                             to: destination,
                             skippingTopLevel: part == "Library" ? ["Caches"] : [])
                parts.append(part)
            }
            guard !parts.isEmpty else { throw BackupError.noData }

            let info: [String: Any] = [
                "BundleID": app.bundleIdentifier,
                "Name": app.title,
                "CreatedAt": Date(),
                "Parts": parts
            ]
            let infoURL = temp.appendingPathComponent("Info.plist")
            guard (info as NSDictionary).write(to: infoURL, atomically: true) else {
                throw BackupError.restoreFailed("无法写入备份说明文件")
            }

            let final = uniqueFolder(in: parent, name: stamp)
            try fm.moveItem(at: temp, to: final)
            let backup = WQFilesAppBackup(url: final,
                                          createdAt: Date(),
                                          parts: parts,
                                          size: AppPaths.sizeOfDirectory(final))
            LogStore.shared.info("已备份 \(app.title) 数据：\(parts.joined(separator: " + "))，\(backup.sizeText)")
            return backup
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    // MARK: - 恢复

    static func restore(_ backup: WQFilesAppBackup, to dataDirectory: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: backup.url.path) else { throw BackupError.missingBackup }

        let parts = backup.parts.filter {
            fm.fileExists(atPath: backup.url.appendingPathComponent($0).path)
        }
        guard !parts.isEmpty else { throw BackupError.missingBackup }

        // 先把即将被替换的当前数据整体移到 .safety/<App>/<时间戳>，失败时可以原样放回。
        let appSafety = safetyRoot.appendingPathComponent(
            backup.url.deletingLastPathComponent().lastPathComponent,
            isDirectory: true
        )
        try fm.createDirectory(at: appSafety, withIntermediateDirectories: true)
        let safety = uniqueFolder(in: appSafety, name: stampText())
        try fm.createDirectory(at: safety, withIntermediateDirectories: true)

        var moved: [String] = []
        do {
            for part in parts {
                let current = dataDirectory.appendingPathComponent(part, isDirectory: true)
                guard fm.fileExists(atPath: current.path) else { continue }
                let target = safety.appendingPathComponent(part, isDirectory: true)
                try fm.moveItem(at: current, to: target)
                moved.append(part)
            }

            for part in parts {
                let source = backup.url.appendingPathComponent(part, isDirectory: true)
                let destination = dataDirectory.appendingPathComponent(part, isDirectory: true)
                try copyTree(source, to: destination)
            }

            pruneSafety(appSafety)
            LogStore.shared.info("已恢复数据：\(parts.joined(separator: " + "))")
        } catch {
            // 回滚：删掉复制了一半的部分，再把现场移回去。
            for part in parts {
                try? fm.removeItem(at: dataDirectory.appendingPathComponent(part, isDirectory: true))
            }
            for part in moved {
                let target = safety.appendingPathComponent(part, isDirectory: true)
                if fm.fileExists(atPath: target.path) {
                    try? fm.moveItem(at: target,
                                     to: dataDirectory.appendingPathComponent(part, isDirectory: true))
                }
            }
            throw BackupError.restoreFailed(error.localizedDescription)
        }
    }

    static func delete(_ backup: WQFilesAppBackup) throws {
        try FileManager.default.removeItem(at: backup.url)
        let parent = backup.url.deletingLastPathComponent()
        if let left = try? FileManager.default.contentsOfDirectory(atPath: parent.path), left.isEmpty {
            try? FileManager.default.removeItem(at: parent)
        }
    }

    // MARK: - 文件复制

    /// 递归复制目录。`skippingTopLevel` 只作用于当前这一层，
    /// 用来跳过 Library/Caches 这种体积大又没有恢复价值的内容。
    private static func copyTree(_ source: URL,
                                 to destination: URL,
                                 skippingTopLevel: Set<String> = []) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(
            at: source,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )
        for child in children {
            if skippingTopLevel.contains(child.lastPathComponent) { continue }
            let target = destination.appendingPathComponent(child.lastPathComponent)
            let isDirectory = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory {
                try copyTree(child, to: target)
            } else {
                try fm.copyItem(at: child, to: target)
            }
        }
    }

    private static func uniqueFolder(in parent: URL, name: String) -> URL {
        let fm = FileManager.default
        var candidate = parent.appendingPathComponent(name, isDirectory: true)
        var index = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent("\(name)-\(index)", isDirectory: true)
            index += 1
        }
        return candidate
    }

    private static func stampText() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    /// 现场副本只留最近一份，避免每次恢复都多占一份完整数据。
    private static func pruneSafety(_ folder: URL) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), children.count > 1 else { return }
        let sorted = children.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for stale in sorted.dropFirst() {
            try? fm.removeItem(at: stale)
        }
    }
}
