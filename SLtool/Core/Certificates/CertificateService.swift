import Foundation
import SideSign

/// 证书创建、复用、吊销。
final class CertificateService {
    static let shared = CertificateService()

    private let portal = DeveloperPortal()
    private let storeKey = "certificate"

    func cached(for teamID: String) -> CertificateRecord? {
        guard let record = Store.shared.read(CertificateRecord.self, from: storeKey) else { return nil }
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
        Store.shared.read(CertificateRecord.self, from: storeKey)
    }

    /// 切换 Apple ID 时把该账号自己的 p12 换回来。
    /// 证书是按团队签发的，拿 A 的证书去签 B 的应用一定失败，必须整体切换。
    func restore(_ record: CertificateRecord) {
        Store.shared.write(record, to: storeKey)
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
        let keyStore = try await portal.addCertificate(machineName: "SLtool",
                                                       type: .development,
                                                       to: team,
                                                       session: session)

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
        LogStore.shared.info("证书已保存 \(record.serial)")
        return record
    }

    func clearCache() {
        Store.shared.remove(storeKey)
    }

    private static func randomPassword() -> String {
        let chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        return String((0..<24).map { _ in chars.randomElement() ?? "a" })
    }
}