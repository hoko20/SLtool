import Foundation
import Security
import Combine

// MARK: - 下载账号模型
//
// 这是「商店下载账号」，与签名账号（AccountVault / CredentialVault）完全无关：
//   · 签名账号：Apple 开发者 ID + p12 + 团队，负责签名/安装/续签；
//   · 下载账号：dsid + passwordToken + cookie，负责从 Apple 商店搜索/下载 App。
// 两个体系互不干扰：不同的钥匙串 service、不同的激活态键、不同的备份文件，
// 退出其中一个不会影响另一个。这里只负责「从商店获取 App」这一条链。

/// 导入凭证时遇到本机已有同 Apple ID 的处理策略。
enum SLImportConflictPolicy: String, CaseIterable, Identifiable {
    /// 安全默认：只补本机缺失的账号，已有账号的会话与资料完全保留。
    case skipExisting
    /// 用导入数据覆盖已有账号（若导入项会话无效而本地有效，仍保留本地会话）。
    case overwriteExisting

    var id: String { rawValue }
    var title: String {
        switch self {
        case .skipExisting: return "仅新增缺失账号"
        case .overwriteExisting: return "覆盖已有账号资料"
        }
    }
    var detail: String {
        switch self {
        case .skipExisting: return "本机已有账号保持不变，只添加没有的账号。推荐。"
        case .overwriteExisting: return "用备份里的资料覆盖同名账号；本地仍有效的会话会保留。"
        }
    }
}

/// 商店下载账号。字段与 ipadn 的 AppleAccount 对齐，便于凭证互通。
struct StoreAccount: Codable, Identifiable, Equatable {
    var id: String              // Apple ID（邮箱）
    var name: String
    var password: String        // 仅密码登录时保存，导入凭证可为空
    var cookie: String          // 商店会话 cookie（会随请求刷新）
    var dsid: String
    var passwordToken: String
    var storeFront: String      // 两位/三位商店地区码
    var fullStoreFront: String

    /// 导出备份结构：除账号列表外带上设备 GUID，便于重装/换机后恢复完整登录态，避免重新输入验证码。
    /// 同时兼容旧版「纯数组」备份：导入时优先按本结构解码，失败再退回数组。
    struct Backup: Codable {
        var schema: Int = 1
        var exportedAt: String = ""
        var deviceGUID: String = ""
        var accounts: [StoreAccount] = []
    }

    /// 有可用的商店会话才算「已登录」。导入的占位账号凭据为空，需先登录。
    var hasValidSession: Bool {
        !dsid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !passwordToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var needsReauthentication: Bool { !hasValidSession }

    static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var displayName: String { name.isEmpty ? id : name }
}

// MARK: - 钥匙串存储（硬隔离）
//
// service 用独立前缀 com.hoko20.SLtool.storeaccount，
// 与签名账号的 com.hoko20.SLtool.account.vault / .appleid 完全不同，
// 因此两者的凭据在钥匙串里物理隔离，互相读不到、也删不到。
enum StoreAccountKeychain {
    private static let service = "com.hoko20.SLtool.storeaccount"
    private static let account = "accounts.v1"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() throws -> [StoreAccount] {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else {
            throw StoreAccountError.keychain(status)
        }
        return try JSONDecoder.sl.decode([StoreAccount].self, from: data)
    }

    static func save(_ accounts: [StoreAccount]) throws {
        let data = try JSONEncoder.sl.encode(accounts)
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            attrs.forEach { item[$0.key] = $0.value }
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw StoreAccountError.keychain(added) }
        } else if status != errSecSuccess {
            throw StoreAccountError.keychain(status)
        }
    }
}

enum StoreAccountError: LocalizedError {
    case keychain(OSStatus)
    case invalidCredential
    case duplicate

    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            return "下载账号钥匙串操作失败（\(status)），请解锁设备后重试"
        case .invalidCredential:
            return "凭证不完整，需要 dsid 与 passwordToken"
        case .duplicate:
            return "该 Apple ID 已存在"
        }
    }
}

