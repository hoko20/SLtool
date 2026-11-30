import Foundation
import SwiftUI
import UIKit
import SideSign
import Combine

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
    @Published var installed: [InstalledApp] = []
    @Published var settings = Settings()
    @Published var banner: String?
    @Published var activeTask: InstallTask?
    @Published var bulkDone: Int = 0
    @Published var bulkTotal: Int = 0
    @Published var appIDs: [AppID] = []
    @Published var appIDLimit: Int = 10
    @Published var certificateExpiry: Date?
    /// 容器运行所需证书是否就绪。登录本身不建证书，需要在登录后补齐。
    @Published var certificateReady = false
    @Published var loadingQuota = false
    /// 本地缓存占用（后台统计后缓存，避免每帧遍历目录）
    @Published private(set) var cacheBytes: Int64 = 0

    private var cancellables = Set<AnyCancellable>()
    /// 由「用 SLtool 打开」传进来的 IPA
    @Published var pendingImportURL: URL?
    @Published var sessionCheck: SessionCheck = .unknown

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
        load()
        observePipeline()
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
    }

    private func completeTask() {
        guard var task = activeTask else { return }
        task.running = false
        task.progress = 1
        task.error = nil
        activeTask = task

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
            try? await refreshSelf()
        }
    }

    var signedIn: Bool { account != nil }
    @Published private(set) var pairing: PairingFile?
    var deviceState: DeviceService.State { device.state }
    var deviceUDID: String? { device.udid }
    var isBusy: Bool { pipeline.running }

    var expiringCount: Int { installed.filter(\.isExpiringSoon).count }

    func load() {
        _ = AppPaths.prepare()
        account = store.read(AccountState.self, from: "account")
        installed = store.read([InstalledApp].self, from: "apps") ?? []
        settings = store.read(Settings.self, from: "settings") ?? Settings()
        applyDDIMirror()

        // 旧版本会把自身打包进缓存，这里清掉遗留文件
        try? FileManager.default.removeItem(at: AppPaths.ipaCache.appendingPathComponent("self.ipa"))

        registerSelf()

        if let staged = SelfRefreshService.takeReconciled() {
            if let index = installed.firstIndex(where: { $0.bundleIdentifier == staged.bundleIdentifier }) {
                installed[index] = staged
            } else {
                installed.append(staged)
            }
            persist()
            banner = "SLtool 已续签，有效期延长到 \(Self.dateText(staged.expiresAt))"
        }

        // 重装后本地记录为空时，自动从 Documents 里的授权文件恢复登录态
        if PairingService.shared.current == nil {
            PairingService.shared.adoptFromDocuments()
        }
        pairing = PairingService.shared.current

        if account == nil, let restored = AccountArchiveStore.loadFromDocuments() {
            account = restored.state
            store.write(restored.state, to: "account")
            LogStore.shared.info("已从授权文件恢复登录：\(restored.appleID)")
        }

        // 证书可能已缓存但 JITLess 密码未同步（例如升级/重装后），冷启动时补齐一次
        syncContainerCertificateIfAvailable()
        refreshCacheSize()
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
        // 清掉上次失败残留的 "JITLess mode is required" 错误
        SLContainerRuntime.clearGuestLaunchState()
    }

    /// 像 SideStore 一样，把自己也显示在「我的应用」里
    private func registerSelf() {
        let bundle = Bundle.main
        guard let bundleID = bundle.bundleIdentifier else { return }

        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "SLtool"
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? AppVersion.marketing
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? AppVersion.build

        let record = InstalledApp(bundleIdentifier: bundleID,
                                  name: name,
                                  version: version,
                                  buildVersion: build,
                                  icon: nil,
                                  installedAt: Self.selfInstallDate(),
                                  expiresAt: Self.selfExpiryDate(),
                                  ipaFile: "",
                                  profileUUID: Self.selfProfileUUID(),
                                  appIDIdentifier: bundleID,
                                  profileData: Self.selfProfileData(),
                                  extensionProfiles: nil,
                                  isSelf: true)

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
                verification: DeveloperPortal.VerificationHandler?) async throws {
        let (account, session) = try await AuthService.shared.signIn(appleID: appleID,
                                                                    password: password,
                                                                    settings: settings,
                                                                    verification: verification)
        let teams = try await AuthService.shared.teams(for: account, session: session)
        guard let team = AuthService.preferredTeam(from: teams) else {
            throw SLToolError.noTeam
        }
        self.account = AccountState(account: account, session: session, team: team, teams: teams)
        persist()
        sessionCheck = .valid
        syncArchive()
        LogStore.shared.info("当前团队：\(team.name)")

        // 登录只完成认证，不会自动建证书。容器运行依赖 JITLess 证书密码，
        // 后台补齐一次，避免用户看到「容器要证书」却不知道还要手动刷新。
        // 失败不影响登录结果，容器页会提示重试。
        Task { [weak self] in
            guard let self else { return }
            await self.ensureCertificateForContainer()
        }
    }

    /// 为容器补齐签名证书：已有缓存则复用，否则向 Apple 申请。
    /// 与「安装/刷新」共用同一份缓存，不会重复占用证书名额。
    func ensureCertificateForContainer() async {
        guard let current = account else { return }
        do {
            let record = try await CertificateService.shared.ensure(team: current.team,
                                                                    session: current.session)
            certificateExpiry = record.expiry
            try? SLContainerRuntime.setCertificatePassword(record.password)
            SLContainerRuntime.clearGuestLaunchState()
            certificateReady = true
            LogStore.shared.info("容器证书已就绪，可直接运行 APP")
        } catch {
            LogStore.shared.warn("容器证书准备失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 账号授权文件

    var archive: AccountArchive? {
        account.map { AccountArchive(state: $0) }
    }

    /// 把当前登录态写成 Documents 下的授权文件，重装后可再导入
    func syncArchive() {
        guard let archive else { return }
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

    /// 导出用文件地址（会先写一遍最新内容）
    func archiveFileURL() -> URL? {
        syncArchive()
        return AccountArchiveStore.existsInDocuments ? AccountArchiveStore.documentsURL : nil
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
        sessionCheck = .unknown
        LogStore.shared.info("已导入账号授权：\(archive.appleID)，点「校验」确认是否仍有效")
    }

    /// 用云端账号信息校验令牌是否还有效
    func verifySession() async {
        guard let current = account else {
            sessionCheck = .invalid("未登录")
            return
        }
        sessionCheck = .checking
        do {
            let result = try await AuthService.shared.verify(account: current.account,
                                                             session: current.session,
                                                             settings: settings)
            var updated = current
            updated.account = result.account
            updated.session = result.session
            self.account = updated
            persist()
            syncArchive()
            sessionCheck = .valid
        } catch {
            sessionCheck = .invalid(error.localizedDescription)
            LogStore.shared.warn("账号授权校验失败：\(error.localizedDescription)")
        }
    }

    func deleteArchiveFile() {
        AccountArchiveStore.removeFromDocuments()
        banner = "授权文件已删除"
    }

    func switchTeam(_ team: Team) {
        guard var current = account else { return }
        current.team = team
        account = current
        persist()
        syncArchive()
    }

    func signOut() {
        account = nil
        certificateReady = false
        certificateExpiry = nil
        store.remove("account")
        CertificateService.shared.clearCache()
        AnisetteService.shared.clearCache()
        PairingService.shared.clear()
        device.reset()
        sessionCheck = .unknown
        pairing = nil
        banner = "已退出登录，账号与配对凭据已清除（安装记录和容器数据保留）"
        LogStore.shared.info("已退出登录并清除账号、证书、配对与 Anisette 凭据")
    }

    // MARK: - 设备

    @discardableResult
    func connectDevice() async -> String? {
        guard let pairing else {
            banner = "请先导入配对文件"
            return nil
        }
        do {
            return try await device.connect(pairing: pairing, settings: settings)
        } catch {
            banner = error.localizedDescription
            return nil
        }
    }

    // MARK: - 安装 / 刷新

    func install(ipa url: URL,
                 stripExtensionsOverride: Bool? = nil,
                 forceUseTeamID: Bool = false) async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }

        // 先把任务卡亮出来，再去做网络续期，避免"选完文件几秒没动静"
        activeTask = InstallTask(kind: .install(url),
                                 title: url.deletingPathExtension().lastPathComponent,
                                 subtitle: "准备中…")

        let account = try await renewedAccount()

        var runSettings = settings
        if let stripExtensionsOverride {
            runSettings.stripExtensions = stripExtensionsOverride
        }

        do {
            let record = try await pipeline.install(ipa: url,
                                                    account: account,
                                                    pairing: pairing,
                                                    settings: runSettings,
                                                    forceUseTeamID: forceUseTeamID)
            upsert(record)
            banner = "\(record.name) 安装完成"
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
            task.subtitle = "准备中…"
            task.progress = 0
            activeTask = task
        }

        do {
            let account = try await renewedAccount()
            let updated = try await pipeline.refresh(app: app, account: account, pairing: pairing, settings: settings)
            upsert(updated)
            banner = "\(updated.name) 已刷新"
            if bulkTotal == 0 { completeTask() }
        } catch {
            if bulkTotal == 0 { failTask(error) }
            throw error
        }
    }

    func refreshAll() async {
        guard signedIn else {
            banner = "请先登录 Apple ID"
            return
        }

        let targets = installed.filter { !$0.isCurrentApp && !$0.ipaFile.isEmpty }
        let includeSelf = installed.contains { $0.isCurrentApp }
        guard !targets.isEmpty || includeSelf else {
            banner = "没有需要刷新的应用"
            return
        }

        bulkTotal = targets.count
        bulkDone = 0
        // targets 可能为空（例如只装了 SLtool 自己）：此时不预先建任务卡，
        // 后面的 refreshSelf() 会用自己的任务卡接管，避免数组越界崩溃。
        if let first = targets.first {
            activeTask = InstallTask(kind: .refresh(first), title: first.name)
        }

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

        if includeSelf {
            do {
                try await refreshSelf()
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

    var appIDUsageText: String { "\(appIDs.count)/\(appIDLimit)" }

    var certificateExpiryText: String {
        guard let date = certificateExpiry else { return "未创建" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// 读取证书与 App ID 使用情况
    func refreshQuota() async {
        guard signedIn else { return }
        loadingQuota = true
        defer { loadingQuota = false }

        certificateExpiry = CertificateService.shared.stored()?.expiry

        do {
            let current = try await renewedAccount()
            let list = try await ProvisioningService.shared.fetchAppIDs(team: current.team, session: current.session)
            appIDs = list.sorted { $0.bundleIdentifier < $1.bundleIdentifier }
            appIDLimit = Self.appIDLimit(for: current.team)
        } catch {
            LogStore.shared.warn("读取 App ID 列表失败：\(error.localizedDescription)")
        }
    }

    func deleteAppID(_ appID: AppID) async {
        guard let current = account else { return }
        do {
            try await ProvisioningService.shared.deleteAppID(appID, team: current.team, session: current.session)
            appIDs.removeAll { $0.identifier == appID.identifier }
            banner = "已删除 App ID \(appID.bundleIdentifier)"
        } catch {
            banner = "删除失败：\(error.localizedDescription)"
        }
    }

    private static func appIDLimit(for team: Team) -> Int {
        team.type == .free ? 10 : 100
    }

    /// 续签 SLtool 自身：把自己的包重签后装回去，数据保留
    func refreshSelf(forceUseTeamID: Bool = false) async throws {
        guard signedIn else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }

        // 先把任务卡亮出来再做网络续期。填了下载地址时 verify + 下载 + 校验
        // 可能耗时十几秒，旧代码在 renew 之后才建卡，界面上完全没动静。
        activeTask = InstallTask(kind: .selfRefresh, title: "SLtool（自身）", subtitle: "检查登录会话…")
        let current = installed.first(where: { $0.isCurrentApp })

        do {
            let account = try await renewedAccount()
            var runSettings = settings
            // 冲突重试时直接把团队后缀开关打开，保证这次一定带上团队 ID
            if forceUseTeamID { runSettings.selfSignUsesTeamID = true }
            let record = try await pipeline.installSelf(account: account,
                                                        pairing: pairing,
                                                        settings: runSettings,
                                                        previous: current)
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

    /// 用新的 Anisette 续期会话；失败就明确提示重新登录
    private func renewedAccount() async throws -> AccountState {
        guard let current = account else { throw SLToolError.notSignedIn }
        do {
            let result = try await AuthService.shared.verify(account: current.account,
                                                             session: current.session,
                                                             settings: settings)
            var updated = current
            updated.account = result.account
            updated.session = result.session
            self.account = updated
            persist()
            syncArchive()
            sessionCheck = .valid
            return updated
        } catch {
            let message = error.localizedDescription
            sessionCheck = .invalid(message)
            throw SLToolError.message("登录会话已失效：\(message)。请到登录页重新登录一次")
        }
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
        do {
            try await device.enableJIT(bundleID: app.bundleIdentifier)
            banner = "\(app.name) 已启用 JIT，正在打开"
            openApp(app)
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

    func openApp(_ app: InstalledApp) {
        if AppOpenService.open(bundleID: app.bundleIdentifier) { return }
        banner = "无法打开 \(app.name)，请在桌面手动打开"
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
            let account = try await renewedAccount()
            let updated = try await pipeline.refresh(app: app,
                                                     account: account,
                                                     pairing: pairing,
                                                     settings: settings,
                                                     forceRenewProfiles: true)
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
            let account = try await renewedAccount()
            // 不复用暂存：走一次完整解包，等价于全新安装
            let updated = try await pipeline.refresh(app: app,
                                                     account: account,
                                                     pairing: pairing,
                                                     settings: settings,
                                                     reuseStaging: false)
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
            let account = try await renewedAccount()
            let updated = try await pipeline.refresh(app: app,
                                                     account: account,
                                                     pairing: pairing,
                                                     settings: settings,
                                                     reuseStaging: false)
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
    }

    // MARK: - 维护

    /// 只清缓存文件（IPA 缓存、容器临时目录），保留安装记录
    func clearCache() {
        try? FileManager.default.removeItem(at: AppPaths.ipaCache)
        try? FileManager.default.removeItem(at: AppPaths.work)
        try? FileManager.default.removeItem(at: AppPaths.staging)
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
        Task.detached(priority: .utility) {
            let urls = [AppPaths.ipaCache,
                        AppPaths.staging,
                        AppPaths.work,
                        AppPaths.container,
                        AppPaths.caches]
            let bytes = urls.reduce(Int64(0)) { $0 + AppPaths.sizeOfDirectory($1) }
            await MainActor.run { self.cacheBytes = bytes }
        }
    }

    // MARK: - 缓存明细（供「缓存管理」页逐项清理）

    /// 可清理项。凭据类清理后需要重新登录/配对，页面会标注影响。
    enum CacheItem: String, CaseIterable, Identifiable {
        case ipa, container, staging, work, logs, anisette, anisetteServers, certificate, pairing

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
            }
        }

        var detail: String {
            switch self {
            case .ipa: return "重签用的 IPA 副本；清理后刷新需重新选择 IPA 文件"
            case .container: return "容器里已解包的应用副本；清理后需要重新导入（不影响桌面已装应用）"
            case .staging: return "解包与重签的中间目录，可安全清理"
            case .work: return "解包、压缩过程的临时文件，可安全清理"
            case .logs: return "本地排障日志，清理不影响功能"
            case .anisette: return "Apple 登录设备指纹；清理后需重新登录 Apple ID"
            case .anisetteServers: return "节点缓存；清理后自动重新拉取，自定义节点会丢失"
            case .certificate: return "本机 p12 证书；清理后需重新申请，容器运行会暂时不可用"
            case .pairing: return "设备配对文件；清理后需重新导入配对才能连接设备"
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
            }
        }

        /// 是否需要二次确认（凭据类）
        var needsConfirm: Bool {
            switch self {
            case .anisette, .certificate, .pairing, .container: return true
            default: return false
            }
        }
    }

    /// 单项大小（字节）
    func cacheSize(of item: CacheItem) -> Int64 {
        func fileSize(_ url: URL) -> Int64 {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return 0 }
            return Int64(size)
        }
        switch item {
        case .ipa: return AppPaths.sizeOfDirectory(AppPaths.ipaCache)
        case .container: return AppPaths.sizeOfDirectory(AppPaths.container)
        case .staging: return AppPaths.sizeOfDirectory(AppPaths.staging)
        case .work: return AppPaths.sizeOfDirectory(AppPaths.work)
        case .logs: return fileSize(AppPaths.support.appendingPathComponent("log.json"))
        case .anisette: return fileSize(Store.shared.url(for: "anisette"))
        case .anisetteServers: return fileSize(Store.shared.url(for: "anisette.servers"))
        case .certificate: return fileSize(Store.shared.url(for: "certificate"))
        case .pairing: return fileSize(Store.shared.url(for: "pairing"))
        }
    }

    /// 清理单个缓存项，返回展示文案
    @discardableResult
    func cleanCache(_ item: CacheItem) -> String {
        switch item {
        case .ipa: try? FileManager.default.removeItem(at: AppPaths.ipaCache)
        case .container: ContainerManager.shared.removeAll()
        case .staging: try? FileManager.default.removeItem(at: AppPaths.staging)
        case .work: try? FileManager.default.removeItem(at: AppPaths.work)
        case .logs: LogStore.shared.clear()
        case .anisette: AnisetteService.shared.clearCache()
        case .anisetteServers: AnisetteServerCatalog.shared.clearCache()
        case .certificate:
            CertificateService.shared.clearCache()
            certificateReady = false
            certificateExpiry = nil
        case .pairing:
            PairingService.shared.clear()
            pairing = nil
        }
        _ = AppPaths.prepare()
        refreshCacheSize()
        let message = "\(item.title) 已清理"
        banner = message
        LogStore.shared.info(message)
        return message
    }
}