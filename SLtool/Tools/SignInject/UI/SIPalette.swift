import SwiftUI

/// 签名注入工具专属的「青瓷」单色视觉语言（参考 LCSign：A single shade of celadon. Quiet as paper.）。
/// 只作用于 SignInject 模块，不改全局 SLTheme，避免影响 SLtool 其它页面。
enum SIPalette {
    /// 主色：青瓷（celadon）。低饱和青绿，安静克制。
    static let celadon = Color(hex: "#6E9A88")
    static let celadonDeep = Color(hex: "#4E7868")
    static let celadonSoft = Color(hex: "#E7EFEB")
    static let celadonLine = Color(hex: "#CFDED6")

    /// 纸感底色与卡片。
    static let paper = Color(hex: "#F4F3EF")
    static let card = Color.white
    static let ink = Color(hex: "#26302B")
    static let secondary = Color(hex: "#8B938D")
    static let tertiary = Color(hex: "#B6BDB7")
    static let hairline = Color(hex: "#ECEDE8")
    static let fill = Color(hex: "#F4F5F1")

    /// 语义色（低饱和，与青瓷同调）。
    static let success = Color(hex: "#5E9C7A")
    static let warning = Color(hex: "#C2965A")
    static let danger = Color(hex: "#C2685E")
    static let info = Color(hex: "#6E8FA8")

    /// 步骤序号底色。
    static func stepBg(_ active: Bool) -> Color {
        active ? celadon : celadonSoft
    }
    static func stepFg(_ active: Bool) -> Color {
        active ? .white : celadonDeep
    }
}

/// 青瓷主题下的卡片容器。
struct SICard<Content: View>: View {
    var padding: CGFloat = 16
    var corner: CGFloat = 18
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SIPalette.card, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .stroke(SIPalette.hairline, lineWidth: 0.8)
            )
    }
}

/// 分区标题：青瓷色小圆点 + 文字。
struct SISection: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle()
                .fill(SIPalette.celadon)
                .frame(width: 6, height: 6)
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(SIPalette.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

/// 青瓷药丸徽章。
struct SIBadge: View {
    let text: String
    var tone: SIPalette.Tone = .celadon

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tone.color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tone.color.opacity(0.12), in: Capsule())
    }
}

extension SIPalette {
    enum Tone {
        case celadon, success, warning, danger, info, neutral
        var color: Color {
            switch self {
            case .celadon: return SIPalette.celadonDeep
            case .success: return SIPalette.success
            case .warning: return SIPalette.warning
            case .danger: return SIPalette.danger
            case .info: return SIPalette.info
            case .neutral: return SIPalette.secondary
            }
        }
    }
}

/// 主操作按钮（青瓷实心）。
struct SIPrimaryButton: View {
    let title: String
    var systemImage: String? = nil
    var enabled: Bool = true
    var loading: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if loading {
                    ProgressView().controlSize(.small).tint(.white)
                } else if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 15, weight: .semibold))
                }
                Text(title).font(.system(size: 14.5, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .foregroundStyle(.white)
            .background(enabled ? SIPalette.celadon : SIPalette.tertiary,
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled || loading)
    }
}

/// 次操作按钮（青瓷描边）。
struct SISecondaryButton: View {
    let title: String
    var systemImage: String? = nil
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 14, weight: .semibold))
                }
                Text(title).font(.system(size: 13.5, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .foregroundStyle(SIPalette.celadonDeep)
            .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(SIPalette.celadonLine, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// 顶部四步进度指示器（导入 / 配置 / 注入 / 签名安装）。
struct SIPipelineSteps: View {
    let current: Int
    let steps: [String] = ["导入", "配置", "注入", "签名安装"]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(steps.indices, id: \.self) { i in
                VStack(spacing: 6) {
                    HStack(spacing: 0) {
                        if i > 0 {
                            Rectangle()
                                .fill(i <= current ? SIPalette.celadon : SIPalette.celadonLine)
                                .frame(height: 2)
                        }
                        ZStack {
                            Circle()
                                .fill(i < current ? SIPalette.celadon :
                                      (i == current ? SIPalette.celadonDeep : SIPalette.celadonSoft))
                                .frame(width: 24, height: 24)
                            if i < current {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.white)
                            } else {
                                Text("\(i + 1)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(i == current ? .white : SIPalette.celadonDeep)
                            }
                        }
                        .frame(width: 24)
                        if i < steps.count - 1 {
                            Rectangle()
                                .fill(i < current ? SIPalette.celadon : SIPalette.celadonLine)
                                .frame(height: 2)
                        }
                    }
                    Text(steps[i])
                        .font(.system(size: 10.5, weight: i == current ? .semibold : .regular))
                        .foregroundStyle(i <= current ? SIPalette.celadonDeep : SIPalette.tertiary)
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}
