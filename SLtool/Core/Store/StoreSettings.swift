import Foundation
import Combine

// MARK: - 商店 / IPA 下载相关设置
//
// 这些设置只服务于「商店获取链」，与签名、容器、续签的设置完全分开。
// 集中放在商店页右上角的设置入口里，用户不用去全局设置里翻。
// 持久化走 Store（Application Support 下的小 JSON），不进钥匙串——
// 这里不含任何凭据，只是地址与偏好。

struct StoreSettings: Codable {
    /// SAP 运行时 zip 下载地址。默认直接填入内置托管地址，可直接改；不再有「留空=用默认」的隐式逻辑。
    var runtimeURL = StoreAuthEngine.builtinRuntimeURL

    /// 下载 IPA 时的商店地区（两位码），如 CN / US / JP
    var country = "CN"

    /// 默认平台
    var platform: SLStorePlatform = .iphone

    /// 下载失败自动重试次数
    var retryCount = 2

    /// 单次请求超时（秒）
    var timeoutSeconds = 30

    /// 是否仅在 Wi-Fi 下下载 IPA / 运行时
    var wifiOnly = false

    /// 下载完成后自动用当前签名证书安装
    var autoInstall = true

    /// 是否启用分段并发下载（Range 多连接 + 断点续传）。CDN 不支持 Range 时自动回退单连接。
    var segmentedDownload = true

    /// 分段下载并发连接数（2–16）
    var downloadConnections = 6

    /// 增量更新：本地已有同 App 旧包、且 CDN 支持 Range 时，只下载 ZIP 变化切片。
    /// 省流量不足 30% 或任何校验失败都会自动回退全量下载。
    var incrementalUpdate = true

    /// OTA 备用安装的 HTTPS manifest 网关模板。
    /// itms-services 强制 manifest 走 https，本机 http 服务无法直接当 manifest 地址，
    /// 需一个用户自选的 https 网关把本机 IPA 地址包成 plist。支持 {ipa} 占位符；
    /// 留空表示未启用 OTA 安装（不会生成假链接）。不预置任何第三方地址，避免隐式外发数据。
    var otaManifestGateway = ""

    // MARK: - 追剧 APP 资源站
    // 独立的第三方资源接口，与 Apple 目录 / 下载账号无关，全部可在商店设置里改。

    /// 列表接口模板，占位符：{id} 分类、{page} 页码、{sort} 排序。
    var dramaListTemplate = "https://gd.hseon.cn/index.php/api/AppSet/categoryArticle?id={id}&page={page}&sortType={sort}"
    /// 详情接口模板，占位符：{id} 文章 ID、{token} 访问令牌。
    var dramaDetailTemplate = "https://gd.hseon.cn/index.php/api/AppSet/articleDetail?id={id}&token={token}"
    /// 默认分类 ID（列表接口 {id}）。
    var dramaCategoryID = "2"
    /// 默认排序值（列表接口 {sort}）。
    var dramaSort = "update"
    /// 详情接口令牌（{token}）。
    var dramaToken = "d935586a-a70e-436f-9ff4-2a2d89f98add"
    /// 封面相对路径拼接用的站点根地址（cover 以 / 开头时拼在它后面）。
    var dramaBaseURL = "https://gd.hseon.cn"

    /// 追剧接口默认值，用于「恢复默认」。
    static let defaultDramaListTemplate = "https://gd.hseon.cn/index.php/api/AppSet/categoryArticle?id={id}&page={page}&sortType={sort}"
    static let defaultDramaDetailTemplate = "https://gd.hseon.cn/index.php/api/AppSet/articleDetail?id={id}&token={token}"
    static let defaultDramaCategoryID = "2"
    static let defaultDramaSort = "update"
    static let defaultDramaToken = "d935586a-a70e-436f-9ff4-2a2d89f98add"
    static let defaultDramaBaseURL = "https://gd.hseon.cn"

