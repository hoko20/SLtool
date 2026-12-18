import Foundation
import SwiftUI
import UIKit
import ZIPFoundation

/// 导入同名应用时的选择（与 LiveContainer 一致：不静默覆盖，先问用户）
enum ContainerImportPolicy: String {
    /// 覆盖现有副本：保留它的数据容器（LCDataUUID 不变），只换 App 包
    case overwrite
    /// 再存一份：新目录、新数据容器，两份可以各自登录各自的账号
    case keepBoth
}

/// 从 IPA 里先读出来的一点点信息：够用来问「已存在，覆盖还是新建」
struct ContainerIPAMeta {
    let bundleIdentifier: String
    let name: String
    let version: String
}

/// 单个应用的启动方式。
enum ContainerLaunchMode: String, Codable, CaseIterable, Identifiable {
    /// 经典：宿主重签后自重启，guest 接管当前进程，全屏运行。
    case classic
    /// 独立窗口：LiveProcess.appex 起子进程，宿主里托管可拖动的虚拟窗口。
    case window

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: return "经典（全屏）"
        case .window: return "独立窗口"
        }
    }
}

/// 容器里的一个应用（已解包到 App 私有目录）
struct ContainerApp: Codable, Identifiable, Hashable {
    var bundleIdentifier: String
    var name: String
    var version: String
    var buildVersion: String
    var executable: String
    var folder: String
    /// 老版本把原图存在这里；迁移后置空，只保留磁盘缩略图。
    var icon: Data?
    /// 图标缩略图文件名（存在 <容器>/<folder>/ 下）。
    var iconFile: String? = nil
    var sizeBytes: Int64
    var importedAt: Date

    // 以下字段都是后加的，全部可选：老版本存下来的 JSON 里没有这些键，
    // 合成 Codable 对可选值走 decodeIfPresent，不会因此整条记录解码失败。
    /// guest 数据容器 UUID（写在 LCAppInfo.plist 的 LCDataUUID）。
    /// 导入时就生成，所以「打开数据文件夹」在第一次启动前也能用。
    var dataUUID: String? = nil
    /// 最近一次在容器里打开的时间（「上次打开」排序用）
    var lastOpenedAt: Date? = nil
    /// 累计打开次数
    var openCount: Int? = nil
    /// 卡片主色（#RRGGBB，导入时从图标里取一次）
    var tintHex: String? = nil
    /// 自定义排序位置（仅 sortOrder == .custom 时使用）
    var manualIndex: Int? = nil
    /// 收藏：任何排序方式下都置顶
    var favorite: Bool? = nil
    /// 无插件启动：用于判断启动崩溃是不是插件引起的（A/B 开关）
    var noTweaks: Bool? = nil
    /// 这个应用的启动方式。nil = 跟随全局设置。
    var launchMode: ContainerLaunchMode? = nil
    /// 用户在列表里改的名字。nil / 空串 = 使用 IPA 自带的名称。
    var displayName: String? = nil
    /// 启动前是否尝试给宿主启用 JIT（只影响经典启动）。nil = 不启用。
    var launchWithJIT: Bool? = nil
    /// 应用锁：启动前要求设备密码 / 生物识别，验证失败不进入应用。
    var locked: Bool? = nil
    /// 在列表中隐藏。只有开启应用锁后才允许，避免应用被藏起来又无需验证。
    var hidden: Bool? = nil

    // id 不能只用 bundleIdentifier：旧版本/恢复备份可能留下同一 bundleID 的两条记录，
    // ForEach 遇到重复 id 会原地复用行 —— 表现就是「删掉一条它还显示」。
    var id: String { "\(folder)#\(Int(importedAt.timeIntervalSince1970))" }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    /// 界面显示名：用户改过就用改过的，没改就用 IPA 里的名称。
    var title: String {
        let custom = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? name : custom
    }

    var rootDirectoryName: String {
        bundleIdentifier.components(separatedBy: ".").last ?? bundleIdentifier
    }
}

/// 容器应用库：负责导入、归档、删除。
/// 运行 guest 应用需要 LiveContainer 运行时，第二阶段接入。
@MainActor
final class ContainerManager: ObservableObject {
    static let shared = ContainerManager()

    @Published private(set) var apps: [ContainerApp] = []
    @Published private(set) var importing = false
    /// 正在导入的文件名，界面上显示「正在导入 xxx」而不是干等
    @Published private(set) var importingName: String?
    /// 导入进度（0...1）。nil = 还在枚举条目、无法确定总量，界面用不确定进度。
    /// 大包逐条解压时给出真实百分比，避免"显示框在转但不知道还要多久"。
    @Published private(set) var importProgress: Double? = nil
    /// 导入进度游标（0...1，单调递增）。解压在后台用 fire-and-forget 的主线程 Task 汇报，
    /// 这些 Task 会乱序到达；游标只接受更大的值，保证进度条只涨不跌（修复 98%→90% 回跳）。
    private var importProgressCursor: Double = 0
    /// 每次导入 +1。上一轮导入迟到的汇报 Task 代次对不上会被丢弃，
    /// 避免把旧导入的进度写进新一轮（也是回跳/到不了 100% 的来源之一）。
    private var importGeneration: UInt64 = 0
    /// 最近一次导入的预检提示（不阻断导入，但要在界面上说得出来）
    @Published var lastPreflightWarnings: [String] = []
    /// 列表排序方式（与 LiveContainer 的排序菜单一致），选择会持久化
    @Published var sortOrder: ContainerSortOrder = .default {
        didSet {
            guard oldValue != sortOrder else { return }
            store.write(sortOrder.rawValue, to: sortKey)
        }
    }

    private let store = Store.shared
    private let storeKey = "container.apps"
    private let sortKey = "container.sort"
    /// 最近一次启动前的插件签名结果，写进启动快照便于定位 mmap 失败
    private var lastTweakSignSummary: String?

    var root: URL { AppPaths.container }

    /// guest 数据容器的根：~/Documents/Data/Application/<LCDataUUID>
    private var dataRoot: URL {
        AppPaths.documents.appendingPathComponent("Data/Application", isDirectory: true)
    }

    private init() {
        var loaded = store.read([ContainerApp].self, from: storeKey) ?? []
        // 按 folder 去重（保留最新导入的一条）。这是"删除后它还在"的另一个来源：
        // 重复记录会让列表出现两行完全相同、id 冲突，删一行另一行立刻顶上。
        var seen = Set<String>()
        loaded = loaded.filter { seen.insert($0.folder).inserted }
        // 老数据把原图存在 JSON 里，启动时会全量解码。这里一次性落成缩略图，
        // 之后列表/网格只按需读文件，应用多的时候内存差别很明显。
        let migrated = ContainerManager.migrateIcons(loaded)
        apps = migrated.apps
        if migrated.changed {
            store.write(apps, to: storeKey)
        }
        if let raw = store.read(String.self, from: sortKey),
           let order = ContainerSortOrder(rawValue: raw) {
            sortOrder = order
        }
        // 旧版本允许把根目录插件勾到单个 App 上，运行时会把同一个插件加载两次。
        // 启动时统一清掉这类链接（根目录插件本来就是全局生效的）。
        AppTweakStore.pruneGlobalAppLinks()
        // 顺带清掉因全局禁用/删除而悬空的旧链接，避免 guest 启动时反复 dlopen 失败。
        AppTweakStore.pruneBrokenLinks()
    }

    /// 把 JSON 里的原图迁移成磁盘缩略图。只处理还没迁移过的记录；
    /// 目录已不存在的记录直接跳过，避免写到别处。
    private static func migrateIcons(_ list: [ContainerApp]) -> (apps: [ContainerApp], changed: Bool) {
        var result = list
        var changed = false
        for index in result.indices {
            guard result[index].iconFile == nil, let legacy = result[index].icon else { continue }
            let directory = AppPaths.container.appendingPathComponent(result[index].folder, isDirectory: true)
            guard FileManager.default.fileExists(atPath: directory.path),
                  let name = ContainerIconStore.writeThumbnail(from: legacy, into: directory) else { continue }
            result[index].iconFile = name
            result[index].icon = nil
            changed = true
        }
        return (result, changed)
    }

    var totalSizeText: String {
        ByteCountFormatter.string(fromByteCount: apps.reduce(0) { $0 + $1.sizeBytes }, countStyle: .file)
    }

    /// 按当前排序规则排好的列表（界面只用这个，apps 保持导入顺序）
    var visibleApps: [ContainerApp] {
        sortOrder.apply(to: apps)
    }

