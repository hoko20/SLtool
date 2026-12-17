import Foundation
import ZIPFoundation

/// IPA 安装预检结果。
///
/// `errors` 会直接拦下导入；`warnings` 只提示，不阻断（例如"容器套容器"这类
/// 结构合法但需要专门适配的包，硬拦会误伤正常用户）。
struct IPAPreflightResult {
    var warnings: [String] = []
}

/// 解包前的 IPA 体检。
///
/// 目的不是替代解包，而是把"能提前判断的坏包"挡在写盘之前：
/// - ZIP 炸弹 / 超长路径 / 路径穿越（Write 恶意包会写到沙盒外）
/// - 多 Payload、缺 Info.plist、Bundle ID 非法、主程序缺失或过大
/// - 主程序不含 arm64 slice（装到真机必然无法加载）
/// - MinimumOSVersion 高于当前系统
///
/// 全部只读 ZIP 目录项，不做整包解压；内存占用与 IPA 大小无关。
enum IPAPreflight {
    private static let maxEntries = 200_000
    private static let maxUncompressed: UInt64 = 4 * 1024 * 1024 * 1024
    private static let maxExecutable: UInt64 = 1_200 * 1024 * 1024
    private static let maxInfoPlist: Int = 4 * 1024 * 1024
    // 读到 1 MB：足够覆盖主程序的 mach header + 全部 load commands（LC_ENCRYPTION_INFO
    // 就在其中）。只在导入时多读 1 MB，与 IPA 大小无关；比"解压完 800 MB 才发现加密"
    // 划算得多，也和 LiveContainer 在 patch 阶段提前拒收加密包的时机一致。
    private static let headerBytes = 1024 * 1024

    private enum StopExtraction: Error { case reached }

    static func check(_ url: URL) throws -> IPAPreflightResult {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let archive = Archive(url: url, accessMode: .read) else {
            throw SLToolError.message("无法读取这个 IPA，文件可能已损坏")
        }

        var warnings: [String] = []
        var entryCount = 0
        var totalUncompressed: UInt64 = 0
        var appRoots = Set<String>()
        var infoEntry: Entry?
        var nestedContainer = false

        for entry in archive {
            entryCount += 1
            if entryCount > maxEntries {
                throw SLToolError.message("IPA 里的文件数超过 \(maxEntries) 个，可能已损坏或故意构造异常，已停止导入")
            }
            totalUncompressed += entry.uncompressedSize
            if totalUncompressed > maxUncompressed {
                throw SLToolError.message("IPA 解压后体积超过 4 GB，已停止导入")
            }

            let path = entry.path
            guard !path.isEmpty else { continue }
            // 不信任 ZIP 里的路径：绝对路径、反斜杠、冒号（Windows 盘符）、.. 全部拒绝。
            // ZIPFoundation 的解包会按 path 建目录，路径穿越就是写沙盒外的入口。
            if path.hasPrefix("/") || path.contains("\\") || path.contains(":")
                || path.unicodeScalars.contains(where: { $0.value == 0 }) {
                throw SLToolError.message("IPA 含不安全路径「\(path)」，已停止导入")
            }
            let parts = path.components(separatedBy: "/")
            if parts.contains("..") {
                throw SLToolError.message("IPA 含路径穿越「\(path)」，已停止导入")
            }
            // 元数据目录允许存在，不参与 Payload 结构判断
            if parts.first == "__MACOSX" || path.hasPrefix(".DS_Store") { continue }

            guard parts.first == "Payload", parts.count >= 2 else { continue }
            let appName = parts[1]
            guard appName.hasSuffix(".app") else { continue }
            appRoots.insert(appName)

            if parts.count == 3, parts[2] == "Info.plist" { infoEntry = entry }

            // 容器套容器：自身是 LiveContainer / TreeNB 这类壳，里面又塞了一个 .app。
            // 结构本身合法，但它需要上游 patch 才能跑，给用户一个明确提示比事后猜强。
            if parts.count > 3 {
                let tail = parts.dropFirst(2).joined(separator: "/")
                if tail.contains(".app/") { nestedContainer = true }
            }
        }

        guard appRoots.count == 1 else {
            if appRoots.isEmpty {
                throw SLToolError.message("IPA 结构不正确（缺少 Payload/*.app）")
            }
            throw SLToolError.message("IPA 里有 \(appRoots.count) 个 .app，无法确定要导入哪一个")
        }
        guard let appName = appRoots.first else {
            throw SLToolError.message("IPA 结构不正确")
        }
        guard let infoEntry else {
            throw SLToolError.message("IPA 结构不正确（缺少 \(appName)/Info.plist）")
        }

        var plistData = Data()
        do {
            try archive.extract(infoEntry) { chunk in
                guard plistData.count < maxInfoPlist else { throw StopExtraction.reached }
                plistData.append(chunk)
            }
        } catch is StopExtraction {
            throw SLToolError.message("Info.plist 超过 4 MB，已停止导入")
        } catch {
            throw SLToolError.message("读取 Info.plist 失败：\(error.localizedDescription)")
        }

        guard let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any] else {
            throw SLToolError.message("Info.plist 无法解析，IPA 可能已损坏")
        }
        guard let bundleID = plist["CFBundleIdentifier"] as? String, validBundleID(bundleID) else {
            throw SLToolError.message("Bundle ID 缺失或格式不合法（应为 com.example.app 这样的反向域名）")
        }
        guard let executable = plist["CFBundleExecutable"] as? String, validExecutableName(executable) else {
            throw SLToolError.message("CFBundleExecutable 缺失或包含非法路径")
        }

