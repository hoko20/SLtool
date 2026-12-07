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

/// 最近打开的沙盒位置。
struct WQFilesRecentItem: Codable, Identifiable, Hashable {
    let path: String
    var title: String
    var date: Date

    var id: String { path }
}
