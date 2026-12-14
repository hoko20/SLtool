import SwiftUI
import UIKit

enum SLTheme {
    /// 全局强调色及其派生色，统一从 AppTheme 读取（主题设置里一处修改、全局生效）。
    static var accent: Color { AppTheme.shared.accent }
    static var accentSoft: Color { AppTheme.shared.accent.opacity(0.12) }
    static var accentDeep: Color { AppTheme.shared.accentDeep }
    static var accentLine: Color { AppTheme.shared.accentLine }
    /// 语义色保持各自含义，不随强调色漂移。
    static let warning = Color(red: 0.95, green: 0.60, blue: 0.16)
    static let danger = Color(red: 0.90, green: 0.28, blue: 0.32)
    static let success = Color(red: 0.20, green: 0.72, blue: 0.47)

    /// 底色 / 卡片随主题底色切换（默认系统分组底 → 现在默认纸色，与签名注入一致）。
    static var background: Color { AppTheme.shared.background }
    static var card: Color { AppTheme.shared.card }
    static var tertiary: Color { Color(uiColor: .tertiaryLabel) }
}

/// HDtool-main 的单色卡片视觉语言：浅灰底 / 白卡片 / 黑字。
/// 只用于应用列表、文件夹列表、缓存清理列表，不改全局 SLTheme，避免影响宿主其它页面。
enum HDPalette {
    static let background = Color(hex: "#F2F2F6")
    static let card = Color.white
    static let ink = Color(hex: "#121216")
    static let secondary = Color(hex: "#8A8A90")
    static let tertiary = Color(hex: "#B7B7BE")
    static let selected = Color(hex: "#E8E8ED")
    static let placeholder = Color(hex: "#EEEFF2")
    static let separator = Color(hex: "#E9E9EE")
    static let warning = Color(hex: "#B4692C")
    static let danger = Color(hex: "#C0453B")
}

extension Color {
    /// "#RRGGBB" / "RRGGBB" → Color。解析失败时回退到松绿字面色，
    /// 避免旧记录里的脏值把整张卡片画成透明。
    ///
    /// 注意：默认 fallback 绝不能引用 SLTheme.accent / AppTheme.shared.accent。
    /// 因为 AppTheme.accent 本身是 Color(hex: accentHex)（不传 fallback），
    /// 一旦默认值指回 SLTheme.accent 就会形成
    ///   Color(hex:) → SLTheme.accent → AppTheme.accent → Color(hex:)
    /// 的无限递归，启动时 .tint(theme.accent) 立即栈溢出闪退（0.6.393 事故）。
    /// 这里用字面构造，彻底断开环。
    init(hex: String, fallback: Color = Color(red: 0.18, green: 0.42, blue: 0.33)) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else {
            self = fallback
            return
        }
        self.init(red: Double((value >> 16) & 0xFF) / 255,
                  green: Double((value >> 8) & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
    }
}

enum SLIcon {
    /// SF Symbol 名字写错时不会渲染成空白，而是回退到一个基础图形
    static func image(_ name: String, fallback: String = "circle.fill") -> Image {
        if UIImage(systemName: name) != nil {
            return Image(systemName: name)
        }
        return Image(systemName: fallback)
    }
}

struct SLCard<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

struct SLSectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(SLTheme.tertiary)
            .textCase(.uppercase)
            .padding(.horizontal, 4)
    }
}

struct SLBadge: View {
    let text: String
    var color: Color = SLTheme.accent

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.14), in: Capsule())
    }
}

struct SLPrimaryButton: View {
    let title: String
    var systemImage: String?
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 15, weight: .semibold))
                }
                Text(title).font(.system(size: 16, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .foregroundStyle(.white)
            .background(enabled ? SLTheme.accent : Color(uiColor: .systemGray3),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

struct SLEmptyState: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            SLIcon.image(icon)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(SLTheme.accent)
                .padding(.bottom, 2)
            Text(title).font(.system(size: 17, weight: .semibold))
            Text(message)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 20)
    }
}

struct SLAppIcon: View {
    var data: Data? = nil
    /// 已经解码好的图标（容器缩略图走这里，避免每次渲染再解一遍 Data）
    var image: UIImage? = nil
    var size: CGFloat = 52

    private var resolvedImage: UIImage? {
        if let image { return image }
        guard let data else { return nil }
        return UIImage(data: data)
    }

    var body: some View {
        Group {
            if let resolvedImage = resolvedImage {
                Image(uiImage: resolvedImage)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [SLTheme.accent.opacity(0.85), SLTheme.accent.opacity(0.45)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Text("SL")
                        .font(.system(size: size * 0.36, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }
}