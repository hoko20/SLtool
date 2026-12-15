import SwiftUI

/// 开屏广告缓存锁死的规则管理页：对标上游 CustomAdWatchStore + 白名单机制。
/// - 自定义监控路径：手动添加任意容器相对路径长期盯着，覆盖非主流 SDK 扫不到的情况。
/// - 白名单：按 App 或「App + 相对路径」排除，避免误伤用户数据。
/// 每次增删改都即时写入 UserDefaults 并发通知，广告锁死页收到后自动重扫。
struct SLAdCacheRulesView: View {
    @EnvironmentObject private var theme: AppTheme
    @Environment(\.dismiss) private var dismiss

    @State private var tab: Int = 0
    @State private var watchPaths = SLAdWatchRules.shared.watchPaths
    @State private var whitelist = SLAdWatchRules.shared.whitelist

    // 添加表单
    @State private var inputBundle = ""
    @State private var inputPath = ""
    @State private var inputNote = ""
    @State private var showAdd = false
    @State private var formError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Picker("规则类型", selection: $tab) {
                        Text("自定义路径").tag(0)
                        Text("白名单").tag(1)
                    }
                    .pickerStyle(.segmented)

                    if tab == 0 {
                        watchSection
                    } else {
                        whitelistSection
                    }

                    noteCard
                }
                .padding(16)
            }
            .slPageBackground()
            .tint(theme.accent)
            .navigationTitle("监控规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        clearForm()
                        showAdd = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(theme.accent)
                    }
                }
            }
            .sheet(isPresented: $showAdd) { addSheet }
        }
    }

    // MARK: - 自定义监控路径

    private var watchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("自定义监控路径",
                         subtitle: "手动指定容器内的广告目录，每次扫描都会检查，命中即列入可清理目标。")

            if watchPaths.isEmpty {
                emptyRow("暂无自定义路径。若某个 App 用了非主流 SDK 扫不到，可在这里手动加它的广告缓存目录。")
            } else {
                ForEach(watchPaths) { rule in
                    HStack(spacing: 10) {
                        Image(systemName: "folder.badge.gearshape")
                            .font(.system(size: 15))
                            .foregroundStyle(theme.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rule.label)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                            Text(rule.bundleID.isEmpty ? "所有 App" : rule.bundleID)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(rule.relPath)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: watchEnabledBinding(rule.id))
                            .labelsHidden()
                            .tint(theme.accent)
                        Button(role: .destructive) { removeWatch(rule.id) } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(11)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    private func watchEnabledBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { watchPaths.first { $0.id == id }?.enabled ?? false },
            set: { newValue in
                guard let i = watchPaths.firstIndex(where: { $0.id == id }) else { return }
                watchPaths[i].enabled = newValue
                SLAdWatchRules.shared.watchPaths = watchPaths
            }
        )
    }

    private func removeWatch(_ id: String) {
        watchPaths.removeAll { $0.id == id }
        SLAdWatchRules.shared.watchPaths = watchPaths
    }

    // MARK: - 白名单

    private var whitelistSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("白名单",
                         subtitle: "只填 Bundle ID 会跳过整个 App；再加相对路径则只跳过该路径。加白后自动重扫。")

            if whitelist.isEmpty {
                emptyRow("暂无白名单。内置路径表或递归扫描若误伤了某个目录，可把整个 App 或具体路径加白。")
            } else {
                ForEach(whitelist) { item in
                    HStack(spacing: 10) {
                        Image(systemName: "hand.raised")
                            .font(.system(size: 15))
                            .foregroundStyle(SLTheme.success)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.raw)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if !item.note.isEmpty {
                                Text(item.note)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 4)
                        Button(role: .destructive) { removeWhite(item.id) } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(11)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    private func removeWhite(_ raw: String) {
        whitelist.removeAll { $0.id == raw }
        SLAdWatchRules.shared.whitelist = whitelist
    }

    // MARK: - 公共组件

    private func sectionTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 2)
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(13)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("路径填写说明", systemImage: "info.circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.accent)
            Text("相对路径从 App 容器根目录写起，例如 Library/Caches/MyAdCache。白名单的 Bundle ID 与路径用竖线 | 分隔为一条规则；扫描时先排除整个 App，再排除精确路径。规则变更会立即保存到本机，不影响其它功能。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(theme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 添加表单

    private var addSheet: some View {
        NavigationStack {
            Form {
                Section(header: Text(tab == 0 ? "新增自定义路径" : "新增白名单")) {
                    TextField(tab == 0 ? "Bundle ID（可留空 = 所有 App）" : "Bundle ID（必填）",
                              text: $inputBundle)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField(tab == 0 ? "相对路径，如 Library/Caches/MyAd" : "相对路径（留空 = 整个 App 加白）",
                              text: $inputPath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("备注名称（可选）", text: $inputNote)
                    if let formError {
                        Text(formError)
                            .font(.system(size: 11))
                            .foregroundStyle(SLTheme.danger)
                    }
                }
                Section {
                    Text(tab == 0
                         ? "自定义路径会随每次扫描自动检查；路径必须真实存在才会列入目标。留空 Bundle ID 表示对所有 App 都检查该路径。"
                         : "只填 Bundle ID = 整个 App 跳过；填了相对路径 = 只跳过该路径。内置路径表、递归扫描和自定义路径都会遵守白名单。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .navigationTitle("添加规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { clearForm(); showAdd = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveRule() }
                }
            }
        }
    }

    private func clearForm() {
        inputBundle = ""
        inputPath = ""
        inputNote = ""
        formError = nil
    }

    private func saveRule() {
        let bundle = inputBundle.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = inputPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = inputNote.trimmingCharacters(in: .whitespacesAndNewlines)

        if tab == 0 {
            guard !path.isEmpty else {
                formError = "相对路径不能为空"
                return
            }
            let item = SLAdWatchRules.WatchPath(
                bundleID: bundle,
                relPath: path,
                label: note.isEmpty ? "自定义监控路径" : note
            )
            // 按 id（bundleID|relPath）去重：同路径不同备注也不能重复，避免 ForEach 重复 id
            guard !watchPaths.contains(where: { $0.id == item.id }) else {
                formError = "这条规则已经存在（同一 App 的同一路径）"
                return
            }
            watchPaths.append(item)
            SLAdWatchRules.shared.watchPaths = watchPaths
        } else {
            guard !bundle.isEmpty else {
                formError = "Bundle ID 不能为空"
                return
            }
            let item = SLAdWatchRules.WhitelistEntry(
                raw: path.isEmpty ? bundle : bundle + "|" + path,
                note: note
            )
            // 按 raw 去重：同一 App/路径即使备注不同也算重复
            guard !whitelist.contains(where: { $0.id == item.id }) else {
                formError = "这条规则已经存在（同一 App 或路径）"
                return
            }
            whitelist.append(item)
            SLAdWatchRules.shared.whitelist = whitelist
        }
        clearForm()
        showAdd = false
    }
}
