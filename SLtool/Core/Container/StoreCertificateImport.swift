import Foundation
import UIKit

/// 从安装器（SideStore / AltStore）直接取「当前在用的那张签名证书」。
///
/// 这正是 LiveContainer 设置页里「Import Certificate from SideStore」的实现方式
/// （LCSettingsView.importCertificateFromSideStore）：
///
///   1. 打开 `sidestore://certificate?callback_template=<已编码的回调模板>`
///   2. 安装器弹一个「导出证书」确认框，用户点导出后，把当前签名证书（base64 的 p12）
///      和密码替换进模板里的 `$(BASE64_CERT)` / `$(PASSWORD)`
///   3. 安装器打开替换好的回调 URL，把证书交回来
///
///   LiveContainer：livecontainer://certificate?cert=$(BASE64_CERT)&password=$(PASSWORD)
///   SLtool：       sltool://certificate?cert=$(BASE64_CERT)&password=$(PASSWORD)
///
/// 好处是用户完全不需要去找 .p12 文件 —— 证书本来就在安装器的钥匙串里。
/// 证书与密码只在这两个 App 之间直接传递，不经过网络，也不会写进日志。
enum StoreCertificateImport {

    /// 能导出证书的安装器（scheme 与 LiveContainer 用的完全一致）
    enum Installer: String, CaseIterable {
        case sideStore = "sidestore"
        case altStore = "altstore-classic"

        var name: String {
            switch self {
            case .sideStore: return "SideStore"
            case .altStore: return "AltStore"
            }
        }
    }

    static let callbackScheme = "sltool"
    static let callbackHost = "certificate"

    /// 证书导入完成（成功）时发出，携带 `ImportedCertificate`
    static let didImportNotification = Notification.Name("SLStoreCertificateDidImport")

    /// 本机装了哪些能导出证书的安装器
    static var availableInstallers: [Installer] {
        Installer.allCases.filter { installer in
            guard let url = URL(string: "\(installer.rawValue)://") else { return false }
            return UIApplication.shared.canOpenURL(url)
        }
    }

    static var preferredInstaller: Installer? {
        let all = availableInstallers
        return all.first(where: { $0 == .sideStore }) ?? all.first
    }

    /// 请求安装器导出证书。
    /// 注意：用户还要在安装器的确认弹窗里点一次「导出」，之后安装器会重新打开 SLtool。
    @discardableResult
    static func request(from installer: Installer) -> Bool {
        // 模板本身作为一个 query 值被编码；占位符 $ ( ) 编码后安装器仍会做字符串替换
        let template = "\(callbackScheme)://\(callbackHost)?cert=$(BASE64_CERT)&password=$(PASSWORD)"
        guard let encoded = template.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "\(installer.rawValue)://certificate?callback_template=\(encoded)")
        else { return false }
        UIApplication.shared.open(url)
        return true
    }

    static func isCallback(_ url: URL) -> Bool {
        url.scheme?.lowercased() == callbackScheme
            && url.host?.lowercased() == callbackHost
    }

    /// 解析安装器回传的 URL，得到可以直接用于签名的证书。
    ///
    /// 手工解析而不用 URLComponents：base64 里会出现 `+` `/` `=`，
    /// 交给 URLComponents 有被当成空格的先例（`+` 在 form 编码里等于空格），
    /// 一旦被替换，p12 就解不开了。
    static func certificate(from url: URL) throws -> ImportedCertificate {
        let raw = url.absoluteString
        guard let mark = raw.firstIndex(of: "?") else {
            throw SLToolError.message("安装器没有回传证书内容（URL 里没有参数）")
        }
        let query = String(raw[raw.index(after: mark)...])

        guard var cert = value(of: "cert", in: query) else {
            throw SLToolError.message("安装器回传的内容里没有证书，请重试一次")
        }
        cert = cert.replacingOccurrences(of: " ", with: "+")
        guard let data = Data(base64Encoded: cert, options: .ignoreUnknownCharacters), data.count > 64 else {
            throw SLToolError.message("证书内容解码失败，可能是安装器回传时被截断，请重试")
        }

        let password = value(of: "password", in: query) ?? ""

        // 和手动导入走同一条校验：解析 p12、确认私钥存在、团队与宿主一致
        return try ImportedCertificateStore.inspect(p12: data,
                                                   password: password,
                                                   expectedTeam: HostIdentity.teamID)
    }

    /// 落盘并作废旧签名。导入成功后容器里每个应用都会在下次运行时用新身份重签。
    static func apply(_ certificate: ImportedCertificate) {
        ImportedCertificateStore.save(certificate)
        ContainerSigner.invalidateAll()
        ContainerSigner.invalidateHostIdentityMatch()
        LogStore.shared.info("从安装器导入容器签名证书 team=\(certificate.teamID) serial=\(certificate.serial.prefix(12))")
        NotificationCenter.default.post(name: didImportNotification, object: certificate)
    }

    // MARK: - 内部

    /// 取 query 里某个键的值。值为空串也算存在（证书密码可以是空串）。
    private static func value(of key: String, in query: String) -> String? {
        for pair in query.components(separatedBy: "&") {
            guard let separator = pair.firstIndex(of: "=") else {
                if pair == key { return "" }
                continue
            }
            let name = String(pair[pair.startIndex..<separator])
            guard name == key else { continue }
            let raw = String(pair[pair.index(after: separator)...])
            return raw.removingPercentEncoding ?? raw
        }
        return nil
    }
}
