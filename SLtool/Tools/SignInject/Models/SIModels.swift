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

/// dylib 的加载方式（对齐 LCSign 的两种模式）。
/// - classic：写 LC_LOAD_DYLIB，App 启动即加载，改开关必须重签。
/// - loadcontrol：只放进 Frameworks，由注入的 SILoader 在运行时按配置 dlopen；
///   开关状态写在 IPA 内的配置里，切换后需重新签名生效（独立工具不碰目标 App 沙盒）。
enum SILoadMode: String, Codable, CaseIterable, Identifiable {
    case classic
    case loadcontrol

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: return "经典注入"
        case .loadcontrol: return "LoadControl"
        }
    }

    var detail: String {
        switch self {
        case .classic:
            return "写入 Mach-O 的 LC_LOAD_DYLIB，启动即加载。兼容性最好。"
        case .loadcontrol:
            return "由内置 Loader 运行时按配置加载插件，支持开关、排序与崩溃自愈；切换后需重新签名。"
        }
    }
}

// MARK: - LCSign 对齐：导出格式 / 游戏模式

/// 打包导出格式。IPA 走完整签名；TIPA 是免签包（保留原始签名/未签名状态直接打包，
/// 供越狱或 TrollStore 等环境使用），不消耗证书与描述文件。
enum SIExportFormat: String, Codable, CaseIterable, Identifiable {
    case ipa
    case tipa

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ipa: return "IPA"
        case .tipa: return "TIPA"
        }
    }

    var detail: String {
        switch self {
        case .ipa: return "签名后打包，可直接安装"
        case .tipa: return "免签打包，供越狱 / TrollStore 使用"
        }
    }
}

/// 游戏模式声明（对齐 LCSign 的「保持原始设置 / 开启 / 关闭」）。
enum SIGameMode: String, Codable, CaseIterable, Identifiable {
    case keep
    case on
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keep: return "保持原始设置"
        case .on: return "开启"
        case .off: return "关闭"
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
    /// 加载方式：经典静态注入 / LoadControl 运行时加载
    var loadMode: SILoadMode = .classic
    /// 加载顺序（越小越先）。loadcontrol 模式下由 Loader 依此顺序 dlopen。
    var order: Int = 0

    /// 注入到 Mach-O 里的加载路径。主程序与扩展的深度不同，签名阶段按目标推导。
    var loadPath: String {
        "@executable_path/Frameworks/\(fileName)"
    }
}

/// 一次运行崩溃的记录（由 LoadControl CrashGuard 写入 IPA 内配置，签名注入工具读回展示）。
struct SICrashRecord: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var at: Date = Date()
    var dylibName: String = ""
    var reason: String = ""
}

/// LoadControl 注入到 IPA 内的运行时配置。Loader 在 App 启动时读取它决定加载行为。
struct SILoaderConfig: Codable {
    var version: Int = 1
    /// 崩溃自愈：窗口内累计达到阈值自动禁用嫌疑插件
    var crashSelfHeal: Bool = true
    /// 崩溃窗口（秒）
    var crashWindow: TimeInterval = 120
    /// 触发全禁用的崩溃次数
    var crashThreshold: Int = 3
    /// 按加载顺序排列的插件配置
    var plugins: [SILoaderPlugin] = []
}

