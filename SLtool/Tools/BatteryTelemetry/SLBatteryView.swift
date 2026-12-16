import SwiftUI
import Charts
import Combine
import UniformTypeIdentifiers

/// 电池底层遥测页。数据来自系统 Analytics 日志，纯只读。
/// 配色：结构色跟随主题（theme.accent），健康/内阻等级是语义色（绿/黄/橙）保留。
struct SLBatteryView: View {
    @EnvironmentObject private var theme: AppTheme

    @StateObject private var vm = SLBatteryViewModel()
    @State private var showImporter = false
    @State private var showRaw = false
    @State private var showDiag = false
    @State private var copiedRaw = false
    @State private var copiedDiag = false
    // 屏幕亮度实时值：监听系统亮度变化通知，进入页面与前台时刷新
    @State private var screenBrightness: Double = Double(UIScreen.main.brightness)

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if vm.loading && vm.report == nil {
                    slCard {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("正在解析底层电池遥测数据…")
                                .font(.subheadline)
                                .foregroundStyle(theme.secondary)
                            Spacer()
                        }
                    }
                }

                if let err = vm.errorMessage {
                    slCard {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("未能读取系统日志", systemImage: "exclamationmark.triangle.fill")
                                .font(.headline)
                                .foregroundStyle(SLTheme.warning)
                            Text(err)
                                .font(.footnote)
                                .foregroundStyle(theme.secondary)
                            HStack {
                                Button("重试读取") { Task { await vm.refreshFromSystem() } }
                                    .buttonStyle(.borderedProminent)
                                    .tint(theme.accent)
                                Button("导入日志") { showImporter = true }
                                    .buttonStyle(.bordered)
                                    .tint(theme.accent)
                            }
                        }
                    }
                }

                if let r = vm.report {
                    coreGrid(r)
                    capacityCard(r)
                    trendCard(r)
                    resistanceCard(r)
                    lifetimeCard(r)
                    rawCard(r)
                    // 验机信息单独一张卡，给用户明确的「是否原装」结论
                    authenticityCard(r)
                }

                // 屏幕信息独立于电池日志：即使日志读取失败也能看
                screenCard()

                diagCard
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .slPageBackground()
        .navigationTitle("电池遥测")
        .navigationBarTitleDisplayMode(.inline)
        .tint(theme.accent)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await vm.refreshFromSystem() }
                } label: {
                    if vm.loading { ProgressView() }
                    else { Image(systemName: "arrow.triangle.2.circlepath") }
                }
                .disabled(vm.loading)
            }
        }
        .refreshable { await vm.refreshFromSystem() }
        .task {
            if vm.report == nil { await vm.refreshFromSystem() }
            refreshBrightness()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshBrightness()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.brightnessDidChangeNotification)) { _ in
            refreshBrightness()
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.data, .item],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await vm.importFile(url) }
            }
        }
    }

    // MARK: - 核心体检

    private func coreGrid(_ r: SLBatteryReport) -> some View {
        let retention = r.actualRetentionPercent
        let ra = r.weightedRa
        let cols = [GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)]
        return slCard {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "waveform.path.ecg", title: "核心体检")
                LazyVGrid(columns: cols, spacing: 10) {
                    tile(value: retention.map { String(format: "%.1f", $0) } ?? "--",
                         unit: "%", label: "真实容量保持", note: "相对峰值",
                         accent: healthColor(retention))
                    tile(value: r.cycleCount.map(String.init) ?? "--",
                         unit: "次", label: "循环次数", note: "累计充放电", accent: theme.ink)
                    tile(value: ra.map(String.init) ?? "--",
                         unit: "mΩ", label: "电芯内阻", note: raVerdict(ra), accent: raColor(ra))
                    tile(value: r.nominalCapacity.map(String.init) ?? "--",
                         unit: "mAh", label: "当前满充", note: "实测 NCC", accent: theme.ink)
                    tile(value: r.maxFCC.map(String.init) ?? "--",
                         unit: "mAh", label: "历史峰值", note: "≈出厂满充", accent: theme.ink)
                    tile(value: r.designCapacity.map(String.init) ?? "--",
                         unit: "mAh", label: "设计容量",
                         note: r.designInferred ? "反推" : "标称", accent: theme.secondary)
                }
            }
        }
    }

    private func tile(value: String, unit: String, label: String, note: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(.title2, design: .rounded).weight(.bold).monospacedDigit())
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(unit).font(.caption2).foregroundStyle(theme.secondary)
            }
            Text(label).font(.caption.weight(.medium)).foregroundStyle(theme.ink)
            Text(note).font(.caption2).foregroundStyle(theme.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
        .padding(10)
        .background(theme.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    // MARK: - 容量明细

    private func capacityCard(_ r: SLBatteryReport) -> some View {
        slCard {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "battery.100", title: "容量明细")
                VStack(spacing: 0) {
                    row("Apple 官方健康度",
                        r.systemHealthPercent.map { String(format: "%.0f%%", $0) } ?? "--",
                        note: "设置内封顶 100%")
                    row("当前满充容量 NCC", r.nominalCapacity.map { "\($0) mAh" } ?? "--")
                    row("原始最大容量", r.rawMaxCapacity.map { "\($0) mAh" } ?? "--",
                        note: "AppleRawMaxCapacity")
                    row("满充区间 FCC", fccRange(r))
                    row("化学满充 Qmax", r.qmaxCell0.map { "\($0) mAh" } ?? "--", note: qmaxRange(r))
                    row("上次 Qmax 校准", r.cycleCountLastQmax.map { "第 \($0) 次循环" } ?? "--", last: true)
                }
            }
        }
    }

    private func row(_ label: String, _ value: String, note: String? = nil, last: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(.subheadline).foregroundStyle(theme.ink)
                    if let note { Text(note).font(.caption2).foregroundStyle(theme.secondary) }
                }
                Spacer(minLength: 10)
                Text(value).font(.subheadline.bold().monospacedDigit()).foregroundStyle(theme.ink)
            }
            .padding(.vertical, 9)
            if !last { Divider().background(theme.hairline) }
        }
    }

    // MARK: - 趋势 / 内阻图表见下方 trendCard / resistanceCard
    // MARK: - 寿命极值

    private func lifetimeCard(_ r: SLBatteryReport) -> some View {
        slCard {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "gauge.with.dots.needle.67percent", title: "寿命极值")
                Text("以下为电量计记录的一生累计极值，不随当天变化。")
                    .font(.caption2).foregroundStyle(theme.secondary)
                VStack(spacing: 0) {
                    row("电压区间", voltageRange(r))
                    row("峰值充电", r.maxChargeCurrentMA.map { "\($0) mA" } ?? "--",
                        note: r.peakChargePowerW.map { String(format: "约 %.0f W", $0) })
                    row("峰值放电", r.maxDischargeCurrentMA.map { "\($0) mA" } ?? "--",
                        note: r.peakDischargePowerW.map { String(format: "约 %.0f W", $0) })
                    row("温度区间", tempRange(r),
                        note: r.avgTempC.map { String(format: "均温 %.0f℃", $0) })
                    row("累计工作时长", r.totalOperatingHours.map { "\($0) 小时" } ?? "--")
                    row("制造批次", r.manufactureWeekText ?? (r.weekMfd.map(String.init) ?? "--"),
                        note: "WeekMfd 原始值", last: true)
                }
            }
        }
    }

    // MARK: - 验机

    private func authenticityCard(_ r: SLBatteryReport) -> some View {
        let serialChanged = r.batterySerialChanged ?? 0
        let original = serialChanged == 0
        return slCard {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "checkmark.seal.fill", title: "验机参考")
                HStack(spacing: 8) {
                    Image(systemName: original ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(original ? SLTheme.success : SLTheme.warning)
                    Text(original ? "电芯序列号未变更（倾向原装）" : "电芯序列号曾变更（可能换过电芯）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.ink)
                }
                VStack(spacing: 0) {
                    row("电芯序列号变更次数", "\(serialChanged)", note: "0 = 原装")
                    row("意外关机计数", r.lifetimeUPOCount.map(String.init) ?? "--", note: "0 = 正常")
                    row("演示机高电量天数", r.kioskHighSocDays.map(String.init) ?? "--", note: "0 = 非展示机")
                    row("安全事件累计", "\(r.safetyEventTotal)",
                        note: r.safetyEventCount > 0 ? "检查了 \(r.safetyEventCount) 项" : nil,
                        last: true)
                }
                Text("以上为底层日志的验机线索，仅供参考，不能替代官方售后检测。")
                    .font(.caption2).foregroundStyle(theme.secondary)
            }
        }
    }

    // MARK: - 趋势（Swift Charts）

    private func trendCard(_ r: SLBatteryReport) -> some View {
        let capSamples = r.samples.filter { $0.nominalMah != nil }
        let socSamples = r.samples.filter { $0.dailyMinSoc != nil && $0.dailyMaxSoc != nil }
        // Chart 的 content 闭包是 @escaping：主题色先用局部值取出，避免在闭包里捕获 self。
        let accent = theme.accent
        return slCard {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "chart.xyaxis.line", title: "历史趋势")
                if capSamples.count >= 2 {
                    Text("满充容量（mAh）").font(.caption.weight(.medium)).foregroundStyle(theme.secondary)
                    Chart(capSamples) { s in
                        LineMark(x: .value("日期", s.date),
                                 y: .value("满充", s.nominalMah ?? 0))
                            .foregroundStyle(accent)
                            .interpolationMethod(.monotone)
                        PointMark(x: .value("日期", s.date),
                                  y: .value("满充", s.nominalMah ?? 0))
                            .foregroundStyle(accent)
                            .symbolSize(28)
                    }
                    .chartYScale(domain: .automatic(includesZero: false))
                    .frame(height: 150)
                }
                if socSamples.count >= 2 {
                    Text("每日电量区间（%）").font(.caption.weight(.medium)).foregroundStyle(theme.secondary)
                        .padding(.top, 4)
                    Chart(socSamples) { s in
                        BarMark(x: .value("日期", s.date, unit: .day),
                                yStart: .value("最低", s.dailyMinSoc ?? 0),
                                yEnd: .value("最高", s.dailyMaxSoc ?? 0),
                                width: .fixed(10))
                            .foregroundStyle(accent.opacity(0.75))
                            .cornerRadius(3)
                    }
                    .chartYScale(domain: 0...100)
                    .frame(height: 130)
                    Text("每条柱子是当天用到的最低与充到的最高电量，长期维持 20–80% 最护电池。")
                        .font(.caption2).foregroundStyle(theme.secondary)
                }
                if capSamples.count < 2 && socSamples.count < 2 {
                    Text("只解析到 1 天日志，趋势图需要至少 2 天记录。开启「共享 iPhone 分析」后每天会自动积累。")
                        .font(.footnote).foregroundStyle(theme.secondary)
                }
            }
        }
    }

    // MARK: - 内阻分布

    @ViewBuilder
    private func resistanceCard(_ r: SLBatteryReport) -> some View {
        if !r.raTable.isEmpty {
            let charted = r.raTable.filter { $0.id <= 13 }
            // Chart 闭包 @escaping，主题色取局部值避免捕获 self。
            let accent = theme.accent
            slCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        sectionHeader(icon: "chart.bar.xaxis", title: "内阻分布")
                        Spacer()
                        if let ra = r.weightedRa {
                            Text("加权 \(ra) mΩ")
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(raColor(r.weightedRa))
                        }
                    }
                    Chart(charted) { p in
                        BarMark(x: .value("档位", "R\(p.id)"),
                                y: .value("内阻", p.resistanceMOhm),
                                width: .fixed(12))
                            .foregroundStyle(accent)
                            .cornerRadius(2)
                    }
                    .frame(height: 140)
                    Text("R1–R13 是不同电量下的电芯内阻（mΩ），越低越健康；R14/R15 为放电截止档，阻值天然偏高，未计入。")
                        .font(.caption2).foregroundStyle(theme.secondary)
                }
            }
        }
    }

    // MARK: - 全字段 / 诊断

    private func rawCard(_ r: SLBatteryReport) -> some View {
        slCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("全部底层字段（\(r.rawTelemetry.count) 项）")
                        .font(.subheadline.weight(.medium)).foregroundStyle(theme.ink)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = r.rawTelemetry.map { "\($0.key) = \($0.value)" }
                            .joined(separator: "\n")
                        copiedRaw = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedRaw = false }
                    } label: {
                        Label(copiedRaw ? "已复制" : "一键复制",
                              systemImage: copiedRaw ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(theme.accent)
                }
                DisclosureGroup(showRaw ? "收起字段列表" : "展开查看全部字段", isExpanded: $showRaw) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(r.rawTelemetry) { item in
                            HStack(alignment: .firstTextBaseline) {
                                Text(item.key).font(.caption.monospaced()).foregroundStyle(theme.secondary)
                                Spacer(minLength: 8)
                                Text(item.value).font(.caption.bold().monospacedDigit()).foregroundStyle(theme.ink)
                            }
                            Divider().background(theme.hairline)
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.footnote)
            }
        }
    }

    private var diagCard: some View {
        slCard {
            DisclosureGroup("诊断日志（纯只读 · 零风险）", isExpanded: $showDiag) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(vm.logs.joined(separator: "\n"))
                        .font(.caption2.monospaced())
                        .foregroundStyle(theme.secondary)
                        .textSelection(.enabled)
                        .padding(.top, 6)
                    Button {
                        UIPasteboard.general.string = vm.logs.joined(separator: "\n")
                        copiedDiag = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedDiag = false }
                    } label: {
                        Label(copiedDiag ? "已复制" : "复制诊断日志",
                              systemImage: copiedDiag ? "checkmark" : "doc.on.doc")
                            .font(.footnote)
                    }
                    .tint(theme.accent)
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(theme.ink)
        }
    }

    // MARK: - 屏幕信息

    /// 屏幕参数来自 UIScreen 实时读数，亮度单独监听系统通知刷新。
    /// 与电池日志无关，因此放在 `if let r = vm.report` 之外。
    private func screenCard() -> some View {
        let screen = UIScreen.main
        let pt = screen.bounds.size
        let px = screen.nativeBounds.size
        let scale = screen.scale
        let nativeScale = screen.nativeScale
        let brightnessPct = Int((screenBrightness * 100).rounded())
        let cols = [GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)]
        return slCard {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeader(icon: "display", title: "屏幕信息")
                LazyVGrid(columns: cols, spacing: 10) {
                    tile(value: "\(Int(pt.width))×\(Int(pt.height))", unit: "pt",
                         label: "逻辑分辨率", note: "App 布局坐标", accent: theme.ink)
                    tile(value: "\(Int(px.width))×\(Int(px.height))", unit: "px",
                         label: "物理分辨率", note: "屏幕实际像素", accent: theme.ink)
                    tile(value: String(format: "%.1f", Double(scale)), unit: "x",
                         label: "缩放比例", note: "Pt→Px 倍率", accent: theme.ink)
                    tile(value: String(format: "%.1f", Double(nativeScale)), unit: "x",
                         label: "原生缩放", note: "屏幕实际倍率", accent: theme.ink)
                    tile(value: "\(brightnessPct)", unit: "%",
                         label: "当前亮度", note: "跟随系统实时值", accent: theme.accent)
                }
            }
        }
    }

    private func refreshBrightness() {
        screenBrightness = Double(UIScreen.main.brightness)
    }

    // MARK: - 组件 / 取值

    private func slCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func sectionHeader(icon: String, title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(theme.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            Text(title).font(.headline).foregroundStyle(theme.ink)
        }
    }

    private func healthColor(_ pct: Double?) -> Color {
        guard let p = pct else { return theme.ink }
        if p >= 90 { return SLTheme.success }
        if p >= 80 { return SLTheme.warning }
        return SLTheme.danger
    }

    private func raColor(_ ra: Int?) -> Color {
        guard let v = ra else { return theme.ink }
        if v <= 50 { return SLTheme.success }
        if v <= 85 { return SLTheme.warning }
        return SLTheme.danger
    }

    private func raVerdict(_ ra: Int?) -> String {
        guard let v = ra else { return "—" }
        if v <= 50 { return "极佳" }
        if v <= 85 { return "良好" }
        if v <= 120 { return "一般" }
        return "偏高"
    }

    private func fccRange(_ r: SLBatteryReport) -> String {
        guard let lo = r.minFCC, let hi = r.maxFCC else { return "--" }
        return "\(lo) – \(hi) mAh"
    }

    private func qmaxRange(_ r: SLBatteryReport) -> String? {
        guard let lo = r.minQmax, let hi = r.maxQmax else { return nil }
        return "区间 \(lo) – \(hi)"
    }

    private func voltageRange(_ r: SLBatteryReport) -> String {
        guard let lo = r.minPackVoltageMV, let hi = r.maxPackVoltageMV else { return "--" }
        return "\(lo) – \(hi) mV"
    }

    private func tempRange(_ r: SLBatteryReport) -> String {
        guard let lo = r.minTempC, let hi = r.maxTempC else { return "--" }
        return String(format: "%.1f – %.1f ℃", lo, hi)
    }
}

/// 电池遥测视图模型。
@MainActor
final class SLBatteryViewModel: ObservableObject {
    @Published var report: SLBatteryReport?
    @Published var errorMessage: String?
    @Published var logs: [String] = []
    @Published var loading = false

    func refreshFromSystem() async {
        guard !loading else { return }
        loading = true
        errorMessage = nil
        let outcome = await Task.detached(priority: .userInitiated) {
            SLBatteryService.loadFromSystem()
        }.value
        report = outcome.report
        errorMessage = outcome.error
        logs = outcome.logs
        loading = false
    }

    func importFile(_ url: URL) async {
        guard !loading else { return }
        loading = true
        errorMessage = nil
        let outcome = await Task.detached(priority: .userInitiated) {
            SLBatteryService.loadFromImportedFile(url)
        }.value
        report = outcome.report
        errorMessage = outcome.error
        logs = outcome.logs
        loading = false
    }
}
