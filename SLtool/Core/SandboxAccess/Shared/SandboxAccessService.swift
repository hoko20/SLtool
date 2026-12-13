import Foundation

/// 跨 App 沙盒访问的共享能力。
///
/// 宿主和任意工具（Hotdog、替换文件等）都复用这同一份实现：
/// 只依赖 `SLCrossAppAccess`，不读取宿主的 AppModel／ContainerManager，
/// 进程内只有一份扫描缓存与名称缓存，调用方再多也不会复制。
enum SandboxAccessService {
    /// 缓存失效时广播，所有订阅界面统一刷新，避免各页各自重复扫描。
    static let didResetNotification = Notification.Name("SLSandboxAccessDidReset")

    /// 一次进程内的扫描结果。返回首页、进缓存页都复用，避免反复触发容器枚举。
    private static var cachedApps: [SandboxApp]?
    /// 串行化完整扫描：原生层 `gScanning` 只是标记位，并发调用会互相覆盖
    /// 进度回调并做双倍全盘扫描。这里排队，后到者直接复用前者的缓存结果。
    private static let scanLock = NSRecursiveLock()

    /// `/var/...` 统一成 `/private/var/...`，避免 token 查询与 lstat 命中不同路径。
    static func normalizePath(_ raw: String) -> String {
        if raw == "/var" { return "/private/var" }
        if raw.hasPrefix("/var/") { return "/private" + raw }
        return raw
    }

    /// 当前沙盒 token 来源：hotd0g（不需要 App Group）。
    static var accessBackend: String { "hotd0g" }

    /// hotd0g 服务是否可用。
    static var hotdogAvailable: Bool { SLCrossAppAccess.hotdogAvailable() }
    /// hotd0g 一句话状态。
    static var hotdogStatus: String { SLCrossAppAccess.hotdogStatus() }
    /// 是否已有 FileProvider carrier（iOS 18/27 需要）。
    static var hotdogHasCarrier: Bool { SLCrossAppAccess.hotdogHasCarrier() }

    /// 探测 Siri Shortcuts 服务（阻塞数秒，调用方放后台线程）。
    static func probeHotdogService() -> (state: Int, seconds: TimeInterval, detail: String?) {
        var seconds: TimeInterval = 0
        var detail: NSString?
        let state = SLCrossAppAccess.probeHotdogService(&seconds, detail: &detail)
        return (state, seconds, detail as String?)
    }

    static func setHotdogCarrier(url: URL) -> Bool {
        SLCrossAppAccess.setHotdogCarrierURL(url)
    }

    static func resetHotdog() {
        SLCrossAppAccess.resetHotdog()
    }

