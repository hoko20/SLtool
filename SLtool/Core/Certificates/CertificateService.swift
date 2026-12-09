import Foundation
import Security
import SideSign

/// 证书的本机 Keychain 备份。
///
/// `CertificateRecord` 里有 p12 和密码，原来只存在 UserDefaults（Store）里。
/// iOS 卸载 App 会清沙盒，但 Keychain 会保留；重装后本地记录没了，就会去
/// Apple 再申请一张 —— 免费账号证书名额很快就满（Maximum number of
/// certificates reached）。把记录同时写进 Keychain，重装后能直接复用原证书，
/// 不再频繁申请/吊销。
private enum CertificateVault {
    private static let service = "com.hoko20.SLtool.certificate"
    private static let account = "default"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    static func save(_ record: CertificateRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            LogStore.shared.warn("证书 Keychain 备份失败：OSStatus \(status)")
        }
    }

    static func load() -> CertificateRecord? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(CertificateRecord.self, from: data)
    }

    static func clear() {
        SecItemDelete(query as CFDictionary)
    }
}

/// 证书创建、复用、吊销。
final class CertificateService {
    static let shared = CertificateService()

    private let portal = DeveloperPortal()
    private let storeKey = "certificate"

    func cached(for teamID: String) -> CertificateRecord? {
        guard let record = stored() else { return nil }
        guard record.teamID == teamID, !record.isExpired else { return nil }
        return record
    }

    /// 序列号归一化：只留十六进制，忽略大小写与前导零差异
    static func normalizedSerial(_ value: String) -> String {
        let hex = value.uppercased().filter { $0.isHexDigit }
        return hex.drop(while: { $0 == "0" }).isEmpty ? hex : String(hex.drop(while: { $0 == "0" }))
    }

    /// 先按门户 ID 匹配，再按归一化序列号（兼容前缀/格式差异）
    private static func match(cached: CertificateRecord,
                              in portalCertificates: [X509Certificate]) -> X509Certificate? {
        if !cached.portalID.isEmpty,
           let byID = portalCertificates.first(where: { $0.identifier == cached.portalID }) {
            return byID
        }

        let target = normalizedSerial(cached.serial)
        if let exact = portalCertificates.first(where: { normalizedSerial($0.serialNumberHex) == target }) {
            return exact
        }

        // 兜底：比较后 16 位，规避不同来源的补零/截断
        let suffix = String(target.suffix(16))
        return portalCertificates.first { normalizedSerial($0.serialNumberHex).hasSuffix(suffix) }
    }

    func stored() -> CertificateRecord? {
        if let record = Store.shared.read(CertificateRecord.self, from: storeKey) {
            return record
        }
        // 重装后 UserDefaults 被清空，但 Keychain 里的备份还在：恢复到 Store，
        // 后续 ensure() 会直接复用，不再向 Apple 申请新证书。
        guard let record = CertificateVault.load() else { return nil }
        Store.shared.write(record, to: storeKey)
        LogStore.shared.info("已从 Keychain 恢复容器证书 \(record.serial)")
        return record
    }

    /// 切换 Apple ID 时把该账号自己的 p12 换回来。
    /// 证书是按团队签发的，拿 A 的证书去签 B 的应用一定失败，必须整体切换。
    func restore(_ record: CertificateRecord) {
        Store.shared.write(record, to: storeKey)
        CertificateVault.save(record)
    }

    func keyStore(from record: CertificateRecord) throws -> KeyStore {
        try KeyStore(p12Data: record.p12, password: record.password)
    }