    /// - Parameter target: 用户明确选中的那份副本。同 bundle id 可以有多份，
    ///   覆盖时必须只替换这一份；不传时才退回「第一个同 id 的」（快捷指令等无 UI 场景）。
    @discardableResult
    func importApp(from url: URL,
                   policy: ContainerImportPolicy = .overwrite,
                   target: ContainerApp? = nil,
                   bundleIdentifier: String? = nil) async throws -> ContainerApp {
        importingName = url.deletingPathExtension().lastPathComponent
        importProgress = nil
        withAnimation(.easeOut(duration: 0.2)) { importing = true }
        defer {
            withAnimation(.easeOut(duration: 0.22)) {
                importing = false
                importingName = nil
                importProgress = nil
            }
        }

        let root = self.root

        // 用户点「覆盖现有」时带着他选中的那一份；同 id 的其它副本必须原样保留。
        // 之前这里按 bundleIdentifier 一次性 removeAll，三份同款覆盖完只剩一份。
        let fallbackTarget = bundleIdentifier.flatMap { id in
            apps.first(where: { $0.bundleIdentifier == id })
        }
        let replaceTarget: ContainerApp? = policy == .overwrite
            ? (target ?? fallbackTarget)
            : nil

        // 解包前先做结构 / 架构 / 系统版本预检。失败在这里抛出，
        // 不会留下半个解包目录；警告只记录，导入继续。
        let warnings = try await Task.detached(priority: .utility) {
            try IPAPreflight.check(url)
        }.value
        lastPreflightWarnings = warnings.warnings

        // 解包、移动、统计体积都比较重，放到后台线程，避免界面卡住。
        // 进度闭环（修复「98% 又回跳 90%、到不了 100%」）：
        //  1) progress 收到的就是最终 0...1 比例，调用方自己算阶段，闭包内不再乘系数；
        //  2) 单调递增游标：解压用 fire-and-forget 的主线程 Task 汇报，Task 会乱序到达，
        //     迟到的低值一律丢弃，进度条只涨不跌；
        //  3) 代次保护：上一轮导入迟到的 Task 代次对不上会被丢弃，不污染新一轮。
        let generation = self.importGeneration + 1
        self.importGeneration = generation
        self.importProgressCursor = 0
        let progress: @MainActor (Double) -> Void = { [weak self] finalValue in
            guard let self, self.importGeneration == generation else { return }
            let clamped = min(max(finalValue, 0), 1)
            guard clamped >= self.importProgressCursor else { return }
            self.importProgressCursor = clamped
            self.importProgress = clamped
        }
        // 进度条前 80% 给解压，后 20% 留给"前置容器化 + 签名"（对齐 LiveContainer：
        // 它把 signApp 的 NSProgress 挂到 installProgress 的 pendingUnitCount=20）。
        // extract 报的是解压阶段 0...1，在这一层乘 0.8；prewarm 直接报 0.82...1.0。
        let extractProgress: @MainActor (Double) -> Void = { value in
            progress(value * 0.8)
        }
        let record = try await Task.detached(priority: .userInitiated) {
            try ContainerManager.extract(from: url,
                                         root: root,
                                         policy: policy,
                                         targetFolder: replaceTarget?.folder,
                                         progress: extractProgress)
        }.value
        // 覆盖导入时 folder 不变，必须清掉旧图标缓存，否则列表还显示上一版图标。
        ContainerIconStore.invalidate(folder: record.folder)

        // 覆盖安装不该把「上次打开 / 打开次数 / 自定义排序位置」清零 ——
        // 那些是用户视角的属性，不是这一份应用包的属性。
        var merged = record
        if let previous = replaceTarget {
            merged.lastOpenedAt = previous.lastOpenedAt
            merged.openCount = previous.openCount
            merged.manualIndex = previous.manualIndex
            merged.favorite = previous.favorite
            merged.noTweaks = previous.noTweaks
        }

        // 数据容器里的 LCContainerInfo.plist（钥匙串组）在导入时就定下来，
        // 第一次启动前就能读到稳定编号。
        ensureContainerInfo(for: merged)

        // 前置容器化 + 签名（对齐 LiveContainer 的导入流程）：把 dylibify 和全包重签
        // 放进导入进度条的最后 20%，而不是留到用户点"启动"那一刻。这样导入完成后
        // 包已经是"已 patch + 已签名 + cdhash 落盘"状态，启动直接走 ensureSigned 快路径，
        // 不再出现"点启动转几秒"和首启黑屏。失败不阻断导入：启动路径仍有完整兜底。
        await prewarmImportedApp(merged, account: AppModel.shared.account, progress: progress)

        withAnimation(.snappy(duration: 0.32)) {
            // 只摘掉被替换的那一目标记录；同 bundle id 的其它副本保持独立。
            // 用 id（folder + importedAt）而不是 bundleIdentifier 做匹配。
            let replaceID = replaceTarget?.id
            apps.removeAll { app in
                app.folder == record.folder || (replaceID != nil && app.id == replaceID!)
            }
            apps.insert(merged, at: 0)
        }
        save()
        LogStore.shared.info("容器导入：\(record.name) \(record.version)（\(policy == .overwrite ? "覆盖" : "新建副本")）")
        return merged
    }

    /// 导入完成前在后台做掉 dylibify + 全包重签，让首次启动直接命中快路径。
    /// 对应 LiveContainer 在导入流程里同步执行 patchExecAndSignIfNeed 的做法。
    /// 进度映射到 0.8~1.0；失败只记日志、不阻断导入（启动路径有完整兜底）。
    /// 加密包已在 IPAPreflight 拒收，这里不再尝试就地解密。
    private func prewarmImportedApp(_ app: ContainerApp,
                                    account: AccountState?,
                                    progress: @escaping @MainActor (Double) -> Void) async {
        guard let bundle = appBundleURL(for: app) else { return }
        let pristine = pristineExecutable(for: app)
        let bundleID = app.bundleIdentifier
        let folder = app.folder
        let title = app.title

        await Task.detached(priority: .utility) {
            await progress(0.82)
            // 1. dylibify（幂等；新包是原始 Mach-O，这一步会把 filetype 改成 MH_DYLIB 并注入 tweak loader）
            guard (try? SLContainerRuntime.prepareGuest(atPath: bundle.path,
                                                        bundleID: bundleID,
                                                        selectedKey: folder)) != nil else {
                LogStore.shared.warn("\(title) 前置容器化：dylibify 失败，启动时重试")
                await progress(1.0)
                return
            }
            await progress(0.9)
            // 2. 签名：需要证书身份才做，否则交给启动路径（未登录/无证书时 LC 也允许未签名导入）。
            guard account != nil else {
                LogStore.shared.info("\(title) 前置容器化：无证书，跳过签名")
                await progress(1.0)
                return
            }
            do {
                try await ContainerSigner.ensureSigned(bundleURL: bundle,
                                                       bundleID: bundleID,
                                                       account: account,
                                                       pristineExecutable: pristine,
                                                       reprepare: {
                    _ = try SLContainerRuntime.prepareGuest(atPath: bundle.path,
                                                            bundleID: bundleID,
                                                            selectedKey: folder)
                })
                LogStore.shared.info("\(title) 前置容器化：dylibify + 签名完成，启动可直接进入")
            } catch {
                LogStore.shared.warn("\(title) 前置容器化签名失败，启动时重试：\(error.localizedDescription)")
            }
            await progress(1.0)
        }.value
    }

    /// 容器里是否已经有同一个 bundle id 的应用
    func existingApp(bundleIdentifier: String) -> ContainerApp? {
        apps.first { $0.bundleIdentifier == bundleIdentifier }
    }

    // MARK: - 列表交互（排序 / 打开记录）

    /// 记一次「在容器里打开」。写在 launchGuest 之前落盘：
    /// 那一步会重启进程，异步写会丢。
    func markOpened(_ app: ContainerApp) {
        guard let index = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[index].lastOpenedAt = Date()
        apps[index].openCount = (apps[index].openCount ?? 0) + 1
        save()
    }

    /// 收藏置顶。收藏只是用户视角的标记，覆盖安装不应清掉它。
    func toggleFavorite(_ app: ContainerApp) {
        guard let index = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[index].favorite = app.favorite != true
        save()
    }

    /// 设置单个应用的启动方式。传 nil 表示跟随全局设置。
    func setLaunchMode(_ mode: ContainerLaunchMode?, for app: ContainerApp) {
        guard let index = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[index].launchMode = mode
        save()
    }

