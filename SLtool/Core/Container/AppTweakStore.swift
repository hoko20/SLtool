import Foundation

/// 按 App 粒度管理哪些模块（dylib / framework）生效。
///
/// LiveContainer 原版的 TweakLoader 支持两级插件源：
///   1. 全局目录 `~/Documents/Tweaks/` 下所有模块，对所有 guest 生效；
///   2. `LCAppInfo.plist` 里的 `LCTweakFolder`，指向 Tweaks 下的一个子文件夹，
///      该子文件夹里的模块只对**这个 App** 生效（TweakLoader.m 递归加载）。
///
/// SLtool 复用第 2 条：每个容器 App 在 `Tweaks/ByApp/<app.folder>/` 有专属目录，
/// 里面放指向全局模块库 `Tweaks/` 的**符号链接**（不复制，避免重复占空间）。
/// 勾选模块 =建链接，取消 =删链接；再把相对路径 `ByApp/<folder>` 写进
/// 该 App 的 `LCAppInfo.plist`，guest 启动时 TweakLoader 自动加载。
///
/// 只有**自定义文件夹里**的模块才能按 App 勾选。根目录模块是全局插件，
/// TweakLoader 每次启动都会加载，给它建 App 链接只会让同一个插件被注入两次，
/// 而且界面开关也关不掉它（见 `set` 与 `pruneGlobalAppLinks`）。
///
/// 模块标识用「相对 Tweaks 的路径」（如 `游戏/FLEX.dylib`）。专属目录按同样的
/// 目录结构镜像存放链接，因此文件名里的 `__` 不会被误当成路径分隔符，
/// 根目录的 `A__B.dylib` 与文件夹 `A` 里的 `B.dylib` 也互不干扰。
enum AppTweakStore {
    private static let globalRoot = AppPaths.documents
        .appendingPathComponent("Tweaks", isDirectory: true)
    private static let byAppRoot = globalRoot
        .appendingPathComponent("ByApp", isDirectory: true)

    /// 文件夹开关的"意愿"。LiveContainer 本身没有文件夹开关，只有逐个插件勾选；
    /// 空文件夹没有任何插件可改状态，之前关一下就报「文件夹里没有插件」，
    /// 之后再往这个文件夹导入插件，开关状态又全丢了。
    /// 这里单独记一份意愿：空文件夹照样能开关，导入后由 applyFolderPreferences 兑现。
    /// 放在 support 而不是 Tweaks 目录，避免被 TweakLoader 当成可加载项扫到。
    private struct FolderPreference: Codable {
        var global: [String: Bool] = [:]
        var perApp: [String: [String: Bool]] = [:]
    }
    private static let preferenceURL = AppPaths.support
        .appendingPathComponent("TweakFolderSettings.json", isDirectory: false)

    private static func readPreferences() -> FolderPreference {
        guard let data = try? Data(contentsOf: preferenceURL),
              let value = try? JSONDecoder().decode(FolderPreference.self, from: data) else {
            return FolderPreference()
        }
        return value
    }

    private static func writePreferences(_ value: FolderPreference) {
        try? FileManager.default.createDirectory(at: preferenceURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: preferenceURL, options: .atomic)
    }

    /// 改写单个文件夹的开关意愿，返回改完后的整份数据
    private static func updatePreference(_ body: (inout FolderPreference) -> Void) -> FolderPreference {
        var value = readPreferences()
        body(&value)
        writePreferences(value)
        return value
    }

    /// 旧版本的链接名（把 "/" 换成 "__"）。仅用于迁移旧链接与清理遗留。
    private static func legacyLinkName(for module: String) -> String {
        module.replacingOccurrences(of: "/", with: "__")
    }

