import Foundation
import SideSign

/// 已登录账号（含会话与所选团队）
struct AccountState: Codable {
    var account: Account
    var session: Session
    var team: Team
    var teams: [Team]

    var displayName: String {
        account.name.isEmpty ? account.appleID : account.name
    }
}

/// 本机证书（p12 + 密码）
struct CertificateRecord: Codable, Identifiable {
    var teamID: String
    var serial: String
    var portalID: String
    var machineName: String
    var expiry: Date
    var p12: Data
    var password: String

    var id: String { "\(teamID)-\(serial)" }

    var isExpired: Bool { expiry < Date() }
}

/// 已安装应用记录
struct InstalledApp: Codable, Identifiable, Hashable {
    var bundleIdentifier: String
    var name: String
    var version: String
    var buildVersion: String
    var icon: Data?
    var installedAt: Date
    var expiresAt: Date
    var ipaFile: String
    var profileUUID: String
    var appIDIdentifier: String
    /// 描述文件本体，用于未过期时纯本地重签（老记录没有这个字段）
    var profileData: Data? = nil
    /// 各扩展的描述文件，键为扩展 bundleIdentifier
    var extensionProfiles: [String: Data]? = nil
    /// 是否为 SLtool 自身
    var isSelf: Bool? = nil
    /// 已停用（备份数据后从设备卸载，释放免费账号名额；记录保留，可随时激活恢复）
    var isDeactivated: Bool? = nil
    /// 停用前备份的数据目录名（Documents/Library 等由 Minimuxer 导出到 App Group）
    var deactivatedBackup: String? = nil
    /// 手动指定的描述文件（Provisioning Profile 菜单里选定的那份）。
    /// 有值时续签优先用它，清空即恢复"按包名自动申请"。
    var manualProfile: Data? = nil

    /// 显式声明，供下面的容错解码使用（不影响 encode 的自动合成）
    enum CodingKeys: String, CodingKey {
        case bundleIdentifier, name, version, buildVersion, icon
        case installedAt, expiresAt, ipaFile, profileUUID, appIDIdentifier
        case profileData, extensionProfiles, isSelf, isDeactivated
        case deactivatedBackup, manualProfile
    }

    var id: String { bundleIdentifier }

    var deactivated: Bool { isDeactivated == true }

    /// 剩余天数，向上取整。
    ///
    /// 原来用 `dateComponents([.day])` 是向下截断：刚签完 profile 到期时间是
    /// 「现在 + 7 天」，但取整时那零点几小时被丢掉，界面上直接显示 6 天；
    /// 过几个小时再掉一天变成 5 天，用户会以为续签没成功。
    /// 按「还剩多少个 24 小时」向上取整，刚签完就是 7。
    var daysLeft: Int {
        let seconds = expiresAt.timeIntervalSinceNow
        guard seconds > 0 else { return 0 }
        return Int(ceil(seconds / 86_400))
    }

    /// 剩余小时数（向上取整）。
    /// 最后一天只显示"剩 1 天"太粗糙 —— 用户看不出是 23 小时还是 1 小时，
    /// 而这个区间恰恰是最需要留意的时候。
    var hoursLeft: Int {
        let seconds = expiresAt.timeIntervalSinceNow
        guard seconds > 0 else { return 0 }
        return Int(ceil(seconds / 3_600))
    }

    var isExpiringSoon: Bool { daysLeft <= 2 }

    var isCurrentApp: Bool { isSelf == true }
}

extension InstalledApp {
    /// 容错解码：任一字段缺失都用默认值兜底。
    ///
    /// 用默认合成解码时，只要有一条老记录缺了后来新增的字段，
    /// 整个 `[InstalledApp]` 数组就解码失败 → 被当作"首次启动" → 立刻写回
    /// 只含自身的一条记录，用户全部安装记录一次性丢失且无备份。
    /// 字段历史上一直在追加（profileData / extensionProfiles / isSelf …），
    /// 所以这里必须逐字段 `decodeIfPresent`。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bundleIdentifier = try c.decodeIfPresent(String.self, forKey: .bundleIdentifier) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? bundleIdentifier
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "-"
        buildVersion = try c.decodeIfPresent(String.self, forKey: .buildVersion) ?? "-"
        icon = try c.decodeIfPresent(Data.self, forKey: .icon)
        installedAt = try c.decodeIfPresent(Date.self, forKey: .installedAt) ?? Date()
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt) ?? Date()
        ipaFile = try c.decodeIfPresent(String.self, forKey: .ipaFile) ?? ""
        profileUUID = try c.decodeIfPresent(String.self, forKey: .profileUUID) ?? ""
        appIDIdentifier = try c.decodeIfPresent(String.self, forKey: .appIDIdentifier) ?? ""
        profileData = try c.decodeIfPresent(Data.self, forKey: .profileData)
        extensionProfiles = try c.decodeIfPresent([String: Data].self, forKey: .extensionProfiles)
        isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf)
        isDeactivated = try c.decodeIfPresent(Bool.self, forKey: .isDeactivated)
        deactivatedBackup = try c.decodeIfPresent(String.self, forKey: .deactivatedBackup)
        manualProfile = try c.decodeIfPresent(Data.self, forKey: .manualProfile)
    }
}

