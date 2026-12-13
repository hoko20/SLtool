import Foundation

/// 工具自己的收藏夹：只收藏目录路径，不依赖宿主状态。
enum HotdogFavoriteStore {
    private static let key = "hotdog.favorites.v1"
    private static let limit = 24

    static var items: [HotdogFavorite] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([HotdogFavorite].self, from: data) else {
            return []
        }
        return list
    }

    static func contains(_ path: String) -> Bool {
        let normalized = SandboxAccessService.normalizePath(path)
        return items.contains { $0.path == normalized }
    }

    /// 已收藏则取消，否则加入；返回操作后是否仍为收藏状态。
    @discardableResult
    static func toggle(path: String, title: String) -> Bool {
        let normalized = SandboxAccessService.normalizePath(path)
        var list = items.filter { $0.path != normalized }
        if list.count != items.count {
            save(list)
            return false
        }
        list.insert(HotdogFavorite(path: normalized,
                                    title: title.isEmpty ? (normalized as NSString).lastPathComponent : title),
                    at: 0)
        save(Array(list.prefix(limit)))
        return true
    }

    static func remove(_ item: HotdogFavorite) {
        save(items.filter { $0.path != item.path })
    }

    /// 只改收藏记录的显示名，路径与磁盘上的文件 / 文件夹都不动。
    @discardableResult
    static func rename(path: String, to title: String) -> Bool {
        let normalized = SandboxAccessService.normalizePath(path)
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        var list = items
        guard let index = list.firstIndex(where: { $0.path == normalized }) else { return false }
        list[index].title = name
        save(list)
        return true
    }

    private static func save(_ list: [HotdogFavorite]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
