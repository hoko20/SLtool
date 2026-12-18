import SwiftUI

/// 卡片主色：优先用导入时从图标里取到的颜色，取不到就按 bundleID 哈希从固定色板里挑。
/// 这样即使图标是纯黑白，列表也不会是一排灰块。
enum ContainerTint {
    static let palette: [String] = [
        "6C63FF", "F0A256", "3FA88A", "4C8DF6", "D96A8A", "8B7BD8", "57A7C4", "C98C4A"
    ]

    static func color(for app: ContainerApp) -> Color {
        if let hex = app.tintHex, !hex.isEmpty {
            return Color(hex: hex)
        }
        return Color(hex: palette[Int(hash(app.bundleIdentifier) % UInt32(palette.count))])
    }

    private static func hash(_ text: String) -> UInt32 {
        var value: UInt32 = 5381
        for scalar in text.unicodeScalars {
            value = value &* 33 &+ scalar.value
        }
        return value
    }
}

/// 容器应用卡片：整块彩色圆角卡 + 右侧「启动」胶囊，和 LiveContainer 的 App 列表一致。
struct ContainerAppCard: View {
    let app: ContainerApp
    var launching = false
    /// 签名身份确认不一致：按钮置灰，行内直接说明原因
    var blocked = false
    /// 身份不一致、但包已容器化可走独立窗口：按钮仍可点，文案改成「窗口启动」。
    /// 与 blocked 互斥——blocked 是彻底跑不了，windowFallback 是换个方式照样能跑。
    var windowFallback = false
    /// 证书还没就绪
    var ready = true
    var onLaunch: () -> Void

    @Environment(\.colorScheme) private var scheme

    private var tint: Color { ContainerTint.color(for: app) }

    var body: some View {
        HStack(spacing: 12) {
            SLAppIcon(image: ContainerIconStore.image(for: app), size: 56)
                .shadow(color: .black.opacity(0.16), radius: 6, y: 3)

            VStack(alignment: .leading, spacing: 1) {
                Text(app.title)
                    .font(.system(size: 16.5, weight: .bold))
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                Text("\(app.version) - \(app.bundleIdentifier)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let uuid = app.dataUUID, !uuid.isEmpty {
                    Text(uuid.uppercased())
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }

                if blocked {
                    Text("签名与宿主不一致，已禁用启动")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SLTheme.warning)
                        .lineLimit(1)
                } else if windowFallback {
                    Text("身份未对齐，将以独立窗口启动")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SLTheme.warning)
                        .lineLimit(1)
                }
            }

            VStack(spacing: 5) {
                if app.favorite == true {
                    Image(systemName: "star.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.yellow)
                }
                if AppTweakStore.isNoTweaks(for: app) {
                    Image(systemName: "bolt.slash")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SLTheme.warning)
                }
            }

            Spacer(minLength: 2)
            launchButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(cardBackground)
        // 长按整块卡都能出菜单，不用精确点在小字上
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var launchButton: some View {
        Button(action: onLaunch) {
            ZStack {
                if launching {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Text(windowFallback ? "窗口启动" : "启动")
                        .font(.system(size: windowFallback ? 11 : 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(width: 62, height: 32)
            .background(Capsule().fill(buttonColor))
        }
        .buttonStyle(.plain)
        .disabled(!ready || blocked || launching)
        .opacity(blocked || !ready ? 0.75 : 1)
    }

    private var buttonColor: Color {
        guard ready, !blocked else { return Color(uiColor: .systemGray3) }
        return tint.opacity(scheme == .dark ? 0.92 : 0.95)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .fill(
                LinearGradient(colors: [tint.opacity(scheme == .dark ? 0.30 : 0.32),
                                        tint.opacity(scheme == .dark ? 0.14 : 0.18)],
                               startPoint: .top,
                               endPoint: .bottom)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.white.opacity(scheme == .dark ? 0.07 : 0.30), lineWidth: 0.8)
            )
    }
}

/// 列表内嵌的「导入中」卡片：外观与 ContainerAppCard 一致，只是右侧按钮位显示进度，
/// 底部多一条进度条。导入完成 importing=false 后这张卡消失，真实卡片带动画就地出现。
struct ImportingAppCard: View {
    let name: String
    let progress: Double?

    @Environment(\.colorScheme) private var scheme

    private var tint: Color { SLTheme.accent }

    /// 阶段文案：与弹窗/横条保持一致（0.8 之后进入容器化与签名）。
    private var stageText: String {
        guard let value = progress else { return "正在读取 IPA 条目…" }
        return value >= 0.8 ? "容器化与签名（首次启动会更快）…" : "解压 Payload 并统计体积…"
    }

    private var percentText: String {
        guard let value = progress else { return "准备中" }
        return value >= 0.8
            ? "容器化 \(Int(((value - 0.8) / 0.2 * 100).rounded()))%"
            : "解压 \(Int((value / 0.8 * 100).rounded()))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 56 * 0.24, style: .continuous)
                        .fill(tint.opacity(0.16))
                        .frame(width: 56, height: 56)
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .shadow(color: .black.opacity(0.12), radius: 6, y: 3)

                VStack(alignment: .leading, spacing: 2) {
                    Text(name.isEmpty ? "正在导入" : name)
                        .font(.system(size: 16.5, weight: .bold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.primary)

                    Text(stageText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 2)

                // 右侧胶囊占位：与真实卡片「启动」按钮同尺寸，显示阶段百分比。
                Text(percentText)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(width: 74, height: 32)
                    .background(Capsule().fill(tint.opacity(scheme == .dark ? 0.92 : 0.95)))
            }

            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .tint(tint)
                .frame(height: 5)
                .clipShape(Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(cardBackground)
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .fill(
                LinearGradient(colors: [tint.opacity(scheme == .dark ? 0.30 : 0.32),
                                        tint.opacity(scheme == .dark ? 0.14 : 0.18)],
                               startPoint: .top,
                               endPoint: .bottom)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.white.opacity(scheme == .dark ? 0.07 : 0.30), lineWidth: 0.8)
            )
    }
}