/// 安装/刷新任务（用于列表内联显示进度）
struct InstallTask: Identifiable {
    enum Kind: Equatable {
        case install(URL)
        case refresh(InstalledApp)
        case resign(InstalledApp)
        case reinstall(InstalledApp)
        case selfRefresh
    }

    var id = UUID()
    var kind: Kind
    var title: String
    var subtitle: String = "准备中…"
    var progress: Double = 0
    var error: String?
    var running: Bool = true
}

/// Anisette 数据来源。
/// - remote: 走第三方 Anisette 节点（现状，默认）——零配置，但节点可能被封/指纹脏。
/// - local: 本地 ODA——用外部导入的 Apple ADI 原生库在 App 内生成，摆脱节点依赖；
///           provisioning 仍需连 Apple 服务器，且必须先在设置页导入库。
enum AnisetteSource: String, Codable, CaseIterable, Identifiable {
    case remote
    case local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .remote: return "远程节点"
        case .local: return "本地·实验兜底"
        }
    }
}

/// 商店 IPA 的安装方式。正版包首选原生直装（保留正版身份、可继续从 App Store 更新）；
/// 重签只用于已砸壳包或需要改用当前签名证书的场景。
enum StoreInstallMethod: String, Codable, CaseIterable, Identifiable {
    case native
    case resign

    var id: String { rawValue }

    var title: String {
        switch self {
        case .native: return "原生安装"
        case .resign: return "重签安装"
        }
    }

    var detail: String {
        switch self {
        case .native: return "正版 IPA 原样交给系统，保留正版 Bundle ID"
        case .resign: return "用当前证书改写签名（会加团队后缀）"
        }
    }
}

/// 容器导入 IPA 时进度条的展示样式
enum ImportProgressStyle: String, Codable, CaseIterable, Identifiable {
    /// 居中弹窗（默认，当前样式）
    case dialog
    /// 顶部横条卡片：贴在「容器」标题 / 搜索框区域，导入完成后消失
    case banner
    /// 列表内嵌：导入时像普通 App 卡片一样出现在列表里（带进度），完成后就地变成正常卡片
    case inline

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dialog: return "居中弹窗"
        case .banner: return "顶部卡片"
        case .inline: return "列表卡片"
        }
    }

    var subtitle: String {
        switch self {
        case .dialog: return "经典样式：屏幕中央弹窗显示导入进度"
        case .banner: return "在容器页顶部显示一条进度卡片，导入时覆盖标题与搜索框，完成后自动消失"
        case .inline: return "导入时像普通 App 一样显示在列表里并带进度，完成后就地变成可启动的卡片"
        }
    }
}

