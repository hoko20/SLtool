import Foundation
import SideSign

/// 备用签名路径：借用 SLtool 已登录账号的证书 + 描述文件重签。
///
/// 主路径是导入的企业证书（见 SISigner.signWithImported），备用路径只在用户
/// 显式选择「SLtool 自身证书」或勾选「签完再用自身重签」时才走。
/// 它只读 SLtool 的账号与配对状态，复用同一套 CertificateService /
/// ProvisioningService / SigningService，不另起一套签名实现。
enum SISltoolFallback {

    /// 用 SLtool 自身账号证书给解包后的 .app 重签。
    static func sign(appURL: URL, project: SIProject) async throws {
        guard let account = (try? Store.shared.read(AccountState.self, from: "account")) else {
            throw SIError.message("备用自签需要先在 SLtool 登录 Apple ID。当前没有可用账号。")
        }
        guard let pairing = PairingService.shared.current else {
            throw SIError.message("备用自签需要配对文件。请先在 SLtool 设置里导入。")
        }
        let settings = (try? Store.shared.read(Settings.self, from: "settings")) ?? Settings()

        // 设备：profile 要绑定 UDID
        let udid = try await DeviceService.shared.connect(pairing: pairing, settings: settings)

        // 证书：沿用本机已缓存的证书（不强制换新，避免个人账号名额被打满）
        let certificate = try await CertificateService.shared.ensure(team: account.team,
                                                                    session: account.session,
                                                                    forceNew: false)
        let keyStore = try CertificateService.shared.keyStore(from: certificate)

        // App ID + 描述文件
        let bundleID = project.effectiveBundleID
        let appID = try await ProvisioningService.shared.ensureAppID(bundleID: bundleID,
                                                                     name: project.effectiveName,
                                                                     team: account.team,
                                                                     session: account.session)
        let profile = try await ProvisioningService.shared.ensureProfile(appID: appID,
                                                                        bundleID: bundleID,
                                                                        certificateSerial: certificate.serial,
                                                                        certificateID: certificate.portalID,
                                                                        udid: udid,
                                                                        team: account.team,
                                                                        session: account.session)

        try await SigningService.shared.sign(appURL: appURL,
                                             team: account.team,
                                             keyStore: keyStore,
                                             profiles: [profile])
        LogStore.shared.info("[SignInject] 备用：已用 SLtool 自身证书重签 \(bundleID)")
    }
}
