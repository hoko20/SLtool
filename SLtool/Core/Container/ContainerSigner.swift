import Foundation
import Darwin
import SideSign

/// 给容器模块（Tweak dylib / framework 内二进制）签名。
/// 裸 Mach-O 必须和宿主同证书，dyld 才允许 dlopen 进当前进程。
/// 与 LiveContainer 最新核心一致：统一用 Security.framework 的 SecCodeSigner
/// （`LCUtils signFilesWithURLs` 同链路），签完立即用内核 F_CHECK_LV 校验。
enum ModuleSigner {
    static func sign(paths: [String], account: AccountState?) async throws {
        guard !paths.isEmpty else { return }
        let identities = ContainerSigner.signingIdentities(account: account)
        guard !identities.isEmpty else {
            throw SLToolError.message("还没有可用的签名证书：请到「设置 → 容器签名证书」导入 .p12，或登录 Apple ID 后刷新证书")
        }
        // 签名会原地改写文件；与启动前的自动签名互斥，避免 dlopen 时读到半个文件。
        await ContainerWorkGate.shared.lock("tweaks.sign")
        let result = await signLocked(paths: paths.map { URL(fileURLWithPath: $0) },
                                      identities: identities)
        await ContainerWorkGate.shared.unlock("tweaks.sign")
        if !result.failed.isEmpty {
            throw SLToolError.message(result.failed.joined(separator: "\n"))
        }
    }

    /// 启动前确保这批模块的签名仍然能被当前进程接受。
    /// 与 LiveContainer 的启动流程一致：文件变了 / 签名无效 / 证书换了就重签。
    /// - Returns: 重签数量与失败说明；调用方只记日志，不阻断应用启动。
    @discardableResult
    static func ensureSigned(modules: [URL],
                             account: AccountState?) async -> (signed: Int, failed: [String]) {
        guard !modules.isEmpty else { return (0, []) }
        let identities = ContainerSigner.signingIdentities(account: account)
        guard !identities.isEmpty else {
            return (0, ["没有可用的签名证书"])
        }
        await ContainerWorkGate.shared.lock("tweaks.sign")
        let result = await ensureSignedLocked(modules: modules, identities: identities)
        await ContainerWorkGate.shared.unlock("tweaks.sign")
        return result
    }

    private static func ensureSignedLocked(modules: [URL],
                                           identities: [ContainerSigner.SigningIdentity]) async -> (signed: Int, failed: [String]) {
        // 只信内核：F_ADDFILESIGS_RETURN + F_CHECK_LV 就是 dlopen 会走的同一套校验。
        // 之前用「我们签过的记录」判断是否跳过，结果证书链或身份不一致时记录为真、
        // 内核照样在 mmap 阶段拒绝，插件永远停在 "file system sandbox blocked mmap()"。
        let pending = modules.filter { !SLCodeSignature.kernelTrustsExecutable($0.path) }
        guard !pending.isEmpty else { return (0, []) }
        return await signLocked(paths: pending, identities: identities)
    }

    /// 逐个文件签名，并立刻用内核校验确认 dlopen 时能被接受。
    /// 不接受就换下一张候选证书（导入证书 → 自建证书）重试；
    /// 全部失败说明这张证书不是签宿主本体的那张，必须让用户看到原因。
    private static func signLocked(paths: [URL],
                                   identities: [ContainerSigner.SigningIdentity]) async -> (signed: Int, failed: [String]) {
        var signed = 0
        var failures: [String] = []
        for url in paths {
            guard FileManager.default.fileExists(atPath: url.path) else {
                failures.append("\(url.lastPathComponent)：文件不存在")
                continue
            }
            var lastError = "没有可用的签名证书"
            var accepted = false
            for identity in identities {
                // LiveContainer 最新链路：SecCodeSigner（plugins 走 signFilesWithURLs 同一链路）
                do {
                    try await performSign(paths: [url.path], identity: identity)
                    if SLCodeSignature.kernelTrustsExecutable(url.path) {
                        accepted = true
                        break
                    }
                    lastError = "Security 签名内核不接受（\(identity.source) team=\(identity.teamID)）"
                } catch {
                    lastError = error.localizedDescription
                }
            }
            guard accepted else {
                failures.append("\(url.lastPathComponent)：\(lastError)")
                continue
            }
            // SecuritySigner 在签名时已用「副本 → rename」换掉 inode，
            // 内核会丢弃旧签名缓存；这里只补清「文件」App 带进来的隔离属性。
            clearQuarantine(at: url)
            signed += 1
        }
        return (signed, failures)
    }

