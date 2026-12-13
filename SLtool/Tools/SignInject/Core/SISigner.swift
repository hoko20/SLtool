import Foundation
import ZIPFoundation
import SideSign

/// 签名注入流水线：解包 → 改配置 → 静态注入 dylib → 独立签名 → 打包 → 安装。
///
/// 签名身份默认来自工具自己导入的 P12 + 描述文件（AppBundleSigner 只需要
/// Team + KeyStore + ProvisioningProfile，全程不碰 SLtool 账号或 Apple 登录）。
/// 备用路径可改用 SLtool 自身账号重签（由 SISltoolFallback 提供）。
@MainActor
final class SISigner: ObservableObject {
    static let shared = SISigner()

    @Published private(set) var stage: SIStage = .unpack
    @Published private(set) var detail: String = ""
    @Published private(set) var running = false
    @Published var errorText: String?

    private var entryBusy = false
    private init() {}

    // MARK: - 对外入口

    /// 签名并打包（不安装）。返回产物 IPA。
    func sign(project: SIProject, workspace: SIWorkspace) async throws -> URL {
        try begin()
        defer { end() }
        do {
            return try await run(project: project, workspace: workspace)
        } catch {
            let text = Self.friendly(error)
            errorText = text
            workspace.updateProject({ $0.lastError = text }, id: project.id)
            throw SIError.message(text)
        }
    }

    /// 签名后安装到设备。复用 SLtool 的配对文件与本地隧道（只读）。
    func signAndInstall(project: SIProject, workspace: SIWorkspace) async throws {
        let ipa = try await sign(project: project, workspace: workspace)
        advance(.install, "准备设备通道…")

        guard let pairing = PairingService.shared.current else {
            throw SIError.message("还没有配对文件。请先在 SLtool 的「设置 → 配对」导入，签名注入只读取它，不会修改。")
        }
        let settings = (try? Store.shared.read(Settings.self, from: "settings")) ?? Settings()

        // 隧道预检：原生安装链路要求本机回环隧道已就绪
        if !(await SLNativeInstaller.probeTunnel()) {
            throw SIError.message("本地回环隧道未就绪。请打开 LocalDevVPN 并保持连接后重试。")
        }

        advance(.install, "连接设备…")
        _ = try await DeviceService.shared.connect(pairing: pairing, settings: settings)
        let data = try await Task.detached(priority: .userInitiated) {
            try Data(contentsOf: ipa)
        }.value
        advance(.install, "安装中…")
        try await DeviceService.shared.install(ipaData: data, bundleID: project.effectiveBundleID)
        LogStore.shared.info("[SignInject] 安装完成 \(project.effectiveBundleID)")
    }

    // MARK: - 主流程

