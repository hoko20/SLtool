import Foundation
import SideSign
import Security

/// 一个 Apple ID 的完整本机凭据包。
///
/// 与旧的「只存一份密码 + Documents 里一份授权文件」不同，这里把
/// 账号、团队、会话令牌、Anisette、p12（含私钥）按 Apple ID 分开存进 Keychain。
/// 切换账号 = 换一份完整凭据，不再需要重新登录，也不会拿 A 的证书去签 B 的应用。
struct AccountVaultEntry: Codable, Identifiable {
    var appleID: String
    var displayName: String
    var state: AccountState
    var password: String?
    var certificate: CertificateRecord?
    var updatedAt: Date

    var id: String { appleID.lowercased() }

    var teamName: String { state.team.name }
    var teamID: String { state.team.identifier }

    var sessionExpiryText: String {
        guard let date = state.session.expirationDate else { return "未知" }
        if date < Date() { return "已过期" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    var certificateText: String {
        guard let certificate, !certificate.isExpired else { return "未保存证书" }
        return "\(certificate.teamID) · \(String(certificate.serial.prefix(12)))"
    }
}

enum AccountVault {
    private static let service = "com.hoko20.SLtool.account.vault"
    /// 安装标记：和账号数据分开存，用来识别「App 被卸载后重装」。
    /// Keychain 不随卸载清理，沙盒 UserDefaults 会；两边不一致就说明是重装。
    private static let installService = "com.hoko20.SLtool.install"

    private static func normalized(_ appleID: String) -> String {
        appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func query(for appleID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalized(appleID),
            kSecAttrSynchronizable as String: false
        ]
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func all() -> [AccountVaultEntry] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return [] }
        let blobs = item as? [Data] ?? []
        // Keychain 里可能残留同一账号的多条记录（历史版本写入的空格/大小写差异，
        // 或 SecItemAdd 去重前的老数据）。按 normalized appleID 去重，只保留最新一条，
        // 否则登录页和账号中心都会出现两个看起来完全一样的账号。
        var seen = Set<String>()
        return blobs.compactMap { try? decoder.decode(AccountVaultEntry.self, from: $0) }
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter { seen.insert(normalized($0.appleID)).inserted }
    }

    // MARK: - 安装标记

    static func installID() -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: installService,
            kSecAttrAccount as String: "install",
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    static func setInstallID(_ id: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: installService,
            kSecAttrAccount as String: "install",
            kSecAttrSynchronizable as String: false
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(id.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    /// 清空保险库里的全部账号（重装时调用）
    static func clearAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        SecItemDelete(query as CFDictionary)
        LogStore.shared.info("已清理上一个安装残留的账号保险库")
    }

    static func entry(for appleID: String?) -> AccountVaultEntry? {
        guard let appleID, !appleID.isEmpty else { return nil }
        var q = query(for: appleID)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let entry = try? decoder.decode(AccountVaultEntry.self, from: data) else { return nil }
        return entry
    }

    /// 写一条保险库记录：先尝试原地更新，不存在才新增。
    /// 原来是「先删再写」，SecItemAdd 一旦失败（Keychain 锁/配额/参数问题）
    /// 这个账号就彻底没了；原地更新至少保留旧值。
    private static func write(_ data: Data, for appleID: String) -> Bool {
        let base = query(for: appleID)
        let attrs: [String: Any] = [kSecValueData as String: data]
        let updated = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else {
            LogStore.shared.warn("账号保险库更新失败：OSStatus \(updated)")
            return false
        }
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            LogStore.shared.warn("账号保险库写入失败：OSStatus \(status)")
        }
        return status == errSecSuccess
    }

    @discardableResult
    static func upsert(state: AccountState,
                       password: String?,
                       certificate: CertificateRecord?) -> Bool {
        let id = state.account.appleID
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let previous = entry(for: id)
        let entry = AccountVaultEntry(appleID: id,
                                      displayName: state.displayName,
                                      state: state,
                                      password: password ?? previous?.password,
                                      certificate: certificate ?? previous?.certificate,
                                      updatedAt: Date())
        guard let data = try? encoder.encode(entry) else { return false }
        let ok = write(data, for: id)
        if ok {
            LogStore.shared.info("账号保险库已保存：\(id)")
        }
        return ok
    }

    /// 只改密码（例如用户在登录页重新输入了密码），不动会话和证书。
    @discardableResult
    static func setPassword(_ password: String, for appleID: String) -> Bool {
        guard var entry = entry(for: appleID) else { return false }
        entry.password = password
        entry.updatedAt = Date()
        guard let data = try? encoder.encode(entry) else { return false }
        return write(data, for: appleID)
    }

    @discardableResult
    static func remove(appleID: String) -> Bool {
        let status = SecItemDelete(query(for: appleID) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            LogStore.shared.info("账号保险库已删除：\(appleID)")
            return true
        }
        return false
    }
}
