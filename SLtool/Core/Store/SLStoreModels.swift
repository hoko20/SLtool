import Foundation

// MARK: - 商店模型
//
// 只描述「从 Apple 公开目录拿到的应用信息」。字段刻意做小，够搜索/详情/下载用即可，
// 不引入 ipadn 那套深度耦合的类型体系。与签名账号、下载账号存储完全无关。

/// 搜索平台。App Store 的 entity 与 limit 参数随平台变化。
enum SLStorePlatform: String, Codable, CaseIterable, Identifiable, Hashable {
    case iphone, ipad, tv, mac

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iphone: return "iPhone"
        case .ipad: return "iPad"
        case .tv: return "Apple TV"
        case .mac: return "Mac"
        }
    }

    /// itunes.apple.com/search 的 entity 值
    var searchEntity: String {
        switch self {
        case .iphone: return "software"
        case .ipad: return "iPadSoftware"
        case .tv: return "tvSoftware"
        case .mac: return "macSoftware"
        }
    }
}

/// 一个商店应用。字段对齐 itunes lookup/search 返回，够 UI 与下载用。
struct SLStoreApp: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var bundleID = ""
    var version = ""
    var iconURL: URL?
    var description = ""
    var category = ""
    var size: Int64 = 0
    var price = ""
    var priceValue: Double?
    var currency: String?
    var rating: Double = 0
    var minimumOS = ""
    var externalVersionID: String?
    var sellerURL: URL?
    /// 公开目录里查不到（已下架），但用 App ID 仍可能通过已购下载
    var delisted = false

    var isFree: Bool { price.isEmpty || priceValue == 0 || price == "免费" }
    var priceLabel: String { isFree ? "免费" : price }

    var displayName: String { name.isEmpty ? (bundleID.isEmpty ? id : bundleID) : name }

    var sizeText: String {
        guard size > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

/// 搜索条件：关键词、App ID（可带版本 ID）、榜单。
enum SLStoreQuery: Equatable {
    case keyword(String)
    case appID(String, versionID: String?)
    case chart(SLStoreChart)

    static func parse(_ input: String) -> SLStoreQuery? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // App Store 链接：apps.apple.com/.../id1234567890
        if let url = URL(string: text), let host = url.host?.lowercased(),
           host == "apps.apple.com" || host.hasSuffix(".apps.apple.com") {
            for part in url.pathComponents where part.hasPrefix("id") {
                let digits = part.dropFirst(2)
                if digits.count > 2, digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
                    return .appID(String(digits), versionID: nil)
                }
            }
        }
        // 纯数字（1~2 段，第二段视为版本 ID）
        let parts = text.components(separatedBy: CharacterSet(charactersIn: " ,，:/+\t\n")).filter { !$0.isEmpty }
        if (1...2).contains(parts.count), parts.allSatisfy({ $0.allSatisfy({ $0.isASCII && $0.isNumber }) }) {
            return .appID(parts[0], versionID: parts.count == 2 ? parts[1] : nil)
        }
        return .keyword(text)
    }
}

enum SLStoreChart: String, Codable, CaseIterable, Identifiable, Hashable {
    case free, paid, grossing

    var id: String { rawValue }
    var title: String {
        switch self {
        case .free: return "免费榜"
        case .paid: return "付费榜"
        case .grossing: return "畅销榜"
        }
    }
    /// Apple RSS 榜单类型
    var rssType: String {
        switch self {
        case .free: return "topfreeapplications"
        case .paid: return "toppaidapplications"
        case .grossing: return "topgrossingapplications"
        }
    }
}

/// 一个历史版本条目。
struct SLStoreVersion: Codable, Identifiable, Hashable, Sendable {
    var id: String          // Apple external version id（构建 ID）
    var version: String
    var date: String
    var size: Int64 = 0
    var releaseNotes = ""
    /// 来源提供的 CFBundleVersion；公开历史接口通常不带，缺失时用构建 ID 展示。
    var build = ""

    var sizeText: String {
        guard size > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var buildText: String {
        var parts: [String] = []
        if !build.isEmpty { parts.append("Build \(build)") }
        if !id.isEmpty { parts.append("Build ID \(id)") }
        return parts.joined(separator: " · ")
    }
}

/// 搜索/浏览的上下文（地区 + 平台）。
struct SLStoreContext: Codable, Equatable {
    var country = "CN"
    var platform: SLStorePlatform = .iphone
}

/// 浏览层的错误，给用户看的文案。
enum SLStoreError: LocalizedError {
    case badURL
    case emptyResult
    case network(String)
    case delisted

    var errorDescription: String? {
        switch self {
        case .badURL: return "接口地址错误"
        case .emptyResult: return "没有找到应用"
        case .network(let msg):
            if msg.contains("502") || msg.contains("503") || msg.contains("504") {
                return "服务暂时不可用（\(msg)），已尝试备用接口，请稍后重试。"
            }
            return "网络请求失败：\(msg)"
        case .delisted: return "该应用已从商店下架"
        }
    }
}
