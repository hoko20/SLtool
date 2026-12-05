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
    static let fileName = "SLtool-账号授权.json"

    /// 放在 Documents 下，开启文件共享后可以在「文件」App 里直接取走
    static var documentsURL: URL {
        AppPaths.documents.appendingPathComponent(fileName)
    }

    static var existsInDocuments: Bool {
        FileManager.default.fileExists(atPath: documentsURL.path)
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
            try data.write(to: documentsURL, options: [.atomic, .completeFileProtection])
            return true
        } catch {
            LogStore.shared.warn("写入授权文件失败：\(error.localizedDescription)")
            return false
        }
    }

    static func loadFromDocuments() -> AccountArchive? {
        guard let data = try? Data(contentsOf: documentsURL) else { return nil }
        return try? decode(data)
    }

    static func removeFromDocuments() {
        try? FileManager.default.removeItem(at: documentsURL)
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