import Foundation
import SwiftUI
import SideSign
import ZIPFoundation

/// 安装流水线：解包 → 连接设备 → App ID → 描述文件 → 签名 → 打包 → 传输 → 安装。
@MainActor
final class InstallPipeline: ObservableObject {
    static let shared = InstallPipeline()

    @Published private(set) var step: InstallStep?
    @Published private(set) var completed: Set<InstallStep> = []
    @Published private(set) var detail: String = ""
    @Published private(set) var running = false
    @Published var errorText: String?

    private init() {}

    // MARK: - 对外入口

    func install(ipa sourceURL: URL, account: AccountState, pairing: PairingFile, settings: Settings) async throws -> InstalledApp {
        let cacheName = "\(UUID().uuidString).ipa"
        let cacheURL = AppPaths.ipaCache.appendingPathComponent(cacheName)
        try copyFile(from: sourceURL, to: cacheURL)
        do {
            return try await perform(ipaURL: cacheURL, cacheName: cacheName, account: account, pairing: pairing, settings: settings, previous: nil)
        } catch {
            try? FileManager.default.removeItem(at: cacheURL)
            throw error
        }
    }

    func refresh(app: InstalledApp, account: AccountState, pairing: PairingFile, settings: Settings) async throws -> InstalledApp {
        let cacheURL = AppPaths.ipaCache.appendingPathComponent(app.ipaFile)
        guard FileManager.default.fileExists(atPath: cacheURL.path) else {
            throw SLToolError.message("找不到缓存的 IPA，请重新选择文件安装")
        }
        return try await perform(ipaURL: cacheURL, cacheName: app.ipaFile, account: account, pairing: pairing, settings: settings, previous: app)
    }

    // MARK: - 主流程

    private func perform(ipaURL: URL,
                         cacheName: String,
                         account: AccountState,
                         pairing: PairingFile,
                         settings: Settings,
                         previous: InstalledApp?) async throws -> InstalledApp {
        running = true
        completed = []
        errorText = nil
        defer {
            running = false
            step = nil
        }

        let workspace = AppPaths.work.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        do {
            // 1. 解包
            advance(.unpack, "读取 IPA…")
            let unpacked = workspace.appendingPathComponent("unpacked", isDirectory: true)
            try FileManager.default.unzipItem(at: ipaURL, to: unpacked)
            let appURL = try findApp(in: unpacked)
            guard let bundle = AppBundle(fileURL: appURL) else {
                throw SLToolError.message("无法解析 IPA 中的应用")
            }
            let bundleID = bundle.bundleIdentifier
            detail = "\(bundle.name) \(bundle.version)"

            // 2. 设备
            advance(.prepare, "连接设备…")
            let udid = try await DeviceService.shared.connect(pairing: pairing, settings: settings)

            // 3. 证书（本地有就不联网）
            let certificate = try await CertificateService.shared.ensure(team: account.team, session: account.session)
            let keyStore = try CertificateService.shared.keyStore(from: certificate)

            // 4. 描述文件：能复用本机缓存就完全不联网
            var profiles: [ProvisioningProfile] = []
            var appIDIdentifier = previous?.appIDIdentifier ?? ""
            var reusedLocalProfile = false

            if let previous,
               let cached = Self.reusableProfiles(previous: previous,
                                                  bundle: bundle,
                                                  udid: udid,
                                                  certificateSerial: certificate.serial) {
                reusedLocalProfile = true
                profiles = cached
                advance(.appID, "复用已登记的 App ID")
                advance(.profile, "复用本地描述文件（不联网，共 \(cached.count) 份）")
                LogStore.shared.info("命中本地描述文件 \(cached.count) 份，本次刷新不联网")
            }

            if !reusedLocalProfile {
                _ = try await ProvisioningService.shared.ensureDevice(udid: udid, team: account.team, session: account.session)

                for target in [bundle] + Array(bundle.appExtensions) {
                    advance(.appID, "准备 \(target.bundleIdentifier)…")
                    let appID = try await ProvisioningService.shared.ensureAppID(bundleID: target.bundleIdentifier,
                                                                                 name: target.name,
                                                                                 team: account.team,
                                                                                 session: account.session)
                    if appIDIdentifier.isEmpty { appIDIdentifier = appID.identifier }

                    advance(.profile, "申请描述文件…")
                    let profile = try await ProvisioningService.shared.ensureProfile(appID: appID,
                                                                                    bundleID: target.bundleIdentifier,
                                                                                    certificateSerial: certificate.serial,
                                                                                    certificateID: certificate.portalID,
                                                                                    udid: udid,
                                                                                    team: account.team,
                                                                                    session: account.session)
                    profiles.append(profile)
                }
            }

            // 5. 签名
            advance(.sign, "签名 \(bundle.name)…")
            try await SigningService.shared.sign(appURL: appURL,
                                                 team: account.team,
                                                 keyStore: keyStore,
                                                 profiles: profiles)

            // 6. 重新打包
            advance(.package, "重新打包…")
            let signedIPA = workspace.appendingPathComponent("signed.ipa")
            if FileManager.default.fileExists(atPath: signedIPA.path) {
                try FileManager.default.removeItem(at: signedIPA)
            }
            try FileManager.default.zipItem(at: unpacked, to: signedIPA, shouldKeepParent: false)
            let data = try Data(contentsOf: signedIPA)

            // 7. 安装
            advance(.transfer, "传输到设备…")
            advance(.install, "安装中…")
            try await DeviceService.shared.install(ipaData: data, bundleID: bundleID)

            let icon = bundle.iconURL.flatMap { try? Data(contentsOf: $0) }
            let expiry = profiles.first?.expirationDate ?? Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date()

            return InstalledApp(bundleIdentifier: bundleID,
                                name: bundle.name,
                                version: bundle.version,
                                buildVersion: bundle.buildVersion,
                                icon: icon,
                                installedAt: Date(),
                                expiresAt: expiry,
                                ipaFile: cacheName,
                                profileUUID: profiles.first?.uuid.uuidString ?? "",
                                appIDIdentifier: appIDIdentifier,
                                profileData: profiles.first?.data,
                                extensionProfiles: extensionProfileMap(profiles))
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            errorText = text
            LogStore.shared.error("安装失败：\(text)")
            throw SLToolError.message(text)
        }
    }

