import Foundation

/// 开屏广告缓存锁死服务。
///
/// 原理：扫描设备上已安装 App 的数据容器，按内置的「开屏/广告缓存路径表」定位
/// 真实存在的广告素材目录；一键清空物料并写入 0 字节只读占位符 + chmod 0555，
/// 阻止广告 SDK 删空目录重建；配置文件清空为合法空内容并 chmod 0444。
///
/// 能力边界（务必如实呈现给用户，不做假功能）：
/// - SLtool 通过 hotd0g sandbox token 授权后可读写目标容器；`removeItem` 等写操作
///   已验证可用。
/// - `Darwin.chmod` 在 sandbox extension 下可能被系统拒绝（EPERM）。因此锁死操作
///   全部做「写后读回校验」：mode 不符即判定失败并如实返回，**绝不谎报已锁死**。
/// - 本功能只阻止广告素材落盘，应用自身的联网广告请求依然存在，实时加载的广告
///   仍可能出现。
enum SLAdCacheService {

    // MARK: - 模型

    struct Target: Identifiable, Hashable {
        let id: String                 // containerPath + relPath
        let bundleID: String
        let appName: String
        let containerPath: String
        let relPath: String
        let label: String
        var isDirectory: Bool
        var bytes: Int64
        /// 0=未锁 1=已锁 2=状态未知（无法读取权限）
        var lockState: Int = 0

        var fullPath: String { containerPath + "/" + relPath }
    }

    struct AppEntry: Identifiable {
        var id: String { bundleID }
        let bundleID: String
        let name: String
        let containerPath: String
        var targets: [Target]
    }

    struct ActionResult {
        var succeeded: Int = 0
        var failed: Int = 0
        var messages: [String] = []

        mutating func add(success: Bool, _ message: String) {
            if success { succeeded += 1 } else { failed += 1 }
            messages.append(message)
        }
    }

    // MARK: - 内置路径表

    /// 占位符文件名：写进广告目录，配合 0555 阻止 SDK 删空重建。
    static let sentinelName = ".sl_adlock"

    /// 保护名单：绝不处理这些系统/自身容器。
    private static let protectedBundleIDs: Set<String> = [
        Bundle.main.bundleIdentifier ?? "com.hoko20.SLtool",
        "com.apple.springboard", "com.apple.Preferences", "com.apple.mobilephone",
        "com.apple.PosterBoard"
    ]

    /// 目录名黑名单：即便命中路径表也绝不进入，避免误伤快照/WebKit/用户数据。
    private static let neverDescend: Set<String> = [
        "snapshots", "webkit", "cookies", "preferences", "downloads", "download",
        "fscacheddata", "httpstorages", "cloudkit", "saved application state"
    ]

