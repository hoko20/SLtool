import Foundation
import ZIPFoundation
import SideSign

/// 一次证书导入的结果。zip 包里可能同时有 p12 与多个 mobileprovision。
struct SICertificateImportResult {
    var certificates: [SICertificate] = []
    var profiles: [SIProfile] = []
    var messages: [String] = []
}

/// 存储与缓存页的一类数据（对齐 LCSign：按占用排序、可展开逐文件勾选）。
/// risk 描述清理后果等级；files 是该分类下的具体文件，供展开后单独选择。
struct SIStorageCategory: Identifiable {
    enum Kind: String {
        case temp, output, source, dylib, certificate, profile
    }
    /// 风险等级：可重新获取 / 重要（删后需重新打包）/ 高风险（删后需重新导入）
    enum Risk: String {
        case reobtainable, important, highRisk
    }

    let kind: Kind
    var id: String { kind.rawValue }
    let title: String
    let detail: String
    let icon: String
    let bytes: Int64
    let fileCount: Int
    /// 兼容旧代码的「整类可清理」标记；新的逐文件清理以 files[].cleanable 为准
    let cleanable: Bool
    var risk: Risk = .reobtainable
    var files: [SIStorageFile] = []
}

/// 存储页里可单独勾选清理的一个文件。
struct SIStorageFile: Identifiable, Hashable {
    let id: String          // url.path
    let url: URL
    let name: String
    let subPath: String     // 相对分类根的路径，展开后展示
    let bytes: Int64
    let cleanable: Bool
}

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

    /// 批量删除项目（多选模式下使用）。
    func deleteProjects(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            try? FileManager.default.removeItem(at: SIPaths.projectDir(id))
        }
        index.projects.removeAll { ids.contains($0.id) }
        save()
    }

    /// 清空所有项目：只删 SignInject 的项目目录，不动公共 dylib / 证书 / 描述文件。
    func clearAllProjects() {
        for project in index.projects {
            try? FileManager.default.removeItem(at: SIPaths.projectDir(project.id))
        }
        index.projects.removeAll()
        save()
    }

    /// 调整项目顺序（from / to 为 index.projects 的下标）。
    func moveProject(from: Int, to: Int) {
        guard index.projects.indices.contains(from),
              index.projects.indices.contains(to), from != to else { return }
        let item = index.projects.remove(at: from)
        index.projects.insert(item, at: to)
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
        let url = SIPaths.output(for: project)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 读取源 IPA 主二进制依赖的 dylib 列表（对齐 LCSign「主二进制依赖」卡片）。
    /// 解包源 IPA 到临时目录，从主可执行文件读 LC_LOAD_DYLIB，读完即删临时目录。
    func readDependencies(project: SIProject) async -> [String] {
        let fm = FileManager.default
        let src = SIPaths.sourceIPA(project.id)
        guard fm.fileExists(atPath: src.path) else { return [] }
        let tmp = SIPaths.work.appendingPathComponent("deps-\(project.id.uuidString)", isDirectory: true)
        try? fm.removeItem(at: tmp)
        defer { try? fm.removeItem(at: tmp) }
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            try await Task.detached(priority: .userInitiated) {
                try fm.unzipItem(at: src, to: tmp)
            }.value
            guard let app = await Self.findApp(in: tmp),
                  let exec = Self.mainExecutable(in: app) else { return [] }
            var outBuf = [CChar](repeating: 0, count: 64 * 1024)
            let rc = exec.path.withCString { si_list_dylibs($0, &outBuf, Int32(outBuf.count)) }
            guard rc == 0 else { return [] }
            return String(cString: outBuf)
                .split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        } catch {
            return []
        }
    }

    private static func mainExecutable(in appURL: URL) -> URL? {
        guard let data = try? Data(contentsOf: appURL.appendingPathComponent("Info.plist")),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let name = info["CFBundleExecutable"] as? String else { return nil }
        let exec = appURL.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: exec.path) ? exec : nil
    }

    private static func findApp(in directory: URL) async -> URL? {
        let fm = FileManager.default
        guard let subs = try? fm.subpathsOfDirectory(atPath: directory.path) else { return nil }
        for sub in subs where sub.hasSuffix(".app") && !sub.contains(".app/") {
            let url = directory.appendingPathComponent(sub)
            if fm.fileExists(atPath: url.appendingPathComponent("Info.plist").path) { return url }
        }
        return nil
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

    /// 从 zip / deb 压缩包批量提取内部 .dylib 到公共库，返回引用。
    /// deb 是 ar 归档（内含 data.tar.gz），zip 直接遍历；两者都只挑 .dylib。
    func importDylibsFromArchives(from urls: [URL]) async throws -> [SIDylibRef] {
        let fm = FileManager.default
        let tmp = SIPaths.work.appendingPathComponent("arch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        var extracted: [URL] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let ext = url.pathExtension.lowercased()
            let dest = tmp.appendingPathComponent(url.deletingPathExtension().lastPathComponent)
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            if ext == "zip" {
                try await Task.detached(priority: .userInitiated) {
                    try fm.unzipItem(at: url, to: dest)
                }.value
            } else if ext == "deb" {
                try SIArchive.extractDeb(url, to: dest)
            } else {
                continue
            }
            let found = (try? fm.subpathsOfDirectory(atPath: dest.path)) ?? []
            for sub in found where sub.lowercased().hasSuffix(".dylib") {
                extracted.append(dest.appendingPathComponent(sub))
            }
        }

        guard !extracted.isEmpty else {
            throw SIError.message("压缩包里没有找到 .dylib（支持 zip / deb）")
        }

        var refs: [SIDylibRef] = []
        for src in extracted {
            let name = src.lastPathComponent
            let dst = SIPaths.dylib(name)
            if !fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: src, to: dst)
            }
            if !refs.contains(where: { $0.fileName == name }) {
                refs.append(SIDylibRef(fileName: name, displayName: name))
            }
        }
        return refs
    }

    /// 用用户选的图片替换项目图标。
    func replaceIcon(projectID: UUID, from url: URL) async throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard let img = UIImage(data: data), img.size.width > 0 else {
            throw SIError.message("不是有效的图片")
        }
        // 统一转 PNG，保证签名阶段识别一致
        guard let png = img.pngData() else {
            throw SIError.message("图片转换 PNG 失败")
        }
        try png.write(to: SIPaths.icon(projectID), options: .atomic)
        updateProject({ $0.iconFile = "icon.png" }, id: projectID)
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
        // PKCS#12 是 ASN.1 SEQUENCE，第一字节必须是 0x30。zip / 文本 / 损坏文件在这里
        // 就拦下，避免把 KeyStore 的底层报错直接抛给用户（"not an ASN.1 SEQUENCE"）。
        guard data.first == 0x30 else {
            let ext = url.pathExtension.lowercased()
            if ext == "zip" || data.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
                throw SIError.message("这是一个 zip 包，不是 .p12 本身。请重新选择包内的 .p12，或直接用「证书」页的 zip 导入。")
            }
            throw SIError.message("选中的文件不是有效的 .p12（文件头不是 ASN.1 SEQUENCE）。")
        }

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

    /// 导入证书文件 / zip 包 / 文件夹。zip 会自动解包并挑出 p12 + mobileprovision。
    /// 这是「导入文件 / 导入文件夹 / 从备份恢复」共用的真实入口。
    func importCertificateSources(from urls: [URL], password: String) async throws -> SICertificateImportResult {
        let fm = FileManager.default
        let tmp = SIPaths.work.appendingPathComponent("cert-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        var candidates: [URL] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                let subs = (try? fm.subpathsOfDirectory(atPath: url.path)) ?? []
                for sub in subs {
                    let child = url.appendingPathComponent(sub)
                    let lower = sub.lowercased()
                    if lower.hasSuffix(".p12") || lower.hasSuffix(".pfx") ||
                        lower.hasSuffix(".mobileprovision") || lower.hasSuffix(".zip") {
                        candidates.append(child)
                    }
                }
            } else {
                candidates.append(url)
            }
        }

        var result = SICertificateImportResult()
        var lastError: Error?
        for source in candidates {
            let ext = source.pathExtension.lowercased()
            // ZIP magic 只需前 4 字节，别为一次签名判断把整个安装包读进内存。
            let isZip = (try? FileHandle(forReadingFrom: source)).map { handle in
                defer { try? handle.close() }
                return (try? handle.read(upToCount: 4))?.starts(with: [0x50, 0x4B, 0x03, 0x04]) == true
            } == true
            if ext == "zip" || isZip {
                let dest = tmp.appendingPathComponent(UUID().uuidString, isDirectory: true)
                do {
                    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                    try await Task.detached(priority: .userInitiated) {
                        try fm.unzipItem(at: source, to: dest)
                    }.value
                } catch {
                    lastError = error
                    result.messages.append("解包 \(source.lastPathComponent) 失败：\(error.localizedDescription)")
                    continue
                }
                let subs = (try? fm.subpathsOfDirectory(atPath: dest.path)) ?? []
                for sub in subs.sorted() {
                    let child = dest.appendingPathComponent(sub)
                    let lower = sub.lowercased()
                    if lower.hasSuffix(".p12") || lower.hasSuffix(".pfx") {
                        do {
                            let cert = try await importCertificate(from: child, password: password)
                            result.certificates.append(cert)
                        } catch { lastError = error; result.messages.append("\(sub)：\(error.localizedDescription)") }
                    } else if lower.hasSuffix(".mobileprovision") {
                        do {
                            result.profiles.append(try await importProfile(from: child))
                        } catch { lastError = error; result.messages.append("\(sub)：\(error.localizedDescription)") }
                    }
                }
            } else if ext == "p12" || ext == "pfx" {
                do {
                    result.certificates.append(try await importCertificate(from: source, password: password))
                } catch { lastError = error; result.messages.append("\(source.lastPathComponent)：\(error.localizedDescription)") }
            } else if ext == "mobileprovision" {
                do {
                    result.profiles.append(try await importProfile(from: source))
                } catch { lastError = error; result.messages.append("\(source.lastPathComponent)：\(error.localizedDescription)") }
            }
        }

        guard !result.certificates.isEmpty || !result.profiles.isEmpty else {
            if let lastError {
                throw SIError.message("没有导入成功。\(lastError.localizedDescription)")
            }
            throw SIError.message("没有找到 .p12 / .pfx 或 .mobileprovision 文件")
        }
        return result
    }

    func renameCertificate(id: UUID, to name: String) {
        guard let i = index.certificates.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        index.certificates[i].name = trimmed
        save()
    }

    func renameProfile(id: UUID, to name: String) {
        guard let i = index.profiles.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        index.profiles[i].name = trimmed
        save()
    }

    /// 重新读一次 p12，刷新团队 / 序列号 / 到期信息（真实解析，不是假状态）。
    func refreshCertificate(id: UUID) async throws {
        guard let i = index.certificates.firstIndex(where: { $0.id == id }) else { return }
        let current = index.certificates[i]
        let data = try Data(contentsOf: SIPaths.p12(current.p12File))
        let keyStore = try await Task.detached(priority: .userInitiated) {
            try KeyStore(p12Data: data, password: current.password)
        }.value
        let cert = keyStore.certificate
        index.certificates[i].teamID = (cert.organizationalUnit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        index.certificates[i].teamName = cert.commonName ?? current.teamName
        index.certificates[i].serial = cert.serialNumberHex
        index.certificates[i].subject = cert.commonName ?? current.subject
        index.certificates[i].expiry = cert.notAfter ?? current.expiry
        save()
    }

    /// 用于分享导出的临时副本，文件名保持证书名称。
    func certificateShareURL(_ cert: SICertificate) -> URL? {
        let fm = FileManager.default
        let dir = SIPaths.work.appendingPathComponent("Export", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeName = cert.name.isEmpty ? "certificate" : cert.name
        let url = dir.appendingPathComponent("\(safeName).p12")
        try? fm.removeItem(at: url)
        guard (try? fm.copyItem(at: SIPaths.p12(cert.p12File), to: url)) != nil else { return nil }
        return url
    }

    /// 删除某个项目的签名产物（保留源 IPA 与配置，方便重新打包）。
    /// 同时清理自定义文件名产物与旧版固定命名（signed.ipa / signed.tipa），避免残留占空间。
    func removeOutput(projectID: UUID) {
        guard let i = index.projects.firstIndex(where: { $0.id == projectID }) else { return }
        let p = index.projects[i]
        let fm = FileManager.default
        try? fm.removeItem(at: SIPaths.output(for: p))
        try? fm.removeItem(at: SIPaths.signedIPA(p.id))
        try? fm.removeItem(at: SIPaths.signedTIPA(p.id))
        index.projects[i].lastOutputIPA = nil
        index.projects[i].lastSignedAt = nil
        save()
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

    // MARK: - 存储与缓存

    /// 统计一类目录：字节数 + 文件个数（不含目录本身）。
    private static func storageSize(of url: URL) -> (bytes: Int64, count: Int) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return (0, 0)
        }
        var bytes: Int64 = 0
        var count = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            bytes += Int64(values?.fileSize ?? 0)
            count += 1
        }
        return (bytes, count)
    }

    /// 首页「工作文件区」：签名注入独立目录（Documents/SignInject）下的子文件夹与索引文件。
    /// 每个条目带文件数 / 占用 / 修改时间，供列表展示与左滑操作。
    func workFolders() -> [SIWorkFolder] {
        let fm = FileManager.default
        let defs: [(String, String, String, URL, Bool)] = [
            ("projects", "IPA 项目", "Projects · 源文件 / 配置 / 产物", SIPaths.projects, true),
            ("dylibs", "插件库", "Dylibs · dylib / zip / deb", SIPaths.dylibs, true),
            ("output", "输出目录", "Output · 已导出的 IPA / TIPA", SIPaths.output, true),
        ]
        return defs.compactMap { id, title, subtitle, url, isDir in
            guard fm.fileExists(atPath: url.path) else { return nil }
            var bytes: Int64 = 0
            var count = 0
            if isDir {
                let stat = Self.storageSize(of: url)
                bytes = stat.bytes
                count = stat.count
            } else {
                bytes = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                count = 1
            }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? nil
            return SIWorkFolder(id: id, title: title, subtitle: subtitle, icon: isDir ? "folder.fill" : "doc.text",
                                url: url, isDirectory: isDir, byteCount: bytes, fileCount: count, modifiedAt: modified)
        }
    }

    /// 列出目录下所有普通文件（递归），作为逐文件勾选清理的候选。
    private static func filesIn(_ root: URL, excluding: Set<String> = []) -> [SIStorageFile] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return []
        }
        var result: [SIStorageFile] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            if excluding.contains(url.lastPathComponent) { continue }
            let bytes = Int64(values.fileSize ?? 0)
            let sub = url.path.replacingOccurrences(of: root.path + "/", with: "")
            result.append(SIStorageFile(id: url.path, url: url, name: url.lastPathComponent,
                                        subPath: sub, bytes: bytes, cleanable: true))
        }
        return result.sorted { $0.bytes > $1.bytes }
    }

    /// 列出签名产物文件：各项目目录下的产物 + Output/ 目录遗留文件（自定义名 + 旧固定名兼容）。
    private func outputFiles() -> [SIStorageFile] {
        var result: [SIStorageFile] = []
        for p in index.projects {
            for url in [SIPaths.output(for: p), SIPaths.signedIPA(p.id), SIPaths.signedTIPA(p.id)] {
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                result.append(SIStorageFile(id: url.path, url: url,
                                            name: url.lastPathComponent,
                                            subPath: "Projects/\(p.id.uuidString)/\(url.lastPathComponent)",
                                            bytes: Int64(values.fileSize ?? 0), cleanable: true))
            }
        }
        // Output/ 公共目录里的遗留产物（早期版本或手动放入）
        for file in Self.filesIn(SIPaths.output) {
            if !result.contains(where: { $0.id == file.id }) { result.append(file) }
        }
        return result.sorted { $0.bytes > $1.bytes }
    }

    /// 各分类占用（对齐 LCSign：按占用从大到小，展开可逐文件勾选）。
    /// 所有文件都可勾选清理，risk 仅作后果提示：可重新获取 / 重要 / 高风险。
    func storageBreakdown() -> [SIStorageCategory] {
        let output = outputFiles()
        let outputIDs = Set(output.map(\.id))
        // 项目目录：排除产物，剩下的源 IPA / 图标 / index
        let source = Self.filesIn(SIPaths.projects).filter { !outputIDs.contains($0.id) }
        let temp = Self.filesIn(SIPaths.work)
        let dylib = Self.filesIn(SIPaths.dylibs)
        let cert = Self.filesIn(SIPaths.certificates)
        let profile = Self.filesIn(SIPaths.profiles)

        func cat(_ kind: SIStorageCategory.Kind, _ title: String, _ detail: String, _ icon: String,
                 _ files: [SIStorageFile], _ risk: SIStorageCategory.Risk,
                 _ safeCleanable: Bool) -> SIStorageCategory {
            SIStorageCategory(kind: kind, title: title, detail: detail, icon: icon,
                              bytes: files.reduce(0) { $0 + $1.bytes }, fileCount: files.count,
                              cleanable: safeCleanable, risk: risk, files: files)
        }

        let all = [
            cat(.temp, "缓存与临时文件", "解包 / 签名过程的中间产物，可随时清理、会自动重建。",
                "clock.arrow.circlepath", temp, .reobtainable, true),
            cat(.output, "Output（导出包）", "已生成的 IPA / TIPA，删除后需重新打包导出。",
                "shippingbox", output, .important, true),
            cat(.source, "Projects（项目数据）", "源 IPA、图标与项目配置，删除后项目无法重新签名，需重新导入。",
                "folder.badge.person.crop", source, .highRisk, false),
            cat(.dylib, "插件库 Dylibs", "已导入的 dylib / zip / deb 插件，删除后需重新导入。",
                "puzzlepiece.extension", dylib, .highRisk, false),
            cat(.certificate, "签名证书数据", "P12、描述文件与证书索引，删除后需重新导入。",
                "key.fill", cert, .highRisk, false),
            cat(.profile, "描述文件", "已导入的 mobileprovision，删除后需重新导入。",
                "doc.text", profile, .highRisk, false),
        ]
        return all.sorted { $0.bytes > $1.bytes }
    }

    /// 按具体文件 URL 清理，返回释放字节数。仅删除本工具 SIPaths.root 下的文件，防止越界。
    @discardableResult
    func cleanStorageFiles(urls: [URL]) -> Int64 {
        let fm = FileManager.default
        // 允许两个根：持久数据 Documents/SignInject 与临时 work/SignInject
        // 统一用 standardizedFileURL 比较，避免 /var 与 /private/var、.. 等路径差异导致校验失败。
        let roots = [SIPaths.root.standardizedFileURL.path, SIPaths.work.standardizedFileURL.path]
        var freed: Int64 = 0
        for url in urls {
            let standardized = url.standardizedFileURL
            // 仅删除本工具两个根目录「之内」的文件：逐级向上比对父目录，防止符号链接 / 前缀绕过。
            guard roots.contains(where: { root in
                var parent = standardized.deletingLastPathComponent().standardizedFileURL
                while parent.path != "/" && parent.path != parent.deletingLastPathComponent().path {
                    if parent.path == root { return true }
                    parent = parent.deletingLastPathComponent().standardizedFileURL
                }
                return false
            }), let values = try? standardized.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            // 删除成功后才累计释放量，避免删除失败却虚报「已释放」。
            do {
                try fm.removeItem(at: standardized)
                freed += Int64(values.fileSize ?? 0)
            } catch {
                // 单个文件删除失败不影响其它文件，交给前端按实际消失数量反馈。
            }
        }
        // 产物删除后同步清掉项目的产物标记，避免界面显示「已签名」但文件不在。
        // 以 lastOutputIPA 记录的文件名为准（兼容旧命名产物），只在该文件确实消失时才清。
        for i in index.projects.indices {
            let p = index.projects[i]
            guard let name = p.lastOutputIPA, !name.isEmpty else { continue }
            let recorded = SIPaths.projectDir(p.id).appendingPathComponent(name)
            if !fm.fileExists(atPath: recorded.path) {
                index.projects[i].lastOutputIPA = nil
                index.projects[i].lastSignedAt = nil
            }
        }
        save()
        return freed
    }

}
