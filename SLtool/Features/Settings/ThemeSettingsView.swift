import SwiftUI

/// 软件主题设置（对齐图1）：强调色可自定义（色盘），应用图标可切换。
/// 强调色 / 底色一处修改，AppTheme 的 @Published 刷新整条视图链，全局生效。
struct ThemeSettingsView: View {
    @EnvironmentObject private var theme: AppTheme
    @State private var showAccentPicker = false
    @State private var showBackgroundPicker = false
    @State private var accentDraft = AppTheme.shared.accentHex
    @State private var backgroundDraft = AppTheme.shared.backgroundHex
    @State private var iconName: String = AppIconManager.current.rawValue
    @State private var iconToast: String?

    var body: some View {
        List {
            accentSection
            backgroundSection
            iconSection
            previewSection
            resetSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("软件主题")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showAccentPicker) {
            SLColorPicker(hex: $accentDraft)
                .onDisappear { theme.setAccent(accentDraft) }
        }
        .sheet(isPresented: $showBackgroundPicker) {
            SLColorPicker(hex: $backgroundDraft)
                .onDisappear { theme.setBackground(backgroundDraft) }
        }
        .overlay(alignment: .top) {
            if let iconToast {
                SLToast(text: iconToast)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: iconToast) {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation { self.iconToast = nil }
                    }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: iconToast)
    }

    // MARK: - 强调色

    private var accentSection: some View {
        Section {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SLTheme.accent)
                    .frame(width: 46, height: 46)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 0.8)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(theme.accentHex == AppTheme.defaultAccentHex ? "默认" : "自定义")
                        .font(.system(size: 14, weight: .medium))
                    Text("点击右侧色盘修改 · #\(theme.accentHex)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)

                Button {
                    accentDraft = theme.accentHex
                    showAccentPicker = true
                } label: {
                    RainbowWheel()
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 4)
        } header: {
            Text("强调色")
        } footer: {
            Text("强调色用于按钮、图标、开关与选中态，修改后全局立即生效。")
        }
    }

    // MARK: - 底色背景

    private var backgroundSection: some View {
        Section {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SLTheme.background)
                    .frame(width: 46, height: 46)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary.opacity(0.12), lineWidth: 0.8)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text("底色背景")
                        .font(.system(size: 14, weight: .medium))
                    Text("#\(theme.backgroundHex)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)

                Button {
                    backgroundDraft = theme.backgroundHex
                    showBackgroundPicker = true
                } label: {
                    Image(systemName: "paintpalette.fill")
                        .font(.system(size: 19))
                        .foregroundStyle(SLTheme.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 4)
        } header: {
            Text("背景")
        } footer: {
            Text("底色默认与「工具 → 签名注入」一致（暖白纸色）。文字会随明暗自动切换深浅，保证可读。")
        }
    }

    // MARK: - 应用图标

    private var iconSection: some View {
        Section {
            ForEach(AppIconManager.Icon.allCases) { icon in
                Button {
                    AppIconManager.set(icon) { ok in
                        DispatchQueue.main.async {
                            if ok {
                                iconName = icon.rawValue
                                iconToast = "已切换为\(icon.title)图标"
                            } else {
                                iconToast = "图标切换失败"
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        iconThumbnail(icon)
                        Text(icon.title)
                            .font(.system(size: 14))
                            .foregroundStyle(.primary)
                        Spacer()
                        if iconName == icon.rawValue {
                            Image(systemName: "checkmark")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(SLTheme.accent)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("应用图标")
        } footer: {
            Text("替换桌面上的 SLtool 图标。切换会有短暂的系统确认提示；需 iOS 16.4 及以上。")
        }
    }

    private func iconThumbnail(_ icon: AppIconManager.Icon) -> some View {
        let color = iconColor(icon)
        return ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(color)
            Circle()
                .stroke(.white, lineWidth: 5)
                .frame(width: 22, height: 22)
            Circle()
                .fill(.white)
                .frame(width: 9, height: 9)
        }
        .frame(width: 40, height: 40)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.1), lineWidth: 0.8)
        )
    }

    private func iconColor(_ icon: AppIconManager.Icon) -> Color {
        switch icon {
        case .default: return SLTheme.accent
        case .blue: return Color(hex: "2F6FDB")
        case .gold: return Color(hex: "E8A82C")
        case .rose: return Color(hex: "D95A7A")
        }
    }

    // MARK: - 预览

    private var previewSection: some View {
        Section {
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Button { } label: {
                        Text("主按钮")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button { } label: {
                        Text("次按钮")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(SLTheme.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 12) {
                    Label("选中项", systemImage: "checkmark.circle.fill")
                    Label("开关", systemImage: "switch.2")
                    Label("文件夹", systemImage: "folder.fill")
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SLTheme.accent)
            }
            .padding(.vertical, 6)
        } header: {
            Text("效果预览")
        }
    }

    // MARK: - 恢复默认

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                theme.reset()
                accentDraft = AppTheme.defaultAccentHex
                backgroundDraft = AppTheme.defaultBackgroundHex
            } label: {
                HStack {
                    Image(systemName: "arrow.counterclockwise")
                    Text("恢复默认主题")
                }
            }
        }
    }
}

/// 彩色色环（强调色卡片的色盘图标）。
private struct RainbowWheel: View {
    private let colors: [Color] = [
        .red, .orange, .yellow, .green, .blue, .purple, .pink, .red
    ]
    var body: some View {
        ZStack {
            Circle().stroke(
                AngularGradient(gradient: Gradient(colors: colors), center: .center),
                lineWidth: 7
            )
            Circle()
                .fill(SLTheme.accent)
                .frame(width: 12, height: 12)
        }
    }
}
