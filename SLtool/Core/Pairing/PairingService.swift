import Foundation

struct PairingFile: Codable, Equatable {
    var content: String
    var udid: String?
    var identifier: String?
    /// "lockdown"（老式）或 "rppairing"（iOS 17+ 远程配对）
    var mode: String?
    var importedAt: Date = Date()

    var isRemote: Bool { mode == "rppairing" }

    var modeText: String {
        isRemote ? "远程配对" : "本机配对"
    }

    var summary: String {
        let value = udid ?? identifier
        guard let value, value.count > 6 else { return modeText }
        return String(value.prefix(8)) + "…" + String(value.suffix(4))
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
              let raw = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let plist = raw as? [String: Any] else {
            throw SLToolError.message("不是有效的配对文件（plist 解析失败）")
        }

        // 与 SideStore 一致的判定顺序：先看远程配对（iOS 17+），再看传统 lockdown
        let remoteKeys = ["private_key", "public_key", "identifier"]
        let lockdownKeys = ["WiFiMACAddress", "SystemBUID", "RootPrivateKey", "HostPrivateKey",
                            "HostID", "RootCertificate", "UDID", "EscrowBag",
                            "HostCertificate", "DeviceCertificate"]

        let missingRemote = remoteKeys.filter { plist[$0] == nil }
        let missingLockdown = lockdownKeys.filter { plist[$0] == nil }

        let mode: String
        if missingRemote.isEmpty {
            mode = "rppairing"
        } else if missingLockdown.isEmpty {
            mode = "lockdown"
        } else {
            throw SLToolError.message(
                "无法识别这份配对文件。\n远程配对缺少：\(missingRemote.joined(separator: "、"))\n本机配对缺少：\(missingLockdown.prefix(4).joined(separator: "、"))…"
            )
        }

        let udid = plist["UDID"] as? String
        let identifier = plist["identifier"] as? String
        let file = PairingFile(content: trimmed,
                               udid: udid,
                               identifier: identifier,
                               mode: mode)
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

        // 只认文件名明确是配对文件的（含 pairing / 配对），避免把任意 plist/json 误当配对文件导入。
        let candidates = files.filter { file in
            let base = (file.lastPathComponent as NSString).deletingPathExtension.lowercased()
            return (base.contains("pairing") || base.contains("配对")) && allowed.contains(file.pathExtension.lowercased())
        }

        for file in candidates {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0, size < 512_000 else { continue }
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