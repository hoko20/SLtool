import SwiftUI
import UIKit

/// 全局主题：一款强调色驱动整个 App 的图标 / 按钮 / 背景。
///
/// 设计要点：
/// - 独立单例，主题色存在 UserDefaults（不塞进 Settings 的 Codable，老配置零回归）。
/// - accentHex 是唯一真值；其余配色全部由它派生，保证「一处修改、全局生效」。
/// - 默认值对齐签名注入工具的松绿（#2E6B54）与纸色（#F5F4EF），
///   首次升级的用户视觉零跳变。
/// - 改色更新 @Published accentHex/backgroundHex；根视图读 theme.accent 建立依赖，
///   主题变化时整条视图链重新求值，让所有 static 配色（SLTheme / SIPalette）读到新值，
///   同时保留导航栈状态（不强制重建整棵树）。revision 仅作变更计数备用。
final class AppTheme: ObservableObject {
    static let shared = AppTheme()

    /// 默认强调色：签名注入的松绿。
    static let defaultAccentHex = "2E6B54"
    /// 默认底色：签名注入的纸感暖白。
    static let defaultBackgroundHex = "F5F4EF"

    private let accentKey = "app.theme.accentHex"
    private let backgroundKey = "app.theme.backgroundHex"

    @Published var accentHex: String {
        didSet { UserDefaults.standard.set(accentHex, forKey: accentKey) }
    }
    @Published var backgroundHex: String {
        didSet { UserDefaults.standard.set(backgroundHex, forKey: backgroundKey) }
    }
    /// 每次改色自增，供根视图强制重建整棵视图树。
    @Published private(set) var revision: Int = 0

    private init() {
        let ud = UserDefaults.standard
        let storedAccent = ud.string(forKey: "app.theme.accentHex") ?? ""
        let storedBg = ud.string(forKey: "app.theme.backgroundHex") ?? ""
        accentHex = Self.validHex(storedAccent) ? storedAccent.uppercased() : Self.defaultAccentHex
        backgroundHex = Self.validHex(storedBg) ? storedBg.uppercased() : Self.defaultBackgroundHex
    }

    /// 修改强调色并触发全局刷新（无效 hex 直接忽略）。
    func setAccent(_ hex: String) {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        guard Self.validHex(clean), clean != accentHex else { return }
        accentHex = clean
        revision += 1
    }

    /// 修改底色并触发全局刷新。
    func setBackground(_ hex: String) {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        guard Self.validHex(clean), clean != backgroundHex else { return }
        backgroundHex = clean
        revision += 1
    }

    /// 恢复默认（强调色 + 底色一起）。
    func reset() {
        accentHex = Self.defaultAccentHex
        backgroundHex = Self.defaultBackgroundHex
        revision += 1
    }

    /// 预设强调色（与图1一致：默认松绿 / 黑 / 蓝 / 绿 / 黄 / 红）。
    static let presets: [String] = [
        defaultAccentHex, "000000", "2F6FDB", "34A853", "F5B400", "E5484D"
    ]
    /// 预设底色（纸色系）。
    static let backgroundPresets: [String] = [
        defaultBackgroundHex, "FFFFFF", "EEF1F4", "E8EDE9", "F2EBE3", "1C1C1E"
    ]

    static func validHex(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard text.count == 6 else { return false }
        return text.allSatisfy { $0.isHexDigit }
    }

    // MARK: - 派生色（一套强调色 → 深浅描边一整套）

    var accent: Color { Color(hex: accentHex) }

    /// 深一档：标题 / 按下态 / 阴影。
    var accentDeep: Color { Self.shade(accent, amount: -0.22) }

    /// 浅一档：选中底 / 分段控件底。
    var accentSoft: Color { Self.mix(accent, with: .white, ratio: 0.86) }

    /// 描边：比 soft 略深。
    var accentLine: Color { Self.mix(accent, with: .white, ratio: 0.66) }

    /// 应用底色（纸感）。
    var background: Color { Color(hex: backgroundHex) }

    /// 卡片色：底色很浅时用纯白，保证层次；深色底时用提亮色。
    var card: Color { Self.isLight(backgroundHex) ? Color.white : Self.mix(background, with: .white, ratio: 0.12) }

    /// 主文字色：随底色明暗自动切深 / 浅。
    var ink: Color { Self.isLight(backgroundHex) ? Color(hex: "252D27") : Color.white }

    /// 次要文字色。
    var secondary: Color { Self.isLight(backgroundHex) ? Color(hex: "8A928C") : Color.white.opacity(0.7) }

    /// 分隔线。
    var hairline: Color { Self.isLight(backgroundHex) ? Color(hex: "ECEDE8") : Color.white.opacity(0.12) }

    /// 是否浅色（用于自动切深/浅文字）。
    static func isLight(_ hex: String) -> Bool {
        let text = hex.replacingOccurrences(of: "#", with: "")
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return true }
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        // 相对亮度（sRGB 感知权重）
        return (0.299 * r + 0.587 * g + 0.114 * b) > 0.6
    }

    /// 颜色混合。
    static func mix(_ color: Color, with other: Color, ratio: CGFloat) -> Color {
        let a = UIColor(color)
        let b = UIColor(other)
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        a.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        b.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        return Color(uiColor: UIColor(red: ar + (br - ar) * ratio,
                                      green: ag + (bg - ag) * ratio,
                                      blue: ab + (bb - ab) * ratio,
                                      alpha: 1))
    }

    /// 加深（amount<0）/ 提亮（amount>0）。
    static func shade(_ color: Color, amount: CGFloat) -> Color {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        if amount < 0 {
            let k = 1 + amount
            return Color(uiColor: UIColor(red: r * k, green: g * k, blue: b * k, alpha: 1))
        }
        return mix(color, with: .white, ratio: amount)
    }

    // MARK: - RGB / Hex 互转（颜色选择器用）

    /// #RRGGBB → (r,g,b) 0...255
    static func rgb(from hex: String) -> (Int, Int, Int) {
        let text = hex.replacingOccurrences(of: "#", with: "")
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return (0, 0, 0) }
        return (Int((value >> 16) & 0xFF), Int((value >> 8) & 0xFF), Int(value & 0xFF))
    }

    /// (r,g,b) 0...255 → #RRGGBB
    static func hex(r: Int, g: Int, b: Int) -> String {
        String(format: "%02X%02X%02X",
               min(255, max(0, r)), min(255, max(0, g)), min(255, max(0, b)))
    }
}
