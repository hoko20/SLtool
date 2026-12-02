import Foundation
import Security

/// Apple ID 密码在本机的保管箱。
///
/// 存在的唯一理由：Apple 的 GrandSlam 令牌会过期（错误码 1100）。
/// 没有密码时只能把用户赶回登录页重敲一遍；有密码就能用新 Anisette 静默重登，
/// 用户完全感觉不到"登录失效"这回事。
///
/// 实现约束：
/// - 存在 Keychain（`kSecAttrAccessibleAfterFirstUnlock`），不写任何明文文件；
/// - 不参与 iCloud 钥匙串同步（`kSecAttrSynchronizable = false`），只在本机；
/// - 退出登录立即删除。
enum CredentialVault {
    private static let service = "com.hoko20.SLtool.appleid"

    struct Credential {
        var appleID: String
        var password: String
    }

    private static func baseQuery(_ appleID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: appleID.lowercased(),
            kSecAttrSynchronizable as String: false
        ]
    }

    static func save(appleID: String, password: String) {
        let trimmedID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, !password.isEmpty else { return }

        let query = baseQuery(trimmedID)
        SecItemDelete(query as CFDictionary)

        var item = query
        item[kSecValueData as String] = Data(password.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecSuccess {
            LogStore.shared.info("已保存本机凭据（仅用于登录失效时自动续期）")
        } else {
            LogStore.shared.warn("保存本机凭据失败：OSStatus \(status)；本次会话失效后需要手动重新登录")
        }
    }

    static func password(for appleID: String) -> String? {
        // 多账号保险库优先：切换账号后静默续期必须拿当前账号自己的密码，
        // 不能拿"Keychain 里随便哪一条"去登录。
        if let saved = AccountVault.entry(for: appleID)?.password, !saved.isEmpty {
            return saved
        }
        var query = baseQuery(appleID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else { return nil }
        return text
    }

    /// 优先取指定账号；没有就取本机保存的唯一一条（换过 Apple ID 也能对上）
    static func load(preferredAppleID: String? = nil) -> Credential? {
        if let id = preferredAppleID, let password = password(for: id) {
            return Credential(appleID: id, password: password)
        }

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let dict = item as? [String: Any],
              let id = dict[kSecAttrAccount as String] as? String,
              let data = dict[kSecValueData as String] as? Data,
              let password = String(data: data, encoding: .utf8),
              !password.isEmpty else { return nil }
        return Credential(appleID: id, password: password)
    }

    static func hasSavedCredential(for appleID: String? = nil) -> Bool {
        load(preferredAppleID: appleID) != nil
    }

    /// 删除单个账号的旧式密码项。退出登录时只清当前账号，
    /// 保险库里其它账号的凭据要保留，否则切账号还得重新输密码。
    static func delete(appleID: String) {
        SecItemDelete(baseQuery(appleID) as CFDictionary)
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        SecItemDelete(query as CFDictionary)
        LogStore.shared.info("已清除本机保存的登录凭据")
    }
}
