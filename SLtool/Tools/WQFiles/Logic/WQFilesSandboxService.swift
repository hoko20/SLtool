import Foundation

/// 工具自己的沙盒访问逻辑。
///
/// 只依赖 `SLCrossAppAccess` 和共享文件能力，不读取宿主的 AppModel、
/// ContainerManager 或任何 SLtool 自己的目录，保证工具之间互不干扰。
enum WQFilesSandboxService {
    /// `/var/...` 统一成 `/private/var/...`，避免 token 查询与 lstat 命中不同路径。
    static func normalizePath(_ raw: String) -> String {
        if raw.hasPrefix("/var/") { return "/private" + raw }
        return raw
    }

    /// 设备上已安装的 App（LaunchServices）。取不到时返回空数组。
    static func scanInstalledApps() -> [WQFilesSandboxApp] {
        let selfBundle = Bundle.main.bundleIdentifier
        return SLCrossAppAccess.installedApplications().compactMap { item in
            guard let bundleID = item["bundleID"] as? String, !bundleID.isEmpty else { return nil }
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

    /// 数据容器路径：先用枚举结果，缺失时向 containermanager 再查一次。
    static func dataPath(for app: WQFilesSandboxApp) -> String? {
        if let path = app.dataPath, !path.isEmpty { return path }
        guard let raw = SLCrossAppAccess.dataContainerPath(forBundleID: app.bundleID) else { return nil }
        return normalizePath(raw)
    }

    /// 申请 sandbox token；成功后 NSFileManager 可直接读写该路径。
    static func grant(_ path: String) -> Bool {
        SLCrossAppAccess.grantAccess(toPath: path)
    }

    static func lastError() -> String? {
        SLCrossAppAccess.lastError()
    }

    static func unavailableReason() -> String? {
        SLCrossAppAccess.unavailableReason()
    }

    /// WQFiles 同款系统容器入口。System Data 只在 iOS 27 上可达。
    static var systemRoots: [WQFilesSystemRoot] {
        var roots: [WQFilesSystemRoot] = [
            WQFilesSystemRoot(title: "应用数据",
                              subtitle: "Containers/Data/Application",
                              path: "/private/var/mobile/Containers/Data/Application",
                              icon: "square.grid.2x2"),
            WQFilesSystemRoot(title: "App Groups",
                              subtitle: "Shared/AppGroup",
                              path: "/private/var/mobile/Containers/Shared/AppGroup",
                              icon: "square.stack.3d.up"),
            WQFilesSystemRoot(title: "插件数据",
                              subtitle: "Data/PluginKitPlugin",
                              path: "/private/var/mobile/Containers/Data/PluginKitPlugin",
                              icon: "puzzlepiece.extension"),
            WQFilesSystemRoot(title: "内部守护进程",
                              subtitle: "Data/InternalDaemon",
                              path: "/private/var/mobile/Containers/Data/InternalDaemon",
                              icon: "gearshape.2"),
            WQFilesSystemRoot(title: "应用包",
                              subtitle: "Bundle/Application",
                              path: "/private/var/containers/Bundle/Application",
                              icon: "app.badge")
        ]
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            roots.append(WQFilesSystemRoot(title: "系统数据",
                                           subtitle: "Containers/Data/System",
                                           path: "/private/var/containers/Data/System",
                                           icon: "cpu"))
        }
        return roots
    }
}
