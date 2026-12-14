import SwiftUI

/// 签名注入工具的「存储与缓存」页（对齐 LCSign「存储空间」）：
/// 按占用从大到小列出分类，展开可查看文件夹里的具体文件并单独勾选清理；
/// 风险分级标签提示清理后果，底部显示已选重要数据警告与批量清理。
struct SIStorageView: View {
    @StateObject private var workspace = SIWorkspace.shared
    /// 订阅主题：SIPalette 派生自 AppTheme，读一次 theme.accent 建立刷新链，
    /// 让右上角刷新按钮等静态派生色在改主题后立即重绘。
    @EnvironmentObject private var theme: AppTheme
    /// 默认安全选项：进入时自动勾选「可重新获取」的缓存，避免误删证书 / 项目 / 插件。
    @AppStorage("si.storage.safeDefaults") private var useSafeDefaults = true
    @State private var categories: [SIStorageCategory] = []
    /// 已勾选待清理的文件（id = url.path）
    @State private var selectedFiles: Set<String> = []
    /// 展开的分类
    @State private var expanded: Set<SIStorageCategory.Kind> = []
    @State private var showConfirm = false
    @State private var toast: String?

    private var totalBytes: Int64 {
        categories.reduce(0) { $0 + $1.bytes }
    }

    private var selectedItems: [SIStorageFile] {
        categories.flatMap(\.files).filter { selectedFiles.contains($0.id) }
    }

    private var selectedBytes: Int64 {
        selectedItems.reduce(0) { $0 + $1.bytes }
    }

    private var selectedImportantCount: Int {
        selectedItems.filter { $0.isImportant }.count
    }

    private var totalFileCount: Int {
        categories.reduce(0) { $0 + $1.fileCount }
    }