    /// 每个 App 的开屏/广告缓存候选相对路径（仅当磁盘上真实存在才上报）。
    /// 与上游同类工具的路径表对齐，只保留常见国内 App 的开屏与广告素材目录。
    private static let appAdPaths: [String: [(String, String)]] = [
        "com.sina.weibo": [
            ("Documents/wb_ad_cache", "微博开屏广告缓存"),
            ("Library/Caches/wb_ad_cache", "微博开屏广告缓存"),
            ("Documents/WBAdCache", "微博广告素材缓存"),
            ("Library/Caches/WBAdCache", "微博广告素材缓存"),
            ("Library/Caches/wbad_splash", "微博开屏素材")
        ],
        "com.sina.weibolite": [
            ("Documents/wb_ad_cache", "微博轻享版广告缓存"),
            ("Library/Caches/WBAdCache", "微博广告缓存")
        ],
        "com.zhihu.ios": [
            ("Library/Caches/ZHAdCache", "知乎开屏广告缓存"),
            ("Library/Caches/ZHSplashAd", "知乎开屏广告"),
            ("Documents/ZHAdCache", "知乎广告缓存"),
            ("Library/Caches/LaunchAdCache", "知乎启动广告缓存")
        ],
        "com.netease.cloudmusic": [
            ("Library/Caches/NEAdCache", "网易云开屏广告缓存"),
            ("Library/Caches/AdCache", "网易云广告缓存"),
            ("Documents/AdCache", "网易云广告缓存")
        ],
        "com.tencent.QQMusic": [
            ("Library/Caches/QMAdCache", "QQ音乐开屏广告缓存"),
            ("Documents/QMAdCache", "QQ音乐广告缓存"),
            ("Library/Caches/TADCache", "腾讯广告缓存")
        ],
        "tv.danmaku.bilianime": [
            ("Library/Caches/SplashAd", "B站开屏广告缓存"),
            ("Library/Caches/BiliSplashAd", "B站开屏广告"),
            ("Documents/SplashAd", "B站开屏广告")
        ],
        "com.bilibili.app.in": [
            ("Library/Caches/SplashAd", "B站国际版开屏广告")
        ],
        "com.xingin.discover": [
            ("Library/Caches/XYAdCache", "小红书广告缓存"),
            ("Library/Caches/XHSSplashAd", "小红书开屏广告")
        ],
        "com.taobao.taobao4iphone": [
            ("Documents/TBDocuments/bootImagebiz", "淘宝开屏启动配置"),
            ("Documents/TBDocuments/bootImageDoc", "淘宝开屏启动缓存"),
            ("Library/Caches/TanxAd", "阿里妈妈 Tanx 广告"),
            ("Library/Caches/TanxSDK", "阿里妈妈 Tanx SDK"),
            ("Documents/SplashAd", "淘宝开屏广告")
        ],
        "com.taobao.fleamarket": [
            ("Library/Caches/TanxAd", "闲鱼 Tanx 广告缓存"),
            ("Library/Caches/SplashAd", "闲鱼开屏广告")
        ],
        "com.360buy.jdmobile": [
            ("Library/Caches/startADImage", "京东开屏广告图片"),
            ("Library/Caches/JADYun", "京东直投广告 SDK"),
            ("Library/Caches/JDAdSDK", "京东广告 SDK")
        ],
        "com.jingdong.app.mall": [
            ("Library/Caches/startADImage", "京东开屏广告图片"),
            ("Library/Caches/JADYun", "京东直投广告 SDK"),
            ("Library/Caches/JDAdSDK", "京东广告 SDK")
        ],
        "com.meituan.imeituan": [
            ("Library/Caches/MTSplashAd", "美团开屏广告"),
            ("Library/Caches/SplashAd", "美团开屏广告缓存")
        ],
        "com.dianping.dpscope": [
            ("Documents/splashes_new", "大众点评开屏广告"),
            ("Library/Caches/DPSplashAd", "大众点评开屏广告"),
            ("Library/Caches/SplashAd", "大众点评广告缓存")
        ],
        "cn.10086.app": [
            ("Library/DownloadCenter", "中国移动开屏与推广素材")
        ],
        "com.tencent.live4iphone": [
            ("Library/Caches/QAD/PreloadImageAdOrderCache", "腾讯视频 QAD 预加载广告"),
            ("Library/Caches/QAD/maxViewAdCacheFolderName", "腾讯视频 QAD 开屏闪屏广告"),
            ("Library/Caches/TADCache", "腾讯视频 TAD 广告缓存"),
            ("Documents/TADCache", "腾讯视频 TAD 文档广告缓存")
        ],
        "com.dragon.read": [
            ("Documents/TTAdSplashSimpleCache", "番茄小说开屏广告缓存")
        ],
        "ctrip.com": [
            ("Library/Caches/LoadingImages", "携程开屏启动图缓存")
        ],
        "ctrip.wireless": [
            ("Library/Caches/LoadingImages", "携程开屏启动图缓存")
        ],
        "com.autonavi.amap": [
            ("Library/Caches/AmapSplashAd", "高德开屏广告"),
            ("Library/Caches/SplashAd", "高德广告缓存")
        ],
        "com.baidu.BaiduMobile": [
            ("Library/Caches/BaiduMobAd", "百度百青藤广告"),
            ("Library/Caches/BDAdCache", "百度开屏广告缓存")
        ],
        "com.baidu.tieba": [
            ("Library/Caches/BaiduMobAd", "贴吧百青藤广告"),
            ("Library/Caches/TBAdCache", "贴吧广告缓存")
        ],
        "com.baidu.netdisk": [
            ("Library/Caches/BaiduMobAd", "网盘百青藤广告"),
            ("Library/Caches/BDSplashAd", "网盘开屏广告")
        ],
        "com.gemd.iting": [
            ("Library/Caches/XMLYAdCache", "喜马拉雅广告缓存"),
            ("Documents/XMLYAdCache", "喜马拉雅广告缓存")
        ],
        "com.hupu.games": [
            ("Library/Caches/HupuAdCache", "虎扑开屏广告")
        ],
        "com.douban.frodo": [
            ("Library/Caches/DoubanAdCache", "豆瓣开屏广告")
        ],
        "com.cainiao.cnwireless": [
            ("Library/Caches/com.pinterest.PINDiskCache.CNLaunchSplashFileDiskCache", "菜鸟开屏广告缓存")
        ]
    ]

    /// 通用广告目录名：对未列入精确表的 App，只要容器里出现这些目录也纳入候选。
    private static let genericAdNames: [(String, String)] = [
        ("Library/Caches/SplashAd", "通用开屏广告缓存"),
        ("Library/Caches/LaunchAdCache", "通用启动广告缓存"),
        ("Library/Caches/AdCache", "通用广告缓存"),
        ("Documents/AdCache", "通用广告缓存"),
        ("Library/Caches/BUAdSDK", "穿山甲广告 SDK"),
        ("Library/Caches/GDTAD", "广点通广告 SDK")
    ]

