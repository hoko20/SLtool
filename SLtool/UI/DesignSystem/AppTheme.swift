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
    private let appearanceKey = "app.theme.appearance"

    /// 外观模式：自动跟随系统 / 固定浅色 / 固定深色。
    enum Appearance: String, CaseIterable, Identifiable {
        case auto, light, dark
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: return "自动"
            case .light: return "浅色"
            case .dark: return "深色"
            }
        }

        /// 映射给 preferredColorScheme：auto 传 nil 表示跟随系统。
        var colorScheme: ColorScheme? {
            switch self {
            case .auto: return nil
            case .light: return .light
            case .dark: return .dark
            }
        }
    }

    /// 深色底卡片不再用可调强度，改由系统语义色自动适配（见 card）。

    /// 图片背景蒙版默认颜色：白色；深色模式且用户没改色时自动用黑，见 imageScrim。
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
    /// 外观模式（自动 / 浅色 / 深色）。决定整个 App 走浅色还是深色。
    @Published var appearance: Appearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: appearanceKey) }
    }
    /// 自定义背景图片（nil 表示用纯色底色）。图片落在 Documents，不进 UserDefaults。
    @Published private(set) var backgroundImage: UIImage?
    /// 当前实际生效的是否深色。由根视图根据 environment colorScheme 同步（含自动模式跟随系统）。
    /// 不持久化：外观设置存 appearance，这里只是运行时的最终解析结果。
    @Published private(set) var isDark: Bool = false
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
        let storedAppearance = ud.string(forKey: "app.theme.appearance") ?? ""
        appearance = Appearance(rawValue: storedAppearance) ?? .auto
        // 冷启动即确定 isDark 初值，避免深色外观启动瞬间先闪一帧浅色：
        // auto 用系统当前 trait，light/dark 直接确定。之后 RootView 会再精确回填。
        switch appearance {
        case .auto: isDark = UITraitCollection.current.userInterfaceStyle == .dark
        case .light: isDark = false
        case .dark: isDark = true
        }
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

    /// 恢复默认（强调色 + 底色 + 图片背景 + 蒙版颜色/透明度 + 外观一起）。
    func reset() {
        accentHex = Self.defaultAccentHex
        backgroundHex = Self.defaultBackgroundHex
        imageScrimColorHex = Self.defaultImageScrimColorHex
        imageScrimOpacity = Self.defaultImageScrimOpacity
        appearance = .auto
        clearBackgroundImage()
        revision += 1
    }

    /// 修改外观模式并触发全局刷新。
    func setAppearance(_ value: Appearance) {
        guard value != appearance else { return }
        appearance = value
        revision += 1
    }

    /// 由根视图在 environment colorScheme 变化时回填：当前实际生效的是否深色。
    /// 外观=auto 时随系统；=light/dark 时 preferredColorScheme 已强制，environment 即目标值。
    func syncIsDark(_ dark: Bool) {
        guard dark != isDark else { return }
        isDark = dark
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
        .init(hex: "EFE8DA", name: "亚麻米"), // 替补墨黑位：温润暖中性浅色，和松绿协调
    ]

    /// 图片背景上的文字遮罩：让任意图片都能保证内容可读。
    /// 颜色与透明度均可在主题页自定义（默认白色 0.72）。
    /// 深色模式且用户没动过颜色时，自动用黑色而非默认白，避免深色主题反而盖白蒙版。
    var imageScrim: Color {
        let base: Color
        if imageScrimColorHex == Self.defaultImageScrimColorHex && isDark {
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

    /// 应用底色：浅色模式用用户选的底色（纸感）；深色模式用系统深色底。
    /// 注意这里只看 isDark（外观模式），不再按底色 hex 明暗判断——深色由外观开关统一控制。
    var background: Color {
        isDark ? Color(uiColor: .systemBackground) : Color(hex: backgroundHex)
    }

    /// 卡片色：浅色模式纯白；深色模式用系统 secondarySystemBackground，
    /// 与深色底有天然层次，不再需要手动调"卡片强度"。
    var card: Color {
        isDark ? Color(uiColor: .secondarySystemBackground) : Color.white
    }

    /// 主文字色：随外观模式切深 / 浅。
    var ink: Color { isDark ? Color.white : Color(hex: "252D27") }

    /// 次要文字色。
    var secondary: Color { isDark ? Color.white.opacity(0.7) : Color(hex: "8A928C") }

    /// 分隔线。
    var hairline: Color { isDark ? Color.white.opacity(0.12) : Color(hex: "ECEDE8") }

    /// 是否浅色（仅用于色盘/色块上叠黑白文字的判断，与外观模式无关）。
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