    private static func performSign(paths: [String],
                                    identity: ContainerSigner.SigningIdentity) async throws {
        // arm64e 切片缺少 CPU_SUBTYPE_LIB64 时内核会拒绝加载，签名前先补齐。
        // LiveContainer 的 signTweaks 也是先 LCPatchAppBundleFixupARM64eSlice 再签。
        for path in paths {
            _ = LCPatchMachOFixupARM64eSlice(path)
        }
        let (p12, password) = try ContainerSigner.signingMaterial(identity)
        let urls = paths.map { URL(fileURLWithPath: $0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // SecCodeSigner 会先签一份临时副本再 rename 覆盖原文件，
            // 换掉 inode 后内核不会拿旧签名缓存去拦 dlopen。
            _ = SecuritySigner.sign(withFileURLs: urls,
                                    key: p12,
                                    pass: password) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: SLToolError.message(
                        error?.localizedDescription ?? "模块签名失败"))
                }
            }
        }
    }

    /// 清掉「文件」App 导入带来的隔离属性；部分系统版本会因此拒绝映射可执行页。
    /// inode 已由 SecuritySigner 在签名时换新，这里不再复制文件。
    private static func clearQuarantine(at url: URL) {
        url.path.withCString { path in
            _ = removexattr(path, "com.apple.quarantine", 0)
        }
    }

}

/// 给容器里的 guest 重新签名。
///
/// LiveContainer 的完整流程是：导入 → dylibify（filetype→MH_DYLIB）→ **用证书重签** → 运行时 dlopen。
/// dylibify 改写了 Mach-O 头部，原先的代码签名立刻失效；dyld 在 dlopen 时会校验签名，
/// 签名不合法就直接失败。所以只 patch 不重签，guest 一定起不来。
///
/// 与 LiveContainer 最新核心一致：用 Security.framework 的 SecCodeSigner 签整个包
/// （`LCUtils signAppBundleWithURL` 同链路），identifier 用宿主 bundle id，不带描述文件。
enum ContainerSigner {
    /// 重签状态写在 LCAppInfo.plist 里，证书换了或首次运行才会重签。
    private static let markerKey = "SLSignMarker"
    /// 签名时主程序 CodeDirectory 的 cdhash。启动时只需重算这个几百字节结构的哈希
    /// 就能确认签名块没变，不必对几百 MB 主程序逐页重算 SHA-256（那是首启黑屏的元凶）。
    private static let cdhashKey = "SLSignCDHash"
    /// 签名方案版本。改过签名流程就换版本号，让旧版本留下的签名强制重做一次，
    /// 否则旧的 SLSignMarker 会让幂等判断跳过重签，问题永远复现。
    /// v6：重签前先剥掉旧签名，修复 framework 里残留的坏 SuperBlob 导致 -67048/黑屏。
    private static let markerFormat = "v6"

    /// 实际用于签名的身份
    struct SigningIdentity {
        let keyStore: KeyStore
        let team: Team
        let teamID: String
        let serial: String
        let password: String
        let source: String
        /// 导入证书的原始 p12。LiveContainer 直接把它交给 SecCodeSigner，
        /// 这里保留原样，避免重新导出时丢掉证书链。
        let rawP12: Data?

        var certificateDER: Data { keyStore.certificate.rawDER }

        func matches(_ other: SigningIdentity) -> Bool {
            serial == other.serial && teamID == other.teamID
        }
    }

