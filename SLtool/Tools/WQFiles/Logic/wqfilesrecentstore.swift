import Foundation

/// 工具自己的「最近打开」，只存绝对路径，不依赖宿主状态。
enum WQFilesRecentStore {
    private static let key = "wqfiles.recent.paths.v1"
    private static let limit = 5

    static var items: [WQFilesRecentItem] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([WQFilesRecentItem].self, from: data) else {
            return []
        }
        return list.sorted { $0.date > $1.date }
    }

    static func add(path: String, title: String) {
        let normalized = WQFilesSandboxService.normalizePath(path)
        var list = items.filter { $0.path != normalized }
        list.insert(WQFilesRecentItem(path: normalized,
                                      title: title,
                                      date: Date()),
                    at: 0)
        save(Array(list.prefix(limit)))
    }

    static func remove(_ item: WQFilesRecentItem) {
        save(items.filter { $0.path != item.path })
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    private static func save(_ list: [WQFilesRecentItem]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}
