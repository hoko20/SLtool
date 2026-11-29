import Foundation

struct PairingFile: Codable, Equatable {
    var content: String
    var udid: String?
    var importedAt: Date = Date()

    var summary: String {
        guard let udid else { return "已导入" }
        return String(udid.prefix(8)) + "…" + String(udid.suffix(4))
    }
}

/// 配对文件导入与校验。
final class PairingService {
    static let shared = PairingService()

    private let storeKey = "pairing"
    private(set) var current: PairingFile?

    init() {
        current = Store.shared.read(PairingFile.self, from: storeKey)
    }

    func importFile(at url: URL) throws -> PairingFile {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            throw SLToolError.message("无法读取该文件")
        }
        let content = String(data: data, encoding: .utf8) ?? ""
        return try importText(content)
    }

    func importText(_ content: String) throws -> PairingFile {
        var trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        // 从某些编辑器/聊天软件粘贴时会带上 BOM，导致 plist 解析失败
        trimmed = trimmed.replacingOccurrences(of: "\u{FEFF}", with: "")
        guard !trimmed.isEmpty else { throw SLToolError.message("配对文件内容为空") }

        guard let data = trimmed.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw SLToolError.message("不是有效的配对文件（plist 解析失败）")
        }

        let udid = plist["UDID"] as? String
        let hasHost = (plist["HostID"] as? String) != nil
        let hasDevice = (plist["DeviceCertificate"] as? Data) != nil
        guard udid != nil || hasHost || hasDevice else {
            throw SLToolError.message("配对文件缺少必要字段（UDID / HostID / DeviceCertificate）")
        }

        let file = PairingFile(content: trimmed, udid: udid)
        current = file
        Store.shared.write(file, to: storeKey)
        LogStore.shared.info("配对文件已导入")
        return file
    }

    func reload() {
        current = Store.shared.read(PairingFile.self, from: storeKey)
    }

    /// 「文件」App → SLtool 里丢进来的配对文件，启动时自动识别
    @discardableResult
    func adoptFromDocuments() -> PairingFile? {
        if let current { return current }

        let docs = AppPaths.documents
        let files = (try? FileManager.default.contentsOfDirectory(at: docs,
                                                                  includingPropertiesForKeys: [.fileSizeKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        let allowed: Set<String> = ["mobiledevicepairing", "plist", "pairing", "txt", "json", ""]

        for file in files {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0, size < 512_000 else { continue }
            guard allowed.contains(file.pathExtension.lowercased()) else { continue }
            guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
            if let imported = try? importText(content) {
                LogStore.shared.info("已自动识别配对文件：\(file.lastPathComponent)")
                return imported
            }
        }
        return nil
    }

    func clear() {
        current = nil
        Store.shared.remove(storeKey)
    }
}