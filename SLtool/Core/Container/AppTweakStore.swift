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
/// 模块标识用「相对 Tweaks 的路径」（如 `游戏/FLEX.dylib`），符号链接名把 `/`
/// 换成 `__`，这样自定义文件夹里的模块也能被单个 App 勾选，且不会建嵌套目录。
enum AppTweakStore {
    private static let globalRoot = AppPaths.documents
        .appendingPathComponent("Tweaks", isDirectory: true)
    private static let byAppRoot = globalRoot
        .appendingPathComponent("ByApp", isDirectory: true)

    /// 模块标识 → 符号链接名（把路径分隔符换成双下划线，避免建嵌套目录）
    private static func linkName(for module: String) -> String {
        module.replacingOccurrences(of: "/", with: "__")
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

    /// 这个 App 已勾选的模块标识集合（相对 Tweaks 的路径）
    static func enabledModuleNames(for app: ContainerApp) -> Set<String> {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory(for: app).path) else { return [] }
        return Set(names.map { $0.replacingOccurrences(of: "__", with: "/") })
    }

    static func isEnabled(_ module: String, for app: ContainerApp) -> Bool {
        enabledModuleNames(for: app).contains(module)
    }

    /// 勾选 / 取消某个模块对这个 App 生效。
    /// - 用符号链接指向全局库里的真实文件，framework 目录同样可以建链接。
    /// - 老的 `.disabled` 全局模块一律不允许按 App 勾选（它对所有 App 都关着）。
    @discardableResult
    static func set(_ module: String, enabled: Bool, for app: ContainerApp) -> Bool {
        let fm = FileManager.default
        let appDir = directory(for: app)
        try? fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        let link = appDir.appendingPathComponent(linkName(for: module))
        if enabled {
            let source = globalRoot.appendingPathComponent(module)
            guard fm.fileExists(atPath: source.path) else { return false }
            if fm.fileExists(atPath: link.path) { try? fm.removeItem(at: link) }
            // iOS 上 createSymbolicLink 需要目标为已存在的绝对路径
            guard (try? fm.createSymbolicLink(at: link, withDestinationURL: source)) != nil else {
                return false
            }
        } else {
            // 悬空符号链接 fileExists 返回 false，但 lstat 能看到它，必须照样删掉
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: link.path, isDirectory: &isDirectory)
                    || (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil else { return true }
            try? fm.removeItem(at: link)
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

    /// 文件夹是否已对该 App 全部生效（文件夹内模块全部勾选）
    static func isFolderEnabled(_ folder: String, for app: ContainerApp) -> Bool {
        let mods = modules(in: folder)
        guard !mods.isEmpty else { return false }
        let enabled = enabledModuleNames(for: app)
        return mods.allSatisfy { enabled.contains($0) }
    }

    /// 一键勾选/取消整个文件夹对该 App 生效。
    /// 文件夹里可能有多个模块，逐条建链接后只写一次 LCTweakFolder。
    @discardableResult
    static func setFolder(_ folder: String, enabled: Bool, for app: ContainerApp) -> Bool {
        let mods = modules(in: folder)
        guard !mods.isEmpty else { return false }
        let fm = FileManager.default
        let appDir = directory(for: app)
        if enabled { try? fm.createDirectory(at: appDir, withIntermediateDirectories: true) }
        for module in mods {
            let link = appDir.appendingPathComponent(linkName(for: module))
            if enabled {
                let source = globalRoot.appendingPathComponent(module)
                guard fm.fileExists(atPath: source.path) else { continue }
                if fm.fileExists(atPath: link.path) { try? fm.removeItem(at: link) }
                try? fm.createSymbolicLink(at: link, withDestinationURL: source)
            } else {
                guard fm.fileExists(atPath: link.path)
                        || (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil else { continue }
                try? fm.removeItem(at: link)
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

        // 链接名用不含 .disabled 的标识（与 linkName(for:) 一致）
        let oldLink = linkName(for: old)
        let newLink = linkName(for: new)
        guard let appDirs = try? fm.contentsOfDirectory(at: byAppRoot, includingPropertiesForKeys: nil) else { return true }
        for appDir in appDirs {
            let link = appDir.appendingPathComponent(oldLink)
            guard (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil else { continue }
            try? fm.removeItem(at: link)
            try? fm.createSymbolicLink(at: link, withDestinationURL: newURL)
        }
        return true
    }

    /// 删除全局模块时，把各 App 指向它的悬空链接也清掉
    static func pruneBrokenLinks() {
        let fm = FileManager.default
        guard let apps = try? fm.contentsOfDirectory(at: byAppRoot, includingPropertiesForKeys: nil) else { return }
        for appDir in apps {
            guard let links = try? fm.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil) else { continue }
            for link in links {
                // destinationOfSymbolicLink 对普通文件会返回 nil，一并清掉
                guard let dest = try? fm.destinationOfSymbolicLink(atPath: link.path),
                      fm.fileExists(atPath: dest) else {
                    try? fm.removeItem(at: link)
                    continue
                }
            }
        }
    }
}
