import SwiftUI
import UIKit

/// 系统容器父目录在 iOS 26 上不能直接授权，这里用 container manager 的容器表
/// 列出子容器，点哪个就单独给哪个授权后浏览。
struct HotdogContainerListView: View {
    let root: SandboxSystemRoot
    /// 从「Wi-Fi 共享」入口进来时，点容器直接开共享而不是文件浏览器。
    var initialWiFi: Bool = false

    @State private var entries: [SandboxContainerEntry] = []
    @State private var loading = true
    @State private var query = ""
    @State private var searchExpanded = false
    @State private var openingID: String?
    @State private var errorText: String?
    @State private var route: ChildRoute?
    /// 应用数据页的第三方 / 系统分类，其它系统容器入口不显示分段。
    @State private var category: Category = .all
    /// 右上角排序方式。
    @State private var sortOrder: SortOrder = .nameAsc
    @AppStorage("HotdogContainerSortOrder") private var savedSortOrder: String = "名称升序"

    private enum Category: String, CaseIterable {
        case all = "全部"
        case thirdParty = "第三方"
        case system = "系统"
    }

    private enum SortOrder: String, CaseIterable {
        case nameAsc = "名称升序"
        case nameDesc = "名称降序"
        case pathAsc = "路径升序"

        // 用 iOS 26 确定存在的 SF Symbol；a.z / z.a 在新系统不渲染。
        var symbol: String {
            switch self {
            case .nameAsc: return "arrow.up"
            case .nameDesc: return "arrow.down"
            case .pathAsc: return "folder"
            }
        }
    }

    private struct ChildRoute: Identifiable, Hashable {
        let url: URL
        let title: String
        let wifi: Bool

        var id: String { (wifi ? "wifi-" : "browse-") + url.path }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if isAppDataRoot {
                    Picker("分类", selection: $category) {
                        ForEach(Category.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }

                if loading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取容器列表…")
                            .font(.system(size: 13))
                            .foregroundStyle(HDPalette.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                } else if filtered.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "tray")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(HDPalette.tertiary)
                        Text("没有可显示的容器")
                            .font(.system(size: 14))
                            .foregroundStyle(HDPalette.secondary)
                        Text("这个系统容器可能只在更高版本开放，或当前签名无法枚举。")
                            .font(.system(size: 12))
                            .foregroundStyle(HDPalette.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 34)
                    .background(HDPalette.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(filtered) { entry in
                            Button {
                                open(entry, wifi: initialWiFi)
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
                                    Label(HotdogFavoriteStore.contains(entry.path) ? "取消收藏" : "收藏目录",
                                          systemImage: HotdogFavoriteStore.contains(entry.path) ? "star.slash" : "star")
                                }
                                Button {
                                    UIPasteboard.general.string = entry.path
                                } label: {
                                    Label("复制路径", systemImage: "doc.on.doc")
                                }
                            }
                        }
                    }

                    Text("iOS 26 无法直接授权系统容器父目录，这里按容器逐个授权；点开后即可读写。")
                        .font(.system(size: 11))
                        .foregroundStyle(HDPalette.tertiary)
                        .padding(.top, 2)
                }

