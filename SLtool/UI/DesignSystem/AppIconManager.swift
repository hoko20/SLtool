import UIKit

/// 备用应用图标切换（主题设置页用）。
/// 名称与 Info.plist 的 CFBundleAlternateIcons 键一致；nil 表示恢复默认图标。
enum AppIconManager {
    enum Icon: String, CaseIterable, Identifiable {
        case `default` = "Default"
        case pine = "Pine"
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
            case .default: return "默认"
            case .pine: return "松绿"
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
    }

    static var current: Icon {
        guard let name = UIApplication.shared.alternateIconName else { return .default }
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