    /// 取签名身份。
    ///
    /// 这里的关键不是「用哪张证书更好」，而是**必须用签当前这个 SLtool 进程的那张**。
    /// guest 是被 dlopen 进宿主进程的 dylib，内核在 `F_ADDFILESIGS_RETURN` 里比的是
    /// 镜像与进程的签名身份（CMS 里那张叶子证书），团队 ID 相同但换了一把 key 一样被拒。
    ///
    /// 所以顺序是：
    ///   1. 用宿主自己的签名做裁判 —— 谁的证书出现在里面，就用谁；
    ///   2. 判不出来（宿主是 ad-hoc、没有 CMS 链）时，导入证书优先，其次自建证书。
    ///
    /// 这一步同时解释了「为什么 LiveContainer 要求导入证书」：它就是把自己的那张导进来。
    static func signingIdentity(account: AccountState?) throws -> SigningIdentity {
        let all = signingIdentities(account: account)
        guard let first = all.first else {
            throw SLToolError.message("还没有可用的签名证书：请到「设置 → 容器签名证书」导入 .p12，或登录 Apple ID 后刷新证书")
        }
        return first
    }

    /// 所有可用签名身份，按「最可能是宿主那张」排序。
    /// 插件签名如果被内核拒绝，会按这个顺序换下一张证书重试 ——
    /// 只认「和宿主完全一致」这一张，团队相同但 key 不同一样被拒。
    static func signingIdentities(account: AccountState?) -> [SigningIdentity] {
        var candidates: [SigningIdentity] = []

        if let imported = ImportedCertificateStore.load(), !imported.isExpired,
           let keyStore = try? KeyStore(p12Data: imported.p12, password: imported.password) {
            candidates.append(SigningIdentity(keyStore: keyStore,
                                              team: Team(identifier: imported.teamID,
                                                         name: imported.subject,
                                                         type: .free),
                                              teamID: imported.teamID,
                                              serial: imported.serial,
                                              password: imported.password,
                                              source: "导入证书",
                                              rawP12: imported.p12))
        }

        if let record = CertificateService.shared.stored(), !record.isExpired,
           let keyStore = try? CertificateService.shared.keyStore(from: record) {
            candidates.append(SigningIdentity(keyStore: keyStore,
                                              team: account?.team ?? Team(identifier: record.teamID,
                                                                          name: "SLtool 自建证书",
                                                                          type: .free),
                                              teamID: record.teamID,
                                              serial: record.serial,
                                              password: record.password,
                                              source: "自建证书",
                                              rawP12: nil))
        }

        guard !candidates.isEmpty else { return [] }

        // 宿主有 CMS 链时，以「谁的证书出现在宿主签名里」为唯一依据
        if HostIdentity.hasCertificateChain, HostIdentity.executablePath != nil {
            let exact = candidates.filter { hostEmbeds($0) }
            if let first = exact.first {
                LogStore.shared.info("容器签名身份：\(first.source)（与宿主一致） team=\(first.teamID)")
                return exact + candidates.filter { candidate in
                    !exact.contains { $0.matches(candidate) }
                }
            }
            // 没有一张和宿主完全一致：至少优先选「和宿主同一个团队」的那张。
            // 典型场景是用户先导入了 SideStore 的证书、之后又用「续签自身」把宿主换成了
            // SLtool 自建证书 —— 此时导入的那张已经过期作废，不能继续排在最前面。
            if let hostTeam = HostIdentity.teamID {
                let sameTeam = candidates.filter { $0.teamID == hostTeam }
                if let first = sameTeam.first {
                    LogStore.shared.warn("没有与宿主完全一致的证书，改用同团队证书：\(first.source)")
                    return sameTeam + candidates.filter { candidate in
                        !sameTeam.contains { $0.matches(candidate) }
                    }
                }
            }
            LogStore.shared.warn("没有找到与宿主一致的签名证书，本次用 \(candidates[0].source)；内核可能拒绝加载 guest")
        }

        return candidates
    }