    /// 把列表模板替换成具体 URL。缺占位符时用当前配置值兜底。
    func dramaListURL(page: Int) -> URL? {
        let raw = dramaListTemplate
            .replacingOccurrences(of: "{id}", with: dramaCategoryID)
            .replacingOccurrences(of: "{page}", with: String(page))
            .replacingOccurrences(of: "{sort}", with: dramaSort)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: raw)
    }

    /// 把详情模板替换成具体 URL。
    func dramaDetailURL(id: Int) -> URL? {
        let raw = dramaDetailTemplate
            .replacingOccurrences(of: "{id}", with: String(id))
            .replacingOccurrences(of: "{token}", with: dramaToken)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: raw)
    }

    /// 封面地址：绝对路径直接用，相对路径拼到站点根。
    func dramaCoverURL(_ cover: String) -> URL? {
        let text = cover.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return URL(string: text) }
        let root = dramaBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = text.hasPrefix("/") ? text : "/" + text
        return URL(string: root + path)
    }

    /// 校验输入的下载地址是否合法（http/https），避免用户粘贴错格式
    var hasValidRuntimeURL: Bool {
        let text = trimmedRuntimeURL
        guard !text.isEmpty, let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// 去除首尾空白的地址。设置里默认就是内置地址，不会为空（除非用户手动清空）。
    var trimmedRuntimeURL: String {
        runtimeURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 显式无参构造：自定义了 init(from:) 后 Swift 不再合成 init()，这里补回。
    init() {}

    // 自定义解码：老版本配置文件没有「追剧」这些新字段，合成解码会整份失败、
    // 导致 Store.read 把旧配置当损坏文件改名并丢弃（用户所有商店设置蒸发）。
    // decodeIfPresent + 默认值保证缺字段时零回归。
    enum CodingKeys: String, CodingKey {
        case runtimeURL, country, platform, retryCount, timeoutSeconds, wifiOnly, autoInstall
        case segmentedDownload, downloadConnections, incrementalUpdate, otaManifestGateway
        case dramaListTemplate, dramaDetailTemplate, dramaCategoryID, dramaSort, dramaToken, dramaBaseURL
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runtimeURL = (try? c.decodeIfPresent(String.self, forKey: .runtimeURL)) ?? StoreAuthEngine.builtinRuntimeURL
        country = (try? c.decodeIfPresent(String.self, forKey: .country)) ?? "CN"
        platform = (try? c.decodeIfPresent(SLStorePlatform.self, forKey: .platform)) ?? .iphone
        retryCount = (try? c.decodeIfPresent(Int.self, forKey: .retryCount)) ?? 2
        timeoutSeconds = (try? c.decodeIfPresent(Int.self, forKey: .timeoutSeconds)) ?? 30
        wifiOnly = (try? c.decodeIfPresent(Bool.self, forKey: .wifiOnly)) ?? false
        autoInstall = (try? c.decodeIfPresent(Bool.self, forKey: .autoInstall)) ?? true
        segmentedDownload = (try? c.decodeIfPresent(Bool.self, forKey: .segmentedDownload)) ?? true
        downloadConnections = (try? c.decodeIfPresent(Int.self, forKey: .downloadConnections)) ?? 6
        incrementalUpdate = (try? c.decodeIfPresent(Bool.self, forKey: .incrementalUpdate)) ?? true
        otaManifestGateway = (try? c.decodeIfPresent(String.self, forKey: .otaManifestGateway)) ?? ""
        dramaListTemplate = (try? c.decodeIfPresent(String.self, forKey: .dramaListTemplate)) ?? Self.defaultDramaListTemplate
        dramaDetailTemplate = (try? c.decodeIfPresent(String.self, forKey: .dramaDetailTemplate)) ?? Self.defaultDramaDetailTemplate
        dramaCategoryID = (try? c.decodeIfPresent(String.self, forKey: .dramaCategoryID)) ?? Self.defaultDramaCategoryID
        dramaSort = (try? c.decodeIfPresent(String.self, forKey: .dramaSort)) ?? Self.defaultDramaSort
        dramaToken = (try? c.decodeIfPresent(String.self, forKey: .dramaToken)) ?? Self.defaultDramaToken
        dramaBaseURL = (try? c.decodeIfPresent(String.self, forKey: .dramaBaseURL)) ?? Self.defaultDramaBaseURL
    }
}

/// 商店设置的共享仓库。ObservableObject 让设置页与登录页实时联动。
final class StoreSettingsStore: ObservableObject {
    static let shared = StoreSettingsStore()
    private static let storeName = "store-settings"

    @Published var settings: StoreSettings {
        didSet { persist() }
    }

    private init() {
        var loaded = Store.shared.read(StoreSettings.self, from: Self.storeName) ?? StoreSettings()
        // 迁移旧版本：过去留空表示用内置地址，且曾存过 SHA256。现在默认地址直接写入、校验字段移除。
        if loaded.runtimeURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            loaded.runtimeURL = StoreAuthEngine.builtinRuntimeURL
        }
        settings = loaded
    }

    private func persist() {
        Store.shared.write(settings, to: Self.storeName)
    }

    func reset() {
        settings = StoreSettings()
    }
}
