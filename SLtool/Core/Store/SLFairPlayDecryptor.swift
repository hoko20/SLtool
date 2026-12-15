import Foundation
import ZIPFoundation

// MARK: - 进度与日志

struct SLDecryptProgress: Sendable {
    let phase: String
    let fraction: Double
    let detail: String
}

struct SLDecryptLine: Sendable {
    enum Kind: String, Sendable { case info, phase, ok, warn, fail }
    let kind: Kind
    let text: String
}

/// 砸壳（FairPlay 解密）适配层。
///
/// 原理：App Store 的 IPA 用 FairPlay 加密（LC_ENCRYPTION_INFO 的 cryptid=2）。
/// `mremap_encrypted` 这个 syscall 没有权限检查，任何进程都能让内核把一段
/// 已映射内存送进 FairPlayIOKit 解密；fairplayd 按路径找授权文件
/// `<dir>/SC_Info/<name>.sinf`，所以要把 SINF 放到每个加密 Mach-O 旁边。
/// 解密后用 MachO 扫描器确认 cryptid 归零，再重新打包。
///
/// 前置条件：
/// 1. 当前签名带 App Group 权限（fairplayd 拒绝 App 数据容器，只认共享容器）；
/// 2. 下载该 App 的 Apple ID 在系统「App Store」登录过一次（否则 fairplayd 没有 key）。
enum SLFairPlayDecryptor {

    struct Outcome: Sendable {
        let outputURL: URL
        let decrypted: Int
        let plain: Int
        let failed: Int
        let machO: Int
        let elapsed: TimeInterval
        let partial: Bool
        /// true 表示命中产物索引直接复用，未重新解包/解密（秒开）。
        let reused: Bool
    }

    enum Failure: LocalizedError {
        case noStagingRoot
        case badArchive(String)
        case noPayload
        case alreadyPlain
        case notDecryptable(String)
        /// 设备没有下载该 App 的 Apple 账号的 FairPlay 授权。
        /// 这种失败解任何切片都不会成功，必须停在第一个文件，不能空跑整个包。
        case notAuthorized
        case packFailed(String)
        case notEnoughSpace
        case busy

        var errorDescription: String? {
            switch self {
            case .noStagingRoot: return "没有可用的 App Group 容器：当前签名未授予共享容器能力，无法解密"
            case .badArchive(let detail): return "安装包解压失败：\(detail)"
            case .noPayload: return "安装包里没有 Payload/*.app"
            case .alreadyPlain: return "包内所有 Mach-O 都未加密（cryptid=0），无需解密"
            case .notDecryptable(let detail): return "FairPlay 拒绝了解密：\(detail)"
            case .notAuthorized: return """
                这台设备没有该 Apple 账号的解密授权，无法砸壳。

                请用「下载这个 App 时所用的 Apple 账号」登录一次系统「App Store」
                （App Store → 头像 → 登录，或 设置 → 你的名字 → 媒体与购买项目），
                然后回来重试。同一账号登录过一次即可。
                """
            case .packFailed(let detail): return "重新打包失败：\(detail)"
            case .notEnoughSpace: return "空间不足，无法展开安装包（至少需要包体的 3 倍空间）"
            case .busy: return "已有解密任务在进行"
            }
        }
    }

    private static let lock = NSLock()
    private static var active = false

    // MARK: - 环境

    /// App Group 共享容器。fairplayd 只认 group 容器，且签名后实际生效的 ID
    /// 是 `group.<TeamID>.com.hoko20.SLtool`（免费账号强制团队前缀），
    /// 与未签名 entitlements 里的 `group.com.hoko20.SLtool` 不同。
    /// 依次尝试所有候选：先从 embedded profile 读出真实 group，再退回两个已知值。
    static func groupContainer() -> URL? {
        let fm = FileManager.default
        let candidates = groupCandidates()
        for identifier in candidates {
            guard let group = fm.containerURL(forSecurityApplicationGroupIdentifier: identifier) else { continue }
            // 必须可写才算数：有的 ID 在 entitlements 里但没进 profile，
            // containerURL 仍返回路径，写入却失败。
            let root = group.appendingPathComponent("FairPlay", isDirectory: true)
            if isWritable(root) { return root }
        }
        return nil
    }