        let executablePath = "Payload/\(appName)/\(executable)"
        guard let execEntry = archive[executablePath] else {
            throw SLToolError.message("包里缺少主程序 \(executable)，可能不是完整安装包")
        }
        guard execEntry.uncompressedSize > 0 else {
            throw SLToolError.message("主程序 \(executable) 是空文件，IPA 已损坏")
        }
        guard execEntry.uncompressedSize <= maxExecutable else {
            throw SLToolError.message("主程序超过 1.2 GB，超出本工具可处理的范围")
        }

        // 只读 Mach-O 头：fat_arch 表也在前 16 KB 内，不需要把几十 MB 二进制读进内存。
        var header = Data()
        do {
            try archive.extract(execEntry) { chunk in
                guard header.count < headerBytes else { throw StopExtraction.reached }
                header.append(chunk.prefix(headerBytes - header.count))
                if header.count >= headerBytes { throw StopExtraction.reached }
            }
        } catch is StopExtraction {
            // 预期内的提前停止
        } catch {
            throw SLToolError.message("读取主程序失败：\(error.localizedDescription)")
        }
        guard header.containsARM64Slice else {
            throw SLToolError.message("主程序 \(executable) 不含 arm64 架构，无法安装到 iPhone")
        }

        // 与 LiveContainer 一致：加密（FairPlay / DRM）包在导入阶段直接拒收。
        // LC 在 patchExecAndSignIfNeed 里用 LCIsMachOEncrypted 判断，加密就报
        // "The app you tried to install is encrypted. Please provide decrypted app."
        // 这里提前到解包前，避免为一个跑不起来的包白解压几百 MB、还占用容器目录。
        // SLtool 自带的「解密」功能产出的 IPA  cryptid 已归零，可以正常导入。
        if header.containsEncryptedSlice {
            let displayName = (plist["CFBundleDisplayName"] as? String)
                ?? (plist["CFBundleName"] as? String) ?? executable
            throw SLToolError.message("""
            \(displayName) 是加密包（FairPlay / DRM），无法直接安装。

            请先用「解密」功能对这台设备上已下载的应用砸壳，再导入解密后的 IPA；
            或改用已解密的安装包。加密包即使解压成功也无法运行。
            """)
        }

        if let minimum = plist["MinimumOSVersion"] as? String, !minimum.isEmpty {
            let current = ProcessInfo.processInfo.operatingSystemVersion
            if version(minimum, isNewerThanMajor: current.majorVersion,
                       minor: current.minorVersion, patch: current.patchVersion) {
                throw SLToolError.message("这个应用要求 iOS \(minimum)，当前系统版本不够")
            }
        }

