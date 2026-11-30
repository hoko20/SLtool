import Foundation
import SwiftUI

/// 容器里的一个应用（已解包到 App 私有目录）
struct ContainerApp: Codable, Identifiable, Hashable {
    var bundleIdentifier: String
    var name: String
    var version: String
    var buildVersion: String
    var executable: String
    var folder: String
    var icon: Data?
    var sizeBytes: Int64
    var importedAt: Date

    var id: String { bundleIdentifier }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

/// 容器应用库：负责导入、归档、删除。
/// 运行 guest 应用需要 LiveContainer 运行时，第二阶段接入。
@MainActor
final class ContainerManager: ObservableObject {
    static let shared = ContainerManager()

    @Published private(set) var apps: [ContainerApp] = []
    @Published private(set) var importing = false

    private let store = Store.shared
    private let storeKey = "container.apps"

    var root: URL { AppPaths.container }

    private init() {
        apps = store.read([ContainerApp].self, from: storeKey) ?? []
    }

    var totalSizeText: String {
        ByteCountFormatter.string(fromByteCount: apps.reduce(0) { $0 + $1.sizeBytes }, countStyle: .file)
    }

    @discardableResult
    func importApp(from url: URL) async throws -> ContainerApp {
        importing = true
        defer { importing = false }

        let root = self.root

        // 解包、移动、统计体积都比较重，放到后台线程，避免界面卡住
        let record = try await Task.detached(priority: .userInitiated) {
            try ContainerManager.extract(from: url, root: root)
        }.value

        apps.removeAll { $0.bundleIdentifier == record.bundleIdentifier }
        apps.insert(record, at: 0)
        save()
        LogStore.shared.info("容器导入：\(record.name) \(record.version)")
        return record
    }

    private nonisolated static func extract(from url: URL, root: URL) throws -> ContainerApp {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        // 解到 Application Support 下的临时目录：和最终位置同一分区，后面 move 只是改名，不产生拷贝
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        let started = Date()
        try FileManager.default.unzipItem(at: url, to: staging)
        let unzipMS = Int(Date().timeIntervalSince(started) * 1000)

        let payload = staging.appendingPathComponent("Payload")
        let contents = (try? FileManager.default.contentsOfDirectory(at: payload,
                                                                    includingPropertiesForKeys: nil,
                                                                    options: [.skipsHiddenFiles])) ?? []
        guard let appURL = contents.first(where: { $0.pathExtension == "app" }) else {
            throw SLToolError.message("IPA 结构不正确（缺少 Payload/*.app）")
        }
        guard let info = Bundle(url: appURL)?.infoDictionary,
              let bundleID = info["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            throw SLToolError.message("读不到应用信息（Info.plist）")
        }

        let name = (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        let version = info["CFBundleShortVersionString"] as? String ?? "—"
        let build = info["CFBundleVersion"] as? String ?? "—"
        let executable = info["CFBundleExecutable"] as? String ?? ""

        let folder = safeFolderName(bundleID)
        let destination = root.appendingPathComponent(folder, isDirectory: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let storedApp = destination.appendingPathComponent(appURL.lastPathComponent)
        try FileManager.default.moveItem(at: appURL, to: storedApp)

        let size = AppPaths.sizeOfDirectory(destination)
        let totalMS = Int(Date().timeIntervalSince(started) * 1000)
        LogStore.shared.info("容器解包完成：\(unzipMS) ms，统计体积 \(totalMS - unzipMS) ms，共 \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))")

        return ContainerApp(bundleIdentifier: bundleID,
                            name: name,
                            version: version,
                            buildVersion: build,
                            executable: executable,
                            folder: folder,
                            icon: readIcon(appURL: storedApp, info: info),
                            sizeBytes: size,
                            importedAt: Date())
    }

    func remove(_ app: ContainerApp) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(app.folder, isDirectory: true))
        apps.removeAll { $0.bundleIdentifier == app.bundleIdentifier }
        save()
        LogStore.shared.info("容器移除：\(app.name)")
    }

