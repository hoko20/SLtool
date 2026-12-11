import Foundation

/// 落在 IPA 旁边的小体积索引，只记录展示用字段，不读取 IPA 内部内容。
/// 副作用：文件列表可以在几十毫秒内列出来，不会把几十 MB 的包读进内存。
struct StoreIPAMetadata: Codable, Hashable, Sendable {
    var appID = ""
    var appName = ""
    var bundleID = ""
    var version = ""
    var build = ""
    var versionID = ""
    var downloadedAt = Date()
}

/// 下载完成后的持久文件条目。每次扫描只拿文件属性 + 小 JSON，不做解压。
struct StoreDownloadedFile: Identifiable, Hashable, Sendable {
    let fileURL: URL
    let appID: String
    let appName: String
    let bundleID: String
    let version: String
    let build: String
    let versionID: String
    let downloadedAt: Date
    let size: Int64

    var id: String { fileURL.path }

    var displayName: String {
        if !appName.isEmpty { return appName }
        if !bundleID.isEmpty { return bundleID }
        return fileURL.deletingPathExtension().lastPathComponent
    }

    var versionText: String {
        var parts: [String] = []
        if !version.isEmpty { parts.append(version) }
        if !build.isEmpty { parts.append("Build \(build)") }
        return parts.isEmpty ? "版本未知" : parts.joined(separator: " · ")
    }
}

/// 已下载 IPA 的持久清单。独立于内存中的下载任务，App 重启后依然能列出文件。
final class StoreDownloadLibrary: ObservableObject {
    static let shared = StoreDownloadLibrary()

    @Published private(set) var files: [StoreDownloadedFile] = []

    private init() {}

    enum LibraryError: LocalizedError {
        case invalidName
        case nameExists
        case moveFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidName: return "文件名无效"
            case .nameExists: return "同名 IPA 已存在，请换一个名字"
            case .moveFailed(let detail): return "操作失败：\(detail)"
            }
        }
    }

    static func metadataURL(for ipa: URL) -> URL {
        ipa.deletingPathExtension().appendingPathExtension("slmeta.json")
    }

    /// 写入 sidecar。失败只影响列表显示，不影响 IPA 本体和安装。
    static func writeMetadata(_ meta: StoreIPAMetadata, for ipa: URL) {
        guard let data = try? JSONEncoder().encode(meta) else { return }
        try? data.write(to: metadataURL(for: ipa), options: .atomic)
    }

    /// 后台扫描，避免主线程遍历目录。列表最多展示 500 项，超出只取最新的一批。
    func reload() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.scan()
            DispatchQueue.main.async { self?.files = result }
        }
    }

    private static func scan() -> [StoreDownloadedFile] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: AppPaths.storeIPAs,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return [] }

        let decoder = JSONDecoder()
        var files: [StoreDownloadedFile] = []
        for url in urls where url.pathExtension.lowercased() == "ipa" {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
            let size = Int64(values.fileSize ?? 0)
            let date = values.contentModificationDate ?? Date.distantPast
            var meta: StoreIPAMetadata?
            if let data = try? Data(contentsOf: metadataURL(for: url)) {
                meta = try? decoder.decode(StoreIPAMetadata.self, from: data)
            }
            let legacy = Self.parseLegacyName(url.deletingPathExtension().lastPathComponent)
            files.append(StoreDownloadedFile(
                fileURL: url,
                appID: meta?.appID ?? legacy.appID,
                appName: meta?.appName ?? legacy.name,
                bundleID: meta?.bundleID ?? "",
                version: meta?.version ?? legacy.version,
                build: meta?.build ?? "",
                versionID: meta?.versionID ?? "",
                downloadedAt: meta?.downloadedAt ?? date,
                size: size
            ))
        }
        return Array(files.sorted { $0.downloadedAt > $1.downloadedAt }.prefix(500))
    }

    /// 兼容以前没有 sidecar 的文件名：appID_版本_短UUID_名称.ipa
    private static func parseLegacyName(_ stem: String) -> (appID: String, version: String, name: String) {
        let parts = stem.split(separator: "_", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3 else { return ("", "", stem) }
        let appID = parts[0]
        let version = parts[1]
        let name = parts.dropFirst(3).joined(separator: "_")
        return (appID, version, name.isEmpty ? stem : name)
    }

    @discardableResult
    func rename(_ file: StoreDownloadedFile, to rawName: String) throws -> StoreDownloadedFile {
        var base = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { throw LibraryError.invalidName }
        if base.lowercased().hasSuffix(".ipa") { base = String(base.dropLast(4)) }
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        base = base.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { throw LibraryError.invalidName }

        let fm = FileManager.default
        let destination = AppPaths.storeIPAs.appendingPathComponent(base + ".ipa")
        guard destination.path != file.fileURL.path else { return file }
        guard !fm.fileExists(atPath: destination.path) else { throw LibraryError.nameExists }

        do {
            try fm.moveItem(at: file.fileURL, to: destination)
        } catch {
            throw LibraryError.moveFailed(error.localizedDescription)
        }
        let oldMeta = Self.metadataURL(for: file.fileURL)
        if fm.fileExists(atPath: oldMeta.path) {
            try? fm.moveItem(at: oldMeta, to: Self.metadataURL(for: destination))
        }
        reload()
        return StoreDownloadedFile(fileURL: destination,
                                   appID: file.appID, appName: file.appName,
                                   bundleID: file.bundleID, version: file.version,
                                   build: file.build, versionID: file.versionID,
                                   downloadedAt: file.downloadedAt, size: file.size)
    }

    func delete(_ file: StoreDownloadedFile) {
        let fm = FileManager.default
        try? fm.removeItem(at: file.fileURL)
        try? fm.removeItem(at: Self.metadataURL(for: file.fileURL))
        reload()
    }

    /// 导出一份到「文件」App 可见的持久目录，不覆盖已有导出。
    @discardableResult
    func export(_ file: StoreDownloadedFile) throws -> URL {
        let fm = FileManager.default
        let dir = AppPaths.store.appendingPathComponent("Exports", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var destination = dir.appendingPathComponent(file.fileURL.lastPathComponent)
        if fm.fileExists(atPath: destination.path) {
            let stamp = Self.timestamp()
            let stem = file.fileURL.deletingPathExtension().lastPathComponent
            destination = dir.appendingPathComponent("\(stem)-\(stamp).ipa")
        }
        try fm.copyItem(at: file.fileURL, to: destination)
        return destination
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