// MARK: - 账号仓库
//
// 纯数据层，不依赖任何签名/安装逻辑。UI 与后续下载功能都通过它读写账号，
// 保证「续签账号」和「下载账号」两条链在代码上也没有交点。
final class StoreAccountStore: ObservableObject {
    static let shared = StoreAccountStore()

    /// 当前激活的下载账号 ID。用独立键存，与签名账号的激活态互不影响。
    private static let activeKey = "sl.storeaccount.active"

    @Published private(set) var accounts: [StoreAccount] = []
    @Published private(set) var activeID: String?

    private init() {
        reload()
    }

    var active: StoreAccount? {
        guard let activeID else { return nil }
        return accounts.first { $0.id == activeID && $0.hasValidSession }
    }

    /// 是否已完成商店登录（有可用会话）。签名账号是否登录与此无关。
    var isSignedIn: Bool { active != nil }

    func reload() {
        do {
            accounts = try StoreAccountKeychain.load()
            let saved = UserDefaults.standard.string(forKey: Self.activeKey)
            // 只有仍然有效的账号才恢复为激活态，避免占位账号被当成已登录
            if let saved, accounts.contains(where: { $0.id == saved && $0.hasValidSession }) {
                activeID = saved
            } else {
                activeID = accounts.first(where: { $0.hasValidSession })?.id
            }
        } catch {
            accounts = []
            activeID = nil
        }
    }

    /// 登录成功后写入/更新账号并设为激活。不触碰签名账号的任何存储。
    func upsert(_ account: StoreAccount) throws {
        guard account.hasValidSession else { throw StoreAccountError.invalidCredential }
        let normalized = StoreAccount.normalized(account.id)
        var updated = accounts
        if let index = updated.firstIndex(where: { StoreAccount.normalized($0.id) == normalized }) {
            updated[index] = account
        } else {
            updated.insert(account, at: 0)
        }
        try StoreAccountKeychain.save(updated)
        accounts = updated
        select(account.id)
    }

    /// 只更新会话 cookie / 令牌（下载接口刷新后回调），保持对象稳定。
    func updateSession(id: String, cookie: String? = nil, passwordToken: String? = nil) throws {
        let normalized = StoreAccount.normalized(id)
        guard let index = accounts.firstIndex(where: { StoreAccount.normalized($0.id) == normalized }) else { return }
        var updated = accounts
        if let cookie { updated[index].cookie = cookie }
        if let passwordToken { updated[index].passwordToken = passwordToken }
        try StoreAccountKeychain.save(updated)
        accounts = updated
    }

    func select(_ id: String?) {
        if let id {
            guard accounts.contains(where: { $0.id == id && $0.hasValidSession }) else { return }
            activeID = id
            UserDefaults.standard.set(id, forKey: Self.activeKey)
        } else {
            activeID = nil
            UserDefaults.standard.removeObject(forKey: Self.activeKey)
        }
    }

    /// 替换账号数据但保持当前激活账号不变（用于令牌刷新/有效性检测，避免副作用切换账号）。
    func replace(_ account: StoreAccount) throws {
        guard account.hasValidSession else { throw StoreAccountError.invalidCredential }
        let normalized = StoreAccount.normalized(account.id)
        guard let index = accounts.firstIndex(where: { StoreAccount.normalized($0.id) == normalized }) else { return }
        var updated = accounts
        updated[index] = account
        try StoreAccountKeychain.save(updated)
        accounts = updated
    }

    func remove(_ id: String) throws {
        let updated = accounts.filter { StoreAccount.normalized($0.id) != StoreAccount.normalized(id) }
        try StoreAccountKeychain.save(updated)
        accounts = updated
        if let activeID, StoreAccount.normalized(activeID) == StoreAccount.normalized(id) { select(nil) }
    }

    /// 清空全部下载账号。只清本体系的钥匙串项与激活键，签名账号原样保留。
    func removeAll() throws {
        try StoreAccountKeychain.save([])
        accounts = []
        select(nil)
    }

    /// 导出凭证（供备份用）。包含敏感令牌，调用方需自行加密。
    func exportAccounts() -> [StoreAccount] { accounts }

