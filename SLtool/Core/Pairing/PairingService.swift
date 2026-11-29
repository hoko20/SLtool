import Foundation
import Minimuxer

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

        // 交给 minimuxer 的解析器判断：它同时支持 lockdown 与 iOS 17+ 的 rppairing
        var sendable: [String: any Sendable] = [:]
        for (key, value) in plist {
            if let value = value as? any Sendable { sendable[key] = value }
        }

        let mode: PairingProtocol
        do {
            mode = try PairingFileParser.validatePairingFile(from: sendable)
        } catch {
            throw SLToolError.message(Self.explain(error, plist: plist))
        }

        let udid = plist["UDID"] as? String
        let identifier = plist["identifier"] as? String
        let file = PairingFile(content: trimmed,
                               udid: udid,
                               identifier: identifier,
                               mode: mode == .rppairing ? "rppairing" : "lockdown")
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

    private static func explain(_ error: Error, plist: [String: Any]) -> String {
        if let pairingError = error as? PairingError {
            switch pairingError {
            case .incomplete(let proto, let missing):
                if proto == .rppairing {
                    return "远程配对文件缺少字段：\(missing.joined(separator: "、"))（需要 private_key / public_key / identifier）"
                }
                return "配对文件缺少字段：\(missing.joined(separator: "、"))"
            case .ambiguous:
                return "这份文件同时像两种配对格式，无法判断类型"
            case .invalidPlist(let reason):
                return "配对文件内容无法识别：\(reason)"
            }
        }
        return error.localizedDescription
    }

    func clear() {
        current = nil
        Store.shared.remove(storeKey)
    }
}