import SwiftUI

/// 颜色选择器（对齐图1）：网格 / 光谱 / 滑块 三种模式 + RGB 数值 + sRGB Hex + 预设色板。
/// 纯 SwiftUI 实现，不依赖第三方；选中色通过 binding 实时回传。
struct SLColorPicker: View {
    @Binding var hex: String
    @Environment(\.dismiss) private var dismiss

    private enum Mode: String, CaseIterable, Identifiable {
        case grid = "网格", spectrum = "光谱", sliders = "滑块"
        var id: String { rawValue }
    }

    @State private var mode: Mode = .sliders
    @State private var draft: String
    /// 光谱模式的二维位置（色相 0...1 / 明度 0...1）。
    @State private var hue: Double = 0.4
    @State private var brightness: Double = 0.8

    init(hex: Binding<String>) {
        self._hex = hex
        self._draft = State(initialValue: hex.wrappedValue)
    }

    private var draftColor: Color { Color(hex: draft) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                previewHeader
                modePicker

                Group {
                    switch mode {
                    case .grid: gridMode
                    case .spectrum: spectrumMode
                    case .sliders: slidersMode
                    }
                }
                .frame(maxHeight: .infinity)

                hexField
                presetRow
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(SLTheme.background.ignoresSafeArea())
            .navigationTitle("选择颜色")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        let clean = draft.replacingOccurrences(of: "#", with: "").uppercased()
                        if AppTheme.validHex(clean) { hex = clean }
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .tint(SLTheme.accent)
    }

    // MARK: - 顶部预览

    private var previewHeader: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(draftColor)
                .frame(width: 64, height: 64)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 0.8)
                )
            VStack(alignment: .leading, spacing: 4) {
                Text("当前颜色").font(.system(size: 12)).foregroundStyle(.secondary)
                Text("#\(draft.replacingOccurrences(of: "#", with: "").uppercased())")
                    .font(.system(size: 17, weight: .semibold, design: .monospaced))
            }
            Spacer()
        }
        .padding(12)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var modePicker: some View {
        Picker("", selection: $mode) {
            ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    // MARK: - 滑块模式（RGB）

    private var slidersMode: some View {
        let rgb = AppTheme.rgb(from: draft)
        return VStack(spacing: 14) {
            colorSlider(title: "红色", value: .init(
                get: { Double(rgb.0) },
                set: { v in setComponent(0, value: v) }), color: .red)
            colorSlider(title: "绿色", value: .init(
                get: { Double(rgb.1) },
                set: { v in setComponent(1, value: v) }), color: .green)
            colorSlider(title: "蓝色", value: .init(
                get: { Double(rgb.2) },
                set: { v in setComponent(2, value: v) }), color: .blue)
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
    }

    private func colorSlider(title: String, value: Binding<Double>, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 13)).foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(value.wrappedValue))")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .frame(width: 44, alignment: .trailing)
            }
            Slider(value: value, in: 0...255, step: 1)
                .tint(color)
        }
    }

    private func setComponent(_ index: Int, value: Double) {
        let rgb = AppTheme.rgb(from: draft)
        var components = [rgb.0, rgb.1, rgb.2]
        components[index] = Int(value)
        draft = AppTheme.hex(r: components[0], g: components[1], b: components[2])
    }

    // MARK: - 网格模式

    private var gridMode: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 6)
        return ScrollView {
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(gridColors, id: \.self) { colorHex in
                    Button {
                        draft = colorHex
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(hex: colorHex))
                            if draft.uppercased() == colorHex.uppercased() {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(AppTheme.isLight(colorHex) ? Color.black : Color.white)
                            }
                        }
                        .frame(height: 44)
                    }
                    .buttonStyle(.plain)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
                    )
                }
            }
        }
    }

    /// 12 色相 × 3 明度档，共 36 色。
    private var gridColors: [String] {
        let hues: [Double] = [0, 30, 60, 120, 160, 180, 210, 240, 270, 300, 330, 0.01]
        var result: [String] = []
        for h in hues {
            for k in [0.55, 0.8, 1.0] {
                let c = UIColor(hue: h / 360, saturation: 0.75, brightness: k, alpha: 1)
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                c.getRed(&r, green: &g, blue: &b, alpha: &a)
                result.append(AppTheme.hex(r: Int(r * 255), g: Int(g * 255), b: Int(b * 255)))
            }
        }
        // 有序去重，避免 ForEach id 冲突（近似色相可能生成相同 hex）。
        var seen = Set<String>()
        return result.filter { seen.insert($0).inserted }
    }

    // MARK: - 光谱模式（色相条 + 明度条）

    private var spectrumMode: some View {
        VStack(spacing: 18) {
            ZStack(alignment: .bottom) {
                LinearGradient(colors: spectrumGradientColors,
                               startPoint: .leading, endPoint: .trailing)
                .frame(height: 70)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 4, height: 22)
                    .offset(y: 8)
                    .shadow(radius: 1)
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let w = UIScreen.main.bounds.width - 40
                hue = min(1, max(0, value.location.x / w))
                syncSpectrum()
            })

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("明度").font(.system(size: 13)).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(brightness * 100))%")
                        .font(.system(size: 13, design: .monospaced))
                }
                Slider(value: $brightness, in: 0.15...1).tint(.gray)
            }
            .onChange(of: brightness) { _, _ in syncSpectrum() }

            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(draftColor)
                Text("#\(draft)")
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(AppTheme.isLight(draft) ? Color.black : Color.white)
            }
            .frame(height: 70)
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
    }

    private var spectrumGradientColors: [Color] {
        (0...12).map { Color(uiColor: UIColor(hue: CGFloat($0) / 12, saturation: 0.9, brightness: 1, alpha: 1)) }
    }

    private func syncSpectrum() {
        let c = UIColor(hue: hue, saturation: 0.85, brightness: brightness, alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        draft = AppTheme.hex(r: Int(r * 255), g: Int(g * 255), b: Int(b * 255))
    }

    // MARK: - Hex 输入

    private var hexField: some View {
        HStack(spacing: 10) {
            Text("sRGB Hex 颜色值 #")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            TextField("RRGGBB", text: $draft)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)
                .autocapitalization(.allCharacters)
                .disableAutocorrection(true)
                .onChange(of: draft) { _, newValue in
                    let clean = newValue.replacingOccurrences(of: "#", with: "")
                    if clean.count == 6 { draft = clean.uppercased() }
                }
        }
        .padding(.vertical, 4)
    }

    // MARK: - 预设色板

    private var presetRow: some View {
        HStack(spacing: 12) {
            ForEach(AppTheme.presets, id: \.self) { preset in
                Button {
                    draft = preset
                } label: {
                    ZStack {
                        Circle().fill(Color(hex: preset))
                        if draft.uppercased() == preset.uppercased() {
                            Circle()
                                .stroke(SLTheme.accent, lineWidth: 3)
                                .padding(-4)
                        }
                    }
                    .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 6)
    }
}
