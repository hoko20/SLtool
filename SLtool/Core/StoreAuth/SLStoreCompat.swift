import Foundation

// MARK: - iPadn 移植兼容层
//
// 商店 Apple 登录链（SAP 设备验证 + authenticate）从 iPadn 2.3.5 移植而来。
// 这个文件收敛从 ipadn 借用的基础符号，让移植代码尽量少改动。
// 只服务于商店获取链，不碰签名/续签账号体系。

/// 兼容 ipadn 源码里的 ToolError 名字——复用 SLtool 已有的错误类型。
typealias ToolError = SLToolError

/// 非 2xx 响应，保留类型以区分状态码（对齐 ipadn 的 HTTPStatusError）。
struct SLHTTPStatusError: LocalizedError {
    let code: Int
    var errorDescription: String? { "HTTP \(code)" }
}

/// 从 plist 字典安全取字符串（NSNumber 也转字符串）。
func plistString(_ value: Any?) -> String {
    guard let value = value else { return "" }
    if let string = value as? String { return string }
    if let number = value as? NSNumber { return number.stringValue }
    return ""
}
