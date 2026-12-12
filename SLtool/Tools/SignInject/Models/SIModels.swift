import Foundation

// MARK: - 签名来源

/// 签名身份来源。主路径是工具自己导入的证书；SLtool 自身证书是备用。
enum SISigningSource: String, Codable, CaseIterable, Identifiable {
    case imported
    case sltool

    var id: String { rawValue }

    var title: String {
        switch self {
        case .imported: return "导入的证书"
        case .sltool: return "SLtool 自身证书"
        }
    }

    var detail: String {
        switch self {
        case .imported: return "工具独立管理的 P12 + 描述文件，企业证书优先"
        case .sltool: return "借用 SLtool 已登录账号的证书（备用）"
        }
    }
}

/// 静态注入的目标二进制范围。
enum SIInjectTarget: String, Codable, CaseIterable, Identifiable {
    case main
    case extensions
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .main: return "仅主程序"
        case .extensions: return "仅扩展"
        case .all: return "主程序 + 扩展"
        }
    }
}

// MARK: - 项目内 dylib 配置

/// 一个待注入的 dylib。文件实体放在 Dylibs/ 下，各项目只存引用。
struct SIDylibRef: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    /// Dylibs/ 目录下的文件名（唯一）
    var fileName: String
    var displayName: String
    var enabled: Bool = true
    /// LC_LOAD_WEAK_DYLIB：加载失败不崩溃，适合可选插件
    var weak: Bool = false
    var target: SIInjectTarget = .main

    /// 注入到 Mach-O 里的加载路径。主程序与扩展的深度不同，签名阶段按目标推导。
    var loadPath: String {
        "@executable_path/Frameworks/\(fileName)"
    }
}

// MARK: - 项目

/// 工具工作区里的一个 IPA 项目：源文件 + 可变配置 + 产物。
/// 每个项目完全独立，互不共享配置。
struct SIProject: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    /// Projects/<id>/source.ipa
    var sourceIPA: String = "source.ipa"
    var originalBundleID: String = ""
    /// 可改的包名；为空表示沿用原始包名
    var bundleID: String = ""
    var displayName: String = ""
    var version: String = ""
    var build: String = ""
    /// Projects/<id>/icon.png
    var iconFile: String?
    var dylibs: [SIDylibRef] = []
    var signingSource: SISigningSource = .imported
    /// 指定证书 ID；nil = 由签名引擎按描述文件自动匹配
    var certificateID: UUID?
    /// 指定描述文件 ID；nil = 按包名自动匹配
    var profileID: UUID?
    /// 是否移除 PlugIns 下的扩展（省 App ID 名额）
    var removeExtensions: Bool = false
    var createdAt: Date = Date()
    var modifiedAt: Date = Date()
    /// Projects/<id>/signed.ipa
    var lastOutputIPA: String?
    var lastSignedAt: Date?
    var lastError: String?

    var effectiveBundleID: String {
        bundleID.isEmpty ? originalBundleID : bundleID
    }

    var effectiveName: String {
        displayName.isEmpty ? name : displayName
    }

    var isSigned: Bool { lastOutputIPA != nil && lastError == nil }
}

// MARK: - 证书与描述文件

/// 独立证书库里的一张 P12。不含私钥明文以外的任何 SLtool 账号数据。
struct SICertificate: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    /// Certificates/<id>.p12
    var p12File: String
    var password: String
    var teamID: String
    var teamName: String
    var serial: String
    var subject: String
    var expiry: Date
    var importedAt: Date = Date()

    var isExpired: Bool { expiry <= Date() }

    static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}

/// 独立描述文件库里的一份 mobileprovision。
struct SIProfile: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    /// Profiles/<id>.mobileprovision
    var file: String
    var bundleIdentifier: String
    var teamIdentifier: String
    var teamName: String
    var expiry: Date
    var deviceCount: Int
    var isWildcard: Bool
    var importedAt: Date = Date()

    var isExpired: Bool { expiry <= Date() }

    /// 描述文件是否覆盖某个包名（支持 com.xxx.* 通配）
    func matches(bundleID: String) -> Bool {
        if bundleIdentifier == "*" { return true }
        if bundleIdentifier == bundleID { return true }
        if bundleIdentifier.hasSuffix("*") {
            return bundleID.hasPrefix(String(bundleIdentifier.dropLast()))
        }
        return false
    }
}

// MARK: - 工作区索引

/// 整个工具持久化的唯一索引文件。所有项目、证书、描述文件都靠它串起来。
struct SIWorkspaceIndex: Codable {
    var projects: [SIProject] = []
    var certificates: [SICertificate] = []
    var profiles: [SIProfile] = []
    /// 默认签名来源
    var defaultSigningSource: SISigningSource = .imported
    /// 备用：签名完成后是否再用 SLtool 自身证书重签一次
    var useSLtoolResign: Bool = false
}

// MARK: - 路径

/// 签名注入工具的独立存储。全部放在 Documents/SignInject/ 下，
/// 不读写 SLtool 的账号、证书、我的应用与任何现有目录。
enum SIPaths {
    static var root: URL {
        AppPaths.documents.appendingPathComponent("SignInject", isDirectory: true)
    }
    static var projects: URL { root.appendingPathComponent("Projects", isDirectory: true) }
    static var dylibs: URL { root.appendingPathComponent("Dylibs", isDirectory: true) }
    static var certificates: URL { root.appendingPathComponent("Certificates", isDirectory: true) }
    static var profiles: URL { root.appendingPathComponent("Profiles", isDirectory: true) }
    static var output: URL { root.appendingPathComponent("Output", isDirectory: true) }
    static var work: URL { AppPaths.work.appendingPathComponent("SignInject", isDirectory: true) }
    static var indexURL: URL { root.appendingPathComponent("index.json") }

    static func projectDir(_ id: UUID) -> URL {
        projects.appendingPathComponent(id.uuidString, isDirectory: true)
    }
    static func sourceIPA(_ id: UUID) -> URL {
        projectDir(id).appendingPathComponent("source.ipa")
    }
    static func signedIPA(_ id: UUID) -> URL {
        projectDir(id).appendingPathComponent("signed.ipa")
    }
    static func icon(_ id: UUID) -> URL {
        projectDir(id).appendingPathComponent("icon.png")
    }
    static func dylib(_ fileName: String) -> URL {
        dylibs.appendingPathComponent(fileName)
    }
    static func p12(_ fileName: String) -> URL {
        certificates.appendingPathComponent(fileName)
    }
    static func profile(_ fileName: String) -> URL {
        profiles.appendingPathComponent(fileName)
    }

    @discardableResult
    static func prepare() -> Bool {
        let fm = FileManager.default
        var ok = true
        for url in [root, projects, dylibs, certificates, profiles, output, work] {
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                ok = false
            }
        }
        return ok
    }
}

// MARK: - 错误与失败

enum SIError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

/// 签名流水线的一步。用于界面上的步骤进度与错误定位。
enum SIStage: String, Codable, CaseIterable {
    case unpack
    case configure
    case inject
    case sign
    case package
    case install

    var title: String {
        switch self {
        case .unpack: return "解包"
        case .configure: return "配置"
        case .inject: return "注入"
        case .sign: return "签名"
        case .package: return "打包"
        case .install: return "安装"
        }
    }
}

/// 一次签名/安装的可视化进度。
struct SIProgress: Equatable {
    var stage: SIStage = .unpack
    var detail: String = ""
    var running = false
}