    /// 给界面用的身份判定：当前选中的证书是不是签宿主本体的那一张。
    /// - Returns: `nil` 表示宿主侧没有 CMS 证书链（被工具重签成 ad-hoc），无从比对。
    ///
    /// 结果做了进程内缓存：解析 .p12 / 逐页校验签名都是重活，而列表页的 footer
    /// 每次重绘都会问一次。
    static func hostIdentityMatch(account: AccountState?) -> (matched: Bool, source: String)? {
        if hostMatchComputed { return hostMatchCache }

        guard HostIdentity.hasCertificateChain,
              HostIdentity.executablePath != nil,
              let identity = try? signingIdentity(account: account) else {
            // 证书还没准备好 / 宿主没有 CMS 链时**不要**缓存 nil：
            // 证书是登录后台补齐的，缓存住"不知道"会让运行按钮永远停留在可点状态，
            // 明明身份不一致却还能按下去 —— 用户看到的又是一次闪退。
            return nil
        }
        let matched = hostEmbeds(identity)
        // 一旦确认「这张证书就是签宿主的那张」，就地把它钉住。
        // 以后 CertificateService 若换了证书，ensure 会先停下来要求重签自身，
        // 而不是拿一张宿主从没见过的证书去签 guest（那必然又闪退一次）。
        if matched {
            SigningPinStore.pin(serial: identity.serial, teamID: identity.teamID)
        }
        hostMatchCache = (matched, identity.source)
        hostMatchComputed = true
        return hostMatchCache
    }

    /// 运行按钮是否该被禁用。
    ///
    /// - `false`：已经确认身份不一致 —— 一定跑不起来（内核比的是证书本身），按钮必须灰掉。
    /// - `true`：身份一致，或者宿主没有 CMS 链（ad-hoc / TrollStore 安装）导致无法判断。
    ///   后者不能武断拦下来：那种环境下内核本来就不校验身份，拦住只会把唯一能跑的情况也堵死。
    static func shouldBlockLaunch(account: AccountState?) -> Bool {
        guard let diagnosis = hostIdentityMatch(account: account) else { return false }
        return !diagnosis.matched
    }

    /// 导入 / 移除证书后必须调用，否则界面还拿着旧结论
    static func invalidateHostIdentityMatch() {
        hostMatchComputed = false
        hostMatchCache = nil
        embedsCache.removeAll()
    }

    private static var hostMatchComputed = false
    private static var hostMatchCache: (matched: Bool, source: String)?

    /// 宿主主程序里是否嵌了这张证书。`executable:embedsCertificate:` 每次都会把整个宿主
    /// 可执行文件 mmap 进来遍历 CMS 区，而 launch / signingIdentities / hostIdentityMatch
    /// 会反复问同一批证书 —— 按 (宿主路径, 证书 serial) 缓存结果，宿主在进程生命周期内不变。
    private static var embedsCache: [String: Bool] = [:]

    static func hostEmbeds(_ identity: SigningIdentity) -> Bool {
        guard let hostPath = HostIdentity.executablePath else { return false }
        let key = "\(hostPath)|\(identity.serial)|\(identity.teamID)"
        if let cached = embedsCache[key] { return cached }
        let matched = SLCodeSignature.executable(hostPath, embedsCertificate: identity.certificateDER)
        embedsCache[key] = matched
        return matched
    }

