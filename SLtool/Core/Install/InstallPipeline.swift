import Foundation
import SwiftUI
import SideSign
import ZIPFoundation

/// 重文件 IO 统一放到后台线程执行，避免 @MainActor 流水线被解包 / 打包 / 大文件读写卡住界面。
private enum PipelineIO {
    static func copy(from source: URL, to destination: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let accessed = source.startAccessingSecurityScopedResource()
            defer { if accessed { source.stopAccessingSecurityScopedResource() } }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: source, to: destination)
        }.value
    }

    static func unzip(_ source: URL, to destination: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.unzipItem(at: source, to: destination)
        }.value
    }

    static func zip(_ source: URL, to destination: URL, keepParent: Bool = false) async throws {
        try await Task.detached(priority: .userInitiated) {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.zipItem(at: source, to: destination, shouldKeepParent: keepParent)
        }.value
    }

    static func readData(_ url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) { try Data(contentsOf: url) }.value
    }

    static func writeData(_ data: Data, to url: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            try data.write(to: url, options: .atomic)
        }.value
    }
}

/// 安装流水线：解包 → 连接设备 → App ID → 描述文件 → 签名 → 打包 → 传输 → 安装。
@MainActor
final class InstallPipeline: ObservableObject {
    static let shared = InstallPipeline()

    @Published private(set) var step: InstallStep?
    @Published private(set) var completed: Set<InstallStep> = []
    @Published private(set) var detail: String = ""
    @Published private(set) var running = false
    @Published var errorText: String?
    /// 安装预检发现的"不阻断但值得知道"的问题（例如容器套容器）
    @Published private(set) var warningText: String?

    private init() {}

    // MARK: - 对外入口

    /// 入口互斥。
    ///
    /// `running` 只服务界面展示，它要等 perform 走到才置位；而 install() 在复制
    /// 大 IPA 的那几十秒里 isBusy 仍是 false，界面上所有 disabled(model.isBusy)
    /// 都是放行的。两个任务并行会读写同一份 staging 目录，失败分支还会把
    /// 另一个任务正在用的目录整棵删掉。这里在入口处就占住。
    private var entryBusy = false

    private func beginEntry() throws {
        guard !entryBusy else {
            throw SLToolError.message("已有安装或刷新任务在进行，请等它结束再试")
        }
        entryBusy = true
    }

    private func endEntry() { entryBusy = false }

    func install(ipa sourceURL: URL,
                 account: AccountState,
                 pairing: PairingFile,
                 settings: Settings,
                 forceUseTeamID: Bool = false) async throws -> InstalledApp {
        try beginEntry()
        defer { endEntry() }
        let cacheName = "\(UUID().uuidString).ipa"
        let cacheURL = AppPaths.ipaCache.appendingPathComponent(cacheName)
        try await PipelineIO.copy(from: sourceURL, to: cacheURL)
        do {
            // 解包之前先把"明显坏包"挡住。预检只读 ZIP 目录与 Mach-O 头，
            // 不做整包解压，几十 MB 的 IPA 也只多花零点几秒。
            let preflight = try await Task.detached(priority: .utility) {
                try IPAPreflight.check(cacheURL)
            }.value
            if !preflight.warnings.isEmpty {
                let text = preflight.warnings.joined(separator: " ")
                warningText = text
                LogStore.shared.warn("IPA 预检提示：\(text)")
            }
            return try await perform(ipaURL: cacheURL,
                                     cacheName: cacheName,
                                     account: account,
                                     pairing: pairing,
                                     settings: settings,
                                     previous: nil,
                                     forceUseTeamID: forceUseTeamID)
        } catch {
            try? FileManager.default.removeItem(at: cacheURL)
            throw error
        }
    }

