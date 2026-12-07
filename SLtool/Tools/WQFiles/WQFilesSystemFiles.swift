import Foundation

/// 一个可浏览的沙盒 App。
/// 来源有两类：LaunchServices 枚举到的设备 App，以及 SLtool 自己的容器应用。
struct WQFilesSandboxApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    let dataPath: String?
    let isSystem: Bool

    var id: String { bundleID }
}

/// WQFiles 工具的业务逻辑：
/// 枚举 App、解析数据容器、申请 sandbox 权限。
/// 真正的文件读写全部复用 Core/FileKit 的 SLFileBrowserView。
enum WQFilesSystemFiles {
    /// `/var/...` 统一成 `/private/var/...`，避免 token 查询与 lstat 命中不同路径。
    static func normalizePath(_ raw: String) -> String {
        if raw.hasPrefix("/var/") { return "/private" + raw }
        return raw
    }

    /// 设备上已安装的 App（LaunchServices）。取不到时返回空数组。
    static func scanInstalledApps() -> [WQFilesSandboxApp] {
        let selfBundle = Bundle.main.bundleIdentifier
        let items = SLCrossAppAccess.installedApplications()
        return items.compactMap { item in
            guard let bundleID = item["bundleID"] as? String, !bundleID.isEmpty else { return nil }
            // 工具是读其他 App 的沙盒，不把宿主自己列进来。
            if bundleID == selfBundle { return nil }
            let name = (item["name"] as? String) ?? bundleID
            let rawPath = item["dataPath"] as? String
            let path = rawPath.flatMap { $0.isEmpty ? nil : normalizePath($0) }
            let system = (item["system"] as? NSNumber)?.boolValue ?? bundleID.hasPrefix("com.apple.")
            return WQFilesSandboxApp(bundleID: bundleID,
                                     name: name,
                                     dataPath: path,
                                     isSystem: system)
        }
    }

    /// 取数据容器路径：优先用枚举时拿到的，失败再向 containermanager 查一次。
    static func dataPath(for app: WQFilesSandboxApp) -> String? {
        if let path = app.dataPath, !path.isEmpty { return path }
        guard let raw = SLCrossAppAccess.dataContainerPath(forBundleID: app.bundleID) else { return nil }
        return normalizePath(raw)
    }

    /// 申请访问权限。生效后 NSFileManager 可直接读写该路径。
    static func grant(_ path: String) -> Bool {
        SLCrossAppAccess.grantAccess(toPath: path)
    }

    static func lastError() -> String? {
        SLCrossAppAccess.lastError()
    }

    static func unavailableReason() -> String? {
        SLCrossAppAccess.unavailableReason()
    }

    /// 可尝试浏览的系统容器根。每项都先 grant 再打开，失败会显示真实原因。
    static let systemRoots: [WQFilesSystemRoot] = [
        WQFilesSystemRoot(title: "App Group",
                          path: "/private/var/mobile/Containers/Shared/AppGroup",
                          icon: "square.stack.3d.up.fill"),
        WQFilesSystemRoot(title: "应用数据",
                          path: "/private/var/mobile/Containers/Data/Application",
                          icon: "internaldrive.fill"),
        WQFilesSystemRoot(title: "应用包",
                          path: "/private/var/mobile/Containers/Bundle/Application",
                          icon: "shippingbox.fill")
    ]
}

/// 系统容器入口。
struct WQFilesSystemRoot: Identifiable {
    let title: String
    let path: String
    let icon: String

    var id: String { path }
}
