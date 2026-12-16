import UIKit

/// 备用应用图标切换（主题设置页用）。
/// 名称与 Info.plist 的 CFBundleAlternateIcons 键一致；nil 表示恢复默认图标。
enum AppIconManager {
    enum Icon: String, CaseIterable, Identifiable {
        // 松绿即默认图标（主图标资源已换成松绿），排在第一位。
        // 原 Pine 备用项与默认完全重复，已从列表移除；Info.plist 仍保留 Pine 注册，
        // 老用户此前若切到 Pine，current 读到 "Pine" 时回落到 .default，视觉一致。
        case `default` = "Default"
        case blue = "Blue"
        case gold = "Gold"
        case rose = "Rose"
        case cyan = "Cyan"
        case peach = "Peach"
        case violet = "Violet"
        case star = "Star"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .default: return "松绿"
            case .blue: return "海蓝"
            case .gold: return "暖金"
            case .rose: return "玫红"
            case .cyan: return "赛博青"
            case .peach: return "蜜桃粉"
            case .violet: return "罗兰紫"
            case .star: return "星蓝"
            }
        }

        /// Info.plist 里注册的 alternate 名称；默认图标用 nil。
        var alternateName: String? {
            self == .default ? nil : rawValue
        }

        /// 设置页缩略图用的真实图标图片名（都在 bundle 根目录）。
        /// 直接显示真实图标，用户一眼能认出每款颜色。
        var thumbnailImageName: String {
            switch self {
            case .default: return "icon-default"   // 主图标（松绿）的 256px 缩略图
            case .blue: return "icon-blue"
            case .gold: return "icon-gold"
            case .rose: return "icon-rose"
            case .cyan: return "icon-cyan"
            case .peach: return "icon-peach"
            case .violet: return "icon-violet"
            case .star: return "icon-star"
            }
        }

        /// 从 bundle 取缩略图：优先 asset catalog，其次 bundle 根目录的裸 png。
        var thumbnailImage: UIImage? {
            let name = thumbnailImageName
            if let img = UIImage(named: name) { return img }
            guard let path = Bundle.main.path(forResource: name, ofType: "png") else { return nil }
            return UIImage(contentsOfFile: path)
        }
    }

    /// 实时读取系统当前正在使用的图标。
    /// alternateIconName == nil 表示用的是 asset catalog 里的主图标（.default），
    /// 不是任何一个备用图标；必须每次进页面都重新读，不能只靠本地缓存。
    static var current: Icon {
        guard let name = UIApplication.shared.alternateIconName else { return .default }
        // 松绿拆成默认后，老版本可能仍停在 "Pine" alternate；它和默认同为松绿，
        // 归到 .default 让勾选落在第一项，避免没有任何图标被选中。
        if name == "Pine" { return .default }
        return Icon(rawValue: name) ?? .default
    }

    /// setAlternateIconName 在 iOS 10.3+ 可用；项目最低 iOS 26，无需额外判断。
    static func set(_ icon: Icon, completion: ((Bool) -> Void)? = nil) {
        let name = icon.alternateName
        guard UIApplication.shared.supportsAlternateIcons else {
            completion?(false)
            return
        }
        // 已在目标图标则不重复请求，避免系统弹无谓的切换提示。
        if UIApplication.shared.alternateIconName == name {
            completion?(true)
            return
        }
        UIApplication.shared.setAlternateIconName(name) { error in
            completion?(error == nil)
        }
    }
}
