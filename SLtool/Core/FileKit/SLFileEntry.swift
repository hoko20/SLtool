import Foundation
import CryptoKit

/// 共享文件模型。宿主浏览页和工具页都复用这一套，
/// 只是传进来的根目录不同，避免为同一段逻辑维护两份代码。
struct SLFileEntry: Identifiable, Hashable {
    let url: URL
    let isDirectory: Bool
    let size: Int64
    let modified: Date?
    /// POSIX 权限位（如 0o755）。与 isDirectory/size 来自同一次 stat，零额外 IO；
    /// 没有权限信息时为 nil，界面按「—」显示。
    let permissions: NSNumber?

    var id: String { url.path }
    var name: String { url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent }

    /// 八进制权限文本（0755），没有则为 nil。
    var permissionsText: String? {
        guard let permissions else { return nil }
        return String(format: "%03o", permissions.intValue)
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    /// 列表副标题：大小 + 修改时间（带年份）。
    /// 日期格式化器只建一次，滚动时不重复分配。
    private static let detailDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// 文件夹副标题标「文件夹」+ 权限，不显示大小（递归算大小会拖慢目录加载）；
    /// 文件副标题显示大小 + 权限。权限来自同一次 stat，零额外 IO。
    private var detailSizeText: String {
        if isDirectory {
            if let permissionsText {
                return "文件夹 · \(permissionsText)"
            }
            return "文件夹"
        }
        if let permissionsText {
            return "\(sizeText) · \(permissionsText)"
        }
        return sizeText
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
        // 不再读取 totalFileSizeKey，也不递归统计文件夹大小：跨 App 容器里
        // 递归枚举上千个子项会明显拖慢进目录的速度。文件夹大小改由长按信息面板查看。
        // 注意：URLResourceKey 没有 posixPermissionsKey，权限只能从 attributesOfItem 读。
        // 每个条目多一次 stat（微秒级），与递归枚举整个子树不是一个量级，不会卡。
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey,
                                      .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory,
                                                               includingPropertiesForKeys: keys,
                                                               options: options)
        let fm = FileManager.default
        return urls.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            return SLFileEntry(url: url,
                               isDirectory: values?.isDirectory ?? false,
                               size: Int64(values?.fileSize ?? 0),
                               modified: values?.contentModificationDate,
                               permissions: attributes?[.posixPermissions] as? NSNumber)
        }
    }

    /// 递归搜索，最多 500 条，避免在大目录里把手机搜卡。
    static func search(keyword: String, in root: URL) -> [SLFileEntry] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey,
                                      .contentModificationDateKey]
        guard let enumerator = fm.enumerator(at: root,
                                             includingPropertiesForKeys: keys,
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            return []
        }
        var result: [SLFileEntry] = []
        for case let url as URL in enumerator {
            if result.count >= 500 { break }
            guard url.lastPathComponent.localizedCaseInsensitiveContains(keyword) else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            result.append(SLFileEntry(url: url,
                                      isDirectory: values?.isDirectory ?? false,
                                      size: Int64(values?.fileSize ?? 0),
                                      modified: values?.contentModificationDate,
                                      permissions: attributes?[.posixPermissions] as? NSNumber))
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
