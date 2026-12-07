import Foundation

/// 设备上的一个沙盒 App。
struct WQFilesSandboxApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    /// 数据容器路径；枚举时没拿到时为 nil，打开时再查一次。
    let dataPath: String?
    let isSystem: Bool

    var id: String { bundleID }
}

/// 系统容器入口。
struct WQFilesSystemRoot: Identifiable, Hashable {
    let title: String
    let subtitle: String
    let path: String
    let icon: String

    var id: String { path }
}

/// container manager 直接返回的容器（路径 + 标识符）。
/// iOS 26 无法授权系统容器父目录，只能靠这份列表逐个进入。
struct WQFilesContainerEntry: Identifiable, Hashable {
    let path: String
    /// 容器管理器返回的标识符（Bundle ID 或 group ID），用于申请权限。
    let identifier: String
    /// 解析后的真实应用名，解析失败时为空。
    let name: String

    var id: String { path }

    var displayName: String {
        if !name.isEmpty { return name }
        if !identifier.isEmpty { return identifier }
        return (path as NSString).lastPathComponent
    }

    /// 系统 App / 系统 App Group 归到「系统」，其余算第三方。
    var isSystemApp: Bool {
        identifier.hasPrefix("com.apple.") || identifier.hasPrefix("group.com.apple.")
    }
}

/// 最近打开的沙盒位置。
struct WQFilesRecentItem: Codable, Identifiable, Hashable {
    let path: String
    var title: String
    var date: Date

    var id: String { path }
}

/// 收藏的目录。
struct WQFilesFavorite: Codable, Identifiable, Hashable {
    let path: String
    var title: String

    var id: String { path }
}

/// 首次进入的访问检查结果。
struct WQFilesHealth: Equatable {
    enum Level {
        case checking, ok, warning, failed
    }

    var level: Level
    var title: String
    var detail: String
    var groupID: String?
    var appCount: Int
    var opened: Int
    var sampled: Int

    static var checking: WQFilesHealth {
        WQFilesHealth(level: .checking,
                      title: "正在检查访问…",
                      detail: "",
                      groupID: nil,
                      appCount: 0,
                      opened: 0,
                      sampled: 0)
    }
}

/// 缓存清理里的一条（一个 App 的 Library/Caches + tmp）。
struct WQFilesCacheItem: Identifiable, Hashable {
    let bundleID: String
    let name: String
    let containerPath: String
    let cacheBytes: Int64
    let tempBytes: Int64
    /// 扫描时的容器身份，清理前重新核对，避免卸载重装后误删。
    let containerDevice: UInt64
    let containerInode: UInt64

    var id: String { containerPath }
    var totalBytes: Int64 { cacheBytes + tempBytes }
}