    /// 确保 guest 已用当前证书签名；已签过且校验通过则直接返回。
    ///
    /// 校验用 `SLCodeSignature`（用户态逐页比对 CodeDirectory 哈希），
    /// 而不是内核的 F_CHECK_LV：后者会把「身份是否被当前进程信任」也算进去，
    /// 在宿主里对 guest 求值会误报，导致明明签名正确却启动不了。
    ///
    /// - Parameters:
    ///   - pristineExecutable: 导入时备份的原始主程序。签名仍不合法时用它重建，避免"删了重导"。
    ///   - reprepare: 恢复原始主程序后需要重新做一次 dylibify，由调用方提供（它掌握 bundleID）
    static func ensureSigned(bundleURL: URL,
                             bundleID: String,
                             account: AccountState?,
                             resolvedIdentity: SigningIdentity? = nil,
                             pristineExecutable: URL? = nil,
                             reprepare: (() throws -> Void)? = nil) async throws {
        let identity = try resolvedIdentity ?? signingIdentity(account: account)
        guard let execURL = executableURL(of: bundleURL) else {
            throw SLToolError.message("容器应用缺少主程序，无法签名")
        }

        // 旧版本签出来的包也有这个长度偏差，而且重签标记还在，不会再走一遍签名。
        // 这里先就地补齐（签名区在 codeLimit 之外，不参与页哈希，不需要私钥重签）。
        // 只修这一个包的签名块，绝不能重置加载策略：
        // resetGuestLoadMode() 动的是所有 App 共用的全局 loadMode，打回最严格的 0
        // 会让本来就跑得起来、只是被换到宽松路线的旧 App 白黑屏一次。
        // guest 的加载路线由 journal 按上次成败自行升降，不需要在这里干预。
        if SLCodeSignature.fixBlobLength(execURL.path) {
            LogStore.shared.info("已修正旧签名的 SuperBlob 长度（LC 声明与签名块不一致）")
        }

        // SecCodeSigner 会把 identifier 写成传入的宿主 bundle id（LC 原样），
        // 校验时也必须用同一个 id；不带描述文件 / entitlements，与 LC nightly 一致。
        let hostBundleID = Bundle.main.bundleIdentifier ?? "com.hoko20.SLtool"

        // 重量校验只在"签名真正做完、需要确认逐页哈希"时用一次；启动快路径不再走它。
        let verify: () -> String? = {
            SLCodeSignature.problem(ofExecutable: execURL.path,
                                    expectedID: hostBundleID,
                                    teamID: identity.teamID)
        }

        // 轻量校验：只读 CodeDirectory（几百字节）算 cdhash + 比对结构/身份。
        // 这正是 LiveContainer checkCodeSignature 快路径的等价物 —— 签名块没被改动，
        // 就不必对几百 MB 主程序逐页重算 SHA-256。cdhash 覆盖整个 CodeDirectory（含所有
        // 页哈希），任何对签名块的篡改都会改变它；页面内容若被改，内核 dlopen 时仍会拦。
        let quickProblem: () -> String? = {
            let s = SLCodeSignature.summary(ofExecutable: execURL.path)
            if let error = s["error"] as? String { return "签名结构损坏：\(error)" }
            let ident = s["identifier"] as? String ?? ""
            let team = s["teamID"] as? String ?? ""
            let cdhash = s["cdhash"] as? String ?? ""
            if cdhash.isEmpty || cdhash == "-" { return "读不到 cdhash" }
            if !ident.isEmpty && ident != hostBundleID { return "签名标识是 \(ident)，应为 \(hostBundleID)" }
            if !team.isEmpty && team != identity.teamID { return "签名团队是 \(team)，应为 \(identity.teamID)" }
            if let dataOK = s["datasizeOK"] as? Bool, !dataOK { return "签名块长度与加载命令声明不一致" }
            if let inFile = s["inFile"] as? Bool, !inFile { return "签名块超出文件末尾" }
            if let adhoc = s["adhoc"] as? Bool, adhoc { return "签名是 ad-hoc（无证书）" }
            return nil
        }
        let currentCDHash: String? = {
            let s = SLCodeSignature.summary(ofExecutable: execURL.path)
            let h = s["cdhash"] as? String ?? ""
            return (h.isEmpty || h == "-") ? nil : h
        }()

        // v6 标记 + cdhash + 正文抽样 三重命中才走快路径。marker 保证"是我们签的、身份没换"，
        // cdhash 保证"签名块自那以后没被改动"，正文抽样兜住"签名块没变但正文被改写"的盲区
        // （cdhash 不覆盖主程序页面，那种情况 dyld 加载时才会被杀，表现就是首启黑屏）。
        let marker = "\(markerFormat)-sec2-\(identity.teamID)-\(identity.serial)"
        let savedCDHash = appInfoValue(bundleURL: bundleURL, key: cdhashKey)
        if appInfoValue(bundleURL: bundleURL, key: markerKey) == marker,
           let savedCDHash, let currentCDHash, savedCDHash == currentCDHash,
           quickProblem() == nil,
           SLCodeSignature.sampledPageProblem(ofExecutable: execURL.path) == nil {
            LogStore.shared.info("容器签名快路径命中（marker + cdhash + 正文抽样一致），跳过重签与逐页哈希")
            return
        }
        LogStore.shared.info("容器签名标记未命中（需 sec1），执行 SecCodeSigner 重签")

        // 导入证书直接用原始 p12（含完整证书链），自建证书重新导出。
        let (p12, password) = try signingMaterial(identity)

        // 第一次：直接用当前包重签（dylibify 已经在 prepareGuest 做过了）
        LogStore.shared.info("容器 SecCodeSigner 重签（\(identity.source) team=\(identity.teamID)）：\(bundleURL.lastPathComponent)")
        try await signBundle(bundleURL: bundleURL, p12: p12, password: password)

        if let problem = verify() {
            LogStore.shared.error("容器重签校验未通过（首轮）：\(problem)")

            // 第一次不通过说明这份包已经被改坏了（历史上错误的 patch / 截断的签名）。
            // 用导入时留存的原始主程序重建：恢复 → 重新 dylibify → 再签一次。
            if let pristine = pristineExecutable,
               FileManager.default.fileExists(atPath: pristine.path) {
                LogStore.shared.info("容器签名重建：使用原始主程序 \(pristine.lastPathComponent)")
                try restore(pristine: pristine, to: execURL)
                resetPatchState(bundleURL: bundleURL)
                try reprepare?()
                try await signBundle(bundleURL: bundleURL, p12: p12, password: password)

                if let second = verify() {
                    throw SLToolError.message("容器应用签名校验失败：\(second)。请删除后重新导入该 IPA。")
                }
            } else {
                throw SLToolError.message("容器应用签名校验失败：\(problem)。请删除后重新导入该 IPA。")
            }
        }

        setAppInfoValue(marker, bundleURL: bundleURL, key: markerKey)
        try? FileManager.default.removeItem(at: bundleURL.appendingPathComponent("LCAppInfo.plist.slbak"))

        // 诊断日志：把 dyld 真正会看的那几个量和内核结论一起记下来。
        // 注意这里**不再**调用内核的 F_ADDFILESIGS/F_CHECK_LV —— 那会把签名块挂到
        // 这个 vnode 上并带上"不被本进程信任"的结论，guest 进程随后再挂就是 EPERM，
        // 表现正是 dlerror 里的 "code signature invalid (errno=1)"。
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
        // 用签名"之后"的 cdhash 落盘（当前函数顶部的 currentCDHash 是签名前的值，不能用它）。
        // 下次启动只重算这个几百字节结构的哈希就能确认签名完好，跳过逐页 SHA-256。
        if cdhash != "-", !cdhash.isEmpty {
            setAppInfoValue(cdhash, bundleURL: bundleURL, key: cdhashKey)
        }
        LogStore.shared.info("容器签名完成 id=\(ident) team=\(team) cdhash=\(cdhash) pages=\(pages) blob=\(blob) declared=\(declared) cms=\(cms) datasizeOK=\(datasizeOK) inFile=\(inFile)")
    }

