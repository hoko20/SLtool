import Foundation

/// 共享沙盒能力的公共数据模型。
/// 只放「扫描 / 容器 / 授权」这类任何工具都能复用的结构；
/// WQFiles 工具私有的收藏、最近打开、缓存清理项放在 Tools/WQFiles/Models。

/// 设备上的一个沙盒 App。
struct SandboxApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    /// 数据容器路径；枚举时没拿到时为 nil，打开时再查一次。
    let dataPath: String?
    let isSystem: Bool

    var id: String { bundleID }
}

/// 系统容器入口。
struct SandboxSystemRoot: Identifiable, Hashable {
    let title: String
    let subtitle: String
    let path: String
    let icon: String

    var id: String { path }
}

/// container manager 直接返回的容器（路径 + 标识符）。
/// iOS 26 无法授权系统容器父目录，只能靠这份列表逐个进入。
struct SandboxContainerEntry: Identifiable, Hashable {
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

/// 首次进入的访问检查结果。
struct SandboxHealth: Equatable {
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

    static var checking: SandboxHealth {
        SandboxHealth(level: .checking,
                      title: "正在检查访问…",
                      detail: "",
                      groupID: nil,
                      appCount: 0,
                      opened: 0,
                      sampled: 0)
    }
}
