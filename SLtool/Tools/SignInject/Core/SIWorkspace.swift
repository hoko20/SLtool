import Foundation
import ZIPFoundation
import SideSign

/// 签名注入工具的工作区：索引持久化 + IPA/dylib/证书/描述文件的导入与 CRUD。
/// 完全独立于 SLtool 的 AppModel / 账号 / 证书库，只碰 SIPaths 下的目录。
@MainActor
final class SIWorkspace: ObservableObject {
    static let shared = SIWorkspace()

    @Published private(set) var index = SIWorkspaceIndex()
    @Published var errorText: String?

    private init() {
        load()
    }

    // MARK: - 持久化

    private func load() {
        SIPaths.prepare()
        guard let data = try? Data(contentsOf: SIPaths.indexURL),
              let decoded = try? JSONDecoder.sl.decode(SIWorkspaceIndex.self, from: data) else {
            index = SIWorkspaceIndex()
            return
        }
        index = decoded
    }

    private func save() {
        SIPaths.prepare()
        guard let data = try? JSONEncoder.sl.encode(index) else { return }
        try? data.write(to: SIPaths.indexURL, options: .atomic)
    }

    // MARK: - IPA 项目

    /// 从外部 IPA 导入一个项目。会复制源文件到独立目录并读取元数据。
    func importIPA(from url: URL) async throws -> SIProject {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let id = UUID()
        let dir = SIPaths.projectDir(id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = SIPaths.sourceIPA(id)
        do {
            try await Task.detached(priority: .userInitiated) {
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: url, to: dest)
            }.value
        } catch {
            try? fm.removeItem(at: dir)
            throw SIError.message("复制 IPA 失败：\(error.localizedDescription)")
        }

        // 解包读取元数据（Bundle ID / 名称 / 版本 / 图标）
        let meta = await Self.readMetadata(ipa: dest)
        var project = SIProject(id: id,
                                name: url.deletingPathExtension().lastPathComponent,
                                originalBundleID: meta?.bundleID ?? "",
                                bundleID: "",
                                displayName: meta?.name ?? "",
                                version: meta?.version ?? "",
                                build: meta?.build ?? "")
        if let iconData = meta?.icon {
            try? iconData.write(to: SIPaths.icon(id), options: .atomic)
            project.iconFile = "icon.png"
        }
        index.projects.insert(project, at: 0)
        save()
        return project
    }

