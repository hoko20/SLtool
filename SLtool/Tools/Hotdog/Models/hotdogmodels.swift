import Foundation

/// Hotdog 工具私有的数据模型。
/// 扫描 / 容器 / 授权等共享结构在 Core/SandboxAccess/Shared/SandboxModels.swift。

/// 最近打开的沙盒位置。
struct HotdogRecentItem: Codable, Identifiable, Hashable {
    let path: String
    var title: String
    var date: Date

    var id: String { path }
}

/// 收藏的目录。
struct HotdogFavorite: Codable, Identifiable, Hashable {
    let path: String
    var title: String

    var id: String { path }
}

/// 缓存清理里的一条（一个 App 的 Library/Caches + tmp）。
struct HotdogCacheItem: Identifiable, Hashable {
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
