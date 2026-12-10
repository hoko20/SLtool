import SwiftUI

/// 兼容旧名称。分享面板统一走 `SLSharePresenter.present(_:)` 直接呈现，
/// 避免多层 sheet 嵌套导致首次点击空白；新代码不要再用这个别名。
typealias ActivityShareSheet = SLShareSheet
