import Foundation
import ZIPFoundation

struct BackupManifest: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()
    var apps: [InstalledApp]
}

/// 备份的是「安装记录 + 缓存的 IPA」，不含应用内部数据。
enum BackupService {
    static func export(apps: [InstalledApp]) throws -> URL {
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

        // 附带本机状态：配对文件、账号授权、设置
        let stateDir = work.appendingPathComponent("State", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        for name in ["pairing.json", "account.json", "settings.json", "anisette.json"] {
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

        LogStore.shared.info("已导出备份：\(output.lastPathComponent)，含 \(copied) 个 IPA")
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

        // 恢复本机状态（不会覆盖已存在的较新文件，除配对文件外）
        let stateDir = work.appendingPathComponent("State", isDirectory: true)
        if let files = try? FileManager.default.contentsOfDirectory(at: stateDir, includingPropertiesForKeys: nil) {
            for file in files {
                let destination = AppPaths.support.appendingPathComponent(file.lastPathComponent)
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.copyItem(at: file, to: destination)
            }
        }
        PairingService.shared.reload()

        LogStore.shared.info("已读取备份：\(manifest.apps.count) 条记录")
        return manifest.apps
    }
}