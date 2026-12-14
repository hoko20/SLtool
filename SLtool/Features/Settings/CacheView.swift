import SwiftUI

/// 缓存管理：列出全部可清理项及大小，支持单项/批量清理。
/// 凭据类（Anisette、证书、配对）清理后会要求重新登录或重新配对。
struct CacheView: View {
    @EnvironmentObject private var model: AppModel

    /// 进页面默认勾好全部安全项；高风险项（凭据/证书/容器副本）仍需用户手动勾选。
    @State private var selected: Set<AppModel.CacheItem> = Set(AppModel.CacheItem.safeItems)
    @State private var confirmItems: Set<AppModel.CacheItem> = []
    @State private var showConfirm = false
    @State private var toast: String?
    /// 展开后展示具体文件的分类
    @State private var expanded: Set<AppModel.CacheItem> = []
    /// 后台枚举好的文件列表（展开才加载，避免进页面就扫几 GB 的容器副本）
    @State private var files: [AppModel.CacheItem: [AppModel.CacheFile]] = [:]

    private var totalBytes: Int64 {
        AppModel.CacheItem.allCases.reduce(0) { $0 + model.cacheSize(of: $1) }
    }

    private var selectedBytes: Int64 {
        selected.reduce(0) { $0 + model.cacheSize(of: $1) }
    }

    private var allSafeSelected: Bool {
        let safe = AppModel.CacheItem.safeItems
        return !safe.isEmpty && safe.allSatisfy(selected.contains)
    }

    /// 选中项里是否包含高风险项（决定按钮颜色与确认文案）
    private var hasDangerousSelection: Bool {
        selected.contains { $0.isDangerous }
    }

