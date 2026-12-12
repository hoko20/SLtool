import SwiftUI

/// 商店页专用的缓存清理：只管商店自己的缓存（下载包、元数据、图标、已购、
/// 解密结果），与「设置 → 缓存管理」的全局清理相互独立，互不干扰。
/// 这里不出现凭据/证书/Anisette 等账号相关项，清理不影响下载账号登录态。
struct StoreCacheView: View {
    @EnvironmentObject private var model: AppModel

    private let items = AppModel.CacheItem.storeItems

    /// 默认全选：商店缓存均不涉及账号凭据，全部可安全清理，重新浏览/下载时会自动拉取。
    @State private var selected: Set<AppModel.CacheItem> = Set(AppModel.CacheItem.storeItems)
    @State private var toast: String?
    @State private var cleaning = false

    private var totalBytes: Int64 {
        items.reduce(0) { $0 + model.cacheSize(of: $1) }
    }

    private var selectedBytes: Int64 {
        selected.reduce(0) { $0 + model.cacheSize(of: $1) }
    }

    private var allSelected: Bool {
        !items.isEmpty && items.allSatisfy(selected.contains)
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
                        Text("商店缓存").font(.system(size: 14, weight: .semibold))
                        Text("共 \(items.count) 项 · \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(allSelected ? "取消全选" : "全选") {
                        if allSelected {
                            selected.removeAll()
                        } else {
                            selected.formUnion(items)
                        }
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                    .disabled(cleaning)
                }
                .padding(.vertical, 4)

                Button {
                    cleanSelected()
                } label: {
                    HStack {
                        Spacer()
                        if cleaning {
                            ProgressView().controlSize(.small)
                            Text("清理中…").font(.system(size: 13, weight: .semibold))
                        } else {
                            Label(selected.isEmpty
                                  ? "选择要清理的缓存"
                                  : "清理所选 \(selected.count) 项 · \(ByteCountFormatter.string(fromByteCount: selectedBytes, countStyle: .file))",
                                  systemImage: "trash.fill")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(selected.isEmpty ? Color.secondary.opacity(0.3) : SLTheme.accent)
                .disabled(selected.isEmpty || cleaning)
            } footer: {
                Text("进入页面默认勾选全部商店缓存（均不涉及账号凭据，可安全清理），可一键全选或取消。只清理商店相关缓存，不影响「设置 → 缓存管理」里的其它缓存，也不会退出下载账号。已下载的 IPA 删除后，下次需要重新下载。")
                    .font(.system(size: 11))
            }

            Section("商店缓存明细") {
                ForEach(items) { item in
                    HStack(spacing: 10) {
                        Button {
                            selected.toggle(item)
                        } label: {
                            Image(systemName: selected.contains(item) ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 20))
                                .foregroundStyle(selected.contains(item) ? SLTheme.accent : Color.secondary.opacity(0.5))
                        }
                        .buttonStyle(.plain)

                        SLIcon.image(item.icon)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SLTheme.accent)
                            .frame(width: 28, height: 28)
                            .background(SLTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                                .font(.system(size: 13, weight: .medium))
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
                        Button(role: .destructive) { clean(Set([item])) } label: {
                            Label("清理", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .onAppear { model.refreshCacheSize() }
        .navigationTitle("商店缓存清理")
        .navigationBarTitleDisplayMode(.inline)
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

    private func cleanSelected() {
        clean(selected)
    }

    /// 批量清理放后台线程：storeIPAs / storeDecrypt 可能是几 GB 目录（上万个文件），
    /// 主线程同步删会明显卡顿。删完回主线程统一刷新一次大小并复位状态。
    private func clean(_ items: Set<AppModel.CacheItem>) {
        guard !items.isEmpty, !cleaning else { return }
        cleaning = true
        let toClean = Array(items)
        // 纯删除放后台跑，避免几 GB 目录的上万个文件在主线程同步删除造成卡顿。
        // 删除完成后回主线程统一刷新一次大小并复位 UI（项目为 Swift 5 minimal 并发检查）。
        Task.detached(priority: .utility) {
            for item in toClean { AppModel.removeStoreCacheFile(item) }
            await MainActor.run {
                self.model.refreshCacheSize()   // 统一刷新一次，避免 N 次并发全盘扫描
                for item in toClean { self.selected.remove(item) }
                self.cleaning = false
                withAnimation {
                    self.toast = toClean.count == 1
                        ? "\(toClean.first!.title)已清理"
                        : "已清理 \(toClean.count) 项商店缓存"
                }
            }
        }
    }
}
