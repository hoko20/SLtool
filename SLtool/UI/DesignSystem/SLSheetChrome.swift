import SwiftUI

/// sheet 模态页统一外观：右上角「完成」关闭按钮 + 收紧标题与内容的距离。
///
/// 设计依据：
/// - iOS 人机界面规范里，模态 sheet 的关闭/完成动作放在**右上角**（trailing）；
///   只有「取消」类语义才放左上角（leading）。这与项目里既有 sheet
///   （容器设置、存储管理等）的 `.topBarTrailing { Button("完成") }` 一致。
/// - 默认 `.insetGrouped` 列表在 sheet 里，标题行和第一张卡片之间会有较大空白，
///   视觉上「标题和内容断开」。用 `.listSectionSpacing(.compact)` 收紧。
///
/// 用法：包在 sheet 内的 `NavigationStack` 内容视图上：
/// ```
/// NavigationStack {
///     CacheView()
///         .slSheetChrome()
/// }
/// ```
struct SLSheetChrome: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            // 收紧列表首个 section 与标题之间的距离（iOS 17+）。
            .listSectionSpacing(.compact)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
    }
}

extension View {
    /// 给以 sheet 形式弹出的页面加统一「完成」按钮并收紧顶部留白。
    func slSheetChrome() -> some View {
        modifier(SLSheetChrome())
    }
}