    /// 拿到可用证书：有缓存就复用，没有就吊销旧的并新建。
    func ensure(team: Team, session: Session, forceNew: Bool = false) async throws -> CertificateRecord {
        var needsNewCertificate = forceNew

        if !needsNewCertificate, let cached = cached(for: team.identifier) {
            // 本地缓存可能已被吊销，回门户核对；序列号格式各家不一致，做归一化比较。
            //
            // 这里**绝不能**写成 `try? ... ?? []`：请求失败会退化成空数组，
            // 与"证书确实被吊销"无法区分，接着就进入重建分支，
            // 而重建分支会吊销团队里的证书。网络抖一下 = 证书全废，且不可逆。
            let portalCertificates: [X509Certificate]
            do {
                portalCertificates = try await portal.fetchCertificates(for: team, session: session)
            } catch {
                if AuthService.isSessionExpired(error) {
                    throw SLToolError.message("Apple 登录态已过期，无法核对门户里的证书：\(error.localizedDescription)。程序会自动续期并重试；已保留本地证书，未做任何吊销。")
                }
                throw SLToolError.message("无法确认证书状态（网络或门户异常）：\(error.localizedDescription)。已保留本地证书，未做任何吊销，稍后重试。")
            }

            if let match = Self.match(cached: cached, in: portalCertificates) {
                LogStore.shared.info("复用本地证书 \(cached.serial)（门户序列号 \(match.serialNumberHex)）")
                // 顺便把缺失的门户 ID 补进本地记录
                if cached.portalID.isEmpty, let identifier = match.identifier, !identifier.isEmpty {
                    var updated = cached
                    updated.portalID = identifier
                    Store.shared.write(updated, to: storeKey)
                    return updated
                }
                return cached
            }

            LogStore.shared.warn("本地证书 \(cached.serial) 不在门户列表中（共 \(portalCertificates.count) 张），需要重建")
            needsNewCertificate = true
        }

        LogStore.shared.info("读取云端证书列表…")
        // 同上：拿不到列表就中止，不能在"未知"状态下继续吊销
        let existing: [X509Certificate]
        do {
            existing = try await portal.fetchCertificates(for: team, session: session)
        } catch {
            throw SLToolError.message("读取云端证书列表失败：\(error.localizedDescription)。已中止，未吊销任何证书。")
        }

        // 只吊销 SLtool 自己创建的那张（machineName == "SLtool"）。
        // 以前无条件吊销团队里所有证书，会把用户 Xcode 用的开发证书一起废掉，
        // 付费账号尤其严重。
        for cert in existing where cert.identifier != nil && cert.machineName == "SLtool" {
            LogStore.shared.info("吊销 SLtool 旧证书 \(cert.serialNumberHex)")
            _ = try? await portal.revokeCertificate(cert, for: team, session: session)
        }

        LogStore.shared.info("申请新证书…")
        let keyStore: KeyStore
        do {
            keyStore = try await portal.addCertificate(machineName: "SLtool",
                                                       type: .development,
                                                       to: team,
                                                       session: session)
        } catch {
            guard Self.isTooManyCertificates(error) else { throw error }
            // 免费账号最多两张 iOS Development 证书。重装/换工具后本地记录没了，
            // 门户里那张 SLtool 证书的 machineName 可能为空，前面的自动吊销没命中，
            // 于是这里直接报 "Maximum number of certificates reached"。
            // 再查一次列表，优先撤销 SLtool 创建的那张，然后重试一次。
            let list = try await portal.fetchCertificates(for: team, session: session)
            let ours = list.first {
                ($0.machineName ?? "").localizedCaseInsensitiveContains("SLtool")
                    || $0.name.localizedCaseInsensitiveContains("SLtool")
            }
            // 只有一张时基本可以确定是之前 SLtool/本机留下的；多张时不要盲删，
            // 避免把用户 Xcode 用的证书一起废掉。
            let victim = ours ?? (list.count == 1 ? list.first : nil)
            guard let victim else {
                throw SLToolError.message("""
                Apple 拒绝新建证书：当前账号的 iOS Development 证书名额已满。
                检测到 \(list.count) 张证书，无法确定哪一张属于 SLtool，已停止自动撤销以免误删 Xcode 证书。
                到 developer.apple.com → Certificates 删除一张不用的开发证书后重试即可。
                """)
            }
            LogStore.shared.warn("证书名额已满，撤销 \(victim.name)（\(victim.serialNumberHex)）后重试")
            _ = try? await portal.revokeCertificate(victim, for: team, session: session)
            keyStore = try await portal.addCertificate(machineName: "SLtool",
                                                       type: .development,
                                                       to: team,
                                                       session: session)
        }

        let password = Self.randomPassword()
        let p12 = try keyStore.exportP12(password: password)

        // KeyStore 里不一定带门户侧 ID，缺了就按序列号回查一次
        var portalID = keyStore.certificate.identifier ?? ""
        if portalID.isEmpty,
           let list = try? await portal.fetchCertificates(for: team, session: session),
           let match = list.first(where: { $0.serialNumberHex == keyStore.certificate.serialNumberHex }),
           let id = match.identifier {
            portalID = id
        }
        if portalID.isEmpty {
            LogStore.shared.warn("新证书没拿到门户 ID，描述文件可能申请失败")
        }
        // 用证书里真实的 notAfter，而不是"现在 + 364 天"推算。
        // 推算值会和门户/证书实际有效期差出几小时到一天，界面上看起来就是"日期不对"。
        // 解析失败（distantPast）时才退回旧算法兜底。
        let realExpiry = keyStore.certificate.expiryDate
        let expiry = realExpiry > Date()
            ? realExpiry
            : (Calendar.current.date(byAdding: .day, value: 364, to: Date()) ?? Date())
        let record = CertificateRecord(teamID: team.identifier,
                                       serial: keyStore.certificate.serialNumberHex,
                                       portalID: portalID,
                                       machineName: "SLtool",
                                       expiry: expiry,
                                       p12: p12,
                                       password: password)
        Store.shared.write(record, to: storeKey)
        // Keychain 备份：重装 App 后还能复用这张证书，不再占用新名额
        CertificateVault.save(record)
        LogStore.shared.info("证书已保存 \(record.serial)")
        return record
    }

