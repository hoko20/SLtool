import Foundation
import SwiftUI
import UIKit
import SideSign

/// 全局状态：账号、已装应用、设置。
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var account: AccountState?
    @Published var installed: [InstalledApp] = []
    @Published var settings = Settings()
    @Published var banner: String?

    private let store = Store.shared
    private let pipeline = InstallPipeline.shared
    private let device = DeviceService.shared

    private init() {
        load()
    }

    var signedIn: Bool { account != nil }
    var pairing: PairingFile? { PairingService.shared.current }
    var deviceState: DeviceService.State { device.state }
    var deviceUDID: String? { device.udid }
    var isBusy: Bool { pipeline.running }

    var expiringCount: Int { installed.filter(\.isExpiringSoon).count }

    func load() {
        account = store.read(AccountState.self, from: "account")
        installed = store.read([InstalledApp].self, from: "apps") ?? []
        settings = store.read(Settings.self, from: "settings") ?? Settings()
        _ = AppPaths.prepare()
    }

    func saveSettings() {
        persist()
    }

    private func persist() {
        if let account { store.write(account, to: "account") }
        store.write(installed, to: "apps")
        store.write(settings, to: "settings")
    }

    // MARK: - 账号

    func signIn(appleID: String,
                password: String,
                verification: DeveloperPortal.VerificationHandler?) async throws {
        let (account, session) = try await AuthService.shared.signIn(appleID: appleID,
                                                                    password: password,
                                                                    anisetteServer: settings.anisetteServer,
                                                                    verification: verification)
        let teams = try await AuthService.shared.teams(for: account, session: session)
        guard let team = AuthService.preferredTeam(from: teams) else {
            throw SLToolError.noTeam
        }
        self.account = AccountState(account: account, session: session, team: team, teams: teams)
        persist()
        LogStore.shared.info("当前团队：\(team.name)")
    }

    func switchTeam(_ team: Team) {
        guard var current = account else { return }
        current.team = team
        account = current
        persist()
    }

    func signOut() {
        account = nil
        store.remove("account")
        CertificateService.shared.clearCache()
        device.reset()
        LogStore.shared.info("已退出登录")
    }

    // MARK: - 设备

    @discardableResult
    func connectDevice() async -> String? {
        guard let pairing else {
            banner = "请先导入配对文件"
            return nil
        }
        do {
            return try await device.connect(pairing: pairing, settings: settings)
        } catch {
            banner = error.localizedDescription
            return nil
        }
    }

    // MARK: - 安装 / 刷新

    func install(ipa url: URL) async throws {
        guard let account else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }

        let record = try await pipeline.install(ipa: url, account: account, pairing: pairing, settings: settings)
        upsert(record)
        banner = "\(record.name) 安装完成"
    }

    func refresh(app: InstalledApp) async throws {
        guard let account else { throw SLToolError.notSignedIn }
        guard let pairing else { throw SLToolError.pairingMissing }

        let updated = try await pipeline.refresh(app: app, account: account, pairing: pairing, settings: settings)
        upsert(updated)
        banner = "\(updated.name) 已刷新"
    }

    func refreshAll() async {
        guard signedIn else {
            banner = "请先登录 Apple ID"
            return
        }
        for app in installed {
            do {
                try await refresh(app: app)
            } catch {
                banner = "\(app.name) 刷新失败：\(error.localizedDescription)"
            }
        }
    }

    func delete(app: InstalledApp) async {
        do {
            if device.isReady {
                try await device.remove(bundleID: app.bundleIdentifier)
            }
        } catch {
            LogStore.shared.warn("卸载失败：\(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: AppPaths.ipaCache.appendingPathComponent(app.ipaFile))
        installed.removeAll { $0.bundleIdentifier == app.bundleIdentifier }
        persist()
        banner = "\(app.name) 已移除"
    }

    func openApp(_ app: InstalledApp) {
        guard let url = URL(string: "\(app.bundleIdentifier)://") else { return }
        UIApplication.shared.open(url, options: [:]) { ok in
            if !ok {
                Task { @MainActor in self.banner = "该应用没有可用的打开方式" }
            }
        }
    }

    private func upsert(_ record: InstalledApp) {
        if let index = installed.firstIndex(where: { $0.bundleIdentifier == record.bundleIdentifier }) {
            installed[index] = record
        } else {
            installed.append(record)
        }
        installed.sort { $0.installedAt > $1.installedAt }
        persist()
    }

    // MARK: - 维护

    func clearCache() {
        try? FileManager.default.removeItem(at: AppPaths.ipaCache)
        _ = AppPaths.prepare()
        installed.removeAll()
        persist()
        banner = "缓存已清理"
    }

    var cacheSizeText: String {
        let bytes = AppPaths.sizeOfDirectory(AppPaths.ipaCache)
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}