    // MARK: - 工具

    private func extensionProfileMap(_ profiles: [ProvisioningProfile]) -> [String: Data]? {
        guard profiles.count > 1 else { return nil }
        var map: [String: Data] = [:]
        for profile in profiles.dropFirst() {
            map[profile.bundleIdentifier] = profile.data
        }
        return map.isEmpty ? nil : map
    }

    /// 主应用与全部扩展的描述文件都有效时才复用
    private static func reusableProfiles(previous: InstalledApp,
                                         bundle: AppBundle,
                                         udid: String,
                                         certificateSerial: String) -> [ProvisioningProfile]? {
        func valid(_ data: Data?) -> ProvisioningProfile? {
            guard let data, let profile = try? ProvisioningProfile(data: data) else { return nil }
            guard profile.expirationDate > Date().addingTimeInterval(3600) else { return nil }
            guard profile.deviceIDs.contains(udid) else { return nil }
            guard profile.certificates.contains(where: { $0.serialNumberHex == certificateSerial }) else { return nil }
            return profile
        }

        guard let main = valid(previous.profileData) else { return nil }
        var result = [main]

        for ext in bundle.appExtensions {
            guard let data = previous.extensionProfiles?[ext.bundleIdentifier],
                  let profile = valid(data) else { return nil }
            result.append(profile)
        }
        return result
    }

    private func advance(_ next: InstallStep, _ text: String) {
        if let step {
            completed.insert(step)
        }
        step = next
        detail = text
        LogStore.shared.info("[\(next.title)] \(text)")
    }

    private func findApp(in directory: URL) throws -> URL {
        let payload = directory.appendingPathComponent("Payload", isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: payload,
                                                                    includingPropertiesForKeys: nil,
                                                                    options: [.skipsHiddenFiles])) ?? []
        guard let app = contents.first(where: { $0.pathExtension == "app" }) else {
            throw SLToolError.message("IPA 结构不正确（缺少 Payload/*.app）")
        }
        return app
    }

    private func copyFile(from source: URL, to destination: URL) throws {
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
    }
}