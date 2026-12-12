import Foundation
import ZIPFoundation
import CryptoKit

/// 一条已解密产物记录。以「源 IPA 内容指纹」为唯一键：
/// 同一份加密包无论叫什么名字、放在哪里，指纹都一致，可直接复用之前解密出的产物，
/// 避免重复解包/解密/打包（一次砸壳往往要几十秒并占用数倍磁盘）。
struct SLDecryptArtifact: Codable, Identifiable, Sendable {
    var id: String { fingerprint }
    /// 源 IPA 的 ZIP 条目元数据指纹（稳定、与文件名无关）
    let fingerprint: String
    let sourceName: String
    let outputName: String
    let bundleID: String
    let appName: String
    let version: String
    let createdAt: Date
    let outputBytes: Int64
    let decryptedCount: Int
    let failedCount: Int
    /// 产物是否部分失败。只有 partial == false 的记录才允许复用。
    let partial: Bool
}

/// 解密产物索引：持久化在「商店/Decrypt/decrypt-index.json」，与产物同目录，
/// 缓存清理删除产物时本模块会同步剔除失效条目。
///
/// 设计原则：
/// - 指纹只取 ZIP 条目的 path + crc32 + compressedSize，不读文件内容、不做整包哈希，
///   几十 MB 的包也只需遍历中央目录，内存占用恒定。
/// - 复用判定严格：记录必须 partial == false、产物文件存在且是完整 IPA（含 Info.plist）。
/// - 索引损坏/读不出时一律视为空，绝不因为索引问题阻断一次正常解密。
enum SLDecryptIndex {
    private static let lock = NSLock()
    private static var indexURL: URL {
        AppPaths.storeDecrypt.appendingPathComponent("decrypt-index.json", isDirectory: false)
    }

    // MARK: - 读写

    static func load() -> [SLDecryptArtifact] {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked()
    }

    private static func loadUnlocked() -> [SLDecryptArtifact] {
        guard let data = try? Data(contentsOf: indexURL),
              let items = try? JSONDecoder().decode([SLDecryptArtifact].self, from: data) else {
            return []
        }
        return items
    }

    private static func saveUnlocked(_ items: [SLDecryptArtifact]) {
        try? FileManager.default.createDirectory(at: AppPaths.storeDecrypt,
                                                 withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    // MARK: - 指纹

    /// 源 IPA 的稳定指纹。取所有 ZIP 条目的 path + crc32 + compressedSize 排序后做 SHA256。
    /// 同一 IPA 内容 → 同一指纹；文件名、下载时间、存放位置都不影响。
    static func fingerprint(of ipaURL: URL) -> String? {
        guard let archive = Archive(url: ipaURL, accessMode: .read) else {
            return nil
        }
        var rows: [String] = []
        for entry in archive where !entry.path.hasSuffix("/") {
            // ZIPFoundation.Entry.checksum 即 CRC32；compressedSize 为压缩后字节数。
            rows.append("\(entry.path)|\(entry.checksum)|\(entry.compressedSize)")
        }
        guard !rows.isEmpty else { return nil }
        rows.sort()
        let joined = rows.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 复用判定

    /// 产物是否为完整 IPA：能打开且含 Payload/*.app/Info.plist。只遍历中央目录，不解压。
    static func isCompleteIPA(_ url: URL) -> Bool {
        guard let archive = Archive(url: url, accessMode: .read) else { return false }
        for entry in archive {
            let parts = entry.path.split(separator: "/")
            if parts.count == 3, parts[0] == "Payload",
               parts[1].hasSuffix(".app"), parts[2] == "Info.plist" {
                return true
            }
        }
        return false
    }

    /// 查找可复用的产物：指纹一致、非部分失败、文件仍存在且结构完整。
    static func reusable(fingerprint: String) -> SLDecryptArtifact? {
        let outputDir = SLFairPlayDecryptor.decryptedDirectory()
        lock.lock()
        let items = loadUnlocked()
        lock.unlock()
        guard let item = items.first(where: { $0.fingerprint == fingerprint && !$0.partial }) else {
            return nil
        }
        let url = outputDir.appendingPathComponent(item.outputName, isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path), isCompleteIPA(url) else {
            return nil
        }
        return item
    }

    /// 复用产物的完整 URL。
    static func outputURL(for artifact: SLDecryptArtifact) -> URL {
        SLFairPlayDecryptor.decryptedDirectory().appendingPathComponent(artifact.outputName, isDirectory: false)
    }

    // MARK: - 登记 / 清理

    /// 解密成功后登记产物；同一指纹覆盖旧记录。
    static func record(artifact: SLDecryptArtifact) {
        lock.lock()
        var items = loadUnlocked()
        items.removeAll { $0.fingerprint == artifact.fingerprint }
        items.insert(artifact, at: 0)
        saveUnlocked(items)
        lock.unlock()
    }

    /// 清理失效条目（产物文件已不存在），返回当前有效清单。缓存清理后调用。
    @discardableResult
    static func reconcile() -> [SLDecryptArtifact] {
        let outputDir = SLFairPlayDecryptor.decryptedDirectory()
        lock.lock()
        let valid = loadUnlocked().filter { item in
            FileManager.default.fileExists(atPath: outputDir.appendingPathComponent(item.outputName).path)
        }
        saveUnlocked(valid)
        lock.unlock()
        return valid
    }

    /// 删除某条产物记录（产物文件由调用方删除）。
    static func remove(outputName: String) {
        lock.lock()
        var items = loadUnlocked()
        items.removeAll { $0.outputName == outputName }
        saveUnlocked(items)
        lock.unlock()
    }

    enum RenameError: LocalizedError {
        case invalidName
        case nameExists
        case moveFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidName: return "文件名无效"
            case .nameExists: return "同名产物已存在，请换一个名字"
            case .moveFailed(let detail): return "操作失败：\(detail)"
            }
        }
    }

    /// 重命名已解密产物：同时移动产物文件并更新索引里的 outputName。
    /// 指纹不变，后续对同一源包的复用判定仍然命中。
    @discardableResult
    static func rename(artifact: SLDecryptArtifact, to rawName: String) throws -> SLDecryptArtifact {
        var base = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.lowercased().hasSuffix(".ipa") { base = String(base.dropLast(4)) }
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")
        base = base.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { throw RenameError.invalidName }
        let newName = base + ".ipa"
        let dir = SLFairPlayDecryptor.decryptedDirectory()
        let src = dir.appendingPathComponent(artifact.outputName, isDirectory: false)
        let dst = dir.appendingPathComponent(newName, isDirectory: false)
        guard dst.path != src.path else { return artifact }
        guard !FileManager.default.fileExists(atPath: dst.path) else { throw RenameError.nameExists }
        do {
            try FileManager.default.moveItem(at: src, to: dst)
        } catch {
            throw RenameError.moveFailed(error.localizedDescription)
        }
        let updated = SLDecryptArtifact(fingerprint: artifact.fingerprint,
                                        sourceName: artifact.sourceName,
                                        outputName: newName,
                                        bundleID: artifact.bundleID,
                                        appName: artifact.appName,
                                        version: artifact.version,
                                        createdAt: artifact.createdAt,
                                        outputBytes: artifact.outputBytes,
                                        decryptedCount: artifact.decryptedCount,
                                        failedCount: artifact.failedCount,
                                        partial: artifact.partial)
        lock.lock()
        var items = loadUnlocked()
        if let idx = items.firstIndex(where: { $0.fingerprint == artifact.fingerprint }) {
            items[idx] = updated
        }
        saveUnlocked(items)
        lock.unlock()
        return updated
    }
}
