import SwiftUI

/// 签名注入工具专属的视觉语言（参考 LCSign：A single shade of green. Quiet as paper.）。
/// 只作用于 SignInject 模块，不改全局 SLTheme，避免影响 SLtool 其它页面。
/// 2026-12：由浅青瓷升级为更接近 LCSign 的深松绿，卡片更圆润、层次更丰富。
enum SIPalette {
    /// 主色：松绿（pine）。默认即全局主题强调色，主题设置里一处修改、全局生效。
    static var celadon: Color { AppTheme.shared.accent }
    static var celadonDeep: Color { AppTheme.shared.accentDeep }
    static var celadonSoft: Color { AppTheme.shared.accentSoft }
    static var celadonLine: Color { AppTheme.shared.accentLine }
    /// 更深一档，用于阴影与强调。
    static var pineShadow: Color { AppTheme.shared.shade(AppTheme.shared.accent, amount: -0.32) }

    /// 纸感底色与卡片（暖白，LCSign 的纸感），跟随全局主题底色。
    static var paper: Color { AppTheme.shared.background }
    static var card: Color { AppTheme.shared.card }
    static var ink: Color { AppTheme.shared.ink }
    static var secondary: Color { AppTheme.shared.secondary }
    static let tertiary = Color(hex: "#B6BDB7")
    static var hairline: Color { AppTheme.shared.hairline }
    static let fill = Color(hex: "#F4F5F1")

    /// 语义色（低饱和，与松绿同调）。
    static let success = Color(hex: "#3E8E63")
    static let warning = Color(hex: "#B98A45")
    static let danger = Color(hex: "#BF5B50")
    static let info = Color(hex: "#5C86A6")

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
    var corner: CGFloat = 20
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
            .shadow(color: SIPalette.ink.opacity(0.035), radius: 8, x: 0, y: 3)
    }
}

/// 分区标题：绿点 + 文字。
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

/// 松绿药丸徽章。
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
            case .celadon: return SIPalette.celadon
            case .success: return SIPalette.success
            case .warning: return SIPalette.warning
            case .danger: return SIPalette.danger
            case .info: return SIPalette.info
            case .neutral: return SIPalette.secondary
            }
        }
    }
}

/// 主操作按钮（松绿实心，LCSign「修改并打包」风格）。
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
            .shadow(color: SIPalette.celadon.opacity(enabled ? 0.25 : 0), radius: 8, x: 0, y: 4)
        }
        .buttonStyle(.plain)
        .disabled(!enabled || loading)
    }
}

/// 次操作按钮（松绿描边）。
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
            .foregroundStyle(SIPalette.celadon)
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
                        .foregroundStyle(i <= current ? SIPalette.celadon : SIPalette.tertiary)
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

// MARK: - LCSign 风格复用组件（2026-12 新增）

/// 圆形悬浮按钮（参考 LCSign 左上菜单 / 右上 + / 右下罗盘）。
struct SIRoundButton: View {
    let symbol: String
    var size: CGFloat = 42
    var filled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(filled ? SIPalette.celadon : SIPalette.card)
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(filled ? .white : SIPalette.ink)
            }
            .frame(width: size, height: size)
            .shadow(color: SIPalette.ink.opacity(0.10), radius: 10, x: 0, y: 4)
            .overlay(Circle().stroke(SIPalette.hairline, lineWidth: filled ? 0 : 0.8))
        }
        .buttonStyle(.plain)
    }
}

/// 开关行：标题 + 副标题 + Toggle（LCSign 项目配置里的每一行）。
/// 整行可点击切换，副标题放不下自动换行。
struct SIToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var on: Bool
    var divider: Bool = true

    var body: some View {
        Button { withAnimation(.easeInOut(duration: 0.15)) { on.toggle() } } label: {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(SIPalette.ink)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(SIPalette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: $on)
                    .labelsHidden()
                    .tint(SIPalette.celadon)
                    .allowsHitTesting(false) // 由整行 Button 统一处理点击
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            if divider {
                Rectangle().fill(SIPalette.hairline).frame(height: 0.6)
            }
        }
    }
}

/// 值行：标题 + 副标题 + 右侧值/箭头（LCSign 游戏模式 / 最低系统版本 / Entitlements）。
struct SIValueRow: View {
    let title: String
    var subtitle: String? = nil
    let value: String
    var chevron: Bool = true
    var action: (() -> Void)? = nil

    var body: some View {
        Group {
            if let action {
                Button(action: action) { rowContent }
                    .buttonStyle(.plain)
            } else {
                rowContent
            }
        }
    }

    private var rowContent: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(SIPalette.ink)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(SIPalette.secondary)
                }
            }
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(SIPalette.secondary)
                .lineLimit(1)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SIPalette.tertiary)
            }
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }
}

/// 底部悬浮操作栏的承载容器（LCSign「修改并打包」那种底栏）。
/// 背景用纸色而非纯白卡片：按钮直接浮在页面底色上，避免出现突兀的白色横条。
struct SIBottomBar<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(SIPalette.paper)
            .overlay(Rectangle().fill(SIPalette.hairline).frame(height: 0.8), alignment: .top)
    }
}
