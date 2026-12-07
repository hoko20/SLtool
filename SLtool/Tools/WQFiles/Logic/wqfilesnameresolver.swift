import Foundation

/// Bundle ID / App Group ID → 真实应用显示名。
///
/// 原生层 `SLCrossAppAccess.localizedNameForBundleID` 已经按
/// 「本地缓存 → LaunchServices 数据库 → LSApplicationProxy → App 包 Info.plist」解析并缓存，
/// 这里只补两件事：
///   1. App Group（`group.com.foo.bar`）去掉前缀再查一次；
///   2. 再加一层轻量内存缓存，列表滚动时不再反复跨 Swift/ObjC 边界。
enum WQFilesDisplayName {
    private static let lock = NSLock()
    private static var cache: [String: String] = [:]
    private static let groupPrefix = "group."

    /// 解析失败时返回原始标识符，保证列表永远有可读文本。
    static func resolve(_ identifier: String) -> String {
        let id = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return "" }

        lock.lock()
        let hit = cache[id]
        lock.unlock()
        if let hit { return hit }

        let name = lookup(id)
        let result = name.isEmpty ? id : name
        if !name.isEmpty {
            lock.lock()
            cache[id] = name
            lock.unlock()
        }
        return result
    }

    /// 仅供 App Group / 插件容器取图标用；没有 group 前缀时就是原 ID。
    static func bundleID(for identifier: String) -> String {
        identifier.hasPrefix(groupPrefix)
            ? String(identifier.dropFirst(groupPrefix.count))
            : identifier
    }

    static func clearCache() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    private static func lookup(_ id: String) -> String {
        if let name = SLCrossAppAccess.localizedName(forBundleID: id),
           !name.isEmpty, name != id {
            return name
        }
        if id.hasPrefix(groupPrefix) {
            let appID = String(id.dropFirst(groupPrefix.count))
            if let name = SLCrossAppAccess.localizedName(forBundleID: appID),
               !name.isEmpty, name != appID {
                return name
            }
        }
        return ""
    }
}
