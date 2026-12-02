import SwiftUI

/// 统一提示条：半透明材质 + 主题色图标，替代系统的黑色胶囊 banner。
/// 用于替代 RootView / CacheView 里风格不一致的系统提示。
struct SLToast: View {
    let text: String
    var style: Style = .info

    enum Style {
        case info, success, warning, danger

        var icon: String {
            switch self {
            case .info: return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .danger: return "xmark.circle.fill"
            }
        }

        var color: Color {
            switch self {
            case .info: return SLTheme.accent
            case .success: return SLTheme.success
            case .warning: return SLTheme.warning
            case .danger: return SLTheme.danger
            }
        }
    }

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: style.icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(style.color)
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 11)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(style.color.opacity(0.25), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 14, y: 5)
    }
}

/// 统一确认弹窗（iOS 26 液态玻璃风格，无背景遮罩）。
///
/// 之前这里铺了一层 `Color.black.opacity(0.32)` 全屏遮罩：出现时先压暗整屏、
/// 消失时再提亮，和卡片动画不同步，看起来就是「闪一下」。现在只保留玻璃卡片，
/// 背景完全不动，观感与系统弹窗一致。
struct SLConfirmDialog: View {
    let title: String
    let message: String
    var confirmTitle: String = "确认"
    var confirmRole: Role = .primary
    var cancelTitle: String = "取消"
    let onConfirm: () -> Void
    let onCancel: () -> Void

    enum Role {
        case primary, destructive
    }

    var body: some View {
        VStack(spacing: 15) {
            VStack(spacing: 7) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button(action: onCancel) {
                    Text(cancelTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.glass)

                Button(action: onConfirm) {
                    Text(confirmTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(color)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.glass)
            }
        }
        .padding(20)
        .frame(maxWidth: 320)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 24)
    }

    private var color: Color {
        switch confirmRole {
        case .destructive: return SLTheme.danger
        case .primary: return SLTheme.accent
        }
    }
}

/// 容器启动失败弹窗（无遮罩、液态玻璃）。
/// 之前失败信息常驻在列表底部，一屏都是诊断原文；改成出现时才弹出来，
/// 关掉后列表保持干净，完整内容仍在「详情」里。
struct SLErrorDialog: View {
    let title: String
    let message: String
    let onDetail: () -> Void
    let onRetry: (() -> Void)?
    /// 插件 A/B 定位：关掉当前 App 的全部插件后立刻重试
    let onNoTweaksRetry: (() -> Void)?
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SLTheme.danger)
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
            }

            Text(message)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(5)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 9) {
                Button(action: onDetail) {
                    Text("查看详情与诊断")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(SLTheme.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.glass)

                if let onRetry {
                    Button(action: onRetry) {
                        Text("再试一次")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.glass)
                }

                if let onNoTweaksRetry {
                    Button(action: onNoTweaksRetry) {
                        Text("关闭插件后再试（排查用）")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.glass)
                }

                Button(action: onClose) {
                    Text("关闭")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.glass)
            }
        }
        .padding(20)
        .frame(maxWidth: 330)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 20)
    }
}

/// 导入同名应用时的二选一弹窗（无遮罩、液态玻璃）。
/// 用纵向大按钮而不是系统 action sheet：文案较长，横向排版会被挤成小字。
struct SLImportChoiceDialog: View {
    let title: String
    let message: String
    let primaryTitle: String
    let secondaryTitle: String
    let onPrimary: () -> Void
    let onSecondary: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 9) {
                choiceButton(title: primaryTitle, color: SLTheme.accent, action: onPrimary)
                choiceButton(title: secondaryTitle, color: .primary, action: onSecondary)

                Button(action: onCancel) {
                    Text("取消")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.glass)
            }
        }
        .padding(20)
        .frame(maxWidth: 330)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 20)
    }

    private func choiceButton(title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(.glass)
    }
}
