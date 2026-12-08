import Foundation
import CryptoKit

/// 共享文件模型。宿主浏览页和工具页都复用这一套，
/// 只是传进来的根目录不同，避免为同一段逻辑维护两份代码。
struct SLFileEntry: Identifiable, Hashable {
    let url: URL
    let isDirectory: Bool
    let size: Int64
    let modified: Date?

    var id: String { url.path }
    var name: String { url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    /// 列表副标题：大小 + 修改时间（只显示时分秒）。
    /// 日期格式化器只建一次，滚动时不重复分配。
    private static let detailDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// 文件夹副标题带「文件夹」前缀，同时显示递归大小。
    private var detailSizeText: String {
        isDirectory ? "文件夹 \(sizeText)" : sizeText
    }

    var detailText: String {
        guard let modified else { return detailSizeText }
        return "\(detailSizeText) · \(Self.detailDateFormatter.string(from: modified))"
    }

    var icon: String {
        if isDirectory { return "folder.fill" }
        switch url.pathExtension.lowercased() {
        case "plist": return "list.bullet.rectangle"
        case "log", "txt", "md": return "doc.text"
        case "json", "xml", "yml", "yaml": return "curlybraces"
        case "swift", "m", "mm", "h", "c", "cpp", "js", "ts", "py", "sh": return "chevron.left.forwardslash.chevron.right"
        case "dylib", "framework": return "shippingbox.fill"
        case "ipa", "zip", "7z", "tar", "gz": return "archivebox.fill"
        case "png", "jpg", "jpeg", "heic", "gif", "webp": return "photo"
        case "mp4", "mov", "m4v", "mp3", "m4a", "wav": return "play.rectangle.fill"
        case "sqlite", "db": return "cylinder.split.1x2"
        case "ttf", "otf": return "textformat"
        default: return "doc"
        }
    }

    /// 读一层目录，不递归。隐藏文件由调用方决定是否包含。
    static func load(in directory: URL, showHidden: Bool) throws -> [SLFileEntry] {
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !showHidden { options.insert(.skipsHiddenFiles) }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey,
                                      .totalFileSizeKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory,
                                                               includingPropertiesForKeys: keys,
                                                               options: options)
        return urls.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isDir = values?.isDirectory ?? false
            let bytes = isDir ? directorySize(at: url, values: values) : Int64(values?.fileSize ?? 0)
            return SLFileEntry(url: url,
                               isDirectory: isDir,
                               size: bytes,
                               modified: values?.contentModificationDate)
        }
    }

    /// 目录真实大小。跨 App 容器里 `totalFileSizeKey` 常常返回 0，
    /// 因此优先用它，取不到时用 enumerator 递归累加普通文件大小兜底。
    /// 设访问上限，避免超大目录（如聊天记录）拖慢加载。
    /// 上限 4000 项：足够给出合理的文件夹大小，又不至于在后台线程耗太久。
    private static func directorySize(at url: URL, values: URLResourceValues?) -> Int64 {
        let fast = Int64(values?.totalFileSize ?? 0)
        if fast > 0 { return fast }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants, .skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        var visited = 0
        for case let child as URL in enumerator {
            visited += 1
            if visited > 4000 { break }
            guard let childValues = try? child.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  childValues.isRegularFile == true else { continue }
            total += Int64(childValues.fileSize ?? 0)
        }
        return total
    }

    /// 递归搜索，最多 500 条，避免在大目录里把手机搜卡。
    static func search(keyword: String, in root: URL) -> [SLFileEntry] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root,
                                             includingPropertiesForKeys: [.isDirectoryKey,
                                                                          .fileSizeKey,
                                                                          .contentModificationDateKey],
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            return []
        }
        var result: [SLFileEntry] = []
        for case let url as URL in enumerator {
            if result.count >= 500 { break }
            guard url.lastPathComponent.localizedCaseInsensitiveContains(keyword) else { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey,
                                                           .fileSizeKey,
                                                           .contentModificationDateKey])
            result.append(SLFileEntry(url: url,
                                      isDirectory: values?.isDirectory ?? false,
                                      size: Int64(values?.fileSize ?? 0),
                                      modified: values?.contentModificationDate))
        }
        return result
    }

    /// 分块计算 SHA-256，避免把几 GB 的文件整个读进内存。
    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 复制/导入同名文件时自动加 (1)、(2)，不覆盖已有文件。
    static func uniqueURL(for name: String, in directory: URL) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var index = 1
        while true {
            let nextName = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            candidate = directory.appendingPathComponent(nextName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }
}

enum SLFileSort: String, CaseIterable, Identifiable {
    case name, date, size

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: return "名称"
        case .date: return "修改时间"
        case .size: return "大小"
        }
    }
}