    /// 清掉重签标记，强制下次重新签名（导入/替换 IPA 后调用）
    static func invalidate(bundleURL: URL) {
        var plist = readAppInfo(bundleURL: bundleURL)
        plist.removeValue(forKey: markerKey)
        plist.removeValue(forKey: cdhashKey)
        plist["LCPatchRevision"] = 0
        writeAppInfo(plist, bundleURL: bundleURL)
    }

    /// 换了签名身份（导入/移除证书）后，容器里所有应用都要重签一次，
    /// 否则旧的 SLSignMarker 会让幂等判断直接跳过，身份永远换不过来。
    /// 注意这里只清标记、不动 LCPatchRevision：包已经是 dylib 形态了，不需要重新 patch。
    static func invalidateAll() {
        Task { @MainActor in
            var count = 0
            for app in ContainerManager.shared.apps {
                guard let bundle = ContainerManager.shared.appBundleURL(for: app) else { continue }
                var plist = readAppInfo(bundleURL: bundle)
                plist.removeValue(forKey: markerKey)
                plist.removeValue(forKey: cdhashKey)
                writeAppInfo(plist, bundleURL: bundle)
                count += 1
            }
            LogStore.shared.info("容器签名身份已变更，\(count) 个应用下次运行会重签")
        }
    }

