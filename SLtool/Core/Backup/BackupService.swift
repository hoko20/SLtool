import Foundation
import ZIPFoundation

struct BackupManifest: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()
    var apps: [InstalledApp]
}

/// 备份的是「安装记录 + 缓存的 IPA」，不含应用内部数据。
enum BackupService {
    /// - includeCredentials: 默认 false，备份不含 Apple ID 会话 / 配对 / Anisette 凭据，可安全分享
    static func export(apps: [InstalledApp], includeCredentials: Bool = false) throws -> URL {
        let work = AppPaths.work.appendingPathComponent("backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let ipaDir = work.appendingPathComponent("IPAs", isDirectory: true)
        try FileManager.default.createDirectory(at: ipaDir, withIntermediateDirectories: true)

        var copied = 0
        for app in apps {
            let source = AppPaths.ipaCache.appendingPathComponent(app.ipaFile)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            try? FileManager.default.copyItem(at: source, to: ipaDir.appendingPathComponent(app.ipaFile))
            copied += 1
        }

        // 默认只带设置；配对 / 账号 / Anisette 含明文凭据，只有显式开启才写入
        let stateDir = work.appendingPathComponent("State", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let stateFiles = includeCredentials
            ? ["pairing.json", "account.json", "settings.json", "anisette.json"]
            : ["settings.json"]
        for name in stateFiles {
            let source = AppPaths.support.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            try? FileManager.default.copyItem(at: source, to: stateDir.appendingPathComponent(name))
        }

        let manifest = BackupManifest(apps: apps)
        let data = try JSONEncoder.sl.encode(manifest)
        try data.write(to: work.appendingPathComponent("backup.json"))

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let output = AppPaths.documents.appendingPathComponent("SLtool-备份-\(formatter.string(from: Date())).zip")
        try? FileManager.default.removeItem(at: output)
        try FileManager.default.zipItem(at: work, to: output, shouldKeepParent: false)

        LogStore.shared.info("已导出备份：\(output.lastPathComponent)，含 \(copied) 个 IPA，凭据\(includeCredentials ? "已包含" : "未包含")")
        return output
    }

    static func importBackup(from url: URL) throws -> [InstalledApp] {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let work = AppPaths.work.appendingPathComponent("restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        try FileManager.default.unzipItem(at: url, to: work)

        guard let data = try? Data(contentsOf: work.appendingPathComponent("backup.json")) else {
            throw SLToolError.message("备份文件里没有 backup.json")
        }
        let manifest = try JSONDecoder.sl.decode(BackupManifest.self, from: data)

        _ = AppPaths.prepare()
        let ipaDir = work.appendingPathComponent("IPAs", isDirectory: true)
        for app in manifest.apps {
            let source = ipaDir.appendingPathComponent(app.ipaFile)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let destination = AppPaths.ipaCache.appendingPathComponent(app.ipaFile)
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.copyItem(at: source, to: destination)
        }

        // 恢复本机状态：凭据类文件若本机已存在则不覆盖，避免换账号后串号
        let stateDir = work.appendingPathComponent("State", isDirectory: true)
        if let files = try? FileManager.default.contentsOfDirectory(at: stateDir, includingPropertiesForKeys: nil) {
            let sensitive: Set<String> = ["pairing.json", "account.json", "anisette.json"]
            for file in files {
                let destination = AppPaths.support.appendingPathComponent(file.lastPathComponent)
                if sensitive.contains(file.lastPathComponent) && FileManager.default.fileExists(atPath: destination.path) {
                    continue
                }
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.copyItem(at: file, to: destination)
            }
        }
        PairingService.shared.reload()

        LogStore.shared.info("已读取备份：\(manifest.apps.count) 条记录")
        return manifest.apps
    }
}