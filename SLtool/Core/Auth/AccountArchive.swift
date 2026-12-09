import Foundation
import SideSign

/// 账号授权文件：保存登录态（会话令牌 + Anisette 数据 + 团队），
/// 重装 App 后导入即可继续使用，无需重新走 Apple ID 登录与双重验证。
struct AccountArchive: Codable {
    var format: String
    var version: Int
    var exportedAt: Date
    var appleID: String
    var account: Account
    var session: Session
    var team: Team
    var teams: [Team]

    init(state: AccountState) {
        format = AccountArchive.currentFormat
        version = AccountArchive.currentVersion
        exportedAt = Date()
        appleID = state.account.appleID
        account = state.account
        session = state.session
        team = state.team
        teams = state.teams
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? "unknown"
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        exportedAt = try c.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        appleID = try c.decodeIfPresent(String.self, forKey: .appleID) ?? ""
        account = try c.decode(Account.self, forKey: .account)
        session = try c.decode(Session.self, forKey: .session)
        team = try c.decode(Team.self, forKey: .team)
        teams = try c.decodeIfPresent([Team].self, forKey: .teams) ?? [team]
    }

    var state: AccountState {
        AccountState(account: account, session: session, team: team, teams: teams)
    }

    var isExpired: Bool {
        session.isExpired || (session.expirationDate.map { $0 < Date() } ?? false)
    }

    var expiryText: String {
        guard let date = session.expirationDate else { return "未知" }
        if date < Date() { return "已过期" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// 需要脱敏的字段（授权令牌、GrandSlam 长效票据与 Anisette 设备标识）
    var secrets: [String] {
        var list: [String] = [session.authToken, session.dsid]
        if let machine = session.machinePassword { list.append(machine) }
        if let idmsToken = session.idmsToken { list.append(idmsToken) }
        if let key = session.sessionKey { list.append(key.base64EncodedString()) }
        if let cookie = session.identityCookie { list.append(cookie.base64EncodedString()) }
        let anisette = session.anisetteData
        list.append(contentsOf: [anisette.machineID,
                                 anisette.oneTimePassword,
                                 anisette.localUserID,
                                 anisette.routingInfo,
                                 anisette.deviceID])
        return list.filter { $0.count >= 6 }
    }

    static let currentFormat = "sltool.account"
    static let currentVersion = 2
}

enum AccountArchiveStore {
    /// 旧版固定文件名。只读兼容 + 冷启动迁移到按账号命名的新文件。
    static let legacyFileName = "SLtool-账号授权.json"
    /// 新版文件名前缀：`SLtool-<账号hash>.json`。hash 不含明文邮箱，多个账号各存一份互不覆盖。
    static let fileNamePrefix = "SLtool-"

    /// Apple ID 的稳定短 hash（FNV-1a 32 位），只用于文件名去重，不参与任何安全校验。
    /// 大小写与前后空格归一，避免同一账号写出两份。
    private static func accountKey(_ appleID: String) -> String {
        let normalized = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hash: UInt32 = 2166136261
        for byte in normalized.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return String(format: "%08x", hash)
    }

    static func fileName(for appleID: String) -> String {
        "\(fileNamePrefix)\(accountKey(appleID)).json"
    }

    static func documentsURL(for appleID: String) -> URL {
        AppPaths.documents.appendingPathComponent(fileName(for: appleID))
    }

    /// 兼容旧代码的无参访问：指向最近一次登录账号的文件；未登录时回退到旧固定文件名。
    static var documentsURL: URL {
        if let id = currentlySignedInAppleID { return documentsURL(for: id) }
        return AppPaths.documents.appendingPathComponent(legacyFileName)
    }

    /// 由 AppModel 注入当前账号，供无参 API 兼容使用；避免存储层直接依赖 AppModel。
    private static var currentlySignedInAppleID: String?
    static func bindCurrentAccount(_ appleID: String?) {
        currentlySignedInAppleID = appleID
    }

    /// 列出 Documents 下所有本 App 生成的授权文件（旧固定名 + 新按账号名），按修改时间倒序。
    /// 用于冷启动时挑选最近一份恢复，以及"删除全部"时清理干净。
    static func allDocumentURLs() -> [URL] {
        let fm = FileManager.default
        let docs = AppPaths.documents
        guard let names = try? fm.contentsOfDirectory(atPath: docs.path) else { return [] }
        return names.compactMap { name -> (URL, Date)? in
            let isLegacy = name == legacyFileName
            // 新命名必须严格是 SLtool-<8位hex>.json，避免把别的 SLtool-*.json 一起删掉。
            var isNew = false
            if name.hasPrefix(fileNamePrefix), name.hasSuffix(".json") {
                let key = String(name.dropFirst(fileNamePrefix.count).dropLast(".json".count))
                isNew = key.count == 8 && key.allSatisfy { $0.isHexDigit }
            }
            guard isLegacy || isNew else { return nil }
            let url = docs.appendingPathComponent(name)
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (url, (attrs?[.modificationDate] as? Date) ?? .distantPast)
        }
        .sorted { $0.1 > $1.1 }
        .map { $0.0 }
    }

    static var existsInDocuments: Bool {
        !allDocumentURLs().isEmpty
    }

    static func encode(_ archive: AccountArchive) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(archive)
    }

    static func decode(_ data: Data) throws -> AccountArchive {
        let trimmed = data.drop { $0 == 0xEF || $0 == 0xBB || $0 == 0xBF }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(AccountArchive.self, from: Data(trimmed))
        } catch {
            throw SLToolError.message("不是有效的账号授权文件：\(shortReason(error))")
        }
    }