        if nestedContainer {
            warnings.append("检测到「容器套容器」结构（IPA 里还有嵌套 .app）。这类应用通常需要它自己的补丁才能运行，启动失败不一定是签名问题。")
        }
        if let extensions = plist["CFBundleSupportedPlatforms"] as? [String],
           extensions.isEmpty {
            warnings.append("Info.plist 没有声明 CFBundleSupportedPlatforms")
        }
        let readableSize = ByteCountFormatter.string(fromByteCount: Int64(min(totalUncompressed, UInt64(Int64.max))), countStyle: .file)
        LogStore.shared.info("IPA 预检通过：\(bundleID) · \(entryCount) 项 · \(readableSize)")
        return IPAPreflightResult(warnings: warnings)
    }

    /// 只读 ZIP 目录 + Info.plist，取出主应用的 Bundle ID。
    /// 供自身续签校验「下载包是不是 SLtool」使用：不做整包解压，
    /// 几十 MB 的 IPA 也只多花零点几秒，内存与包大小无关。
    static func readBundleID(_ url: URL) throws -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let archive = Archive(url: url, accessMode: .read) else {
            throw SLToolError.message("无法读取这个 IPA，文件可能已损坏")
        }
        var infoEntry: Entry?
        var appRoots = Set<String>()
        for entry in archive {
            let path = entry.path
            // 避免对每个 ZIP 条目都做 components(separatedBy:) 数组分配：
            // 自身更新包只需定位 Payload/*.app/Info.plist，字符串切片即可。
            guard path.hasPrefix("Payload/") else { continue }
            let rest = path.dropFirst("Payload/".count)
            guard let slash = rest.firstIndex(of: "/") else { continue }
            let appName = String(rest[..<slash])
            guard appName.hasSuffix(".app") else { continue }
            appRoots.insert(appName)
            let afterApp = rest[rest.index(after: slash)...]
            if afterApp == "Info.plist" { infoEntry = entry }
        }
        guard appRoots.count == 1, let infoEntry else {
            throw SLToolError.message("IPA 结构不正确（缺少唯一的 Payload/*.app/Info.plist）")
        }
        var plistData = Data()
        do {
            try archive.extract(infoEntry) { chunk in
                guard plistData.count < maxInfoPlist else { throw StopExtraction.reached }
                plistData.append(chunk)
            }
        } catch is StopExtraction {
            throw SLToolError.message("Info.plist 超过 4 MB，已停止读取")
        } catch {
            throw SLToolError.message("读取 Info.plist 失败：\(error.localizedDescription)")
        }
        guard let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String else {
            throw SLToolError.message("Info.plist 无法解析或缺少 Bundle ID")
        }
        return bundleID
    }

    private static func validBundleID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("."), !trimmed.hasSuffix("."),
              !trimmed.contains("..") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        for component in trimmed.components(separatedBy: ".") {
            guard !component.isEmpty, component.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        }
        return true
    }

    private static func validExecutableName(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !trimmed.contains("/") && !trimmed.contains("\\")
            && trimmed != "." && trimmed != ".."
            && !trimmed.unicodeScalars.contains(where: { $0.value == 0 })
    }

    private static func version(_ text: String,
                                isNewerThanMajor major: Int,
                                minor: Int,
                                patch: Int) -> Bool {
        let numbers = text.split(separator: ".").compactMap { Int($0) }
        guard let wantedMajor = numbers.first else { return false }
        let wantedMinor = numbers.count > 1 ? numbers[1] : 0
        let wantedPatch = numbers.count > 2 ? numbers[2] : 0
        if wantedMajor != major { return wantedMajor > major }
        if wantedMinor != minor { return wantedMinor > minor }
        return wantedPatch > patch
    }
}

extension Data {
    /// 判断一段 Mach-O 头（或 fat 头 + fat_arch 表）里有没有 arm64 slice。
    fileprivate var containsARM64Slice: Bool {
        guard count >= 8 else { return false }

        func u32(_ offset: Int, _ bigEndian: Bool) -> UInt32? {
            guard offset >= 0, count >= offset + 4 else { return nil }
            let bytes = [UInt8](self[offset..<(offset + 4)])
            if bigEndian {
                return (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                    | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
            }
            return (UInt32(bytes[3]) << 24) | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[1]) << 8) | UInt32(bytes[0])
        }