    private func files(for cat: SIStorageCategory) -> [SIStorageFile] { cat.files }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerCard
                safeOptionRow
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        SISection(title: "清理项目", subtitle: "按占用从大到小 · 展开可单独勾选")
                        Spacer()
                        if !selectedFiles.isEmpty {
                            Button { selectedFiles.removeAll() } label: {
                                Text("取消勾选").font(.system(size: 12, weight: .medium)).foregroundStyle(SIPalette.celadon)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    ForEach(categories) { cat in
                        categoryCard(cat)
                    }
                }
                footnote
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        // 清理条用 safeAreaInset 占据底部安全区，避免被 iOS26 悬浮 TabView 盖住导致点不到。
        .safeAreaInset(edge: .bottom, spacing: 0) { cleanBar }
        .slPageBackground()
        .tint(theme.accent) // 读取 theme 建立刷新链：改主题后本页所有 SIPalette 派生色立即重绘
        .navigationTitle("存储空间")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { refresh() } label: {
                    ZStack {
                        Circle().fill(theme.accent.opacity(0.12))
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.accentDeep)
                    }
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
                }
            }
        }
        .onAppear(perform: refresh)
        .overlay(alignment: .top) { toastView }
        .overlay { confirmOverlay }
        .animation(.easeOut(duration: 0.2), value: toast)
    }

    // MARK: - 顶部概览

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .lastTextBaseline, spacing: 6) {
                Text(Self.fmt(totalBytes))
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundStyle(SIPalette.ink)
                Text("总占用 · \(totalFileCount) 个文件")
                    .font(.system(size: 11))
                    .foregroundStyle(SIPalette.secondary)
            }
            Text("全部位于 IPA签名自己的目录，不影响 SLtool 的账号与「应用」。")
                .font(.system(size: 10.5))
                .foregroundStyle(SIPalette.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(SIPalette.hairline, lineWidth: 0.8))
    }

    // MARK: - 默认安全选项

    private var safeOptionRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous).fill(theme.accent.opacity(0.12))
                    Image(systemName: "shield.checkered")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.accentDeep)
                }
                .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("默认安全清理")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(SIPalette.ink)
                    Text("进入时自动勾选「可重新获取」的缓存与临时文件，不误删证书 / 项目 / 插件。")
                        .font(.system(size: 10))
                        .foregroundStyle(SIPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Toggle("", isOn: $useSafeDefaults)
                    .labelsHidden()
                    .tint(theme.accent)
                    .onChange(of: useSafeDefaults) { _, _ in applySafeDefaultsIfNeeded() }
            }
        }
        .padding(12)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(SIPalette.hairline, lineWidth: 0.8))
    }

    // MARK: - 分类卡（可展开）

    private func categoryCard(_ cat: SIStorageCategory) -> some View {
        let isExpanded = expanded.contains(cat.kind)
        let catSelected = !cat.files.isEmpty && cat.files.allSatisfy { selectedFiles.contains($0.id) }
        let pct = totalBytes > 0 ? Double(cat.bytes) / Double(totalBytes) : 0
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                // 整类勾选
                Button {
                    toggleCategory(cat)
                } label: {
                    Image(systemName: catSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 21))
                        .foregroundStyle(catSelected ? SIPalette.celadon : SIPalette.tertiary)
                }
                .buttonStyle(.plain)

                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SIPalette.celadonSoft)
                    Image(systemName: cat.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(SIPalette.celadon)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(cat.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                        riskBadge(cat.risk)
                    }
                    Text(cat.detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(SIPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(String(format: "%.0f%%", pct * 100))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(SIPalette.tertiary)
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { toggleExpand(cat.kind) } }
                Spacer(minLength: 2)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(Self.fmt(cat.bytes))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(SIPalette.ink)
                    // 展开 / 收起
                    Button {
                        withAnimation { toggleExpand(cat.kind) }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                            .frame(width: 26, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(13)

            if isExpanded {
                Divider().background(SIPalette.hairline).padding(.horizontal, 13)
                if cat.files.isEmpty {
                    Text("该分类暂无文件")
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.tertiary)
                        .padding(.horizontal, 13).padding(.vertical, 10)
                } else {
                    ForEach(cat.files) { file in fileRow(file) }
                }
            }
        }
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(SIPalette.hairline, lineWidth: 0.8))
    }

    private func riskBadge(_ risk: SIStorageCategory.Risk) -> some View {
        let text: String
        let tone: SIPalette.Tone
        switch risk {
        case .reobtainable:
            text = "可重新获取"
            tone = .celadon
        case .important:
            text = "重要"
            tone = .warning
        case .highRisk:
            text = "高风险"
            tone = .danger
        }
        return SIBadge(text: text, tone: tone)
    }

    private func fileRow(_ file: SIStorageFile) -> some View {
        let sel = selectedFiles.contains(file.id)
        return HStack(spacing: 10) {
            Button { toggleFile(file) } label: {
                Image(systemName: sel ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(sel ? SIPalette.celadon : SIPalette.tertiary)
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(SIPalette.ink)
                    .lineLimit(1).truncationMode(.middle)
                Text(file.subPath)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(SIPalette.tertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .contentShape(Rectangle())
            .onTapGesture { toggleFile(file) }
            Spacer(minLength: 2)
            Text(Self.fmt(file.bytes))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(SIPalette.secondary)
        }
        .padding(.horizontal, 13).padding(.vertical, 8)
    }

    private var footnote: some View {
        Text("勾选后点底部「清理已选」执行。可重新获取项会自动重建；重要项删除后可重新打包；高风险项（源 IPA / 插件 / 证书 / 描述文件）删除后需重新导入。所有清理只作用于本工具目录，无法撤销。")
            .font(.system(size: 10.5))
            .foregroundStyle(SIPalette.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 底部清理条（对齐 LCSign）

    @ViewBuilder
    private var cleanBar: some View {
        if !selectedFiles.isEmpty {
            SIBottomBar {
                VStack(spacing: 8) {
                    if selectedImportantCount > 0 {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(SIPalette.warning)
                            Text("已选择 \(selectedImportantCount) 项重要 / 高风险数据，删除后需重新打包或导入。")
                                .font(.system(size: 10.5))
                                .foregroundStyle(SIPalette.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button { showConfirm = true } label: {
                        Text("清理已选 \(Self.fmt(selectedBytes))")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(SIPalette.danger, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var confirmOverlay: some View {
        if showConfirm {
            SLConfirmDialog(title: "清理已选文件？",
                            message: "将删除勾选的 \(selectedItems.count) 个文件，释放约 \(Self.fmt(selectedBytes))。\(selectedImportantCount > 0 ? "其中包含重要 / 高风险数据，删除后需重新打包或导入。" : "")此操作无法撤销。",
                            confirmTitle: "清理",
                            confirmRole: .destructive) {
                showConfirm = false
                clean()
            } onCancel: { showConfirm = false }
        }
    }

    private var toastView: some View {
        Group {
            if let toast {
                SLToast(text: toast, style: .success)
                    .padding(.horizontal, 16).padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation { self.toast = nil }
                    }
            }
        }
    }

    // MARK: - 逻辑

    private func refresh() {
        categories = workspace.storageBreakdown()
        // 清掉已不存在的文件勾选
        let valid = Set(categories.flatMap(\.files).map(\.id))
        selectedFiles = selectedFiles.intersection(valid)
        // 默认安全选项开启时，每次扫描补齐「可重新获取」项；关闭时尊重用户当前勾选。
        if useSafeDefaults { selectedFiles.formUnion(safeFileIDs()) }
    }

    private func safeFileIDs() -> Set<String> {
        Set(categories
            .filter { $0.risk == .reobtainable && $0.cleanable }
            .flatMap(\.files)
            .map(\.id))
    }

    /// 开关切换时调用：开启则批量勾选安全项，关闭只撤销安全项、保留用户手动勾选的其它项。
    /// 只动「可重新获取」这一类，绝不碰证书 / 项目 / 插件 / 描述文件等高风险数据。
    private func applySafeDefaultsIfNeeded() {
        if useSafeDefaults {
            selectedFiles.formUnion(safeFileIDs())
        } else {
            selectedFiles.subtract(safeFileIDs())
        }
    }

    private func toggleExpand(_ kind: SIStorageCategory.Kind) {
        if expanded.contains(kind) { expanded.remove(kind) } else { expanded.insert(kind) }
    }

    private func toggleFile(_ file: SIStorageFile) {
        if selectedFiles.contains(file.id) { selectedFiles.remove(file.id) }
        else { selectedFiles.insert(file.id) }
    }

    private func toggleCategory(_ cat: SIStorageCategory) {
        let ids = cat.files.map(\.id)
        let allSelected = ids.allSatisfy { selectedFiles.contains($0) }
        if allSelected { selectedFiles.subtract(ids) }
        else { selectedFiles.formUnion(ids) }
    }

    private func clean() {
        guard !selectedItems.isEmpty else { return }
        let urls = selectedItems.map(\.url)
        let before = workspace.storageBreakdown().flatMap(\.files).map(\.id)
        let freed = workspace.cleanStorageFiles(urls: urls)
        // 以「实际消失的文件数」判定清理是否真的生效，避免删除失败仍提示成功。
        let after = Set(workspace.storageBreakdown().flatMap(\.files).map(\.id))
        let removed = before.filter { !after.contains($0) }.count
        selectedFiles.removeAll()
        refresh()
        if removed == 0 {
            withAnimation { toast = "清理失败，文件可能被占用，请重试" }
        } else {
            withAnimation { toast = "已清理 \(removed) 个文件，释放 \(Self.fmt(freed))" }
        }
    }

    private static func fmt(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - 文件风险判定

private extension SIStorageFile {
    /// 是否属于「重要 / 高风险」：除临时文件外都需要重新打包或导入。
    var isImportant: Bool { url.path.hasPrefix(SIPaths.work.path) == false }
}