    /// 重命名：只改列表里显示的名称，空字符串恢复 IPA 自带的名称。
    func rename(_ app: ContainerApp, to name: String) {
        guard let index = apps.firstIndex(where: { $0.id == app.id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        apps[index].displayName = trimmed.isEmpty ? nil : trimmed
        save()
    }

    /// 带 JIT 启动（仅经典启动生效）。实际启用失败时会在 launch 里自动回退 JITLess。
    func setLaunchWithJIT(_ enabled: Bool, for app: ContainerApp) {
        guard let index = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[index].launchWithJIT = enabled ? true : nil
        save()
    }

    /// 应用锁：开启后每次启动前都要通过设备密码 / 生物识别。
    func setLocked(_ enabled: Bool, for app: ContainerApp) {
        guard let index = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[index].locked = enabled ? true : nil
        // 隐藏提供的保护依赖应用锁。关锁时一并取消隐藏，否则应用会从列表消失、
        // 又不需要验证，用户就再也找不回来了。
        if !enabled {
            apps[index].hidden = nil
        }
        save()
    }

    /// 在列表中隐藏。只有开了应用锁才允许，保护强度与验证保持一致。
    func setHidden(_ enabled: Bool, for app: ContainerApp) {
        guard let index = apps.firstIndex(where: { $0.id == app.id }) else { return }
        guard apps[index].locked == true else { return }
        apps[index].hidden = enabled ? true : nil
        save()
    }

    /// 自定义排序里上移 / 下移一格。第一次移动时先把当前顺序固化成 manualIndex，
    /// 否则从「名称升序」切到「自定义」会看到列表瞬间乱掉。
    func move(_ app: ContainerApp, by delta: Int) {
        var list = visibleApps
        guard let index = list.firstIndex(where: { $0.id == app.id }) else { return }
        let target = index + delta
        guard list.indices.contains(target), index != target else { return }
        list.swapAt(index, target)
        for (position, item) in list.enumerated() {
            if let storage = apps.firstIndex(where: { $0.id == item.id }) {
                apps[storage].manualIndex = position
            }
        }
        sortOrder = .custom
        objectWillChange.send()
        save()
    }

    // MARK: - guest 数据目录

    /// 应用自身所在目录（<容器>/<folder>）
    func containerDirectory(for app: ContainerApp) -> URL {
        root.appendingPathComponent(app.folder, isDirectory: true)
    }

    /// guest 的数据容器（Documents/Preferences/tmp 都在这里）。
    /// 取不到 UUID 时现读一次 LCAppInfo.plist —— 老记录可能没写进 JSON。
    /// 只查不建：判断"有没有数据容器"必须用这个。
    /// `dataDirectory(for:)` 会顺手把目录建出来，拿它做判断的话
    /// "还没启动过"永远不成立，清空一个空目录还会报"已清空 0 项"。
    func existingDataDirectory(for app: ContainerApp) -> URL? {
        guard let uuid = dataUUID(for: app) else { return nil }
        let dir = dataRoot.appendingPathComponent(uuid, isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else { return nil }
        return dir
    }

    /// guest 的数据容器（Documents/Preferences/tmp 都在这里）。
    /// 取不到 UUID 时现读一次 LCAppInfo.plist —— 老记录可能没写进 JSON。
    func dataDirectory(for app: ContainerApp) -> URL? {
        guard let uuid = dataUUID(for: app) else { return nil }
        let dir = dataRoot.appendingPathComponent(uuid, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 确保数据容器里有 LCContainerInfo.plist，并分配一个稳定的钥匙串组编号。
    ///
    /// LiveContainer 用 `keychainGroupId` 把不同副本的 Keychain 访问组分开；
    /// LCBootstrap 启动时会读数据容器里的这份文件，SecItem hook 再据此改
    /// access group。没有这个文件时所有副本都落在 `.shared` 组里，登录态会串。
    @discardableResult
    func ensureContainerInfo(for app: ContainerApp) -> Int {
        guard let dir = dataDirectory(for: app) else { return 0 }
        let url = dir.appendingPathComponent("LCContainerInfo.plist")
        var dict = (NSDictionary(contentsOf: url) as? [String: Any]) ?? [:]
        if let existing = dict["keychainGroupId"] as? Int, existing > 0 {
            return existing
        }
        let uuid = dir.lastPathComponent
        // 稳定的 1...127：不能用 hashValue（Swift 每次启动盐不同），
        // 用 UUID 字符值求和对 127 取模，保证同一容器每次得到同一个组。
        let sum = uuid.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % 127 }
        let group = sum + 1
        dict["keychainGroupId"] = group
        dict["name"] = app.name
        dict["appIdentifier"] = app.bundleIdentifier
        dict["isolateAppGroup"] = false
        dict["spoofIdentifierForVendor"] = false
        (dict as NSDictionary).write(to: url, atomically: true)
        return group
    }

    private func dataUUID(for app: ContainerApp) -> String? {
        var uuid = app.dataUUID
        if uuid?.isEmpty ?? true,
           let bundle = appBundleURL(for: app),
           let dict = NSDictionary(contentsOf: bundle.appendingPathComponent("LCAppInfo.plist")) as? [String: Any],
           let stored = dict["LCDataUUID"] as? String, !stored.isEmpty {
            uuid = stored
        }
        guard let uuid, !uuid.isEmpty else { return nil }
        return uuid
    }

    /// 清空某个应用的数据容器（相当于「清除应用数据」）。
    ///
    /// 删除放到后台：解包后的容器动辄几万个文件，在 @MainActor 上逐项删
    /// 会把界面冻住十几秒，甚至被 watchdog 直接杀进程。
    /// 同时统计失败项 —— 以前全是 `try?`，全部删失败也会报"已清空 N 项"，
    /// 用户看到成功、重开数据还在。
    func clearApplicationData(_ app: ContainerApp) async throws {
        guard let dir = existingDataDirectory(for: app) else {
            throw SLToolError.message("这个应用还没有数据容器（还没在容器里启动过）")
        }
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        guard !items.isEmpty else {
            LogStore.shared.info("\(app.name) 的数据容器本来就是空的")
            return
        }
        let name = app.name

        let outcome = await Task.detached(priority: .utility) { () -> (ok: Int, failed: Int) in
            var ok = 0, failed = 0
            for item in items {
                do {
                    try fm.removeItem(at: item)
                    ok += 1
                } catch {
                    failed += 1
                }
            }
            return (ok, failed)
        }.value

        if outcome.failed == 0 {
            LogStore.shared.info("已清空 \(name) 的容器数据（\(outcome.ok) 项）")
        } else {
            LogStore.shared.warn("清空 \(name) 容器数据：成功 \(outcome.ok) 项，失败 \(outcome.failed) 项")
            throw SLToolError.message("有 \(outcome.failed) 项删不掉（可能有只读或不可变标记），已删除 \(outcome.ok) 项。可重开应用后再试一次。")
        }
    }

    /// 只读 IPA 里的 Info.plist，先判断要不要弹出「已存在」的选择框。
    /// 不解包整个包：一百多兆的 IPA 全解一遍要好几秒，不该为了问一句话先付这个代价。
    nonisolated static func probe(url: URL) throws -> ContainerIPAMeta {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let archive = try Archive(url: url, accessMode: .read)
        guard let entry = archive.first(where: { entry in
            let parts = entry.path.components(separatedBy: "/")
            return parts.count == 3 && parts[0] == "Payload"
                && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
        }) else {
            throw SLToolError.message("IPA 结构不正确（缺少 Payload/*.app/Info.plist）")
        }

        var data = Data()
        _ = try archive.extract(entry) { chunk in data.append(chunk) }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw SLToolError.message("读不到应用信息（Info.plist）")
        }
        let name = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? entry.path.components(separatedBy: "/")[1].replacingOccurrences(of: ".app", with: "")
        let version = plist["CFBundleShortVersionString"] as? String ?? "—"
        return ContainerIPAMeta(bundleIdentifier: bundleID, name: name, version: version)
    }

    private nonisolated static func extract(from url: URL,
                                            root: URL,
                                            policy: ContainerImportPolicy,
                                            targetFolder: String? = nil,
                                            progress: (@MainActor (Double) -> Void)? = nil) throws -> ContainerApp {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        // 解到 Application Support 下的临时目录：和最终位置同一分区，后面 move 只是改名，不产生拷贝
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let started = Date()
        // 逐条解压而不是 unzipItem：后者是黑盒，进度条只能转圈。
        // 按条目数推进度即可 —— 大包的痛点不是"算不准百分比"，而是让用户
        // 看见它在动、知道没卡死。每 8 条汇报一次，避免回主线程太频繁。
        guard let archive = Archive(url: url, accessMode: .read) else {
            throw SLToolError.message("无法读取这个 IPA，文件可能已损坏")
        }
        let entries = Array(archive)
        // 按「解压后字节数」加权进度，而不是条目数。大 IPA 常见「1 个大二进制 + 一堆小资源」，
        // 按条目数时那个大文件只占 1/N：进度条先飞到 90%，再在解大文件期间长时间不动，体感像卡死。
        // LiveContainer 的 libarchive 也是累加字节推进度（copy_data 里 completedUnitCount += size），
        // 这里用 ZIPFoundation 的 uncompressedSize 预累加总字节，再按已完成字节汇报。
        // 目录条目 size 为 0，给 1 防止分母异常且不影响加权结果。
        var entrySizes = [UInt64]()
        entrySizes.reserveCapacity(entries.count)
        var totalBytes: UInt64 = 0
        for entry in entries {
            let size = max(entry.uncompressedSize, 1)
            entrySizes.append(size)
            totalBytes += size
        }
        let denominator = Double(max(totalBytes, 1))
        var doneBytes: UInt64 = 0
        for (index, entry) in entries.enumerated() {
            // 纯目录条目跳过：文件条目解压时会自动建好各级父目录，
            // 避免 entry.path 尾部斜杠拼出畸形 URL。
            if !entry.path.hasSuffix("/") {
                _ = try archive.extract(entry, to: staging.appendingPathComponent(entry.path))
            }
            doneBytes += entrySizes[index]
            if index % 8 == 0 || index == entries.count - 1 {
                let value = min(Double(doneBytes) / denominator, 1.0)
                Task { @MainActor in progress?(value) }
            }
        }
        let unzipMS = Int(Date().timeIntervalSince(started) * 1000)

        let payload = staging.appendingPathComponent("Payload")
        let contents = (try? FileManager.default.contentsOfDirectory(at: payload,
                                                                    includingPropertiesForKeys: nil,
                                                                    options: [.skipsHiddenFiles])) ?? []
        guard let appURL = contents.first(where: { $0.pathExtension == "app" }) else {
            throw SLToolError.message("IPA 结构不正确（缺少 Payload/*.app）")
        }
        guard let info = Bundle(url: appURL)?.infoDictionary,
              let bundleID = info["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            throw SLToolError.message("读不到应用信息（Info.plist）")
        }

        let name = (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        let version = info["CFBundleShortVersionString"] as? String ?? "—"
        let build = info["CFBundleVersion"] as? String ?? "—"
        let executable = info["CFBundleExecutable"] as? String ?? ""

        let baseFolder = safeFolderName(bundleID)
        var folder = baseFolder
        if let targetFolder, !targetFolder.isEmpty {
            // 覆盖选中的那一份：原地写回它的目录，数据容器 UUID 从它自己的
            // LCAppInfo.plist 继承。同 id 的其它副本目录不受影响。
            folder = targetFolder
        } else if policy == .keepBoth {
            // 与 LiveContainer 的「Keep Both」一致：新目录名加序号，两份互不影响
            var index = 2
            while FileManager.default.fileExists(atPath: root.appendingPathComponent(folder).path) {
                folder = "\(baseFolder)-\(index)"
                index += 1
            }
        }
        let destination = root.appendingPathComponent(folder, isDirectory: true)

        // 覆盖时必须保住 LCAppInfo 里的 LCDataUUID：guest 的 Documents/Preferences
        // 是按这个 UUID 存到宿主 Documents/Data/Application 下的。
        // 直接删目录会让 UUID 重新生成 —— 表现就是「覆盖安装后登录状态、聊天记录全没了」。
        var previousAppInfo: [String: Any]?
        if FileManager.default.fileExists(atPath: destination.path) {
            if let oldApp = (try? FileManager.default.contentsOfDirectory(at: destination,
                                                                         includingPropertiesForKeys: nil,
                                                                         options: [.skipsHiddenFiles]))?
                .first(where: { $0.pathExtension == "app" }),
               let dict = NSDictionary(contentsOf: oldApp.appendingPathComponent("LCAppInfo.plist")) as? [String: Any] {
                previousAppInfo = dict
            }
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let storedApp = destination.appendingPathComponent(appURL.lastPathComponent)
        try FileManager.default.moveItem(at: appURL, to: storedApp)

        if let previousAppInfo {
            var merged = previousAppInfo
            // 新包是未 patch 的原始 Mach-O：必须让 0.6.x 的 patch 逻辑重新跑一遍，
            // 否则 LCPatchRevision 还停在 7，主程序却没 dylibify → dlopen 直接失败。
            merged["LCPatchRevision"] = 0
            merged["patchFlags"] = 0
            // 旧签名标记作废：这个包的字节已经换了（cdhash 也要清，否则快路径会拿旧哈希比对）
            merged.removeValue(forKey: "SLSignMarker")
            merged.removeValue(forKey: "SLSignCDHash")
            (merged as NSDictionary).write(to: storedApp.appendingPathComponent("LCAppInfo.plist"), atomically: true)
        }

        // 留一份未改动的主程序：dylibify 与重签都可能留下损坏的 Mach-O，
        // 有了它就能在签名校验失败时原地重建，不必让用户删了重导。
        savePristineExecutable(appBundle: storedApp, home: destination, executable: executable)

        // 体积直接用解压时累加的字节数：和 LiveContainer 一样顺手拿到，省掉对
        // 整个 destination 的二次全量遍历（大包上千文件时这一步可达数百 ms，
        // 之前卡在导入完成前）。两者差异仅在 LCAppInfo/图标等少量后续写入，
        // sizeBytes 只用于展示，精度足够。
        let size = Int64(clamping: doneBytes)
        let totalMS = Int(Date().timeIntervalSince(started) * 1000)
        LogStore.shared.info("容器解包完成：\(unzipMS) ms，总耗时 \(totalMS) ms，共 \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))")

        // 数据容器 UUID 在导入时就定下来：这样「打开数据文件夹」在第一次启动前就能用。
        // prepareGuest 只在缺值时新建，已有值原样复用 —— 覆盖安装不会换 UUID，
        // 也就不会出现「换了包登录态全丢」。
        let uuid = ensureDataContainer(appBundle: storedApp)
        let iconData = readIcon(appURL: storedApp, info: info)
        // 原图只用来算主色和生成缩略图，不再写进 JSON。
        let iconFile = iconData.flatMap { ContainerIconStore.writeThumbnail(from: $0, into: destination) }

        return ContainerApp(bundleIdentifier: bundleID,
                            name: name,
                            version: version,
                            buildVersion: build,
                            executable: executable,
                            folder: folder,
                            icon: nil,
                            iconFile: iconFile,
                            sizeBytes: size,
                            importedAt: Date(),
                            dataUUID: uuid,
                            tintHex: dominantTintHex(fromIcon: iconData))
    }

    /// 确保 LCAppInfo.plist 里有一个固定的 LCDataUUID，并建好对应的数据容器目录。
    /// 与 LC 的 LCAppInfo 语义一致：UUID 一旦写下就不再变。
    private nonisolated static func ensureDataContainer(appBundle: URL) -> String? {
        let fm = FileManager.default
        let plistURL = appBundle.appendingPathComponent("LCAppInfo.plist")
        var appInfo = (NSDictionary(contentsOf: plistURL) as? [String: Any]) ?? [:]
        var uuid = (appInfo["LCDataUUID"] as? String) ?? ""
        if uuid.isEmpty {
            uuid = UUID().uuidString
            appInfo["LCDataUUID"] = uuid
            appInfo["LCOrignalBundleIdentifier"] =
                (NSDictionary(contentsOf: appBundle.appendingPathComponent("Info.plist")) as? [String: Any])?["CFBundleIdentifier"]
            (appInfo as NSDictionary).write(to: plistURL, atomically: true)
        }
        let dir = AppPaths.documents
            .appendingPathComponent("Data/Application", isDirectory: true)
            .appendingPathComponent(uuid, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return uuid
    }

    /// 从图标里取一个「代表性颜色」，给列表卡片做底色（与 LiveContainer 的彩色卡片一致）。
    ///
    /// 直接取平均色会让花花绿绿的图标变成一团灰，所以缩到 8×8 后挑饱和度×亮度最高的那一格；
    /// 纯黑白灰的图标没有可用色相，返回 nil 交给 bundleID 哈希兜底。
    nonisolated static func dominantTintHex(fromIcon data: Data?) -> String? {
        guard let data, let image = UIImage(data: data)?.cgImage else { return nil }
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(data: &pixels,
                                  width: side,
                                  height: side,
                                  bitsPerComponent: 8,
                                  bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))

        var best: (score: CGFloat, r: UInt8, g: UInt8, b: UInt8)?
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = CGFloat(pixels[index]) / 255
            let g = CGFloat(pixels[index + 1]) / 255
            let b = CGFloat(pixels[index + 2]) / 255
            var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, alpha: CGFloat = 0
            UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)
            guard sat > 0.18, bri > 0.15 else { continue }
            let score = sat * bri
            if score > (best?.score ?? 0) {
                best = (score, pixels[index], pixels[index + 1], pixels[index + 2])
            }
        }
        guard let best else { return nil }

        // 归一化到「能当卡片底色」的一段：太灰的提饱和，太暗的提亮，
        // 否则浅色图标会给出一块近白的卡片，深色图标会给出一块近黑的。
        var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, alpha: CGFloat = 0
        UIColor(red: CGFloat(best.r) / 255,
                green: CGFloat(best.g) / 255,
                blue: CGFloat(best.b) / 255,
                alpha: 1).getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)
        let normalized = UIColor(hue: hue,
                                 saturation: min(max(sat, 0.45), 0.78),
                                 brightness: min(max(bri, 0.62), 0.88),
                                 alpha: 1)
        var rr: CGFloat = 0, gg: CGFloat = 0, bb: CGFloat = 0, aa: CGFloat = 0
        normalized.getRed(&rr, green: &gg, blue: &bb, alpha: &aa)
        return String(format: "%02X%02X%02X",
                      Int((rr * 255).rounded()),
                      Int((gg * 255).rounded()),
                      Int((bb * 255).rounded()))
    }

    /// 原始主程序备份的位置：<容器目录>/.pristine/<可执行文件名>
    /// 故意放在 .app 外层，避免被 CodeResources 封进签名包
    private nonisolated static func savePristineExecutable(appBundle: URL, home: URL, executable: String) {
        guard !executable.isEmpty else { return }
        let source = appBundle.appendingPathComponent(executable)
        guard FileManager.default.fileExists(atPath: source.path) else { return }

        let dir = home.appendingPathComponent(".pristine", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(executable)
        try? FileManager.default.removeItem(at: target)
        do {
            try FileManager.default.copyItem(at: source, to: target)
        } catch {
            LogStore.shared.error("容器原始主程序备份失败：\(error.localizedDescription)")
        }
    }

    /// 导入时留存的主程序备份；缺失时返回 nil（旧数据或备份失败）
    func pristineExecutable(for app: ContainerApp) -> URL? {
        let name = app.executable.isEmpty
            ? (appBundleURL(for: app)?.lastPathComponent ?? "")
            : app.executable
        guard !name.isEmpty else { return nil }
        let url = root.appendingPathComponent(app.folder, isDirectory: true)
            .appendingPathComponent(".pristine", isDirectory: true)
            .appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 卸载应用。目录删除放在后台，完成后回调 `completion`（主线程），
    /// 调用方必须在回调里刷新缓存统计 —— 之前是「点删除 → 立刻 refreshCacheSize」，
    /// 统计跑在删除前面，缓存页就会继续显示已经卸载的「容器应用副本」。
    func remove(_ app: ContainerApp, completion: (() -> Void)? = nil) {
        // 老记录的 folder 可能是空串 —— 那时 appendingPathComponent("") 得到的就是 root 本身，
        // 一删就是把整个容器清空。先兜底推导，再确认目标不是 root。
        let folder = app.folder.isEmpty
            ? app.bundleIdentifier.replacingOccurrences(of: "/", with: "_")
            : app.folder
        let dir = root.appendingPathComponent(folder, isDirectory: true)
        let safeToDelete = dir.standardizedFileURL.path != root.standardizedFileURL.path

        // 卸载必须连 guest 数据容器一起删。数据容器在 ~/Documents/Data/Application/<UUID>，
        // 和应用包目录（root/<folder>）是两套路径；之前只删了应用包，
        // 聊天记录/图片缓存这些真正占空间的东西全变成永久孤儿目录。
        // dataUUID(for:) 会回退去读应用包里的 LCAppInfo.plist，所以必须在删目录前收集。
        // 用 existingDataDirectory 而不是 dataDirectory：后者不存在时会新建空目录。
        let dataDir = existingDataDirectory(for: app)
        let symlinkName = folder

        // 顺序很关键：先把记录摘掉并落盘，再删目录。
        // 以前是「先同步删目录、后保存」，容器动辄几百 MB、几万个文件，
        // 在主线程上删十秒起步 —— 系统 watchdog 直接杀进程，
        // 用户看到的就是「点了删除、卡一下、重开应用它还在」，而且记录也永远没被删掉。
        // 只摘掉用户点掉的这一份。同 bundle id 的其它副本是独立容器，
        // 之前用 `|| $0.bundleIdentifier == app.bundleIdentifier` 会把它们一起删光。
        let removingID = app.id
        apps.removeAll { $0.id == removingID || $0.folder == app.folder }
        // 目录马上要删掉：先清掉内存里的图标，避免同 folder 再导入时命中旧图。
        ContainerIconStore.invalidate(folder: app.folder)
        save()
        LogStore.shared.info("容器移除：\(app.name)（剩余 \(apps.count) 个），开始清理目录")

        // 这个 App 的专属插件目录（LCTweakFolder）也一并清掉
        AppTweakStore.removeData(for: app)

        // 目录删除完成后统一做一次孤儿清理 + 回调。即使 folder 为空指向 root，
        // guest 数据容器仍要清理 —— 它是独立路径，删它不会误伤容器根目录。
        let dataRoot = self.dataRoot
        let keepUUIDs = Set(self.apps.compactMap { self.dataUUID(for: $0) })
        Task.detached(priority: .utility) {
            if safeToDelete {
                ContainerManager.deleteDirectory(dir)
            }
            if let dataDir {
                ContainerManager.deleteDirectory(dataDir)
                LogStore.shared.info("guest 数据容器已清理：\(dataDir.lastPathComponent)")
            }
            // 多窗口启动会在 ~/Documents/Applications/<folder> 建一条符号链接，
            // 卸载时必须一起删掉，否则缓存页的目录枚举还会碰到它。
            ContainerManager.deleteDirectory(
                AppPaths.documents.appendingPathComponent("Applications", isDirectory: true)
                    .appendingPathComponent(symlinkName, isDirectory: true)
            )
            ContainerManager.pruneOrphanDataDirectories(dataRoot: dataRoot, keepUUIDs: keepUUIDs)
            if let completion {
                Task { @MainActor in completion() }
            }
        }
    }

    /// 后台删除容器目录。失败时先把只读/不可变的子项解开再删一次，
    /// 仍失败就写日志 —— 至少记录已经没了，界面不会"删不掉还显示"。
    private nonisolated static func deleteDirectory(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }

        do {
            try fm.removeItem(at: url)
            return
        } catch {
            LogStore.shared.warn("容器目录首次删除失败：\(error.localizedDescription)，尝试解除只读后重试")
        }

        // 有些 IPA 解包后带 0444 目录，或 LC 运行期写过不可变标记，直接删会 EPERM
        if let walker = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let item as URL in walker {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: item.path)
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        do {
            try fm.removeItem(at: url)
            LogStore.shared.info("容器目录已清理（二次尝试）")
        } catch {
            LogStore.shared.error("容器目录删除失败：\(error.localizedDescription)，路径 \(url.lastPathComponent)")
        }
    }

    /// 清掉没有应用记录引用的 guest 数据目录。
    /// 卸载的单次删除可能失败（只读 / 正在被进程占用），缓存页就会一直显示副本；
    /// 这里按"记录里还有没有这个 UUID"再兜一次底。
    private nonisolated static func pruneOrphanDataDirectories(dataRoot: URL, keepUUIDs: Set<String>) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: dataRoot,
                                                         includingPropertiesForKeys: nil) else { return }
        for dir in children where !keepUUIDs.contains(dir.lastPathComponent) {
            deleteDirectory(dir)
        }
    }

    /// 清空容器（缓存管理页「容器应用副本」使用）。
    /// 同样在删除完成后回调，缓存页必须等回调再统计，否则会显示清理前的旧体积。
    func removeAll(completion: (() -> Void)? = nil) {
        let root = self.root
        let dataRoot = self.dataRoot
        // 记录一删，UI 上就再没有入口能删 guest 数据目录了，必须趁现在收集好。
        // 只删 Documents/Apps 会把聊天记录、图片缓存这些真正占空间的东西
        // 变成永久孤儿目录，缓存页显示"已释放 X MB"但空间不见少。
        let dataDirs = apps.compactMap { existingDataDirectory(for: $0) }
        apps.removeAll()
        save()
        // 同样：先清记录再后台删目录，避免主线程被几万个文件拖到被系统杀掉
        Task.detached(priority: .utility) {
            ContainerManager.deleteDirectory(root)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for dir in dataDirs {
                ContainerManager.deleteDirectory(dir)
            }
            // 清掉历史遗留的孤儿数据容器（记录早就没了，但目录还在）
            ContainerManager.pruneOrphanDataDirectories(dataRoot: dataRoot, keepUUIDs: [])
            try? FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
            if let completion {
                Task { @MainActor in completion() }
            }
        }
        LogStore.shared.info("容器副本与 \(dataDirs.count) 个 guest 数据目录已清理")
    }

    func appBundleURL(for app: ContainerApp) -> URL? {
        let dir = root.appendingPathComponent(app.folder, isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return contents.first { $0.pathExtension == "app" }
    }

    /// 主程序是否仍带 FairPlay 加密（cryptid != 0）。只读 Mach-O 头，很快。
    /// 加密包在导入阶段已被拒收；这个方法只用于拦下旧版本遗留的加密副本。
    static func executableIsEncrypted(_ execURL: URL) -> Bool {
        MachOScan.slices(of: execURL).contains { $0.cryptid != 0 }
    }

    /// cryptid!=0 只说明 dyld 会走内核解密，不等于「一定跑不起来」。
    /// 用户实测早期版本与 LiveContainer 都能打开同一个包，所以这里不再拦截，
    /// 只在启动前记录一条警告并把结果写进快照；真正的加载失败由 dyld 自己报告。
    static func fairPlayNotice(appName: String, execURL: URL, bundleURL: URL? = nil) -> String? {
        let slices = MachOScan.slices(of: execURL)
        let encrypted = slices.filter { $0.cryptid != 0 }
        guard !encrypted.isEmpty else { return nil }
        let detail = encrypted.map { "cryptid=\($0.cryptid) (cputype=\($0.cputype))" }.joined(separator: "；")
        var sinf = "unknown"
        if let bundleURL {
            let infoDir = bundleURL.appendingPathComponent("SC_Info", isDirectory: true)
            let expected = infoDir.appendingPathComponent("\(execURL.lastPathComponent).sinf")
            if FileManager.default.fileExists(atPath: expected.path) {
                sinf = "present"
            } else {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: infoDir.path)) ?? []
                sinf = names.isEmpty ? "missing" : "renamed(\(names.filter { $0.hasSuffix(".sinf") }.count))"
            }
        }
        return "\(appName) 主程序加密标记：\(detail)，SINF=\(sinf)；不再阻断启动，按实际加载结果判断。"
    }

