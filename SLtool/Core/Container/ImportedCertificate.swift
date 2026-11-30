import Foundation
import SideSign

/// 用户手动导入的签名证书（.p12）。
///
/// 为什么要单独存一份：LiveContainer 能跑 guest，是因为它用**签自己那张证书**去签 guest
/// —— 用户把 SideStore 里的 p12 导入 LC，LC 本体和 guest 就是同一把 key、同一张叶子证书，
/// 内核 `F_ADDFILESIGS_RETURN` 才认。
/// SLtool 自己向开发者后台申请的是另一把 key（同团队、不同证书），身份不一致，
/// 内核会在 dlopen 里直接把进程杀掉（表现就是点运行闪退）。
/// 这里让用户把「安装 SLtool 时用的那张 p12」导进来，guest 用它签，身份就和宿主一致了。
struct ImportedCertificate: Codable, Equatable {
    var p12: Data
    var password: String
    var teamID: String
    var serial: String
    var subject: String
    var expiry: Date
    /// 导入时间，仅用于界面展示
    var importedAt: Date

    var isExpired: Bool { expiry <= Date() }

    /// 证书 DER。用它去宿主签名里做字节比对，判断「这张是不是签我自己的那张」。
    var certificateDER: Data? {
        (try? KeyStore(p12Data: p12, password: password))?.certificate.rawDER
    }

    var expiryText: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: expiry)
    }
}

enum ImportedCertificateStore {
    private static let key = "container.importedCertificate"

    static func load() -> ImportedCertificate? {
        Store.shared.read(ImportedCertificate.self, from: key)
    }

    static func save(_ value: ImportedCertificate) {
        Store.shared.write(value, to: key)
    }

    static func clear() {
        Store.shared.remove(key)
    }

    /// 当前实际用于给 guest 签名的身份（导入优先，其次自建证书）
    static func activeDescription() -> String {
        if let imported = load() {
            return imported.isExpired
                ? "导入证书已过期（\(imported.expiryText)）"
                : "导入证书 · \(imported.teamID)"
        }
        if let record = CertificateService.shared.stored() {
            return "自建证书 · \(record.teamID)"
        }
        return "未准备"
    }

    /// 解析 p12：拿到团队 / 序列号 / 有效期，并确认私钥确实在包里。
    /// - Parameter expectedTeam: 宿主自己的团队 ID。不一致时说明导错了证书，签出来照样被内核拒。
    static func inspect(p12: Data,
                        password: String,
                        expectedTeam: String?) throws -> ImportedCertificate {
        guard !p12.isEmpty else {
            throw SLToolError.message("选中的文件是空的")
        }

        let extracted: (cert: Data, key: Data)
        do {
            extracted = try PKCS12Parser.extract(p12, password: password)
        } catch {
            throw SLToolError.message("打不开这个 .p12：密码不对或文件已损坏。\n\(error.localizedDescription)")
        }

        guard !extracted.key.isEmpty else {
            throw SLToolError.message("这个 .p12 里只有证书、没有私钥，签不了名。请导出带私钥的版本（.p12/.pfx）。")
        }

        guard let x509 = CertificateParser.extractX509(extracted.cert) else {
            throw SLToolError.message("读不出证书主体，这个文件可能不是合法的 .p12")
        }

        let team = (x509.organizationalUnit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !team.isEmpty else {
            throw SLToolError.message("证书里没有团队标识（OU），不是 Apple 开发证书")
        }

        let expiry = x509.notAfter ?? Date.distantPast
        guard expiry > Date() else {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            throw SLToolError.message("这张证书已于 \(formatter.string(from: expiry)) 过期，请导出当前在用的那张")
        }

        if let expectedTeam, !expectedTeam.isEmpty, expectedTeam != team {
            throw SLToolError.message("""
            这张证书属于团队 \(team)，但本机 SLtool 是团队 \(expectedTeam) 签的。

            必须导入**安装 SLtool 时用的那张证书**，否则 guest 的签名身份仍然和宿主不一致，内核照样会拒绝执行。
            """)
        }

        return ImportedCertificate(p12: p12,
                                   password: password,
                                   teamID: team,
                                   serial: x509.serialNumberHex,
                                   subject: x509.commonName ?? team,
                                   expiry: expiry,
                                   importedAt: Date())
    }
}

/// 记录「SLtool 本体是用哪张证书装的」。
///
/// 为什么需要钉住：容器 guest 的签名身份不是独立的，它必须等于宿主那张证书。
/// 而宿主只在「安装那一刻」定型 —— 之后如果 CertificateService 因为原证书被吊销 /
/// 过期 / 门户查不到而悄悄换了一张新证书，guest 就会用新证书签，两边立刻不一致，
/// 用户看到的现象是「上次还能用，刷新几次之后突然点运行就闪退」。
///
/// 有了这个钉住的值：证书一旦换了，就先停下来要求「重签自身」把宿主换过去，
/// 而不是继续用一张宿主从来没见过的证书去签 guest。
struct SigningPin: Codable, Equatable {
    var serial: String
    var teamID: String
    var pinnedAt: Date
}

enum SigningPinStore {
    private static let key = "container.signingPin"

