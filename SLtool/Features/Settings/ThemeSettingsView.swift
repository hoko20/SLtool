import SwiftUI
import PhotosUI

/// 软件主题设置（对齐图1）：强调色可自定义（色盘），应用图标可切换。
/// 强调色 / 底色一处修改，AppTheme 的 @Published 刷新整条视图链，全局生效。
struct ThemeSettingsView: View {
    @EnvironmentObject private var theme: AppTheme
    @State private var showAccentPicker = false
    @State private var accentDraft = AppTheme.shared.accentHex
    /// 每次打开强调色选择器递增，作为 sheet 的 id 强制重建（修二次设置不生效）。
    @State private var accentPickerSeq = 0
    @State private var iconName: String = AppIconManager.current.rawValue
    @State private var iconToast: String?
    /// 图片背景蒙版设置：颜色可自定义，透明度可调，均有默认值。
    @State private var showScrimPicker = false
    @State private var scrimColorDraft = AppTheme.shared.imageScrimColorHex
    @State private var scrimPickerSeq = 0
    /// 图片背景选择器（PhotosPicker 的 item）。
    @State private var photoItem: PhotosPickerItem?

    var body: some View {
        List {
            accentSection
            backgroundSection
            imageBackgroundSection
            iconSection
            previewSection
            resetSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .slPageBackground()
        .navigationTitle("软件主题")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showAccentPicker) {
            SLColorPicker(hex: $accentDraft)
                // 用 onDisappear 提交：sheet 内「完成」已把最终色写回 accentDraft。
                .onDisappear { theme.setAccent(accentDraft) }
                // 每次弹出都强制重建选择器，避免 @State draft 复用上一次的残留值
                // （这正是「第一次生效、第二次设置没反应」的根因）。
                .id("accent-picker-\(accentPickerSeq)")
        }
        .sheet(isPresented: $showScrimPicker) {
            SLColorPicker(hex: $scrimColorDraft)
                .onDisappear { theme.setImageScrimColor(scrimColorDraft) }
                .id("scrim-picker-\(scrimPickerSeq)")
        }
        .onChange(of: photoItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    await MainActor.run { theme.setBackgroundImage(image) }
                }
                await MainActor.run { photoItem = nil }
            }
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
        // 每次进页面都以系统真实图标为准刷新选中态：避免切换后 App 被系统重启、
        // 或用户从外部改了图标后，本地缓存的 iconName 和桌面实际图标对不上。
        .onAppear { iconName = AppIconManager.current.rawValue }
    }

    // MARK: - 强调色

    private var accentSection: some View {
        Section {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(theme.accent)
                    .frame(width: 46, height: 46)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 0.8)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(theme.accentHex == AppTheme.defaultAccentHex ? "默认 · 松绿" : "自定义")
                        .font(.system(size: 14, weight: .medium))
                    Text("点击右侧色盘修改 · #\(theme.accentHex)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)

                Button {
                    // 每次打开都从当前主题色同步，避免二次设置拿到旧草稿。
                    accentDraft = theme.accentHex
                    accentPickerSeq += 1
                    showAccentPicker = true
                } label: {
                    RainbowWheel()
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 4)

            // 强调色单独重置，不影响底色与图片背景。
            Button {
                theme.resetAccent()
                accentDraft = AppTheme.defaultAccentHex
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.counterclockwise")
                    Text("重置默认强调色")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.accent)
            }
        } header: {
            Text("强调色")
        } footer: {
            Text("强调色用于按钮、图标、开关与选中态，修改后全局立即生效。默认值为 IPA签名 的松绿。")
        }
    }

    // MARK: - 底色背景（内置预设，点击即选）

    private var backgroundSection: some View {
        Section {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3),
                spacing: 16
            ) {
                ForEach(AppTheme.backgroundPresets) { preset in
                    Button {
                        theme.setBackground(preset.hex)
                    } label: {
                        VStack(spacing: 7) {
                            let selected = theme.backgroundHex == preset.hex && theme.backgroundImage == nil
                            // 色块为主体；色值居中、选中角标仍贴右下角，互不遮挡
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(hex: preset.hex))
                                .frame(height: 54)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(selected ? theme.accent : Color.primary.opacity(0.12),
                                                lineWidth: selected ? 2.5 : 0.8)
                                )
                                .overlay(alignment: .center) {
                                    Text("#\(preset.hex)")
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(AppTheme.isLight(preset.hex) ? Color.black.opacity(0.65) : Color.white.opacity(0.92))
                                }
                                .overlay(alignment: .bottomTrailing) {
                                    if selected {
                                        selectionBadge.offset(x: 5, y: 5)
                                    }
                                }
                            Text(preset.name)
                                .font(.system(size: 11))
                                .foregroundStyle(selected ? theme.accent : Color.primary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 6)

            // 深色底专用：卡片提亮强度，避免卡片和背景太接近、看着像透明。
            if !AppTheme.isLight(theme.backgroundHex) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("卡片层次")
                            .font(.system(size: 14))
                        Spacer()
                        Text("\(Int((theme.cardStrength * 100).rounded()))%")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.accent)
                    }
                    Slider(value: Binding(
                        get: { theme.cardStrength },
                        set: { theme.setCardStrength($0) }
                    ), in: 0...1)
                    .padding(.horizontal, 2)
                    Text("数值越高，卡片越亮、与背景区分越明显。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button {
                        theme.setCardStrength(AppTheme.defaultCardStrength)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.counterclockwise")
                            Text("恢复卡片默认")
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(theme.accent)
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("底色背景")
        } footer: {
            Text("内置协调配色，点击即选；默认经典纸色。文字会随明暗自动切深/浅，保证可读。")
        }
    }

    // MARK: - 图片背景

    private var imageBackgroundSection: some View {
        Section {
            PhotosPicker(selection: $photoItem, matching: .images) {
                HStack(spacing: 12) {
                    if let image = theme.backgroundImage {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    } else {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 18))
                            .foregroundStyle(theme.accent)
                            .frame(width: 40, height: 40)
                            .background(theme.accentSoft,
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(theme.backgroundImage == nil ? "使用图片背景" : "更换背景图片")
                            .font(.system(size: 14))
                            .foregroundStyle(.primary)
                        Text(theme.backgroundImage == nil ? "从相册选择，全局生效" : "已应用 · 点击查看替换")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 3)
            }
            .buttonStyle(.plain)

            if theme.backgroundImage != nil {
                // 蒙版颜色：点色块弹出取色器，改完实时生效、全局可用。
                Button {
                    scrimColorDraft = theme.imageScrimColorHex
                    scrimPickerSeq += 1
                    showScrimPicker = true
                } label: {
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color(hex: theme.imageScrimColorHex))
                            .frame(width: 30, height: 30)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(Color.primary.opacity(0.15), lineWidth: 0.8)
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("蒙版颜色")
                                .font(.system(size: 14))
                                .foregroundStyle(.primary)
                            Text("当前 #\(theme.imageScrimColorHex) · 点击自定义")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)

                // 蒙版透明度：数值越低图片越清晰，越高文字越易读。
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("蒙版透明度")
                            .font(.system(size: 14))
                        Spacer()
                        Text("\(Int((theme.imageScrimOpacity * 100).rounded()))%")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.accent)
                    }
                    Slider(value: Binding(
                        get: { theme.imageScrimOpacity },
                        set: { theme.setImageScrimOpacity($0) }
                    ), in: 0...1)
                    // 拖动时不触发 List 重排，滑块才不会顿挫。
                    .padding(.horizontal, 2)
                }
                .padding(.vertical, 4)

                Button {
                    theme.resetImageScrim()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.counterclockwise")
                        Text("恢复蒙版默认")
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(theme.accent)
                }

                Button(role: .destructive) {
                    theme.clearBackgroundImage()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "photo.slash")
                        Text("移除图片背景")
                    }
                    .font(.system(size: 13))
                }
            }
        } header: {
            Text("图片背景")
        } footer: {
            Text("图片会铺满所有页面，并自动加一层蒙版保证文字可读。可自定义蒙版颜色与透明度（默认白色 72%），调低可让图片更清晰。移除后回到纯色底色。")
        }
    }

    // MARK: - 应用图标

    private var iconSection: some View {
        Section {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3),
                spacing: 18
            ) {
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
                        VStack(spacing: 7) {
                            ZStack(alignment: .topTrailing) {
                                iconThumbnail(icon)
                                if iconName == icon.rawValue {
                                    selectionBadge.offset(x: 5, y: -5)
                                }
                            }
                            Text(icon.title)
                                .font(.system(size: 11))
                                .foregroundStyle(iconName == icon.rawValue ? theme.accent : Color.primary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 6)
        } header: {
            Text("应用图标")
        } footer: {
            Text("点击即可替换桌面上的 SLtool 图标，切换时系统会短暂提示确认。默认使用「松绿」图标。")
        }
    }

    /// 选中角标：白色圆底 + 主题色对勾。用白底和高对比描边，
    /// 保证在任意缩略图/色块底色上都能看清（之前纯主题色勾在松绿Block上会隐形）。
    private var selectionBadge: some View {
        ZStack {
            Circle().fill(Color.white)
            Circle().stroke(theme.accent.opacity(0.35), lineWidth: 0.8)
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(theme.accent)
        }
        .frame(width: 20, height: 20)
        .shadow(color: Color.black.opacity(0.18), radius: 2, x: 0, y: 1)
    }

    private func iconThumbnail(_ icon: AppIconManager.Icon) -> some View {
        // 直接显示真实图标，用户一眼能认出「默认 / 松绿 / 海蓝」分别是哪款，
        // 不再靠手绘色块猜颜色（旧版默认画成钢蓝，和真实淡蓝玻璃图标对不上）。
        ZStack {
            if let image = icon.thumbnailImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                // 兜底：图片缺失时退回主题色块，不至于空白。
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(iconColor(icon))
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(Color.primary.opacity(0.1), lineWidth: 0.8)
        )
    }

    private func iconColor(_ icon: AppIconManager.Icon) -> Color {
        switch icon {
        // 默认图标本体是蓝色丝绸，缩略图用钢蓝呼应真实图标；若用 theme.accent
        // 会和「松绿」款完全撞色（默认主题恰是松绿），看不出区别。
        case .default: return Color(hex: "2E6B54")
        case .blue: return Color(hex: "2F6FDB")
        case .gold: return Color(hex: "E8A82C")
        case .rose: return Color(hex: "D95A7A")
        case .cyan: return Color(hex: "4FBFC4")
        case .peach: return Color(hex: "E8A48C")
        case .violet: return Color(hex: "A87BD8")
        case .star: return Color(hex: "7B95E0")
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