    func refresh(app: InstalledApp,
                 account: AccountState,
                 pairing: PairingFile,
                 settings: Settings,
                 forceRenewProfiles: Bool = false,
                 reuseStaging: Bool = true) async throws -> InstalledApp {
        try beginEntry()
        defer { endEntry() }
        guard !app.ipaFile.isEmpty else {
            throw SLToolError.message("这条记录没有缓存的 IPA，请重新选择文件安装")
        }
        let cacheURL = AppPaths.ipaCache.appendingPathComponent(app.ipaFile)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cacheURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              ((try? cacheURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0 else {
            throw SLToolError.message("缓存的 IPA 已丢失（可能清理过缓存），请重新选择文件安装")
        }
        if forceRenewProfiles, let root = Self.stagingRoot(for: app.bundleIdentifier) {
            try? FileManager.default.removeItem(at: root)
        }
        return try await perform(ipaURL: cacheURL,
                                 cacheName: app.ipaFile,
                                 account: account,
                                 pairing: pairing,
                                 settings: settings,
                                 previous: app,
                                 reuseStaging: reuseStaging && !forceRenewProfiles,
                                 forceRenewProfiles: forceRenewProfiles,
                                 manualProfile: app.manualProfile)
    }

    /// 自身续签的源包（下载/打包并校验后的结果）。
    /// 与 Apple 会话无关：1100 自动重登只重试签名阶段，不再重新下载，
    /// 界面也就不会从「连接设备」倒退成「正在下载」。
    struct SelfUpdateSource {
        let ipaURL: URL
        let workspace: URL
        func cleanUp() { try? FileManager.default.removeItem(at: workspace) }
    }

    /// 把自己重新签一遍再装回去（续签自身）：
    /// - 设了「自身更新地址」就下载那个 IPA，否则打包当前 bundle
    /// - 全程使用临时目录，不进 IPA 缓存，由调用方在结束后清理
    func prepareSelfUpdate(settings: Settings) async throws -> SelfUpdateSource {
        try beginEntry()
        defer { endEntry() }
        let workspace = AppPaths.work.appendingPathComponent("self-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let sourceIPA: URL
        let updateURL = settings.selfUpdateURL.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !updateURL.isEmpty {
                // 只允许 https：这个地址会下载一个随后被本机证书重签并覆盖安装的包，
                // 明文 http 等于把"装什么"交给链路上的任何人。Info.plist 里
                // NSAllowsArbitraryLoads 是开着的，光靠系统 ATS 拦不住。
                guard let url = URL(string: updateURL), url.scheme?.lowercased() == "https" else {
                    throw SLToolError.message("「自身更新地址」必须是 https 链接，当前填的是：\(updateURL)")
                }
                advance(.unpack, "正在下载最新 SLtool…")
                sourceIPA = try await download(from: url, to: workspace)
                // 校验只读 ZIP 目录，实测几十 MB 也只要几毫秒。文案合并在同一句，
                // 避免单独停一帧让人误以为在做什么重活。真正的耗时在下载与账号预热。
                try await validateSelfIPA(at: sourceIPA)
                advance(.unpack, "下载包校验通过，正在准备账号授权…")
                LogStore.shared.info("自身续签使用下载包：\(url.absoluteString)")
            } else {
                advance(.unpack, "打包当前 SLtool…")
                sourceIPA = try await packCurrentBundle(in: workspace)
            }
        } catch {
            try? FileManager.default.removeItem(at: workspace)
            throw error
        }
        return SelfUpdateSource(ipaURL: sourceIPA, workspace: workspace)
    }

    func installSelf(source: SelfUpdateSource,
                     account: AccountState,
                     pairing: PairingFile,
                     settings: Settings,
                     previous: InstalledApp?,
                     forceRenewProfiles: Bool = false) async throws -> InstalledApp {
        try beginEntry()
        defer { endEntry() }
        return try await perform(ipaURL: source.ipaURL,
                                 cacheName: "",
                                 account: account,
                                 pairing: pairing,
                                 settings: settings,
                                 previous: previous,
                                 isSelfSign: true,
                                 forceRenewProfiles: forceRenewProfiles)
    }

    private func packCurrentBundle(in workspace: URL) async throws -> URL {
        let stage = workspace.appendingPathComponent("stage", isDirectory: true)
        let payload = stage.appendingPathComponent("Payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)

        let source = Bundle.main.bundleURL
        let destination = payload.appendingPathComponent(source.lastPathComponent)
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.copyItem(at: source, to: destination)
        }.value

        let ipa = workspace.appendingPathComponent("self.ipa")
        try await PipelineIO.zip(stage, to: ipa)
        return ipa
    }

    /// 下载自身更新包：直接流式落盘，不在内存里堆整份 IPA。
    /// 之前 `data(for:)` 把几十 MB 读成 Data，再写一次盘，慢且吃内存；
    /// 现在由 URLSession 写入临时文件，完成后一次 move，并给网络抖动一次重试。
    private func download(from url: URL, to workspace: URL) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("SLtool/\(AppVersion.marketing)", forHTTPHeaderField: "User-Agent")

        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var lastError: Error?
        for attempt in 0..<2 {
            if attempt > 0 {
                advance(.unpack, "网络抖动，正在重试下载（2/2）…")
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
            do {
                let (tempURL, response): (URL, URLResponse) = try await withCheckedThrowingContinuation { continuation in
                    let task = session.downloadTask(with: request) { temp, resp, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let temp, let resp {
                            continuation.resume(returning: (temp, resp))
                        } else {
                            continuation.resume(throwing: SLToolError.message("下载返回空内容"))
                        }
                    }
                    // 字节级进度：任务卡显示百分比 + 已下大小，用户能看出在动，
                    // 而不是对着一句「正在下载」干等十几秒以为卡死。
                    // completion handler 形式拿不到 didWriteData，这里轮询 task 的字节计数；
                    // 每 200ms 一次、结束自动退出，开销可忽略。只在主 actor 写 SwiftUI 状态。
                    Task { @MainActor [weak self] in
                        let fmt = ByteCountFormatter()
                        fmt.countStyle = .file
                        while !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: 200_000_000)
                            guard task.state == .running else { break }
                            // 下载回调先于轮询唤醒：若文案已进入下一阶段，就别把进度写回去覆盖。
                            guard (self?.detail.hasPrefix("正在下载") ?? false) else { break }
                            let got = task.countOfBytesReceived
                            guard got > 0 else { continue }
                            let expected = task.countOfBytesExpectedToReceive
                            let now = fmt.string(fromByteCount: got)
                            if expected > 0 {
                                let total = fmt.string(fromByteCount: expected)
                                let pct = min(99, Int(Double(got) / Double(expected) * 100))
                                self?.detail = "正在下载最新 SLtool… \(pct)%（\(now) / \(total)）"
                            } else {
                                self?.detail = "正在下载最新 SLtool… 已下载 \(now)"
                            }
                        }
                    }
                    task.resume()
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                guard (200...299).contains(status) else {
                    throw SLToolError.message("下载失败（HTTP \(status)）：检查「自身更新地址」，或改回留空用当前包续签")
                }
                let size = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size > 0 else {
                    throw SLToolError.message("下载到的安装包是空的，请检查「自身更新地址」")
                }

                let target = workspace.appendingPathComponent("downloaded.ipa")
                if FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.removeItem(at: target)
                }
                try FileManager.default.moveItem(at: tempURL, to: target)
                advance(.unpack, "下载完成，正在校验安装包…")
                return target
            } catch {
                lastError = error
                let transient = AnisetteService.isTransientNetworkError(error)
                if !transient || attempt == 1 { break }
                LogStore.shared.warn("自身更新包下载遇到网络抖动，准备重试：\(error.localizedDescription)")
            }
        }
        throw SLToolError.message("下载 SLtool 失败：\(lastError?.localizedDescription ?? "未知错误")。检查网络 / VPN 或「自身更新地址」，也可改回留空用当前包续签")
    }

