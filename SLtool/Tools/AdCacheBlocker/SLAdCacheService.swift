import Foundation

// MARK: - 用户自定义规则（自定义监控路径 + 白名单）

extension Notification.Name {
    /// 规则变更通知：管理页保存后发出，广告锁死页收到后重新扫描。
    static let adCacheRulesDidChange = Notification.Name("SLAdCacheRulesDidChange")
}

/// 用户自定义规则的持久化 Store：对标上游 CustomAdWatchStore + 白名单机制。
/// - 自定义监控路径：手动添加任意相对路径长期盯着，覆盖非主流 SDK 扫不到的情况。
/// - 白名单：按 App 或按「App + 相对路径」排除，避免误伤用户数据。
/// 规则存 UserDefaults（JSON），键名带版本号便于后续迁移；变更时发通知让页面重扫。
final class SLAdWatchRules {
    static let shared = SLAdWatchRules()

    private let defaults: UserDefaults
    private let watchKey = "sl.adlock.customWatch.v1"
    private let whiteKey = "sl.adlock.whitelist.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    struct WatchPath: Codable, Identifiable, Hashable {
        var id: String { "\(bundleID)|\(relPath)" }
        /// 为空表示对所有 App 生效；否则只对该 bundleID 生效。
        var bundleID: String
        /// 相对容器根的路径，如 `Library/Caches/MyAdCache`。
        var relPath: String
        var label: String
        var enabled: Bool = true
    }

    struct WhitelistEntry: Codable, Identifiable, Hashable {
        /// 原始规则串：纯 bundleID = 整个 App；`bundleID|relPath` = 精确路径。
        var id: String { raw }
        var raw: String
        var note: String = ""
    }

    var watchPaths: [WatchPath] {
        get { load([WatchPath].self, watchKey) ?? [] }
        set {
            save(newValue, watchKey)
            NotificationCenter.default.post(name: .adCacheRulesDidChange, object: nil)
        }
    }

    var whitelist: [WhitelistEntry] {
        get { load([WhitelistEntry].self, whiteKey) ?? [] }
        set {
            save(newValue, whiteKey)
            NotificationCenter.default.post(name: .adCacheRulesDidChange, object: nil)
        }
    }

    /// 扫描期用的只读快照，避免每个条目反复解 JSON。
    struct Snapshot {
        let watches: [WatchPath]
        let whites: Set<String>

        func isAppWhite(_ bundleID: String) -> Bool { whites.contains(bundleID) }

        func isPathWhite(bundleID: String, relPath: String) -> Bool {
            whites.contains(bundleID) || whites.contains(bundleID + "|" + relPath)
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(watches: watchPaths.filter { $0.enabled },
                 whites: Set(whitelist.map { $0.raw }))
    }

    private func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
    }
}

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

    /// 目录名黑名单：即便命中关键词也绝不进入，避免误伤快照/WebKit/用户数据。
    /// 与上游对齐，覆盖系统快照、下载、数据库等敏感目录。
    private static let neverDescend: Set<String> = [
        "splashboard", "webkit", "fscacheddata", "com.apple.nsurlsessiond",
        "cookies", "httpstorages", "preferences", "saved application state",
        "cloudkit", "snapshots", "flutter_assets", "downloads", "download",
        "uploads", "upload", "preload", "shaders", "shadercache", "metadata",
        "payload", "avatars", "database", "databases"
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

    /// 主流广告 SDK 目录名（小写）→ 中文标注。移植自上游，覆盖国内/海外主流 SDK。
    /// 递归浅扫描时按目录名精确命中，不再依赖固定相对路径。
    private static let adSDKNames: [String: String] = [
        "ksadsdk": "快手广告 SDK", "ksadcache": "快手广告缓存", "ksad_cache": "快手广告缓存",
        "com.kwad.sdk": "快手联盟", "kwadsdk": "快手联盟 SDK",
        "buadsdk": "穿山甲广告 SDK", "csjadsdk": "穿山甲广告 SDK", "csjadcache": "穿山甲广告缓存",
        "pangle_sdk": "穿山甲 Pangle SDK", "panglesdk": "穿山甲 Pangle SDK",
        "bytedancead": "字节广告缓存", "ttadsdk": "字节穿山甲 SDK", "pangolinad": "穿山甲广告缓存",
        "gromoread": "GroMore 聚合广告",
        "gdtmobsdk": "腾讯优量汇 SDK", "gdt_splash": "优量汇开屏缓存", "gdtsplash": "优量汇开屏缓存",
        "gdtadcache": "优量汇广告缓存", "gdtnetcache": "优量汇网络缓存", "tadcache": "腾讯广告缓存",
        "tencentad": "腾讯广告缓存", "qq_ad_cache": "腾讯广告缓存", "ylhadsdk": "优量汇广告 SDK",
        "baidumobad": "百度百青藤广告", "bd_ad_cache": "百度广告缓存", "baidusplashad": "百度开屏广告",
        "bdsplashad": "开屏广告缓存", "beizisdk": "倍孜开屏广告", "beiziad": "倍孜广告缓存",
        "octopusad": "章鱼广告", "jadyun": "京东直投广告", "jdadsdk": "京东广告 SDK",
        "startadimage": "开屏广告图片缓存", "ttadsplashsimplecache": "穿山甲开屏广告缓存",
        "sigmob": "Sigmob 广告 SDK", "windadsdk": "WindAd 广告", "windad": "WindAd 广告缓存",
        "anythinksdk": "TopOn 聚合广告", "toponsdk": "TopOn 聚合广告 SDK", "tradplus": "TradPlus 聚合广告",
        "mintegral": "Mintegral 广告 SDK", "mtgadcache": "Mintegral 广告缓存",
        "tanxad": "阿里妈妈 Tanx 广告", "tanxsdk": "阿里妈妈 Tanx SDK",
        "sakuraad": "樱花广告 SDK", "ubixad": "优比客思广告", "qumengad": "趣盟广告",
        "googlemobileads": "Google Mobile Ads", "gadcache": "Google AdMob 缓存",
        "unityads": "Unity Ads 缓存", "unityadscache": "Unity Ads 缓存",
        "vunglecache": "Vungle 广告缓存", "vungle_cache": "Vungle 广告缓存",
        "applovin": "AppLovin 广告缓存", "chartboost": "Chartboost 广告缓存",
        "inmobicache": "InMobi 广告缓存", "ironsource": "ironSource 广告缓存",
        "splashad": "开屏广告缓存", "splashads": "开屏广告缓存", "splashadcache": "开屏广告缓存",
        "splash_ad": "开屏广告缓存", "splash_ads": "开屏广告缓存", "splashscreenad": "开屏广告缓存",
        "launchad": "启动开屏广告", "launchads": "启动开屏广告", "launchadcache": "启动广告缓存",
        "launch_ad": "启动广告缓存", "xhlaunchadcache": "XHLaunchAd 开屏广告", "xhlaunchad": "XHLaunchAd 开屏广告",
        "jwlaunchad": "JWLaunchAd 开屏广告", "openscreenad": "开屏广告目录", "open_screen_ad": "开屏广告目录",
        "adsplash": "开屏广告目录", "adcache": "应用内广告缓存", "adscache": "应用内广告缓存",
        "ad_cache": "应用内广告缓存", "ads_cache": "应用内广告缓存", "advertisingcache": "广告缓存目录",
        "startupad": "启动广告缓存", "startupads": "启动广告缓存", "bootad": "开机广告缓存",
        "wb_ad_cache": "微博开屏广告缓存", "wbadcache": "微博广告缓存", "zhadcache": "知乎广告缓存",
        "xyadcache": "小红书广告缓存", "qmadcache": "QQ音乐广告缓存", "xmlyadcache": "喜马拉雅广告缓存",
        "com.pinterest.pindiskcache.cnlaunchsplashfilediskcache": "菜鸟开屏广告缓存"
    ]

    /// 开屏广告配置文件名（小写）→ 中文标注。
    private static let adConfigFiles: [String: String] = [
        "splash_ad.json": "开屏广告配置", "splashad.json": "开屏广告配置",
        "splash_ads.json": "开屏广告配置", "splash_cache.json": "开屏广告索引",
        "launch_ad.json": "启动广告配置", "launchad.json": "启动广告配置",
        "open_screen_ad.json": "开屏广告配置", "ad_splash.json": "开屏广告配置",
        "wb_splash_ad.json": "微博开屏配置", "splash_ad.plist": "开屏广告配置",
        "splashad.plist": "开屏广告配置", "launch_ad.plist": "启动广告配置",
        "xhlaunchad.plist": "XHLaunchAd 配置", "ad_splash.plist": "开屏广告配置",
        "wb_ad_cache.plist": "微博广告配置"
    ]

    /// 分词后含 ad/ads 且带这些修饰词的目录名也算广告目录（如 adBanner、splash_v2）。
    private static let adModifierTokens: Set<String> = ["sdk", "splash", "launch", "cache", "banner", "interstitial", "mob"]

    // MARK: - 扫描

    /// 扫描全部 App 的广告缓存目标。调用方需放在后台线程。
    /// `onProgress` 在后台线程回调，界面层自行切回主线程。
    static func scanAll(apps: [SandboxApp],
                        onProgress: @escaping (Int, Int) -> Void) -> [AppEntry] {
        var result: [AppEntry] = []
        // 规则快照只解一次 JSON：白名单在入口就排除，自定义路径在 detectTargets 里补扫。
        let rules = SLAdWatchRules.shared.snapshot()
        let lock = NSLock()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4   // 与缓存清理一致，避免 token LRU 抖动
        let group = DispatchGroup()
        var finished = 0

        // 扫描单元：用户 App 数据容器 + 非系统 AppGroup 共享容器。
        // 国内 App 常把广告素材放进 AppGroup，只扫主容器会漏掉一大类。
        struct Unit { let bundleID: String; let name: String; let container: String }
        var units: [Unit] = []
        for app in apps where !protectedBundleIDs.contains(app.bundleID)
                          && !app.isSystem
                          && !rules.isAppWhite(app.bundleID) {
            guard let c = SandboxAccessService.dataPath(for: app) else { continue }
            units.append(Unit(bundleID: app.bundleID, name: app.name, container: c))
        }
        // AppGroup 容器快速枚举（name 为空、秒级），仅纳入非 group.com.apple.* 的第三方组。
        let groupRoot = "/private/var/mobile/Containers/Shared/AppGroup"
        for g in SandboxAccessService.containersQuick(under: groupRoot) where !g.isSystemApp {
            let groupID = g.identifier.isEmpty ? g.path : g.identifier
            if rules.isAppWhite(groupID) { continue }
            units.append(Unit(bundleID: groupID, name: g.displayName, container: g.path))
        }

        let total = units.count
        for unit in units {
            group.enter()
            queue.addOperation {
                defer {
                    lock.lock(); finished += 1; let done = finished; lock.unlock()
                    onProgress(done, total)
                    group.leave()
                }
                guard SandboxAccessService.grant(unit.container) else { return }
                let app = SandboxApp(bundleID: unit.bundleID, name: unit.name,
                                     dataPath: unit.container, isSystem: false)
                let targets = detectTargets(for: app, container: unit.container, rules: rules)
                if !targets.isEmpty {
                    let entry = AppEntry(bundleID: unit.bundleID,
                                         name: unit.name,
                                         containerPath: unit.container,
                                         targets: targets)
                    lock.lock(); result.append(entry); lock.unlock()
                }
            }
        }
        group.wait()
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 检测单个 App 容器里的广告目录。
    /// Pass A：按精确路径表（已知 App 的专属开屏目录）。
    /// Pass B：对标准子目录做递归浅扫描，按 SDK 目录名/配置文件名关键词命中——
    ///         这是覆盖 500 个 App 的关键：不再只认表里那几十个固定路径。
    /// Pass C：用户自定义监控路径（含非主流 SDK），命中即收录。
    /// 白名单在每一 Pass 都生效，避免内置表/自定路径误伤已加白的 App 或路径。
    private static func detectTargets(for app: SandboxApp,
                                      container: String,
                                      rules: SLAdWatchRules.Snapshot) -> [Target] {
        var targets: [Target] = []
        var seen = Set<String>()

        // Pass A：专属精确路径
        for (rel, label) in appAdPaths[app.bundleID] ?? [] {
            if rules.isPathWhite(bundleID: app.bundleID, relPath: rel) { continue }
            if rel.split(separator: "/").contains(where: { neverDescend.contains($0.lowercased()) }) {
                continue
            }
            if let t = makeTarget(app: app, container: container, rel: rel, label: label) {
                seen.insert(t.fullPath)
                targets.append(t)
            }
        }

        // Pass B：递归浅扫描（Documents / Library/Caches / Library/Application Support / tmp）
        let roots = ["Documents", "Library/Caches", "Library/Application Support", "tmp"]
        var budget = 800  // 每 App 最多访问 800 个条目，防止超大容器拖死扫描
        for root in roots {
            shallowScan(dir: container + "/" + root,
                        container: container,
                        app: app,
                        depth: 1,
                        maxDepth: 3,
                        seen: &seen,
                        results: &targets,
                        budget: &budget,
                        rules: rules)
        }

        // Pass C：用户自定义监控路径（bundleID 为空则对所有 App 生效）
        for rule in rules.watches where rule.bundleID.isEmpty || rule.bundleID == app.bundleID {
            let rel = rule.relPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rel.isEmpty else { continue }
            if rules.isPathWhite(bundleID: app.bundleID, relPath: rel) { continue }
            if rel.split(separator: "/").contains(where: { neverDescend.contains($0.lowercased()) }) {
                continue
            }
            let full = container + "/" + rel
            if !seen.contains(full),
               let t = makeTarget(app: app, container: container, rel: rel, label: rule.label) {
                seen.insert(full)
                targets.append(t)
            }
        }
        return targets
    }

    /// 从命中的相对路径构造 Target（存在且非符号链接才返回）。
    private static func makeTarget(app: SandboxApp, container: String, rel: String, label: String) -> Target? {
        let full = container + "/" + rel
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else { return nil }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: full),
           attrs[.type] as? FileAttributeType == .typeSymbolicLink { return nil }
        let bytes = isDir.boolValue
            ? directorySize(full)
            : ((try? FileManager.default.attributesOfItem(atPath: full))?[.size] as? NSNumber)?.int64Value ?? 0
        return Target(id: full,
                      bundleID: app.bundleID,
                      appName: app.name,
                      containerPath: container,
                      relPath: rel,
                      label: label,
                      isDirectory: isDir.boolValue,
                      bytes: bytes,
                      lockState: currentLockState(full, isDirectory: isDir.boolValue))
    }

    /// 递归浅扫描目录：按目录名/文件名关键词识别广告缓存，命中即收录且不再深入。
    /// 有界深度与访问预算，避免超大容器拖死扫描。
    private static func shallowScan(dir: String,
                                    container: String,
                                    app: SandboxApp,
                                    depth: Int,
                                    maxDepth: Int,
                                    seen: inout Set<String>,
                                    results: inout [Target],
                                    budget: inout Int,
                                    rules: SLAdWatchRules.Snapshot) {
        guard depth <= maxDepth, budget > 0 else { return }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
        for name in names {
            if budget <= 0 { return }
            if name.hasPrefix(".") { continue }
            let lower = name.lowercased()
            if neverDescend.contains(lower) { continue }
            let full = dir + "/" + name
            let isDir: Bool
            if let attrs = try? fm.attributesOfItem(atPath: full),
               let type = attrs[.type] as? FileAttributeType {
                if type == .typeSymbolicLink { continue }
                isDir = (type == .typeDirectory)
            } else { continue }
            budget -= 1

            let label: String?
            if isDir {
                label = classifyAdFolder(name)
            } else {
                label = adConfigFiles[lower]
            }
            if let label {
                let rel = relativePath(full, container: container)
                if !rules.isPathWhite(bundleID: app.bundleID, relPath: rel),
                   !seen.contains(full),
                   let t = makeTarget(app: app, container: container,
                                      rel: rel, label: label) {
                    seen.insert(full)
                    results.append(t)
                }
                continue // 命中即收录，不再深入该目录
            }
            if isDir, depth < maxDepth {
                shallowScan(dir: full, container: container, app: app,
                            depth: depth + 1, maxDepth: maxDepth,
                            seen: &seen, results: &results, budget: &budget,
                            rules: rules)
            }
        }
    }

    /// 计算相对容器根的路径（用于 Target.relPath）。
    private static func relativePath(_ full: String, container: String) -> String {
        let prefix = container + "/"
        return full.hasPrefix(prefix) ? String(full.dropFirst(prefix.count)) : (full as NSString).lastPathComponent
    }

    /// 目录名分类：精确 SDK 名命中，或分词后含 ad/ads + 修饰词。
    private static func classifyAdFolder(_ name: String) -> String? {
        let lower = name.lowercased()
        if neverDescend.contains(lower) { return nil }
        if let exact = adSDKNames[lower] { return exact }
        let tokens = splitBoundaryTokens(name)
        guard tokens.contains("ad") || tokens.contains("ads") else { return nil }
        if tokens.contains(where: { adModifierTokens.contains($0) }) {
            return "广告缓存目录 (\(name))"
        }
        return nil
    }

    /// 按 `_ - . 空格` 与驼峰边界分词，避免子串误判（如 load 里的 ad）。
    private static func splitBoundaryTokens(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        let scalars = Array(raw.unicodeScalars)
        for i in scalars.indices {
            let s = scalars[i]
            if s == "_" || s == "-" || s == "." || s == " " {
                if !current.isEmpty { tokens.append(current.lowercased()); current.removeAll() }
                continue
            }
            let isUpper = s.value >= 65 && s.value <= 90
            if isUpper && !current.isEmpty {
                let prev = scalars[i - 1]
                let prevLower = prev.value >= 97 && prev.value <= 122
                let nextLower = i + 1 < scalars.count && scalars[i + 1].value >= 97 && scalars[i + 1].value <= 122
                if prevLower || nextLower { tokens.append(current.lowercased()); current.removeAll() }
            }
            current.unicodeScalars.append(s)
        }
        if !current.isEmpty { tokens.append(current.lowercased()) }
        return tokens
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
