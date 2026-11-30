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

/// 统一确认弹窗：替代系统 .alert / .confirmationDialog 的深色卡片。
/// 支持最多两个动作，主动作可设为破坏性。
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
        ZStack {
            // 注意：这里不能用 .regularMaterial。SwiftUI 的材质在 overlay 里消失时
            // 会留下一次模糊快照，视觉上就是"残影"。用实色卡片 + 遮罩淡出更干净。
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture(perform: onCancel)

            VStack(spacing: 16) {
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
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .foregroundStyle(.primary)
                    }
                    Button(action: onConfirm) {
                        Text(confirmTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(color, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .foregroundStyle(.white)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 320)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 22, y: 8)
            .padding(.horizontal, 24)
        }
    }

    private var color: Color {
        switch confirmRole {
        case .destructive: return SLTheme.danger
        case .primary: return SLTheme.accent
        }
    }
}
