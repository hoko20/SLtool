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
            return try await perform(ipaURL: cacheURL, cacheName: cacheName, account: account, pairing: pairing, settings: settings)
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
        return try await perform(ipaURL: cacheURL, cacheName: app.ipaFile, account: account, pairing: pairing, settings: settings)
    }

    // MARK: - 主流程

    private func perform(ipaURL: URL,
                         cacheName: String,
                         account: AccountState,
                         pairing: PairingFile,
                         settings: Settings) async throws -> InstalledApp {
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
            _ = try await ProvisioningService.shared.ensureDevice(udid: udid, team: account.team, session: account.session)

            // 3. 证书
            let certificate = try await CertificateService.shared.ensure(team: account.team, session: account.session)
            let keyStore = try CertificateService.shared.keyStore(from: certificate)

            // 4. App ID + 描述文件（主应用 + 扩展）
            var profiles: [ProvisioningProfile] = []
            var mainAppID: AppID?

            for target in [bundle] + Array(bundle.appExtensions) {
                advance(.appID, "准备 \(target.bundleIdentifier)…")
                let appID = try await ProvisioningService.shared.ensureAppID(bundleID: target.bundleIdentifier,
                                                                             name: target.name,
                                                                             team: account.team,
                                                                             session: account.session)
                if mainAppID == nil { mainAppID = appID }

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
                                appIDIdentifier: mainAppID?.identifier ?? "")
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            errorText = text
            LogStore.shared.error("安装失败：\(text)")
            throw SLToolError.message(text)
        }
    }

    // MARK: - 工具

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