    static func load() -> SigningPin? {
        Store.shared.read(SigningPin.self, from: key)
    }

    static func save(_ pin: SigningPin) {
        Store.shared.write(pin, to: key)
    }

    static func clear() {
        Store.shared.remove(key)
    }

    /// 当前这张证书是不是「签宿主的那张」
    static func matches(serial: String) -> Bool {
        guard let pin = load() else { return true }
        return CertificateService.normalizedSerial(pin.serial) == CertificateService.normalizedSerial(serial)
    }

    /// 用实际用于签名的身份钉一下（重签自身成功后调用）
    static func pin(serial: String, teamID: String) {
        save(SigningPin(serial: serial, teamID: teamID, pinnedAt: Date()))
    }
}

/// 宿主自身的签名身份：用来判断导入的证书是不是「签我这张」。
enum HostIdentity {    /// 宿主主程序路径。绝不能用 `Bundle.main`：进过 guest 之后它指向容器里的 App，
    /// 拿它去读签名会得出"宿主是 GeoCamera"这种完全错误的结论。
    static var executablePath: String? {
        SLContainerRuntime.hostExecutablePath() ?? Bundle.main.executablePath
    }

    /// 宿主 .app 目录（embedded.mobileprovision 就在这里）
    static var bundlePath: String? {
        SLContainerRuntime.hostBundlePath() ?? Bundle.main.bundlePath
    }

    /// 本机 SLtool 主程序的 CodeDirectory 里记录的团队 ID
    static var teamID: String? {
        guard let path = executablePath else { return embeddedProfileTeamID }
        let summary = SLCodeSignature.summary(ofExecutable: path)
        if let team = summary["teamID"] as? String, !team.isEmpty {
            return team
        }
        return embeddedProfileTeamID
    }

    /// 包内 embedded.mobileprovision 的团队 ID（兜底）
    static var embeddedProfileTeamID: String? {
        guard let dir = bundlePath else { return nil }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: url),
              let profile = try? ProvisioningProfile(data: data) else {
            return nil
        }
        return profile.teamIdentifier
    }

    /// 宿主自己的签名里有没有 CMS 证书链。
    /// 没有（ad-hoc / 被工具重签掉）就没法做字节比对，只能退回团队 ID 判断。
    static var hasCertificateChain: Bool {
        guard let path = executablePath else { return false }
        let summary = SLCodeSignature.summary(ofExecutable: path)
        guard let bytes = summary["cmsBytes"] as? UInt32 else { return false }
        return bytes > 0
    }

    /// 这张导入证书是否**就是**签 SLtool 本体的那张。
    ///
    /// 内核在 dlopen 时比的是 CMS 里的叶子证书本身，不是团队字符串：
    /// 同团队、不同 key 一样会被 EPERM。所以这里直接做 DER 字节比对。
    /// 宿主没有 CMS 链时退回团队 ID 比较（此时本来也无法做更准确的判断）。
    static func matches(_ imported: ImportedCertificate) -> Bool {
        guard !imported.isExpired else { return false }
        if hasCertificateChain {
            guard let path = executablePath,
                  let der = imported.certificateDER else { return false }
            return SLCodeSignature.executable(path, embedsCertificate: der)
        }
        guard let host = teamID else { return false }
        return host == imported.teamID
    }
}