    // MARK: - 扫描

    /// 扫描全部 App 的广告缓存目标。调用方需放在后台线程。
    /// `onProgress` 在后台线程回调，界面层自行切回主线程。
    static func scanAll(apps: [SandboxApp],
                        onProgress: @escaping (Int, Int) -> Void) -> [AppEntry] {
        var result: [AppEntry] = []
        let lock = NSLock()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4   // 与缓存清理一致，避免 token LRU 抖动
        let group = DispatchGroup()
        var finished = 0

        for app in apps {
            guard !protectedBundleIDs.contains(app.bundleID), !app.isSystem else { continue }
            group.enter()
            queue.addOperation {
                defer {
                    lock.lock(); finished += 1; let done = finished; lock.unlock()
                    onProgress(done, apps.count)
                    group.leave()
                }
                guard let container = SandboxAccessService.dataPath(for: app),
                      SandboxAccessService.grant(container) else { return }
                let targets = detectTargets(for: app, container: container)
                if !targets.isEmpty {
                    let entry = AppEntry(bundleID: app.bundleID,
                                         name: app.name,
                                         containerPath: container,
                                         targets: targets)
                    lock.lock(); result.append(entry); lock.unlock()
                }
            }
        }
        group.wait()
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 检测单个 App 容器里的广告目录。
    private static func detectTargets(for app: SandboxApp, container: String) -> [Target] {
        var candidates = appAdPaths[app.bundleID] ?? []
        // 精确表没有该 App 时，补通用目录名（有精确表的以精确为准，避免误报）
        if candidates.isEmpty { candidates = genericAdNames }

        var targets: [Target] = []
        for (rel, label) in candidates {
            // 路径里任一级命中黑名单则跳过
            if rel.split(separator: "/").contains(where: { neverDescend.contains($0.lowercased()) }) {
                continue
            }
            let full = container + "/" + rel
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            // 符号链接一律跳过，不跟随
            if let attrs = try? FileManager.default.attributesOfItem(atPath: full),
               attrs[.type] as? FileAttributeType == .typeSymbolicLink { continue }
            let bytes = isDir.boolValue ? directorySize(full) : ((try? FileManager.default.attributesOfItem(atPath: full))?[.size] as? NSNumber)?.int64Value ?? 0
            let t = Target(id: full,
                           bundleID: app.bundleID,
                           appName: app.name,
                           containerPath: container,
                           relPath: rel,
                           label: label,
                           isDirectory: isDir.boolValue,
                           bytes: bytes,
                           lockState: currentLockState(full, isDirectory: isDir.boolValue))
            targets.append(t)
        }
        return targets
    }

    /// 递归统计目录大小；符号链接不跟随、不计数。有界遍历防止超大目录拖死。
    private static func directorySize(_ path: String, budget: Int = 4000) -> Int64 {
        var total: Int64 = 0
        var visited = 0
        var stack = [path]
        while let current = stack.popLast() {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: current)) ?? []
            for name in names {
                let child = current + "/" + name
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: child),
                      let type = attrs[.type] as? FileAttributeType else { continue }
                if type == .typeSymbolicLink { continue }
                visited += 1
                if visited > budget { return total }
                if type == .typeDirectory {
                    stack.append(child)
                } else if let size = attrs[.size] as? NSNumber {
                    total += size.int64Value
                }
            }
        }
        return total
    }

    // MARK: - 权限状态与锁死

    /// 读取目标当前权限状态。
    private static func currentLockState(_ path: String, isDirectory: Bool) -> Int {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let number = attrs[.posixPermissions] as? NSNumber else { return 2 }
        let mode = number.uint16Value
        let target: UInt16 = isDirectory ? 0o555 : 0o444
        return mode == target ? 1 : 0
    }

    /// 刷新一个目标的锁状态（用于界面重新读取）。
    static func refreshLockState(_ target: Target) -> Int {
        guard SandboxAccessService.grant(target.containerPath) else { return 2 }
        return currentLockState(target.fullPath, isDirectory: target.isDirectory)
    }

    /// 清空 + 锁死一批目标。每个目标都做写后读回校验，失败如实计数。
    static func lock(_ targets: [Target]) -> ActionResult {
        var result = ActionResult()
        // 按容器分组，每个容器只授权一次，避免重复 token 申请
        let grouped = Dictionary(grouping: targets, by: \.containerPath)
        for (container, items) in grouped {
            guard SandboxAccessService.grant(container) else {
                for item in items {
                    result.add(success: false,
                               "\(item.appName) · \(item.label)：授权失败（\(SandboxAccessService.lastError() ?? "未知")）")
                }
                continue
            }
            for item in items {
                applyLock(to: item, result: &result)
            }
        }
        return result
    }

    /// 对单个目标：清空物料 → 写占位符 → chmod → 读回校验。
    private static func applyLock(to t: Target, result: inout ActionResult) {
        let path = t.fullPath
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else {
            result.add(success: false, "\(t.appName) · \(t.label)：目录已不存在")
            return
        }
        // 若已锁，先恢复可写
        if currentLockState(path, isDirectory: isDir.boolValue) == 1 {
            guard chmod(path, isDirectory: isDir.boolValue, locked: false) else {
                result.add(success: false, "\(t.appName) · \(t.label)：无法解除旧锁，已跳过")
                return
            }
        }
        if isDir.boolValue {
            // 清空目录内容（保留目录本身与占位符）
            for name in (try? fm.contentsOfDirectory(atPath: path)) ?? [] {
                try? fm.removeItem(atPath: path + "/" + name)
            }
            // 写 0 字节只读占位符，防 SDK 删空目录重建
            let sentinel = path + "/" + sentinelName
            fm.createFile(atPath: sentinel, contents: Data(), attributes: nil)
            _ = chmod(sentinel, isDirectory: false, locked: true)
        } else {
            // 配置文件：清空为合法空内容（保留原扩展名语义），再只读
            try? Data().write(to: URL(fileURLWithPath: path))
        }
        // 最终 chmod + 读回校验
        let ok = chmod(path, isDirectory: isDir.boolValue, locked: true)
        let verified = currentLockState(path, isDirectory: isDir.boolValue) == 1
        if ok && verified {
            result.add(success: true, "\(t.appName) · \(t.label)：已清空并锁死")
        } else {
            result.add(success: false,
                       "\(t.appName) · \(t.label)：物料已清空，但当前签名/系统拒绝修改权限，未能锁死（可重复尝试或换签名工具）")
        }
    }

    /// chmod 封装：目录锁 0555 / 文件锁 0444；解锁 0755 / 0644。
    /// 注意：sandbox extension 下可能被拒，调用方必须读回校验。
    private static func chmod(_ path: String, isDirectory: Bool, locked: Bool) -> Bool {
        let mode: mode_t = isDirectory ? (locked ? 0o555 : 0o755) : (locked ? 0o444 : 0o644)
        return path.withCString { Darwin.chmod($0, mode) == 0 }
    }

    /// 解锁一批目标（恢复可写）。
    static func unlock(_ targets: [Target]) -> ActionResult {
        var result = ActionResult()
        let grouped = Dictionary(grouping: targets, by: \.containerPath)
        for (container, items) in grouped {
            guard SandboxAccessService.grant(container) else {
                for item in items {
                    result.add(success: false, "\(item.appName) · \(item.label)：授权失败")
                }
                continue
            }
            for t in items {
                let path = t.fullPath
                let ok = chmod(path, isDirectory: t.isDirectory, locked: false)
                // 目录里可能还有占位符，一并恢复
                if t.isDirectory {
                    let sentinel = path + "/" + sentinelName
                    if FileManager.default.fileExists(atPath: sentinel) {
                        _ = chmod(sentinel, isDirectory: false, locked: false)
                        try? FileManager.default.removeItem(atPath: sentinel)
                    }
                }
                result.add(success: ok, "\(t.appName) · \(t.label)：\(ok ? "已解锁恢复可写" : "解锁失败（权限被拒）")")
            }
        }
        return result
    }

    /// 仅清空物料，不改权限。
    static func clean(_ targets: [Target]) -> ActionResult {
        var result = ActionResult()
        let grouped = Dictionary(grouping: targets, by: \.containerPath)
        for (container, items) in grouped {
            guard SandboxAccessService.grant(container) else {
                for item in items { result.add(success: false, "\(item.appName) · \(item.label)：授权失败") }
                continue
            }
            for t in items {
                let fm = FileManager.default
                if t.isDirectory {
                    var cleared: Int64 = 0
                    for name in (try? fm.contentsOfDirectory(atPath: t.fullPath)) ?? [] {
                        let child = t.fullPath + "/" + name
                        cleared += directorySize(child)
                        try? fm.removeItem(atPath: child)
                    }
                    result.add(success: true, "\(t.appName) · \(t.label)：已清空约 \(formatBytes(cleared))")
                } else {
                    let ok = (try? Data().write(to: URL(fileURLWithPath: t.fullPath))) != nil
                    result.add(success: ok, "\(t.appName) · \(t.label)：\(ok ? "已清空配置文件" : "清空失败")")
                }
            }
        }
        return result
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
    }
}