/// 用户设置
struct Settings: Codable {
    /// Anisette 来源。默认远程，老配置缺字段时自动落到 remote，零回归。
    var anisetteSource: AnisetteSource = .remote
    var anisetteServer: String = "https://ani.sidestore.io"
    var anisetteListURL: String = Settings.defaultAnisetteListURL
    var pinnedAnisetteServer: String = ""
    /// 从服务器 /v3/client_info 同步来的 clientInfo / userAgent 覆盖（JSON）
    var anisetteOverrides: String = ""
    /// 强制使用内置新版 Mac 设备指纹（MacBookPro17,1 / macOS 27.2.1）。
    /// 对齐 iLoader：节点上报的 client_info 过旧会被 Apple 返回 503，开启后直接用
    /// 一份已知可用的新版指纹（client_info + UA 一起换，保持指纹一致）。默认关，
    /// 老配置缺字段自动落 false，零回归。开/关都会换指纹，需重新登录一次。
    var useModernClientInfo: Bool = false
    /// 用户自定义的「新版设备信息」（JSON：client_info + user_agent）。
    /// 空 = 用内置默认（iLoader 对齐的 MacBookPro17,1 / macOS 27.2.1）。
    /// 仅当 useModernClientInfo 打开时生效；与 anisetteOverrides（节点同步那份）完全独立，
    /// 关掉开关立即恢复节点那份，互不污染。老配置缺字段自动落空，零回归。
    var modernClientInfoOverrides: String = ""
    /// 最近一次客户端信息的同步来源服务器地址（用于在界面右侧显示接口名）
    var clientInfoSource: String = ""
    /// 该来源同步时记下的 overrides 快照，本地被改过后可判定为「不一致」
    var clientInfoSourceJSON: String = ""
    var xcodeVersion: String = "26.0 (26A242)"
    var useLocalVPN: Bool = true
    /// 是否启用 App 内 EMProxy；SideStore 默认关闭，交给 LocalDevVPN 的真实隧道
    var enableEMP: Bool = false
    /// DDI 下载镜像前缀（空 = 直连 GitHub）
    var ddiMirrorPrefix: String = ""
    /// 自身续签用的 IPA 下载地址（空 = 用当前包重新签名）
    var selfUpdateURL: String = ""
    /// 导入安装时是否给 Bundle ID 加团队后缀（原始ID.团队ID）。默认开。
    /// 关闭则用 IPA 原始 ID；若原始 ID 已被占用，会提示可改用团队 ID。
    var importUsesTeamID: Bool = true
    /// 自身签名时是否给标识加团队后缀（基础ID.团队ID）。默认开。
    var selfSignUsesTeamID: Bool = true
    /// 自身签名标识的团队后缀。留空 = 自动用当前登录 Apple ID 的团队 ID。
    /// 生成 com.hoko20.SLtool.<团队ID>（与 SideStore 的 9401 后缀规则一致），
    /// 标识固定、刷新时覆盖安装；也可直接粘贴设备上已装的完整标识原样使用。
    var selfBundleIDTeam: String = ""
    /// 安装时移除应用扩展（每个扩展会占用一个 App ID）
    var stripExtensions: Bool = true
    /// 快捷指令「续签全部应用」的提前天数：剩余天数 ≤ 该值才续签。
    /// -1 = 不限制（每次执行都续签）。默认 3 天。
    var shortcutRenewDays: Int = 3
    /// 商店 IPA 的默认安装方式。默认原生直装（正版包保留正版身份）。
    var storeInstallMethod: StoreInstallMethod = .native
    /// 多窗口：用 LiveProcess.appex 为同一个应用另起一个独立进程。
    /// 默认关闭 —— 每个窗口是一份完整的 guest 运行时（dyld + 框架 + 应用堆），
    /// 常驻内存且切后台只是挂起、不会退出，不用时白占内存。
    var multiTaskEnabled: Bool = false
    /// 同时最多几个独立窗口（1...4）。每个窗口都常驻一份完整运行时，
    /// 给用户一个直接的内存阀门，默认 2。
    var multiTaskLimit: Int = 2
    /// 全局启动方式。默认经典单开：独立窗口每个都要常驻一份完整 guest 运行时，
    /// 内存紧张时反而更容易被系统直接杀掉。
    var launchMode: ContainerLaunchMode = .classic
    /// 容器导入 IPA 时进度条的展示样式。默认弹窗居中；也可选顶部横条卡片。
    var importProgressStyle: ImportProgressStyle = .dialog
    /// LocalDevVPN 隧道对端地址。绝大多数环境固定为 10.7.0.1，
    /// 之前默认留空让库自动发现，隧道已连上却探测失败时用户看不出该填什么。
    var overrideTunnelPeerIP: String = "10.7.0.1"
    var remoteServerIP: String = "10.7.0.1"
    var deviceProbeTimeout: Int = 8000

    static let selfBaseBundleID = "com.hoko20.SLtool"

    /// 统一的「原始 ID + 团队 ID」后缀式生成：com.hoko20.SLtool.PJP25LQZX9。
    /// 团队 ID 按 Apple 官方格式转为大写；原始 ID 已含该后缀时不重复追加。
    /// 团队 ID 为空 → 返回原始 ID（未登录/开关关闭时的兜底）。
    static func bundleID(_ original: String, withTeamID raw: String?) -> String {
        let team = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .uppercased()
        guard !team.isEmpty else { return original }
        let suffix = "." + team
        if original.hasSuffix(suffix) { return original }
        return original + suffix
    }

    /// 自身签名的固定 Bundle ID：基础标识 + 团队 ID（团队 ID 大写）。
    /// 用户粘贴了完整标识（含基础标识）时原样使用，避免重复拼接。
    static func selfBundleID(team raw: String?) -> String {
        let cleaned = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !cleaned.isEmpty else { return selfBaseBundleID }
        if cleaned.contains(selfBaseBundleID) {
            return cleaned
        }
        return bundleID(selfBaseBundleID, withTeamID: cleaned)
    }

