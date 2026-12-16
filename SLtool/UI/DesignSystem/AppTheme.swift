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
    /// 默认底色：LCSign 项目页的纸感暖白（截图像素采样 #F5F2ED）。
    static let defaultBackgroundHex = "F5F2ED"

    private let accentKey = "app.theme.accentHex"
    private let backgroundKey = "app.theme.backgroundHex"
    private let scrimColorKey = "app.theme.imageScrimColorHex"
    private let scrimOpacityKey = "app.theme.imageScrimOpacity"
    private let cardStrengthKey = "app.theme.cardStrength"

    /// 深色底时卡片的提亮强度（0...1）。越大卡片越亮、越不像"透"在背景里。
    /// 仅对深色底生效；浅色底卡片恒为纯白，不受此值影响。
    static let defaultCardStrength: Double = 0.22

    /// 图片背景蒙版默认颜色：白色（浅色底）/ 黑色由 isLight 自动决定，见 imageScrim。
    static let defaultImageScrimColorHex = "FFFFFF"
    /// 图片背景蒙版默认透明度：0.72（和旧版硬编码一致，首次升级观感零跳变）。
    static let defaultImageScrimOpacity: Double = 0.72

    @Published var accentHex: String {
        didSet { UserDefaults.standard.set(accentHex, forKey: accentKey) }
    }
    @Published var backgroundHex: String {
        didSet { UserDefaults.standard.set(backgroundHex, forKey: backgroundKey) }
    }
    /// 图片背景蒙版颜色（#RRGGBB）。用户可在主题页自定义，有默认值。
    @Published var imageScrimColorHex: String {
        didSet { UserDefaults.standard.set(imageScrimColorHex, forKey: scrimColorKey) }
    }
    /// 图片背景蒙版透明度 0...1。越低图片越清晰，越高文字越易读。
    @Published var imageScrimOpacity: Double {
        didSet { UserDefaults.standard.set(imageScrimOpacity, forKey: scrimOpacityKey) }
    }
    /// 深色底卡片提亮强度 0...1。默认 0.22，比旧的 0.12 更实，卡片层次更清楚。
    @Published var cardStrength: Double {
        didSet { UserDefaults.standard.set(cardStrength, forKey: cardStrengthKey) }
    }
    /// 自定义背景图片（nil 表示用纯色底色）。图片落在 Documents，不进 UserDefaults。
    @Published private(set) var backgroundImage: UIImage?
    /// 每次改色自增，供根视图强制重建整棵视图树。
    @Published private(set) var revision: Int = 0

    private let backgroundImageName = "app_theme_background.jpg"
    private var backgroundImageURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent(backgroundImageName)
    }

    private init() {
        let ud = UserDefaults.standard
        let storedAccent = ud.string(forKey: "app.theme.accentHex") ?? ""
        let storedBg = ud.string(forKey: "app.theme.backgroundHex") ?? ""
        accentHex = Self.validHex(storedAccent) ? storedAccent.uppercased() : Self.defaultAccentHex
        backgroundHex = Self.validHex(storedBg) ? storedBg.uppercased() : Self.defaultBackgroundHex
        let storedScrimColor = ud.string(forKey: "app.theme.imageScrimColorHex") ?? ""
        imageScrimColorHex = Self.validHex(storedScrimColor)
            ? storedScrimColor.uppercased() : Self.defaultImageScrimColorHex
        // UserDefaults 没存过或存了越界值，都回落到默认 0.72。
        let storedOpacity = ud.object(forKey: "app.theme.imageScrimOpacity") as? Double
        imageScrimOpacity = storedOpacity.map { (0...1).contains($0) ? $0 : Self.defaultImageScrimOpacity }
            ?? Self.defaultImageScrimOpacity
        let storedCard = ud.object(forKey: "app.theme.cardStrength") as? Double
        cardStrength = storedCard.map { (0...1).contains($0) ? $0 : Self.defaultCardStrength }
            ?? Self.defaultCardStrength
        // 冷启动恢复背景图片（本地文件，同步读取很快）
        if let url = backgroundImageURL, let img = UIImage(contentsOfFile: url.path) {
            backgroundImage = img
        }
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

    /// 修改底色并触发全局刷新。设纯色时会自动移除图片背景。
    func setBackground(_ hex: String) {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        guard Self.validHex(clean) else { return }
        let changed = clean != backgroundHex || backgroundImage != nil
        backgroundHex = clean
        if backgroundImage != nil { clearBackgroundImage() }
        if changed { revision += 1 }
    }

    /// 仅恢复默认强调色（底色 / 图片背景保持不变）。
    func resetAccent() {
        setAccent(Self.defaultAccentHex)
    }

    /// 恢复默认（强调色 + 底色 + 图片背景 + 蒙版颜色/透明度 + 卡片强度一起）。
    func reset() {
        accentHex = Self.defaultAccentHex
        backgroundHex = Self.defaultBackgroundHex
        imageScrimColorHex = Self.defaultImageScrimColorHex
        imageScrimOpacity = Self.defaultImageScrimOpacity
        cardStrength = Self.defaultCardStrength
        clearBackgroundImage()
        revision += 1
    }

    // MARK: - 图片背景

    /// 设置自定义背景图片（压缩为 jpeg 落盘）。传 nil 清除。
    func setBackgroundImage(_ image: UIImage?) {
        guard let url = backgroundImageURL else { return }
        if let image, let data = image.jpegData(compressionQuality: 0.82) {
            try? data.write(to: url, options: .atomic)
            backgroundImage = image
        } else {
            try? FileManager.default.removeItem(at: url)
            backgroundImage = nil
        }
        revision += 1
    }

    /// 清除图片背景，回到纯色底色。
    func clearBackgroundImage() {
        guard let url = backgroundImageURL else { return }
        try? FileManager.default.removeItem(at: url)
        if backgroundImage != nil {
            backgroundImage = nil
            revision += 1
        }
    }

    /// 预设强调色（与图1一致：默认松绿 / 黑 / 蓝 / 绿 / 黄 / 红）。
    static let presets: [String] = [
        defaultAccentHex, "000000", "2F6FDB", "34A853", "F5B400", "E5484D"
    ]

    /// 内置协调底色（新增一套低饱和、互相搭的配色，默认仍是 f5f4ef 纸色）。
    /// 只在这里挑选，避免用户自定义乱配导致整体不协调。
    struct BackgroundPreset: Identifiable, Hashable {
        let hex: String
        let name: String
        var id: String { hex }
    }
    static let backgroundPresets: [BackgroundPreset] = [
        .init(hex: defaultBackgroundHex, name: "经典纸色"), // 默认：暖白纸感 #F5F2ED
        .init(hex: "F5F4EF", name: "暖白纸"),
        .init(hex: "FFFFFF", name: "纯白"),
        .init(hex: "F2F4F6", name: "雾灰"),
        .init(hex: "E8EDE9", name: "青瓷"),
        .init(hex: "F2EBE3", name: "暖杏"),
        .init(hex: "EDE8F0", name: "淡紫"),
        .init(hex: "E6EDF2", name: "远山蓝"),
        .init(hex: "1C1C1E", name: "墨黑"),
    ]

    /// 图片背景上的文字遮罩：让任意图片都能保证内容可读。
    /// 颜色与透明度均可在主题页自定义（默认值：浅色底白 0.72 / 深色底黑 0.55）。
    /// 深色底且用户没动过颜色时，自动用黑色而非用户设置的白色，避免深色主题反而盖白蒙版。
    var imageScrim: Color {
        let base: Color
        if imageScrimColorHex == Self.defaultImageScrimColorHex && !Self.isLight(backgroundHex) {
            // 仍是默认白、但切到了深色底 → 自动改黑，兼容旧行为。
            base = .black
        } else {
            base = Color(hex: imageScrimColorHex)
        }
        return base.opacity(imageScrimOpacity)
    }

    /// 修改蒙版颜色并触发全局刷新。
    func setImageScrimColor(_ hex: String) {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        guard Self.validHex(clean), clean != imageScrimColorHex else { return }
        imageScrimColorHex = clean
        revision += 1
    }

    /// 修改蒙版透明度并触发全局刷新。
    func setImageScrimOpacity(_ value: Double) {
        let clamped = min(1, max(0, value))
        guard abs(clamped - imageScrimOpacity) > 0.001 else { return }
        imageScrimOpacity = clamped
        revision += 1
    }

    /// 蒙版颜色恢复默认、透明度恢复默认。
    func resetImageScrim() {
        let colorChanged = imageScrimColorHex != Self.defaultImageScrimColorHex
        let opacityChanged = abs(imageScrimOpacity - Self.defaultImageScrimOpacity) > 0.001
        imageScrimColorHex = Self.defaultImageScrimColorHex
        imageScrimOpacity = Self.defaultImageScrimOpacity
        if colorChanged || opacityChanged { revision += 1 }
    }

    /// 修改深色底卡片强度并触发全局刷新。
    func setCardStrength(_ value: Double) {
        let clamped = min(1, max(0, value))
        guard abs(clamped - cardStrength) > 0.001 else { return }
        cardStrength = clamped
        revision += 1
    }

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

    /// 卡片色：底色很浅时用纯白，保证层次；深色底时按用户可调强度提亮，
    /// 默认 0.22（旧的固定 0.12 和墨黑底太接近，看着像透明）。
    var card: Color {
        Self.isLight(backgroundHex) ? Color.white : Self.mix(background, with: .white, ratio: cardStrength)
    }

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
