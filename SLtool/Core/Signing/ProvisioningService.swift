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

    /// 当 Bundle ID 已被别的团队占用（Apple 9401）时，自动加后缀重试
    func ensureAppIDWithFallback(bundleID: String,
                                 name: String,
                                 team: Team,
                                 session: Session) async throws -> (bundleID: String, appID: AppID) {
        do {
            let appID = try await ensureAppID(bundleID: bundleID, name: name, team: team, session: session)
            return (bundleID, appID)
        } catch {
            guard Self.isUnavailable(error) else { throw error }

            let suffix = team.identifier.lowercased()
            var candidates = ["\(bundleID).\(suffix)"]
            for _ in 0..<3 {
                candidates.append("\(bundleID).\(suffix)\(Int.random(in: 100...999))")
            }

            LogStore.shared.warn("Bundle ID \(bundleID) 已被占用，尝试加后缀重建")
            for candidate in candidates {
                do {
                    let appID = try await ensureAppID(bundleID: candidate, name: name, team: team, session: session)
                    LogStore.shared.info("改用 Bundle ID \(candidate)")
                    return (candidate, appID)
                } catch {
                    guard Self.isUnavailable(error) else { throw error }
                }
            }
            throw SLToolError.message("这个包名（\(bundleID)）已被其他账号占用，自动加后缀也失败了，换一个 IPA 试试")
        }
    }

    static func isUnavailable(_ error: Error) -> Bool {
        if let portalError = error as? DeveloperPortalError {
            switch portalError {
            case .bundleIdentifierUnavailable, .invalidBundleIdentifier:
                return true
            default:
                break
            }
        }
        let text = error.localizedDescription
        return text.contains("9401") || text.localizedCaseInsensitiveContains("is not available")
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