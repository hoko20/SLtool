import SwiftUI
import UIKit

/// 缓存清理页：扫描每个 App 的 `Library/Caches` 与 `tmp`，按体积选择后清理。
/// 只删除目录里的内容，保留目录本身；清理前会核对容器身份。
struct WQFilesCacheView: View {
    @State private var items: [WQFilesCacheItem] = []
    @State private var selected: Set<String> = []
    @State private var scanning = true
    @State private var cleaning = false
    @State private var scanned = false
    @State private var confirmClean = false
    @State private var resultText: String?
    @State private var errorText: String?

    private var selectedItems: [WQFilesCacheItem] {
        items.filter { selected.contains($0.id) }
    }

    private var selectedBytes: Int64 {
        selectedItems.reduce(0) { $0 + $1.totalBytes }
    }

    var body: some View {
        List {
            summarySection
            itemsSection
            aboutSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("缓存清理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !scanning && !items.isEmpty {
                    Button(allSelected ? "取消全选" : "全选") {
                        if allSelected {
                            selected.removeAll()
                        } else {
                            selected = Set(items.map(\.id))
                        }
                    }
                    .font(.system(size: 12.5))
                    .disabled(cleaning)
                }
            }
        }
        .task {
            guard !scanned else { return }
            await scan()
        }
        .alert("清理选中的缓存？", isPresented: $confirmClean) {
            Button("取消", role: .cancel) {}
            Button("清理", role: .destructive) { clean() }
        } message: {
            Text("将清空 \(selectedItems.count) 个 App 的 Library/Caches 与 tmp，约 \(WQFilesPathText.size(selectedBytes))。此操作无法撤销，建议先关闭对应 App。")
        }
        .alert("清理失败", isPresented: Binding(get: { errorText != nil },
                                                set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    private var allSelected: Bool {
        !items.isEmpty && selected.count == items.count
    }

    // MARK: - 顶部

    private var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.totalBytes }
    }

    private var summarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(SLTheme.accent.opacity(0.12))
                        Image(systemName: "externaldrive.badge.xmark")
                            .font(.system(size: 21, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                    }
                    .frame(width: 52, height: 52)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(scanning ? "正在扫描…" : WQFilesPathText.size(totalBytes))
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                        Text(scanning
                             ? "统计各 App 的缓存与临时文件"
                             : "可清理 · 共 \(items.count) 个 App · 已选 \(selectedItems.count) 个")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 6)

                    if scanning || cleaning {
                        ProgressView()
                    }
                }

                if let resultText {
                    Label(resultText, systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.success)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    Button {
                        confirmClean = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "trash")
                                .font(.system(size: 12, weight: .semibold))
                            Text(cleaning ? "正在清理…" : "清理选中的缓存")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .foregroundStyle(.white)
                        .background(selectedItems.isEmpty || cleaning || scanning
                                    ? Color(uiColor: .systemGray3)
                                    : SLTheme.danger,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedItems.isEmpty || cleaning || scanning)

                    Button {
                        Task { await scan() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                            .frame(width: 40, height: 40)
                            .background(SLTheme.accent.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(scanning || cleaning)
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - 列表

    private var itemsSection: some View {
        Section {
            if scanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在统计缓存占用…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else if items.isEmpty {
                Text("没有超过 64KB 的缓存。也可能是当前签名无法访问其他 App 的容器，可以回首页重新检查访问状态。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(items) { item in
                    Button {
                        toggle(item)
                    } label: {
                        WQFilesCacheRow(item: item, selected: selected.contains(item.id))
                    }
                    .buttonStyle(.plain)
                    .disabled(cleaning)
                }
            }
        } header: {
            Text("可清理的缓存")
        } footer: {
            Text("只清空缓存和临时文件，不删除目录本身。App 会重新生成缓存；音乐、地图等离线内容可能被重新下载。")
                .font(.system(size: 11))
        }
    }

    private var aboutSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label("清理前会核对容器身份", systemImage: "checkmark.shield")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                Text("扫描时记录每个容器的设备和 inode；如果 App 已被卸载重装，这条记录会跳过，避免误删新数据。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - 操作

    private func toggle(_ item: WQFilesCacheItem) {
        if selected.contains(item.id) {
            selected.remove(item.id)
        } else {
            selected.insert(item.id)
        }
    }

    private func scan() async {
        scanning = true
        scanned = true
        resultText = nil

        let list = await Task.detached(priority: .userInitiated) {
            let apps = WQFilesSandboxService.scanInstalledApps()
            return WQFilesCacheService.scan(apps: apps)
        }.value

        items = list
        selected = Set(list.map(\.id))
        scanning = false
    }

    private func clean() {
        let targets = selectedItems
        guard !targets.isEmpty else { return }
        cleaning = true

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                WQFilesCacheService.clean(targets)
            }.value

            var text = "已释放 \(WQFilesPathText.size(result.freed))"
            if !result.failures.isEmpty {
                text += "；\(result.failures.count) 项失败："
                text += result.failures.prefix(2).joined(separator: "；")
            }
            if let firstFailure = result.failures.first, result.freed == 0 {
                errorText = firstFailure
            }

            cleaning = false
            await scan()
            resultText = text
        }
    }
}
