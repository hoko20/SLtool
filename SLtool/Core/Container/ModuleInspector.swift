import Foundation

/// 轻量 Mach-O 依赖解析。
///
/// 目的：用户从越狱环境拿来的插件，绝大多数依赖 `/usr/lib/libsubstrate.dylib`、
/// `/var/jb/usr/lib/libsubstrate.dylib` 这类越狱根目录下的库。未越狱设备没有这些路径，
/// `dlopen` 只会抛一句 `image not found`，等到启动时才发现太晚。
///
/// 这里在导入/列表阶段就把 `LC_LOAD_DYLIB` 读出来逐个 `stat`，缺什么直接摆到界面上。
///
/// 内存：插件动辄几十 MB，绝不能用 `Data(contentsOf:)` 全量读。这里只用 FileHandle
/// 读 4KB 头 + 32 字节 mach header + sizeofcmds 大小的 load command 区（通常几 KB），
/// 峰值占用与文件大小无关。
enum ModuleInspector {
    /// 越狱环境专属路径特征：未越狱设备上必然不存在
    private static let jailbreakMarkers = [
        "/var/jb/",                         // rootless（Dopamine / palera1n）
        "/.jbroot",                         // roothide
        "/usr/lib/libsubstrate.dylib",      // rootful CydiaSubstrate
        "/usr/lib/libhooker.dylib",
        "/usr/lib/libellekit.dylib",
        "/Library/Frameworks/CydiaSubstrate.framework",
        "/Library/MobileSubstrate/"
    ]

    struct Dependency: Identifiable, Hashable, Sendable {
        let path: String
        /// 绝对路径是否真实存在；相对路径（@rpath 等）一律算可解析
        let exists: Bool
        /// 是否属于越狱专属路径
        let isJailbreakOnly: Bool

        var id: String { path }

        /// 界面短名：只显示最后两段，避免长路径把行撑爆
        var shortPath: String {
            let parts = path.split(separator: "/")
            guard parts.count > 2 else { return path }
            return ".../" + parts.suffix(2).joined(separator: "/")
        }
    }

    static func isJailbreakPath(_ path: String) -> Bool {
        jailbreakMarkers.contains { path.hasPrefix($0) || path.contains($0) }
    }

    /// 解析单个 Mach-O（.dylib / framework 内二进制 / .app 主程序）的依赖
    static func dependencies(at url: URL) -> [Dependency] {
        readDylibPaths(at: url).map { paths in
            paths.map { path in
                // @rpath / @loader_path / @executable_path 由 dyld 运行时解析，这里不判缺失
                let isRelative = path.hasPrefix("@")
                let exists = isRelative || FileManager.default.fileExists(atPath: path)
                return Dependency(path: path,
                                  exists: exists,
                                  isJailbreakOnly: isJailbreakPath(path))
            }
        } ?? []
    }

    /// 缺失的依赖（绝对路径且文件不存在）。相对路径不算缺失。
    static func missingDependencies(at url: URL) -> [Dependency] {
        dependencies(at: url).filter { !$0.exists }
    }

    /// 给模块条目做一次检查：framework 取内部二进制，dylib 直接读自己。
    static func missingDependencies(forModuleAt url: URL, isFramework: Bool) -> [Dependency] {
        let target: URL
        if isFramework {
            let info = url.appendingPathComponent("Info.plist")
            let dict = NSDictionary(contentsOf: info) as? [String: Any]
            let binary = (dict?["CFBundleExecutable"] as? String)
                ?? url.deletingPathExtension().lastPathComponent
            target = url.appendingPathComponent(binary)
        } else {
            target = url
        }
        guard FileManager.default.fileExists(atPath: target.path) else { return [] }
        return missingDependencies(at: target)
    }

    // MARK: - Mach-O 读取（只读必要字节）

    private static func readDylibPaths(at url: URL) -> [String]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let headData = try? handle.read(upToCount: 4096), headData.count >= 32 else { return nil }
        let head = [UInt8](headData)

