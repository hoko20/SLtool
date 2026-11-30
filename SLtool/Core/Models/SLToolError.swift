import Foundation

enum SLToolError: LocalizedError {
    case message(String)
    case notSignedIn
    case noTeam
    case noCertificate
    case pairingMissing
    case deviceUnavailable(String)
    /// 原始 Bundle ID 已被其他账号占用，附带建议的「原始ID.团队ID」标识供用户选择
    case bundleIDOccupied(original: String, suggested: String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .notSignedIn: return "请先登录 Apple ID"
        case .noTeam: return "没有可用的开发团队"
        case .noCertificate: return "证书不可用，请先在设置中重新创建证书"
        case .pairingMissing: return "请先导入配对文件"
        case .deviceUnavailable(let text): return text
        case .bundleIDOccupied(let original, let suggested):
            return "标识 \(original) 已被其他账号占用。可改用 \(suggested) 重新安装。"
        }
    }
}