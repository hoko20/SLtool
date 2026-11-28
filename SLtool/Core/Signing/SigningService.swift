import Foundation
import SideSign

/// 把解包后的 .app 用本地证书 + 描述文件重新签名。
final class SigningService {
    static let shared = SigningService()

    func sign(appURL: URL, team: Team, keyStore: KeyStore, profiles: [ProvisioningProfile]) async throws {
        let signer = AppBundleSigner(team: team, keyStore: keyStore)
        try await signer.signApp(at: appURL, provisioningProfiles: profiles)
        LogStore.shared.info("签名完成 \(appURL.lastPathComponent)")
    }
}