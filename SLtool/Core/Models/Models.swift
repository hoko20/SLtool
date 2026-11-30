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

    var id: String { bundleIdentifier }

    var daysLeft: Int {
        max(0, Calendar.current.dateComponents([.day], from: Date(), to: expiresAt).day ?? 0)
    }

    var isExpiringSoon: Bool { daysLeft <= 2 }

    var isCurrentApp: Bool { isSelf == true }
}

/// 安装/刷新任务（用于列表内联显示进度）
struct InstallTask: Identifiable {
    enum Kind: Equatable {
        case install(URL)
        case refresh(InstalledApp)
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

/// 用户设置
struct Settings: Codable {
    var anisetteServer: String = "https://ani.sidestore.io"
    var anisetteListURL: String = Settings.defaultAnisetteListURL
    var pinnedAnisetteServer: String = ""
    /// 从服务器 /v3/client_info 同步来的 clientInfo / userAgent 覆盖（JSON）
    var anisetteOverrides: String = ""
    var xcodeVersion: String = "26.0 (26A242)"
    var useLocalVPN: Bool = true
    /// 是否启用 App 内 EMProxy；SideStore 默认关闭，交给 LocalDevVPN 的真实隧道
    var enableEMP: Bool = false
    /// DDI 下载镜像前缀（空 = 直连 GitHub）
    var ddiMirrorPrefix: String = ""
    /// 自身续签用的 IPA 下载地址（空 = 用当前包重新签名）
    var selfUpdateURL: String = ""
    /// 自身签名标识的团队后缀。留空 = 自动用当前登录 Apple ID 的团队 ID。
    /// 生成 com.hoko20.SLtool.<团队ID>（与 SideStore 的 9401 后缀规则一致），
    /// 标识固定、刷新时覆盖安装；也可直接粘贴设备上已装的完整标识原样使用。
    var selfBundleIDTeam: String = ""
    /// 安装时移除应用扩展（每个扩展会占用一个 App ID）
    var stripExtensions: Bool = true
    var overrideTunnelPeerIP: String = ""
    var remoteServerIP: String = "10.7.0.1"
    var deviceProbeTimeout: Int = 8000

    static let selfBaseBundleID = "com.hoko20.SLtool"

    /// 自身签名的固定 Bundle ID，默认「基础标识 + 团队 ID」，与 SideStore 的
    /// 9401 冲突后缀规则一致（图1：com.hoko20.SLtool.PJP25LQZX9）。
    /// - cleaned 含基础标识（用户粘贴了完整标识）→ 原样使用
    /// - 否则视为团队 ID → 基础标识 + "." + 团队 ID
    /// - 团队 ID 为空 → 仅返回基础标识（未登录时的兜底）
    static func selfBundleID(team raw: String?) -> String {
        let cleaned = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !cleaned.isEmpty else { return selfBaseBundleID }
        if cleaned.contains(selfBaseBundleID) {
            return cleaned
        }
        return selfBaseBundleID + "." + cleaned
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
        anisetteServer = try c.decodeIfPresent(String.self, forKey: .anisetteServer) ?? "https://ani.sidestore.io"
        anisetteListURL = try c.decodeIfPresent(String.self, forKey: .anisetteListURL) ?? Settings.defaultAnisetteListURL
        pinnedAnisetteServer = try c.decodeIfPresent(String.self, forKey: .pinnedAnisetteServer) ?? ""
        anisetteOverrides = try c.decodeIfPresent(String.self, forKey: .anisetteOverrides) ?? ""
        xcodeVersion = try c.decodeIfPresent(String.self, forKey: .xcodeVersion) ?? "26.0 (26A242)"
        useLocalVPN = try c.decodeIfPresent(Bool.self, forKey: .useLocalVPN) ?? true
        enableEMP = try c.decodeIfPresent(Bool.self, forKey: .enableEMP) ?? false
        ddiMirrorPrefix = try c.decodeIfPresent(String.self, forKey: .ddiMirrorPrefix) ?? ""
        selfUpdateURL = try c.decodeIfPresent(String.self, forKey: .selfUpdateURL) ?? ""
        // 兼容旧键：此前叫 bundleIDPrefix（前缀式），现改为 selfBundleIDTeam（团队后缀）
        if let team = try c.decodeIfPresent(String.self, forKey: .selfBundleIDTeam) {
            selfBundleIDTeam = team
        } else {
            // CodingKeys 自动合成不含旧键，用 AnyCodingKey 桥接读取旧存档
            struct LegacyKey: CodingKey {
                var stringValue: String
                var intValue: Int? { nil }
                init(stringValue: String) { self.stringValue = stringValue }
                init?(intValue: Int) { return nil }
            }
            selfBundleIDTeam = (try? c.decodeIfPresent(String.self, forKey: LegacyKey(stringValue: "bundleIDPrefix"))) ?? ""
        }
        stripExtensions = try c.decodeIfPresent(Bool.self, forKey: .stripExtensions) ?? true
        overrideTunnelPeerIP = try c.decodeIfPresent(String.self, forKey: .overrideTunnelPeerIP) ?? ""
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