    // MARK: - 内部

    static func executableURL(of bundleURL: URL) -> URL? {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = plist["CFBundleExecutable"] as? String,
              !name.isEmpty else {
            return nil
        }
        let url = bundleURL.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 导入证书时直接用原始 p12（含完整证书链），与 LiveContainer 一致；
    /// 自建证书只能重新导出（SideSign 的 KeyStore 只保存叶子证书）。
    static func signingMaterial(_ identity: SigningIdentity) throws -> (Data, String) {
        let p12 = try identity.rawP12 ?? identity.keyStore.exportP12(password: identity.password)
        let password = (identity.keyStore.password?.isEmpty == false)
            ? identity.keyStore.password! : identity.password
        return (p12, password)
    }

    /// 用 SecCodeSigner 签整个 App 包（LC `signWithAppURL` 同链路）。
    /// 内部会枚举包内所有 Mach-O，逐个「复制 → 签名 → rename 换 inode」，
    /// 所以签完不需要再额外换 inode。
    private static func signBundle(bundleURL: URL, p12: Data, password: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = SecuritySigner.sign(withAppURL: bundleURL, key: p12, pass: password) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: SLToolError.message(
                        error?.localizedDescription ?? "容器签名失败"))
                }
            }
        }
    }

    /// 恢复原始主程序：拷贝到临时文件再原子替换，避免写到一半失败把包也弄坏
    private static func restore(pristine: URL, to execURL: URL) throws {
        let fm = FileManager.default
        let tmp = execURL.deletingLastPathComponent()
            .appendingPathComponent(".slexec-\(UUID().uuidString)")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: pristine, to: tmp)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.path)
        _ = try fm.replaceItemAt(execURL, withItemAt: tmp)
    }

    /// 主程序被恢复成原始版本后，需要重新 dylibify：把 patch 版本号清零
    private static func resetPatchState(bundleURL: URL) {
        var plist = readAppInfo(bundleURL: bundleURL)
        plist["LCPatchRevision"] = 0
        plist.removeValue(forKey: markerKey)
        writeAppInfo(plist, bundleURL: bundleURL)
    }

    // MARK: - LCAppInfo.plist 读写

    private static func readAppInfo(bundleURL: URL) -> [String: Any] {
        let url = bundleURL.appendingPathComponent("LCAppInfo.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return [:]
        }
        return plist
    }

    private static func writeAppInfo(_ plist: [String: Any], bundleURL: URL) {
        let url = bundleURL.appendingPathComponent("LCAppInfo.plist")
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return }
        // 必须原子写：这份 plist 里存着 LCDataUUID 和 LCTweakFolder。
        // 非原子写在被系统杀掉/磁盘满时会留下截断文件，读取返回 [:]，
        // 于是下次覆盖导入会静默换一个新数据容器（用户看到"数据没了"），
        // 插件配置也一起丢失。写失败至少要留一条日志，不能静默。
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            LogStore.shared.warn("LCAppInfo.plist 写入失败（\(bundleURL.lastPathComponent)）：\(error.localizedDescription)")
        }
    }

    private static func appInfoValue(bundleURL: URL, key: String) -> String? {
        readAppInfo(bundleURL: bundleURL)[key] as? String
    }

    private static func setAppInfoValue(_ value: String, bundleURL: URL, key: String) {
        var plist = readAppInfo(bundleURL: bundleURL)
        plist[key] = value
        writeAppInfo(plist, bundleURL: bundleURL)
    }
}
