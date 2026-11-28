import Foundation
import SideSign

/// 封装 SideSign 的 Anisette 获取逻辑（远程服务器模式即可，不需要 ODA 库）。
final class AnisetteService {
    static let shared = AnisetteService()

    private var deviceIdentifier: UUID {
        if let value = UserDefaults.standard.string(forKey: "sl.device.identifier"),
           let uuid = UUID(uuidString: value) {
            return uuid
        }
        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: "sl.device.identifier")
        return uuid
    }

    func fetch(server: String) async throws -> AnisetteData {
        guard let url = URL(string: server), url.scheme != nil else {
            throw SLToolError.message("Anisette 服务器地址无效")
        }
        let manager = AnisetteDataManager.shared
        manager.setMode(.remote(server: url))
        let result = try await manager.fetchAnisetteData(identifier: deviceIdentifier)
        return result.data
    }
}