        let raw = u32(0, false) ?? 0
        switch raw {
        case 0xbebafeca, 0xbfbafeca: // FAT_MAGIC / FAT_MAGIC_64（大端）
            let is64 = raw == 0xbfbafeca
            guard let count = u32(4, true), count > 0, count <= 64 else { return false }
            let stride = is64 ? 32 : 20
            for index in 0..<Int(count) {
                let offset = 8 + index * stride
                guard let cpu = u32(offset, true) else { return false }
                if cpu == 0x0100_000C || cpu == 12 { return true }
            }
            return false
        case 0xcafebabe, 0xcafebabf: // FAT_CIGAM / FAT_CIGAM_64（小端）
            let is64 = raw == 0xcafebabf
            guard let count = u32(4, false), count > 0, count <= 64 else { return false }
            let stride = is64 ? 32 : 20
            for index in 0..<Int(count) {
                let offset = 8 + index * stride
                guard let cpu = u32(offset, false) else { return false }
                if cpu == 0x0100_000C || cpu == 12 { return true }
            }
            return false
        case 0xfeedfacf: // MH_MAGIC_64 小端
            guard let cpu = u32(4, false) else { return false }
            return cpu == 0x0100_000C || cpu == 12
        case 0xcffaedfe: // MH_CIGAM_64 大端
            guard let cpu = u32(4, true) else { return false }
            return cpu == 0x0100_000C || cpu == 12
        case 0xfeedface: // MH_MAGIC 小端
            guard let cpu = u32(4, false) else { return false }
            return cpu == 12
        case 0xcefaedfe: // MH_CIGAM 大端
            guard let cpu = u32(4, true) else { return false }
            return cpu == 12
        default:
            return false
        }
    }

    /// 判断一段 Mach-O 头里 arm64 切片的 LC_ENCRYPTION_INFO(_64) 是否存在 cryptid != 0
    /// （即 FairPlay / DRM 加密）。加载命令紧跟 32 字节 mach_header_64，都在已读取的
    /// 头字节内；只扫描 arm64 切片，与 MachOScan 的口径一致。
    fileprivate var containsEncryptedSlice: Bool {
        func u32(_ offset: Int, _ bigEndian: Bool) -> UInt32? {
            guard offset >= 0, count >= offset + 4 else { return nil }
            let bytes = [UInt8](self[offset..<(offset + 4)])
            if bigEndian {
                return (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                    | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
            }
            return (UInt32(bytes[3]) << 24) | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[1]) << 8) | UInt32(bytes[0])
        }

        // 从一个 thin mach_header_64 起点扫描所有 load command。
        // - Returns: true=加密；false=未加密或读不全（读不全时宁可放行，交给后续加载判定）。
        func encrypted(from headerStart: Int) -> Bool {
            guard let magic = u32(headerStart, false), magic == 0xfeedfacf else { return false }
            guard let ncmds = u32(headerStart + 16, false),
                  let sizeofcmds = u32(headerStart + 20, false),
                  sizeofcmds > 0, sizeofcmds < (16 << 20) else { return false }
            let commandsStart = headerStart + 32
            // 头字节必须覆盖整段 load commands，否则不做结论，避免误判正常包为加密包。
            guard count >= commandsStart + Int(sizeofcmds) else { return false }
            var position = 0
            for _ in 0..<Int(ncmds) {
                guard position + 8 <= Int(sizeofcmds),
                      let cmd = u32(commandsStart + position, false),
                      let cmdsize = u32(commandsStart + position + 4, false),
                      cmdsize >= 8, position + Int(cmdsize) <= Int(sizeofcmds) else { return false }
                // LC_ENCRYPTION_INFO = 0x21, LC_ENCRYPTION_INFO_64 = 0x2c
                if (cmd == 0x21 || cmd == 0x2c), position + 20 <= Int(sizeofcmds) {
                    // cryptid 在命令起点 +16：cmd(4)+cmdsize(4)+cryptoff(4)+cryptsize(4)+cryptid(4)
                    if let cryptid = u32(commandsStart + position + 16, false), cryptid != 0 {
                        return true
                    }
                }
                position += Int(cmdsize)
            }
            return false
        }

        guard count >= 8 else { return false }
        let raw = u32(0, false) ?? 0
        switch raw {
        case 0xfeedfacf: // thin arm64
            return encrypted(from: 0)
        case 0xbebafeca, 0xbfbafeca, 0xcafebabe, 0xcafebabf: // fat：只查 arm64 切片
            let bigEndian = (raw == 0xbebafeca || raw == 0xbfbafeca)
            let is64 = (raw == 0xbfbafeca || raw == 0xcafebabf)
            guard let count64 = u32(4, bigEndian), count64 > 0, count64 <= 64 else { return false }
            let stride = is64 ? 32 : 20
            for index in 0..<Int(count64) {
                let offset = 8 + index * stride
                guard let cpu = u32(offset, bigEndian) else { continue }
                guard cpu == 0x0100_000C || cpu == 12 else { continue } // arm64
                // fat_arch.offset：32 位表为 4 字节，64 位表为 8 字节，都在 +8。
                guard let sliceOffset = u32(offset + 8, bigEndian) else { continue }
                if encrypted(from: Int(sliceOffset)) { return true }
            }
            return false
        default:
            return false
        }
    }
}
