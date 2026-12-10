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
    /// - Note: 纯文件操作，调用方应放到后台线程执行。
    func importLibraries(from urls: [URL]) throws -> String {
        let fm = FileManager.default
        let staging = AppPaths.work.appendingPathComponent("AnisetteImport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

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

        // zip 可能带一层子目录；递归把需要的 .so 提到 staging 根部再校验。
        let needed = Set(requiredNames)
        if let enumerator = fm.enumerator(at: staging, includingPropertiesForKeys: nil) {
            for case let file as URL in enumerator {
                guard needed.contains(file.lastPathComponent) else { continue }
                let dest = staging.appendingPathComponent(file.lastPathComponent)
                if file.path == dest.path { continue }
                if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
                try fm.copyItem(at: file, to: dest)
            }
        }

        guard AnisetteDataManager.validateLibrariesExist(at: staging) else {
            throw SLToolError.message("库文件不完整，需要：\(requiredNames.joined(separator: "、"))。请导入 ODA zip 或这两个 .so 文件。")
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
            try fm.moveItem(at: staging, to: target)
            if hadBackup { try? fm.removeItem(at: backup) }
        } catch {
            if hadBackup, fm.fileExists(atPath: backup.path), !fm.fileExists(atPath: target.path) {
                try? fm.moveItem(at: backup, to: target)
            }
            throw error
        }
        return "已导入本地 Anisette 库（\(zipCount) 个压缩包 / \(soCount) 个 .so）"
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
