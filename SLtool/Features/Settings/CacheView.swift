import SwiftUI

/// 缓存管理：列出全部可清理项及大小，支持单项/批量清理。
/// 凭据类（Anisette、证书、配对）清理后会要求重新登录或重新配对。
struct CacheView: View {
    @EnvironmentObject private var model: AppModel

    @State private var selected: Set<AppModel.CacheItem> = []
    @State private var confirmItems: Set<AppModel.CacheItem> = []
    @State private var showConfirm = false
    @State private var toast: String?

    private var totalBytes: Int64 {
        AppModel.CacheItem.allCases.reduce(0) { $0 + model.cacheSize(of: $1) }
    }

    private var selectedBytes: Int64 {
        selected.reduce(0) { $0 + model.cacheSize(of: $1) }
    }

    private var allSelected: Bool {
        selected.count == AppModel.CacheItem.allCases.count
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
                        Text("共 \(AppModel.CacheItem.allCases.count) 项 · \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(allSelected ? "取消全选" : "全选") {
                        selected = allSelected ? [] : Set(AppModel.CacheItem.allCases)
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
                .tint(selected.isEmpty ? Color.secondary.opacity(0.3) : SLTheme.accent)
                .disabled(selected.isEmpty)
            } footer: {
                Text("勾选后可批量清理。凭据类项目清理后需要重新登录或配对，普通缓存可随时清理。")
                    .font(.system(size: 11))
            }

            Section("缓存明细") {
                ForEach(AppModel.CacheItem.allCases) { item in
                    HStack(spacing: 10) {
                        Button {
                            if selected.contains(item) {
                                selected.remove(item)
                            } else {
                                selected.insert(item)
                            }
                        } label: {
                            Image(systemName: selected.contains(item) ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 20))
                                .foregroundStyle(selected.contains(item) ? SLTheme.accent : Color.secondary.opacity(0.5))
                        }
                        .buttonStyle(.plain)

                        SLIcon.image(item.icon)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(item.needsConfirm ? SLTheme.warning : SLTheme.accent)
                            .frame(width: 28, height: 28)
                            .background((item.needsConfirm ? SLTheme.warning : SLTheme.accent).opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.title)
                                    .font(.system(size: 13, weight: .medium))
                                if item.needsConfirm {
                                    Text("凭据")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(SLTheme.warning)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(SLTheme.warning.opacity(0.12), in: Capsule())
                                }
                            }
                            Text(item.detail)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        Spacer(minLength: 4)

                        Text(ByteCountFormatter.string(fromByteCount: model.cacheSize(of: item), countStyle: .file))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onTapGesture { selected.toggle(item) }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            requestClean([item])
                        } label: {
                            Label("清理", systemImage: "trash")
                        }
                    }
                }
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
                                message: "即将清理：\(confirmItems.map(\.title).joined(separator: "、"))。\n\n凭据类项目清理后需要重新登录或重新配对，请确认已保存所需信息。",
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