    /// 确认下载到的包确实是 SLtool，避免把别的应用当自身装进去。
    ///
    /// 只读 ZIP 目录 + Info.plist 里的 Bundle ID 就能判定，不再整包解压：
    /// 之前为了读一个 Info.plist 把几十 MB 的 IPA 全部 unpack 到磁盘，
    /// 上千个文件逐个落盘正是「校验下载文件很慢」的根源。
    private func validateSelfIPA(at ipaURL: URL) async throws {
        let bundleID = try await Task.detached(priority: .utility) {
            try IPAPreflight.readBundleID(ipaURL)
        }.value

        let current = Bundle.main.bundleIdentifier ?? Settings.selfBaseBundleID
        // CI 产物始终是基础 ID；本机可能是「团队前缀.基础 ID」或历史遗留的「基础 ID.后缀」。
        let baseID = Settings.selfBaseBundleID
        // 必须按「点分段」精确匹配，不能用 contains 子串：
        // 子串判断会放过 com.evil.com.hoko20.SLtool、xcom.hoko20.SLtool 这类伪装包，
        // 而下载包会被用本机证书重签并覆盖安装，等于把配对/会话交出去。
        func isSelfIdentifier(_ ident: String) -> Bool {
            ident == baseID
                || ident.hasPrefix(baseID + ".")      // 基础 ID.后缀（历史写法）
                || ident.hasSuffix("." + baseID)      // 团队前缀.基础 ID
        }
        let isSelf = isSelfIdentifier(bundleID) && isSelfIdentifier(current)
        guard isSelf else {
            throw SLToolError.message("下载的 IPA 不是 SLtool（包名 \(bundleID)，当前安装为 \(current)）")
        }
    }

    // MARK: - 主流程

    /// 手动指定的描述文件是否适用于某个包名（支持通配）
    private func profileMatches(_ profile: ProvisioningProfile, bundleID: String) -> Bool {
        let pattern = profile.bundleIdentifier
        if pattern.isEmpty || pattern == "*" { return true }
        if pattern == bundleID { return true }
        if pattern.hasSuffix("*") {
            return bundleID.hasPrefix(String(pattern.dropLast()))
        }
        return false
    }