                Spacer(minLength: 60)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
        }
        .background(HDPalette.background)
        .navigationTitle(root.title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            if searchExpanded { searchBar }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        searchExpanded.toggle()
                        if !searchExpanded { query = "" }
                    }
                } label: {
                    Image(systemName: searchExpanded ? "magnifyingglass.circle.fill" : "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(HDPalette.ink)
                }
                .buttonStyle(.plain)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ForEach(SortOrder.allCases, id: \.self) { order in
                        Button {
                            sortOrder = order
                        } label: {
                            // 图标在文案前；文案在前、✓ 在最后。Menu 会压缩
                            // Button label 里的 Spacer，所以勾选拼进文本尾部。
                            HStack(spacing: 8) {
                                Image(systemName: order.symbol)
                                    .frame(width: 18)
                                if order == sortOrder {
                                    Text(attributedSortLabel(order.rawValue))
                                } else {
                                    Text(order.rawValue)
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(HDPalette.ink)
                }
            }
        }
        .onAppear { sortOrder = SortOrder(rawValue: savedSortOrder) ?? .nameAsc }
        .onChange(of: sortOrder) { newValue in savedSortOrder = newValue.rawValue }
        // 从子页面（文件浏览 / Wi-Fi）返回时 SwiftUI 会再次触发 .task：
        // 已有容器列表就直接复用，不再显示「正在读取容器列表」重新枚举一遍。
        .task { await loadIfNeeded() }
        // 首页重置访问缓存后强制重新枚举容器，避免沿用旧的容器列表。
        .onReceive(NotificationCenter.default.publisher(for: SandboxAccessService.didResetNotification)) { _ in
            Task { await load(force: true) }
        }
        // 子页面同样推入导航栈，避免 sheet 套 NavigationStack 时工具栏显示异常。
        .navigationDestination(item: $route) { active in
            if active.wifi {
                SLWiFiShareView(root: active.url)
                    .navigationTitle(active.title)
                    .navigationBarTitleDisplayMode(.inline)
            } else {
                SLFileBrowserView(root: active.url,
                                  title: active.title,
                                  allowsEditing: true,
                                  onOpen: { opened in
                                      HotdogRecentStore.add(path: opened.path,
                                                             title: opened.lastPathComponent)
                                  },
                                  enablesFavorite: true)
            }
        }
        .alert("打不开这个容器", isPresented: Binding(get: { errorText != nil },
                                                    set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    /// 固定在导航栏下方的搜索条：列表滚到哪里，右上角搜索按钮都能随时唤出它。
    private var searchBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HDPalette.tertiary)
                TextField("搜索应用或容器", text: $query)
                    .font(.system(size: 13))
                    .foregroundStyle(HDPalette.ink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(HDPalette.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        searchExpanded = false
                        query = ""
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(HDPalette.secondary)
                        .frame(width: 22, height: 22)
                        .background(HDPalette.placeholder, in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(HDPalette.card)
            Rectangle()
                .fill(HDPalette.separator)
                .frame(height: 0.5)
        }
    }

    /// 文案在前、勾选标记在后的菜单文字（✓ 不占用图标位，避免系统把它排到最前）。
    private func attributedSortLabel(_ title: String) -> AttributedString {
        var text = AttributedString(title + "  ✓")
        if let mark = text.range(of: "✓") {
            text[mark].foregroundColor = HDPalette.ink
            text[mark].font = .system(size: 14, weight: .semibold)
        }
        return text
    }

    private var isAppDataRoot: Bool {
        root.path.contains("/Data/Application")
    }

    private var filtered: [SandboxContainerEntry] {
        var result = entries
        if isAppDataRoot {
            switch category {
            case .thirdParty: result = result.filter { !$0.isSystemApp }
            case .system: result = result.filter { $0.isSystemApp }
            case .all: break
            }
        }
        if !query.isEmpty {
            result = result.filter {
                $0.displayName.localizedCaseInsensitiveContains(query) ||
                $0.path.localizedCaseInsensitiveContains(query)
            }
        }
        switch sortOrder {
        case .nameAsc:
            return result.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case .nameDesc:
            return result.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedDescending }
        case .pathAsc:
            return result.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }
    }

    private func row(_ entry: SandboxContainerEntry) -> some View {
        HStack(spacing: 14) {
            HotdogAppIcon(bundleID: SandboxDisplayName.bundleID(for: entry.identifier), size: 50)

            VStack(alignment: .leading, spacing: 5) {
                Text(entry.displayName)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(HDPalette.ink)
                    .lineLimit(1)
                Text(entry.identifier)
                    .font(.system(size: 12))
                    .foregroundStyle(HDPalette.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if openingID == entry.id {
                ProgressView().controlSize(.small)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(HDPalette.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(HDPalette.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: Color.black.opacity(0.035), radius: 10, x: 0, y: 3)
        .contentShape(Rectangle())
    }

    /// 首次进入才读取；返回本页时复用已加载的列表，避免重复显示加载动画。
    private func loadIfNeeded() async {
        guard entries.isEmpty else { return }
        await load()
    }

    private func load(force: Bool = false) async {
        loading = true
        let parent = root.path
        if force {
            // 重置访问缓存后：清掉带名字的缓存，走完整枚举。
            let list = await Task.detached(priority: .userInitiated) {
                SandboxAccessService.containers(under: parent)
            }.value
            entries = list
            loading = false
            SandboxAccessLog.add("\(root.title)：容器 \(list.count) 个（强制重扫）")
            return
        }

        // 阶段 1：快速枚举路径 + 标识符，秒级出列表（名称先显示 Bundle ID / 路径末段）。
        let quick = await Task.detached(priority: .userInitiated) {
            SandboxAccessService.containersQuick(under: parent)
        }.value
        entries = quick
        loading = false
        SandboxAccessLog.add("\(root.title)：快速列出容器 \(quick.count) 个")

        // 阶段 2：后台定位名称库并解析中文名，完成后整表替换。
        // gRootContainers 命中时（二次进入）containers 直接返回带名字的缓存，几乎零开销。
        let full = await Task.detached(priority: .utility) {
            SandboxAccessService.containers(under: parent)
        }.value
        // 只有名字确实补齐才替换，避免把已有名字又退回 Bundle ID。
        if full.contains(where: { !$0.name.isEmpty }) {
            entries = full
        }
    }

    private func open(_ entry: SandboxContainerEntry, wifi: Bool) {
        guard openingID == nil else { return }
        openingID = entry.id

        Task.detached(priority: .userInitiated) {
            guard SandboxAccessService.grant(entry.path) else {
                await finishOpen(error: SandboxAccessService.lastError() ?? "申请沙盒访问权限失败")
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
        SandboxAccessLog.add("打开容器失败：\(error)")
        errorText = error
    }

    private func toggleFavorite(_ entry: SandboxContainerEntry) {
        HotdogFavoriteStore.toggle(path: entry.path, title: entry.displayName)
    }
}