    /// 清空容器（缓存管理页「容器应用副本」使用）
    func removeAll() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        apps.removeAll()
        save()
        LogStore.shared.info("容器副本已全部清理")
    }

    func appBundleURL(for app: ContainerApp) -> URL? {
        let dir = root.appendingPathComponent(app.folder, isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return contents.first { $0.pathExtension == "app" }
    }

    /// 把容器里的应用交给 LiveContainer 运行时启动。
    /// 顺序与 LiveContainer 完全一致：dylibify → 用证书重签 → dlopen 进 guest。
    /// 少了重签这一步 dyld 会拒绝加载（签名已被 patch 改坏）。
    /// 成功时进程会被重启并直接进 guest，因此本方法正常返回即是失败。
    func launch(_ app: ContainerApp) async throws {
        guard let bundle = appBundleURL(for: app) else {
            throw SLToolError.message("找不到 \(app.name) 的应用包，请重新导入")
        }
        guard let record = CertificateService.shared.stored(), !record.isExpired else {
            throw SLToolError.message("还没有可用的签名证书，请先在「账号」里登录并刷新证书")
        }
        guard let account = AppModel.shared.account else {
            throw SLToolError.notSignedIn
        }

        // 1. JITLess 密码：guest 进程里 LC 靠它判断能否以 JITLess 模式加载
        try SLContainerRuntime.setCertificatePassword(record.password)

        // 2. 目录契约 + dylibify（幂等，已转换过就不再动 Mach-O）
        _ = try SLContainerRuntime.prepareGuest(atPath: bundle.path, bundleID: app.bundleIdentifier)

        // 3. 重签：patch 改坏了原签名，必须用宿主同一张证书重新签
        let hostProfile = AppModel.shared.installed.first(where: { $0.isCurrentApp })?.profileData
        try await ContainerSigner.ensureSigned(bundleURL: bundle,
                                               account: account,
                                               fallbackProfile: hostProfile)

        guard SLContainerRuntime.isGuestSignatureValid(bundle.path) else {
            throw SLToolError.message("容器应用重签后签名仍无效，请删除后重新导入该 IPA")
        }

        // 4. 启动（内部会再准备一次目录，已 patch 的包不会重复改写）
        try SLContainerRuntime.launchGuest(atPath: bundle.path, bundleID: app.bundleIdentifier)
        LogStore.shared.info("容器启动：\(app.name)")
    }

    /// guest 上次启动失败时写入的错误，宿主界面下次起来后取出来展示
    func consumeLaunchError() -> String? {
        guard let message = SLContainerRuntime.guestLaunchError() else { return nil }
        SLContainerRuntime.clearGuestLaunchState()
        return message
    }

    private func save() {
        store.write(apps, to: storeKey)
    }

    private nonisolated static func safeFolderName(_ bundleID: String) -> String {
        bundleID.replacingOccurrences(of: "/", with: "_")
    }

    private nonisolated static func readIcon(appURL: URL, info: [String: Any]) -> Data? {
        var names: [String] = []
        if let icons = info["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            names = files
        }
        if let files = info["CFBundleIconFiles"] as? [String] {
            names.append(contentsOf: files)
        }
        names.append("AppIcon60x60@2x")

        for name in names.reversed() {
            let candidates = ["\(name).png", "\(name)@2x.png", "\(name)@3x.png"]
            for candidate in candidates {
                let url = appURL.appendingPathComponent(candidate)
                if let data = try? Data(contentsOf: url) { return data }
            }
        }

        // 兜底：随便找一张 AppIcon 开头的 png
        let files = (try? FileManager.default.contentsOfDirectory(at: appURL, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension.lowercased() == "png" && file.lastPathComponent.hasPrefix("AppIcon") {
            if let data = try? Data(contentsOf: file) { return data }
        }
        return nil
    }
}