    private func run(project: SIProject, workspace: SIWorkspace) async throws -> URL {
        let fm = FileManager.default
        guard workspace.sourceExists(project) else {
            throw SIError.message("源 IPA 已丢失（可能清理过缓存），请重新导入")
        }

        let work = SIPaths.work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. 解包
        advance(.unpack, "解包 IPA…")
        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        try await Task.detached(priority: .userInitiated) {
            try fm.unzipItem(at: SIPaths.sourceIPA(project.id), to: unpacked)
        }.value
        guard let appURL = await Self.findApp(in: unpacked) else {
            throw SIError.message("IPA 结构不正确（缺少 Payload/*.app）")
        }

        // 2. 改配置
        advance(.configure, "改写应用配置…")
        try Self.applyConfiguration(project, appURL: appURL)

        if project.removeExtensions {
            try Self.stripExtensions(in: appURL)
        }

        // 3. 注入 dylib
        let activeDylibs = project.dylibs.filter { $0.enabled && workspace.dylibExists($0) }
        if project.useLoadControl {
            // LoadControl：只把 SILoader 注入主程序 Mach-O，插件放进 Frameworks 由 Loader 运行时加载。
            advance(.inject, "装配 LoadControl（\(activeDylibs.count) 个插件）…")
            try await Self.installLoadControl(project, dylibs: activeDylibs, appURL: appURL)
        } else if !activeDylibs.isEmpty {
            advance(.inject, "注入 \(activeDylibs.count) 个 dylib…")
            try await Self.inject(activeDylibs, appURL: appURL)
        }

        // 4. 签名
        advance(.sign, "正在签名…")
        switch project.signingSource {
        case .imported:
            try await signWithImported(project: project, workspace: workspace, appURL: appURL)
        case .sltool:
            try await SISltoolFallback.sign(appURL: appURL, project: project)
        }

        // 4.5 备用：签名完成后再用 SLtool 自身证书重签一次
        if workspace.index.useSLtoolResign, project.signingSource != .sltool {
            advance(.sign, "备用：用 SLtool 自身证书重签…")
            try await SISltoolFallback.sign(appURL: appURL, project: project)
        }

        // 5. 打包
        advance(.package, "打包 IPA…")
        let output = SIPaths.signedIPA(project.id)
        if fm.fileExists(atPath: output.path) { try fm.removeItem(at: output) }
        try await Task.detached(priority: .userInitiated) {
            try fm.zipItem(at: unpacked, to: output, shouldKeepParent: false)
        }.value
        guard (try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 > 0 else {
            throw SIError.message("打包结果为空，请重试")
        }

        workspace.updateProject({ p in
            p.lastOutputIPA = "signed.ipa"
            p.lastSignedAt = Date()
            p.lastError = nil
        }, id: project.id)
        LogStore.shared.info("[SignInject] 签名完成 \(project.effectiveName)")
        return output
    }

    // MARK: - 独立证书签名

    private func signWithImported(project: SIProject, workspace: SIWorkspace, appURL: URL) async throws {
        let cert: SICertificate
        if let id = project.certificateID,
           let selected = workspace.index.certificates.first(where: { $0.id == id }) {
            cert = selected
        } else {
            guard let first = workspace.index.certificates.first else {
                throw SIError.message("证书库是空的。请先在「证书」页导入带私钥的 .p12。")
            }
            cert = first
        }
        guard !cert.isExpired else {
            throw SIError.message("证书 \(cert.subject) 已于 \(SICertificate.dateText(cert.expiry)) 过期，请导入当前有效的证书")
        }

        let p12 = try await Task.detached(priority: .userInitiated) {
            try Data(contentsOf: SIPaths.p12(cert.p12File))
        }.value
        let keyStore = try await Task.detached(priority: .userInitiated) {
            try KeyStore(p12Data: p12, password: cert.password)
        }.value

        let profileRecord: SIProfile
        if let id = project.profileID,
           let selected = workspace.index.profiles.first(where: { $0.id == id }) {
            profileRecord = selected
        } else {
            let matches = workspace.index.profiles.filter {
                !$0.isExpired && $0.matches(bundleID: project.effectiveBundleID)
            }
            guard let first = matches.first else {
                throw SIError.message("没有匹配 \(project.effectiveBundleID) 的有效描述文件。请在「证书」页导入对应的 mobileprovision。")
            }
            profileRecord = first
        }

        let profileData = try await Task.detached(priority: .userInitiated) {
            try Data(contentsOf: SIPaths.profile(profileRecord.file))
        }.value
        let profile = try await Task.detached(priority: .userInitiated) {
            try ProvisioningProfile(data: profileData)
        }.value

        // 签名器只用 team.identifier 生成 entitlements 前缀（application-identifier /
        // com.apple.developer.team-identifier），type 不参与签名，取 organization 即可。
        let team = Team(identifier: cert.teamID, name: cert.teamName, type: .organization, account: nil)
        let signer = AppBundleSigner(team: team, keyStore: keyStore)
        try await signer.signApp(at: appURL, provisioningProfiles: [profile])
        LogStore.shared.info("[SignInject] 使用导入证书 \(cert.serial) 签名")
    }

    // MARK: - 配置改写

    private static func applyConfiguration(_ project: SIProject, appURL: URL) throws {
        let plistURL = appURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              var info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            throw SIError.message("无法读取 Info.plist")
        }
        if !project.effectiveBundleID.isEmpty {
            info["CFBundleIdentifier"] = project.effectiveBundleID
        }
        if !project.displayName.isEmpty {
            info["CFBundleDisplayName"] = project.displayName
        }
        if !project.version.isEmpty {
            info["CFBundleShortVersionString"] = project.version
        }
        if !project.build.isEmpty {
            info["CFBundleVersion"] = project.build
        }
        let out = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try out.write(to: plistURL, options: .atomic)

        // 主程序改名后，扩展标识要保持「主 id + 后缀」前缀关系，否则 installd 拒绝。
        if !project.effectiveBundleID.isEmpty {
            alignExtensions(in: appURL, hostID: project.effectiveBundleID)
        }
    }

