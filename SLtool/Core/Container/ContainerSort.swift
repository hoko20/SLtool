import Foundation

/// 容器应用列表的排序方式，与 LiveContainer 的排序菜单一一对应：
/// 默认 / 名称升序 / 名称降序 / 上次打开 / 安装时间 / 自定义
enum ContainerSortOrder: String, CaseIterable, Identifiable {
    case `default`
    case nameAscending
    case nameDescending
    case lastOpened
    case installTime
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .default: return "默认"
        case .nameAscending: return "名称升序"
        case .nameDescending: return "名称降序"
        case .lastOpened: return "上次打开"
        case .installTime: return "安装时间"
        case .custom: return "自定义"
        }
    }

    var icon: String {
        switch self {
        case .default: return "ellipsis"
        case .nameAscending: return "chevron.down"
        case .nameDescending: return "chevron.up"
        case .lastOpened: return "clock"
        case .installTime: return "hand.point.up.left.fill"
        case .custom: return "list.bullet"
        }
    }

    /// 只有自定义排序才允许在菜单里手动上移 / 下移
    var allowsManualMove: Bool { self == .custom }

    func apply(to apps: [ContainerApp]) -> [ContainerApp] {
        switch self {
        case .default:
            // 与导入顺序一致：最近导入的排前面
            return apps
        case .nameAscending:
            return apps.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        case .nameDescending:
            return apps.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedDescending
            }
        case .lastOpened:
            // 从没打开过的排最后（用导入时间兜底，避免顺序随机跳动）
            return apps.sorted {
                let lhs = $0.lastOpenedAt ?? .distantPast
                let rhs = $1.lastOpenedAt ?? .distantPast
                if lhs == rhs { return $0.importedAt > $1.importedAt }
                return lhs > rhs
            }
        case .installTime:
            return apps.sorted { $0.importedAt > $1.importedAt }
        case .custom:
            // 没被手动摆过的记录排在后面，按导入时间稳定兜底
            return apps.sorted {
                let lhs = $0.manualIndex ?? Int.max
                let rhs = $1.manualIndex ?? Int.max
                if lhs == rhs { return $0.importedAt > $1.importedAt }
                return lhs < rhs
            }
        }
    }
}