    /// 独立窗口的前置条件：appex 是直接 dlopen guest 主程序，没有经典启动那套
    /// dylibify + 重签兜底。必须先完成过一次经典启动，否则拉起来只是空转进程。
    /// 返回 nil 表示可以直接用 appex 拉起。
    func windowLaunchBlocker(for app: ContainerApp) -> String? {
        guard let bundle = appBundleURL(for: app) else {
            return "找不到 \(app.name) 的应用包，请重新导入"
        }
        // 加密包不再在这里拦：cryptid 只代表 dyld 会请求内核解密，
        // 早期版本/LiveContainer 已证明部分加密包可以正常加载。
        let info = NSDictionary(contentsOf: bundle.appendingPathComponent("LCAppInfo.plist")) as? [String: Any]
        let patchRevision = info?["LCPatchRevision"] as? Int ?? 0
        guard patchRevision >= 7, SLContainerRuntime.isGuestSignatureValid(bundle.path) else {
            return "\(app.name) 还没完成容器化签名。请先点一次「启动」，正常进入后再用「在新窗口打开」。"
        }
        return nil
    }

    /// 把容器里的应用交给 LiveContainer 运行时启动。
    /// 顺序与 LiveContainer 完全一致：dylibify → 用证书重签 → dlopen 进 guest。
    /// 少了重签这一步 dyld 会拒绝加载（签名已被 patch 改坏）。
    /// 成功时进程会被重启并直接进 guest，因此本方法正常返回即是失败。
    func launch(_ app: ContainerApp) async throws {
        guard let bundle = appBundleURL(for: app) else {
            throw SLToolError.message("找不到 \(app.name) 的应用包，请重新导入")
        }
        // 老版本导入的应用没有 LCContainerInfo.plist，启动时补一份
        ensureContainerInfo(for: app)
        // 身份已确认不一致时不再「试一次」：内核会在进 main 之后无信号 SIGKILL，
        // 用户什么都看不到，只留下一次闪退记录。这里直接给出可执行的出口。
        if let diagnosis = ContainerSigner.hostIdentityMatch(account: AppModel.shared.account),
           !diagnosis.matched {
            throw SLToolError.message("""
            \(app.name) 现在跑不起来：容器应用由\(diagnosis.source)签名，和 SLtool 本体不是同一张证书。

            内核只认签宿主的那一张，进入 main 之后会直接终止进程（无信号、无界面）。
            可以点「窗口启动」用独立窗口运行；或点 APP 页下方「一键对齐：用这张证书重签 SLtool 本体」，
            装完完全退出重开即可恢复经典启动。
            """)
        }
        // 先把签名身份定下来：密码、重签、身份判定都必须来自同一张证书，
        // 否则会出现「用 A 的密码、拿 B 去签」这种自相矛盾的状态。
        let identity = try ContainerSigner.signingIdentity(account: AppModel.shared.account)
        // 宿主没有 CMS 证书链（被工具重签成 ad-hoc）时无从比对，只能按"不一致"处理。
        // 走 ContainerSigner 的进程内缓存：宿主主程序在进程生命周期内不变，不必每次启动
        // 都把整个宿主二进制 mmap 进来遍历 CMS（这是启动慢的一环）。
        let identityMatched: Bool = {
            guard HostIdentity.hasCertificateChain else { return false }
            return ContainerSigner.hostEmbeds(identity)
        }()

        guard let execURL = ContainerSigner.executableURL(of: bundle) else {
            throw SLToolError.message("\(app.name) 缺少主程序，请重新导入该 IPA")
        }

        // 加密检查在签名锁内做（见下方 executableIsEncrypted），这里不再重复扫描主程序。

        // 勾选了「带 JIT 启动」时，先给宿主 attach 调试器，再让 guest 加载。
        // 失败只记日志，LCBootstrap 每次启动都会重新判断，会自动回退 JITLess。
        // 放在签名锁之外：连接设备/等 VPN 可能很慢，不能把其它导入操作一起堵住。
        if app.launchWithJIT == true {
            await enableHostJITIfPossible(app)
        }

        // dylibify + 重签是同一个包的互斥区：导入后的后台预热可能正在做同一件事，
        // 两边并发会把签名写成「一半旧一半新」，逐页校验直接报哈希不符。
        await ContainerWorkGate.shared.lock(bundle.path)
        do {
            // 0. FairPlay：加密包在导入阶段已被 IPAPreflight 拒收，这里只对老版本遗留的
            //    加密副本给一条明确出口，不再做就地解密（对齐 LiveContainer：不运行加密包）。
            let fairPlayLine = "guest.fairplay import-time-reject only"
            if Self.executableIsEncrypted(execURL) {
                throw SLToolError.message("""
                \(app.name) 的主程序仍是加密包（FairPlay），无法运行。

                这是旧版本导入时留下的副本。请用「解密」功能重新砸壳后再导入，
                或删除本副本并导入已解密的 IPA。
                """)
            }

            // 1. JITLess 密码：guest 进程里 LC 靠它判断能否以 JITLess 模式加载
            try SLContainerRuntime.setCertificatePassword(identity.password)

            // 2. 目录契约 + dylibify（幂等，已转换过就不再动 Mach-O）
            _ = try SLContainerRuntime.prepareGuest(atPath: bundle.path,
                                                    bundleID: app.bundleIdentifier,
                                                    selectedKey: app.folder)

            // 3. 重签：patch 改坏了原签名，必须用宿主同一张证书重新签
            try await ContainerSigner.ensureSigned(bundleURL: bundle,
                                                   bundleID: app.bundleIdentifier,
                                                   account: AppModel.shared.account,
                                                   resolvedIdentity: identity,
                                                   pristineExecutable: pristineExecutable(for: app),
                                                   reprepare: {
                _ = try SLContainerRuntime.prepareGuest(atPath: bundle.path,
                                                        bundleID: app.bundleIdentifier,
                                                        selectedKey: app.folder)
            })

            // 4. 签名校验已在 ensureSigned 内完成（cdhash 快路径，或重签后的逐页校验），
            //    这里不再重复跑 problem()。之前每次启动都对整个主程序逐页重算 SHA-256，
            //    800 MB 的包要几十万次哈希，是"点启动转几秒"和首启黑屏的主因之一。
            //    LiveContainer 只在签名时 checkCodeSignature 一次，启动不做二次全量校验。

            // 4.5 插件签名：证书换了、文件被替换或签名过期后，dlopen 会在 mmap 阶段
            //     被系统沙盒拦下（file system sandbox blocked mmap）。
            //     每次启动前用内核 F_CHECK_LV 校验一次，必要时用当前证书重签。
            //     失败只记日志，不阻断应用启动。
            await prepareTweaksForLaunch(app)

            // 5. 告诉 guest 侧身份是否一致：一致就让 dyld 走真实校验（LC 同款），
            //    不一致才装 fcntl 豁免把加载推过去。
            SLContainerRuntime.setGuestIdentityMatched(identityMatched)

            // 5.4 单开启动会重启宿主，多开窗口必然一起消失；先把它们结束掉，
            //     每个 appex 约占 200MB，遗留进程会让 guest boot 阶段被 jetsam 无信号终止。
            MultiTaskRegistry.shared.terminateAll()

            // 5.5 落一份「启动快照」。guest 被内核无信号掐死时，用户态什么都留不下，
            //     只能靠宿主在启动前写下的这些事实还原现场（宿主/guest 各自身份、签名结构）。
            writeLaunchSnapshot(app: app,
                                execURL: execURL,
                                identity: identity,
                                identityMatched: identityMatched,
                                loadMode: SLContainerRuntime.guestLoadMode(),
                                fairPlayLine: fairPlayLine)

            // 6. 记一次「打开」再启动：launchGuest 内部会重启进程，之后再写就来不及了
            markOpened(app)

            // 7. 启动（内部会再准备一次目录，已 patch 的包不会重复改写）
            try SLContainerRuntime.launchGuest(atPath: bundle.path,
                                               bundleID: app.bundleIdentifier,
                                               selectedKey: app.folder)
        } catch {
            await ContainerWorkGate.shared.unlock(bundle.path)
            throw error
        }
        await ContainerWorkGate.shared.unlock(bundle.path)
        LogStore.shared.info("容器启动：\(app.title)（签名=\(identity.source) 身份一致=\(identityMatched ? "是" : "否")）")
    }

