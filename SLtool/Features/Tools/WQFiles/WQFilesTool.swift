import Foundation

/// WQFiles 工具的全部自有数据都放在 Documents/Tools/WQFiles，
/// 不往宿主 Documents 根目录扔东西，避免和 Apps、Tweaks、日志混在一起。
enum WQFilesTool {
    static var root: URL {
        AppPaths.documents.appendingPathComponent("Tools/WQFiles", isDirectory: true)
    }

    /// 删除不是直接抹掉，先移到回收站；超过 7 天再自动清理。
    static var trash: URL { root.appendingPathComponent(".trash", isDirectory: true) }

    static func prepare() {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? fm.createDirectory(at: trash, withIntermediateDirectories: true)
        purgeTrash()
    }

    /// 回收站只保留 7 天，避免「可恢复」变成永久占空间。
    static func purgeTrash() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        guard let items = try? fm.contentsOfDirectory(at: trash,
                                                      includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for item in items {
            let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if date < cutoff { try? fm.removeItem(at: item) }
        }
    }

    // MARK: - 最近 / 收藏（按相对路径存，宿主容器 UUID 变了也不会失效）

    private static let recentKey = "wqfiles.recent"
    private static let favoriteKey = "wqfiles.favorites"

    static func relativePath(_ url: URL) -> String {
        let rootPath = root.path
        guard url.path.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(url.path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func absoluteURL(for relative: String) -> URL {
        relative.isEmpty ? root : root.appendingPathComponent(relative)
    }

    static var recents: [String] {
        UserDefaults.standard.stringArray(forKey: recentKey) ?? []
    }

    static func addRecent(_ url: URL) {
        let value = relativePath(url)
        guard !value.isEmpty else { return }
        var list = recents.filter { $0 != value }
        list.insert(value, at: 0)
        UserDefaults.standard.set(Array(list.prefix(12)), forKey: recentKey)
    }

    static var favorites: [String] {
        UserDefaults.standard.stringArray(forKey: favoriteKey) ?? []
    }

    static func isFavorite(_ url: URL) -> Bool {
        favorites.contains(relativePath(url))
    }

    static func toggleFavorite(_ url: URL) {
        let value = relativePath(url)
        guard !value.isEmpty else { return }
        var list = favorites
        if let index = list.firstIndex(of: value) {
            list.remove(at: index)
        } else {
            list.append(value)
        }
        UserDefaults.standard.set(list, forKey: favoriteKey)
    }

    /// 总大小与文件数，用于首页概览；在后台线程算，避免大目录卡主界面。
    static func statistics() -> (size: Int64, files: Int, folders: Int) {
        let fm = FileManager.default
        var size: Int64 = 0
        var files = 0
        var folders = 0
        guard let enumerator = fm.enumerator(at: root,
                                             includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                             options: [.skipsHiddenFiles]) else {
            return (0, 0, 0)
        }
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                folders += 1
            } else {
                files += 1
                size += Int64(values?.fileSize ?? 0)
            }
        }
        return (size, files, folders)
    }
}