    private static func alignExtensions(in appURL: URL, hostID: String) {
        let fm = FileManager.default
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) else { return }
        for appex in entries where appex.pathExtension.lowercased() == "appex" {
            let plistURL = appex.appendingPathComponent("Info.plist")
            guard let d = try? Data(contentsOf: plistURL),
                  var info = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] else { continue }
            let suffix = appex.deletingPathExtension().lastPathComponent
            info["CFBundleIdentifier"] = "\(hostID).\(suffix)"
            if let out = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
                try? out.write(to: plistURL, options: .atomic)
            }
        }
    }

    private static func stripExtensions(in appURL: URL) throws {
        let fm = FileManager.default
        let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) else { return }
        for item in items where item.pathExtension.lowercased() == "appex" {
            try? fm.removeItem(at: item)
        }
    }

    // MARK: - 静态注入

    private static func inject(_ dylibs: [SIDylibRef], appURL: URL) async throws {
        let fm = FileManager.default
        let frameworks = appURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)

        // 先把所有 dylib 复制进 Frameworks（主程序与扩展共用这一份）
        for ref in dylibs {
            let src = SIPaths.dylib(ref.fileName)
            let dst = frameworks.appendingPathComponent(ref.fileName)
            try await Task.detached(priority: .userInitiated) {
                if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                try fm.copyItem(at: src, to: dst)
            }.value
        }

        // 收集目标 Mach-O：主程序 +（按需）扩展的可执行文件
        var targets: [(url: URL, loadPath: String)] = []
        if let exec = Self.mainExecutable(appURL: appURL) {
            let mains = dylibs.filter { $0.target == .main || $0.target == .all }
            for ref in mains { targets.append((exec, ref.loadPath)) }
        }
        let needsExt = dylibs.contains { $0.target == .extensions || $0.target == .all }
        if needsExt {
            let plugins = appURL.appendingPathComponent("PlugIns", isDirectory: true)
            if let exts = try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) {
                for appex in exts where appex.pathExtension.lowercased() == "appex" {
                    guard let exec = Self.mainExecutable(appURL: appex) else { continue }
                    for ref in dylibs where ref.target == .extensions || ref.target == .all {
                        // appex 的 @executable_path 是 .app/PlugIns/x.appex/，
                        // 回两级到 .app/ 再进 Frameworks。
                        let path = "@executable_path/../../Frameworks/\(ref.fileName)"
                        targets.append((exec, path))
                    }
                }
            }
        }

        // 每个 (目标, dylib) 组合调用 C 注入器。注入是原地写，只改 load commands。
        try await Task.detached(priority: .userInitiated) {
            var errBuf = [CChar](repeating: 0, count: 512)
            for (url, loadPath) in targets {
                errBuf = [CChar](repeating: 0, count: 512)
                let rc = url.path.withCString { p in
                    loadPath.withCString { lp in
                        si_inject_dylib(p, lp, 0, &errBuf, Int32(errBuf.count))
                    }
                }
                if rc < 0 {
                    let msg = String(cString: errBuf)
                    throw SIError.message("注入 \(URL(fileURLWithPath: loadPath).lastPathComponent) 到 \(url.lastPathComponent) 失败：\(msg.isEmpty ? "代码 \(rc)" : msg)")
                }
            }
        }.value
    }

    // MARK: - LoadControl 装配

    /// 复制 loader + 插件进 Frameworks，写运行时配置，只把 loader 注入主程序 Mach-O。
    private static func installLoadControl(_ project: SIProject,
                                           dylibs: [SIDylibRef],
                                           appURL: URL) async throws {
        guard let loader = SIPaths.bundledLoader,
              FileManager.default.fileExists(atPath: loader.path) else {
            throw SIError.message("当前安装包不含 LoadControl loader。请用带 loader 的最新版签名注入工具重新签名，或关闭 LoadControl 用经典注入。")
        }

        let fm = FileManager.default
        let frameworks = appURL.appendingPathComponent("Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)

        // 1. loader 本体
        let loaderDst = frameworks.appendingPathComponent("SILoader.dylib")
        if fm.fileExists(atPath: loaderDst.path) { try fm.removeItem(at: loaderDst) }
        try fm.copyItem(at: loader, to: loaderDst)

        // 2. 插件（按 order 排序写配置）
        let ordered = dylibs.sorted { $0.order < $1.order }
        for ref in ordered {
            let src = SIPaths.dylib(ref.fileName)
            let dst = frameworks.appendingPathComponent(ref.fileName)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: src, to: dst)
        }

        // 3. 运行时配置
        var config = SILoaderConfig()
        config.crashSelfHeal = project.crashSelfHeal
        config.plugins = ordered.map {
            SILoaderPlugin(fileName: $0.fileName,
                           enabled: $0.enabled,
                           order: $0.order,
                           target: $0.target.rawValue,
                           autoDisabled: false)
        }
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(config)) ?? Data("{\"plugins\":[]}".utf8)
        try data.write(to: appURL.appendingPathComponent("SILoaderConfig.json"), options: .atomic)

        // 4. 只注入 loader 到主程序
        guard let exec = mainExecutable(appURL: appURL) else {
            throw SIError.message("找不到主程序可执行文件，无法装配 LoadControl")
        }
        try await Task.detached(priority: .userInitiated) {
            var errBuf = [CChar](repeating: 0, count: 512)
            let rc = "@executable_path/Frameworks/SILoader.dylib".withCString { lp in
                exec.path.withCString { p in
                    si_inject_dylib(p, lp, 0, &errBuf, Int32(errBuf.count))
                }
            }
            if rc < 0 {
                let msg = String(cString: errBuf)
                throw SIError.message("注入 LoadControl loader 失败：\(msg.isEmpty ? "代码 \(rc)" : msg)")
            }
        }.value
    }

    private static func mainExecutable(appURL: URL) -> URL? {
        guard let infoData = try? Data(contentsOf: appURL.appendingPathComponent("Info.plist")),
              let info = (try? PropertyListSerialization.propertyList(from: infoData, format: nil)) as? [String: Any],
              let name = info["CFBundleExecutable"] as? String, !name.isEmpty else { return nil }
        let url = appURL.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static func findApp(in directory: URL) async -> URL? {
        let payload = directory.appendingPathComponent("Payload", isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: payload,
                                                                     includingPropertiesForKeys: nil,
                                                                     options: [.skipsHiddenFiles])) ?? []
        return contents.first { $0.pathExtension.lowercased() == "app" }
    }

    // MARK: - 工具

    private func begin() throws {
        guard !entryBusy else { throw SIError.message("已有签名任务在进行，请等它结束") }
        entryBusy = true
        running = true
        errorText = nil
    }

    private func end() {
        entryBusy = false
        running = false
        stage = .unpack
        detail = ""
    }

    private func advance(_ next: SIStage, _ text: String) {
        stage = next
        detail = text
        LogStore.shared.info("[SignInject][\(next.title)] \(text)")
    }

    static func friendly(_ error: Error) -> String {
        if let e = error as? LocalizedError, let desc = e.errorDescription { return desc }
        return error.localizedDescription
    }
}
