import SwiftUI
import UIKit

/// 系统容器父目录在 iOS 26 上不能直接授权，这里用 container manager 的容器表
/// 列出子容器，点哪个就单独给哪个授权后浏览。
struct WQFilesContainerListView: View {
    let root: WQFilesSystemRoot
    var onClose: (() -> Void)?

    @State private var entries: [WQFilesContainerEntry] = []
    @State private var loading = true
    @State private var query = ""
    @State private var openingID: String?
    @State private var errorText: String?
    @State private var route: ChildRoute?

    private struct ChildRoute: Identifiable {
        let url: URL
        let title: String
        let wifi: Bool

        var id: String { (wifi ? "wifi-" : "browse-") + url.path }
    }

    var body: some View {
        List {
            if loading {
                Section {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取容器列表…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
            } else if filtered.isEmpty {
                Section {
                    SLEmptyState(icon: "tray",
                                 title: "没有可显示的容器",
                                 message: "这个系统容器可能只在更高版本开放，或当前签名无法枚举。")
                        .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(filtered) { entry in
                        Button {
                            open(entry, wifi: false)
                        } label: {
                            row(entry)
                        }
                        .buttonStyle(.plain)
                        .disabled(openingID != nil)
                        .contextMenu {
                            Button {
                                open(entry, wifi: false)
                            } label: {
                                Label("浏览", systemImage: "folder")
                            }
                            Button {
                                open(entry, wifi: true)
                            } label: {
                                Label("Wi-Fi 共享", systemImage: "wifi")
                            }
                            Button {
                                toggleFavorite(entry)
                            } label: {
                                Label(WQFilesFavoriteStore.contains(entry.path) ? "取消收藏" : "收藏目录",
                                      systemImage: WQFilesFavoriteStore.contains(entry.path) ? "star.slash" : "star")
                            }
                            Button {
                                UIPasteboard.general.string = entry.path
                            } label: {
                                Label("复制路径", systemImage: "doc.on.doc")
                            }
                        }
                    }
                } footer: {
                    Text("iOS 26 无法直接授权系统容器父目录，这里按容器逐个授权；点开后即可读写。")
                        .font(.system(size: 11))
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle(root.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索容器")
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { onClose() }
                }
            }
        }
        .task { await load() }
        .sheet(item: $route) { active in
            NavigationStack {
                switch active.wifi {
                case true:
                    SLWiFiShareView(root: active.url)
                        .navigationTitle(active.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") { route = nil }
                            }
                        }
                case false:
                    SLFileBrowserView(root: active.url,
                                      title: active.title,
                                      allowsEditing: true,
                                      onOpen: { opened in
                                          WQFilesRecentStore.add(path: opened.path,
                                                                 title: opened.lastPathComponent)
                                      },
                                      onClose: { route = nil })
                }
            }
        }
        .alert("打不开这个容器", isPresented: Binding(get: { errorText != nil },
                                                    set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    private var filtered: [WQFilesContainerEntry] {
        guard !query.isEmpty else { return entries }
        return entries.filter {
            $0.displayName.localizedCaseInsensitiveContains(query) ||
            $0.path.localizedCaseInsensitiveContains(query)
        }
    }

    private func row(_ entry: WQFilesContainerEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "shippingbox")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
                .frame(width: 34, height: 34)
                .background(SLTheme.accent.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.displayName)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(1)
                Text(WQFilesPathText.short(entry.path))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if openingID == entry.id {
                ProgressView().controlSize(.small)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func load() async {
        loading = true
        let parent = root.path
        let list = await Task.detached(priority: .userInitiated) {
            WQFilesSandboxService.containers(under: parent)
        }.value
        entries = list
        loading = false
        WQFilesAccessLog.add("\(root.title)：容器 \(list.count) 个")
    }

    private func open(_ entry: WQFilesContainerEntry, wifi: Bool) {
        guard openingID == nil else { return }
        openingID = entry.id

        Task.detached(priority: .userInitiated) {
            guard WQFilesSandboxService.grant(entry.path) else {
                await finishOpen(error: WQFilesSandboxService.lastError() ?? "申请沙盒访问权限失败")
                return
            }
            await MainActor.run {
                openingID = nil
                route = ChildRoute(url: URL(fileURLWithPath: entry.path, isDirectory: true),
                                   title: entry.displayName,
                                   wifi: wifi)
            }
        }
    }

    @MainActor
    private func finishOpen(error: String) {
        openingID = nil
        WQFilesAccessLog.add("打开容器失败：\(error)")
        errorText = error
    }

    private func toggleFavorite(_ entry: WQFilesContainerEntry) {
        WQFilesFavoriteStore.toggle(path: entry.path, title: entry.displayName)
    }
}
