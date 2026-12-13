import SwiftUI

/// 签名注入工具的「存储与缓存」页：按类别一目了然地展示占用，
/// 只对可安全清理的项（临时文件 / 签名产物）提供勾选与清理，其余只展示占用。
struct SIStorageView: View {
    @StateObject private var workspace = SIWorkspace.shared
    @State private var categories: [SIStorageCategory] = []
    @State private var selected: Set<SIStorageCategory.Kind> = []
    @State private var showConfirm = false
    @State private var toast: String?

    private var totalBytes: Int64 {
        categories.reduce(0) { $0 + $1.bytes }
    }

    private var cleanableBytes: Int64 {
        categories.filter { $0.cleanable }.reduce(0) { $0 + $1.bytes }
    }

    private var selectedBytes: Int64 {
        categories.filter { selected.contains($0.kind) }.reduce(0) { $0 + $1.bytes }
    }

    private var allCleanableSelected: Bool {
        let cleanable = categories.filter { $0.cleanable }
        return !cleanable.isEmpty && cleanable.allSatisfy { selected.contains($0.kind) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                summaryCard
                cleanableSection
                retainedSection
                footnote
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .background(SIPalette.paper.ignoresSafeArea())
        .navigationTitle("存储与缓存")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .onAppear(perform: refresh)
        .overlay(alignment: .bottom) { cleanBar }
        .overlay(alignment: .top) { toastView }
        .overlay { confirmOverlay }
        .animation(.easeOut(duration: 0.2), value: toast)
    }

    // MARK: - 概览

    private var summaryCard: some View {
        SICard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(SIPalette.celadonSoft)
                        Image(systemName: "internaldrive")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .frame(width: 46, height: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("签名注入占用空间")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                        Text("共 \(categories.count) 类数据 · 仅统计本工具目录")
                            .font(.system(size: 10.5))
                            .foregroundStyle(SIPalette.secondary)
                    }
                    Spacer()
                }

                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(Self.fmt(totalBytes))
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(SIPalette.ink)
                    Text("总占用")
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.secondary)
                }

                Divider().background(SIPalette.hairline)

                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SIPalette.celadon)
                    Text("其中可安全清理")
                        .font(.system(size: 12))
                        .foregroundStyle(SIPalette.secondary)
                    Spacer()
                    Text(Self.fmt(cleanableBytes))
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(SIPalette.celadonDeep)
                }
            }
        }
    }

    // MARK: - 可清理

    private var cleanableSection: some View {
        let items = categories.filter { $0.cleanable }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                SISection(title: "可清理", subtitle: "\(items.count)")
                Spacer()
                if !items.isEmpty {
                    Button {
                        if allCleanableSelected {
                            selected.removeAll()
                        } else {
                            selected.formUnion(items.map { $0.kind })
                        }
                    } label: {
                        Text(allCleanableSelected ? "取消全选" : "全选")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .buttonStyle(.plain)
                }
            }
            if items.isEmpty {
                SICard(padding: 14) {
                    Text("暂无可清理项").font(.system(size: 11.5)).foregroundStyle(SIPalette.secondary)
                }
            } else {
                ForEach(items) { item in row(item, selectable: true) }
            }
        }
    }

    // MARK: - 保留项

    private var retainedSection: some View {
        let items = categories.filter { !$0.cleanable }
        return VStack(alignment: .leading, spacing: 10) {
            SISection(title: "已保留数据", subtitle: "\(items.count)")
            ForEach(items) { item in row(item, selectable: false) }
        }
    }

    private func row(_ item: SIStorageCategory, selectable: Bool) -> some View {
        HStack(spacing: 11) {
            if selectable {
                Button {
                    toggle(item.kind)
                } label: {
                    Image(systemName: selected.contains(item.kind) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20))
                        .foregroundStyle(selected.contains(item.kind) ? SIPalette.celadon : SIPalette.tertiary)
                }
                .buttonStyle(.plain)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SIPalette.celadonSoft)
                Image(systemName: item.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SIPalette.celadon)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SIPalette.ink)
                    if !selectable {
                        SIBadge(text: "保留", tone: .neutral)
                    }
                }
                Text(item.detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(SIPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(item.fileCount) 个文件")
                    .font(.system(size: 10))
                    .foregroundStyle(SIPalette.tertiary)
            }
            Spacer(minLength: 2)
            Text(Self.fmt(item.bytes))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(selectable ? SIPalette.celadonDeep : SIPalette.secondary)
        }
        .padding(13)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(SIPalette.hairline, lineWidth: 0.8)
        )
        .contentShape(Rectangle())
        .onTapGesture { if selectable { toggle(item.kind) } }
    }

    private var footnote: some View {
        Text("清理只针对签名注入工具自己的目录，不会影响 SLtool 的账号、证书、商店缓存与「我的应用」。源 IPA、插件、证书与描述文件删除后需重新导入，因此这里只展示占用、不提供清理。")
            .font(.system(size: 10.5))
            .foregroundStyle(SIPalette.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 2)
    }

    // MARK: - 底部清理条

    @ViewBuilder
    private var cleanBar: some View {
        if !selected.isEmpty {
            SIBottomBar {
                HStack(spacing: 10) {
                    Button {
                        selected.removeAll()
                    } label: {
                        Text("取消")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    Button {
                        showConfirm = true
                    } label: {
                        Text("清理 \(selected.count) 项 · \(Self.fmt(selectedBytes))")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(SIPalette.danger, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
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
            SLConfirmDialog(title: "清理所选缓存？",
                            message: "将清理 \(selected.count) 项，释放约 \(Self.fmt(selectedBytes))。临时文件会立即重建；签名产物删除后可重新打包。此操作无法撤销。",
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
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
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
    }

    private func toggle(_ kind: SIStorageCategory.Kind) {
        if selected.contains(kind) { selected.remove(kind) }
        else { selected.insert(kind) }
    }

    private func clean() {
        guard !selected.isEmpty else { return }
        let kinds = selected
        let freed = workspace.cleanStorage(kinds: kinds)
        refresh()
        selected.removeAll()
        withAnimation { toast = "已清理，释放 \(Self.fmt(freed))" }
    }

    private static func fmt(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
