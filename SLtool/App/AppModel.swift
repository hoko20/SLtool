import Foundation
import SwiftUI
import UIKit
import SideSign
import Combine
import MinimuxerCommon

extension Notification.Name {
    /// 缓存页清理完成后广播，供下载列表等页面刷新自己的文件快照。
    static let slCacheDidClean = Notification.Name("SLtool.cacheDidClean")
}

/// 全局状态：账号、已装应用、设置。
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    enum SessionCheck: Equatable {
        case unknown
        case checking
        case valid
        case invalid(String)

        var text: String {
            switch self {
            case .unknown: return "未验证"
            case .checking: return "验证中…"
            case .valid: return "有效"
            case .invalid(let reason): return "校验未通过：\(reason)"
            }
        }
    }

    @Published var account: AccountState?
    /// 本机多账号保险库（每个 Apple ID 独立凭据）
    @Published private(set) var vaultEntries: [AccountVaultEntry] = []
    @Published var installed: [InstalledApp] = []
    @Published var settings = Settings()
    @Published var banner: String?
    /// 悬浮下载条 / 后台任务提示要求打开「商店 → 下载任务」。
    @Published var pendingStoreDownloads = false
    @Published var activeTask: InstallTask?
    @Published var bulkDone: Int = 0
    @Published var bulkTotal: Int = 0
    /// 在途的批量续签任务（对齐 SideStore TaskChainCoalescer）：
    /// 所有入口（快捷指令 / UI / 自动维护）共享同一个 Task，后来者 await 同一份结果，
    /// 不再弹「已有任务正在进行」，也不需要门闩超时放行。Task 正常结束即释放。
    private var bulkInFlight: Task<(done: Int, failed: Int), Never>?
    /// 最近一次续签/刷新的失败原因。快捷指令读它把真实原因回传给用户，
    /// 不再只说"续签完成 0 个"。成功时清空，失败时写入。
    @Published private(set) var lastRenewError: String?
    @Published var appIDs: [AppID] = []
    @Published var appIDLimit: Int = 10
    @Published var certificateExpiry: Date?
    /// 容器运行所需证书是否就绪。登录本身不建证书，需要在登录后补齐。
    @Published var certificateReady = false
    /// 最近一次「准备容器证书」失败的原因。界面直接展示它，
    /// 而不是固定的「请检查网络与 Apple ID」——那句话对 1100/证书名额满/团队不符毫无区分度。
    @Published var certificateError: String?
    /// 是否正在用自建证书重签并重装自身（对齐宿主与 guest 的签名身份）
    @Published var aligningSelfSigning = false
    @Published var loadingQuota = false
    /// App ID 列表最后一次成功获取的时间 / 失败原因。
    /// 失败时界面继续显示上一次的结果，而不是掉成 0/10 —— 那看起来像"账号被清空了"。
    @Published private(set) var quotaUpdatedAt: Date?
    @Published private(set) var quotaError: String?
    private var lastQuotaAttempt = Date.distantPast
    /// 自动补证书的节流时间戳
    private var lastCertificateAttempt = Date.distantPast
    /// 本地缓存占用（后台统计后缓存，避免每帧遍历目录）
    @Published private(set) var cacheBytes: Int64 = 0
    /// 后台统计好的逐项大小。缓存页只读这里，不再在 body 里扫目录。
    @Published private(set) var cacheItemSizes: [CacheItem: Int64] = [:]

    private var cancellables = Set<AnyCancellable>()
    /// 内存警告次数：第一次只记录，之后才回收最小化的后台窗口（分级处理）
    private var memoryWarningCount = 0
    /// 由「用 SLtool 打开」传进来的 IPA
    @Published var pendingImportURL: URL?
    /// 由 sltool://launch?bundle=… 传进来的容器应用标识（桌面图标 / 快捷指令）
    @Published var pendingLaunchBundle: String?
    @Published var sessionCheck: SessionCheck = .unknown
    /// 上一次成功续期/校验的时间。用于节流：短时间内重复校验同一条令牌，
    /// 反而更容易被 Apple 判成 1100（这就是"老是提示登录失效"的主要来源之一）。
    private var lastSessionRefresh = Date.distantPast
    /// 正在进行的续期任务，多个入口同时触发时只发一次请求
    private var renewInFlight: Task<AccountState, Error>?
    /// 令牌剩余多久算「快过期」，提前静默续期（秒）。
    /// 不用太大：令牌本身就几小时，提前 45 分钟足够覆盖一次会话，
    /// 又不会让每次操作都触发一次重登。
    private static let renewLeadTime: TimeInterval = 45 * 60
    /// operationAccount 结果的复用窗口：批量刷新时不必每个应用都换一次 anisette
    /// 批量刷新时复用同一份会话，避免每个应用都换一次 Anisette。
    /// 真过期由 1100 自动重登兜底，不会因缓存变长而卡死。
    private static let operationSessionTTL: TimeInterval = 120
    private var cachedOperationAccount: (state: AccountState, at: Date)?

    /// 原始 Bundle ID 被占用，询问用户是否改用团队 ID 标识重新安装
    struct BundleIDConflict: Identifiable {
        let id = UUID()
        /// nil 表示自身签名重试（无需 IPA 文件）
        let ipaURL: URL?
        let original: String
        let suggested: String
        var stripExtensions: Bool?
    }
    @Published var bundleIDConflict: BundleIDConflict?

    private let store = Store.shared
    private let pipeline = InstallPipeline.shared
    private let device = DeviceService.shared

    private init() {
        // 必须先于 load()：重装后 Keychain 里还留着上个安装的账号，
        // 这里先按安装 ID 判断并清掉，界面才不会显示旧保险库账号。
        InstallIdentity.reconcileKeychain()
        // 冷启动时上一轮的窗口（decor 视图）随着宿主进程一起没了，
        // 但 appex 进程可能还挂着，每个占约 200MB。留着不仅浪费内存，
        // 还会让下一次 guest 启动被 jetsam 连带杀掉（表现成 boot 阶段无信号终止 / 黑屏）。
        MultiTaskRegistry.shared.terminateAll()
        load()
        SLCrossAppAccess.prepare()
        observePipeline()
        observeMemoryPressure()
    }

    /// 分级内存策略。
    ///
    /// 不再「收到警告就 SIGKILL 全部多窗口」：实测宿主拉起 guest 后几乎必然收到
    /// 一次警告，全杀会让刚起来的 guest 停白底（FBScene 收不到 diff）。
    /// 现在第一次只记录；从第二次开始只回收**最小化**的后台窗口，
    /// 用户正在看的前台窗口始终保留，生死交给系统 jetsam。
    private func observeMemoryPressure() {
        // 用 Combine sink 持有通知订阅（存进 cancellables），替代丢弃 token 的 addObserver，
        // 避免 AppModel 与通知中心互相持有、也便于生命周期内统一取消。
        NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let count = MultiTaskRegistry.shared.liveEntries().count
                guard count > 0 else {
                    // 没有多窗口时清零，避免几小时前攒下的计数让下次首告就直接回收。
                    self.memoryWarningCount = 0
                    return
                }
                self.memoryWarningCount += 1
                if self.memoryWarningCount == 1 {
                    LogStore.shared.warn("收到内存警告（\(count) 个多窗口仍在运行，暂不回收）")
                    return
                }
                let reclaimed = SLMultitaskDock.shared.reclaimMinimizedWindows()
                LogStore.shared.warn("收到内存警告（第 \(self.memoryWarningCount) 次）："
                    + "回收后台窗口 \(reclaimed.count) 个，剩余 \(count - reclaimed.count) 个")
            }
            .store(in: &cancellables)
        // 回到前台视为新的一轮：后台期间的警告不该让首屏第一次警告就回收窗口。
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.memoryWarningCount = 0 }
            .store(in: &cancellables)
    }

    private func observePipeline() {
        pipeline.$completed
            .receive(on: RunLoop.main)
            .sink { [weak self] done in
                guard let self, var task = self.activeTask else { return }
                let total = Double(InstallStep.allCases.count)
                task.progress = min(0.95, Double(done.count) / max(total, 1))
                self.activeTask = task
            }
            .store(in: &cancellables)

        pipeline.$step
            .receive(on: RunLoop.main)
            .sink { [weak self] step in
                guard let self, var task = self.activeTask, let step else { return }
                task.subtitle = step.title
                self.activeTask = task
            }
            .store(in: &cancellables)

        // 细分动作（下载包、校验、复用描述文件等）只体现在 detail 上，
        // 不订阅它的话任务卡会一直停在步骤标题，看起来像"卡住没反应"。
        pipeline.$detail
            .receive(on: RunLoop.main)
            .sink { [weak self] text in
                guard let self, var task = self.activeTask, !text.isEmpty else { return }
                task.subtitle = text
                self.activeTask = task
            }
            .store(in: &cancellables)
    }

    /// 应用卡片是否处于忙碌态。自身续签的任务卡标题是"SLtool（自身）"，
    /// 用标题匹配 app.name 永远不相等，必须按任务类型判断。
    func isTaskActive(for app: InstalledApp) -> Bool {
        guard let task = activeTask, task.running else { return false }
        return isTaskOwner(task, app)
    }

    /// 这个应用是否是当前任务的主角（不要求 running）。
    /// 任务卡会一直留到完成后约 1.2 秒才消失，期间普通卡片也先藏着，
    /// 避免「刷新的 SLtool」和「列表里的 SLtool」两张卡同时出现。
    func hasTask(for app: InstalledApp) -> Bool {
        guard let task = activeTask else { return false }
        return isTaskOwner(task, app)
    }

    private func isTaskOwner(_ task: InstallTask, _ app: InstalledApp) -> Bool {
        switch task.kind {
        case .selfRefresh:
            return app.isCurrentApp
        case .refresh(let target), .resign(let target), .reinstall(let target):
            return target.id == app.id
        case .install:
            return false
        }
    }

    private func failTask(_ error: Error) {
        guard var task = activeTask else { return }
        task.running = false
        task.error = error.localizedDescription
        activeTask = task
        lastRenewError = error.localizedDescription
    }

    /// 只改任务卡副标题。自动重登期间用它给出明确反馈，
    /// 否则用户只会看到步骤文案来回跳，像是卡住了。
    private func setTaskSubtitle(_ text: String) {
        guard var task = activeTask else { return }
        task.subtitle = text
        activeTask = task
    }

    private func completeTask() {
        guard var task = activeTask else { return }
        task.running = false
        task.progress = 1
        task.error = nil
        activeTask = task
        lastRenewError = nil

        let id = task.id
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if self.activeTask?.id == id, self.activeTask?.error == nil {
                self.activeTask = nil
            }
        }
    }

    func dismissTask() {
        activeTask = nil
    }

    func retryTask() async {
        guard let task = activeTask else { return }
        activeTask = nil
        switch task.kind {
        case .install(let url):
            try? await install(ipa: url)
        case .refresh(let app):
            try? await refresh(app: app)
        case .resign(let app):
            try? await resign(app: app)
        case .reinstall(let app):
            try? await reinstall(app: app)
        case .selfRefresh:
            try? await refreshSelf(forceRenewProfiles: true)
        }
    }

    var signedIn: Bool { account != nil }
    @Published private(set) var pairing: PairingFile?
    var deviceState: DeviceService.State { device.state }
    var deviceUDID: String? { device.udid }
    var isBusy: Bool { pipeline.running }

    var expiringCount: Int { installed.filter(\.isExpiringSoon).count }

    func load() {
        // 冷启动时清掉上次被强杀留下的中间目录与过期导出包；
        // 必须在 prepare 之前，prepare 会把 work 目录重新建回来。
        AppPaths.cleanStaleWork()
        _ = AppPaths.prepare()
        account = store.read(AccountState.self, from: "account")
        installed = store.read([InstalledApp].self, from: "apps") ?? []
        settings = store.read(Settings.self, from: "settings") ?? Settings()
        applyDDIMirror()

        // 旧版本会把自身打包进缓存，这里清掉遗留文件
        try? FileManager.default.removeItem(at: AppPaths.ipaCache.appendingPathComponent("self.ipa"))

        registerSelf()

        if let staged = SelfRefreshService.takeReconciled() {
            // 刚覆盖安装的包里可能仍是一份较旧的描述文件（刷新时复用了它），
            // 不能把之前注入得到的更晚有效期冲掉。
            let record = Self.mergeSelfRecord(base: staged,
                                              existing: installed.first { $0.bundleIdentifier == staged.bundleIdentifier })
            if let index = installed.firstIndex(where: { $0.bundleIdentifier == record.bundleIdentifier }) {
                installed[index] = record
            } else {
                installed.append(record)
            }
            persist()
            banner = "SLtool 已续签，有效期延长到 \(Self.dateText(record.expiresAt))"
        }

        // 重装后本地记录为空时，自动从 Documents 里的授权文件恢复登录态
        if PairingService.shared.current == nil {
            PairingService.shared.adoptFromDocuments()
        }
        pairing = PairingService.shared.current

        // 旧版固定文件名 `SLtool-账号授权.json` 迁到按账号命名；多账号各一份互不覆盖。
        AccountArchiveStore.migrateLegacyFiles()
        if account == nil, let restored = AccountArchiveStore.loadFromDocuments() {
            account = restored.state
            store.write(restored.state, to: "account")
            LogStore.shared.info("已从授权文件恢复登录：\(restored.appleID)")
        }
        // 让无参的文件 API 指向当前账号，兼容旧调用点。
        AccountArchiveStore.bindCurrentAccount(account?.account.appleID)

        // 证书可能已缓存但 JITLess 密码未同步（例如升级/重装后），冷启动时补齐一次
        syncContainerCertificateIfAvailable()

        // 配额缓存：冷启动先用上次的结果（0/10 只应该出现在真的没拉过的时候）。
        // SideStore 也是这么做的——开发者数据落地缓存，界面不等网络。
        if let cachedIDs = store.read([AppID].self, from: "quota.appIDs") {
            appIDs = cachedIDs
        }
        if let cachedLimit = store.read(Int.self, from: "quota.limit"), cachedLimit > 0 {
            appIDLimit = cachedLimit
        }
        quotaUpdatedAt = store.read(Date.self, from: "quota.updatedAt")

        refreshCacheSize()
        refreshVault()
        // 只在授权状态已确定时排程；首次启动会弹一次通知授权，之后静默重排。
        Task { await ExpiryNotificationService.reschedule(apps: installed) }
    }

    /// 已有证书缓存时，把 p12 密码同步给容器运行时（JITLess 必需）。
    /// 只读本地、不联网，供冷启动与登录后调用。
    func syncContainerCertificateIfAvailable() {
        guard let current = account,
              let record = CertificateService.shared.stored(),
              record.teamID == current.team.identifier,
              !record.isExpired else {
            certificateReady = false
            return
        }
        certificateExpiry = record.expiry
        try? SLContainerRuntime.setCertificatePassword(record.password)
        certificateReady = true
        certificateError = nil
        // 证书是这次才读到的：之前判定「不知道身份」的结果已经过期
        ContainerSigner.invalidateHostIdentityMatch()
        // 只清掉「JITLess mode is required」这样的残留脏错误。
        // 这里以前调的是 clearGuestLaunchState()，会在每次冷启动时把刚由 guest 失败写下的
        // 错误和失败标记一起抹掉 —— 用户看到的就是「点启动、没报错、回到 APP 页」。
        SLContainerRuntime.clearStaleContainerError()
    }

    /// 像 SideStore 一样，把自己也显示在「我的应用」里
    /// 读取自身的 App 图标。
    /// 原来这里写死 `icon: nil`，导致「SLtool（自身）」卡片和它的刷新任务卡
    /// 永远是灰色占位 —— 别的应用都有图标，只有自己这一条没存。
    private static func selfBundleIcon() -> Data? {
        // 1) 资源目录里能直接找到的（部分配置会把 AppIcon 散落成 png）
        if let named = UIImage(named: "AppIcon60x60")?.pngData() { return named }
        if let named = UIImage(named: "AppIcon")?.pngData() { return named }
        // 2) CFBundleIcons 里登记的文件名
        if let info = Bundle.main.infoDictionary,
           let icons = info["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            for file in files.reversed() {
                for suffix in ["@3x", "@2x", ""] {
                    if let path = Bundle.main.path(forResource: file + suffix, ofType: "png"),
                       let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                        return data
                    }
                }
            }
        }
        return nil
    }

    private func registerSelf() {
        let bundle = Bundle.main
        guard let bundleID = bundle.bundleIdentifier else { return }

        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "SLtool"
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? AppVersion.marketing
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? AppVersion.build

        let record = Self.mergeSelfRecord(base: InstalledApp(bundleIdentifier: bundleID,
                                  name: name,
                                  version: version,
                                  buildVersion: build,
                                  icon: Self.selfBundleIcon(),
                                  installedAt: Self.selfInstallDate(),
                                  expiresAt: Self.selfExpiryDate(),
                                  ipaFile: "",
                                  profileUUID: Self.selfProfileUUID(),
                                  appIDIdentifier: bundleID,
                                  profileData: Self.selfProfileData(),
                                  extensionProfiles: nil,
                                  isSelf: true),
                       existing: installed.first(where: { $0.bundleIdentifier == bundleID }))

        if let index = installed.firstIndex(where: { $0.bundleIdentifier == bundleID }) {
            installed[index] = record
        } else {
            installed.append(record)
        }
        installed.sort { lhs, rhs in
            if lhs.isCurrentApp != rhs.isCurrentApp { return lhs.isCurrentApp }
            return lhs.installedAt > rhs.installedAt
        }
        persist()
    }

    // MARK: - 自身信息

    /// 注入式续签只更新设备上的描述文件，不会改写宿主包内的 embedded.mobileprovision。
    /// 如果本地记录里的有效期比这次读到的包内描述文件更晚，说明它来自上次注入，
    /// 必须保留：否则每次冷启动界面都会退回旧日期，下一次「刷新安装」还会复用旧描述文件。
    /// profileData 一并保留，续签后的新文件才能被「刷新安装」直接复用。
    private static func mergeSelfRecord(base: InstalledApp, existing: InstalledApp?) -> InstalledApp {
        guard let existing, existing.expiresAt > base.expiresAt else { return base }
        var merged = base
        merged.expiresAt = existing.expiresAt
        merged.profileUUID = existing.profileUUID
        merged.profileData = existing.profileData
        if !existing.appIDIdentifier.isEmpty {
            merged.appIDIdentifier = existing.appIDIdentifier
        }
        return merged
    }

    private static func embeddedProfileData() -> Data? {
        // 用宿主 .app 路径读，避免 guest 化之后 Bundle.main 指向容器里的 App
        guard let dir = HostIdentity.bundlePath else { return nil }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("embedded.mobileprovision")
        return try? Data(contentsOf: url)
    }

    private static func selfExpiryDate() -> Date {
        if let data = embeddedProfileData(), let profile = try? ProvisioningProfile(data: data) {
            return profile.expirationDate
        }
        // 极端情况下拿不到描述文件，退化成 7 天，避免显示成已过期
        return Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date()
    }

    private static func selfInstallDate() -> Date {
        if let data = embeddedProfileData(), let profile = try? ProvisioningProfile(data: data) {
            return profile.creationDate
        }
        return Date()
    }

    private static func selfProfileUUID() -> String {
        guard let data = embeddedProfileData(), let profile = try? ProvisioningProfile(data: data) else { return "" }
        return profile.uuid.uuidString
    }

    private static func selfProfileData() -> Data? {
        embeddedProfileData()
    }

    /// 导入/清除配对文件后同步界面状态
    func reloadPairing() {
        pairing = PairingService.shared.current
    }

    func saveSettings() {
        persist()
        applyDDIMirror()
    }

    /// minimuxer 的 DDI 下载地址在 UserDefaults 里可覆盖
    func applyDDIMirror() {
        let prefix = settings.ddiMirrorPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaults = UserDefaults.standard

        let remote = "https://raw.githubusercontent.com"
        let image = remote + "/doronz88/DeveloperDiskImage/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/Image.dmg"
        let trust = remote + "/doronz88/DeveloperDiskImage/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/Image.dmg.trustcache"
        let manifest = remote + "/doronz88/DeveloperDiskImage/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/BuildManifest.plist"

        if prefix.isEmpty {
            for key in ["Minimuxer.ddiImageURL", "Minimuxer.ddiTrustcacheURL", "Minimuxer.ddiManifestURL"] {
                defaults.removeObject(forKey: key)
            }
            return
        }

        defaults.set(prefix + image, forKey: "Minimuxer.ddiImageURL")
        defaults.set(prefix + trust, forKey: "Minimuxer.ddiTrustcacheURL")
        defaults.set(prefix + manifest, forKey: "Minimuxer.ddiManifestURL")
    }

    private func persist() {
        if let account { store.write(account, to: "account") }
        store.write(installed, to: "apps")
        store.write(settings, to: "settings")
    }

    // MARK: - 账号

    func signIn(appleID: String,
                password: String,
                verification: DeveloperPortal.VerificationHandler?,
                onAuthRetry: (() -> Void)? = nil) async throws {
        let (account, session) = try await AuthService.shared.signIn(appleID: appleID,
                                                                    password: password,
                                                                    settings: settings,
                                                                    verification: verification,
                                                                    onAuthRetry: onAuthRetry)
        let teams = try await AuthService.shared.teams(for: account, session: session)
        guard let team = AuthService.preferredTeam(from: teams) else {
            throw SLToolError.noTeam
        }
        // 可能是「添加另一个 Apple ID」：覆盖当前账号前先把它存回保险库，
        // 否则旧账号最新的会话/证书会丢，切回来还得重新登录。
        let switchingAccount = self.account.map {
            $0.account.appleID.caseInsensitiveCompare(account.appleID) != .orderedSame
        } ?? false
        // 退出登录（signOut）会清掉本机证书缓存，但保险库里保留了同一 Apple ID 的 p12。
        // 之前重登同一个 ID 时没有把这张证书恢复回来，于是 ensureCertificateForContainer
        // 会向 Apple 申请一张新证书 —— serial 一变就和宿主签名不一致，
        // autoMaintainSigning 立刻强制“重签并覆盖安装自身”，覆盖安装又极易失败（-22410）。
        // 现在登录成功先把保险库里这张未过期、团队匹配的证书装回去：
        // serial 不变 → 身份不漂移 → 不会平白重装自身。换新团队/真过期时仍走正常的重新申请。
        if !switchingAccount,
           let vaultEntry = AccountVault.entry(for: account.appleID),
           let cached = vaultEntry.certificate,
           !cached.isExpired,
           cached.teamID == team.identifier {
            CertificateService.shared.restore(cached)
            certificateReady = true
            certificateExpiry = cached.expiry
            certificateError = nil
            // 证书换回来了，旧的身份判定结论必须作废，否则还会拿漂移时的旧结论触发重装。
            ContainerSigner.invalidateHostIdentityMatch()
            LogStore.shared.info("重新登录同一账号：已恢复保险库证书，签名身份保持不变")
        }
        if switchingAccount {
            saveCurrentToVault()
            // 本地证书属于上一个 Apple ID，不能带给新账号；
            // 旧证书（含 p12）已经随保险库存好，这里只清本机现场。
            CertificateService.shared.clearCache()
            certificateReady = false
            certificateExpiry = nil
            certificateError = nil
        }
        self.account = AccountState(account: account, session: session, team: team, teams: teams)
        persist()
        sessionCheck = .valid
        syncArchive()
        // 记住凭据（Keychain，仅本机）：令牌过期时才能静默续期，用户不会再看到「登录已失效」。
        CredentialVault.save(appleID: account.appleID, password: password)
        saveCurrentToVault(password: password)
        lastSessionRefresh = Date()
        LogStore.shared.info("当前团队：\(team.name)")
        // 配对文件是设备级的，退出登录不再删除；但如果是全新安装/被手动清掉，
        // 登录成功后要明确提示去导入，否则用户会卡在安装/刷新失败。
        if pairing == nil {
            banner = "登录成功。还没有配对文件，安装或刷新前请先到「设置 → 配对文件」导入。"
        }

        // 登录只完成认证，不会自动建证书。容器运行依赖 JITLess 证书密码，
        // 后台补齐一次，避免用户看到「容器要证书」却不知道还要手动刷新。
        // 失败不影响登录结果，容器页会提示重试。
        Task { [weak self] in
            guard let self else { return }
            await self.ensureCertificateForContainer()
            // 证书补齐后再判断一次身份：新装 / 重新登录后宿主多半是别的证书签的，
            // 这里会自动做一次对齐安装，用户不必自己去点。
            self.autoMaintainSigning(force: true)
        }
    }

    /// 为容器补齐签名证书：已有缓存则复用，否则向 Apple 申请。
    /// 与「安装/刷新」共用同一份缓存，不会重复占用证书名额。
    ///
    /// - Returns: 失败时的可读原因；成功为 nil。调用方直接把原因摆到界面上，
    ///   不要再统一成「请检查网络」。
    /// - Parameter allowNewCertificate: 是否允许在原有证书不可用时换一张新的。
    ///   默认 false：容器运行不接受"悄悄换证书"（换了 guest 就和宿主对不上）；
    ///   只有「重签自身」这条会把宿主一起换掉的路径才允许传 true。
    @discardableResult
    func ensureCertificateForContainer(allowNewCertificate: Bool = false) async -> String? {
        guard account != nil else {
            certificateReady = false
            certificateError = "还没有登录 Apple ID，无法签发容器签名证书。"
            return certificateError
        }

        // 已经就绪且缓存有效：直接返回，不打网络。
        // 之前进入 APP 页会调这里一次，`ensure` 里要拉一次「证书列表」开发者接口，
        // 于是每次切 Tab 都在联网 —— 用户感受到的「软件一直在刷新」有一半来自这里。
        if !allowNewCertificate, certificateReady,
           let record = CertificateService.shared.stored(), !record.isExpired {
            certificateExpiry = record.expiry
            certificateError = nil
            return nil
        }
        // 没证书时的自动补齐也要节流：失败后每切一次页面就重试一次，只会制造更多 1100
        if !allowNewCertificate,
           Date().timeIntervalSince(lastCertificateAttempt) < 300,
           certificateError != nil {
            return certificateError
        }
        lastCertificateAttempt = Date()

        // 钉住校验：本地这张证书如果已经不是「签宿主的那张」，就不再往 Apple 要新的 ——
        // 新证书只会让 guest 更不可能和宿主一致，正确动作是重签自身。
        // 本地记录丢失（重装 / 清数据）同样走这条：那时更要先对齐，否则就是拿一张
        // 宿主从没见过的证书去签 guest。
        if !allowNewCertificate, let pin = SigningPinStore.load() {
            let stored = CertificateService.shared.stored()
            let drifted = stored.map { !SigningPinStore.matches(serial: $0.serial) } ?? true
            if drifted {
                certificateReady = false
                let currentText = stored.map { "\($0.teamID) · \(String($0.serial.prefix(8)))" } ?? "无"
                certificateError = """
                本机证书已经不是签 SLtool 的那张（宿主用 \(pin.teamID) · \(String(pin.serial.prefix(8)))，现在是 \(currentText)）。\
                继续用它签容器应用只会和宿主对不上，请点「一键对齐：用这张证书重签 SLtool 本体」。
                """
                return certificateError
            }
        }

        do {
            // 与其它门户操作一样走统一续期通道：重装后本地令牌可能已在 Apple 侧失效，
            // 旧代码把 "Your session has expired (-1)" 直接甩到「重签失败」，
            // 其实保险库里有凭据，静默重登一次就能继续。
            let record = try await runWithRenewedSession { fresh in
                try await CertificateService.shared.ensure(team: fresh.team,
                                                           session: fresh.session)
            }
            certificateExpiry = record.expiry
            try? SLContainerRuntime.setCertificatePassword(record.password)
            SLContainerRuntime.clearStaleContainerError()
            certificateReady = true
            certificateError = nil
            saveCurrentToVault()
            // 新证书可能换了张（门户上旧的被吊销），身份判定必须重算，
            // 否则运行按钮会拿着上一张证书的结论做灰化决定。
            ContainerSigner.invalidateHostIdentityMatch()
            LogStore.shared.info("容器证书已就绪，可直接运行 APP")
            return nil
        } catch {
            certificateReady = false
            certificateError = "证书签发失败：\(error.localizedDescription)"
            LogStore.shared.warn("容器证书准备失败：\(error.localizedDescription)")
            return certificateError
        }
    }

    /// 让宿主与容器 guest 使用同一张证书 —— SideStore 的做法。
    ///
    /// 宿主的签名在「安装那一刻」就写死了，App 自己改不了正在执行的二进制；
    /// 唯一的出路是**用同一张证书把自身重签后再覆盖安装一次**。
    /// 装完之后：宿主 = 这张证书，guest 也用这张证书 → 内核在 dlopen 时没有任何理由拒绝。
    ///
    /// 这里刻意复用 `refreshSelf()`（内部走 CertificateService 缓存的那张 p12），
    /// 而不去"换一张新证书"：换新的只会让两边继续不一致。
    func alignHostSigningIdentity() async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard pairing != nil else { throw SLToolError.pairingMissing }

        aligningSelfSigning = true
        defer { aligningSelfSigning = false }

        // 先确保容器证书就绪，这一步失败就没必要往下走。
        // 这里允许换新证书：本方法本来就会把宿主一起换成这张，两边仍然一致。
        if let reason = await ensureCertificateForContainer(allowNewCertificate: true) {
            throw SLToolError.message(reason)
        }

        try await refreshSelf()

        // 记住这次真正把宿主签下来的那张证书：之后谁想再换证书，都得先过这一关
        if let record = CertificateService.shared.stored() {
            SigningPinStore.pin(serial: record.serial, teamID: record.teamID)
        }
        saveCurrentToVault()

        // 内存里的结论、以及每个 guest 的 SLSignMarker 全部作废：
        // 宿主身份变了，旧签名对新进程毫无意义。
        ContainerSigner.invalidateHostIdentityMatch()
        ContainerSigner.invalidateAll()
        // 走完这一步，宿主用的就是「容器那张」证书了 —— 之后只要自己不漂移，
        // 就永远等于 SideStore 的「装上去就一致」。
        SelfRenew.hasAligned = true
        SelfRenew.markSuccess()
        banner = "签名身份已对齐：SLtool 已用容器同一张证书重装，完全退出后重新打开再运行容器应用"
        LogStore.shared.info("已用容器证书重签自身，宿主与 guest 身份将对齐")
    }

    // MARK: - 自动续签自身（SideStore 的自动自签）

    /// 正在自动续签时的界面文案。nil 表示没在跑。
    @Published private(set) var selfRenewNote: String?
    /// 签名身份不一致时只弹窗告知，不自动覆盖安装自身。
    /// 覆盖安装依赖 LocalDevVPN 隧道、耗时长，后台自动做经常失败还打断用户；
    /// 交给用户手动「续签自身」更快，续签会用同一张证书重装并顺带对齐身份。
    @Published private(set) var signingMismatchNotice = false
    private var didNotifySigningMismatch = false
    private var autoMaintainTask: Task<Void, Never>?
    private var lastAutoMaintainKick = Date.distantPast

    /// 关闭「签名身份不一致」告知弹窗
    func dismissSigningMismatchNotice() {
        signingMismatchNotice = false
    }

    /// 每次冷启动、回到前台、登录完成后调一次。
    ///
    /// 做两件事，顺序不能反：
    ///   1. **身份不一致** → 只弹窗告知，不再自动覆盖安装自身。
    ///      覆盖安装依赖 LocalDevVPN 隧道、耗时长，后台自动做经常失败还打断用户；
    ///      交给用户手动「续签自身」，续签会用同一张证书重装并顺带对齐身份，更快也更可控。
    ///   2. 已经一致 → 只在描述文件/证书快过期时静默续签自身，
    ///      于是「证书到期 → 用户忘了点 → 又装了一次 → 身份又漂移」这条链被掐断。
    func autoMaintainSigning(force: Bool = false) {
        guard SelfRenew.isEnabled else { return }
        guard signedIn, pairing != nil else { return }
        // 有一次启动正在握手（宿主已请求重启、等新进程接管）：这时绝不能覆盖安装自身。
        // 那会重启进程，把用户的启动请求、意图文件和失败报告一起吞掉 ——
        // 表现出来就是「点启动、没报错、直接回到 APP 页」。
        if SLContainerRuntime.hasPendingGuestLaunch() {
            LogStore.shared.info("检测到有启动正在进行，暂缓自动维护签名")
            return
        }
        guard autoMaintainTask == nil, activeTask == nil, !aligningSelfSigning, !isBusy else { return }
        // 同一分钟内只看一次，避免切来切去反复触发
        if !force, Date().timeIntervalSince(lastAutoMaintainKick) < 60 { return }
        lastAutoMaintainKick = Date()

        // 1) 身份不一致（或本机已无可用证书但此前对齐过）：只弹窗告知，不自动重装。
        let usable = (try? ContainerSigner.signingIdentity(account: account)) != nil
        let drifted = usable && ContainerSigner.shouldBlockLaunch(account: account)
        let missing = !usable && (SelfRenew.hasAligned || SigningPinStore.load() != nil)
        if drifted || missing {
            // 身份已一致时把标记复位，这样下次真的漂移了还能再提醒一次。
            // 用户关闭弹窗只影响当前这一次展示，不做持久化节流：
            // 重装后每次冷启动都该让用户看到「签名不一致」这个事实。
            if !didNotifySigningMismatch {
                didNotifySigningMismatch = true
                signingMismatchNotice = true
                LogStore.shared.info("签名身份不一致：已弹窗告知，等待用户手动续签（不再自动覆盖安装自身）")
            }
            return
        }
        didNotifySigningMismatch = false

        // 2) 身份一致：到期窗口内自动续签
        guard SelfRenew.hasAligned || ContainerSigner.hostIdentityMatch(account: account)?.matched == true else {
            return
        }
        guard let due = SelfRenew.due() else { return }
        guard !SelfRenew.isCoolingDown, !SelfRenew.recentlySucceeded else { return }
        autoMaintainTask = Task { [weak self] in
            await self?.performAutoRenew(due)
            self?.autoMaintainTask = nil
        }
    }

    private func performAutoRenew(_ due: SelfRenew.Expiry) async {
        selfRenewNote = "\(due.label) \(SelfRenew.dateText(due.date)) 到期（\(SelfRenew.remainingText(due.date))），"
            + "正在用同一张证书自动续签 SLtool 自身…"
        try? await Task.sleep(nanoseconds: 1_400_000_000)
        SelfRenew.markAttempt()
        do {
            // forceRenewProfiles：不强制的话会复用本地那份快到期的描述文件，
            // 续完仍然「快到期」，下次进前台又续一次。
            try await refreshSelf(forceRenewProfiles: true)
            SelfRenew.markSuccess()
            banner = "已自动续签 SLtool，重新打开后生效"
            LogStore.shared.info("自动续签自身完成，下一次：\(SelfRenew.nextDate().map(SelfRenew.dateText) ?? "-")")
        } catch {
            SelfRenew.markFailure(error.localizedDescription)
            banner = "自动续签失败：\(error.localizedDescription)"
            LogStore.shared.warn("自动续签自身失败：\(error.localizedDescription)")
        }
        selfRenewNote = nil
    }

    /// 快捷指令预判：这次「保持签名有效」会不会真的覆盖安装自身。
    ///
    /// 会安装时必须先把 App 切到前台：后台调 suspendToHomeScreen 后
    /// installd 会一直等当前进程让位，表现就是快捷指令卡住、
    /// 再打开 App 看到任务卡停在「安装中…」。
    func maintainSigningNeedsInstall() -> Bool {
        guard signedIn, pairing != nil else { return false }
        let usable = (try? ContainerSigner.signingIdentity(account: account)) != nil
        if !usable || ContainerSigner.shouldBlockLaunch(account: account) { return true }
        return SelfRenew.due() != nil
    }

    /// 快捷指令 / 自动化入口：同步做一次「保持签名有效」，用一句话返回结论。
    ///
    /// 与 `autoMaintainSigning` 的区别：不看 60 秒节流、也不看 12 小时成功冷却，
    /// 因为这是用户（或他设的每日自动化）显式要求的一次执行。
    func maintainSigningNow() async -> String {
        guard signedIn else { return "请先登录 Apple ID" }
        guard pairing != nil else { return "还没有导入配对文件，无法重签自身" }

        let usable = (try? ContainerSigner.signingIdentity(account: account)) != nil
        if !usable || ContainerSigner.shouldBlockLaunch(account: account) {
            do {
                // 对齐要安装一次 SLtool，同样依赖设备隧道；先给出明确失败原因
                try await ensureRenewalPreconditions()
                try await alignHostSigningIdentity()
                SelfRenew.markAttempt()
                SelfRenew.hasAligned = true
                return "签名身份已对齐：SLtool 已用容器同一张证书重装，重新打开后生效"
            } catch {
                SelfRenew.markAttempt()
                SelfRenew.markFailure(error.localizedDescription)
                return "对齐失败：\(error.localizedDescription)"
            }
        }

        guard let due = SelfRenew.due() else {
            let text = SelfRenew.earliest().map {
                "\(SelfRenew.dateText($0.date))（\(SelfRenew.remainingText($0.date))）"
            } ?? "未读到有效期"
            return "签名仍然有效，最早到期 \(text)，本次无需续签"
        }

        do {
            try await refreshSelf(forceRenewProfiles: true)
            SelfRenew.markAttempt()
            SelfRenew.markSuccess()
            return "已续签 SLtool 自身（\(due.label) 原本 \(SelfRenew.dateText(due.date)) 到期），重新打开后生效"
        } catch {
            SelfRenew.markAttempt()
            SelfRenew.markFailure(error.localizedDescription)
            return "续签失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 账号授权文件

    var archive: AccountArchive? {
        account.map { AccountArchive(state: $0) }
    }

    /// 把当前登录态写成 Documents 下的授权文件，重装后可再导入。
    /// 每次账号变化都会走到这里，顺带更新"当前账号"绑定，保证导出指向正确的那份文件。
    func syncArchive() {
        guard let archive else {
            AccountArchiveStore.bindCurrentAccount(nil)
            return
        }
        AccountArchiveStore.bindCurrentAccount(archive.appleID)
        if AccountArchiveStore.saveToDocuments(archive) {
            LogStore.shared.info("账号授权文件已更新")
        }
    }

    /// 供界面展示的 JSON；masked = true 时隐藏令牌
    func archiveJSON(masked: Bool) -> String {
        guard let archive, let data = try? AccountArchiveStore.encode(archive) else { return "{}" }
        var text = String(data: data, encoding: .utf8) ?? ""
        guard masked else { return text }
        for secret in archive.secrets where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: AccountArchiveStore.mask(secret))
        }
        return text
    }

    /// 导出用文件地址（会先写一遍最新内容）。
    /// 指向当前账号自己的那份；多账号时不会导错成别的账号。
    func archiveFileURL() -> URL? {
        syncArchive()
        guard let id = account?.account.appleID else { return nil }
        let url = AccountArchiveStore.documentsURL(for: id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func restoreArchive(from url: URL) async throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            throw SLToolError.message("无法读取该文件")
        }
        try await restoreArchive(from: data)
    }

    func restoreArchive(from data: Data) async throws {
        let archive = try AccountArchiveStore.decode(data)
        account = archive.state
        sessionCheck = .unknown
        persist()
        syncArchive()
        saveCurrentToVault()
        sessionCheck = .unknown
        LogStore.shared.info("已导入账号授权：\(archive.appleID)，点「校验」确认是否仍有效")
    }

    /// 用云端账号信息校验令牌是否还有效。
    /// 手动点「校验」时走完整续期：令牌过期会先用本机凭据静默重登，再报最终结果。
    func verifySession() async {
        guard let current = account else {
            sessionCheck = .invalid("未登录")
            return
        }
        sessionCheck = .checking
        do {
            // 这是用户主动点「校验」，必须真的问一次 Apple，不能只换 anisette。
            let result = try await AuthService.shared.verify(account: current.account,
                                                             session: current.session,
                                                             settings: settings)
            _ = applySession(account: result.account, session: result.session, base: current)
            sessionCheck = .valid
        } catch {
            // 校验失败且确认是 1100：先尝试静默重登；没有凭据才把状态标成失效
            if AuthService.isSessionExpired(error) {
                do {
                    _ = try await silentReauthenticate(current, reason: "手动校验返回 1100")
                    sessionCheck = .valid
                    return
                } catch {
                    sessionCheck = .invalid(error.localizedDescription)
                    LogStore.shared.warn("账号授权校验失败：\(error.localizedDescription)")
                    return
                }
            }
            sessionCheck = .invalid(error.localizedDescription)
            LogStore.shared.warn("账号授权校验失败：\(error.localizedDescription)")
        }
    }

    /// 账号中心手动清理：删除本 App 的全部授权文件（含所有账号 + 旧文件名）。
    /// 与退出登录只删当前账号不同，这是卖机/送修前的彻底清理入口。
    func deleteArchiveFile() {
        let count = AccountArchiveStore.allDocumentURLs().count
        AccountArchiveStore.removeFromDocuments()
        AccountArchiveStore.bindCurrentAccount(account?.account.appleID)
        banner = count > 0 ? "已删除 \(count) 份授权文件" : "没有可删除的授权文件"
    }

    func switchTeam(_ team: Team) {
        guard var current = account else { return }
        // 团队变了，上一份缓存会话的配额/权限上下文不再适用
        cachedOperationAccount = nil
        current.team = team
        account = current
        persist()
        syncArchive()
        saveCurrentToVault()
    }

    // MARK: - 多账号保险库

    func refreshVault() {
        vaultEntries = AccountVault.all()
    }

    /// 把当前登录态（含 p12 与密码）写进保险库。
    /// 会话续期、团队切换、证书更新后都要调一次，否则切回来拿到的是旧令牌。
    func saveCurrentToVault(password: String? = nil) {
        guard let account else { return }
        let savedPassword = password ?? CredentialVault.password(for: account.account.appleID)
        AccountVault.upsert(state: account,
                            password: savedPassword,
                            certificate: CertificateService.shared.stored())
        refreshVault()
    }

    /// 切换到保险库里的另一个 Apple ID。
    /// 账号、团队、令牌、Anisette、p12 一次性整体切换；配对文件是设备级的，保持不动。
    /// - Returns: 失败原因；成功返回 nil。
    @discardableResult
    func activateVaultEntry(_ entry: AccountVaultEntry) async -> String? {
        guard let target = AccountVault.entry(for: entry.appleID) else {
            return "保险库里找不到 \(entry.appleID) 的凭据，可能已被删除"
        }
        // 先给当前账号留一份现场，切过去之后还能切回来
        saveCurrentToVault()

        cachedOperationAccount = nil
        lastSessionRefresh = .distantPast
        renewInFlight?.cancel()
        renewInFlight = nil

        account = target.state
        sessionCheck = .unknown
        certificateReady = false
        certificateExpiry = nil
        certificateError = nil

        if let certificate = target.certificate,
           !certificate.isExpired,
           certificate.teamID == target.state.team.identifier {
            CertificateService.shared.restore(certificate)
        } else {
            CertificateService.shared.clearCache()
        }
        if let password = target.password, !password.isEmpty {
            CredentialVault.save(appleID: target.appleID, password: password)
        }

        persist()
        syncArchive()
        syncContainerCertificateIfAvailable()
        ContainerSigner.invalidateHostIdentityMatch()
        ContainerSigner.invalidateAll()
        // 多窗口是旧账号上下文里拉起的，切账号后一律收掉，避免混用证书
        MultiTaskRegistry.shared.terminateAll()
        refreshVault()

        banner = "已切换到 \(target.appleID) · \(target.state.team.name)"
        LogStore.shared.info("账号保险库切换：\(target.appleID)")
        await ExpiryNotificationService.reschedule(apps: installed)
        return nil
    }

    @discardableResult
    func deleteVaultEntry(_ entry: AccountVaultEntry) async -> String? {
        if account?.account.appleID.lowercased() == entry.appleID.lowercased() {
            return "当前登录的账号不能从保险库删除，请先切换到别的账号或退出登录"
        }
        _ = AccountVault.remove(appleID: entry.appleID)
        CredentialVault.delete(appleID: entry.appleID)
        refreshVault()
        banner = "已从保险库删除 \(entry.appleID)"
        return nil
    }

    func signOut() {
        // 先把当前账号的完整凭据留在保险库：退出登录只清当前会话，
        // 下次切回来不该重新输密码、重新申请证书。
        let signedOutID = account?.account.appleID
        saveCurrentToVault()
        if let signedOutID { CredentialVault.delete(appleID: signedOutID) }

        account = nil
        cachedOperationAccount = nil
        certificateReady = false
        certificateExpiry = nil
        store.remove("account")
        lastSessionRefresh = .distantPast
        renewInFlight?.cancel()
        renewInFlight = nil
        CertificateService.shared.clearCache()
        AnisetteService.shared.clearCache()
        // 配对文件是「这台设备 + 这台 Mac」的，不属于某个 Apple ID：
        // 退出/换账号后必须保留，否则每次重新登录都要重新导一遍，
        // 安装/刷新会直接卡在"请先导入配对文件"。
        // 当前账号的明文授权文件必须一起删：否则重启时 load() 发现 account == nil，
        // 会从这个文件把登录态恢复回来，表现就是"退出登录 → 重启 → 又登录了"。
        // 现在按账号分文件，只删退出的这一个，其它账号的授权文件保留。
        // 卖机/送修前要清全部，请用账号中心的"删除本机授权文件"。
        AccountArchiveStore.removeFromDocuments(appleID: signedOutID)
        AccountArchiveStore.bindCurrentAccount(nil)
        device.reset()
        sessionCheck = .unknown
        banner = "已退出当前账号，会话与证书已清除；配对文件会保留，保险库中的其它账号仍可切换"
        LogStore.shared.info("已退出登录并清除当前会话与证书（账号保险库、配对文件保留）")
    }

    // MARK: - 设备

    @discardableResult
    func connectDevice() async -> String? {
        guard let pairing else {
            banner = "请先导入配对文件"
            return nil
        }
        do {
            let id = try await device.connect(pairing: pairing, settings: settings)
            // 连接成功后清掉上次失败留下的横幅，避免"好了还在报错"
            banner = nil
            return id
        } catch {
            banner = "设备连接失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 续签前的快速预检：设备隧道 + 可静默重登的凭据。
    ///
    /// 下载/打包一个包要十几秒，签名前还要连设备。先做这一步能把
    /// 「LocalDevVPN 没开」「令牌过期又没有保存密码」在真正耗时的操作前说清楚，
    /// 快捷指令后台 27 秒的窗口也不至于被无谓的下载吃掉。
    /// 快捷指令入口的预检。放在批量续签之前调用，避免 VPN 没开时
    /// 每个应用都各自重连一遍，把后台 27 秒窗口全部耗尽。
    func prepareAutomationRenewal() async throws {
        try await ensureRenewalPreconditions()
    }

    private func ensureRenewalPreconditions() async throws {
        guard signedIn, let pairing else { throw SLToolError.notSignedIn }
        if !device.isReady {
            do {
                _ = try await device.connect(pairing: pairing, settings: settings)
            } catch {
                let detail = error.localizedDescription
                // 已开 VPN 却仍失败时，问题通常是对端 IP 或隧道没真正连上；
                // 别再说一句"请先打开 VPN"让用户白折腾。
                let hint = detail.contains("LocalDevVPN") || detail.contains("utun")
                    ? "确认 LocalDevVPN 隧道已连上后点「重试」"
                    : "请到「设置 → 连接与高级」核对覆盖隧道 IP（默认 10.7.0.1），再点「重试」"
                throw SLToolError.message("设备未连接：\(detail)。\(hint)")
            }
        }
        if let account,
           account.session.isExpired,
           !CredentialVault.hasSavedCredential(for: account.account.appleID) {
            throw SLToolError.message("""
            Apple 登录已过期，且本机没有保存密码，后台无法自动重新登录。
            请到「设置 → 账号与授权」用同一 Apple ID 重新登录一次，
            登录时凭据会自动保存到本机，之后自动化就能直接续签。
            """)
        }
    }

    // MARK: - 安装 / 刷新

    func install(ipa url: URL,
                 stripExtensionsOverride: Bool? = nil,
                 forceUseTeamID: Bool = false) async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }

        // 先把任务卡亮出来，再去做网络续期，避免"选完文件几秒没动静"。
        // 副标题写明在等 Apple 设备验证：operationAccount 里的 freshen 是一次
        // 真实网络请求（本地模式最多 30 秒），期间没有进度回调，写"准备中…"
        // 用户会以为卡死。anisette 有 5 分钟缓存、会话有 120 秒缓存，正常情况
        // 不会重复请求；只有令牌过期或 1100 才会多一次往返，属必要等待。
        activeTask = InstallTask(kind: .install(url),
                                 title: url.deletingPathExtension().lastPathComponent,
                                 subtitle: "正在获取 Apple 设备验证（可能需要几秒）…")

        var runSettings = settings
        if let stripExtensionsOverride {
            runSettings.stripExtensions = stripExtensionsOverride
        }

        do {
            let record = try await runWithRenewedSession { account in
                try await self.pipeline.install(ipa: url,
                                                account: account,
                                                pairing: pairing,
                                                settings: runSettings,
                                                forceUseTeamID: forceUseTeamID)
            }
            upsert(record)
            let notes = pipeline.warningText.map { " · 预检：\($0)" } ?? ""
            banner = "\(record.name) 安装完成\(notes)"
            completeTask()
        } catch let error as SLToolError {
            if case .bundleIDOccupied(let original, let suggested) = error {
                // 不把任务卡标红，交给 UI 弹窗询问是否改用团队 ID
                activeTask = nil
                bundleIDConflict = BundleIDConflict(ipaURL: url,
                                                    original: original,
                                                    suggested: suggested,
                                                    stripExtensions: stripExtensionsOverride)
            } else {
                failTask(error)
            }
            throw error
        } catch {
            failTask(error)
            throw error
        }
    }

    /// 用户在「标识被占用」弹窗里选择改用团队 ID 后重试
    func installWithTeamID() async {
        guard let conflict = bundleIDConflict else { return }
        bundleIDConflict = nil
        do {
            if let url = conflict.ipaURL {
                try await install(ipa: url,
                                  stripExtensionsOverride: conflict.stripExtensions,
                                  forceUseTeamID: true)
            } else {
                try await refreshSelf(forceUseTeamID: true)
            }
        } catch {
            banner = error.localizedDescription
        }
    }

    func refresh(app: InstalledApp) async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }
        guard !app.isCurrentApp else {
            throw SLToolError.message("SLtool 自身不需要刷新")
        }
        guard !app.ipaFile.isEmpty else {
            throw SLToolError.message("这条记录没有缓存的 IPA，请重新选择文件安装")
        }

        if bulkTotal == 0 {
            activeTask = InstallTask(kind: .refresh(app), title: app.name, subtitle: "检查登录会话…")
        } else if var task = activeTask {
            task.kind = .refresh(app)
            task.title = app.name
            // 批量刷新时第一个应用还要负责准备账号（Anisette 网络请求），
            // 这里直接写明，避免任务卡停在"准备中…"几秒不动。
            task.subtitle = bulkDone == 0 ? "正在准备账号授权…" : "准备中…"
            task.progress = 0
            activeTask = task
        }

        do {
            let updated = try await runWithRenewedSession { account in
                try await self.pipeline.refresh(app: app, account: account, pairing: pairing, settings: self.settings)
            }
            upsert(updated)
            banner = "\(updated.name) 已刷新"
            if bulkTotal == 0 { completeTask() }
        } catch {
            if bulkTotal == 0 { failTask(error) }
            throw error
        }
    }

    /// 手动「刷新安装」：全部重签并覆盖安装（含 SLtool 自身）。
    /// 到期判断请用 `renewProfiles`，那条路径只换描述文件、不重装。
    func refreshAll(includeSelf: Bool = true) async {
        guard signedIn else {
            banner = "请先登录 Apple ID"
            return
        }
        // 与其他刷新入口（install/refresh/refreshSelf/renewProfiles）保持一致：
        // 缺配对文件时后续自身续签必然抛 pairingMissing，跑完一轮才报「失败 1 个（SLtool 自身）」
        // 属于误导。进场就拦下，直接给出可操作的提示。
        guard pairing != nil else {
            banner = "请先导入配对文件"
            return
        }

        let targets = installed.filter { !$0.isCurrentApp && !$0.ipaFile.isEmpty }
        // 形参就叫 includeSelf，这里**不能**再用同名 let：那是重声明（编译错误），
        // 退一步说即便放行，局部变量恒等于"本机确实有自身记录"，
        // includeSelf=false 会被彻底忽略，
        // 结果就是"只刷新应用"仍然把 SLtool 自己重签并覆盖安装、进程被杀重启。
        let hasSelfRecord = installed.contains { $0.isCurrentApp }
        let shouldRefreshSelf = includeSelf && hasSelfRecord
        guard !targets.isEmpty || shouldRefreshSelf else {
            banner = "没有需要刷新的应用"
            return
        }

        bulkTotal = targets.count
        bulkDone = 0
        // targets 可能为空（例如只装了 SLtool 自己）：此时不预先建任务卡，
        // 后面的 refreshSelf() 会用自己的任务卡接管，避免数组越界崩溃。
        if let first = targets.first {
            activeTask = InstallTask(kind: .refresh(first),
                                     title: first.name,
                                     subtitle: "正在准备账号授权…")
        }
        // 之前这里会先 await 一次 Anisette 网络请求再进循环，任务卡虽然已经建好，
        // 但进度要等它返回才动，用户看到的是"点完几秒没反应"。
        // 现在账号准备交给第一个应用的 runWithRenewedSession：同样只请求一次，
        // 结果缓存 120 秒给后续应用复用，少一次完整网络往返。
        var succeeded = 0
        var failures: [String] = []
        for app in targets {
            do {
                try await refresh(app: app)
                succeeded += 1
            } catch {
                failures.append(app.name)
                LogStore.shared.warn("\(app.name) 刷新失败：\(error.localizedDescription)")
            }
            bulkDone += 1
        }

        activeTask = nil
        bulkTotal = 0
        bulkDone = 0

        if shouldRefreshSelf {
            do {
                // 「刷新安装」对自身同样意味着续签：必须强制换新描述文件，
                // 复用旧文件装完日期不会变。
                try await refreshSelf(forceRenewProfiles: true)
                succeeded += 1
            } catch {
                failures.append("SLtool 自身")
                LogStore.shared.warn("自身续签失败：\(error.localizedDescription)")
            }
        }

        if failures.isEmpty {
            banner = "已刷新 \(succeeded) 个应用"
        } else {
            banner = "刷新完成：成功 \(succeeded) 个，失败 \(failures.count) 个（\(failures.joined(separator: "、"))）"
        }
    }

    // MARK: - 只续签描述文件（不重装）

    /// 给已安装应用换一份新的描述文件并注入设备（misagent），
    /// 不重签二进制、不重装应用 —— Gnoix / SideStore 的经典刷新方式。
    ///
    /// - Parameters:
    ///   - withinDays: 只处理剩余天数 ≤ 该值的应用；nil = 不限制（全部处理）。
    ///   - includeSelf: 是否连 SLtool 自身一起续签。
    @discardableResult
    func renewProfiles(withinDays: Int? = nil,
                       includeSelf: Bool = true) async -> (done: Int, failed: Int) {
        // SideStore coalescer 模式：并发调用共享同一个 Task，后来者 await 同一份结果。
        // 用户连点两次快捷指令 / UI 与快捷指令同时触发，都不会再弹「已有任务正在进行」，
        // 而是等同一个任务跑完，拿到完全相同的 (done, failed)。Task 结束自动释放。
        if let inFlight = bulkInFlight {
            return await inFlight.value
        }
        let task: Task<(done: Int, failed: Int), Never> = Task { @MainActor [weak self] in
            guard let self else { return (done: 0, failed: 0) }
            return await self.performRenewProfiles(withinDays: withinDays, includeSelf: includeSelf)
        }
        bulkInFlight = task
        defer { bulkInFlight = nil }
        return await task.value
    }

    /// 批量续签主体。只由 `renewProfiles` 的合并器调用，不要直接调用。
    @discardableResult
    private func performRenewProfiles(withinDays: Int? = nil,
                                      includeSelf: Bool = true) async -> (done: Int, failed: Int) {
        guard signedIn else {
            banner = "请先登录 Apple ID"
            return (0, 0)
        }
        guard let pairing else {
            banner = "请先导入配对文件"
            return (0, 0)
        }
        guard activeTask == nil, bulkTotal == 0, !isBusy else {
            banner = "已有任务正在进行，请稍后再试"
            return (0, 0)
        }

        // 停用的应用已经不在设备上，注入描述文件没有意义。
        let targets = installed.filter { app in
            guard !app.isCurrentApp, !app.deactivated, !app.ipaFile.isEmpty else { return false }
            guard let withinDays else { return true }
            return app.daysLeft <= withinDays
        }
        let selfApp = installed.first { $0.isCurrentApp }
        let renewSelf: Bool = {
            guard includeSelf, let selfApp else { return false }
            guard let withinDays else { return true }
            return selfApp.daysLeft <= withinDays
        }()
        guard !targets.isEmpty || renewSelf else {
            banner = "没有需要续签的应用"
            return (0, 0)
        }

        lastRenewError = nil

        // 自身用的是 ContainerSigner 选出的签名身份（可能与安装应用用的证书不同），
        // 续签自身必须按它的证书序列号去申请描述文件，否则新文件里的证书对不上签名。
        let selfIdentity = renewSelf ? (try? ContainerSigner.signingIdentity(account: account)) : nil

        bulkDone = 0
        bulkTotal = targets.count + (renewSelf ? 1 : 0)
        // 账号准备由下面第一次 runWithRenewedSession 完成并缓存 120 秒，
        // 不再额外 await 一次 Anisette 请求拖慢批量操作的首屏反馈。
        var done = 0
        /// 注入被系统拒绝后改为覆盖安装的数量
        var healed = 0
        var failures: [String] = []

        do {
            let udid = try await DeviceService.shared.connect(pairing: pairing, settings: settings)
            // 所有应用共用同一张证书：先确认它还在门户里，避免逐个重复请求。
            let certificate = try await runWithRenewedSession { account in
                try await CertificateService.shared.ensure(team: account.team, session: account.session)
            }

            func apply(_ profile: ProvisioningProfile, to app: InstalledApp) {
                guard let index = installed.firstIndex(where: { $0.bundleIdentifier == app.bundleIdentifier }) else { return }
                installed[index].expiresAt = profile.expirationDate
                installed[index].profileUUID = profile.uuid.uuidString
                installed[index].profileData = profile.data
                if app.isCurrentApp {
                    SelfRenew.recordInjectedProfile(profile)
                }
            }

            for app in targets {
                do {
                    // 只换描述文件的前提是：新文件必须包含应用当前签名用的证书。
                    // 换过团队/证书后，把一张不含原签名证书的描述文件注入进去，
                    // 应用会在下次启动时校验失败打不开；这种情况直接按覆盖安装处理。
                    // 老记录没有 profileData 时保持原行为（照常注入）。
                    let certMismatch: Bool = {
                        guard app.manualProfile == nil, let data = app.profileData,
                              let old = try? ProvisioningProfile(data: data) else { return false }
                        return !old.certificates.contains {
                            $0.serialNumberHex.caseInsensitiveCompare(certificate.serial) == .orderedSame
                        }
                    }()
                    if certMismatch {
                        throw NSError(domain: "SLtool", code: -3,
                                      userInfo: [NSLocalizedDescriptionKey: "应用签名证书与当前证书不一致"])
                    }

                    // 用户手动指定过描述文件时必须优先用它：
                    // 自动申请的新文件不一定包含原来的 App Groups，装上去反而打不开。
                    if let manual = app.manualProfile {
                        guard let parsed = try? ProvisioningProfile(data: manual),
                              parsed.expirationDate > Date() else {
                            throw NSError(domain: "SLtool", code: -1,
                                          userInfo: [NSLocalizedDescriptionKey: "手动描述文件已过期，请重新选择或改用「刷新安装」"])
                        }
                        try await DeviceService.shared.installProvisioningProfile(parsed.data)
                        apply(parsed, to: app)
                    } else {
                        let profile = try await renewProfile(for: app,
                                                             udid: udid,
                                                             certificateSerial: certificate.serial,
                                                             certificateID: certificate.portalID)
                        try await DeviceService.shared.installProvisioningProfile(profile.data)
                        apply(profile, to: app)
                    }
                    done += 1
                } catch {
                    // 与 Gnoix 一致：misagent 注入被系统拒绝时不再反复重试，
                    // 直接切「重签 + 覆盖安装」保底自愈，保证 7 天真正续上。
                    LogStore.shared.warn("\(app.name) 描述文件注入失败，改为覆盖安装：\(error)")
                    do {
                        try await refresh(app: app)
                        done += 1
                        healed += 1
                    } catch {
                        failures.append(app.name)
                        LogStore.shared.warn("\(app.name) 覆盖安装失败：\(error.localizedDescription)")
                    }
                }
                bulkDone += 1
            }

            if renewSelf, let selfApp {
                do {
                    if let manual = selfApp.manualProfile {
                        // 手动描述文件优先，原因同上面的应用循环；过期就不猜、直接报错。
                        guard let parsed = try? ProvisioningProfile(data: manual),
                              parsed.expirationDate > Date() else {
                            throw NSError(domain: "SLtool", code: -1,
                                          userInfo: [NSLocalizedDescriptionKey: "手动描述文件已过期，请重新选择或改用「刷新安装」"])
                        }
                        try await DeviceService.shared.installProvisioningProfile(parsed.data)
                        apply(parsed, to: selfApp)
                    } else {
                        guard let selfIdentity else {
                            throw NSError(domain: "SLtool", code: -2,
                                          userInfo: [NSLocalizedDescriptionKey: "没有可用的签名身份"])
                        }
                        let profile = try await renewProfile(for: selfApp,
                                                             udid: udid,
                                                             certificateSerial: selfIdentity.serial)
                        try await DeviceService.shared.installProvisioningProfile(profile.data)
                        apply(profile, to: selfApp)
                    }
                    done += 1
                } catch {
                    // 同上：注入失败就走覆盖安装。自身重装会重启进程，
                    // 这是唯一能保证自身描述文件真正更新的路径。
                    LogStore.shared.warn("自身描述文件注入失败，改为覆盖安装：\(error)")
                    do {
                        // 注入失败后的覆盖安装是保底续签，同样要换新文件。
                        try await refreshSelf(forceUseTeamID: true, forceRenewProfiles: true)
                        done += 1
                        healed += 1
                    } catch {
                        failures.append("SLtool 自身")
                        LogStore.shared.warn("自身覆盖安装失败：\(error.localizedDescription)")
                    }
                }
                bulkDone += 1
            }

            persist()
            if failures.isEmpty {
                lastRenewError = nil
                banner = healed > 0
                    ? "已续签 \(done) 个（其中 \(healed) 个因注入失败改为覆盖安装）"
                    : "已续签 \(done) 个应用的描述文件（未重装）"
            } else {
                lastRenewError = failures.joined(separator: "、")
                banner = "续签完成：成功 \(done) 个，失败 \(failures.count) 个（\(failures.joined(separator: "、"))）"
            }
        } catch {
            lastRenewError = error.localizedDescription
            banner = "续签失败：\(error.localizedDescription)"
        }

        bulkTotal = 0
        bulkDone = 0
        return (done, failures.count)
    }

    /// 单个应用的描述文件续签：申请新文件并注入设备。
    private func renewProfile(for app: InstalledApp,
                              udid: String,
                              certificateSerial: String,
                              certificateID: String = "") async throws -> ProvisioningProfile {
        try await runWithRenewedSession { account in
            let appID = try await ProvisioningService.shared.ensureAppID(bundleID: app.bundleIdentifier,
                                                                        name: app.name,
                                                                        team: account.team,
                                                                        session: account.session)
            return try await ProvisioningService.shared.renewProfile(appID: appID,
                                                                     bundleID: app.bundleIdentifier,
                                                                     certificateSerial: certificateSerial,
                                                                     certificateID: certificateID,
                                                                     udid: udid,
                                                                     team: account.team,
                                                                     session: account.session)
        }
    }

    var appIDUsageText: String { "\(appIDs.count)/\(appIDLimit)" }

    var certificateExpiryText: String {
        guard let date = certificateExpiry else { return "未创建" }
        let formatter = DateFormatter()
        // 不指定 locale/calendar，佛历或和历设备上年份会整体偏掉；
        // 带上时分秒也便于用户核对证书到底哪天哪刻到期。
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    /// 首页概览用完整日期但不带时间：例如 2026-12-2。
    /// 不带时间是为了和旁边 App ID「1/10」保持同一行、同样大小；
    /// 完整到期时间（含时分秒）仍留在「配额」页面里，需要核对时点进去看。
    var certificateCompactText: String {
        guard let date = certificateExpiry else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        // yyyy-M-d 而不是 yyyy-MM-dd：月份/日期不补零，长度和 App ID 接近。
        formatter.dateFormat = "yyyy-M-d"
        return formatter.string(from: date)
    }

    /// 读取证书与 App ID 使用情况
    ///
    /// SideStore 的做法值得照抄：**配额属于「开发者数据」，不是「登录状态」**。
    /// 拉失败（超时、1100、限流）绝不能把界面清成 0/10，也不能把 sessionCheck 打成失效——
    /// 那会让用户以为账号掉了。这里改成：
    ///   - 成功：写缓存，界面用新值；
    ///   - 失败：保留上次成功的列表（冷启动也从缓存恢复），只记一个 quotaError；
    ///   - 自动触发有节流，只有主动「刷新」才强制打网络。
    func refreshQuota(force: Bool = false) async {
        guard signedIn else { return }
        guard !loadingQuota else { return }
        // 自动刷新节流：5 分钟内最多一次。之前每次进「我的应用」都打一次开发者接口，
        // 那既慢又容易吃到 1100，用户看到的就是「打开就一直在刷新」。
        if !force, Date().timeIntervalSince(lastQuotaAttempt) < 300 { return }
        lastQuotaAttempt = Date()

        loadingQuota = true
        defer { loadingQuota = false }

        certificateExpiry = CertificateService.shared.stored()?.expiry

        do {
            // 命中 1100 会静默重登并重试一次，而不是直接把错误甩给界面
            let list = try await runWithRenewedSession(announce: false) { current in
                try await ProvisioningService.shared.fetchAppIDs(team: current.team,
                                                                 session: current.session)
            }
            appIDs = list.sorted { $0.bundleIdentifier < $1.bundleIdentifier }
            appIDLimit = Self.appIDLimit(for: currentTeamType())
            let stamp = Date()
            quotaUpdatedAt = stamp
            quotaError = nil
            store.write(appIDs, to: "quota.appIDs")
            store.write(appIDLimit, to: "quota.limit")
            store.write(stamp, to: "quota.updatedAt")
        } catch {
            // 不清空、不改 sessionCheck：保留上次的列表，只标记这次没拉到
            quotaError = error.localizedDescription
            LogStore.shared.warn("读取 App ID 列表失败（保留上次结果）：\(error.localizedDescription)")
        }
    }

    private func currentTeamType() -> TeamType {
        account?.team.type ?? .free
    }

    func deleteAppID(_ appID: AppID) async {
        guard let current = account else { return }
        do {
            try await ProvisioningService.shared.deleteAppID(appID, team: current.team, session: current.session)
            appIDs.removeAll { $0.identifier == appID.identifier }
            store.write(appIDs, to: "quota.appIDs")
            banner = "已删除 App ID \(appID.bundleIdentifier)"
        } catch {
            banner = "删除失败：\(error.localizedDescription)"
        }
    }

    private static func appIDLimit(for type: TeamType) -> Int {
        type == .free ? 10 : 100
    }

    /// 续签 SLtool 自身：把自己的包重签后装回去，数据保留
    func refreshSelf(forceUseTeamID: Bool = false, forceRenewProfiles: Bool = false) async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }

        // 先把任务卡亮出来再做网络续期。填了下载地址时 verify + 下载 + 校验
        // 可能耗时十几秒，旧代码在 renew 之后才建卡，界面上完全没动静。
        activeTask = InstallTask(kind: .selfRefresh, title: "SLtool（自身）", subtitle: "检查设备与登录状态…")
        let current = installed.first(where: { $0.isCurrentApp })

        do {
            var runSettings = settings
            // 冲突重试时直接把团队后缀开关打开，保证这次一定带上团队 ID
            if forceUseTeamID { runSettings.selfSignUsesTeamID = true }

            // 账号授权预热：freshen 是一次换 anisette 的真实网络请求，可能十几秒。
            // 它和「设备检查 + 下载 + 校验」互不依赖，并行做掉，结果会写进
            // operationAccount 的 120 秒缓存，后面的 installSelf 直接命中，
            // 用户不再经历「下载完 → 又干等授权」的串行叠加。
            // 用 Task 而非 async let：这里都在 MainActor 上，避免引入新的并发结构。
            let authWarmup = Task { @MainActor [weak self] in
                _ = try? await self?.operationAccount()
            }

            // 先确认隧道/凭据，避免下载十几秒后才发现 LocalDevVPN 没开。
            try await ensureRenewalPreconditions()
            // 下载/打包只准备一次：会话过期后的自动重登重试不会再重新下载，
            // 任务卡也不会从「连接设备」倒退到「正在下载」。
            let source = try await pipeline.prepareSelfUpdate(settings: runSettings)
            defer { source.cleanUp() }

            // 等账号预热收尾再进入安装：让缓存一定就绪，1100 重试路径也不受影响。
            // 即便预热失败也不抛（freshen 内部已 try?），交给后续业务请求判定。
            await authWarmup.value

            let record = try await runWithRenewedSession { account in
                try await self.pipeline.installSelf(source: source,
                                                    account: account,
                                                    pairing: pairing,
                                                    settings: runSettings,
                                                    previous: current,
                                                    forceRenewProfiles: forceRenewProfiles)
            }
            upsert(record)
            banner = "SLtool 已续签，重新打开后生效"
            completeTask()
        } catch let error as SLToolError {
            if case .bundleIDOccupied(let original, let suggested) = error {
                activeTask = nil
                bundleIDConflict = BundleIDConflict(ipaURL: nil,
                                                    original: original,
                                                    suggested: suggested)
            } else {
                failTask(error)
            }
            throw error
        } catch {
            failTask(error)
            throw error
        }
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// 拿到一份可用的会话：本地令牌还有效就直接用，不做任何网络请求。
    ///
    /// 之前这里是「每次安装/刷新/续签前都先去 Apple 校验一次」，一天下来同一个令牌被打十几次，
    /// Apple 侧直接判 1100 —— 用户看到的就是「老是提示登录失效」。
    /// 现在的顺序：
    ///   1. 令牌离过期还早（> 2 小时）→ 直接用，零请求；
    ///   2. 临近过期/已过期/上次校验失败 → 静默续期（本地有密码就重登，没有才提示）；
    ///   3. 10 分钟内重复调用直接复用上次结果，并发调用合并成一次。
    private func renewedAccount(force: Bool = false) async throws -> AccountState {
        guard let current = account else { throw SLToolError.notSignedIn }

        if !force {
            // expirationDate 由 Apple 随令牌下发。离过期还远（> 45 分钟）时 6 小时内不再校验：
            // 令牌本来就是长效的，反复送检只会增加被判 1100 的概率。
            // Apple 没下发有效期时按 30 分钟兜底，避免过期令牌被当成"还新鲜"一直复用。
            let expired = current.session.isExpired
            let window: TimeInterval
            if expired {
                window = 0
            } else if let expiry = current.session.expirationDate {
                window = expiry.timeIntervalSinceNow > Self.renewLeadTime ? 6 * 60 * 60 : 10 * 60
            } else {
                window = 30 * 60
            }
            // 上一次校验明确失败过就不再节流：否则用户点一次失败，接下来 10 分钟都只能失败
            let lastFailed: Bool = {
                if case .invalid = sessionCheck { return true }
                return false
            }()
            if !lastFailed, Date().timeIntervalSince(lastSessionRefresh) < window {
                return current
            }
        }

        if let inFlight = renewInFlight {
            return try await inFlight.value
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { throw SLToolError.notSignedIn }
            // force = 业务请求已经明确吃到 1100，此时不要再"先校验一次"，
            // 直接拿本机凭据重登；没有凭据就抛操作级错误。
            if force {
                return try await self.silentReauthenticate(current, reason: "业务请求返回 1100")
            }
            return try await self.performSessionRefresh(current)
        }
        renewInFlight = task
        defer { renewInFlight = nil }

        let result = try await task.value
        lastSessionRefresh = Date()
        return result
    }

    /// 拿一份会话去执行一次 Apple 侧操作；中途被判 1100 就静默重登、**自动重试一次**。
    ///
    /// 这是「点刷新/续签提示登录失效，多试几次又好了」的根治点：
    /// 令牌在 Apple 侧随时可能被提前作废（同一 Apple ID 在别的工具登录过、
    /// 或者长时间空闲），操作开始时的校验通过、几十秒后调开发者接口就吃到 1100。
    /// 以前这会把 1100 直接抛到界面，用户只能自己再点一次；现在第一次失败就地续期重跑，
    /// 用户看到的是一次成功的刷新，而不是一句"登录失效"。
    private func runWithRenewedSession<T>(announce: Bool = true,
                                         _ body: (AccountState) async throws -> T) async throws -> T {
        let account = try await operationAccount()
        do {
            return try await body(account)
        } catch {
            guard AuthService.isSessionExpired(error) else { throw error }
            LogStore.shared.warn("操作过程中命中 1100，静默重登后自动重试一次")
            // 把「正在自动重登」显式写出来，用户不会觉得步骤退回去了
            setTaskSubtitle("登录态已过期，正在自动续期…")
            let fresh = try await renewedAccount(force: true)
            setTaskSubtitle("登录已续期，正在继续…")
            do {
                let result = try await body(fresh)
                if announce { banner = "登录态已自动续期，操作已重试成功" }
                return result
            } catch {
                // 第二次仍然 1100：此时才把"需要重新登录"交给用户，
                // 之前的失败不再重复展示，避免两层错误信息互相矛盾。
                if AuthService.isSessionExpired(error) {
                    // 不把全局状态打成「登录失效」：账号还在、证书和记录都在，
                    // 只是这一次操作需要重新验证。界面继续显示已登录，避免
                    // 每次刷新都像账号掉线。
                    sessionCheck = .unknown
                    throw SLToolError.message("""
                    Apple 判定这次操作需要重新验证（1100）。账号和安装记录都还在；
                    到「设置 → 账号与授权」点「校验」，或重新登录一次即可。
                    登录后会记住凭据，之后可自动续期。
                    """)
                }
                throw error
            }
        }
    }

    /// 一次 Apple 侧操作该用哪份会话。
    ///
    /// 令牌还新鲜（离过期 > 45 分钟）时**不校验**，只把 anisette 换成新的：
    /// 校验本身就是一次认证请求，也是 1100 最常见的来源；而 anisette 必须换，
    /// 否则拿着几小时前的机器数据去调开发者接口，照样会被判过期。
    private func operationAccount() async throws -> AccountState {
        guard let current = account else { throw SLToolError.notSignedIn }

        // 30 秒内复用同一份会话。
        // 批量刷新会为**每个**应用调一次这里，而每次都要 freshen（换 anisette，
        // 一次真实网络请求）。刷 5 个应用 = 5 次白跑，还更容易吃到 1100。
        // 命中 1100 的路径走的是 renewedAccount(force: true)，不经过缓存，不受影响。
        if let cached = cachedOperationAccount,
           Date().timeIntervalSince(cached.at) < Self.operationSessionTTL {
            return cached.state
        }

        let expiry = current.session.expirationDate
        let fresh = !current.session.isExpired
            && (expiry.map { $0.timeIntervalSinceNow > Self.renewLeadTime } ?? false)
        guard fresh else {
            let renewed = try await renewedAccount()
            cachedOperationAccount = (renewed, Date())
            return renewed
        }

        var updated = current
        if let renewed = try? await AuthService.shared.freshen(current.session, settings: settings) {
            updated.session = renewed
        }
        cachedOperationAccount = (updated, Date())
        return updated
    }

    // MARK: - 门户证书

    /// 读取 Apple 开发者门户的证书列表。
    ///
    /// 以前界面直接拿 `account.session` 去请求，令牌一旦被 Apple 提前作废，
    /// 就把 "Your session has expired. Please log in. (-1)" 原样甩到列表上，
    /// 用户只能退出页面再重进。现在走统一的会话续期：命中 1100 会静默重登并重试一次。
    func portalCertificates() async throws -> [X509Certificate] {
        try await runWithRenewedSession { account in
            try await CertificateService.shared.listCertificates(team: account.team,
                                                                 session: account.session)
        }
    }

    /// 撤销门户里的一张证书，同样带 1100 自动续期重试。
    func revokePortalCertificate(_ certificate: X509Certificate) async throws -> Bool {
        try await runWithRenewedSession { account in
            try await CertificateService.shared.revoke(certificate: certificate,
                                                       team: account.team,
                                                       session: account.session)
        }
    }

    /// 平时的续期：**只换 Anisette，不把令牌送去 Apple 校验**。
    ///
    /// 旧实现每次先 `fetchAccount` 校验一次。这个校验本身就是 1100 的最大来源：
    /// Apple 对 anisette 时间戳很敏感，同一令牌反复送检，很容易被判
    /// "session has expired"；而这时令牌其实还能调开发者接口。用户看到的就是
    /// 「老是提示登录失效，再点一次又好了」。
    ///
    /// 现在只在**明确知道**令牌过期（session.isExpired）时才续期：有长效票据就免密换新，
    /// 没有才用密码重登；其余情况只换一份新 anisette 就直接用，让真正的业务请求
    /// 决定会话是否有效。业务请求真吃到 1100 时，`runWithRenewedSession` 会走 force 路径续期。
    private func performSessionRefresh(_ current: AccountState) async throws -> AccountState {
        if current.session.isExpired {
            return try await silentReauthenticate(current, reason: "令牌已过期")
        }
        do {
            let renewed = try await AuthService.shared.freshen(current.session, settings: settings)
            var updated = current
            updated.session = renewed
            self.account = updated
            self.persist()
            self.cachedOperationAccount = (updated, Date())
            return updated
        } catch {
            // Anisette 节点不可达不是登录失效：保留原会话，等真实操作去判断
            LogStore.shared.warn("换 Anisette 失败，沿用原会话：\(error.localizedDescription)")
            return current
        }
    }

    /// 用长效票据续期，票据不可用才降级密码静默重登。
    ///
    /// 票据刷新不需要密码、不会要求验证码，所以后台/快捷指令也能完成；
    /// 只有票据缺失、被 Apple 拒绝，或者设备指纹被换掉时，才会退化到密码重登。
    /// 没有可用凭据时抛一个**操作级**错误，不把全局 `sessionCheck` 打成失效——
    /// 账号、证书、安装记录都还在，只是这一次需要用户重新验证。
    private func silentReauthenticate(_ current: AccountState, reason: String) async throws -> AccountState {
        // 不做时间冷却：1100 命中后必须立刻重登，否则 runWithRenewedSession 的自动重试链会断。
        // 防止密集重登靠的是上层三道闸门——renewInFlight 合并并发、renewedAccount 的校验窗口、
        // operationAccount 的 120 秒会话缓存，这里再加冷却只会把可恢复的失败变成硬失败。
        do {
            let renewed = try await AuthService.shared.renew(account: current.account,
                                                             session: current.session,
                                                             settings: settings)
            var base = current
            base.account = renewed.account
            let updated = applySession(account: renewed.account, session: renewed.session, base: base)
            LogStore.shared.info("登录态已续期（\(reason)），无需重新登录")
            return updated
        } catch {
            LogStore.shared.warn("自动续期失败：\(error.localizedDescription)")
            let raw = error.localizedDescription
            if raw.contains("双重验证") || raw.contains("验证码")
                || raw.localizedCaseInsensitiveContains("2fa")
                || raw.localizedCaseInsensitiveContains("two-factor") {
                // 后台不能代替用户输入验证码，提前把话说清楚，避免自动化里反复重试。
                throw SLToolError.message("""
                Apple 这次要求两步验证，后台无法自动输入验证码。
                如果刚改过客户端信息或清除过 Anisette 缓存，设备指纹会变，必须重新验证一次。
                请到「设置 → 账号与授权」用同一 Apple ID 重新登录一次并完成验证码，
                登录时凭据会自动保存到本机，之后续签会继续用这次会话，一般不会再要求验证。
                账号、证书和已安装应用都不会丢。
                """)
            }
            // AuthService 已经把「没有票据/没有密码」翻成了完整中文说明，直接透传。
            if error is SLToolError { throw error }
            throw SLToolError.message("""
            登录会话已过期，自动续期未成功：\(error.localizedDescription)。
            账号和安装记录都还在；到登录页重新登录一次即可（这次会记住凭据，之后可自动续期）。
            """)
        }
    }

    private func applySession(account: Account, session: Session, base: AccountState) -> AccountState {
        var updated = base
        updated.account = account
        updated.session = session
        self.account = updated
        // 新会话立刻进缓存，紧接着的操作用它，不必再换一次 anisette
        cachedOperationAccount = (updated, Date())
        persist()
        syncArchive()
        saveCurrentToVault()
        sessionCheck = .valid
        return updated
    }

    func delete(app: InstalledApp) async {
        if !device.isReady {
            _ = await connectDevice()
        }
        guard device.isReady else {
            banner = "设备未连接，无法卸载；请先连接设备"
            return
        }
        do {
            try await device.remove(bundleID: app.bundleIdentifier)
        } catch {
            banner = "卸载失败：\(error.localizedDescription)"
            return
        }
        try? FileManager.default.removeItem(at: AppPaths.ipaCache.appendingPathComponent(app.ipaFile))
        try? FileManager.default.removeItem(at: AppPaths.staging.appendingPathComponent(app.bundleIdentifier))
        // 必须包在 withAnimation 里：否则列表先丢数据再补一帧布局，
        // 被删掉的卡片会以旧内容再画一次，看起来就是残影。
        withAnimation(.snappy(duration: 0.28)) {
            installed.removeAll { $0.bundleIdentifier == app.bundleIdentifier }
        }
        persist()
        refreshCacheSize()
        banner = "\(app.name) 已移除"
    }

    func enableJIT(_ app: InstalledApp) async {
        if !device.isReady { _ = await connectDevice() }
        guard device.isReady else {
            banner = "设备未连接，无法启用 JIT"
            return
        }

        // TXM 机型（A15/M2 起，iOS 26+）必须由调试器在 App 启动那一刻接管，
        // 应答 `brk` 内存准备请求，attach-then-detach 拿不到可写可执行内存。
        // 会话内部会 kill_existing 并挂起启动，所以这里不能先 openApp。
        if JITDeviceCapability.requiresTXMPreparation {
            do {
                try await device.startTXMJIT(
                    bundleID: app.bundleIdentifier,
                    appName: app.name,
                    jitProtocol: .universal
                ) { [weak self] event in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        switch event {
                        case .phase(let phase):
                            switch phase {
                            case .connecting: self.banner = "\(app.name) 正在连接调试器…"
                            case .launching: self.banner = "\(app.name) 正在调试模式下启动…"
                            case .attaching: self.banner = "\(app.name) 正在附加调试器…"
                            case .attached: self.banner = "\(app.name) 已启用 JIT，调试器保持连接中"
                            case .ended, .failed: break
                            }
                        case .prepared(let bytes):
                            self.banner = "\(app.name) 已准备 JIT 内存 \(bytes / 1024) KB"
                        case .attachedTo:
                            break
                        case .failure(let reason):
                            self.banner = "\(app.name) JIT 失败：\(reason)"
                        case .finished(let summary):
                            self.banner = "\(app.name) JIT 会话结束：\(summary)"
                        }
                    }
                }
            } catch let failure as JITFailure {
                banner = failure.localizedDescription ?? "JIT 启用失败"
            } catch {
                banner = "JIT 失败：\(error.localizedDescription)"
            }
            return
        }

        // 非 TXM 机型：attach 后由系统放开内存限制，先打开 App 再附加即可。
        guard openApp(app) else { return }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        do {
            _ = try await device.enableJIT(bundleID: app.bundleIdentifier,
                                           appName: app.name,
                                           waitForProcess: true)
            banner = "\(app.name) 已启用 JIT"
        } catch let failure as JITFailure {
            banner = failure.localizedDescription ?? "JIT 启用失败"
        } catch {
            banner = "JIT 失败：\(error.localizedDescription)"
        }
    }

    func exportBackup(includeCredentials: Bool = false) throws -> URL {
        try BackupService.export(apps: installed, includeCredentials: includeCredentials)
    }

    func restoreBackup(from url: URL) throws -> Int {
        let records = try BackupService.importBackup(from: url)
        for record in records {
            if let index = installed.firstIndex(where: { $0.bundleIdentifier == record.bundleIdentifier }) {
                installed[index] = record
            } else {
                installed.append(record)
            }
        }
        installed.sort { $0.installedAt > $1.installedAt }
        persist()
        banner = "已恢复 \(records.count) 条安装记录"
        return records.count
    }

    @discardableResult
    func openApp(_ app: InstalledApp) -> Bool {
        if AppOpenService.open(bundleID: app.bundleIdentifier) { return true }
        banner = "无法打开 \(app.name)，请在桌面手动打开"
        return false
    }

    // MARK: - SideStore 风格 App 操作

    /// 重签：强制申请新证书与描述文件后重新签名安装（对应 SideStore 的 Resign）。
    /// 与「刷新」的区别：刷新优先复用未过期的本地 profile，几乎不联网；重签一定换新签名身份。
    func resign(app: InstalledApp) async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }
        guard !app.ipaFile.isEmpty else {
            throw SLToolError.message("这条记录没有缓存的 IPA，请用「重新安装」或重新导入")
        }
        activeTask = InstallTask(kind: .resign(app), title: app.name, subtitle: "准备重签…")
        do {
            let updated = try await runWithRenewedSession { account in
                try await self.pipeline.refresh(app: app,
                                                account: account,
                                                pairing: pairing,
                                                settings: self.settings,
                                                forceRenewProfiles: true)
            }
            upsert(updated)
            banner = "\(updated.name) 已重签（新证书）"
            completeTask()
        } catch {
            failTask(error)
            throw error
        }
    }

    /// 重新安装：从缓存 IPA 完整重装一遍（对应 SideStore 的 Reinstall From Cache）。
    func reinstall(app: InstalledApp) async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }
        guard !app.ipaFile.isEmpty else {
            throw SLToolError.message("没有缓存的 IPA，请重新选择文件安装")
        }
        activeTask = InstallTask(kind: .reinstall(app), title: app.name, subtitle: "准备重装…")
        do {
            // 不复用暂存：走一次完整解包，等价于全新安装
            let updated = try await runWithRenewedSession { account in
                try await self.pipeline.refresh(app: app,
                                                account: account,
                                                pairing: pairing,
                                                settings: self.settings,
                                                reuseStaging: false)
            }
            upsert(updated)
            banner = "\(updated.name) 已重新安装"
            completeTask()
        } catch {
            failTask(error)
            throw error
        }
    }

    /// 停用：从设备卸载以释放免费账号名额，但保留安装记录与缓存 IPA，可随时激活恢复。
    /// 注意：应用内部数据无法备份（需要设备侧辅助 App），激活后是全新安装状态。
    func deactivate(app: InstalledApp) async {
        if !device.isReady { _ = await connectDevice() }
        guard device.isReady else {
            banner = "设备未连接，无法停用；请先连接设备"
            return
        }
        do {
            try await device.remove(bundleID: app.bundleIdentifier)
        } catch {
            banner = "停用失败：\(error.localizedDescription)"
            return
        }
        if let index = installed.firstIndex(where: { $0.id == app.id }) {
            withAnimation(.snappy(duration: 0.26)) {
                installed[index].isDeactivated = true
            }
        }
        persist()
        banner = "\(app.name) 已停用，名额已释放；数据不会保留"
    }

    /// 激活：把已停用的应用重新装回设备。
    func activate(app: InstalledApp) async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }
        guard !app.ipaFile.isEmpty else {
            throw SLToolError.message("没有缓存的 IPA，无法重新激活，请重新导入")
        }
        activeTask = InstallTask(kind: .reinstall(app), title: app.name, subtitle: "正在激活…")
        do {
            let updated = try await runWithRenewedSession { account in
                try await self.pipeline.refresh(app: app,
                                                account: account,
                                                pairing: pairing,
                                                settings: self.settings,
                                                reuseStaging: false)
            }
            var record = updated
            record.isDeactivated = false
            upsert(record)
            banner = "\(record.name) 已重新激活（全新安装，原数据不保留）"
            completeTask()
        } catch {
            failTask(error)
            throw error
        }
    }

    /// 单 App 备份：把该应用的 IPA 与安装记录打包成一个 zip（不含应用内部数据）。
    func backupApp(_ app: InstalledApp) throws -> URL {
        try BackupService.export(apps: [app], includeCredentials: false)
    }

    // MARK: - 重新安装 / 描述文件 / 数据备份（对齐 SideStore 的菜单能力）

    /// 从缓存重装：强制重新申请描述文件、不复用解包暂存，等价于"干净重装一次"。
    /// 与「刷新签名」的区别只在这一点：刷新会尽量复用暂存，重装则完全重建。
    func reinstallFromCache(_ app: InstalledApp) async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }
        guard !app.ipaFile.isEmpty else {
            throw SLToolError.message("没有缓存的安装包，请用「从 IPA 重装」重新选择文件")
        }
        activeTask = InstallTask(kind: .reinstall(app), title: app.name, subtitle: "准备重装…")
        do {
            let updated = try await runWithRenewedSession { account in
                try await self.pipeline.refresh(app: app,
                                                account: account,
                                                pairing: pairing,
                                                settings: self.settings,
                                                forceRenewProfiles: true,
                                                reuseStaging: false)
            }
            upsert(updated)
            banner = "\(updated.name) 已重新安装"
            completeTask()
        } catch {
            failTask(error)
            throw error
        }
    }

    /// 从本地 IPA 重装（替换同一 bundle id 的安装）。走完整安装流水线。
    func reinstallFromIPA(_ url: URL, previous app: InstalledApp) async throws {
        try await install(ipa: url)
        // 新包装的是另一个 bundle id 时，旧记录不该留下来变成"幽灵条目"
        if !installed.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) {
            removeRecord(app)
            LogStore.shared.info("重装后 bundle id 变化，已清掉旧记录 \(app.bundleIdentifier)")
        }
    }

    /// 给某个应用手动指定描述文件；下次续签/重装时优先使用。
    /// 传 nil 表示恢复"按包名自动申请"。
    func setManualProfile(_ data: Data?, for app: InstalledApp) {
        guard let index = installed.firstIndex(where: { $0.id == app.id }) else { return }
        installed[index].manualProfile = data
        persist()
        if let data, let parsed = try? ProvisioningProfile(data: data) {
            banner = "已为 \(app.name) 指定描述文件「\(parsed.name)」，下次续签生效"
            LogStore.shared.info("手动指定描述文件：\(parsed.name)（\(parsed.bundleIdentifier)）→ \(app.bundleIdentifier)")
        } else {
            banner = "\(app.name) 已恢复自动申请描述文件"
            LogStore.shared.info("已清除 \(app.bundleIdentifier) 的手动描述文件")
        }
    }

    /// 本机可选的描述文件（从已安装记录里收集，按 UUID 去重）。
    /// 免费账号能拿到的 profile 都来自同一个团队，直接复用比重新申请更稳。
    func availableProfiles() -> [(name: String, bundleID: String, expiry: Date, data: Data)] {
        var seen = Set<String>()
        var result: [(name: String, bundleID: String, expiry: Date, data: Data)] = []
        for app in installed {
            var candidates: [Data] = []
            if let data = app.profileData { candidates.append(data) }
            if let extras = app.extensionProfiles { candidates.append(contentsOf: extras.values) }
            for data in candidates {
                guard let parsed = try? ProvisioningProfile(data: data) else { continue }
                let key = parsed.uuid.uuidString
                guard seen.insert(key).inserted else { continue }
                result.append((name: parsed.name,
                               bundleID: parsed.bundleIdentifier,
                               expiry: parsed.expirationDate,
                               data: data))
            }
        }
        return result.sorted { $0.expiry > $1.expiry }
    }

    /// 导出应用内部数据（Documents / Library，跳过 Caches）为 zip。
    /// 走 minimuxer 的 AFC 只读通道，不需要设备侧辅助 App。
    func backupAppData(_ app: InstalledApp) async throws -> URL {
        if !device.isReady { _ = await connectDevice() }
        guard device.isReady else { throw SLToolError.deviceUnavailable("设备未连接") }

        let stamp = Int(Date().timeIntervalSince1970)
        let workRoot = AppPaths.work.appendingPathComponent("data-\(app.bundleIdentifier)-\(stamp)", isDirectory: true)
        try? FileManager.default.removeItem(at: workRoot)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)

        var files = 0
        // Documents 与 Library 是应用数据的主体；Caches、tmp 体积大且无恢复价值，跳过
        for base in ["Documents", "Library"] {
            do {
                files += try await exportAppData(bundleID: app.bundleIdentifier,
                                                 path: base,
                                                 to: workRoot.appendingPathComponent(base, isDirectory: true))
            } catch {
                LogStore.shared.warn("导出 \(base) 失败：\(error.localizedDescription)")
            }
        }

        guard files > 0 else {
            try? FileManager.default.removeItem(at: workRoot)
            throw SLToolError.message("没有导出到任何文件。常见原因：这个 App 还没写过数据，或系统不允许读取它的容器")
        }

        let zip = AppPaths.work.appendingPathComponent("\(app.name)-data-\(stamp).zip")
        try? FileManager.default.removeItem(at: zip)
        // 几万个文件打 zip 会卡住主线程，放后台
        let source = workRoot
        let target = zip
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.zipItem(at: source, to: target, shouldKeepParent: false)
        }.value
        try? FileManager.default.removeItem(at: workRoot)
        // zip 要留给分享面板用，不能立刻删；但只保留最近 2 份，避免反复导出把 work 撑爆。
        AppPaths.pruneDataExports(keep: 2)
        LogStore.shared.info("已导出 \(app.name) 应用数据：\(files) 个文件")
        return zip
    }

    /// 递归导出单个目录，返回文件数
    private func exportAppData(bundleID: String, path: String, to url: URL) async throws -> Int {
        let items = try await device.listAppData(bundleID: bundleID, path: path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)

        var count = 0
        for item in items {
            // AFC 有的实现返回绝对路径，有的只返回名字，两种都接住
            let name = (item as NSString).lastPathComponent
            guard !name.isEmpty, name != ".", name != ".." else { continue }
            let childPath = item.hasPrefix("/") ? item : (path.isEmpty ? name : "\(path)/\(name)")
            // 缓存目录直接跳过：体积大、恢复后也没用
            if childPath.lowercased().hasSuffix("/caches") || childPath.lowercased().contains("/caches/") { continue }

            let info = try? await device.appDataInfo(bundleID: bundleID, path: childPath)
            if info?.isDirectory == true {
                count += try await exportAppData(bundleID: bundleID,
                                                 path: childPath,
                                                 to: url.appendingPathComponent(name, isDirectory: true))
            } else {
                guard let data = try? await device.readAppData(bundleID: bundleID, path: childPath) else { continue }
                try? data.write(to: url.appendingPathComponent(name))
                count += 1
            }
        }
        return count
    }

    /// 只移除记录（设备上的 App 保持不动），与「删除应用」区分开。
    func removeRecord(_ app: InstalledApp) {
        if !app.ipaFile.isEmpty {
            try? FileManager.default.removeItem(at: AppPaths.ipaCache.appendingPathComponent(app.ipaFile))
        }
        withAnimation(.snappy(duration: 0.28)) {
            installed.removeAll { $0.id == app.id }
        }
        persist()
        refreshCacheSize()
        banner = "\(app.name) 的安装记录已移除（设备上的 App 未卸载）"
    }

    /// 应用详情数据（供 Info 页展示）
    func appInfo(_ app: InstalledApp) -> [(title: String, value: String)] {
        var rows: [(String, String)] = [
            ("名称", app.name),
            ("Bundle ID", app.bundleIdentifier),
            ("版本", "\(app.version) (\(app.buildVersion))"),
            ("安装时间", Self.dateText(app.installedAt)),
            ("到期时间", Self.dateText(app.expiresAt)),
            ("剩余天数", "\(app.daysLeft) 天"),
            ("App ID", app.appIDIdentifier.isEmpty ? "—" : app.appIDIdentifier),
            ("描述文件 UUID", app.profileUUID.isEmpty ? "—" : app.profileUUID),
            ("状态", app.deactivated ? "已停用" : (app.isCurrentApp ? "SLtool 自身" : "已安装")),
            ("缓存 IPA", app.ipaFile.isEmpty ? "无" : app.ipaFile)
        ]
        if let profile = app.profileData, let parsed = try? ProvisioningProfile(data: profile) {
            rows.append(("描述文件名称", parsed.name))
            rows.append(("团队 ID", parsed.teamIdentifier))
            rows.append(("描述文件有效期", Self.dateText(parsed.expirationDate)))
            rows.append(("已登记设备", "\(parsed.deviceIDs.count) 台"))
        }
        rows.append(("描述文件来源", app.manualProfile == nil ? "自动申请" : "手动指定"))
        if let data = app.manualProfile, let parsed = try? ProvisioningProfile(data: data) {
            rows.append(("手动指定", "\(parsed.name)（\(parsed.bundleIdentifier)）"))
        }
        if app.deactivated {
            rows.append(("停用说明", "已从设备卸载以释放名额，重新激活是全新安装"))
        }
        return rows
    }

    private func upsert(_ record: InstalledApp) {
        withAnimation(.snappy(duration: 0.3)) {
            if let index = installed.firstIndex(where: { $0.bundleIdentifier == record.bundleIdentifier }) {
                installed[index] = record
            } else {
                installed.append(record)
            }
            installed.sort { lhs, rhs in
                if lhs.isCurrentApp != rhs.isCurrentApp { return lhs.isCurrentApp }
                return lhs.installedAt > rhs.installedAt
            }
        }
        persist()
        refreshCacheSize()
        Task { await ExpiryNotificationService.reschedule(apps: installed) }
    }

    // MARK: - 维护

    /// 只清缓存文件（IPA 缓存、容器临时目录），保留安装记录
    func clearCache() {
        try? FileManager.default.removeItem(at: AppPaths.ipaCache)
        try? FileManager.default.removeItem(at: AppPaths.work)
        try? FileManager.default.removeItem(at: AppPaths.staging)
        // 日志也一并清掉：排障文件散落在宿主缓存和各容器数据目录里，
        // 只清 IPA/临时目录的话它们会越攒越多。
        LogStore.clearDiskLogs()
        _ = AppPaths.prepare()
        refreshCacheSize()
        banner = "缓存已清理，安装记录已保留"
    }

    var cacheSizeText: String {
        ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)
    }

    /// 后台统计缓存体积：IPA 缓存、解包暂存、临时目录，以及容器里已解包的应用。
    /// 之前只统计 IPA 缓存 + 暂存，纯本体运行时这两个目录都是空的，
    /// 于是「本地缓存」永远显示 0 KB。
    func refreshCacheSize() {
        let items = CacheItem.allCases
        Task.detached(priority: .utility) {
            var sizes: [CacheItem: Int64] = [:]
            for item in items {
                sizes[item] = AppModel.measure(item)
            }
            let total = items.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) }
            await MainActor.run {
                self.cacheItemSizes = sizes
                self.cacheBytes = total
            }
        }
    }

    /// 真正的目录统计，放在非隔离上下文里跑。
    /// `sizeOfDirectory` 是递归 enumerator：一个几 GB 的容器要遍历几万个文件，
    /// 在主线程上跑一次就是肉眼可见的卡顿，而缓存页一次渲染会问十几遍。
    nonisolated static func measure(_ item: CacheItem) -> Int64 {
        func fileSize(_ url: URL) -> Int64 {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return 0 }
            return Int64(size)
        }
        switch item {
        case .ipa: return AppPaths.sizeOfDirectory(AppPaths.ipaCache)
        case .container: return AppPaths.sizeOfDirectory(AppPaths.container)
        case .staging: return AppPaths.sizeOfDirectory(AppPaths.staging)
        case .work: return AppPaths.sizeOfDirectory(AppPaths.work)
        case .logs: return LogStore.diskLogBytes()
        case .anisette: return fileSize(Store.shared.url(for: "anisette"))
        case .anisetteServers: return fileSize(Store.shared.url(for: "anisette.servers"))
        case .certificate: return fileSize(Store.shared.url(for: "certificate"))
        case .pairing: return fileSize(Store.shared.url(for: "pairing"))
        case .audioConvert: return AppPaths.sizeOfDirectory(SLMediaConverter.cacheDirectory)
        case .voiceCache: return AppPaths.sizeOfDirectory(SLVoiceConverter.cacheDirectory)
        case .storeIPAs: return AppPaths.sizeOfDirectory(AppPaths.storeIPAs)
        case .storeMetadata: return AppPaths.sizeOfDirectory(AppPaths.storeMetadata)
        case .storeOwned: return fileSize(Store.shared.url(for: "store-owned-apps"))
        case .storeDecrypt: return AppPaths.sizeOfDirectory(AppPaths.storeDecrypt)
        }
    }

    /// 列举某个缓存项「将要被清理」的具体文件，供缓存管理页展开展示（只读，不删）。
    /// 路径与 `measure` 一一对应，保证列出的文件与分类显示的大小一致。
    /// 目录递归枚举、单文件直取；按大小降序，最多返回 200 个，避免容器副本这类
    /// 上万文件的目录把展开列表卡死。放到后台线程调用。
    nonisolated static func cacheFiles(of item: CacheItem) -> [CacheFile] {
        let fm = FileManager.default
        let maxCount = 200

        func files(in root: URL) -> [CacheFile] {
            guard let enumerator = fm.enumerator(at: root,
                                                 includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
                return []
            }
            var result: [CacheFile] = []
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                let sub = url.path.replacingOccurrences(of: root.path + "/", with: "")
                result.append(CacheFile(id: url.path, url: url, name: url.lastPathComponent,
                                        subPath: sub, bytes: Int64(values.fileSize ?? 0)))
            }
            return Array(result.sorted { $0.bytes > $1.bytes }.prefix(maxCount))
        }

        func singleFile(_ url: URL) -> [CacheFile] {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { return [] }
            return [CacheFile(id: url.path, url: url, name: url.lastPathComponent,
                              subPath: "", bytes: Int64(values.fileSize ?? 0))]
        }

        switch item {
        case .ipa: return files(in: AppPaths.ipaCache)
        case .container: return files(in: AppPaths.container)
        case .staging: return files(in: AppPaths.staging)
        case .work: return files(in: AppPaths.work)
        case .logs:
            return LogStore.diskLogFiles().map {
                CacheFile(id: $0.id, url: $0.url, name: $0.url.lastPathComponent,
                          subPath: $0.context, bytes: $0.size)
            }
        case .anisette: return singleFile(Store.shared.url(for: "anisette"))
        case .anisetteServers: return singleFile(Store.shared.url(for: "anisette.servers"))
        case .certificate: return singleFile(Store.shared.url(for: "certificate"))
        case .pairing: return singleFile(Store.shared.url(for: "pairing"))
        case .audioConvert: return files(in: SLMediaConverter.cacheDirectory)
        case .voiceCache: return files(in: SLVoiceConverter.cacheDirectory)
        case .storeIPAs: return files(in: AppPaths.storeIPAs)
        case .storeMetadata: return files(in: AppPaths.storeMetadata)
        case .storeOwned: return singleFile(Store.shared.url(for: "store-owned-apps"))
        case .storeDecrypt: return files(in: AppPaths.storeDecrypt)
        }
    }

    /// 只删除商店类缓存的纯文件，不碰任何 @MainActor 状态，可在后台线程调用。
    /// storeIPAs / storeDecrypt 可能是几 GB 目录，放后台删避免卡住主线程。
    /// 返回该项是否属于商店缓存（非商店项不处理）。
    @discardableResult
    nonisolated static func removeStoreCacheFile(_ item: CacheItem) -> Bool {
        switch item {
        case .storeIPAs: try? FileManager.default.removeItem(at: AppPaths.storeIPAs)
        case .storeMetadata: try? FileManager.default.removeItem(at: AppPaths.storeMetadata)
        case .storeOwned: Store.shared.remove("store-owned-apps")
        case .storeDecrypt: try? FileManager.default.removeItem(at: AppPaths.storeDecrypt)
        default: return false
        }
        return true
    }

    // MARK: - 缓存明细（供「缓存管理」页逐项清理）

    /// 缓存管理页展开时展示的一个具体文件（只读列举；清理仍按整类 CacheItem 进行）。
    struct CacheFile: Identifiable, Hashable, Sendable {
        let id: String          // url.path
        let url: URL
        let name: String
        let subPath: String     // 相对该类缓存根的路径；单文件时为空
        let bytes: Int64
    }

    /// 可清理项。凭据类清理后需要重新登录/配对，页面会标注影响。
    enum CacheItem: String, CaseIterable, Identifiable {
        case ipa, container, staging, work, logs, anisette, anisetteServers, certificate, pairing
        case audioConvert, voiceCache
        case storeIPAs, storeMetadata, storeOwned, storeDecrypt

        var id: String { rawValue }

        var title: String {
            switch self {
            case .ipa: return "IPA 缓存"
            case .container: return "容器应用副本"
            case .staging: return "解包暂存"
            case .work: return "临时工作目录"
            case .logs: return "运行日志"
            case .anisette: return "Anisette 设备数据"
            case .anisetteServers: return "Anisette 服务器列表"
            case .certificate: return "签名证书"
            case .pairing: return "设备配对文件"
            case .audioConvert: return "音频转换缓存"
            case .voiceCache: return "语音播放缓存"
            case .storeIPAs: return "商店下载的包"
            case .storeMetadata: return "商店元数据"
            case .storeOwned: return "已购项目列表缓存"
            case .storeDecrypt: return "解密记录与结果"
            }
        }

        var detail: String {
            switch self {
            case .ipa: return "重签用的 IPA 副本；清理后刷新需重新选择 IPA 文件"
            case .container: return "容器里已解包的应用副本；清理后需要重新导入（不影响桌面已装应用）"
            case .staging: return "解包与重签的中间目录，可安全清理"
            case .work: return "解包/压缩中间目录与数据导出包；启动时自动清理 1 小时前的残留，导出包只保留最近 2 份"
            case .logs: return "应用日志、启动快照、容器日记与崩溃日志；清理后不影响功能"
            case .anisette: return "Apple 登录设备指纹；清理后需重新登录 Apple ID"
            case .anisetteServers: return "节点缓存；清理后自动重新拉取，自定义节点会丢失"
            case .certificate: return "本机 p12 证书（含私钥）。清理后私钥无法找回，下次申请会吊销旧证书并新建一张；容器运行会暂时不可用"
            case .pairing: return "设备配对文件；清理后需重新导入配对才能连接设备"
            case .audioConvert: return "音频转换生成的语音 / M4A 输出文件（文件列表缓存）。清理后音频转换列表会一起清空。"
            case .voiceCache: return "试听 .aud / .amr 时解码生成的 WAV 缓存，文件查看器、音频转换、语音转发共用。清理后再次试听会重新解码，源文件不受影响。"
            case .storeIPAs: return "商店下载的历史版本 / 已购安装包。清理后再次下载会重新联网，下载账号不受影响。"
            case .storeMetadata: return "版本列表、应用详情等，清理后自动重新拉取，不丢登录状态。"
            case .storeOwned: return "已购项目列表缓存。清理后进「商店 → 已购项目」重新同步即可，不丢登录状态。"
            case .storeDecrypt: return "FairPlay 解密记录与结果。清理后解密历史会清空，不影响已安装的 App。"
            }
        }

        var icon: String {
            switch self {
            case .ipa: return "doc.zipper"
            case .container: return "shippingbox"
            case .staging: return "square.stack.3d.up"
            case .work: return "folder"
            case .logs: return "text.alignleft"
            case .anisette: return "fingerprint"
            case .anisetteServers: return "server.rack"
            case .certificate: return "key.fill"
            case .pairing: return "link"
            case .audioConvert: return "waveform"
            case .voiceCache: return "waveform.circle"
            case .storeIPAs: return "doc.zipper"
            case .storeMetadata: return "info.circle"
            case .storeOwned: return "bag.fill"
            case .storeDecrypt: return "lock.open"
            }
        }

        /// 高风险项：会删掉登录凭据、证书、Ani 节点配置、配对或容器应用列表。
        /// 界面上用红色感叹号标出，默认不勾选，「全选安全项」也不会带上它们。
        var isDangerous: Bool {
            switch self {
            case .anisette, .anisetteServers, .certificate, .pairing, .container:
                return true
            default:
                return false
            }
        }

        /// 可以放心批量清理的项目
        static var safeItems: [CacheItem] {
            allCases.filter { !$0.isDangerous }
        }

        /// 商店页「缓存清理」专用：只含商店自己的缓存，与设置页的全局缓存管理相互独立。
        static var storeItems: [CacheItem] {
            // 图标已是纯内存 NSCache（不落磁盘），没有可清理的磁盘缓存，故不列入。
            [.storeIPAs, .storeMetadata, .storeOwned, .storeDecrypt]
        }

        /// 是否需要二次确认（危险项）
        var needsConfirm: Bool { isDangerous }
    }

    /// 单项大小（字节）
    /// 只读后台算好的值。
    /// 以前这里直接递归扫目录，而缓存页 body 里对 totalBytes / selectedBytes
    /// 和每一行都会调它 —— 一次渲染十几遍几 GB 的目录，打开就卡死，
    /// 而 `refreshCacheSize()` 在后台算好的结果反而被绕过。
    func cacheSize(of item: CacheItem) -> Int64 {
        cacheItemSizes[item] ?? 0
    }

    /// 清理单个缓存项，返回展示文案
    @discardableResult
    func cleanCache(_ item: CacheItem) -> String {
        switch item {
        case .ipa: try? FileManager.default.removeItem(at: AppPaths.ipaCache)
        case .container:
            // 容器删除是后台异步的；必须等目录真的删完再刷新，
            // 否则缓存页会继续显示"容器应用副本 X MB"，像没清掉一样。
            ContainerManager.shared.removeAll { [weak self] in
                self?.refreshCacheSize()
            }
        case .staging: try? FileManager.default.removeItem(at: AppPaths.staging)
        case .work: try? FileManager.default.removeItem(at: AppPaths.work)
        case .logs: LogStore.clearDiskLogs()
        case .anisette: AnisetteService.shared.clearCache()
        case .anisetteServers: AnisetteServerCatalog.shared.clearCache()
        case .certificate:
            CertificateService.shared.clearCache()
            certificateReady = false
            certificateExpiry = nil
        case .pairing:
            PairingService.shared.clear()
            pairing = nil
        case .audioConvert:
            // 音频转换输出同时是「文件列表缓存」，清理时要同步清掉持久化列表。
            SLMediaConverter.clearCache()
            AudioConvertView.clearPersistedEntries()
        case .voiceCache:
            SLVoiceConverter.clearCache()
        case .storeIPAs, .storeMetadata, .storeOwned, .storeDecrypt:
            // 商店类缓存统一走 nonisolated static，供后台批量清理复用同一份逻辑。
            _ = Self.removeStoreCacheFile(item)
        }
        _ = AppPaths.prepare()
        refreshCacheSize()
        let message = "\(item.title) 已清理"
        // 不要在全局 banner 再弹一次：设置页/商店页的缓存视图各自有本地 toast 提示，
        // 这里再设 banner 会导致同一次清理出现两个「已清理」弹窗。
        LogStore.shared.info(message)
        NotificationCenter.default.post(name: .slCacheDidClean, object: item.rawValue)
        return message
    }
}