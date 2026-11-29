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

    func keyStore(from record: CertificateRecord) throws -> KeyStore {
        try KeyStore(p12Data: record.p12, password: record.password)
    }

    /// 拿到可用证书：有缓存就复用，没有就吊销旧的并新建。
    func ensure(team: Team, session: Session, forceNew: Bool = false) async throws -> CertificateRecord {
        var needsNewCertificate = forceNew

        if !needsNewCertificate, let cached = cached(for: team.identifier) {
            // 本地缓存可能已被吊销，回门户核对；序列号格式各家不一致，做归一化比较
            let portalCertificates = (try? await portal.fetchCertificates(for: team, session: session)) ?? []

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
        let existing = (try? await portal.fetchCertificates(for: team, session: session)) ?? []
        for cert in existing where cert.identifier != nil {
            LogStore.shared.info("吊销旧证书 \(cert.serialNumberHex)")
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
        let record = CertificateRecord(teamID: team.identifier,
                                       serial: keyStore.certificate.serialNumberHex,
                                       portalID: portalID,
                                       machineName: "SLtool",
                                       expiry: Calendar.current.date(byAdding: .day, value: 364, to: Date()) ?? Date(),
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