    private func perform(ipaURL: URL,
                         cacheName: String,
                         account: AccountState,
                         pairing: PairingFile,
                         settings: Settings,
                         previous: InstalledApp?,
                         reuseStaging: Bool = false,
                         isSelfSign: Bool = false,
                         forceUseTeamID: Bool = false,
                         forceRenewProfiles: Bool = false,
                         manualProfile: Data? = nil) async throws -> InstalledApp {
        // 是否给标识加团队后缀：自身签名和导入安装各有独立开关；冲突重试时强制开启
        let useTeamID: Bool
        if isSelfSign {
            useTeamID = settings.selfSignUsesTeamID || forceUseTeamID
        } else {
            useTeamID = settings.importUsesTeamID || forceUseTeamID
        }
        // 兜底：入口锁已经挡住并发，这里再拦一次绕过入口直接调 perform 的路径
        guard !running else {
            throw SLToolError.message("已有任务正在执行，请稍候")
        }
        running = true
        completed = []
        errorText = nil
        warningText = nil
        defer {
            running = false
            step = nil
        }

        let workspace = AppPaths.work.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        do {
            // 1. 解包（刷新时优先复用上次的解包目录）
            let stagingRoot = Self.stagingRoot(for: previous?.bundleIdentifier)
            var unpacked: URL
            var usedStaging = false

            if reuseStaging,
               let stagingRoot,
               FileManager.default.fileExists(atPath: stagingRoot.appendingPathComponent("Payload").path),
               (try? findApp(in: stagingRoot)) != nil {
                advance(.unpack, "复用已解包目录…")
                unpacked = stagingRoot
                usedStaging = true
                LogStore.shared.info("复用暂存目录，跳过解包")
            } else {
                advance(.unpack, "读取 IPA…")
                unpacked = workspace.appendingPathComponent("unpacked", isDirectory: true)
                do {
                    try await PipelineIO.unzip(ipaURL, to: unpacked)
                } catch {
                    LogStore.shared.error("解包失败：\(error.localizedDescription)")
                    throw SLToolError.message("这个文件无法解压，可能不是有效的 IPA 或已损坏")
                }
            }
            let appURL = try findApp(in: unpacked)

            // 续签自愈：老版本自身重签会剥掉 PlugIns/LiveProcess.appex，而
            // packCurrentBundle 打包的是「当前已缺 appex」的 bundle，越续越缺。
            // CI 新包已在 app 根目录内置 LiveProcessBackup.zip（不在 PlugIns，
            // 因此既不会被系统当扩展扫描、也不会被 stripExtensions 删除）。
            // 这里检测到缺失就解压恢复，让它重新进入后面的标识对齐(4.4)与签名，
            // 从而补回多任务组件。备份缺失（老包）时静默跳过，不阻断续签主流程。
            if isSelfSign {
                await Self.restoreAppExtensionFromBackup(in: appURL)
            }

            // 自身签名绝不能剥离扩展：PlugIns/LiveProcess.appex 是多任务组件，
            // 剥掉之后「在新窗口打开」永远报"当前安装包里没有多任务组件"，
            // 而且每次续签自身都会再剥一次 —— 一旦剥掉就再也补不回来
            // （packCurrentBundle 打包的就是当前已经缺 appex 的 bundle）。
            if settings.stripExtensions && !isSelfSign {
                let removed = Self.stripExtensions(at: appURL)
                if removed > 0 {
                    LogStore.shared.info("已移除 \(removed) 个应用扩展以节省 App ID")
                }
            }

            guard var bundle = AppBundle(fileURL: appURL) else {
                throw SLToolError.message("无法解析 IPA 中的应用")
            }

            // 标识改写规则（SideStore 的做法）：
            // 1) 刷新已安装记录时一律沿用已装标识，绝不因开关变化而改动，避免覆盖失败/占新名额。
            // 2) 首次安装按开关决定是否加「原始ID.团队ID」后缀（团队 ID 大写）。
            //    自身签名的基础 ID 固定为 com.hoko20.SLtool；普通导入用 IPA 原始 ID。
            let originalID = bundle.bundleIdentifier
            let teamsID = account.team.identifier
            let targetID: String
            if let installed = previous?.bundleIdentifier, installed.contains(".") {
                targetID = installed
            } else if isSelfSign {
                targetID = Self.selfTargetBundleID(settings: settings, teamID: teamsID, useTeamID: useTeamID)
            } else {
                targetID = useTeamID
                    ? Settings.bundleID(originalID, withTeamID: teamsID)
                    : originalID
            }
            if bundle.bundleIdentifier != targetID {
                try Self.rewriteBundleIdentifier(at: bundle.fileURL, to: targetID)
                guard let refreshed = AppBundle(fileURL: appURL) else {
                    throw SLToolError.message("改写包名后无法重新解析应用")
                }
                bundle = refreshed
                LogStore.shared.info("安装标识 \(originalID) → \(targetID)")
            }

            // 对应 SideStore 的 verifyApp：包结构、可执行文件、系统版本
            try Self.verify(appURL: appURL, bundle: bundle)
            var bundleID = bundle.bundleIdentifier
            detail = "\(bundle.name) \(bundle.version)"

            // 2. 设备
            advance(.prepare, "连接设备…")
            let udid = try await DeviceService.shared.connect(pairing: pairing, settings: settings)

            // 3. 证书（重签时强制换新，普通刷新本地有就不联网）
            // 续签/重签只换描述文件，不再强制换证书。
            // 以前 forceRenewProfiles 会把本地那张证书吊销再申请一张：
            // 免费账号证书名额只有两张，频繁续签很快触发
            // "Maximum number of certificates reached"，还会让已安装应用的签名身份漂移。
            // 证书过期/被吊销时 ensure() 自己会发现并重建，不需要每次强制。
            let certificate = try await CertificateService.shared.ensure(team: account.team,
                                                                        session: account.session,
                                                                        forceNew: false)
            let keyStore = try CertificateService.shared.keyStore(from: certificate)

            // 4. 描述文件：能复用本机缓存就完全不联网（重签时强制重新申请）
            var profiles: [ProvisioningProfile] = []
            var appIDIdentifier = previous?.appIDIdentifier ?? ""
            var reusedLocalProfile = false

            if let previous, !forceRenewProfiles,
               let cached = Self.reusableProfiles(previous: previous,
                                                  bundle: bundle,
                                                  expectedBundleID: bundleID,
                                                  udid: udid,
                                                  certificateSerial: certificate.serial) {
                reusedLocalProfile = true
                profiles = cached
                advance(.appID, "复用已登记的 App ID")
                advance(.profile, "复用本地描述文件（不联网，共 \(cached.count) 份）")
                LogStore.shared.info("命中本地描述文件 \(cached.count) 份，本次刷新不联网")
            }

            if !reusedLocalProfile {
                // 设备注册统一由 ensureProfile 内部完成（团队级描述文件也会校验 UDID），
                // 这里不再单独发一次冗余请求。
                // 4.1 先解决 Bundle ID：被别的团队占用时自动加后缀，并改写 Info.plist
                //     主应用改名后，扩展必须同步改成「新主前缀 + 原后缀」，否则 installd 会拒绝
                var renamed = false
                let originalMainID = bundle.bundleIdentifier

                advance(.appID, "准备 \(originalMainID)…")
                let resolvedMain: (bundleID: String, appID: AppID)
                if useTeamID {
                    // 已带团队后缀，标识一般独占；万一仍被占用，按原有 fallback 处理
                    resolvedMain = try await ProvisioningService.shared.ensureAppIDWithFallback(
                        bundleID: originalMainID,
                        name: bundle.name,
                        team: account.team,
                        session: account.session
                    )
                } else {
                    // 用户明确要求用原始 ID：被占用时给出可一键改用团队 ID 的提示
                    do {
                        let appID = try await ProvisioningService.shared.ensureAppID(
                            bundleID: originalMainID,
                            name: bundle.name,
                            team: account.team,
                            session: account.session
                        )
                        resolvedMain = (originalMainID, appID)
                    } catch {
                        guard ProvisioningService.isUnavailable(error) else { throw error }
                        let suggested = Settings.bundleID(originalMainID, withTeamID: account.team.identifier)
                        throw SLToolError.bundleIDOccupied(original: originalMainID, suggested: suggested)
                    }
                }
                if appIDIdentifier.isEmpty { appIDIdentifier = resolvedMain.appID.identifier }

                let finalMainID = resolvedMain.bundleID
                if finalMainID != originalMainID {
                    try Self.rewriteBundleIdentifier(at: bundle.fileURL, to: finalMainID)
                    renamed = true
                    LogStore.shared.info("主应用改名 \(originalMainID) → \(finalMainID)")
                }

                // 扩展**不**申请独立 App ID。
                //
                // App Extension 属于宿主 App ID：它的 application-identifier 与宿主一致，
                // 用的也是宿主的描述文件，Apple 侧不需要（也不该）为它单独注册标识。
                // 之前这里对每个扩展 ensureAppID，等于白烧一个名额
                // （免费账号 10 个 App ID 里直接少一个），还多申请一份多余 profile。
                //
                // 扩展的标识由后面的 alignEmbeddedExtensionIdentifiers 统一对齐成
                // 「当前主 id + .扩展目录名」，保证前缀关系正确。
                for ext in bundle.appExtensions {
                    LogStore.shared.info("扩展 \(ext.bundleIdentifier) 复用宿主 App ID 与描述文件，不单独注册")
                }

                if renamed, let refreshed = AppBundle(fileURL: appURL) {
                    bundle = refreshed
                    bundleID = refreshed.bundleIdentifier
                    detail = "\(bundle.name) \(bundle.version)"
                    LogStore.shared.info("已改写包名，最终 Bundle ID：\(bundleID)")
                }

                // 4.2 申请描述文件（此时用的是最终 Bundle ID）。
                // 只给主 app 申请：扩展复用宿主的这份，不再各要一份。
                for target in [bundle] {
                    advance(.profile, "申请描述文件…")

                    // 手动指定的描述文件优先：用户在「Provisioning Profile」菜单里选过就直接用，
                    // 不再按包名向门户申请，避免每次续期都换一份新的。
                    if let manualProfile,
                       let parsed = try? ProvisioningProfile(data: manualProfile),
                       profileMatches(parsed, bundleID: target.bundleIdentifier) {
                        profiles.append(parsed)
                        LogStore.shared.info("使用手动指定的描述文件：\(parsed.name) → \(target.bundleIdentifier)")
                        if appIDIdentifier.isEmpty { appIDIdentifier = parsed.bundleIdentifier }
                        continue
                    }

                    let appID = try await ProvisioningService.shared.ensureAppID(bundleID: target.bundleIdentifier,
                                                                                 name: target.name,
                                                                                 team: account.team,
                                                                                 session: account.session)
                    if appIDIdentifier.isEmpty { appIDIdentifier = appID.identifier }

                    // App Group 必须在生成 profile 之前关联好，否则 profile 里不会
                    // 带 application-groups，LiveProcess.appex 就拿不到共享容器。
                    // 失败不阻断主流程：老账号可能没有创建 App Group 的权限，
                    // 这时只是多任务不可用，容器本身照常跑。
                    if isSelfSign {
                        do {
                            let group = try await ProvisioningService.shared.ensureAppGroup(appID: appID,
                                                                                           team: account.team,
                                                                                           session: account.session)
                            LogStore.shared.info("App Group 就绪：\(group)")
                        } catch {
                            LogStore.shared.warn("App Group 关联失败（多任务将不可用）：\(error.localizedDescription)")
                        }
                    }

                    // forceRenewProfiles 的语义是「强制换一份新描述文件」。
                    // ensureProfile 会复用门户里尚未过期的旧文件，到期时间不会往后推，
                    // 于是「刷新安装/续签自身」装完日期还是旧的，7 天后照样打不开。
                    // 这里走 renewProfile：让 Apple 重新签发，成功后清理同标识旧文件。
                    let profile: ProvisioningProfile
                    if forceRenewProfiles {
                        profile = try await ProvisioningService.shared.renewProfile(appID: appID,
                                                                                    bundleID: target.bundleIdentifier,
                                                                                    certificateSerial: certificate.serial,
                                                                                    certificateID: certificate.portalID,
                                                                                    udid: udid,
                                                                                    team: account.team,
                                                                                    session: account.session)
                    } else {
                        profile = try await ProvisioningService.shared.ensureProfile(appID: appID,
                                                                                     bundleID: target.bundleIdentifier,
                                                                                     certificateSerial: certificate.serial,
                                                                                     certificateID: certificate.portalID,
                                                                                     udid: udid,
                                                                                     team: account.team,
                                                                                     session: account.session)
                    }
                    profiles.append(profile)
                }
            }

            // 4.3 把签名证书信息写进包内（对应 embedSigningCert）
            try Self.embedSigningCert(into: appURL, certificate: certificate)

            // 4.4 把 PlugIns 里每个扩展的 bundle id 对齐到当前主 id。
            // 系统校验要求 appex 的 CFBundleIdentifier 以父 app 的 id 为前缀；
            // 主 id 一旦带上团队后缀（如 com.x.App.PJP25LQZNX），CI 里静态写死的
            // com.x.App.LiveProcess 就不再是子前缀，安装会直接被拒。
            if isSelfSign {
                Self.alignEmbeddedExtensionIdentifiers(in: appURL)
            }

            // 5. 签名
            advance(.sign, "签名 \(bundle.name)…")
            try await SigningService.shared.sign(appURL: appURL,
                                                 team: account.team,
                                                 keyStore: keyStore,
                                                 profiles: profiles)

            // 6. 重新打包
            advance(.package, "重新打包…")
            let signedIPA = workspace.appendingPathComponent("signed.ipa")
            if FileManager.default.fileExists(atPath: signedIPA.path) {
                try FileManager.default.removeItem(at: signedIPA)
            }
            try await PipelineIO.zip(unpacked, to: signedIPA)
            let data = try await PipelineIO.readData(signedIPA)

            let icon = bundle.iconURL.flatMap { try? Data(contentsOf: $0) }
            let expiry = profiles.first?.expirationDate ?? Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date()

            // 是否覆盖安装正在运行的 SLtool 自身：
            // - 续签自身：previous.isSelf == true
            // - 从 IPA 导入自身：previous 为 nil，但目标标识就是当前进程标识。
            //   旧代码只看 previous，漏掉导入这一支 → installd 一直等前台让位，
            //   进度卡在「安装中…」，用户手动划出 App 才装完。
            let isSelfInstall = (previous?.isSelf == true) || (bundleID == Bundle.main.bundleIdentifier)

            if !usedStaging, !isSelfInstall {
                Self.saveStaging(from: unpacked, for: bundleID)
            }

            let record = InstalledApp(bundleIdentifier: bundleID,
                                      name: bundle.name,
                                      version: bundle.version,
                                      buildVersion: bundle.buildVersion,
                                      icon: icon,
                                      installedAt: Date(),
                                      expiresAt: expiry,
                                      ipaFile: cacheName,
                                      profileUUID: profiles.first?.uuid.uuidString ?? "",
                                      appIDIdentifier: appIDIdentifier,
                                      profileData: profiles.first?.data,
                                      extensionProfiles: extensionProfileMap(profiles),
                                      isSelf: isSelfInstall,
                                      manualProfile: manualProfile ?? previous?.manualProfile)

            // 7. 安装
            advance(.transfer, "传输到设备…")
            // 覆盖安装自身时 App 会自动切到后台让 installd 接管，进度会停在这一步。
            // 文案说清楚是预期行为，避免用户误以为卡在 87% 而反复划出/重启。
            advance(.install, isSelfInstall ? "让出前台以完成安装…" : "安装中…")

            if isSelfInstall {
                // 先把新记录暂存，重启后再确认。
                // 让出前台必须在 IPA 上传完成之后：固定 2.5 秒的定时挂起会在大包还没传完时
                // 把进程冻住，AFC 上传中断 → installd 报 -22410。改为上传完成回调里让位。
                SelfRefreshService.stage(record)
                try await DeviceService.shared.install(ipaData: data, bundleID: bundleID) {
                    Task { @MainActor in SelfRefreshService.suspendToHomeScreen() }
                }
            } else {
                try await DeviceService.shared.install(ipaData: data, bundleID: bundleID)
            }

            return record
        } catch {
            // 复用暂存时出错，说明目录可能被改坏，丢掉以便下次重新解包
            if let previous, let root = Self.stagingRoot(for: previous.bundleIdentifier) {
                try? FileManager.default.removeItem(at: root)
            }

            let text = Self.friendly(error)

            // 签名身份失效：本地证书大概率已被吊销，清掉缓存让下次自动重建
            if text.contains("0xe8008018") {
                CertificateService.shared.clearCache()
                LogStore.shared.warn("检测到证书失效，已清除本地证书缓存")
            }

            errorText = text
            LogStore.shared.error("安装失败：\(text)")
            throw SLToolError.message(text)
        }
    }

