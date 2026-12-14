import SwiftUI

/// 全局页面背景：优先显示用户设置的图片背景（+ 可读性蒙版），否则用主题纯色底色。
///
/// 设计要点：
/// - 订阅 AppTheme，主题底色 / 背景图片一变就重绘（解决「设置不生效」）。
/// - 用一个 ViewModifier 封装，供所有页面 `.modifier(SLPageBackground())` 统一调用；
///   这样图片背景全局生效，不必在 49 处页面各写一套判断。
/// - 图片用 scaledToFill 铺满并忽略安全区，上面盖一层随明暗自适应的蒙版保证文字可读。
struct SLPageBackground: ViewModifier {
    @EnvironmentObject private var theme: AppTheme

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    if let image = theme.backgroundImage {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .ignoresSafeArea()
                        theme.imageScrim.ignoresSafeArea()
                    } else {
                        theme.background.ignoresSafeArea()
                    }
                }
            }
    }
}

extension View {
    /// 应用全局主题背景（纯色底色或自定义图片背景）。
    func slPageBackground() -> some View {
        modifier(SLPageBackground())
    }
}