struct SILoaderPlugin: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var fileName: String
    var enabled: Bool = true
    var order: Int = 0
    /// 目标：主程序 / 扩展（LoadControl 目前统一注到主程序，扩展保留字段以便后续）
    var target: String = "main"
    /// 被 CrashGuard 自动禁用
    var autoDisabled: Bool = false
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
    /// Projects/<id>/icon.png（可由用户可视化替换）
    var iconFile: String?
    var dylibs: [SIDylibRef] = []
    /// 是否启用 LoadControl（运行时加载插件 + 崩溃自愈）
    var useLoadControl: Bool = false
    /// 崩溃自愈开关
    var crashSelfHeal: Bool = true
    /// 上次从已签 IPA 读回的崩溃记录
    var crashRecords: [SICrashRecord] = []
    var signingSource: SISigningSource = .imported
    /// 仅修改配置并装配插件、跳过代码签名，产出未签名 IPA（对齐 LCSign「仅修改配置（不签名）」）
    var configOnlyNoSign: Bool = false
    /// 指定证书 ID；nil = 由签名引擎按描述文件自动匹配
    var certificateID: UUID?
    /// 指定描述文件 ID；nil = 按包名自动匹配
    var profileID: UUID?
    /// 是否移除 PlugIns 下的扩展（省 App ID 名额）
    var removeExtensions: Bool = false

    // MARK: - LCSign 对齐：信息改写类配置（全部真实落地，非占位开关）

    /// 开启文件访问：Info.plist UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace
    var enableFileAccess: Bool = false
    /// 移除应用跳转：删除 Info.plist 的 CFBundleURLTypes
    var removeURLSchemes: Bool = false
    /// 修复深色图标：Info.plist UIDesignRequiresCompatibility = true（禁 iOS18 图标自动深色）
    var fixDarkIcon: Bool = false
    /// 移除 Watch：删除 Watch/ 与 WatchPlaceholder 目录
    var removeWatch: Bool = false
    /// 新导入的插件排在最前（仅影响导入时的 order 赋值）
    var newDylibFirst: Bool = false
    /// 游戏模式声明：keep=保持原始 / on=GCSupportsGameMode=true / off=false
    var gameMode: SIGameMode = .keep
    /// 最低系统版本：空=保持原始，否则写入 MinimumOSVersion
    var minOSVersion: String = ""
    /// 导出格式：签名 IPA / 免签 TIPA
    var exportFormat: SIExportFormat = .ipa
    /// 自定义输出文件名（可含或不含扩展名）；为空 = 自动生成。用户点文件名就地编辑，实时写入。
    var outputFileName: String = ""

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

    /// 实际导出格式。仅修改配置（不签名）时强制 IPA——它产出的就是未签名 IPA，
    /// 引擎、文件名、UI 文案都以此为唯一依据，避免出现「按钮写 TIPA、产物却是 IPA」的不一致。
    var effectiveExportFormat: SIExportFormat {
        configOnlyNoSign ? .ipa : exportFormat
    }

    /// 最终产物文件名：自定义名优先（去掉用户填写的扩展名，统一按实际导出格式补），否则按 名称_版本-signed.格式 生成。
    var resolvedOutputName: String {
        let ext = effectiveExportFormat.rawValue
        let raw = outputFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: String
        if raw.isEmpty {
            let n = effectiveName.isEmpty ? name : effectiveName
            let v = version.isEmpty ? "" : "_\(version)"
            base = "\(n)\(v)-signed"
        } else {
            // 去掉任意已有扩展名，避免 .ipa.ipa
            base = (raw as NSString).deletingPathExtension
        }
        // 过滤路径分隔符等非法字符，避免写到工作目录之外
        let cleaned = base.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: "_")
        return "\(cleaned.isEmpty ? "signed" : cleaned).\(ext)"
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
    static func signedTIPA(_ id: UUID) -> URL {
        projectDir(id).appendingPathComponent("signed.tipa")
    }
    /// 按项目最终文件名返回产物路径（自定义文件名真实生效）
    static func output(for project: SIProject) -> URL {
        projectDir(project.id).appendingPathComponent(project.resolvedOutputName)
    }
    static func icon(_ id: UUID) -> URL {
        projectDir(id).appendingPathComponent("icon.png")
    }
    /// 内置 LoadControl loader（随 SLtool.app 一起发布，注入目标 IPA 用）
    static var bundledLoader: URL? {
        Bundle.main.url(forResource: "SILoader", withExtension: "dylib")
    }
    static var loaderTemplate: URL? {
        Bundle.main.url(forResource: "SILoaderConfig", withExtension: "json")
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

// MARK: - 工作文件区

/// 首页「工作文件区」展示的一个条目：签名注入独立目录下的子文件夹或索引文件。
struct SIWorkFolder: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let icon: String
    let url: URL
    let isDirectory: Bool
    let byteCount: Int64
    let fileCount: Int
    let modifiedAt: Date?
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

/// 签名过程日志分类，对齐 LCSign 的 System / IPA / Injector / Signer 标签。
enum SILogCategory: String, CaseIterable {
    case system = "System"
    case ipa = "IPA"
    case injector = "Injector"
    case signer = "Signer"

    var color: String {
        switch self {
        case .system: return "#6B7B72"
        case .ipa: return "#3E7C9B"
        case .injector: return "#8A6BB0"
        case .signer: return "#2E6B54"
        }
    }
}

/// 签名过程的一条结构化日志：毫秒级时间戳 + 分类 + 内容。
struct SILogEntry: Identifiable, Equatable {
    let id = UUID()
    let time: Date
    let category: SILogCategory
    let message: String

    static func == (a: SILogEntry, b: SILogEntry) -> Bool { a.id == b.id }
}