    /// 启动前检查本次会加载的插件签名，必要时重签。
    /// 与 LiveContainer 的启动流程一致：文件变了 / 签名无效 / 证书换了就重签，
    /// 否则 dlopen 会在 mmap 阶段被系统沙盒拒绝。
    func prepareTweaksForLaunch(_ app: ContainerApp) async {
        let modules = AppTweakStore.launchModuleBinaries(for: app)
        guard !modules.isEmpty else {
            // 没有插件也要落一行，否则快照里读到的是上一次启动的旧结果，
            // 容易把「换个没插件的 App 启动」误判成签名链路没生效。
            lastTweakSignSummary = "tweaks.sign key=\(app.bundleIdentifier) skipped=no-modules"
            return
        }
        // ModuleSigner 内部用同一把锁串行化签名，避免两次启动把文件写成半新半旧。
        let result = await ModuleSigner.ensureSigned(modules: modules,
                                                     account: AppModel.shared.account)
        if result.signed > 0 {
            LogStore.shared.info("插件签名：为 \(app.title) 重签 \(result.signed) 个模块")
        }
        for failure in result.failed {
            LogStore.shared.warn("插件签名失败：\(failure)")
        }
        if result.failed.isEmpty {
            lastTweakSignSummary = "tweaks.sign key=\(app.bundleIdentifier) signed=\(result.signed) failed=0"
        } else {
            let detail = result.failed.joined(separator: " | ")
            lastTweakSignSummary = "tweaks.sign key=\(app.bundleIdentifier) signed=\(result.signed) failed=\(result.failed.count): "
                + String(detail.prefix(400))
        }
    }

