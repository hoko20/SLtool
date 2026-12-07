import Foundation

/// 工具自己的沙盒访问逻辑。
///
/// 只依赖 `SLCrossAppAccess` 和共享文件能力，不读取宿主的 AppModel、
/// ContainerManager 或任何 SLtool 自己的目录，保证工具之间互不干扰。
enum WQFilesSandboxService {
    /// `/var/...` 统一成 `/private/var/...`，避免 token 查询与 lstat 命中不同路径。
    static func normalizePath(_ raw: String) -> String {
        if raw == "/var" { return "/private/var" }
        if raw.hasPrefix("/var/") { return "/private" + raw }
        return raw
    }

    static var groupIdentifier: String? {
        SLCrossAppAccess.appGroupIdentifier()
    }

    /// 设备上已安装的 App。优先 LaunchServices，取不到时扫描容器目录兜底。
    static func scanInstalledApps() -> [WQFilesSandboxApp] {
        let selfBundle = Bundle.main.bundleIdentifier
        let installed = SLCrossAppAccess.installedApplications().compactMap { item -> WQFilesSandboxApp? in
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
        if !installed.isEmpty { return installed }
        return scanContainerDirectories(excluding: selfBundle)
    }

    /// LaunchServices 不可用时的兜底：授权根目录后逐个读取容器元数据。
    private static func scanContainerDirectories(excluding selfBundle: String?) -> [WQFilesSandboxApp] {
        let root = "/private/var/mobile/Containers/Data/Application"
        guard grant(root),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root) else {
            return []
        }
        var list: [WQFilesSandboxApp] = []
        list.reserveCapacity(names.count)
        for name in names {
            autoreleasepool {
                let path = root + "/" + name
                guard let bundleID = bundleIdentifier(inContainer: path), bundleID != selfBundle else { return }
                list.append(WQFilesSandboxApp(bundleID: bundleID,
                                              name: bundleID,
                                              dataPath: path,
                                              isSystem: bundleID.hasPrefix("com.apple.")))
            }
        }
        return list
    }

    /// 容器里的元数据 plist 记录着真实 Bundle ID。
    private static func bundleIdentifier(inContainer path: String) -> String? {
        let metadata = path + "/.com.apple.mobile_container_manager.metadata.plist"
        guard let data = FileManager.default.contents(atPath: metadata),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return plist["MCMMetadataIdentifier"] as? String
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

    /// 重置访问缓存；成功返回 nil，失败返回原因。
    @discardableResult
    static func resetAccessCache() -> String? {
        if SLCrossAppAccess.resetAccessCache() { return nil }
        return SLCrossAppAccess.lastError() ?? "重置访问缓存失败"
    }

    /// 首次进入的访问检查：抽样真实的 App 容器，能打开才算通过。
    static func healthCheck(using apps: [WQFilesSandboxApp]? = nil, sampleLimit: Int = 8) -> WQFilesHealth {
        let group = groupIdentifier
        guard let group else {
            return WQFilesHealth(level: .failed,
                                 title: "缺少 App Group",
                                 detail: "当前签名没有 App Group。请用 SideStore / AltStore 等保留 App Group 的工具安装 SLtool。",
                                 groupID: nil,
                                 appCount: 0,
                                 opened: 0,
                                 sampled: 0)
        }
        if let reason = unavailableReason() {
            return WQFilesHealth(level: .failed,
                                 title: "访问检查失败",
                                 detail: reason,
                                 groupID: group,
                                 appCount: 0,
                                 opened: 0,
                                 sampled: 0)
        }

        let list = apps ?? scanInstalledApps()
        let containers = list.compactMap { dataPath(for: $0) }.filter { !$0.isEmpty }
        guard !containers.isEmpty else {
            return WQFilesHealth(level: .failed,
                                 title: "没有找到其他 App 的容器",
                                 detail: "LaunchServices 与容器目录都没有返回可访问的 App。可以点「重置访问缓存」后重新检查。",
                                 groupID: group,
                                 appCount: list.count,
                                 opened: 0,
                                 sampled: 0)
        }

        let sample = samplePaths(containers, limit: sampleLimit)
        var opened = 0
        for path in sample {
            guard grant(path) else { continue }
            if (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil {
                opened += 1
            }
        }

        if opened == 0 {
            return WQFilesHealth(level: .failed,
                                 title: "访问检查失败",
                                 detail: "抽样的 \(sample.count) 个 App 容器全部打不开。请先点「重置访问缓存」重试；如果仍然失败，确认签名保留了 App Group。",
                                 groupID: group,
                                 appCount: list.count,
                                 opened: opened,
                                 sampled: sample.count)
        }
        if opened * 2 < sample.count {
            return WQFilesHealth(level: .warning,
                                 title: "访问部分可用",
                                 detail: "\(sample.count) 个抽样容器中只有 \(opened) 个能打开，部分 App 可能无法访问。",
                                 groupID: group,
                                 appCount: list.count,
                                 opened: opened,
                                 sampled: sample.count)
        }
        return WQFilesHealth(level: .ok,
                             title: "访问检查通过",
                             detail: "共发现 \(list.count) 个 App，抽样 \(sample.count) 个容器中 \(opened) 个可读写。",
                             groupID: group,
                             appCount: list.count,
                             opened: opened,
                             sampled: sample.count)
    }

    /// 均匀抽样，避免每次都只测前几个容器。
    private static func samplePaths(_ paths: [String], limit: Int) -> [String] {
        guard paths.count > limit, limit > 0 else { return paths }
        var picked: [String] = []
        picked.reserveCapacity(limit)
        for index in 0..<limit {
            picked.append(paths[index * paths.count / limit])
        }
        return picked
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
