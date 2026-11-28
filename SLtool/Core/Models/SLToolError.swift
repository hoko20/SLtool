import Foundation

enum SLToolError: LocalizedError {
    case message(String)
    case notSignedIn
    case noTeam
    case noCertificate
    case pairingMissing
    case deviceUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .notSignedIn: return "请先登录 Apple ID"
        case .noTeam: return "没有可用的开发团队"
        case .noCertificate: return "证书不可用，请先在设置中重新创建证书"
        case .pairingMissing: return "请先导入配对文件"
        case .deviceUnavailable(let text): return text
        }
    }
}