        // 1. 定位真正的 Mach-O（fat 取 arm64 slice）
        var sliceOffset = 0
        let magicBE = u32(head, 0, false)
        switch magicBE {
        case 0xCAFEBABE:                        // fat，头是大端
            let count = Int(u32(head, 4, false))
            guard count > 0, count < 64 else { return nil }
            var chosen = -1
            var fallback = -1
            for index in 0..<count {
                let base = 8 + index * 20
                guard base + 12 <= head.count else { break }
                let cpu = u32(head, base, false)
                let offset = Int(u32(head, base + 8, false))
                guard offset > 0 else { continue }
                if fallback < 0 { fallback = offset }
                if cpu == 0x0100_000C { chosen = offset; break }   // CPU_TYPE_ARM64
            }
            sliceOffset = chosen >= 0 ? chosen : fallback
            guard sliceOffset > 0 else { return nil }
        case 0xBEBAFECA:                        // fat，头是小端（少见）
            guard head.count >= 20 else { return nil }
            sliceOffset = Int(u32(head, 16, true))
            guard sliceOffset > 0 else { return nil }
        case 0xCFFAEDFE, 0xCEFAEDFE,            // thin 64/32 位，小端
             0xFEEDFACF, 0xFEEDFACE:            // thin，大端
            sliceOffset = 0
        default:
            return nil
        }

        // 2. 读 mach header，拿到 load command 区大小
        if sliceOffset > 0 {
            try? handle.seek(toOffset: UInt64(sliceOffset))
        }
        guard let headerData = try? handle.read(upToCount: 32), headerData.count >= 32 else { return nil }
        let header = [UInt8](headerData)
        let headerMagicBE = u32(header, 0, false)
        let littleEndian = (headerMagicBE == 0xCFFAEDFE || headerMagicBE == 0xCEFAEDFE)
        let ncmds = Int(u32(header, 16, littleEndian))
        let sizeofcmds = Int(u32(header, 20, littleEndian))
        // sizeofcmds 是文件里声明的值，先做上限保护再读，避免被畸形文件拉爆内存
        guard ncmds > 0, ncmds < 100_000,
              sizeofcmds > 0, sizeofcmds <= 8 * 1024 * 1024 else { return nil }

        // 3. 只读 load command 区
        guard let commandsData = try? handle.read(upToCount: sizeofcmds),
              commandsData.count >= sizeofcmds else { return nil }
        return parseCommands([UInt8](commandsData), littleEndian: littleEndian)
    }

    private static func parseCommands(_ bytes: [UInt8], littleEndian: Bool) -> [String] {
        var cursor = 0
        var result: [String] = []
        while cursor + 8 <= bytes.count {
            let cmd = u32(bytes, cursor, littleEndian)
            let cmdsize = Int(u32(bytes, cursor + 4, littleEndian))
            guard cmdsize >= 8, cursor + cmdsize <= bytes.count else { break }

            // LC_LOAD_DYLIB 0xC / LC_LOAD_WEAK_DYLIB 0x80000018 / LC_REEXPORT_DYLIB 0x8000001F
            if cmd == 0xC || cmd == 0x8000_0018 || cmd == 0x8000_001F,
               let name = dylibName(bytes, commandStart: cursor,
                                    commandSize: cmdsize, littleEndian: littleEndian) {
                result.append(name)
            }
            cursor += cmdsize
        }
        return result
    }

    /// dylib_command 内的 lc_str：偏移相对 command 起始，4 字节
    private static func dylibName(_ bytes: [UInt8],
                                  commandStart: Int,
                                  commandSize: Int,
                                  littleEndian: Bool) -> String? {
        let nameOffset = Int(u32(bytes, commandStart + 8, littleEndian))
        guard nameOffset >= 12, nameOffset < commandSize else { return nil }
        let start = commandStart + nameOffset
        let limit = commandStart + commandSize
        guard start < limit, start < bytes.count else { return nil }
        var end = start
        while end < limit, end < bytes.count, bytes[end] != 0 { end += 1 }
        guard end > start else { return nil }
        return String(bytes: bytes[start..<end], encoding: .utf8)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int, _ littleEndian: Bool) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        let value = UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
        return littleEndian ? value : value.byteSwapped
    }
}
