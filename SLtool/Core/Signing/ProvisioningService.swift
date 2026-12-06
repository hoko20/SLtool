import Foundation
import SideSign

/// App ID / 设备 / 描述文件的准备。
final class ProvisioningService {
    static let shared = ProvisioningService()

    private let portal = DeveloperPortal()

    func fetchAppIDs(team: Team, session: Session) async throws -> [AppID] {
        try await portal.fetchAppIDs(for: team, session: session)
    }

    func deleteAppID(_ appID: AppID, team: Team, session: Session) async throws {
        _ = try await portal.deleteAppID(appID, for: team, session: session)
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

    /// 确保团队里存在 App Group 并关联到 appID，返回 group 标识。
    ///
    /// 为什么必须做：多任务依赖 LiveProcess.appex，而 appex 与主 app 之间只有
    /// App Group 这一条共享通道（XPC 服务名、配置投递、guest 容器路径都走它）。
    /// entitlements 里的 group 必须**先关联到 App ID**，生成的 profile 才会带上
    /// `com.apple.security.application-groups`；否则签名后的宿主 / appex 拿不到这条权限，
    /// appex 里 `containerURLForSecurityApplicationGroupIdentifier` 返回 nil，
    /// 直接报 "Missing app group" 起不来。
    ///
    /// 免费账号的 group 标识必须以 `group.<TeamID>.` 开头，Portal 才会接受。
    @discardableResult
    func ensureAppGroup(appID: AppID, team: Team, session: Session) async throws -> String {
        let groupID = "group.\(team.identifier).com.hoko20.SLtool"
        let groups = (try? await portal.fetchAppGroups(for: team, session: session)) ?? []
        let group: AppGroup
        if let existing = groups.first(where: { $0.identifier == groupID }) {
            group = existing
        } else {
            LogStore.shared.info("创建 App Group \(groupID)")
            group = try await portal.addAppGroup(name: "SLtool",
                                                 groupIdentifier: groupID,
                                                 team: team,
                                                 session: session)
        }
        _ = try? await portal.assignAppGroups([group], to: appID, team: team, session: session)
        return groupID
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

    /// 门户侧证书 ID 为空时按序列号回查
    private func resolveCertificateID(serial: String,
                                      provided: String,
                                      team: Team,
                                      session: Session) async throws -> String {
        if !provided.isEmpty { return provided }
        let certificates = (try? await portal.fetchCertificates(for: team, session: session)) ?? []
        if let match = certificates.first(where: { $0.serialNumberHex == serial }),
           let id = match.identifier, !id.isEmpty {
            return id
        }
        throw SLToolError.message("找不到当前证书的门户 ID，请到「设置 → 签名证书」重新创建证书")
    }

    /// 免费账号每年只能注册有限设备，注册后要确认真的存在。
    /// 这是设备注册的唯一入口：描述文件申请内部会调用，流水线不再重复请求。
    func ensureDevice(udid: String, team: Team, session: Session) async throws -> String {
        // 这三个请求都不能用 `try? ... ?? []`：拉不到列表会被当成"设备不在团队里"，
        // 接着报"名额可能已满"，把网络故障说成账号满额，排查方向完全跑偏。
        var devices: [Device]
        do {
            devices = try await portal.fetchDevices(for: team, session: session)
        } catch {
            throw SLToolError.message("读取设备列表失败：\(error.localizedDescription)")
        }
        // UDID 只比较大小写会漏判：门户常以小写保存，本机给的是大写。
        // Gnoix 也用 caseInsensitiveCompare，避免把已注册设备再注册一遍。
        if devices.contains(where: { $0.identifier.caseInsensitiveCompare(udid) == .orderedSame }) {
            return udid
        }

        LogStore.shared.info("设备未在团队中，尝试注册 \(udid)")
        do {
            _ = try await portal.registerDevice(name: "SLtool Device",
                                                identifier: udid,
                                                type: .iPhone,
                                                team: team,
                                                session: session)
        } catch {
            throw SLToolError.message("注册设备失败：\(error.localizedDescription)")
        }

        do {
            devices = try await portal.fetchDevices(for: team, session: session)
        } catch {
            throw SLToolError.message("设备已提交注册，但回读列表失败：\(error.localizedDescription)。请稍后重试")
        }
        guard devices.contains(where: { $0.identifier.caseInsensitiveCompare(udid) == .orderedSame }) else {
            throw SLToolError.message("设备注册后仍未出现在列表里：这个账号的设备名额可能已满（免费账号每年 10 台），换账号或删掉旧设备后重试")
        }
        return udid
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
        // 只认 Apple 明确返回的 9401 错误码。
        // 以前还匹配 "is not available" —— Apple 的 503 / 维护提示里同样有这串字，
        // 一次服务端抖动就会被当成"包名被占用"，进而给用户改包名、白烧一个 App ID。
        return error.localizedDescription.contains("9401")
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
            let hasCert = profile.certificates.contains {
                $0.serialNumberHex.caseInsensitiveCompare(certificateSerial) == .orderedSame
            }
            // UDID 大小写可能不同（门户常存小写），必须忽略大小写比较，
            // 否则会误删一份本来可用的描述文件。
            let hasDevice = profile.deviceIDs.contains {
                $0.caseInsensitiveCompare(udid) == .orderedSame
            }
            if hasCert && hasDevice && profile.expirationDate > Date() {
                LogStore.shared.info("复用描述文件 \(profile.name)")
                return profile
            }
            LogStore.shared.info("删除不匹配的描述文件 \(profile.name)")
            _ = try? await portal.deleteProvisioningProfile(profileID: profileID, team: team, session: session)
        }

        // 与 SideStore 一致：让 Apple 按团队现有的证书/设备自动生成，不手传 ID
        LogStore.shared.info("向 Apple 申请描述文件（团队级）…")
        do {
            let profile = try await portal.downloadProvisioningProfile(for: appID,
                                                                       isTeamProfile: true,
                                                                       type: .iOS,
                                                                       team: team,
                                                                       session: session)
            let containsOurCert = profile.certificates.contains { $0.serialNumberHex.lowercased() == certificateSerial.lowercased() }
            let containsOurDevice = profile.deviceIDs.contains(udid)
            if containsOurCert && containsOurDevice {
                return profile
            }
            LogStore.shared.warn("团队级描述文件不含本地证书或设备，改为按证书显式创建")
        } catch {
            LogStore.shared.warn("团队级申请失败，回退手动创建：\(error.localizedDescription)")
        }

        let resolvedCertID = try await resolveCertificateID(serial: certificateSerial,
                                                            provided: certificateID,
                                                            team: team,
                                                            session: session)
        let resolvedDeviceID = try await ensureDevice(udid: udid, team: team, session: session)

        LogStore.shared.info("手动创建描述文件…")
        return try await portal.createProvisioningProfile(name: "SLtool \(bundleID)",
                                                          appID: appID,
                                                          certificateIDs: [resolvedCertID],
                                                          deviceIDs: [resolvedDeviceID],
                                                          type: .iOS,
                                                          team: team,
                                                          session: session)
    }

    /// 强制换一份**新的**描述文件，用于「只续签描述文件、不重装应用」。
    ///
    /// `ensureProfile` 会复用未过期的旧文件，这样到期时间不会往后推 ——
    /// 对续签来说等于没续。这里直接让 Apple 重新签发一份（免费账号 7 天），
    /// 再尽力清理同 Bundle ID 的旧文件。
    ///
    /// 先创建、后删除：如果创建失败，设备上原有的描述文件不受影响，
    /// 不会出现「旧的删了、新的没拿到」导致应用打不开的窗口。
    func renewProfile(appID: AppID,
                      bundleID: String,
                      certificateSerial: String,
                      certificateID: String,
                      udid: String,
                      team: Team,
                      session: Session) async throws -> ProvisioningProfile {
        let listed = (try? await portal.listProvisioningProfiles(for: team, session: session)) ?? []
        let old = listed.filter { $0.bundleIdentifier == bundleID }

        /// 成功后清理旧文件。`old` 是申请前拉的列表，不含刚签发的这份。
        func cleanupOldProfiles() async {
            for item in old {
                guard let profileID = item.identifier else { continue }
                _ = try? await portal.deleteProvisioningProfile(profileID: profileID,
                                                                team: team,
                                                                session: session)
            }
        }

        // 与 Gnoix 一致：先把当前真机注册到开发者中心，团队级申请才会把它带进白名单。
        // ensureDevice 内部会按 UDID 查设备，缺了就注册后再查一次。
        let resolvedDeviceID = try await ensureDevice(udid: udid, team: team, session: session)

        // 团队级申请：让 Apple 按团队现有的证书/设备自动生成，不手传 device ID。
        // 手传会撞上 35 号错误（There are no current IOS devices on this team
        // matching the provided device IDs），因为设备列表标识未必和本地 UDID 一致。
        LogStore.shared.info("重新签发描述文件 \(bundleID)…")
        do {
            let profile = try await portal.downloadProvisioningProfile(for: appID,
                                                                       isTeamProfile: true,
                                                                       type: .iOS,
                                                                       team: team,
                                                                       session: session)
            let hasCert = profile.certificates.contains {
                $0.serialNumberHex.lowercased() == certificateSerial.lowercased()
            }
            // UDID 大小写可能不同，Gnoix 也是 caseInsensitiveCompare。
            let hasDevice = profile.deviceIDs.contains {
                $0.caseInsensitiveCompare(resolvedDeviceID) == .orderedSame
            }
            if hasCert && hasDevice && profile.expirationDate > Date() {
                await cleanupOldProfiles()
                return profile
            }
            LogStore.shared.warn("团队级描述文件不含本地证书或设备，改为按证书显式创建")
        } catch {
            LogStore.shared.warn("团队级申请失败，回退显式创建：\(error.localizedDescription)")
        }

        // 回退路径：显式指定证书/设备，只作为团队级申请失败后的兜底。
        let resolvedCertID = try await resolveCertificateID(serial: certificateSerial,
                                                            provided: certificateID,
                                                            team: team,
                                                            session: session)
        LogStore.shared.info("手动创建描述文件…")
        let profile = try await portal.createProvisioningProfile(name: "SLtool \(bundleID)",
                                                                 appID: appID,
                                                                 certificateIDs: [resolvedCertID],
                                                                 deviceIDs: [resolvedDeviceID],
                                                                 type: .iOS,
                                                                 team: team,
                                                                 session: session)
        await cleanupOldProfiles()
        return profile
    }
}