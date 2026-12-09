import SwiftUI

/// 兼容旧名称。分享面板统一走 `SLShareSheet` 的 `SLShareItem` 方案：
/// 用 `.sheet(item:)` 呈现，数据随面板一次到位，避免首次点击时面板空白。
typealias ActivityShareSheet = SLShareSheet