    /// 经典启动前给宿主启用 JIT。只有用户勾选了「带 JIT 启动」才会调用。
    /// 失败不阻断启动：LCBootstrap 会按实际状态自动回退 JITLess。
    private func enableHostJITIfPossible(_ app: ContainerApp) async {
        let device = DeviceService.shared
        if !device.isReady {
            _ = await AppModel.shared.connectDevice()
        }
        guard device.isReady else {
            LogStore.shared.warn("\(app.title)：设备未连接，跳过 JIT，按 JITLess 启动")
            return
        }
        guard let hostID = Bundle.main.bundleIdentifier else { return }
        do {
            try await device.enableJIT(bundleID: hostID)
            // attach 成功 ≠ guest 吃到了 JIT：CS_DEBUGGED 是进程级标志，
            // 而经典启动随后会 SelfRelaunch 换进程，标志不会带过去。
            // 实际加载模式由 LCBootstrap 依证书密码 / 签名现状判定，这里只报"已尝试"，
            // 不再谎称"按 JIT 模式启动"——那句话曾把排查方向整个带偏。
            LogStore.shared.info("\(app.title)：宿主调试器 attach 已尝试；实际加载模式由 guest 启动时判定（多半仍走 JITLess）")
        } catch {
            LogStore.shared.warn("\(app.title)：宿主 JIT attach 失败，按 JITLess 启动：\(error.localizedDescription)")
        }
    }