    // MARK: - 工具

    static func friendly(_ error: Error) -> String {
        let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if raw.contains("(1100)") || raw.localizedCaseInsensitiveContains("session has expired") {
            return "登录会话已过期（1100）。已尝试自动续期仍失败，请到登录页重新登录一次"
        }
        if raw.contains("0xe8008018") || raw.localizedCaseInsensitiveContains("identity used to sign") {
            return "签名证书已失效（0xe8008018）。已清除本地证书缓存，直接点「重试」会自动申请新证书"
        }
        if raw.contains("(9401)") || raw.localizedCaseInsensitiveContains("is not available") {
            return "包名被占用（9401）：\(raw)"
        }
        // -22410（This action could not be completed）多见于覆盖安装自身：
        // 前台进程没让位、描述文件过期或 IPA 传输被中断。给一条能照着做的提示。
        if raw.contains("(-22410)") || raw.contains("-22410") {
            return "系统安装服务拒绝覆盖安装（-22410）。通常是 SLtool 自身续签时未能让出前台或描述文件失效；"
                + "请保持 App 在前台、确认 LocalDevVPN 已连接后点「重试」。仍失败可到「设置 → 容器签名证书」重签自身。"
        }
        return raw
    }

    private func advance(_ next: InstallStep, _ text: String) {
        if let step {
            completed.insert(step)
        }
        step = next
        detail = text
        LogStore.shared.info("[\(next.title)] \(text)")
    }