    /// 导出备份数据：账号 + 设备 GUID + schema，供「导入即恢复登录态」使用。
    /// - Parameter ids: 指定要导出的账号 ID；nil 表示全部账号。单账号导出彼此隔离，
    ///   每个文件只含那一个账号，导入时不会覆盖其它账号。
    /// 包含 dsid / passwordToken / cookie / 设备身份，导入后通常无需重新输入验证码。
    func exportBackupData(ids: Set<String>? = nil) throws -> Data {
        let selected: [StoreAccount]
        if let ids {
            selected = accounts.filter { ids.contains(StoreAccount.normalized($0.id)) }
        } else {
            selected = accounts
        }
        guard !selected.isEmpty else { throw StoreAccountError.invalidCredential }
        let backup = StoreAccount.Backup(
            schema: 1,
            exportedAt: ISO8601DateFormatter().string(from: Date()),
            deviceGUID: StoreAuthEngine.deviceGUID,
            accounts: selected
        )
        return try JSONEncoder.sl.encode(backup)
    }

    /// 导入凭证文件：兼容三种格式。
    ///   · 加密信封（AES-256-GCM）：用密码解密后再按下面两种解析；
    ///   · 新版备份对象（含 deviceGUID）：同时恢复账号与设备身份；
    ///   · 旧版纯账号数组：只恢复账号。
    /// 合并进现有账号，冲突策略见 policy；返回新增账号数。
    @discardableResult
    func importBackupData(_ data: Data, password: String? = nil,
                          policy: SLImportConflictPolicy = .skipExisting) throws -> Int {
        let resolved: Data
        if SLBackupCrypto.isEncrypted(data) {
            guard let password, !password.isEmpty else { throw SLBackupCrypto.Failure.emptyPassword }
            resolved = try SLBackupCrypto.decrypt(data, password: password)
        } else {
            resolved = data
        }
        let incoming: [StoreAccount]
        if let backup = try? JSONDecoder.sl.decode(StoreAccount.Backup.self, from: resolved) {
            incoming = backup.accounts
            if !backup.deviceGUID.isEmpty { StoreAuthEngine.restoreDeviceGUID(backup.deviceGUID) }
        } else {
            incoming = try JSONDecoder.sl.decode([StoreAccount].self, from: resolved)
        }
        return try importAccounts(incoming, policy: policy)
    }

    /// 只解析凭证文件、不写入，供导入前预览账号列表。加密文件需密码。
    func previewBackupData(_ data: Data, password: String? = nil) throws -> [StoreAccount] {
        let resolved: Data
        if SLBackupCrypto.isEncrypted(data) {
            guard let password, !password.isEmpty else { throw SLBackupCrypto.Failure.emptyPassword }
            resolved = try SLBackupCrypto.decrypt(data, password: password)
        } else {
            resolved = data
        }
        if let backup = try? JSONDecoder.sl.decode(StoreAccount.Backup.self, from: resolved) {
            return backup.accounts
        }
        return try JSONDecoder.sl.decode([StoreAccount].self, from: resolved)
    }

    /// 导入账号：按策略处理同 Apple ID 的冲突。
    /// - skipExisting：本机已有账号完全不动；
    /// - overwriteExisting：覆盖资料，但导入项会话无效而本地有效时保留本地会话。
    @discardableResult
    func importAccounts(_ incoming: [StoreAccount],
                        policy: SLImportConflictPolicy = .skipExisting) throws -> Int {
        var updated = accounts
        var added = 0
        for account in incoming {
            let normalized = StoreAccount.normalized(account.id)
            if let index = updated.firstIndex(where: { StoreAccount.normalized($0.id) == normalized }) {
                switch policy {
                case .skipExisting:
                    break
                case .overwriteExisting:
                    if account.hasValidSession || !updated[index].hasValidSession {
                        updated[index] = account
                    }
                }
            } else {
                updated.insert(account, at: 0)
                added += 1
            }
        }
        try StoreAccountKeychain.save(updated)
        accounts = updated
        if activeID == nil { activeID = updated.first(where: { $0.hasValidSession })?.id }
        return added
    }
}
