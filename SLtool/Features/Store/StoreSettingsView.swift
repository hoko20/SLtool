import SwiftUI

/// 商店 / IPA 下载设置。从商店页右上角进入，把「获取链」相关的设置集中在一处，
/// 不混进全局设置页。涵盖：验证组件地址、下载偏好、组件管理。
struct StoreSettingsView: View {
    @StateObject private var settingsStore = StoreSettingsStore.shared
    @StateObject private var versionSourceStore = SLVersionSourceStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var urlDraft = StoreAuthEngine.builtinRuntimeURL
    @State private var runtimeBusy = false
    @State private var runtimeStage: String?
    @State private var runtimeMessage: String?
    @State private var showResetConfirm = false
    @State private var sourceCheckBusy = false
    @State private var sourceCheckMessage: String?
    @State private var editingSourceID: UUID?

    private var settings: StoreSettings { settingsStore.settings }

    /// escaping 闭包（Picker/Stepper/onChange）里不能直接改 struct View 的计算属性，
    /// 统一走这个基于引用语义的更新入口。
    private func update(_ mutate: (inout StoreSettings) -> Void) {
        var value = settingsStore.settings
        mutate(&value)
        settingsStore.settings = value
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    runtimeCard
                    versionSourceCard
                    downloadCard
                    introCard
                }
                .padding(18)
            }
            .background(SLTheme.background)
            .navigationTitle("商店设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                urlDraft = settings.runtimeURL
            }
            .alert("恢复默认设置", isPresented: $showResetConfirm) {
                Button("取消", role: .cancel) {}
                Button("恢复", role: .destructive) { resetSettings() }
            } message: {
                Text("将验证组件地址与下载偏好恢复为默认值。已下载的验证组件不受影响。")
            }
        }
    }

    // MARK: - 验证组件

    private var runtimeCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "shield.lefthalf.filled")
                        .foregroundStyle(SLTheme.accent)
                    Text("验证组件").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    statusBadge
                }

                Text("首次登录下载账号时需要一套约 55MB 的验证组件（zip）。下方默认已填好内置托管地址，可直接用；也可改成自己的直链（如 GitHub Release 附件地址）。下载后会检查解压文件是否完整。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 6) {
                    Text("zip 下载地址").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    TextField("https://.../sap-runtime.zip", text: $urlDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(size: 12))
                        .padding(10)
                        .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .onChange(of: urlDraft) { _, newValue in update { $0.runtimeURL = newValue } }
                }

                if let runtimeStage {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.7)
                        Text(runtimeStage).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
                if let runtimeMessage {
                    Text(runtimeMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(runtimeMessage.contains("失败") || runtimeMessage.contains("不完整")
                                         ? SLTheme.danger : SLTheme.success)
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await downloadRuntime(force: true) }
                    } label: {
                        Label("下载 / 重新安装", systemImage: "arrow.down.circle")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(SLTheme.accent)
                    .disabled(runtimeBusy || !settings.hasValidRuntimeURL)

                    if StoreAuthEngine.runtimeReady {
                        Button(role: .destructive) {
                            StoreAuthEngine.removeRuntime()
                            runtimeMessage = "已清除验证组件"
                        } label: {
                            Label("清除", systemImage: "trash")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(runtimeBusy)
                    }
                }

                if !settings.hasValidRuntimeURL {
                    Text("请先填写合法的 http/https 地址，再下载组件。")
                        .font(.system(size: 10.5)).foregroundStyle(SLTheme.warning)
                }
            }
        }
    }

    private var statusBadge: some View {
        let ready = StoreAuthEngine.runtimeReady
        return SLBadge(text: ready ? "已就绪" : "未安装",
                       color: ready ? SLTheme.success : SLTheme.tertiary)
    }

    // MARK: - 历史版本来源

    private var versionSourceCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(SLTheme.accent)
                    Text("历史版本来源").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("\(versionSourceStore.sources.filter(\.enabled).count) 个启用")
                        .font(.system(size: 11)).foregroundStyle(.tertiary)
                }

                Text("历史版本来自以下公开 JSON 接口（默认 Timbrd / Bilin / iosdump）。全部并发查询后合并；可停用单个来源、改成自己的 https 地址（地址需含 {id} 或 {appId} 占位符），也可添加自定义来源。Apple 官方页面本身不提供完整历史版本。")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(versionSourceStore.sources) { source in
                    sourceRow(source)
                }

                if let sourceCheckMessage {
                    Text(sourceCheckMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(sourceCheckMessage.contains("失败") || sourceCheckMessage.contains("0 个")
                                         ? SLTheme.danger : SLTheme.success)
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await checkSources() }
                    } label: {
                        Label(sourceCheckBusy ? "检测中…" : "检测来源", systemImage: "bolt")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered).controlSize(.small).tint(SLTheme.accent)
                    .disabled(sourceCheckBusy)

                    Button {
                        addSource()
                    } label: {
                        Label("添加", systemImage: "plus")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered).controlSize(.small)

                    Button {
                        SLVersionService.shared.clearCache()
                        sourceCheckMessage = "版本缓存已清除"
                    } label: {
                        Label("清缓存", systemImage: "trash")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }

                Button("恢复默认来源") {
                    versionSourceStore.reset()
                    sourceCheckMessage = nil
                    editingSourceID = nil
                }
                .font(.system(size: 12)).foregroundStyle(SLTheme.accent)
            }
        }
    }

    @ViewBuilder
    private func sourceRow(_ source: SLVersionSource) -> some View {
        if let index = versionSourceStore.sources.firstIndex(where: { $0.id == source.id }) {
            let expanded = editingSourceID == source.id
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { versionSourceStore.sources[index].enabled },
                        set: { value in updateSource(at: index) { $0.enabled = value } }
                    )) {
                        Text(source.name).font(.system(size: 12.5, weight: .medium))
                    }
                    .toggleStyle(.switch)
                    .labelsHidden()

                    Text(source.name).font(.system(size: 12.5, weight: .medium))

                    Spacer()

                    if !source.hasPlaceholder {
                        Text("缺少占位符").font(.system(size: 10)).foregroundStyle(SLTheme.warning)
                    }

                    Button {
                        withAnimation { editingSourceID = expanded ? nil : source.id }
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain).tint(SLTheme.accent)
                }

                if expanded {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("https://.../{id}", text: Binding(
                            get: { versionSourceStore.sources[index].urlTemplate },
                            set: { value in updateSource(at: index) { $0.urlTemplate = value } }
                        ))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.system(size: 11.5))
                        .padding(9)
                        .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        HStack(spacing: 12) {
                            TextField("容器键（可空）", text: Binding(
                                get: { versionSourceStore.sources[index].containerKey },
                                set: { value in updateSource(at: index) { $0.containerKey = value } }
                            ))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(size: 11.5))
                            .padding(9)
                            .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            Toggle("旧→新排序", isOn: Binding(
                                get: { versionSourceStore.sources[index].reverse },
                                set: { value in updateSource(at: index) { $0.reverse = value } }
                            ))
                            .font(.system(size: 11.5))
                        }

                        Button(role: .destructive) {
                            versionSourceStore.sources.remove(at: index)
                        } label: {
                            Label("删除此来源", systemImage: "trash")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                    }
                    .padding(.leading, 4)
                }
            }
        }
    }

    private func updateSource(at index: Int, _ mutate: (inout SLVersionSource) -> Void) {
        var all = versionSourceStore.sources
        guard all.indices.contains(index) else { return }
        mutate(&all[index])
        versionSourceStore.sources = all
    }

    private func addSource() {
        let source = SLVersionSource(
            name: "自定义来源", urlTemplate: "https://example.com/history/{id}",
            containerKey: "data", reverse: false
        )
        versionSourceStore.sources.append(source)
        editingSourceID = source.id
    }

    private func checkSources() async {
        sourceCheckBusy = true
        sourceCheckMessage = nil
        defer { sourceCheckBusy = false }
        let enabled = versionSourceStore.sources.filter(\.enabled)
        guard !enabled.isEmpty else {
            sourceCheckMessage = "请至少启用一个来源"
            return
        }
        var lines: [String] = []
        await withTaskGroup(of: String.self) { group in
            for source in enabled {
                group.addTask {
                    do {
                        let result = try await SLVersionService.shared.check(source)
                        return "\(source.name)：\(result.count) 个版本 · \(String(format: "%.1f", result.seconds))s"
                    } catch {
                        return "\(source.name)：检测失败（\(error.localizedDescription)）"
                    }
                }
            }
            for await line in group { lines.append(line) }
        }
        sourceCheckMessage = lines.joined(separator: "\n")
    }

    // MARK: - 下载偏好

    private var downloadCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down")
                        .foregroundStyle(SLTheme.accent)
                    Text("下载偏好").font(.system(size: 14, weight: .semibold))
                }

                Picker("默认地区", selection: Binding(
                    get: { settings.country },
                    set: { value in update { $0.country = value } }
                )) {
                    ForEach(SLStoreService.countries, id: \.code) { item in
                        Text(item.name).tag(item.code)
                    }
                }

                Picker("默认平台", selection: Binding(
                    get: { settings.platform },
                    set: { value in update { $0.platform = value } }
                )) {
                    ForEach(SLStorePlatform.allCases) { p in Text(p.title).tag(p) }
                }

                Stepper("失败重试：\(settings.retryCount) 次", value: Binding(
                    get: { settings.retryCount },
                    set: { value in update { $0.retryCount = value } }
                ), in: 0...5)

                Stepper("请求超时：\(settings.timeoutSeconds) 秒", value: Binding(
                    get: { settings.timeoutSeconds },
                    set: { value in update { $0.timeoutSeconds = value } }
                ), in: 10...120, step: 5)

                Toggle("仅 Wi-Fi 下载", isOn: Binding(
                    get: { settings.wifiOnly },
                    set: { value in update { $0.wifiOnly = value } }
                ))
                .font(.system(size: 13))

                Toggle("下载后自动安装", isOn: Binding(
                    get: { settings.autoInstall },
                    set: { value in update { $0.autoInstall = value } }
                ))
                .font(.system(size: 13))

                Text("这些偏好会影响商店页的默认地区/平台，以及后续 IPA 下载与安装。")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
        }
    }

    private var introCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill").foregroundStyle(SLTheme.tertiary)
                    Text("说明").font(.system(size: 13, weight: .semibold))
                }
                Text("这里的下载账号与「设置 → 账号与授权」里的签名账号是两套独立体系，互不干扰。验证组件、下载偏好只服务于商店获取 IPA 这一条链。")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("恢复默认设置") { showResetConfirm = true }
                    .font(.system(size: 12))
                    .foregroundStyle(SLTheme.danger)
            }
        }
    }

    // MARK: - 动作

    private func downloadRuntime(force: Bool) async {
        runtimeBusy = true
        runtimeStage = nil
        runtimeMessage = nil
        defer { runtimeBusy = false }
        do {
            try await StoreAuthEngine.shared.ensureRuntime(force: force) { stage in
                runtimeStage = stage.rawValue
            }
            runtimeStage = nil
            let readable = ByteCountFormatter.string(fromByteCount: StoreAuthEngine.runtimeSize, countStyle: .file)
            runtimeMessage = "验证组件已就绪（\(readable)）"
        } catch {
            runtimeStage = nil
            runtimeMessage = "下载失败：\(error.localizedDescription)"
        }
    }

    private func resetSettings() {
        settingsStore.reset()
        urlDraft = StoreAuthEngine.builtinRuntimeURL
        runtimeMessage = "已恢复默认设置"
    }
}