    /// guest 上次启动失败时写入的错误，宿主界面下次起来后取出来展示
    func consumeLaunchError() -> String? {
        guard var message = SLContainerRuntime.guestLaunchError() else { return nil }
        SLContainerRuntime.acknowledgeGuestFailure()

        // 只有身份确实不一致时才提示换证书。
        // 身份已经一致还甩这句话，会把排查方向整个带偏 —— 那时问题在加载路径（dlopen），
        // 0.6.39 的 dlopen/m1 就是被这条提示误导成"证书又不对了"。
        if !SLContainerRuntime.guestIdentityMatched() {
            if let imported = ImportedCertificateStore.load() {
                if !HostIdentity.matches(imported) {
                    message += """


                    [身份] 当前导入的证书（团队 \(imported.teamID)）不是签 SLtool 本体的那一张。\
                    内核只认宿主自己那张：点 APP 页下方「一键对齐」，或到 设置 → 容器签名证书 导入宿主同身份 .p12。
                    """
                }
            } else {
                message += """


                [身份] guest 与宿主不是同一张证书签的。点 APP 页下方「一键对齐：用这张证书重签 SLtool 本体」，\
                装完完全退出重开，宿主与 guest 就自动一致。
                """
            }
        }

        // 把启动前写下的快照附上：guest 被内核掐死时用户态什么都没有，
        // 宿主这边只有这几行事实能说明"到底是不是身份问题"。
        if let snapshot = try? String(contentsOf: launchSnapshotURL, encoding: .utf8),
           !snapshot.isEmpty {
            message += "\n\n" + snapshot
        }

        // JITLess 靠「对自身线程下硬件断点 + 接住 dyld 的 mmap」把 guest 映射进来，
        // 这套动作要求签名里带 get-task-allow。绝大多数免费开发者证书都带，
        // 但用企业证书、或者被某些签名工具重写过 entitlements 的安装包没有 ——
        // 那时 dlopen 会在映射阶段被系统掐死，一句日志都不留。
        if let hostPath = HostIdentity.executablePath,
           !SLCodeSignature.executableAllowsDebugger(hostPath) {
            message += """


            [JIT] 当前 SLtool 的签名里没有 get-task-allow，JITLess 的断点钩子拿不到线程控制权。
            请用「设置 → 容器签名证书 → 一键对齐：用这张证书重签 SLtool 本体」重装一次 ——
            自签时会按开发描述文件补上这个键。
            """
        }
        return message
    }