    static let defaultAnisetteListURL = "https://servers.sidestore.io/servers.json"

    static let fallbackAnisetteServers = [
        "https://ani.sidestore.io",
        "https://ani.sidestore.app",
        "https://new.ani.sidestore.io"
    ]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        anisetteSource = try c.decodeIfPresent(AnisetteSource.self, forKey: .anisetteSource) ?? .remote
        anisetteServer = try c.decodeIfPresent(String.self, forKey: .anisetteServer) ?? "https://ani.sidestore.io"
        anisetteListURL = try c.decodeIfPresent(String.self, forKey: .anisetteListURL) ?? Settings.defaultAnisetteListURL
        pinnedAnisetteServer = try c.decodeIfPresent(String.self, forKey: .pinnedAnisetteServer) ?? ""
        anisetteOverrides = try c.decodeIfPresent(String.self, forKey: .anisetteOverrides) ?? ""
        useModernClientInfo = try c.decodeIfPresent(Bool.self, forKey: .useModernClientInfo) ?? false
        modernClientInfoOverrides = try c.decodeIfPresent(String.self, forKey: .modernClientInfoOverrides) ?? ""
        clientInfoSource = try c.decodeIfPresent(String.self, forKey: .clientInfoSource) ?? ""
        clientInfoSourceJSON = try c.decodeIfPresent(String.self, forKey: .clientInfoSourceJSON) ?? ""
        xcodeVersion = try c.decodeIfPresent(String.self, forKey: .xcodeVersion) ?? "26.0 (26A242)"
        useLocalVPN = try c.decodeIfPresent(Bool.self, forKey: .useLocalVPN) ?? true
        enableEMP = try c.decodeIfPresent(Bool.self, forKey: .enableEMP) ?? false
        ddiMirrorPrefix = try c.decodeIfPresent(String.self, forKey: .ddiMirrorPrefix) ?? ""
        selfUpdateURL = try c.decodeIfPresent(String.self, forKey: .selfUpdateURL) ?? ""
        importUsesTeamID = try c.decodeIfPresent(Bool.self, forKey: .importUsesTeamID) ?? true
        selfSignUsesTeamID = try c.decodeIfPresent(Bool.self, forKey: .selfSignUsesTeamID) ?? true
        // 旧字段 bundleIDPrefix 是「前缀式」语义，与新字段不同，不做迁移；
        // 老用户升级后这里为空，会自动使用当前团队 ID（推荐行为）。
        selfBundleIDTeam = try c.decodeIfPresent(String.self, forKey: .selfBundleIDTeam) ?? ""
        stripExtensions = try c.decodeIfPresent(Bool.self, forKey: .stripExtensions) ?? true
        shortcutRenewDays = try c.decodeIfPresent(Int.self, forKey: .shortcutRenewDays) ?? 3
        storeInstallMethod = try c.decodeIfPresent(StoreInstallMethod.self, forKey: .storeInstallMethod) ?? .native
        multiTaskEnabled = try c.decodeIfPresent(Bool.self, forKey: .multiTaskEnabled) ?? false
        multiTaskLimit = try c.decodeIfPresent(Int.self, forKey: .multiTaskLimit) ?? 2
        launchMode = try c.decodeIfPresent(ContainerLaunchMode.self, forKey: .launchMode) ?? .classic
        importProgressStyle = try c.decodeIfPresent(ImportProgressStyle.self, forKey: .importProgressStyle) ?? .dialog
        // 老版本存的是空串（自动发现），升级后统一补默认值；
        // 用户显式填过其它地址时原样保留。
        let decodedPeerIP = try c.decodeIfPresent(String.self, forKey: .overrideTunnelPeerIP) ?? ""
        overrideTunnelPeerIP = decodedPeerIP.isEmpty ? "10.7.0.1" : decodedPeerIP
        remoteServerIP = try c.decodeIfPresent(String.self, forKey: .remoteServerIP) ?? "10.7.0.1"
        deviceProbeTimeout = try c.decodeIfPresent(Int.self, forKey: .deviceProbeTimeout) ?? 8000
    }
}

/// 安装/刷新流程的步骤
enum InstallStep: Int, CaseIterable, Identifiable {
    case unpack, prepare, appID, profile, sign, package, transfer, install

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .unpack: return "解包 IPA"
        case .prepare: return "连接设备"
        case .appID: return "准备 App ID"
        case .profile: return "申请描述文件"
        case .sign: return "签名"
        case .package: return "重新打包"
        case .transfer: return "传输到设备"
        case .install: return "安装"
        }
    }
}