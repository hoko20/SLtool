import SwiftUI

/// 工具页：只负责「有哪些工具」以及工具入口。
/// 每个工具的实现放在 `SLtool/Tools/<工具名>/`，共用能力放在 `SLtool/Core/FileKit/`，
/// 这样宿主需要文件管理、查看编辑或 Wi-Fi 共享时可以直接调用，不用复制代码。
struct ToolsView: View {
    /// 订阅主题以驱动重绘（static SLTheme 不构成 SwiftUI 依赖）。
    @EnvironmentObject private var theme: AppTheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    installedTools
                }
                .padding(18)
            }
            .slPageBackground()
            .tint(theme.accent)
            .navigationTitle("工具")
        }
    }

    private var installedTools: some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "功能列表")
                .padding(.horizontal, 2)

            NavigationLink {
                HotdogHomeView()
            } label: {
                AppToolCard()
            }
            .buttonStyle(.plain)

            NavigationLink {
                ReplaceFileView()
            } label: {
                VoiceForwardToolCard()
            }
            .buttonStyle(.plain)

            NavigationLink {
                AudioConvertView()
            } label: {
                AudioConvertToolCard()
            }
            .buttonStyle(.plain)

            NavigationLink {
                SIHomeView()
            } label: {
                SignInjectToolCard()
            }
            .buttonStyle(.plain)

            NavigationLink {
                SLAdCacheBlockerView()
            } label: {
                AdBlockerToolCard()
            }
            .buttonStyle(.plain)

            NavigationLink {
                SLBatteryView()
            } label: {
                BatteryToolCard()
            }
            .buttonStyle(.plain)
        }
    }

}

/// 电池遥测工具入口卡片：读取系统 Analytics 日志，查看真实容量/循环/验机。
private struct BatteryToolCard: View {
    @EnvironmentObject private var theme: AppTheme
    private var tint: Color { theme.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(tint.opacity(0.14))
                    Image(systemName: "battery.100.bolt")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 56, height: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text("电池遥测")
                            .font(.system(size: 17, weight: .semibold))
                        SLBadge(text: "只读", color: SLTheme.success)
                    }
                    Text("真实容量 · 循环内阻 · 验机 · 历史趋势")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                chip("容量", "battery.100")
                chip("验机", "checkmark.seal")
                chip("趋势", "chart.xyaxis.line")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func chip(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            Text(title).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.10), in: Capsule())
    }
}

/// 开屏广告缓存锁死工具入口卡片。
private struct AdBlockerToolCard: View {
    /// 订阅主题：static SLTheme.accent 不是 SwiftUI 依赖，计算属性 tint 不参与视图值比较，
    /// 改主题时父视图重绘但本卡片 body 不更新，会卡在旧色。改读 theme.accent 建立依赖。
    @EnvironmentObject private var theme: AppTheme
    private var tint: Color { theme.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(tint.opacity(0.14))
                    Image(systemName: "hand.raised.app.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 56, height: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text("开屏广告锁死")
                            .font(.system(size: 17, weight: .semibold))
                        SLBadge(text: "已启用", color: SLTheme.success)
                    }
                    Text("扫描广告素材 · 清空缓存 · 只读防重建")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                chip("扫描", "magnifyingglass")
                chip("清空", "trash")
                chip("锁死", "lock.fill")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func chip(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            Text(title).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.10), in: Capsule())
    }
}

/// 签名注入工具入口卡片：独立的 IPA 签名 + dylib 静态注入工作区。
private struct SignInjectToolCard: View {
    @EnvironmentObject private var theme: AppTheme
    private var tint: Color { theme.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(tint.opacity(0.14))
                    Image(systemName: "signature")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 56, height: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text("IPA签名")
                            .font(.system(size: 17, weight: .semibold))
                        SLBadge(text: "已启用", color: SLTheme.success)
                    }
                    Text("IPA 重签 · dylib 静态注入 · 企业证书")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                chip("重签", "signature")
                chip("注入", "circlebadge.2.fill")
                chip("企业证书", "key.fill")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func chip(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            Text(title).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.10), in: Capsule())
    }
}

/// 沙盒APP应用（原 Hotdog）工具入口卡片。
private struct AppToolCard: View {
    /// 与其他三张工具卡统一：图标底用强调色 14% 透明 + 强调色图标。
    /// 之前这里是强调色→深色的实心渐变 + 白色图标，在纸色卡片上是一整块重色，
    /// 比旁边三张浅底卡片突兀得多，故收敛成同一套视觉语言。
    @EnvironmentObject private var theme: AppTheme
    private var tint: Color { theme.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(tint.opacity(0.14))
                    Image(systemName: "shield.checkered")
                        .font(.system(size: 27, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 56, height: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text("沙盒APP应用")
                            .font(.system(size: 17, weight: .semibold))
                        SLBadge(text: "已启用", color: SLTheme.success)
                    }
                    Text("读取 App 沙盒 · 缓存清理 · 查看编辑 · Wi-Fi 共享")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                chip("沙盒", "shield.lefthalf.filled")
                chip("编辑", "pencil")
                chip("传输", "wifi")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func chip(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            Text(title).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.10), in: Capsule())
    }
}

/// 语音转发工具入口卡片（原「替换文件」）。
/// 用 .aud / .amr 语音覆盖目标 .aud_tmp，保留文件名并自动备份。
private struct VoiceForwardToolCard: View {
    @EnvironmentObject private var theme: AppTheme
    private var tint: Color { theme.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(tint.opacity(0.14))
                    Image(systemName: "arrowshape.turn.up.right.circle.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 56, height: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text("语音转发")
                            .font(.system(size: 17, weight: .semibold))
                        SLBadge(text: "已启用", color: SLTheme.success)
                    }
                    Text(".aud / .amr 语音覆盖目标文件 · 保留文件名 · 自动备份")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }

            // 蓝色功能标识：说明这个工具实际用到了哪些共享能力。
            HStack(spacing: 6) {
                chip("沙盒", "shield.lefthalf.filled")
                chip("导入", "square.and.arrow.down")
                chip("替换", "arrow.triangle.2.circlepath")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func chip(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            Text(title).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.10), in: Capsule())
    }
}

/// 音频转换工具入口卡片：mp3/mp4 转 SILK 语音 / M4A，也可把微信语音转可播放 WAV。
private struct AudioConvertToolCard: View {
    @EnvironmentObject private var theme: AppTheme
    private var tint: Color { theme.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(tint.opacity(0.14))
                    // music.note.circle.fill 在 iOS 26 上会渲染成空白方块（符号存在但
                    // 字形缺失，SLIcon 的存在性检测也拦不住），直接换成确定可显示的
                    // music.note；waveform 同样是本机已在用的符号，作最后兜底。
                    SLIcon.image("music.note", fallback: "waveform")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 56, height: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text("音频转换")
                            .font(.system(size: 17, weight: .semibold))
                        SLBadge(text: "已启用", color: SLTheme.success)
                    }
                    Text("mp3 / mp4 转 SILK 语音 / M4A · 试听 · 分享")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                chip("解码", "waveform")
                chip("转换", "arrow.triangle.2.circlepath")
                chip("分享", "square.and.arrow.up")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func chip(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            Text(title).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.10), in: Capsule())
    }
}
