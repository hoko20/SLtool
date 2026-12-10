import Foundation
import SideSign
import AnisetteKit
import ZIPFoundation

/// 本地 Anisette（ODA）库管理。
///
/// 从外部导入 Apple 的 ADI 原生库到 App 私有目录，让 AnisetteKit 用 Unicorn
/// 在设备内解释执行、直接生成 X-Apple-MD —— 不再依赖第三方 Anisette 节点。
/// 这两个 .so 不打包进 IPA（体积 + 来源问题），由用户自己导入。
final class AnisetteLocalService {
    static let shared = AnisetteLocalService()

    /// 需要的库文件名，直接取 SideSign 常量，避免硬编码与实际加载不一致。
    var requiredNames: [String] { Constants.Anisette.Libraries.requiredNames }

    /// 库是否已就绪（文件名齐全）。
    func isReady() -> Bool {
        AnisetteDataManager.validateLibrariesExist(at: AppPaths.anisetteLocalLibs)
    }

    /// 已导入库的落地路径，供设置页显示。
    var libsDirectory: URL { AppPaths.anisetteLocalLibs }

    /// 导入 ODA zip 或 .so 文件。校验通过后原子替换正式库目录。
    ///
    /// 流程：解压到暂存 → 只挑出需要的 .so → 校验齐全 → 干净目录原子替换
    /// → 无论成功失败都清理暂存与选择器临时副本。这样正式目录里永远只有
    /// 那两个 .so，不会把 zip 里的说明、脚本、多余架构文件一并堆进去。
    /// - Note: 纯文件操作，调用方应放到后台线程执行。
    func importLibraries(from urls: [URL]) throws -> String {
        let fm = FileManager.default
        // 文件选择器 asCopy=true 会把用户选的文件复制到 App 的 Inbox/tmp。
        // 导入结束就删掉这些副本，否则每次导入都在沙盒里堆一份，越用越臃肿。
        defer { Self.cleanupPickedCopies(urls) }

        let staging = AppPaths.work.appendingPathComponent("AnisetteImport-\(UUID().uuidString)", isDirectory: true)
        let clean = AppPaths.work.appendingPathComponent("AnisetteClean-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: clean)
        }

        var zipCount = 0
        var soCount = 0
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let ext = url.pathExtension.lowercased()
            if ext == "zip" {
                try fm.unzipItem(at: url, to: staging)
                zipCount += 1
            } else if ext == "so" {
                try fm.copyItem(at: url, to: staging.appendingPathComponent(url.lastPathComponent))
                soCount += 1
            }
        }

        // zip 可能带一层或多层子目录；递归找出需要的 .so。
        let needed = Set(requiredNames)
        var found: [String: URL] = [:]
        if let enumerator = fm.enumerator(at: staging, includingPropertiesForKeys: nil) {
            for case let file as URL in enumerator {
                let name = file.lastPathComponent
                guard needed.contains(name) else { continue }
                // 同名重复（多架构包里常见）取第一个，避免后写覆盖又浪费一次拷贝
                if found[name] == nil { found[name] = file }
            }
        }

        guard needed.allSatisfy({ found[$0] != nil }) else {
            let missing = requiredNames.filter { found[$0] == nil }
            throw SLToolError.message("库文件不完整，缺少：\(missing.joined(separator: "、"))。请导入 ODA zip 或这两个 .so 文件。")
        }

        // 只把需要的 .so 收进干净目录，正式库目录不再夹带 zip 里的其它内容。
        try fm.createDirectory(at: clean, withIntermediateDirectories: true)
        for name in requiredNames {
            guard let source = found[name] else { continue }
            try fm.copyItem(at: source, to: clean.appendingPathComponent(name))
        }
        guard AnisetteDataManager.validateLibrariesExist(at: clean) else {
            throw SLToolError.message("库文件校验未通过，请确认导入的是完整的 Apple ADI 原生库。")
        }

        // 原子替换：先把旧库挪到备份，成功落地后删除；失败则回滚，避免中途留半份库。
        let target = AppPaths.anisetteLocalLibs
        let backup = AppPaths.work.appendingPathComponent("AnisetteBackup-\(UUID().uuidString)", isDirectory: true)
        var hadBackup = false
        if fm.fileExists(atPath: target.path) {
            try fm.moveItem(at: target, to: backup)
            hadBackup = true
        }
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: clean, to: target)
            if hadBackup { try? fm.removeItem(at: backup) }
        } catch {
            if hadBackup, fm.fileExists(atPath: backup.path), !fm.fileExists(atPath: target.path) {
                try? fm.moveItem(at: backup, to: target)
            }
            throw error
        }
        return "已导入本地库并校验通过（\(zipCount) 个压缩包 / \(soCount) 个 .so）"
    }

    /// 删除文件选择器带进沙盒的临时副本。
    /// 只清理系统临时目录与 Documents/Inbox 下的副本 —— 这些是 asCopy=true 自动生成的，
    /// 绝不动用户 iCloud Drive / 文件 App 里的原文件。
    private static func cleanupPickedCopies(_ urls: [URL]) {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.path
        let inbox = AppPaths.documents.appendingPathComponent("Inbox", isDirectory: true).path
        for url in urls {
            let path = url.path
            guard path.hasPrefix(tmp) || path.hasPrefix(inbox) else { continue }
            guard fm.fileExists(atPath: path) else { continue }
            try? fm.removeItem(at: url)
        }
    }

    /// 删除已导入的库目录（App 私有目录下的单一完整路径）。
    func removeLibraries() {
        try? FileManager.default.removeItem(at: AppPaths.anisetteLocalLibs)
    }

    /// 用本地库生成一份 Anisette 数据。
    func fetch(identifier: UUID,
               existingAdiBlob: Data?,
               headers: AnisetteRequestHeaders?) async throws -> (data: AnisetteData, newAdiBlob: Data?) {
        guard isReady() else {
            throw SLToolError.message("本地 Anisette 库未就绪，请先在设置页导入库文件")
        }
        return try await AnisetteDataManager.shared.fetchAnisetteData(
            mode: .localODA(libsDir: AppPaths.anisetteLocalLibs,
                            provisioningDir: AppPaths.anisetteLocalProvisioning),
            identifier: identifier,
            existingAdiBlob: existingAdiBlob,
            headers: headers)
    }
}