    private var confirmMessage: String {
        let titles = confirmItems.map(\.title).joined(separator: "、")
        let risky = confirmItems.filter(\.isDangerous).map(\.title)
        var text = "即将清理：\(titles)。"
        if !risky.isEmpty {
            text += "\n\n注意：\(risky.joined(separator: "、")) 属于高风险项，删除后无法恢复，"
                + "需要重新登录、重新配对或重新导入。"
        }
        return text
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    SLIcon.image("trash")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(SLTheme.accent)
                        .frame(width: 36, height: 36)
                        .background(SLTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全部缓存").font(.system(size: 14, weight: .semibold))
                        Text("共 \(AppModel.CacheItem.allCases.count) 项 · \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))"
                             + " · \(AppModel.CacheItem.allCases.filter(\.isDangerous).count) 项高风险默认不选")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    // 只勾选安全项；高风险项必须由用户逐项选择
                    Button(allSafeSelected ? "取消全选" : "全选安全项") {
                        if allSafeSelected {
                            selected.removeAll()
                        } else {
                            selected.formUnion(AppModel.CacheItem.safeItems)
                        }
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                }
                .padding(.vertical, 4)

                Button {
                    requestClean(selected)
                } label: {
                    HStack {
                        Spacer()
                        Label(selected.isEmpty ? "选择要清理的缓存" : "清理所选 \(selected.count) 项 · \(ByteCountFormatter.string(fromByteCount: selectedBytes, countStyle: .file))",
                              systemImage: "trash.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(selected.isEmpty
                      ? Color.secondary.opacity(0.3)
                      : (hasDangerousSelection ? .red : SLTheme.accent))
                .disabled(selected.isEmpty)
            } footer: {
                Text("进入页面默认勾选全部安全项，高风险项不勾选。红色感叹号的项目会删除登录凭据、证书、Ani 节点配置、配对文件或容器应用列表，删除后无法恢复；「全选安全项」也不会选中它们。")
                    .font(.system(size: 11))
            }

            Section {
                ForEach(AppModel.CacheItem.allCases) { item in
                    cacheRow(item)
                        // insetGrouped 下分隔线默认从文字起点开始，左边空一大截像"只画一半"；
                        // 拉到行首图标处，与卡片内容区左边缘对齐。
                        .listRowSeparatorLeading(0)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                requestClean([item])
                            } label: {
                                Label("清理", systemImage: "trash")
                            }
                        }
                }
            } header: {
                Text("缓存明细 · 点行展开查看文件")
            }

            Section {
                Text("清理后若有安装记录依赖缓存 IPA，刷新时会提示重新选择 IPA 文件；已安装的应用本身不受影响。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        // 每次进页面都重新量一次：后台删除已完成、但页面还停留在旧尺寸时，
        // 这里会把「容器应用副本」纠正成真实的 0，而不是让用户以为没卸载干净。
        .onAppear { model.refreshCacheSize() }
        .navigationTitle("缓存管理")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if showConfirm {
                SLConfirmDialog(title: "确认清理？",
                                message: confirmMessage,
                                confirmTitle: "清理",
                                confirmRole: .destructive) {
                    let items = confirmItems
                    confirmItems.removeAll()
                    showConfirm = false
                    performClean(items)
                } onCancel: {
                    confirmItems.removeAll()
                    showConfirm = false
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let toast {
                SLToast(text: toast, style: .success)
                    .padding(.horizontal, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .padding(.bottom, 24)
                    .task {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation { self.toast = nil }
                    }
            }
        }
        .animation(.easeOut(duration: 0.2), value: toast)
    }

    // MARK: - 可展开的缓存分类行

    /// 与 IPA签名缓存清理一致：整行点按展开/收起，展开后列出该项将要清理的文件；
    /// 左侧勾选圆钮独立于展开，负责整类勾选（清理底层仍按整类处理）。
    private func cacheRow(_ item: AppModel.CacheItem) -> some View {
        let isExpanded = expanded.contains(item)
        let isSelected = selected.contains(item)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    selected.toggle(item)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20))
                        .foregroundStyle(isSelected ? SLTheme.accent : Color.secondary.opacity(0.5))
                }
                .buttonStyle(.plain)

                SLIcon.image(item.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(item.isDangerous ? SLTheme.danger : SLTheme.accent)
                    .frame(width: 28, height: 28)
                    .background((item.isDangerous ? SLTheme.danger : SLTheme.accent).opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.system(size: 13, weight: .medium))
                        if item.isDangerous {
                            Label("高风险", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(SLTheme.danger)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(SLTheme.danger.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(item.detail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .contentShape(Rectangle())
                .onTapGesture { toggleExpand(item) }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 4) {
                    Text(ByteCountFormatter.string(fromByteCount: model.cacheSize(of: item), countStyle: .file))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Button { toggleExpand(item) } label: {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                            .frame(width: 22, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)

            if isExpanded {
                fileList(for: item)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    /// 展开区：按需后台枚举文件；未加载显示占位，空目录给出说明。
    @ViewBuilder
    private func fileList(for item: AppModel.CacheItem) -> some View {
        Divider().padding(.vertical, 4)
        if let list = files[item] {
            if list.isEmpty {
                Text("当前没有可列出的文件")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
                    .padding(.leading, 38)
            } else {
                ForEach(list) { file in fileRow(file) }
                if list.count >= 200 {
                    Text("仅列出占用最大的 200 个文件")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 4)
                        .padding(.leading, 38)
                }
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取文件列表…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
            .padding(.leading, 38)
            .task { await loadFiles(for: item) }
        }
    }

    private func fileRow(_ file: AppModel.CacheFile) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 12))
                .foregroundStyle(SLTheme.accent.opacity(0.7))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !file.subPath.isEmpty && file.subPath != file.name {
                    Text(file.subPath)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            Text(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 5)
        .padding(.leading, 30)
        .contentShape(Rectangle())
    }

    private func toggleExpand(_ item: AppModel.CacheItem) {
        withAnimation(.easeOut(duration: 0.2)) {
            if expanded.contains(item) {
                expanded.remove(item)
            } else {
                expanded.insert(item)
            }
        }
    }

    /// 后台枚举，避免容器副本这类上万文件目录卡住主线程。
    private func loadFiles(for item: AppModel.CacheItem) async {
        let list = await Task.detached(priority: .utility) {
            AppModel.cacheFiles(of: item)
        }.value
        await MainActor.run {
            files[item] = list
        }
    }

    private func requestClean(_ items: Set<AppModel.CacheItem>) {
        guard !items.isEmpty else { return }
        if items.contains(where: \.needsConfirm) {
            confirmItems = items
            showConfirm = true
        } else {
            performClean(items)
        }
    }

    private func performClean(_ items: Set<AppModel.CacheItem>) {
        for item in items {
            model.cleanCache(item)
            selected.remove(item)
            // 清理后文件已变，丢弃旧的展开枚举结果，下次展开重新读取
            files.removeValue(forKey: item)
        }
        withAnimation {
            toast = items.count == 1 ? "\(items.first!.title)已清理" : "已清理 \(items.count) 项缓存"
        }
    }
}

extension Set where Element == AppModel.CacheItem {
    mutating func toggle(_ item: Element) {
        if contains(item) { remove(item) } else { insert(item) }
    }
}