    /// 当前签名可能授权的 group 标识（按优先级）。
    private static func groupCandidates() -> [String] {
        var result: [String] = []
        // 1. embedded provisioning profile 里真实带的那条，最可靠。
        if let profileURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: profileURL),
           let text = String(data: data, encoding: .isoLatin1) {
            // plist 里 application-groups 是 <string>group.xxx</string>，直接正则提取。
            let pattern = "group\\.[A-Za-z0-9.\\-_]*SLtool[A-Za-z0-9.\\-_]*"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..., in: text)
                for match in regex.matches(in: text, range: range) {
                    if let r = Range(match.range, in: text) {
                        let value = String(text[r])
                        if !result.contains(value) { result.append(value) }
                    }
                }
            }
        }
        // 2. 本机签名 entitlements 的开发值。
        let dev = "group.com.hoko20.SLtool"
        if !result.contains(dev) { result.append(dev) }
        return result
    }

    private static func isWritable(_ url: URL) -> Bool {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            guard (try? fm.createDirectory(at: url, withIntermediateDirectories: true)) != nil else { return false }
        }
        let probe = url.appendingPathComponent(".fp-probe-\(UUID().uuidString)")
        do {
            try Data("ok".utf8).write(to: probe, options: .atomic)
            try fm.removeItem(at: probe)
            return true
        } catch { return false }
    }

    static func decryptedDirectory() -> URL {
        // 复用缓存清理已有的 storeDecrypt（Store/Decrypt），避免用户在「解密记录与结果」
        // 里清理时删不到产物，或两处目录各自堆积。
        let dir = AppPaths.storeDecrypt
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 主流程

    /// 解密 IPA，产物写到「商店/Decrypt/<名字>-<指纹8位>-decrypted.ipa」。阻塞调用，放后台线程。
    /// 源包内容未变时命中产物索引直接复用，不重复解密。
    static func decrypt(ipaURL: URL,
                        isCancelled: () -> Bool = { false },
                        report: (SLDecryptProgress) -> Void = { _ in },
                        log: @escaping (SLDecryptLine) -> Void = { _ in }) throws -> Outcome {
        lock.lock()
        guard !active else { lock.unlock(); throw Failure.busy }
        active = true
        lock.unlock()
        defer { lock.lock(); active = false; lock.unlock() }

        guard let rawRoot = groupContainer() else { throw Failure.noStagingRoot }
        let root = rawRoot.resolvingSymlinksInPath()
        let fm = FileManager.default
        let started = Date()
        let stem = ipaURL.deletingPathExtension().lastPathComponent

        // 0) 产物复用：源包内容没变（ZIP 指纹一致）且上次完整解密的产物还在，直接秒开。
        //    指纹只遍历中央目录，开销可忽略；这样重复解密同一个包不再走解包/砸壳/打包。
        //    指纹算一次复用到底：落盘文件名也带指纹前缀，避免两个同名 IPA 解密后
        //    产物互相覆盖、索引里两条记录指向同一文件而误复用。
        let fingerprint = SLDecryptIndex.fingerprint(of: ipaURL)
        if let fingerprint, let cached = SLDecryptIndex.reusable(fingerprint: fingerprint) {
            let url = SLDecryptIndex.outputURL(for: cached)
            report(SLDecryptProgress(phase: "复用已解密产物", fraction: 1, detail: url.lastPathComponent))
            log(SLDecryptLine(kind: .ok, text: "命中解密产物索引，直接复用上次结果（源包内容未变化）"))
            return Outcome(outputURL: url, decrypted: cached.decryptedCount, plain: 0,
                           failed: cached.failedCount, machO: 0, elapsed: Date().timeIntervalSince(started),
                           partial: false, reused: true)
        }

        let work = root.appendingPathComponent("fpwork-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        let sourceSize = (try? fm.attributesOfItem(atPath: ipaURL.path)[.size] as? Int64) ?? 0
        if let capacity = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           capacity < sourceSize * 3 {
            throw Failure.notEnoughSpace
        }

        // 1. 解包（校验 zip slip）
        report(SLDecryptProgress(phase: "解包安装包", fraction: 0, detail: ipaURL.lastPathComponent))
        log(SLDecryptLine(kind: .phase, text: "解包 \(ipaURL.lastPathComponent)"))
        do {
            let archive = try Archive(url: ipaURL, accessMode: .read)
            for entry in archive where !isSafeZipEntryPath(entry.path) {
                throw Failure.badArchive("安装包包含不安全的路径：\(entry.path)")
            }
            try fm.unzipItem(at: ipaURL, to: work)
        } catch let error as Failure {
            throw error
        } catch {
            throw Failure.badArchive(error.localizedDescription)
        }
        if isCancelled() { throw Failure.notDecryptable("已取消") }

        let payloadRoot = work.appendingPathComponent("Payload", isDirectory: true)
        let entries = (try? fm.contentsOfDirectory(atPath: payloadRoot.path)) ?? []
        guard let bundleName = entries.first(where: { $0.hasSuffix(".app") }) else { throw Failure.noPayload }
        let appDir = payloadRoot.appendingPathComponent(bundleName, isDirectory: true)

        // 2. 扫描所有 Mach-O，找出加密切片
        report(SLDecryptProgress(phase: "准备解密", fraction: 0.04, detail: bundleName))
        let inventory = MachOScan.scanTree(appDir)
        var encryptedSlicesByPath: [String: Int] = [:]
        for row in inventory {
            if let first = row.slices.first(where: { $0.cryptid != 0 }) {
                encryptedSlicesByPath[row.path] = Int(first.cryptsize)
            }
        }
        let sinfCopied = replicateSinf(appDir: appDir, inventory: inventory)
        log(SLDecryptLine(kind: sinfCopied > 0 ? .info : .warn, text: "已为 \(sinfCopied) 个嵌套二进制放置 SINF"))

        let encryptedFiles = inventory.filter { $0.slices.contains { $0.cryptid != 0 } }
        guard !encryptedFiles.isEmpty else { throw Failure.alreadyPlain }

        // 3. 逐个解密
        var decrypted = 0, plain = 0, failed = 0
        var firstFailure: String?
        let total = max(encryptedFiles.count, 1)
        for (index, row) in encryptedFiles.enumerated() {
            if isCancelled() { throw Failure.notDecryptable("已取消") }
            guard let url = safeChildURL(in: appDir, relative: row.path) else {
                failed += 1
                continue
            }
            report(SLDecryptProgress(phase: "正在解密",
                                     fraction: 0.05 + 0.75 * Double(index) / Double(total),
                                     detail: "\(index + 1)/\(encryptedFiles.count) · \(row.path)"))

            let scratch = url.appendingPathExtension("fpdec")
            try? fm.removeItem(at: scratch)
            var lines: [String] = []
            let box = LogCallbackBox { line in
                let text = line.trimmingCharacters(in: .whitespaces)
                lines.append(text)
                log(SLDecryptLine(kind: .info, text: text))
            }
            var stats = fp_file_stats_t()
            let status: Int32 = withExtendedLifetime(box) {
                let ctx = Unmanaged.passUnretained(box).toOpaque()
                return url.path.withCString { input in
                    scratch.path.withCString { output in
                        fp_decrypt_file_ex(input, output, slCoreLogTrampoline, ctx, &stats)
                    }
                }
            }
            if isCancelled() { try? fm.removeItem(at: scratch); throw Failure.notDecryptable("已取消") }
            let lastLine = lines.last
            // 授权预检：内核对 EPERM 的解密请求一律拒绝，解任何切片都不会成功。
            // 第一个文件就命中时立即中止，避免像以前那样空跑几十个文件才报同一个错。
            let deniedByKernel = lines.contains { line in
                let lower = line.lowercased()
                return lower.contains("operation not permitted") || lower.contains("permission denied")
            }
            if deniedByKernel {
                try? fm.removeItem(at: scratch)
                log(SLDecryptLine(kind: .fail, text: "设备没有该 Apple 账号的 FairPlay 解密授权，已提前中止"))
                throw Failure.notAuthorized
            }
            switch status {
            case 0:
                var replaced = false
                do {
                    _ = try fm.replaceItemAt(url, withItemAt: scratch)
                    replaced = true
                } catch {
                    if (try? fm.removeItem(at: url)) != nil, (try? fm.moveItem(at: scratch, to: url)) != nil {
                        replaced = true
                    }
                }
                if replaced {
                    if stats.slices_ok == 0 && stats.slices_plain > 0 {
                        plain += 1
                    } else {
                        decrypted += 1
                        log(SLDecryptLine(kind: .ok, text: "已解密 \(row.path)"))
                    }
                } else {
                    try? fm.removeItem(at: scratch)
                    failed += 1
                }
            case 1:
                try? fm.removeItem(at: scratch)
                plain += 1
            default:
                try? fm.removeItem(at: scratch)
                failed += 1
                if firstFailure == nil { firstFailure = lastLine }
                log(SLDecryptLine(kind: .fail, text: "FairPlay 拒绝 \(row.path)"))
            }
        }
        plain += inventory.count - encryptedFiles.count

        // 4. 校验 cryptid 已归零
        let after = MachOScan.scanTree(appDir)
        let stillEncrypted = after.flatMap(\.slices).filter { $0.cryptid != 0 }.count
        log(SLDecryptLine(kind: stillEncrypted == 0 ? .ok : .fail,
                          text: "校验：\(after.count) 个 Mach-O，\(stillEncrypted) 个仍加密"))
        guard decrypted > 0 else {
            throw Failure.notDecryptable(diagnose(firstFailure: firstFailure, stillEncrypted: stillEncrypted))
        }
        if isCancelled() { throw Failure.notDecryptable("已取消") }

        // 5. 重新打包
        report(SLDecryptProgress(phase: "重新打包", fraction: 0.82, detail: "\(stem).ipa"))
        let outDir = decryptedDirectory()
        let partial = failed > 0 || stillEncrypted > 0
        let suffix = partial ? "-PARTIAL" : "-decrypted"
        // 文件名带源包指纹前 8 位：同名但内容不同的 IPA 解密产物各占一份，
        // 索引与文件一一对应，避免复用判定串包。
        let fingerprintTag = fingerprint.map { String($0.prefix(8)) } ?? String(UUID().uuidString.prefix(8))
        let output = outDir.appendingPathComponent("\(stem)-\(fingerprintTag)\(suffix).ipa")
        let temp = output.appendingPathExtension("tmp")
        try? fm.removeItem(at: temp)
        do { try pack(directory: work, to: temp) }
        catch { try? fm.removeItem(at: temp); throw Failure.packFailed(error.localizedDescription) }
        try? fm.removeItem(at: output)
        do { try fm.moveItem(at: temp, to: output) }
        catch { try? fm.removeItem(at: temp); throw Failure.packFailed(error.localizedDescription) }

        // 6. 复验产物
        report(SLDecryptProgress(phase: "校验产物", fraction: 0.92, detail: output.lastPathComponent))
        let verifyEncrypted = MachOScan.scanTree(appDir).flatMap(\.slices).filter { $0.cryptid != 0 }.count
        report(SLDecryptProgress(phase: "完成", fraction: 1, detail: output.lastPathComponent))

        // 6. 登记产物索引：仅完整产物（非 PARTIAL）可供下次复用。
        if let fingerprint, !(partial || verifyEncrypted > 0) {
            let info = readIPAIdentity(appDir: appDir)
            let artifact = SLDecryptArtifact(
                fingerprint: fingerprint,
                sourceName: ipaURL.lastPathComponent,
                outputName: output.lastPathComponent,
                bundleID: info.bundleID,
                appName: info.appName,
                version: info.version,
                createdAt: Date(),
                outputBytes: (try? fm.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0,
                decryptedCount: decrypted,
                failedCount: failed,
                partial: false
            )
            SLDecryptIndex.record(artifact: artifact)
        }
        return Outcome(outputURL: output, decrypted: decrypted, plain: plain, failed: failed,
                       machO: after.count, elapsed: Date().timeIntervalSince(started),
                       partial: partial || verifyEncrypted > 0, reused: false)
    }

    /// 从解包目录的 Info.plist 读几个展示字段，供产物索引列表用。只读小文件。
    private static func readIPAIdentity(appDir: URL) -> (bundleID: String, appName: String, version: String) {
        let plistURL = appDir.appendingPathComponent("Info.plist")
        guard let info = (try? PropertyListSerialization.propertyList(
            from: Data(contentsOf: plistURL), format: nil)) as? [String: Any] else {
            return ("", "", "")
        }
        return (
            info["CFBundleIdentifier"] as? String ?? "",
            info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? "",
            info["CFBundleShortVersionString"] as? String ?? info["CFBundleVersion"] as? String ?? ""
        )
    }

    /// 容器启动前的轻量砸壳：只解密 guest 主程序，原地写回。
    /// 启动链路原先只要 cryptid!=0 就拦截，导致「早期版本/LiveContainer 能开」的
    /// 包在 SLtool 里连 dyld 都进不去。这里先用同一套 FairPlayCore 尝试解密；
    /// 成功就把 cryptid 清成 0，后续签名/加载都不再碰内核解密。
    /// 失败不抛给 UI —— 调用方只记警告并继续尝试启动，保持旧版本的可观察行为。
    /// - Returns: true 表示确实把一个加密主程序变成了明文。
    @discardableResult
    static func decryptContainerExecutable(machoURL: URL,
                                           bundleURL: URL,
                                           extraTargets: [URL] = [],
                                           log: @escaping (SLDecryptLine) -> Void = { _ in }) throws -> Bool {
        guard MachOScan.slices(of: machoURL).contains(where: { $0.cryptid != 0 }) else { return false }
        guard let root = groupContainer() else { throw Failure.noStagingRoot }

        let fm = FileManager.default
        let work = root.appendingPathComponent("boot-fp-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        // fairplayd 只认共享容器里的 <dir>/SC_Info/<name>.sinf。
        // 把 App 自带的授权原样搬过去，再按 Manifest 复制到主程序旁边。
        let staged = work.appendingPathComponent(machoURL.lastPathComponent)
        try fm.copyItem(at: machoURL, to: staged)
        let sourceInfo = bundleURL.appendingPathComponent("SC_Info", isDirectory: true)
        let stagedInfo = work.appendingPathComponent("SC_Info", isDirectory: true)
        if fm.fileExists(atPath: sourceInfo.path) {
            try? fm.copyItem(at: sourceInfo, to: stagedInfo)
        }
        let copied = replicateSinf(appDir: work, inventory: MachOScan.scanTree(work))
        log(SLDecryptLine(kind: copied > 0 ? .info : .warn,
                          text: "启动解密：放置 \(copied) 份 SINF"))

        let plain = staged.appendingPathExtension("plain")
        try? fm.removeItem(at: plain)
        var lines: [String] = []
        let box = LogCallbackBox { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            lines.append(text)
            log(SLDecryptLine(kind: .info, text: text))
        }
        var stats = fp_file_stats_t()
        let status: Int32 = withExtendedLifetime(box) {
            let ctx = Unmanaged.passUnretained(box).toOpaque()
            return staged.path.withCString { input in
                plain.path.withCString { output in
                    fp_decrypt_file_ex(input, output, slCoreLogTrampoline, ctx, &stats)
                }
            }
        }
        let denied = lines.contains { line in
            let lower = line.lowercased()
            return lower.contains("operation not permitted") || lower.contains("permission denied")
        }
        if denied { throw Failure.notAuthorized }
        guard status == 0 else { throw Failure.notDecryptable(lines.last ?? "内核返回 \(status)") }

        let after = MachOScan.slices(of: plain)
        guard !after.isEmpty, after.allSatisfy({ $0.cryptid == 0 }) else {
            throw Failure.notDecryptable("解密后主程序仍有加密切片")
        }

        // 主程序 + pristine 备份一起换，避免重签时又把加密的备份拷回来。
        var targets = [machoURL]
        for target in extraTargets where target != machoURL && fm.fileExists(atPath: target.path) {
            targets.append(target)
        }
        for target in targets {
            let permissions = (try? fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o755
            let sibling = target.deletingLastPathComponent()
                .appendingPathComponent(target.lastPathComponent + ".slplain")
            try? fm.removeItem(at: sibling)
            do {
                try fm.copyItem(at: plain, to: sibling)
                _ = try fm.replaceItemAt(target, withItemAt: sibling)
            } catch {
                // 备用路径先把旧文件挪开，写回失败还能还原，绝不直接删主程序。
                let backup = target.appendingPathExtension("slbak")
                try? fm.removeItem(at: backup)
                guard (try? fm.moveItem(at: target, to: backup)) != nil else {
                    try? fm.removeItem(at: sibling)
                    throw Failure.notDecryptable("备份 \(target.lastPathComponent) 失败")
                }
                if (try? fm.moveItem(at: sibling, to: target)) == nil {
                    try? fm.moveItem(at: backup, to: target)
                    try? fm.removeItem(at: sibling)
                    throw Failure.notDecryptable("写回 \(target.lastPathComponent) 失败")
                }
                try? fm.removeItem(at: backup)
            }
            try? fm.setAttributes([.posixPermissions: NSNumber(value: permissions)], ofItemAtPath: target.path)
        }
        log(SLDecryptLine(kind: .ok, text: "启动解密：主程序 cryptid 已归零"))
        return true
    }

    // MARK: - 诊断

    private static func diagnose(firstFailure: String?, stillEncrypted: Int) -> String {
        var text = "仍有 \(stillEncrypted) 个切片加密"
        guard let raw = firstFailure else { return text }
        let lower = raw.lowercased()
        if (lower.contains("not permitted") || lower.contains("permission denied")) {
            return """
            这台设备没有该 Apple 账号的解密授权，系统拒绝了 FairPlay 解密。

            请用下载这个应用时所用的 Apple 账号登录一次系统「App Store」
            （App Store → 右上角头像 → 登录；或 设置 → 你的名字 → 媒体与购买项目），
            然后回来重新解密。同一账号登录过一次即可，授权会保存在本机。
            """
        }
        if lower.contains("cannot allocate memory") {
            text += "\n系统无法建立 FairPlay 上下文（ENOMEM），不等于账号或授权有问题。"
        } else {
            text += "\n内核返回：\(raw)"
        }
        return text
    }

    // MARK: - 工具

    private final class LogCallbackBox {
        let handler: (String) -> Void
        init(_ handler: @escaping (String) -> Void) { self.handler = handler }
    }

    private static let slCoreLogTrampoline: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void = { ctx, message in
        guard let ctx, let message else { return }
        let box = Unmanaged<LogCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
        box.handler(String(cString: message))
    }

    static func isSafeZipEntryPath(_ raw: String) -> Bool {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.contains("\\"), !raw.contains("\0") else { return false }
        var normalized = raw
        while normalized.contains("//") { normalized = normalized.replacingOccurrences(of: "//", with: "/") }
        if normalized.hasSuffix("/") { normalized.removeLast() }
        guard !normalized.isEmpty else { return false }
        return normalized.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func safeChildURL(in root: URL, relative: String) -> URL? {
        guard isSafeZipEntryPath(relative) else { return nil }
        let fm = FileManager.default
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let prefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        var current = canonicalRoot
        for part in relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init) {
            current = current.appendingPathComponent(part)
            if let attrs = try? fm.attributesOfItem(atPath: current.path),
               (attrs[.type] as? FileAttributeType) == .typeSymbolicLink { return nil }
        }
        let resolvedParent = current.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard resolvedParent.path == canonicalRoot.path || resolvedParent.path.hasPrefix(prefix) else { return nil }
        guard current.standardizedFileURL.path.hasPrefix(prefix) else { return nil }
        return current
    }

    /// 把一个 SINF 复制到每个加密 Mach-O 旁边的 SC_Info/<name>.sinf。
    static func replicateSinf(appDir: URL, inventory: [(path: String, slices: [MachOScan.SliceInfo])]) -> Int {
        let fm = FileManager.default
        guard let manifestURL = safeChildURL(in: appDir, relative: "SC_Info/Manifest.plist"),
              let data = try? Data(contentsOf: manifestURL),
              let manifest = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let sources = manifest["SinfPaths"] as? [String],
              let first = sources.first,
              let sourceURL = safeChildURL(in: appDir, relative: first) else { return 0 }
        var copied = 0
        // Manifest 声明的复制路径
        for relative in (manifest["SinfReplicationPaths"] as? [String] ?? []) {
            guard relative.lowercased().hasSuffix(".sinf"),
                  let dest = safeChildURL(in: appDir, relative: relative),
                  !fm.fileExists(atPath: dest.path) else { continue }
            try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.copyItem(at: sourceURL, to: dest)) != nil { copied += 1 }
        }
        // 每个加密二进制旁边都放一份，覆盖 manifest 路径与真实目录不一致的情况
        for row in inventory where row.slices.contains(where: { $0.cryptid != 0 }) {
            guard let binary = safeChildURL(in: appDir, relative: row.path) else { continue }
            let name = binary.lastPathComponent
            let parent = (row.path as NSString).deletingLastPathComponent
            let sinfRelative = parent.isEmpty ? "SC_Info/\(name).sinf" : "\(parent)/SC_Info/\(name).sinf"
            guard let dest = safeChildURL(in: appDir, relative: sinfRelative),
                  !fm.fileExists(atPath: dest.path) else { continue }
            try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.copyItem(at: sourceURL, to: dest)) != nil { copied += 1 }
        }
        return copied
    }

    private static func pack(directory: URL, to output: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: output)
        let archive = try Archive(url: output, accessMode: .create)
        guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) else {
            throw Failure.packFailed("无法遍历目录")
        }
        let base = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { walker.skipDescendants(); continue }
            guard values?.isDirectory != true else { continue }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            let relative = String(path.dropFirst(prefix.count))
            guard isSafeZipEntryPath(relative) else { continue }
            try archive.addEntry(with: relative, fileURL: url, compressionMethod: .deflate)
        }
    }
}