    /// 递归遍历目录里的符号链接。链接本身不跟进去（framework 目录也是链接），
    /// 普通子目录继续下钻。
    private static func forEachLink(in dir: URL, _ body: (URL, URL) -> Void) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dir,
                                                       includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return }
        for entry in entries {
            let isLink = (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false
            if isLink {
                guard let dest = try? fm.destinationOfSymbolicLink(atPath: entry.path) else { continue }
                body(entry, URL(fileURLWithPath: dest))
            } else {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &isDir), isDir.boolValue else { continue }
                forEachLink(in: entry, body)
            }
        }
    }

    /// 把旧版扁平链接（A__B.dylib）就地改成镜像目录结构（A/B.dylib）。
    /// 不迁移会出现新旧两份链接指向同一模块，TweakLoader 会加载两次。
    private static func migrateLegacyLinks(in appDir: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.contains("__"),
                  let dest = try? fm.destinationOfSymbolicLink(atPath: entry.path) else { continue }
            let resolved = URL(fileURLWithPath: dest).resolvingSymlinksInPath().path
            guard let identity = relativeModulePath(ofResolvedPath: resolved),
                  identity.contains("/") else {
                // 根目录模块的旧链接：全局已加载，留着只会重复注入
                try? fm.removeItem(at: entry)
                continue
            }
            let target = appDir.appendingPathComponent(identity)
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: target.path) {
                try? fm.createSymbolicLink(at: target, withDestinationURL: URL(fileURLWithPath: dest))
            }
            try? fm.removeItem(at: entry)
        }
    }

    /// 这个 App 专属的插件目录名（相对全局 Tweaks，供 LCTweakFolder 用）
    private static func folderName(for app: ContainerApp) -> String {
        "ByApp/\(app.folder)"
    }

    private static func directory(for app: ContainerApp) -> URL {
        byAppRoot.appendingPathComponent(app.folder, isDirectory: true)
    }

    private static func appBundle(for app: ContainerApp) -> URL? {
        let appDir = AppPaths.container.appendingPathComponent(app.folder, isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil)) ?? []
        return contents.first(where: { $0.pathExtension == "app" })
    }

    /// 无插件启动：只写一个 plist 标记，TweakLoader 在加载任何 dylib 之前读取它。
    /// 不删用户的勾选，关掉开关后原来的插件组合原样恢复。
    static func isNoTweaks(for app: ContainerApp) -> Bool {
        guard let plist = appBundle(for: app)?.appendingPathComponent("LCAppInfo.plist"),
              let dict = NSDictionary(contentsOf: plist) as? [String: Any] else { return false }
        return dict["SLToolDisableTweaks"] as? Bool == true
    }

    @discardableResult
    static func setNoTweaks(_ enabled: Bool, for app: ContainerApp) -> Bool {
        guard let plist = appBundle(for: app)?.appendingPathComponent("LCAppInfo.plist") else { return false }
        var info = (NSDictionary(contentsOf: plist) as? [String: Any]) ?? [:]
        if enabled {
            info["SLToolDisableTweaks"] = true
        } else {
            info.removeValue(forKey: "SLToolDisableTweaks")
        }
        let ok = (info as NSDictionary).write(to: plist, atomically: true)
        if ok {
            LogStore.shared.info("\(app.name) 无插件启动：\(enabled ? "开" : "关")")
        }
        return ok
    }

    // MARK: - 兼容性（对齐 LiveContainer）

    /// 是否让 guest 的 Info.plist 使用宿主 bundle id。
    ///
    /// LiveContainer 的 `doUseLCBundleId`：部分 App 会拿 CFBundleIdentifier 去系统
    /// 服务注册（通知、钥匙串、URL scheme、IDFV 等），同一 bundle id 的两份副本
    /// 会互相顶掉。打开后把 guest 的 CFBundleIdentifier 改成宿主 id，原 id 存进
    /// LCAppInfo 的 LCOrignalBundleIdentifier；LCBootstrap 会用原 id 作为 guest id，
    /// 所以应用自己看到的身份不变，系统服务看到的是宿主身份。
    static func usesLCBundleId(for app: ContainerApp) -> Bool {
        guard let bundle = appBundle(for: app),
              let dict = NSDictionary(contentsOf: bundle.appendingPathComponent("LCAppInfo.plist")) as? [String: Any] else {
            return false
        }
        return dict["doUseLCBundleId"] as? Bool == true
    }

    @discardableResult
    static func setUseLCBundleId(_ enabled: Bool, for app: ContainerApp) -> Bool {
        guard let bundle = appBundle(for: app) else { return false }
        let infoURL = bundle.appendingPathComponent("Info.plist")
        let appInfoURL = bundle.appendingPathComponent("LCAppInfo.plist")

        guard var infoPlist = NSDictionary(contentsOf: infoURL) as? [String: Any],
              var appInfo = NSDictionary(contentsOf: appInfoURL) as? [String: Any] else {
            return false
        }

        if enabled {
            // 只在第一次打开时记录原始 id，避免反复切换把原 id 覆盖成宿主 id
            if appInfo["LCOrignalBundleIdentifier"] == nil {
                appInfo["LCOrignalBundleIdentifier"] = infoPlist["CFBundleIdentifier"]
            }
            if let hostID = Bundle.main.bundleIdentifier {
                infoPlist["CFBundleIdentifier"] = hostID
            }
            appInfo["doUseLCBundleId"] = true
        } else {
            if let original = appInfo["LCOrignalBundleIdentifier"] as? String {
                infoPlist["CFBundleIdentifier"] = original
            }
            appInfo.removeValue(forKey: "LCOrignalBundleIdentifier")
            appInfo["doUseLCBundleId"] = false
        }

        // Info.plist 可能是二进制格式，必须用 PropertyListSerialization 原样写回，
        // 直接 NSDictionary.write 会改成 XML 并可能丢掉平台相关字段。
        let infoData = try? PropertyListSerialization.data(fromPropertyList: infoPlist,
                                                           format: .binary,
                                                           options: 0)
        let appInfoData = try? PropertyListSerialization.data(fromPropertyList: appInfo,
                                                              format: .binary,
                                                              options: 0)
        guard let infoData, let appInfoData,
              (try? infoData.write(to: infoURL, options: .atomic)) != nil,
              (try? appInfoData.write(to: appInfoURL, options: .atomic)) != nil else {
            return false
        }
        LogStore.shared.info("\(app.name) 使用宿主 Bundle ID：\(enabled ? "开" : "关")")
        return true
    }

    // MARK: - 运行兼容性（LCAppInfo.plist）

    private static func readAppInfo(for app: ContainerApp) -> [String: Any] {
        guard let plist = appBundle(for: app)?.appendingPathComponent("LCAppInfo.plist"),
              let dict = NSDictionary(contentsOf: plist) as? [String: Any] else { return [:] }
        return dict
    }

    /// 改一个 LCAppInfo 键。guest 启动时从同一份 plist 读取这些开关。
    @discardableResult
    private static func updateAppInfo(for app: ContainerApp,
                                      _ body: (inout [String: Any]) -> Void) -> Bool {
        guard let plist = appBundle(for: app)?.appendingPathComponent("LCAppInfo.plist") else { return false }
        var info = (NSDictionary(contentsOf: plist) as? [String: Any]) ?? [:]
        body(&info)
        // 按二进制写回，避免 plist 格式在每次开关时来回变化
        guard let data = try? PropertyListSerialization.data(fromPropertyList: info,
                                                             format: .binary,
                                                             options: 0),
              (try? data.write(to: plist, options: .atomic)) != nil else { return false }
        return true
    }

    /// 修复文件选择器（对应 LiveContainer 的 fixFilePickerNew）
    static func fixesFilePicker(for app: ContainerApp) -> Bool {
        readAppInfo(for: app)["fixFilePickerNew"] as? Bool == true
    }

    @discardableResult
    static func setFixFilePicker(_ enabled: Bool, for app: ContainerApp) -> Bool {
        let ok = updateAppInfo(for: app) { info in
            if enabled {
                info["fixFilePickerNew"] = true
            } else {
                info.removeValue(forKey: "fixFilePickerNew")
            }
        }
        if ok { LogStore.shared.info("\(app.name) 修复文件选择器：\(enabled ? "开" : "关")") }
        return ok
    }

    /// 修复本地通知（对应 LiveContainer 的 fixLocalNotification）
    static func fixesLocalNotification(for app: ContainerApp) -> Bool {
        readAppInfo(for: app)["fixLocalNotification"] as? Bool == true
    }

    @discardableResult
    static func setFixLocalNotification(_ enabled: Bool, for app: ContainerApp) -> Bool {
        let ok = updateAppInfo(for: app) { info in
            if enabled {
                info["fixLocalNotification"] = true
            } else {
                info.removeValue(forKey: "fixLocalNotification")
            }
        }
        if ok { LogStore.shared.info("\(app.name) 修复本地通知：\(enabled ? "开" : "关")") }
        return ok
    }

    /// 应用专属语言；nil = 跟随系统
    static func selectedLanguage(for app: ContainerApp) -> String? {
        guard let code = readAppInfo(for: app)["LCSelectedLanguage"] as? String,
              !code.isEmpty else { return nil }
        return code
    }

    @discardableResult
    static func setSelectedLanguage(_ code: String?, for app: ContainerApp) -> Bool {
        let ok = updateAppInfo(for: app) { info in
            if let code, !code.isEmpty {
                info["LCSelectedLanguage"] = code
            } else {
                info.removeValue(forKey: "LCSelectedLanguage")
            }
        }
        if ok { LogStore.shared.info("\(app.name) 应用语言：\(code ?? "跟随系统")") }
        return ok
    }

    /// 伪装 SDK 版本，0 = 不伪装。值格式与 dyld 一致：major << 16 | minor << 8。
    static func spoofSDKVersion(for app: ContainerApp) -> UInt32 {
        (readAppInfo(for: app)["spoofSDKVersion"] as? NSNumber)?.uint32Value ?? 0
    }

    @discardableResult
    static func setSpoofSDKVersion(_ version: UInt32, for app: ContainerApp) -> Bool {
        let ok = updateAppInfo(for: app) { info in
            if version > 0 {
                info["spoofSDKVersion"] = NSNumber(value: version)
            } else {
                info.removeValue(forKey: "spoofSDKVersion")
            }
        }
        if ok { LogStore.shared.info("\(app.name) SDK 版本伪装：\(version == 0 ? "关" : "\(version >> 16).\((version >> 8) & 0xFF)")") }
        return ok
    }

    /// 方向锁定：0 = 跟随应用，1 = 横屏，2 = 竖屏。
    /// 键名与运行时一致，经典（全屏）启动时由 guest 侧读取并锁定。
    static func orientationLock(for app: ContainerApp) -> Int {
        (readAppInfo(for: app)["LCOrientationLock"] as? NSNumber)?.intValue ?? 0
    }

    @discardableResult
    static func setOrientationLock(_ value: Int, for app: ContainerApp) -> Bool {
        let ok = updateAppInfo(for: app) { info in
            if value == 1 || value == 2 {
                info["LCOrientationLock"] = NSNumber(value: value)
            } else {
                info.removeValue(forKey: "LCOrientationLock")
            }
        }
        if ok {
            let text = value == 1 ? "横屏" : value == 2 ? "竖屏" : "跟随应用"
            LogStore.shared.info("\(app.name) 方向锁定：\(text)")
        }
        return ok
    }

    /// 隐藏容器痕迹：guest 内不再暴露容器环境特征。
    static func hidesContainerTrace(for app: ContainerApp) -> Bool {
        readAppInfo(for: app)["hideLiveContainer"] as? Bool == true
    }

    @discardableResult
    static func setHideContainerTrace(_ enabled: Bool, for app: ContainerApp) -> Bool {
        let ok = updateAppInfo(for: app) { info in
            if enabled {
                info["hideLiveContainer"] = true
            } else {
                info.removeValue(forKey: "hideLiveContainer")
            }
        }
        if ok { LogStore.shared.info("\(app.name) 隐藏容器痕迹：\(enabled ? "开" : "关")") }
        return ok
    }

    /// 这个副本的钥匙串组编号（1...127）。0 表示还没生成，退化为共享组。
    /// 存在数据容器的 LCContainerInfo.plist 里，LCBootstrap 启动时读同一份文件，
    /// SecItem hook 用它把登录态隔离到不同 access group。
    static func keychainGroupId(for app: ContainerApp) -> Int {
        guard let uuid = app.dataUUID, !uuid.isEmpty else { return 0 }
        let url = AppPaths.documents
            .appendingPathComponent("Data/Application")
            .appendingPathComponent(uuid)
            .appendingPathComponent("LCContainerInfo.plist")
        guard let dict = NSDictionary(contentsOf: url) as? [String: Any],
              let value = dict["keychainGroupId"] as? Int else { return 0 }
        return value
    }

    /// 这个 App 已勾选的模块标识集合（相对 Tweaks 的路径）。
    ///
    /// 链接按全局 Tweaks 的目录结构镜像存放（`游戏/FLEX.dylib` → `ByApp/<app>/游戏/FLEX.dylib`），
    /// 因此直接按链接的真实目标还原路径即可：文件名里的 `__` 不会被误当成目录分隔符，
    /// 根目录里的 `A__B.dylib` 和文件夹 `A` 里的 `B.dylib` 也不会互相干扰。
    static func enabledModuleNames(for app: ContainerApp) -> Set<String> {
        var result = Set<String>()
        forEachLink(in: directory(for: app)) { _, dest in
            if let identity = relativeModulePath(ofResolvedPath: dest.resolvingSymlinksInPath().path) {
                result.insert(identity)
            }
        }
        return result
    }

    /// 把指向全局库的真实绝对路径还原成「相对 Tweaks 的模块标识」。
    /// 带 `.disabled` 后缀的全局禁用项按无后缀返回（只有启用时才可能被勾选）。
    private static func relativeModulePath(ofResolvedPath path: String) -> String? {
        // /var 在 iOS 上是指向 /private/var 的符号链接：调用方给的是解析后的真实路径，
        // 根目录也必须先解析，否则永远匹配不上。
        let rootPath = globalRoot.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { return nil }
        var relative = String(path.dropFirst(rootPath.count + 1))
        guard !relative.hasPrefix("ByApp/") else { return nil }
        if relative.hasSuffix(disabledSuffix) {
            relative = String(relative.dropLast(disabledSuffix.count))
        }
        return relative.isEmpty ? nil : relative
    }

    static func isEnabled(_ module: String, for app: ContainerApp) -> Bool {
        enabledModuleNames(for: app).contains(module)
    }

    /// 勾选 / 取消某个模块对这个 App 生效。
    /// - 用符号链接指向全局库里的真实文件，framework 目录同样可以建链接。
    /// - 老的 `.disabled` 全局模块一律不允许按 App 勾选（它对所有 App 都关着）。
    @discardableResult
    static func set(_ module: String, enabled: Bool, for app: ContainerApp) -> Bool {
        // 根目录模块是全局插件：TweakLoader 每次启动都会无条件加载，按 App 建链接
        // 不会让它"只对这个 App 开"，只会让同一个插件被 dlopen 两次。
        // 要单独控制，必须把文件放进自定义文件夹（模块标识里带 "/"）。
        guard module.contains("/") else { return false }
        let fm = FileManager.default
        let appDir = directory(for: app)
        try? fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        migrateLegacyLinks(in: appDir)
        // 链接路径镜像模块的相对路径，文件夹与同名插件天然隔离
        let link = appDir.appendingPathComponent(module)
        if enabled {
            let source = globalRoot.appendingPathComponent(module)
            guard fm.fileExists(atPath: source.path) else { return false }
            try? fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: link.path) { try? fm.removeItem(at: link) }
            // iOS 上 createSymbolicLink 需要目标为已存在的绝对路径
            guard (try? fm.createSymbolicLink(at: link, withDestinationURL: source)) != nil else {
                return false
            }
        } else {
            // 悬空符号链接 fileExists 返回 false，但 lstat 能看到它，必须照样删掉
            var isDirectory: ObjCBool = false
            for target in [link, appDir.appendingPathComponent(legacyLinkName(for: module))] {
                guard fm.fileExists(atPath: target.path, isDirectory: &isDirectory)
                        || (try? fm.destinationOfSymbolicLink(atPath: target.path)) != nil else { continue }
                try? fm.removeItem(at: target)
            }
        }
        writeTweakFolder(to: app)
        return true
    }

    /// 把 LCTweakFolder 写进 App 的 LCAppInfo.plist。
    /// guest 侧 LCBootstrap 会把整份 plist 读成 guestAppInfo，TweakLoader 直接用这个键。
    @discardableResult
    static func writeTweakFolder(to app: ContainerApp) -> Bool {
        // 不调用 ContainerManager.shared.appBundleURL(for:)：它是 @MainActor 隔离的，
        // 而这里是静态非隔离上下文。路径本身是纯文件操作，直接按 AppPaths.container 拼。
        let appDir = AppPaths.container.appendingPathComponent(app.folder, isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil)) ?? []
        guard let bundle = contents.first(where: { $0.pathExtension == "app" }) else { return false }
        let plist = bundle.appendingPathComponent("LCAppInfo.plist")
        var info = (NSDictionary(contentsOf: plist) as? [String: Any]) ?? [:]
        let names = enabledModuleNames(for: app)
        if names.isEmpty {
            info.removeValue(forKey: "LCTweakFolder")
        } else {
            info["LCTweakFolder"] = folderName(for: app)
        }
        return (info as NSDictionary).write(to: plist, atomically: true)
    }

    /// 删除 App 时清掉它的专属插件目录（plist 随应用包一起删，无需处理）
    static func removeData(for app: ContainerApp) {
        try? FileManager.default.removeItem(at: directory(for: app))
    }

    private static let disabledSuffix = ".disabled"

    /// 某个文件夹下（递归）所有模块的相对路径标识
    static func modules(in folder: String) -> [String] {
        let dir = globalRoot.appendingPathComponent(folder, isDirectory: true)
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var result: [String] = []
        for name in names {
            if name == "ByApp" || name.hasSuffix(disabledSuffix) { continue }
            let url = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue && !name.hasSuffix(".framework") {
                result += modules(in: "\(folder)/\(name)")
            } else if name.hasSuffix(".dylib") || name.hasSuffix(".framework") {
                result.append("\(folder)/\(name)")
            }
        }
        return result
    }

    /// 文件夹开关对该 App 是否为开：文件夹内**只要有一个**模块被勾选就算开。
    ///
    /// 不用 allSatisfy：那样关掉文件夹里任意一个插件，开关会立刻跟着关掉，
    /// 用户只是想关某个插件、并不想动整个文件夹。LiveContainer 本身也没有
    /// "文件夹整体开关"，只有逐个插件勾选；这里的开关只是批量入口。
    /// 用 anySatisfy 后，关单个插件不会误关文件夹，关掉最后一个才变关。
    static func isFolderEnabled(_ folder: String, for app: ContainerApp) -> Bool {
        let mods = modules(in: folder)
        guard !mods.isEmpty else {
            // 文件夹里确实有文件、但全部被全局关闭：不能拿"意愿"冒充已启用，
            // 否则界面显示开关是开的、插件却一个都没加载。
            if !allModules(in: folder).isEmpty { return false }
            // 真正的空文件夹：用保存的开关意愿，避免开关永远关着、点了还报错
            return readPreferences().perApp[app.folder]?[folder] ?? false
        }
        let enabled = enabledModuleNames(for: app)
        return mods.contains { enabled.contains($0) }
    }

    /// 一键勾选/取消整个文件夹对该 App 生效。
    /// 文件夹里可能有多个模块，逐条建链接后只写一次 LCTweakFolder。
    @discardableResult
    static func setFolder(_ folder: String, enabled: Bool, for app: ContainerApp) -> Bool {
        // 先记意愿：空文件夹也必须能开关，导入插件时再兑现
        _ = updatePreference { value in
            var apps = value.perApp[app.folder] ?? [:]
            apps[folder] = enabled
            value.perApp[app.folder] = apps
        }
        let mods = modules(in: folder)
        let fm = FileManager.default
        let appDir = directory(for: app)
        if enabled { try? fm.createDirectory(at: appDir, withIntermediateDirectories: true) }
        migrateLegacyLinks(in: appDir)
        for module in mods {
            let link = appDir.appendingPathComponent(module)
            if enabled {
                let source = globalRoot.appendingPathComponent(module)
                guard fm.fileExists(atPath: source.path) else { continue }
                try? fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: link.path) { try? fm.removeItem(at: link) }
                try? fm.createSymbolicLink(at: link, withDestinationURL: source)
            } else {
                for target in [link, appDir.appendingPathComponent(legacyLinkName(for: module))] {
                    guard fm.fileExists(atPath: target.path)
                            || (try? fm.destinationOfSymbolicLink(atPath: target.path)) != nil else { continue }
                    try? fm.removeItem(at: target)
                }
            }
        }
        writeTweakFolder(to: app)
        return true
    }

    /// 重命名模块并迁移所有 App 的符号链接。
    /// old/new 都是不含 .disabled 后缀的相对路径；真实文件可能带该后缀（全局禁用）。
    @discardableResult
    static func rename(from old: String, to new: String) -> Bool {
        guard old != new else { return true }
        let fm = FileManager.default
        let oldBase = globalRoot.appendingPathComponent(old)
        let oldDisabled = globalRoot.appendingPathComponent(old + disabledSuffix)
        let oldURL = fm.fileExists(atPath: oldBase.path) ? oldBase : oldDisabled
        guard fm.fileExists(atPath: oldURL.path) else { return false }

        let hadDisabled = oldURL.lastPathComponent.hasSuffix(disabledSuffix)
        // String 没有 lastPathComponent（那是 URL / NSString 的成员），这里显式转 NSString。
        let newBase = (new as NSString).lastPathComponent
        let newName = newBase + (hadDisabled ? disabledSuffix : "")
        let prefix = new.contains("/") ? String(new.dropLast(newBase.count + 1)) : ""
        let newURL = prefix.isEmpty
            ? globalRoot.appendingPathComponent(newName)
            : globalRoot.appendingPathComponent(prefix).appendingPathComponent(newName)
        guard !fm.fileExists(atPath: newURL.path) else { return false }
        try? fm.createDirectory(at: newURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try fm.moveItem(at: oldURL, to: newURL)
        } catch {
            return false
        }

        // 链接按模块路径镜像存放；同时兼容旧版扁平链接（A__B.dylib）
        guard let appDirs = try? fm.contentsOfDirectory(at: byAppRoot, includingPropertiesForKeys: nil) else { return true }
        for appDir in appDirs {
            let oldNested = appDir.appendingPathComponent(old)
            let oldFlat = appDir.appendingPathComponent(legacyLinkName(for: old))
            guard (try? fm.destinationOfSymbolicLink(atPath: oldNested.path)) != nil
                    || (try? fm.destinationOfSymbolicLink(atPath: oldFlat.path)) != nil else { continue }
            try? fm.removeItem(at: oldNested)
            try? fm.removeItem(at: oldFlat)
            let newLink = appDir.appendingPathComponent(new)
            try? fm.createDirectory(at: newLink.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: newLink.path) { try? fm.removeItem(at: newLink) }
            try? fm.createSymbolicLink(at: newLink, withDestinationURL: newURL)
        }
        return true
    }

    /// 文件夹里所有模块的相对路径标识（含子文件夹，跳过 ByApp 和 .disabled）。
    /// 与 modules(in:) 的区别：这里用于整个文件夹的开关/删除，需要递归拿到全部模块。
    private static func allModules(in folder: String) -> [String] {
        let dir = globalRoot.appendingPathComponent(folder, isDirectory: true)
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var result: [String] = []
        for name in names {
            if name == "ByApp" { continue }
            // 这里**不能**跳过 .disabled：文件夹整组关闭时，所有模块都会带上
            // 这个后缀；跳过就等于"文件夹是空的"，再点打开会拿到空数组、
            // 什么也不做——界面开关亮了，实际没启用（用户看到的灰色文件夹）。
            let isDisabled = name.hasSuffix(disabledSuffix)
            let baseName = isDisabled
                ? String(name.dropLast(disabledSuffix.count)) : name
            let url = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue && !baseName.hasSuffix(".framework") {
                result += allModules(in: "\(folder)/\(baseName)")
            } else if baseName.hasSuffix(".dylib") || baseName.hasSuffix(".framework") {
                result.append("\(folder)/\(baseName)")
            }
        }
        return result
    }

    /// 全局作用域下文件夹开关是否为开：里面**只要有一个**模块没加 .disabled 就算开。
    /// 与 isFolderEnabled 同理：关单个插件不该联动关掉文件夹开关。
    /// 空文件夹用保存的意愿，避免"关不掉、也开不了"。
    static func isFolderGloballyEnabled(_ folder: String) -> Bool {
        let mods = allModules(in: folder)
        guard !mods.isEmpty else {
            return readPreferences().global[folder] ?? false
        }
        let fm = FileManager.default
        return mods.contains { mod in
            fm.fileExists(atPath: globalRoot.appendingPathComponent(mod).path)
        }
    }

    /// 全局作用域下批量启用/禁用整个文件夹：给每个模块加 / 去 .disabled 后缀。
    /// 与单个模块的 setGlobalEnabled 同一套语义，TweakLoader 会自动跳过禁用项。
    @discardableResult
    static func setFolderGlobally(_ folder: String, enabled: Bool) -> Bool {
        _ = updatePreference { $0.global[folder] = enabled }
        let mods = allModules(in: folder)
        let fm = FileManager.default
        for mod in mods {
            let base = globalRoot.appendingPathComponent(mod)
            let disabled = globalRoot.appendingPathComponent(mod + disabledSuffix)
            if enabled {
                if fm.fileExists(atPath: disabled.path) {
                    try? fm.moveItem(at: disabled, to: base)
                }
            } else {
                if fm.fileExists(atPath: base.path) {
                    // 目标已存在时先移走，避免 move 抛「已存在同名项目」
                    if fm.fileExists(atPath: disabled.path) { try? fm.removeItem(at: disabled) }
                    try? fm.moveItem(at: base, to: disabled)
                }
            }
        }
        pruneBrokenLinks()
        return true
    }

    /// 往某个文件夹导入插件后兑现之前保存的开关意愿。
    /// 没显式设过开关的文件夹保持插件默认启用；显式关过的文件夹直接把新插件置为禁用，
    /// 显式按 App 勾选过的文件夹则补建符号链接。这样"先建空文件夹关掉，再导入"也能工作。
    static func applyFolderPreferences(in folder: String) {
        let prefs = readPreferences()
        let mods = allModules(in: folder)
        let fm = FileManager.default
        if let wanted = prefs.global[folder] {
            for mod in mods {
                let base = globalRoot.appendingPathComponent(mod)
                let disabled = globalRoot.appendingPathComponent(mod + disabledSuffix)
                if wanted {
                    if fm.fileExists(atPath: disabled.path) {
                        if fm.fileExists(atPath: base.path) { try? fm.removeItem(at: base) }
                        try? fm.moveItem(at: disabled, to: base)
                    }
                } else if fm.fileExists(atPath: base.path) {
                    if fm.fileExists(atPath: disabled.path) { try? fm.removeItem(at: disabled) }
                    try? fm.moveItem(at: base, to: disabled)
                }
            }
        }
        let appStates = prefs.perApp
        for (appFolder, states) in appStates {
            guard let wanted = states[folder] else { continue }
            let appDir = byAppRoot.appendingPathComponent(appFolder, isDirectory: true)
            if wanted { try? fm.createDirectory(at: appDir, withIntermediateDirectories: true) }
            migrateLegacyLinks(in: appDir)
            for mod in mods {
                let link = appDir.appendingPathComponent(mod)
                if wanted {
                    let source = globalRoot.appendingPathComponent(mod)
                    guard fm.fileExists(atPath: source.path) else { continue }
                    try? fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: link.path) { try? fm.removeItem(at: link) }
                    try? fm.createSymbolicLink(at: link, withDestinationURL: source)
                } else {
                    for target in [link, appDir.appendingPathComponent(legacyLinkName(for: mod))] {
                        guard fm.fileExists(atPath: target.path)
                                || (try? fm.destinationOfSymbolicLink(atPath: target.path)) != nil else { continue }
                        try? fm.removeItem(at: target)
                    }
                }
            }
            writeTweakFolder(forAppFolder: appFolder)
        }
    }

    /// 只有 App 目录名时重建 LCTweakFolder（applyFolderPreferences / moveModule 用）。
    private static func writeTweakFolder(forAppFolder appFolder: String) {
        let appDir = AppPaths.container.appendingPathComponent(appFolder, isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil)) ?? []
        guard let bundle = contents.first(where: { $0.pathExtension == "app" }) else { return }
        let plist = bundle.appendingPathComponent("LCAppInfo.plist")
        var info = (NSDictionary(contentsOf: plist) as? [String: Any]) ?? [:]
        // 镜像目录下链接可能在子目录里，递归判断有没有任何模块链接
        var hasLink = false
        forEachLink(in: byAppRoot.appendingPathComponent(appFolder)) { _, _ in hasLink = true }
        if hasLink {
            info["LCTweakFolder"] = "ByApp/\(appFolder)"
        } else {
            info.removeValue(forKey: "LCTweakFolder")
        }
        (info as NSDictionary).write(to: plist, atomically: true)
    }

    /// 把已在库里的插件搬到目标文件夹（不是复制第二份）。
    /// 只应在「用户重新选中同一个文件、想归类」时调用；同名但内容不同的导入
    /// 由调用方另存一份，不能把别的文件夹里的插件挪走。
    /// relativePath 不含 .disabled（真实文件可能带该后缀）。
    @discardableResult
    static func moveModule(relativePath: String, toFolder folder: String) -> Bool {
        let fm = FileManager.default
        let base = globalRoot.appendingPathComponent(relativePath)
        let disabled = globalRoot.appendingPathComponent(relativePath + disabledSuffix)
        let src: URL?
        if fm.fileExists(atPath: base.path) {
            src = base
        } else if fm.fileExists(atPath: disabled.path) {
            src = disabled
        } else {
            src = nil
        }
        guard let src else { return false }

        let isDisabled = src.lastPathComponent.hasSuffix(disabledSuffix)
        let cleanName = isDisabled
            ? String(src.lastPathComponent.dropLast(disabledSuffix.count))
            : src.lastPathComponent
        let targetDir = folder.isEmpty
            ? globalRoot
            : globalRoot.appendingPathComponent(folder, isDirectory: true)
        try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let newRelative = folder.isEmpty ? cleanName : "\(folder)/\(cleanName)"
        let dst = targetDir.appendingPathComponent(src.lastPathComponent)
        if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
        do {
            try fm.moveItem(at: src, to: dst)
        } catch {
            return false
        }

        // 链接按模块路径镜像存放，跨文件夹搬迁要同时换目录与文件名。
        guard let appDirs = try? fm.contentsOfDirectory(at: byAppRoot, includingPropertiesForKeys: nil) else { return true }
        var touched = Set<String>()
        for appDir in appDirs {
            var hits: [URL] = []
            forEachLink(in: appDir) { link, dest in
                if dest.standardizedFileURL.path == src.standardizedFileURL.path { hits.append(link) }
            }
            guard !hits.isEmpty else { continue }
            let newLink = appDir.appendingPathComponent(newRelative)
            try? fm.createDirectory(at: newLink.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: newLink.path) { try? fm.removeItem(at: newLink) }
            try? fm.createSymbolicLink(at: newLink, withDestinationURL: dst)
            for link in hits { try? fm.removeItem(at: link) }
            touched.insert(appDir.lastPathComponent)
        }
        for appFolder in touched { writeTweakFolder(forAppFolder: appFolder) }
        return true
    }

    /// 重命名文件夹：移动目录 + 把所有 App 指向该文件夹内模块的符号链接迁到新路径。
    /// 模块标识以文件夹名为前缀，改名后不迁移的话所有勾选都会变成悬空链接。
    @discardableResult
    static func renameFolder(from old: String, to new: String) -> Bool {
        guard old != new, !new.isEmpty, new != "ByApp", !new.contains("/") else { return false }
        let fm = FileManager.default
        let src = globalRoot.appendingPathComponent(old, isDirectory: true)
        let dst = globalRoot.appendingPathComponent(new, isDirectory: true)
        guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { return false }
        do {
            try fm.moveItem(at: src, to: dst)
        } catch {
            return false
        }
        // 文件夹开关的意愿跟着改名走，否则改名后所有 App 的勾选状态虽然还在，
        // 文件夹整组开关却回到默认关。
        _ = updatePreference { prefs in
            if let value = prefs.global.removeValue(forKey: old) { prefs.global[new] = value }
            let snapshot = prefs.perApp
            for (appFolder, states) in snapshot {
                guard let value = states[old] else { continue }
                var updated = states
                updated.removeValue(forKey: old)
                updated[new] = value
                prefs.perApp[appFolder] = updated
            }
        }
        // 迁移符号链接：按链接目标算出「文件夹内的相对部分」，在新文件夹名下落回同样的镜像路径。
        // 目标里可能带 .disabled 后缀（全局禁用），生成链接路径时要先剥掉。
        let prefix = globalRoot.path + "/" + old + "/"
        guard let appDirs = try? fm.contentsOfDirectory(at: byAppRoot, includingPropertiesForKeys: nil) else { return true }
        for appDir in appDirs {
            var moves: [(link: URL, rest: String)] = []
            forEachLink(in: appDir) { link, dest in
                guard dest.path.hasPrefix(prefix) else { return }
                moves.append((link, String(dest.path.dropFirst(prefix.count))))
            }
            guard !moves.isEmpty else { continue }
            for move in moves {
                let cleanRest = move.rest.hasSuffix(disabledSuffix)
                    ? String(move.rest.dropLast(disabledSuffix.count)) : move.rest
                let newDest = globalRoot.appendingPathComponent(new).appendingPathComponent(move.rest)
                let newLink = appDir.appendingPathComponent("\(new)/\(cleanRest)")
                try? fm.createDirectory(at: newLink.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: newLink.path) { try? fm.removeItem(at: newLink) }
                try? fm.createSymbolicLink(at: newLink, withDestinationURL: newDest)
                try? fm.removeItem(at: move.link)
                // 旧版扁平链接一并清掉
                try? fm.removeItem(at: appDir.appendingPathComponent(legacyLinkName(for: "\(old)/\(cleanRest)")))
            }
        }
        return true
    }

    /// 删除文件夹：连目录带里面的模块一起删，并清掉各 App 指向它们的悬空链接。
    @discardableResult
    static func removeFolder(_ folder: String) -> Bool {
        guard folder != "ByApp", !folder.isEmpty else { return false }
        let dir = globalRoot.appendingPathComponent(folder, isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else { return false }
        do {
            try FileManager.default.removeItem(at: dir)
        } catch {
            return false
        }
        _ = updatePreference { prefs in
            prefs.global.removeValue(forKey: folder)
            let snapshot = prefs.perApp
            for (appFolder, states) in snapshot {
                var updated = states
                updated.removeValue(forKey: folder)
                prefs.perApp[appFolder] = updated
            }
        }
        pruneBrokenLinks()
        return true
    }

    /// 一次扫描算出所有顶层文件夹的模块数与「是否整组被全局关闭」。
    /// 模块页每次 reload 都要用这两个值；以前在 body 里逐行递归扫目录，
    /// 插件一多滚动和开关都会明显变卡。
    static func folderStats() -> (counts: [String: Int], globallyOff: Set<String>) {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: globalRoot.path)) ?? []
        var counts: [String: Int] = [:]
        var off = Set<String>()
        for name in names where name != "ByApp" {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: globalRoot.appendingPathComponent(name).path,
                                isDirectory: &isDir), isDir.boolValue else { continue }
            let mods = allModules(in: name)
            counts[name] = mods.count
            // 有模块且全部带 .disabled ⇒ 整组被全局关闭
            if !mods.isEmpty,
               !mods.contains(where: {
                   fm.fileExists(atPath: globalRoot.appendingPathComponent($0).path)
               }) {
                off.insert(name)
            }
        }
        return (counts, off)
    }

    /// 在整个模块库里找同名文件（递归，跳过 ByApp）。
    /// 返回的相对路径不含 .disabled，url 指向磁盘上真实的文件/目录。
    struct FoundModule {
        let relativePath: String
        let url: URL
    }

    static func findModules(named fileName: String) -> [FoundModule] {
        var hits: [FoundModule] = []
        findModules(named: fileName, in: globalRoot, prefix: "", into: &hits)
        return hits
    }

    private static func findModules(named fileName: String,
                                    in dir: URL,
                                    prefix: String,
                                    into hits: inout [FoundModule]) {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names {
            if name == "ByApp" { continue }
            let url = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let base = name.hasSuffix(disabledSuffix)
                ? String(name.dropLast(disabledSuffix.count)) : name
            if isDir.boolValue && !base.hasSuffix(".framework") {
                let childPrefix = prefix.isEmpty ? base : "\(prefix)/\(base)"
                findModules(named: fileName, in: url, prefix: childPrefix, into: &hits)
                continue
            }
            if base == fileName {
                let relative = prefix.isEmpty ? base : "\(prefix)/\(base)"
                hits.append(FoundModule(relativePath: relative, url: url))
            }
        }
    }

    /// 删除全局模块时，把各 App 指向它的悬空链接也清掉
    static func pruneBrokenLinks() {
        let fm = FileManager.default
        guard let apps = try? fm.contentsOfDirectory(at: byAppRoot, includingPropertiesForKeys: nil) else { return }
        var touched = Set<String>()
        for appDir in apps {
            var broken: [URL] = []
            forEachLink(in: appDir) { link, dest in
                if !fm.fileExists(atPath: dest.path) { broken.append(link) }
            }
            guard !broken.isEmpty else { continue }
            for link in broken { try? fm.removeItem(at: link) }
            touched.insert(appDir.lastPathComponent)
        }
        // 链接清掉后 LCTweakFolder 里可能还留着已清空的文件夹名，
        // 重写一次让 guest 不再扫不存在的目录。
        for appFolder in touched { writeTweakFolder(forAppFolder: appFolder) }
    }

    /// 清理旧版本为根目录模块建立的 App 专属链接。
    /// 根目录模块本来就会被 TweakLoader 全局加载，这些链接会让同一个插件再 dlopen
    /// 一次，表现就是「关了开关还在」「根目录和文件夹里的同名插件一起生效」。
    static func pruneGlobalAppLinks() {
        let fm = FileManager.default
        guard let appDirs = try? fm.contentsOfDirectory(at: byAppRoot, includingPropertiesForKeys: nil) else { return }
        var touched = Set<String>()
        for appDir in appDirs {
            var stale: [URL] = []
            forEachLink(in: appDir) { link, dest in
                let resolved = dest.resolvingSymlinksInPath().path
                guard let identity = relativeModulePath(ofResolvedPath: resolved),
                      !identity.contains("/") else { return }
                stale.append(link)
            }
            guard !stale.isEmpty else { continue }
            for link in stale { try? fm.removeItem(at: link) }
            touched.insert(appDir.lastPathComponent)
        }
        for appFolder in touched { writeTweakFolder(forAppFolder: appFolder) }
    }

    /// 本次启动 guest 实际会加载的插件二进制。
    /// 全局根目录（启用项）+ 当前 App 专属文件夹里的链接，去重后返回真实路径。
    /// 宿主在启动前用它检查签名是否仍然有效，必要时重签。
    static func launchModuleBinaries(for app: ContainerApp?) -> [URL] {
        let fm = FileManager.default
        var result: [URL] = []
        func append(_ url: URL) {
            let resolved = url.resolvingSymlinksInPath()
            guard let binary = binaryURL(of: resolved) else { return }
            result.append(binary)
        }

        let names = (try? fm.contentsOfDirectory(atPath: globalRoot.path)) ?? []
        for name in names {
            if name == "ByApp" || name == "TweakLoader.dylib"
                || name == ".load-errors.json" || name.hasSuffix(disabledSuffix) { continue }
            guard name.hasSuffix(".dylib") || name.hasSuffix(".framework") else { continue }
            append(globalRoot.appendingPathComponent(name))
        }
        if let app {
            forEachLink(in: directory(for: app)) { _, dest in append(dest) }
        }

        var seen = Set<String>()
        return result.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    /// dylib → 自身；framework 目录 → 里面的 CFBundleExecutable。
    private static func binaryURL(of url: URL) -> URL? {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue && url.pathExtension == "framework" {
            let infoURL = url.appendingPathComponent("Info.plist")
            if let info = NSDictionary(contentsOf: infoURL) as? [String: Any],
               let name = info["CFBundleExecutable"] as? String, !name.isEmpty {
                let binary = url.appendingPathComponent(name)
                return fm.fileExists(atPath: binary.path) ? binary : nil
            }
            let fallback = url.appendingPathComponent(url.deletingPathExtension().lastPathComponent)
            return fm.fileExists(atPath: fallback.path) ? fallback : nil
        }
        return url.pathExtension == "dylib" ? url : nil
    }
}