    func clearCache() {
        Store.shared.remove(storeKey)
        CertificateVault.clear()
    }

    // MARK: - 门户证书列表 / 手动撤销

    /// 读取当前团队在 Apple 门户里的全部开发证书（供设置页展示，不改动任何状态）。
    func listCertificates(team: Team, session: Session) async throws -> [X509Certificate] {
        try await portal.fetchCertificates(for: team, session: session)
    }

    /// 手动撤销门户里的一张证书。
    /// 撤销的如果正好是本机当前在用的那张，连本地缓存和 Keychain 备份一起清掉——
    /// 留着一张门户已不存在的证书，下次 ensure() 会误判"被吊销"再重建一次，
    /// 且如果用户是想腾名额，本地还占着旧 p12 没有意义。
    /// 撤销别人的证书（Xcode 等）绝不碰本地缓存。
    @discardableResult
    func revoke(certificate: X509Certificate, team: Team, session: Session) async throws -> Bool {
        let result = try await portal.revokeCertificate(certificate, for: team, session: session)
        if let current = stored(),
           Self.normalizedSerial(current.serial) == Self.normalizedSerial(certificate.serialNumberHex) {
            clearCache()
            LogStore.shared.info("已撤销本机当前证书 \(current.serial)，本地缓存同步清除")
        }
        return result
    }

    /// 这张门户证书是否就是本机当前在用的一张。
    func isCurrent(_ certificate: X509Certificate) -> Bool {
        guard let current = stored() else { return false }
        return Self.normalizedSerial(current.serial) == Self.normalizedSerial(certificate.serialNumberHex)
    }

    /// Apple 的「证书名额已满」在两种语言/两种接口下文本不同，
    /// 也可能是 `DeveloperPortalError.tooManyCertificates`。
    private static func isTooManyCertificates(_ error: Error) -> Bool {
        if let portalError = error as? DeveloperPortalError,
           case .tooManyCertificates = portalError {
            return true
        }
        let text = error.localizedDescription.lowercased()
        return text.contains("maximum number of certificates")
            || text.contains("maximum certificates")
            || text.contains("证书数量已达上限")
            || text.contains("证书名额")
    }

    private static func randomPassword() -> String {
        let chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        return String((0..<24).map { _ in chars.randomElement() ?? "a" })
    }
}