    /// 扫描设备上已安装的 App。
    /// iOS 26 上 LaunchServices 列表接口不可用，必须走 HDAccess 的
    /// LaunchServices 数据库 / inode 扫描（首次较慢，之后增量）。
    ///
    /// 串行执行：同一时刻只允许一次完整扫描，后到的调用等待后直接拿到缓存，
    /// 既避免重复的全盘 inode 枚举（内存／CPU 双倍），也保证进度回调不串台。
    static func scanInstalledApps(refresh: Bool = false,
                                  progress: ((Double, Int, Int) -> Void)? = nil,
                                  onAppFound: ((SandboxApp, Int, Int) -> Void)? = nil) -> [SandboxApp] {
        scanLock.lock()
        defer { scanLock.unlock() }
        // 前一个调用刚扫完的缓存直接复用，不再触发第二次枚举。
        if !refresh, let cachedApps { return cachedApps }
        if refresh { SLCrossAppAccess.clearContainerRootCache() }
        let raw = SLCrossAppAccess.scanApplications(withRefresh: refresh,
                                                    progress: { fraction, found, total in
            progress?(fraction, Int(found), Int(total))
        }, onAppFound: { row, index, total in
            guard let app = app(from: row) else { return }
            onAppFound?(app, Int(index), Int(total))
        })
        let result: [SandboxApp] = raw.compactMap { app(from: $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        cachedApps = result
        return result
    }

    /// 原生扫描行 → Swift 模型；名称统一走解析器，缓存清理与首页显示一致。
    private static func app(from item: [String: Any]) -> SandboxApp? {
        guard let bundleID = item["bundleID"] as? String, !bundleID.isEmpty,
              bundleID != Bundle.main.bundleIdentifier else { return nil }
        let scannedName = (item["name"] as? String) ?? ""
        let name = scannedName.isEmpty || scannedName == bundleID
            ? SandboxDisplayName.resolve(bundleID)
            : scannedName
        let path = (item["dataPath"] as? String).map { normalizePath($0) }
        let system = (item["system"] as? NSNumber)?.boolValue ?? bundleID.hasPrefix("com.apple.")
        return SandboxApp(bundleID: bundleID,
                                 name: name,
                                 dataPath: path,
                                 isSystem: system)
    }

    /// 把原生层返回的容器行转成展示模型；名称解析统一走同一层缓存。
    private static func entry(from row: [String: String]) -> SandboxContainerEntry {
        let path = normalizePath(row["path"] ?? "")
        let identifier = row["identifier"] ?? ""
        let resolved = row["name"].flatMap { $0.isEmpty ? nil : $0 }
        return SandboxContainerEntry(path: path,
                                     identifier: identifier,
                                     name: resolved ?? SandboxDisplayName.resolve(identifier))
    }

    /// 所有系统容器入口的总表；原生层按父目录缓存，重复调用没有枚举开销。
    static func containerEntries() -> [SandboxContainerEntry] {
        systemRoots.flatMap { containers(under: $0.path) }
    }

    /// 某个系统容器父目录下的全部容器。
    static func containers(under parent: String) -> [SandboxContainerEntry] {
        SLCrossAppAccess.containersUnderRoot(normalizePath(parent))
            .map { entry(from: $0) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// 快速枚举同一父目录：不定位名称库，秒级返回（name 为空，显示名退回 identifier）。
    /// 列表页首屏先用它渲染，再在后台调用 `containers(under:)` 补中文名。
    ///
    /// 注意：这里绝不能复用 entry(from:)。后者在 name 为空时会同步调用
    /// SandboxDisplayName.resolve 逐个解析中文名——重置后名称缓存为空时，
    /// 几百个容器逐个解析又会卡住几秒，违背「秒出列表」的设计。
    /// 首屏只回填路径与标识符，名称交给阶段 2 的 containers(under:) 统一补。
    static func containersQuick(under parent: String) -> [SandboxContainerEntry] {
        SLCrossAppAccess.containersUnderRootQuick(normalizePath(parent))
            .map { row in
                SandboxContainerEntry(path: normalizePath(row["path"] ?? ""),
                                      identifier: row["identifier"] ?? "",
                                      name: row["name"] ?? "")
            }
    }

    /// 数据容器路径：先用枚举结果，缺失时向 containermanager 再查一次。
    static func dataPath(for app: SandboxApp) -> String? {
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

    /// 轻量检查：只读后端服务状态与 carrier，不枚举容器、不抽样授权。
    /// 首次进入沙盒页用它给出秒级结论；容器数量留到真正进容器列表时再数，
    /// 避免一次冷启动就在检查卡片上转圈等全盘扫描。
    static func quickHealth() -> SandboxHealth {
        if let reason = unavailableReason() {
            SandboxAccessLog.add("快速检查：hotd0g 不可用 · \(reason)")
            return SandboxHealth(level: .failed,
                                 title: "hotd0g 不可用",
                                 detail: reason,
                                 groupID: accessBackend,
                                 appCount: 0,
                                 opened: 0,
                                 sampled: 0)
        }
        let carrierHint = hotdogHasCarrier
            ? "carrier 已就绪，可以浏览其他 App 的容器。"
            : "还没设置 carrier。iOS 18 / 27 请到「hotd0g 本地设置」在「文件」App 选一个「我的 iPhone」下的文件夹。"
        SandboxAccessLog.add("快速检查：后端可用 · carrier=\(hotdogHasCarrier)")
        return SandboxHealth(level: hotdogHasCarrier ? .ok : .warning,
                             title: hotdogHasCarrier ? "访问已就绪" : "需要设置 carrier",
                             detail: "后端：hotd0g。\(carrierHint) 容器数量在进入列表时按需统计。",
                             groupID: accessBackend,
                             appCount: 0,
                             opened: 0,
                             sampled: 0)
    }

    /// 重置访问缓存；成功返回 nil，失败返回原因。
    @discardableResult
    static func resetAccessCache() -> String? {
        if SLCrossAppAccess.resetAccessCache() {
            scanLock.lock()
            cachedApps = nil
            scanLock.unlock()
            SandboxDisplayName.clearCache()
            SandboxAccessLog.add("重置访问缓存：成功")
            // 广播给所有订阅界面（首页、缓存页、容器列表），统一刷新，
            // 避免某页还拿着旧路径、另一个页却在重新扫描。
            NotificationCenter.default.post(name: didResetNotification, object: nil)
            return nil
        }
        let reason = SLCrossAppAccess.lastError() ?? "重置访问缓存失败"
        SandboxAccessLog.add("重置访问缓存：失败 · \(reason)")
        return reason
    }

    /// 首次进入的访问检查：抽样真实的 App 容器，能打开才算通过。
    /// token 来源为 hotd0g，不需要 App Group；只有 Siri Shortcuts 服务可用性是硬前提。
    static func healthCheck(using apps: [SandboxApp]? = nil, sampleLimit: Int = 8) -> SandboxHealth {
        if let reason = unavailableReason() {
            SandboxAccessLog.add("检查失败：\(reason)")
            return SandboxHealth(level: .failed,
                                 title: "hotd0g 不可用",
                                 detail: reason,
                                 groupID: accessBackend,
                                 appCount: 0,
                                 opened: 0,
                                 sampled: 0)
        }

        let list = apps ?? scanInstalledApps()
        let containers = list.compactMap { dataPath(for: $0) }.filter { !$0.isEmpty }
        guard !containers.isEmpty else {
            SandboxAccessLog.add("检查失败：没有可访问的 App 容器")
            let hint = hotdogHasCarrier
                ? "LaunchServices 与容器管理器都没有返回可访问的 App。可以点「重置访问缓存」后重新检查。"
                : "还没设置 FileProvider carrier。请到「hotd0g 本地设置」里在「文件」App 选一个「我的 iPhone」下的文件夹。"
            return SandboxHealth(level: .failed,
                                 title: "没有找到其他 App 的容器",
                                 detail: hint,
                                 groupID: accessBackend,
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
        SandboxAccessLog.add("检查：应用 \(list.count) 个 · 抽样 \(sample.count) · 成功 \(opened) · 后端=\(accessBackend)")

        if opened == 0 {
            return SandboxHealth(level: .failed,
                                 title: "访问检查失败",
                                 detail: "抽样的 \(sample.count) 个 App 容器全部打不开。\(hotdogStatus)。请到「hotd0g 本地设置」检查 carrier 与服务状态。",
                                 groupID: accessBackend,
                                 appCount: list.count,
                                 opened: opened,
                                 sampled: sample.count)
        }
        if opened * 2 < sample.count {
            return SandboxHealth(level: .warning,
                                 title: "访问部分可用",
                                 detail: "\(sample.count) 个抽样容器中只有 \(opened) 个能打开，部分 App 可能无法访问。",
                                 groupID: accessBackend,
                                 appCount: list.count,
                                 opened: opened,
                                 sampled: sample.count)
        }
        return SandboxHealth(level: .ok,
                             title: "访问检查通过",
                             detail: "共发现 \(list.count) 个 App，抽样 \(sample.count) 个容器中 \(opened) 个可读写。后端：hotd0g。",
                             groupID: accessBackend,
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

    /// hotd0g 只能到 /private/var/mobile 及其 Containers/Media/Library。
    /// 应用包（Bundle/Application）与系统数据（Data/System）不在其覆盖范围内，
    /// 故不再列出——避免点了却拿不到 token 的假入口。
    static var systemRoots: [SandboxSystemRoot] {
        [
            SandboxSystemRoot(title: "应用数据",
                              subtitle: "Containers/Data/Application",
                              path: "/private/var/mobile/Containers/Data/Application",
                              icon: "square.grid.2x2"),
            SandboxSystemRoot(title: "App Groups",
                              subtitle: "Shared/AppGroup",
                              path: "/private/var/mobile/Containers/Shared/AppGroup",
                              icon: "square.stack.3d.up"),
            SandboxSystemRoot(title: "插件数据",
                              subtitle: "Data/PluginKitPlugin",
                              path: "/private/var/mobile/Containers/Data/PluginKitPlugin",
                              icon: "puzzlepiece.extension"),
            SandboxSystemRoot(title: "内部守护进程",
                              subtitle: "Data/InternalDaemon",
                              path: "/private/var/mobile/Containers/Data/InternalDaemon",
                              icon: "gearshape.2")
        ]
    }
}