    @discardableResult
    static func saveToDocuments(_ archive: AccountArchive) -> Bool {
        do {
            let data = try encode(archive)
            // 写到该账号自己的文件；多账号互不覆盖。
            try data.write(to: documentsURL(for: archive.appleID),
                           options: [.atomic, .completeFileProtection])
            LogStore.shared.info("授权文件已保存：\(accountKey(archive.appleID))")
            return true
        } catch {
            LogStore.shared.warn("写入授权文件失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 冷启动恢复：多份文件里挑最近修改、且能成功解码、账号非空的一份。
    /// 旧固定文件名也纳入候选，读到后由 `migrateLegacyFiles()` 迁到新命名。
    static func loadFromDocuments() -> AccountArchive? {
        for url in allDocumentURLs() {
            guard let data = try? Data(contentsOf: url),
                  let archive = try? decode(data),
                  !archive.appleID.isEmpty else { continue }
            return archive
        }
        return nil
    }

    /// 把旧固定文件名迁移为按账号命名，并删除旧文件。
    /// 只在读到有效内容时迁移，避免把损坏文件"转正"。返回迁移的账号数。
    @discardableResult
    static func migrateLegacyFiles() -> Int {
        let fm = FileManager.default
        let legacy = AppPaths.documents.appendingPathComponent(legacyFileName)
        guard fm.fileExists(atPath: legacy.path),
              let data = try? Data(contentsOf: legacy),
              let archive = try? decode(data),
              !archive.appleID.isEmpty else { return 0 }
        guard saveToDocuments(archive) else { return 0 }
        try? fm.removeItem(at: legacy)
        LogStore.shared.info("授权文件已从旧文件名迁移到按账号命名：\(archive.appleID)")
        return 1
    }

    /// 删除指定账号的授权文件；传 nil 则删除本 App 的全部授权文件（退出登录用）。
    static func removeFromDocuments(appleID: String? = nil) {
        let fm = FileManager.default
        if let appleID {
            try? fm.removeItem(at: documentsURL(for: appleID))
        } else {
            for url in allDocumentURLs() { try? fm.removeItem(at: url) }
        }
    }

    static func mask(_ value: String) -> String {
        guard value.count > 12 else { return String(repeating: "•", count: max(4, value.count)) }
        return value.prefix(6) + "…" + value.suffix(4)
    }

    private static func shortReason(_ error: Error) -> String {
        if let decoding = error as? DecodingError {
            switch decoding {
            case .keyNotFound(let key, _): return "缺少字段 \(key.stringValue)"
            case .typeMismatch(_, let context): return "字段类型不匹配 \(context.codingPath.map(\.stringValue).joined(separator: "."))"
            case .dataCorrupted: return "内容已损坏"
            default: return "解析失败"
            }
        }
        return error.localizedDescription
    }
}