// MARK: - Mach-O 扫描器
// 从 LC_ENCRYPTION_INFO(_64) 读取 cryptid；FAT 里只处理 arm64 切片。

enum MachOScan {
    struct SliceInfo: Sendable {
        let cputype: UInt32
        let cryptoff: UInt32
        let cryptsize: UInt32
        let cryptid: UInt32
    }

    private static let magic64: UInt32 = 0xfeedfacf
    private static let fatMagic: UInt32 = 0xbebafeca
    private static let fatMagic64: UInt32 = 0xbfbafeca
    private static let lcEncryptionInfo: UInt32 = 0x21
    private static let lcEncryptionInfo64: UInt32 = 0x2c

    static func slices(of url: URL) -> [SliceInfo] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 8), head.count == 8 else { return [] }
        let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        switch magic {
        case magic64: return thinSlices(handle: handle, offset: 0)
        case fatMagic, fatMagic64: return fatSlices(handle: handle, is64: magic == fatMagic64, head: head)
        default: return []
        }
    }

    private static func fatSlices(handle: FileHandle, is64: Bool, head: Data) -> [SliceInfo] {
        let count = UInt32(bigEndian: head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
        guard count > 0, count <= 64 else { return [] }
        let stride = is64 ? 32 : 20
        var result: [SliceInfo] = []
        for index in 0..<Int(count) {
            let offset = UInt64(8 + index * stride)
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let data = try? handle.read(upToCount: stride), data.count == stride else { break }
            let cputype = UInt32(bigEndian: data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            let sliceOffset: UInt64
            if is64 {
                sliceOffset = UInt64(bigEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self) })
            } else {
                sliceOffset = UInt64(UInt32(bigEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) }))
            }
            if cputype & 0x0100_0000 != 0 {
                result.append(contentsOf: thinSlices(handle: handle, offset: sliceOffset))
            }
        }
        return result
    }

    private static func thinSlices(handle: FileHandle, offset: UInt64) -> [SliceInfo] {
        guard (try? handle.seek(toOffset: offset)) != nil else { return [] }
        guard let header = try? handle.read(upToCount: 32), header.count == 32 else { return [] }
        let fields = header.withUnsafeBytes { raw -> (UInt32, UInt32, UInt32, UInt32) in
            (raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self),
             raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self),
             raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self),
             raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self))
        }
        guard fields.0 == magic64 else { return [] }
        let cputype = fields.1
        let ncmds = fields.2
        let sizeofcmds = fields.3
        guard sizeofcmds > 0, sizeofcmds < 16 << 20,
              let commands = try? handle.read(upToCount: Int(sizeofcmds)),
              commands.count == Int(sizeofcmds) else { return [] }
        var result: [SliceInfo] = []
        var position = 0
        for _ in 0..<ncmds {
            guard position + 8 <= commands.count else { break }
            let pair = commands.withUnsafeBytes { raw -> (UInt32, UInt32) in
                (raw.loadUnaligned(fromByteOffset: position, as: UInt32.self),
                 raw.loadUnaligned(fromByteOffset: position + 4, as: UInt32.self))
            }
            let cmd = pair.0, cmdsize = pair.1
            guard cmdsize >= 8, position + Int(cmdsize) <= commands.count else { break }
            if (cmd == lcEncryptionInfo || cmd == lcEncryptionInfo64), position + 20 <= commands.count {
                let values = commands.withUnsafeBytes { raw -> (UInt32, UInt32, UInt32) in
                    (raw.loadUnaligned(fromByteOffset: position + 8, as: UInt32.self),
                     raw.loadUnaligned(fromByteOffset: position + 12, as: UInt32.self),
                     raw.loadUnaligned(fromByteOffset: position + 16, as: UInt32.self))
                }
                result.append(SliceInfo(cputype: cputype, cryptoff: values.0, cryptsize: values.1, cryptid: values.2))
            }
            position += Int(cmdsize)
        }
        return result
    }

    static func scanTree(_ root: URL) -> [(path: String, slices: [SliceInfo])] {
        var rows: [(String, [SliceInfo])] = []
        let fm = FileManager.default
        guard let walker = fm.enumerator(atPath: root.path) else { return [] }
        while let raw = walker.nextObject() as? String {
            let components = raw.split(separator: "/", omittingEmptySubsequences: true)
            let hidden = components.contains { $0.hasPrefix(".") }
            if let type = walker.fileAttributes?[.type] as? FileAttributeType {
                if hidden { if type == .typeDirectory { walker.skipDescendants() }; continue }
                guard type == .typeRegular else { continue }
            } else if hidden { continue }
            let relative = components.joined(separator: "/")
            guard !relative.isEmpty else { continue }
            let fileSlices = slices(of: root.appendingPathComponent(relative))
            guard !fileSlices.isEmpty else { continue }
            rows.append((relative, fileSlices))
        }
        return rows.sorted { $0.0 < $1.0 }
    }
}