    private static func stagingRoot(for bundleID: String?) -> URL? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        let folder = bundleID.replacingOccurrences(of: "/", with: "_")
        return AppPaths.staging.appendingPathComponent(folder, isDirectory: true)
    }

    /// 把这次解包（已签名）的目录留作下次刷新的暂存
    private static func saveStaging(from unpacked: URL, for bundleID: String) {
        guard let target = stagingRoot(for: bundleID) else { return }
        try? FileManager.default.createDirectory(at: AppPaths.staging, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.moveItem(at: unpacked, to: target)
    }

    /// IPA 里包含多少个应用扩展（用于安装前提示占用 App ID 数量）
    nonisolated static func extensionCount(inIPA url: URL) -> Int {
        // 选择器给的是外部文件，必须自己开安全作用域，否则 Archive 打不开
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let archive = Archive(url: url, accessMode: .read) else {
            LogStore.shared.warn("无法读取 IPA 目录，跳过扩展检测")
            return 0
        }

        var set = Set<String>()
        for entry in archive {
            // zip 里通常没有独立的目录条目，按“文件路径里的 .appex/”反推
            guard entry.path.hasPrefix("Payload/"),
                  let range = entry.path.range(of: ".appex/") else { continue }
            set.insert(String(entry.path[..<range.upperBound]))
        }
        return set.count
    }

    /// 包结构校验：可执行文件、Bundle ID、最低系统版本
    private static func verify(appURL: URL, bundle: AppBundle) throws {
        guard !bundle.bundleIdentifier.isEmpty else {
            throw SLToolError.message("这个包没有 Bundle ID，无法安装")
        }
        if let executableName = bundle.executableName {
            let executable = appURL.appendingPathComponent(executableName)
            guard FileManager.default.fileExists(atPath: executable.path) else {
                throw SLToolError.message("包里缺少主程序 \(executableName)，可能已被破坏")
            }
        }
        let minimum = bundle.minimumiOSVersion
        if minimum.majorVersion > 0,
           !ProcessInfo.processInfo.isOperatingSystemAtLeast(minimum) {
            throw SLToolError.message("这个应用要求 iOS \(minimum.majorVersion).\(minimum.minorVersion)，当前系统版本不够")
        }
        LogStore.shared.info("包校验通过：\(bundle.bundleIdentifier) \(bundle.version)")
    }

    /// 把签名证书的公开信息写进包内，便于日后判断“这个包是用哪张证书签的”
    private static func embedSigningCert(into appURL: URL, certificate: CertificateRecord) throws {
        let info: [String: Any] = [
            "serial": certificate.serial,
            "teamID": certificate.teamID,
            "expiry": ISO8601DateFormatter().string(from: certificate.expiry),
            "signedBy": "SLtool"
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: appURL.appendingPathComponent("SLtoolSigningCert.json"), options: .atomic)
    }

    /// 让 PlugIns 下每个 `.appex` 的 CFBundleIdentifier 与主 app 保持
    /// `<主id>.<扩展目录名>` 的前缀关系。
    ///
    /// 这是系统安装时的硬校验：子 bundle 的标识必须是父标识加后缀。
    /// CI 出的包是 `com.hoko20.SLtool.LiveProcess`，一旦主 id 被改成
    /// `com.hoko20.SLtool.<TeamID>`，前缀就对不上，装包会报
    /// `application-identifier entitlement does not match` 之类。
    private static func alignEmbeddedExtensionIdentifiers(in appURL: URL) {
        let fm = FileManager.default
        guard let hostID = Bundle(url: appURL)?.bundleIdentifier, !hostID.isEmpty else { return }
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(at: plugins,
                                                        includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles]) else { return }
        for appex in entries where appex.pathExtension.lowercased() == "appex" {
            let plistURL = appex.appendingPathComponent("Info.plist")
            guard let data = try? Data(contentsOf: plistURL),
                  var info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { continue }
            let suffix = appex.deletingPathExtension().lastPathComponent
            let expected = "\(hostID).\(suffix)"
            guard (info["CFBundleIdentifier"] as? String) != expected else { continue }
            info["CFBundleIdentifier"] = expected
            if let out = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
                try? out.write(to: plistURL, options: .atomic)
                LogStore.shared.info("扩展标识对齐：\(suffix) → \(expected)")
            }
        }
    }

    /// 自身续签时从随包备份恢复多任务扩展。
    ///
    /// 背景：早期版本 `stripExtensions` 对自身签名也生效，把 LiveProcess.appex 剥掉；
    /// 而 `packCurrentBundle` 打包的是当前已缺 appex 的 bundle，导致续签链无法补回。
    /// CI 现在把 appex 压缩成 app 根目录下的 LiveProcessBackup.zip（不在 PlugIns，
    /// 因此系统不会当它扩展扫描、stripExtensions 也删不到）。这里检测到 PlugIns 下
    /// 缺 appex 就解压恢复，让后续 4.4 标识对齐与 5. 签名把它一并处理。
    /// 失败一律静默——多任务不可用不该阻断自身续签的主流程。
    private static func restoreAppExtensionFromBackup(in appURL: URL) async {
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        let appex = plugins.appendingPathComponent("LiveProcess.appex", isDirectory: true)
        if FileManager.default.fileExists(atPath: appex.path) { return }

        let backup = appURL.appendingPathComponent("LiveProcessBackup.zip")
        guard FileManager.default.fileExists(atPath: backup.path) else {
            LogStore.shared.warn("未找到 LiveProcess.appex 备份，多任务组件不可用（请用官方完整包重装一次）")
            return
        }
        do {
            try await PipelineIO.unzip(backup, to: plugins)
            if FileManager.default.fileExists(atPath: appex.path) {
                LogStore.shared.info("已从备份恢复 LiveProcess.appex（续签自愈）")
            } else {
                LogStore.shared.warn("备份已解压但 LiveProcess.appex 仍缺失")
            }
        } catch {
            LogStore.shared.warn("恢复 LiveProcess.appex 失败：\(error.localizedDescription)")
        }
    }

    /// 删掉 PlugIns 下的 appex，避免每个扩展都占一个 App ID
    @discardableResult
    private static func stripExtensions(at appURL: URL) -> Int {
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(at: plugins,
                                                                      includingPropertiesForKeys: nil) else { return 0 }
        var removed = 0
        for item in items where item.pathExtension == "appex" {
            if (try? FileManager.default.removeItem(at: item)) != nil {
                removed += 1
            }
        }
        if removed > 0 { try? FileManager.default.removeItem(at: plugins) }
        return removed
    }

    /// 自身签名目标标识（仅首次安装使用，刷新由 previous 分支原样沿用）：
    /// - 开关开启 → 基础标识 + 团队 ID（图1 的 com.hoko20.SLtool.PJP25LQZX9）
    ///   设置里 selfBundleIDTeam 非空则用自定义值，否则用当前登录团队 ID。
    /// - 开关关闭 → 仅基础标识 com.hoko20.SLtool
    private static func selfTargetBundleID(settings: Settings,
                                           teamID: String?,
                                           useTeamID: Bool) -> String {
        guard useTeamID else { return Settings.selfBaseBundleID }
        let custom = settings.selfBundleIDTeam.trimmingCharacters(in: .whitespacesAndNewlines)
        return Settings.selfBundleID(team: custom.isEmpty ? teamID : custom)
    }

    private static func rewriteBundleIdentifier(at appURL: URL, to newID: String) throws {
        let plistURL = appURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw SLToolError.message("无法读取 \(appURL.lastPathComponent) 的 Info.plist")
        }
        // 与 SideStore 一致：把 IPA 原始标识留作元数据，避免下次被当成新 App
        if let original = plist["CFBundleIdentifier"] as? String, original != newID {
            plist["SLtoolOriginalBundleID"] = original
        }
        plist["CFBundleIdentifier"] = newID
        let output = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try output.write(to: plistURL)
    }

    /// 主应用与全部扩展的描述文件都有效时才复用
    private static func reusableProfiles(previous: InstalledApp,
                                         bundle: AppBundle,
                                         expectedBundleID: String,
                                         udid: String,
                                         certificateSerial: String) -> [ProvisioningProfile]? {
        // expected 必须逐份传自己的包名。
        // 以前闭包固定用主 app 的 expectedBundleID 校验，而扩展的描述文件里
        // bundleIdentifier 永远是扩展自己的 ID，不可能相等 —— 于是只要 IPA 带扩展，
        // 这个函数必然返回 nil，"命中本地描述文件、本次刷新不联网"成了死代码，
        // 每天刷新都要重新列/下载/删除/新建 profile，正是 1100 限流的主要来源。
        func valid(_ data: Data?, expected: String) -> ProvisioningProfile? {
            guard let data, let profile = try? ProvisioningProfile(data: data) else { return nil }
            guard profile.expirationDate > Date().addingTimeInterval(3600) else { return nil }
            guard profile.deviceIDs.contains(udid) else { return nil }
            // 前缀变了就必须重新申请，否则签名身份与包名不符会被 installd 拒绝
            guard profile.bundleIdentifier == expected else { return nil }
            guard profile.certificates.contains(where: { $0.serialNumberHex == certificateSerial }) else { return nil }
            return profile
        }

        guard let main = valid(previous.profileData, expected: expectedBundleID) else { return nil }
        // 扩展复用宿主的这一份，不再逐份校验。
        // 老记录里可能还留着 extensionProfiles，那是历史数据，忽略即可。
        return [main]
    }

    private func extensionProfileMap(_ profiles: [ProvisioningProfile]) -> [String: Data]? {
        guard profiles.count > 1 else { return nil }
        var map: [String: Data] = [:]
        for profile in profiles.dropFirst() {
            map[profile.bundleIdentifier] = profile.data
        }
        return map.isEmpty ? nil : map
    }

    private func findApp(in directory: URL) throws -> URL {
        let payload = directory.appendingPathComponent("Payload", isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: payload,
                                                                    includingPropertiesForKeys: nil,
                                                                    options: [.skipsHiddenFiles])) ?? []
        guard let app = contents.first(where: { $0.pathExtension == "app" }) else {
            throw SLToolError.message("IPA 结构不正确（缺少 Payload/*.app）")
        }
        return app
    }

}