import Foundation
import SideSign

/// App ID / 设备 / 描述文件的准备。
final class ProvisioningService {
    static let shared = ProvisioningService()

    private let portal = DeveloperPortal()

    func ensureDevice(udid: String, team: Team, session: Session) async throws -> String {
        let devices = (try? await portal.fetchDevices(for: team, session: session)) ?? []
        if devices.contains(where: { $0.identifier == udid }) {
            return udid
        }
        LogStore.shared.info("注册新设备 \(udid)")
        _ = try await portal.registerDevice(name: "SLtool Device",
                                           identifier: udid,
                                           type: .iPhone,
                                           team: team,
                                           session: session)
        return udid
    }

    func ensureAppID(bundleID: String, name: String, team: Team, session: Session) async throws -> AppID {
        let appIDs = try await portal.fetchAppIDs(for: team, session: session)
        if let existing = appIDs.first(where: { $0.bundleIdentifier == bundleID }) {
            LogStore.shared.info("复用 App ID \(bundleID)")
            return existing
        }
        LogStore.shared.info("创建 App ID \(bundleID)")
        return try await portal.addAppID(withName: name, bundleIdentifier: bundleID, team: team, session: session)
    }

    /// 描述文件必须包含当前证书，否则重签会失败。
    func ensureProfile(appID: AppID,
                       bundleID: String,
                       certificateSerial: String,
                       certificateID: String,
                       udid: String,
                       team: Team,
                       session: Session) async throws -> ProvisioningProfile {
        let listed = (try? await portal.listProvisioningProfiles(for: team, session: session)) ?? []

        for item in listed where item.bundleIdentifier == bundleID {
            guard item.dateExpire > Date() else { continue }
            guard let profileID = item.identifier else { continue }
            guard let profile = try? await portal.downloadProvisioningProfile(profileID: profileID,
                                                                             team: team,
                                                                             session: session) else { continue }
            let hasCert = profile.certificates.contains { $0.serialNumberHex == certificateSerial }
            let hasDevice = profile.deviceIDs.contains(udid)
            if hasCert && hasDevice && profile.expirationDate > Date() {
                LogStore.shared.info("复用描述文件 \(profile.name)")
                return profile
            }
            LogStore.shared.info("删除不匹配的描述文件 \(profile.name)")
            _ = try? await portal.deleteProvisioningProfile(profileID: profileID, team: team, session: session)
        }

        LogStore.shared.info("创建描述文件…")
        return try await portal.createProvisioningProfile(name: "SLtool \(bundleID)",
                                                          appID: appID,
                                                          certificateIDs: [certificateID],
                                                          deviceIDs: [udid],
                                                          type: .iOS,
                                                          team: team,
                                                          session: session)
    }
}