    /// 启动前就地砸壳：只在主程序 cryptid!=0 时尝试。
    /// 失败只写快照 + 日志，不再阻断启动——是否真的能跑交给 dyld 判定。
    private func decryptForLaunchIfNeeded(app: ContainerApp,
                                          bundle: URL,
                                          execURL: URL) async -> String {
        let original = MachOScan.slices(of: execURL)
        guard original.contains(where: { $0.cryptid != 0 }) else {
            return "guest.fairplay cryptid=0 auto-decrypt=skipped"
        }
        let before = original.map { "cputype=\($0.cputype) cryptid=\($0.cryptid)" }.joined(separator: ", ")
        let pristine = pristineExecutable(for: app)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var line: String
                do {
                    let changed = try SLFairPlayDecryptor.decryptContainerExecutable(
                        machoURL: execURL,
                        bundleURL: bundle,
                        extraTargets: pristine.map { [$0] } ?? []
                    ) { item in
                        LogStore.shared.warn("启动解密 · \(item.text)")
                    }
                    if changed {
                        // 主程序字节变了：清签名标记并让 prepareGuest 从解密后的
                        // pristine 重新 dylibify，避免沿用旧的 patch/签名结论。
                        ContainerSigner.invalidate(bundleURL: bundle)
                    }
                    line = changed ? "guest.fairplay before=[\(before)] auto-decrypt=ok cryptid=0"
                                   : "guest.fairplay before=[\(before)] auto-decrypt=noop"
                } catch {
                    let reason = String(error.localizedDescription.prefix(200))
                    line = "guest.fairplay before=[\(before)] auto-decrypt=failed reason=\(reason)"
                }
                continuation.resume(returning: line)
            }
        }
    }

    /// 启动前写下的现场快照（宿主机 guest 双方签名事实 + 本次加载策略）
    private var launchSnapshotURL: URL {
        AppPaths.support.appendingPathComponent("last-launch.txt")
    }

    private func writeLaunchSnapshot(app: ContainerApp,
                                     execURL: URL,
                                     identity: ContainerSigner.SigningIdentity,
                                     identityMatched: Bool,
                                     loadMode: Int,
                                     fairPlayLine: String) {
        var lines: [String] = []
        lines.append("[启动快照] \(Self.stamp())")
        lines.append("host.team=\(HostIdentity.teamID ?? "-") host.cms=\(HostIdentity.hasCertificateChain ? "1" : "0")")
        lines.append("host.path=\(HostIdentity.bundlePath ?? "-")")
        lines.append("identity=\(identity.source) team=\(identity.teamID) serial=\(String(identity.serial.prefix(16))) matched=\(identityMatched ? 1 : 0)")
        if let lastTweakSignSummary { lines.append(lastTweakSignSummary) }
        lines.append("guest.id=\(app.bundleIdentifier) exec=\(execURL.lastPathComponent)")
        // 加密诊断：cryptid!=0 表示主程序仍是 FairPlay 加密，dyld 加载时会走
        // mremap_encrypted 请求内核解密，失败即报 "could not register fairplay decryption"。
        // 把每个切片的 cryptid 与 filetype 打出来，一次启动就能判断是「没砸壳」还是
        // 「签名结构问题」，不再靠报错文案猜。dylibify 不改 cryptid，签名前后值一致。
        let slices = MachOScan.slices(of: execURL)
        let cryptidDesc = slices.isEmpty ? "no-macho"
            : slices.map { "cputype=\($0.cputype) cryptid=\($0.cryptid)" }.joined(separator: ", ")
        lines.append("guest.macho slices=\(slices.count) [\(cryptidDesc)]")
        lines.append(fairPlayLine)
        let summary = SLCodeSignature.summary(ofExecutable: execURL.path)
        let ident = (summary["identifier"] as? String) ?? "-"
        let team = (summary["teamID"] as? String) ?? "-"
        let cdhash = (summary["cdhash"] as? String) ?? "-"
        let pages = summary["pages"] as? Int ?? 0
        let blob = summary["signatureBlobLength"] as? UInt32 ?? 0
        let declared = summary["signatureSize"] as? UInt32 ?? 0
        let cms = summary["cmsBytes"] as? UInt32 ?? 0
        let datasizeOK = (summary["datasizeOK"] as? Bool) ?? false
        let inFile = (summary["inFile"] as? Bool) ?? false
        let cdVersion = (summary["cdVersion"] as? String) ?? "-"
        let execSegFlags = (summary["execSegFlags"] as? String) ?? "-"
        let hasMainBinary = (summary["hasMainBinary"] as? Bool) ?? false
        lines.append("guest.sig id=\(ident) team=\(team) cdhash=\(cdhash)")
        lines.append("guest.sig pages=\(pages) blob=\(blob) declared=\(declared) cms=\(cms) datasizeOK=\(datasizeOK ? 1 : 0) inFile=\(inFile ? 1 : 0)")
        lines.append("guest.sig cdVersion=\(cdVersion) execSegFlags=\(execSegFlags) mainBinary=\(hasMainBinary ? 1 : 0)")
        // entered-main 之后立刻崩，多数是 UI 启动配置问题（principal class / storyboard /
        // scene manifest / 最低系统版本）。把这些一次带出来，避免下一轮又只看到一行 SIGABRT。
        let infoURL = execURL.deletingLastPathComponent().appendingPathComponent("Info.plist")
        if let info = NSDictionary(contentsOfFile: infoURL.path) {
            let principal = info["NSPrincipalClass"] as? String ?? "-"
            let storyboard = info["UIMainStoryboardFile"] as? String ?? "-"
            let scene = info["UIApplicationSceneManifest"] != nil ? "1" : "0"
            let minOS = info["MinimumOSVersion"] as? String ?? "-"
            lines.append("guest.plist principal=\(principal) storyboard=\(storyboard) scene=\(scene) minOS=\(minOS)")
        }
        // 决定 JITLess 能不能挂断点钩子的是 get-task-allow，不是团队 ID。
        // 宿主的这份 entitlements 只能从它自己的签名里读，装的时候被谁签的、带没带
        // 这个键，全在这一行里 —— 没有它，dlopen 常常是「无信号被掐死」。
        if let hostPath = HostIdentity.executablePath {
            let hostEnt = SLCodeSignature.entitlements(ofExecutable: hostPath)
            let gta = (hostEnt?["get-task-allow"] as? Bool) == true
            let appID = (hostEnt?["application-identifier"] as? String) ?? "-"
            lines.append("host.ent get-task-allow=\(gta ? 1 : 0) appid=\(appID)")
        } else {
            lines.append("host.ent 读不到宿主路径")
        }
        let guestEnt = SLCodeSignature.entitlements(ofExecutable: execURL.path)
        let guestGTA = (guestEnt?["get-task-allow"] as? Bool) == true
        let guestAppID = (guestEnt?["application-identifier"] as? String) ?? "-"
        lines.append("guest.ent get-task-allow=\(guestGTA ? 1 : 0) appid=\(guestAppID)")
        // 沙盒只允许从 Documents 这类目录 mmap 可执行页。容器放在 Application Support 时，
        // LC 的 jitless_hook_mmap 得先把文件 rename 到 $LP_HOME_PATH/Documents 才映射得上。
        let rootPath = root.path
        lines.append("root=\(rootPath) underDocuments=\(rootPath.contains("/Documents/") ? 1 : 0)")
        lines.append("env LP_HOME_PATH=\(ProcessInfo.processInfo.environment["LP_HOME_PATH"] ?? "-")")
        lines.append("env LC_HOME_PATH=\(ProcessInfo.processInfo.environment["LC_HOME_PATH"] ?? "-")")
        lines.append("loadMode=\(loadMode)")
        // boot 阶段无信号终止的另一大来源是 jetsam：把启动瞬间的可用内存也记下来，
        // 下次就能区分「amfid 拒绝执行」还是「内存超限」。
        lines.append("mem=\(SLContainerRuntime.processMemorySummary())")
        try? lines.joined(separator: "\n").write(to: launchSnapshotURL,
                                                  atomically: true,
                                                  encoding: .utf8)
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter.string(from: Date())
    }

    private func save() {
        store.write(apps, to: storeKey)
    }

    private nonisolated static func safeFolderName(_ bundleID: String) -> String {
        bundleID.replacingOccurrences(of: "/", with: "_")
    }

    private nonisolated static func readIcon(appURL: URL, info: [String: Any]) -> Data? {
        var names: [String] = []
        if let icons = info["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            names = files
        }
        if let files = info["CFBundleIconFiles"] as? [String] {
            names.append(contentsOf: files)
        }
        names.append("AppIcon60x60@2x")

        for name in names.reversed() {
            let candidates = ["\(name).png", "\(name)@2x.png", "\(name)@3x.png"]
            for candidate in candidates {
                let url = appURL.appendingPathComponent(candidate)
                if let data = try? Data(contentsOf: url) { return data }
            }
        }

        // 兜底：随便找一张 AppIcon 开头的 png
        let files = (try? FileManager.default.contentsOfDirectory(at: appURL, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension.lowercased() == "png" && file.lastPathComponent.hasPrefix("AppIcon") {
            if let data = try? Data(contentsOf: file) { return data }
        }
        return nil
    }
}