    /// 只读 IPA 元数据。解包到临时目录，读完即删，不占空间。
    static func readMetadata(ipa: URL) async -> (bundleID: String, name: String, version: String, build: String, icon: Data?)? {
        let fm = FileManager.default
        let tmp = SIPaths.work.appendingPathComponent("meta-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            try await Task.detached(priority: .utility) {
                try fm.unzipItem(at: ipa, to: tmp)
            }.value
            let payload = tmp.appendingPathComponent("Payload", isDirectory: true)
            let apps = (try? fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil,
                                                    options: [.skipsHiddenFiles])) ?? []
            guard let app = apps.first(where: { $0.pathExtension.lowercased() == "app" }),
                  let bundle = AppBundle(fileURL: app) else { return nil }
            let icon = bundle.iconURL.flatMap { try? Data(contentsOf: $0) }
            return (bundle.bundleIdentifier, bundle.name, bundle.version, bundle.buildVersion, icon)
        } catch {
            return nil
        }
    }

    func updateProject(_ mutate: (inout SIProject) -> Void, id: UUID) {
        guard let idx = index.projects.firstIndex(where: { $0.id == id }) else { return }
        mutate(&index.projects[idx])
        index.projects[idx].modifiedAt = Date()
        save()
    }

    func deleteProject(id: UUID) {
        index.projects.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: SIPaths.projectDir(id))
        save()
    }

    func renameProject(id: UUID, to name: String) {
        updateProject({ $0.name = name }, id: id)
    }

    /// 源 IPA 是否还在（缓存可能被清理）
    func sourceExists(_ project: SIProject) -> Bool {
        FileManager.default.fileExists(atPath: SIPaths.sourceIPA(project.id).path)
    }

    func outputURL(_ project: SIProject) -> URL? {
        guard project.isSigned else { return nil }
        let url = SIPaths.signedIPA(project.id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - dylib

    /// 导入一个或多个 dylib 到公共库，返回引用。
    func importDylibs(from urls: [URL]) async throws -> [SIDylibRef] {
        let fm = FileManager.default
        var refs: [SIDylibRef] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let name = url.lastPathComponent
            guard name.lowercased().hasSuffix(".dylib") else { continue }

            // 同名去重：已存在则复用，不再重复拷贝
            let dest = SIPaths.dylib(name)
            if !fm.fileExists(atPath: dest.path) {
                try await Task.detached(priority: .userInitiated) {
                    try fm.copyItem(at: url, to: dest)
                }.value
            }
            refs.append(SIDylibRef(fileName: name, displayName: name))
        }
        guard !refs.isEmpty else {
            throw SIError.message("没有导入任何 .dylib 文件")
        }
        return refs
    }

    func deleteDylibFile(_ fileName: String) {
        try? FileManager.default.removeItem(at: SIPaths.dylib(fileName))
        // 清掉所有项目里指向它的引用
        for i in index.projects.indices {
            index.projects[i].dylibs.removeAll { $0.fileName == fileName }
        }
        save()
    }

    func dylibExists(_ ref: SIDylibRef) -> Bool {
        FileManager.default.fileExists(atPath: SIPaths.dylib(ref.fileName).path)
    }

    // MARK: - 证书 / 描述文件

    /// 导入 P12。用 KeyStore 解密并读取团队 / 序列号 / 有效期。
    func importCertificate(from url: URL, password: String) async throws -> SICertificate {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { throw SIError.message("证书文件为空") }

        let keyStore: KeyStore
        do {
            keyStore = try await Task.detached(priority: .userInitiated) {
                try KeyStore(p12Data: data, password: password)
            }.value
        } catch {
            throw SIError.message("打不开这个 .p12：密码不对或文件已损坏。\(error.localizedDescription)")
        }
        guard !keyStore.privateKey.isEmpty else {
            throw SIError.message("这个 .p12 里没有私钥，无法签名")
        }
        let cert = keyStore.certificate
        let team = (cert.organizationalUnit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !team.isEmpty else {
            throw SIError.message("证书里没有团队标识（OU），不是 Apple 开发证书")
        }
        let expiry = cert.notAfter ?? Date.distantPast

        let id = UUID()
        let fileName = "\(id.uuidString).p12"
        try await Task.detached(priority: .userInitiated) {
            try data.write(to: SIPaths.p12(fileName), options: .atomic)
        }.value

        let record = SICertificate(id: id,
                                   name: url.deletingPathExtension().lastPathComponent,
                                   p12File: fileName,
                                   password: password,
                                   teamID: team,
                                   teamName: cert.commonName ?? team,
                                   serial: cert.serialNumberHex,
                                   subject: cert.commonName ?? team,
                                   expiry: expiry)
        index.certificates.append(record)
        save()
        return record
    }

    func deleteCertificate(id: UUID) {
        guard let cert = index.certificates.first(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: SIPaths.p12(cert.p12File))
        index.certificates.removeAll { $0.id == id }
        // 清掉项目里的引用
        for i in index.projects.indices where index.projects[i].certificateID == id {
            index.projects[i].certificateID = nil
        }
        save()
    }

    /// 导入 mobileprovision。用 SideSign 的解析器读取元数据。
    func importProfile(from url: URL) async throws -> SIProfile {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { throw SIError.message("描述文件为空") }

        let profile: ProvisioningProfile
        do {
            profile = try await Task.detached(priority: .userInitiated) {
                try ProvisioningProfile(data: data)
            }.value
        } catch {
            throw SIError.message("不是有效的 mobileprovision：\(error.localizedDescription)")
        }

        let id = UUID()
        let fileName = "\(id.uuidString).mobileprovision"
        try await Task.detached(priority: .userInitiated) {
            try data.write(to: SIPaths.profile(fileName), options: .atomic)
        }.value

        let record = SIProfile(id: id,
                               name: profile.name,
                               file: fileName,
                               bundleIdentifier: profile.bundleIdentifier,
                               teamIdentifier: profile.teamIdentifier,
                               teamName: profile.teamName,
                               expiry: profile.expirationDate,
                               deviceCount: profile.deviceIDs.count,
                               isWildcard: profile.bundleIdentifier.hasSuffix("*"))
        index.profiles.append(record)
        save()
        return record
    }

    func deleteProfile(id: UUID) {
        guard let profile = index.profiles.first(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: SIPaths.profile(profile.file))
        index.profiles.removeAll { $0.id == id }
        for i in index.projects.indices where index.projects[i].profileID == id {
            index.projects[i].profileID = nil
        }
        save()
    }

    // MARK: - 全局设置

    func setDefaultSigningSource(_ source: SISigningSource) {
        index.defaultSigningSource = source
        save()
    }

    func setUseSLtoolResign(_ on: Bool) {
        index.useSLtoolResign = on
        save()
    }

    /// 清理工具的临时工作目录
    static func cleanWork() {
        try? FileManager.default.removeItem(at: SIPaths.work)
        try? FileManager.default.createDirectory(at: SIPaths.work, withIntermediateDirectories: true)
    }
}
