import SwiftUI
import UniformTypeIdentifiers

/// 签名注入工具主页面（Workspace）：独立的 IPA 项目工作区。
/// 视觉：参考 LCSign「项目」页——纸感底 + 松绿分段 Tab + 圆角项目卡片。
/// 顶部三个 Tab（项目 / 工作区 / 已打包）各自承载一类内容，不再全部堆在一页。
struct SIHomeView: View {
    @StateObject private var workspace = SIWorkspace.shared
    @StateObject private var signer = SISigner.shared
    /// 订阅主题：SIPalette 派生自 AppTheme，读一次 theme.accent 建立刷新链。
    @EnvironmentObject private var theme: AppTheme

    /// 当前分类。
    @State private var activeTab: HomeTab = .projects
    /// 统一导航路由：存储页 / 工作文件浏览（push，不弹 sheet）。
    @State private var navRoute: NavRoute?

    @State private var showIPAImport = false
    @State private var showIPAFileManager = false
    @State private var showHelp = false
    @State private var renameTarget: SIProject?
    @State private var renameText = ""
    @State private var deleteTarget: SIProject?
    @State private var deleteOutputTarget: SIProject?
    @State private var showClearAllProjects = false
    @State private var showBatchDelete = false
    @State private var selectionMode = false
    @State private var selectedProjects: Set<UUID> = []
    @State private var reorderMode = false
    @State private var workFolders: [SIWorkFolder] = []
    @State private var storageTotal: Int64 = 0
    @State private var storageCleanable: Int64 = 0
    @State private var toast: String?

    // MARK: - 路由与分类

    private enum HomeTab: String, CaseIterable, Identifiable {
        case projects = "项目"
        case workspace = "工作区"
        case packed = "已打包"

        var id: String { rawValue }
        var title: String { rawValue }

        var icon: String {
            switch self {
            case .projects: return "square.grid.2x2"
            case .workspace: return "folder"
            case .packed: return "shippingbox"
            }
        }
    }

    private enum NavRoute: Identifiable, Hashable {
        case storage
        case certificate
        case project(UUID)
        case browse(URL, String)

        var id: String {
            switch self {
            case .storage: return "storage"
            case .certificate: return "certificate"
            case .project(let id): return "project-" + id.uuidString
            case .browse(let url, _): return "browse-" + url.path
            }
        }
    }

    private func refreshStorageSummary() {
        let items = workspace.storageBreakdown()
        storageTotal = items.reduce(0) { $0 + $1.bytes }
        storageCleanable = items.filter { $0.cleanable }.reduce(0) { $0 + $1.bytes }
    }

    private var signedOutputs: [SIProject] {
        workspace.index.projects
            .filter { workspace.outputURL($0) != nil }
            .sorted { ($0.lastSignedAt ?? .distantPast) > ($1.lastSignedAt ?? .distantPast) }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 4)

            List {
                switch activeTab {
                case .projects:
                    projectsTab
                case .workspace:
                    workspaceTab
                case .packed:
                    packedTab
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // 统一行与分区标题的左右内边距，和工具页卡片（padding 18）对齐，避免贴到屏幕边。
            .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        }
        .slPageBackground()
        .tint(theme.accent)
        .navigationTitle("IPA签名")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 6) {
                    Menu {
                        Button {
                            withAnimation {
                                reorderMode = false
                                selectionMode.toggle()
                                if !selectionMode { selectedProjects.removeAll() }
                            }
                        } label: {
                            Label(selectionMode ? "完成选择" : "选择",
                                  systemImage: selectionMode ? "checkmark.circle.fill" : "checkmark.circle")
                        }
                        Button {
                            withAnimation {
                                selectionMode = false
                                selectedProjects.removeAll()
                                reorderMode.toggle()
                            }
                        } label: {
                            Label(reorderMode ? "完成排序" : "调整顺序",
                                  systemImage: reorderMode ? "checkmark.circle.fill" : "arrow.up.arrow.down")
                        }
                        Divider()
                        Button(role: .destructive) {
                            showClearAllProjects = true
                        } label: {
                            Label("清空所有项目", systemImage: "trash")
                        }
                        Divider()
                        Button { showHelp = true } label: {
                            Label("使用说明", systemImage: "questionmark.circle")
                        }
                        Button { navRoute = .storage } label: {
                            Label("存储与缓存", systemImage: "internaldrive")
                        }
                    } label: {
                        circleIcon("line.3.horizontal", filled: false)
                    }
                    .menuStyle(.borderlessButton)

                    Menu {
                        Button { showIPAImport = true } label: {
                            Label("系统文件", systemImage: "doc.badge.plus")
                        }
                        Button { showIPAFileManager = true } label: {
                            Label("从文件管理器选择", systemImage: "folder")
                        }
                    } label: {
                        circleIcon("plus", filled: true)
                    }
                    .menuStyle(.borderlessButton)
                }
            }
        }
        .sheet(isPresented: $showIPAImport) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showIPAImport = false
                Task { await importIPA(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showIPAFileManager) {
            NavigationStack {
                SLFileBrowserView(root: SIPaths.root,
                                  title: "工作文件 · 选择 IPA",
                                  onClose: { showIPAFileManager = false },
                                  onPickFile: { url in
                                      showIPAFileManager = false
                                      Task { await importIPA(url) }
                                  })
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showHelp) { helpSheet }
        .sheet(item: $renameTarget) { target in
            renameSheet(target)
                .presentationDetents([.height(250)])
                .presentationDragIndicator(.visible)
        }
        .navigationDestination(item: $navRoute) { route in
            switch route {
            case .storage:
                SIStorageView()
            case .certificate:
                SICertificateView()
            case .project(let id):
                SIProjectView(projectID: id)
            case .browse(let url, let title):
                SLFileBrowserView(root: SIPaths.root, title: title, initialURL: url)
            }
        }
        .overlay(alignment: .top) { toastView }
        .overlay(alignment: .bottom) { selectionBar }
        .overlay { confirmOverlay }
        .onAppear {
            SIWorkspace.cleanWork()
            refreshStorageSummary()
            workFolders = workspace.workFolders()
        }
    }

    // MARK: - 顶部松绿分段 Tab

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(HomeTab.allCases) { tab in
                tabButton(tab)
            }
        }
        .padding(4)
        .background(SIPalette.celadonSoft, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(SIPalette.celadonLine, lineWidth: 0.8)
        )
    }

    /// 单个 Tab 按钮：拆成独立方法，避免编译器对嵌套三元表达式类型推断超时。
    private func tabButton(_ tab: HomeTab) -> some View {
        let selected = activeTab == tab
        let fg: Color = selected ? .white : SIPalette.celadonDeep
        let bg: Color = selected ? SIPalette.celadon : SIPalette.card
        let weight: Font.Weight = selected ? .semibold : .regular
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) { activeTab = tab }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: tab.icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(tab.title)
                    .font(.system(size: 12.5, weight: weight))
            }
            .foregroundStyle(fg)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(bg))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 圆形按钮

    /// 工具栏图标：描边款直接显示图标、不加白色圆形底；实心款保留松绿圆底。
    private func circleIcon(_ symbol: String, filled: Bool) -> some View {
        Group {
            if filled {
                ZStack {
                    Circle().fill(SIPalette.celadon)
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 34, height: 34)
                .shadow(color: SIPalette.celadon.opacity(0.28), radius: 7, x: 0, y: 3)
            } else {
                // 描边款也用主题色系：浅主题底 + 深主题图标，跟随全局主题色。
                ZStack {
                    Circle().fill(SIPalette.celadonSoft)
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SIPalette.celadonDeep)
                }
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
            }
        }
    }

    // MARK: - Tab 1：项目

    @ViewBuilder
    private var projectsTab: some View {
        Section {
            libraryRow
                .modifier(SIRowInset())
        }

        Section {
            if workspace.index.projects.isEmpty {
                emptyProjects
                    .modifier(SIRowInset())
            } else {
                ForEach(Array(workspace.index.projects.enumerated()), id: \.element.id) { index, project in
                    projectListRow(index: index, project: project)
                }
            }
        } header: {
            HStack {
                SISection(title: "IPA 项目", subtitle: "\(workspace.index.projects.count)")
                Spacer()
                if selectionMode && !workspace.index.projects.isEmpty {
                    Button {
                        if selectedProjects.count == workspace.index.projects.count {
                            selectedProjects.removeAll()
                        } else {
                            selectedProjects = Set(workspace.index.projects.map(\.id))
                        }
                    } label: {
                        Text(selectedProjects.count == workspace.index.projects.count ? "取消全选" : "全选")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// 项目列表单行：按当前模式分派。抽成函数避免编译器对深层嵌套表达式类型推断超时。
    @ViewBuilder
    private func projectListRow(index: Int, project: SIProject) -> some View {
        if selectionMode {
            selectableRow(project)
                .modifier(SIRowInset())
        } else if reorderMode {
            reorderRow(project, index: index)
                .modifier(SIRowInset())
        } else {
            projectNavRow(project)
        }
    }

    /// 普通模式下的项目行：点击进入详情，左滑 重命名 / 复制路径 / 删除。
    /// 用 Button + navigationDestination 而非 List 里的 NavigationLink：
    /// 后者会额外带一个系统 disclosure 箭头，和卡片里手写的 chevron 叠成两个 ">"。
    private func projectNavRow(_ project: SIProject) -> some View {
        Button {
            navRoute = .project(project.id)
        } label: {
            projectCard(project)
        }
        .buttonStyle(.plain)
        .modifier(SIRowInset())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                renameTarget = project
                renameText = project.name
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(SIPalette.celadon)
            Button {
                copyPath(SIPaths.projectDir(project.id))
            } label: {
                Label("复制路径", systemImage: "doc.on.doc")
            }
            .tint(theme.accentDeep)
            Button(role: .destructive) {
                deleteTarget = project
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    /// 选择模式下的项目行：左侧勾选圆点，点击整行切换选中。
    private func selectableRow(_ project: SIProject) -> some View {
        let selected = selectedProjects.contains(project.id)
        return HStack(spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 22))
                .foregroundStyle(selected ? SIPalette.celadon : SIPalette.tertiary)
            projectCard(project)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if selected { selectedProjects.remove(project.id) }
            else { selectedProjects.insert(project.id) }
        }
    }

    /// 排序模式下的项目行：上移 / 下移按钮，最后更新索引顺序并持久化。
    private func reorderRow(_ project: SIProject, index: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(SIPalette.tertiary)
            projectCard(project)
            VStack(spacing: 6) {
                Button {
                    workspace.moveProject(from: index, to: index - 1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(index > 0 ? SIPalette.celadon : SIPalette.tertiary)
                }
                .disabled(index == 0)
                Button {
                    workspace.moveProject(from: index, to: index + 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(index < workspace.index.projects.count - 1 ? SIPalette.celadon : SIPalette.tertiary)
                }
                .disabled(index >= workspace.index.projects.count - 1)
            }
            .buttonStyle(.plain)
            .frame(width: 26)
        }
    }

    // MARK: - Tab 2：工作区

    @ViewBuilder
    private var workspaceTab: some View {
        Section {
            if workFolders.isEmpty {
                SICard(padding: 14) {
                    Text("还没有工作目录。导入一个 IPA 后会自动创建。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SIPalette.secondary)
                }
                .modifier(SIRowInset())
            } else {
                ForEach(workFolders) { item in
                    workFolderRow(item)
                        .modifier(SIRowInset())
                }
            }
        } header: {
            SISection(title: "工作文件区", subtitle: "\(workFolders.count)")
        }

        Section {
            SICard(padding: 13) {
                Text("点目录进入文件列表（页面内打开，可返回）。左滑目录可分享或复制路径；进入后文件支持重命名、压缩、删除、分享等操作。")
                    .font(.system(size: 11))
                    .foregroundStyle(SIPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .modifier(SIRowInset())
        } header: {
            SISection(title: "说明")
        }
    }

    /// 工作区目录行：整行点击进入对应目录（push），左滑 分享 / 复制路径。
    private func workFolderRow(_ item: SIWorkFolder) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous).fill(SIPalette.celadonSoft)
                Image(systemName: item.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SIPalette.celadon)
            }
            .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                Text(item.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(SIPalette.secondary)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text("\(item.fileCount) 个文件").font(.system(size: 10)).foregroundStyle(SIPalette.tertiary)
                    Text(formatBytes(item.byteCount)).font(.system(size: 10, design: .monospaced)).foregroundStyle(SIPalette.tertiary)
                    if let at = item.modifiedAt {
                        Text(dateText(at)).font(.system(size: 10)).foregroundStyle(SIPalette.tertiary)
                    }
                }
            }
            Spacer(minLength: 2)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SIPalette.tertiary)
        }
        .padding(13)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(SIPalette.hairline, lineWidth: 0.8))
        .shadow(color: SIPalette.ink.opacity(0.035), radius: 7, x: 0, y: 2)
        .contentShape(Rectangle())
        .onTapGesture { openWorkBrowser(item) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button { shareWorkItem(item) } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }.tint(SIPalette.celadon)
            Button { copyPath(item.url) } label: {
                Label("复制路径", systemImage: "doc.on.doc")
            }.tint(theme.accentDeep)
        }
    }

    private func openWorkBrowser(_ item: SIWorkFolder) {
        navRoute = .browse(item.url, item.title)
    }

    private func shareWorkItem(_ item: SIWorkFolder) {
        guard item.isDirectory || FileManager.default.fileExists(atPath: item.url.path) else { return }
        let copies = SLShareExport.prepare([item.url])
        SLSharePresenter.present(SLShareItem(copies, cleanup: { SLShareExport.clean(copies) }))
    }

    private func copyPath(_ url: URL) {
        UIPasteboard.general.string = url.path
        withAnimation { toast = "已复制路径" }
    }

    // MARK: - Tab 3：已打包

    @ViewBuilder
    private var packedTab: some View {
        Section {
            if signedOutputs.isEmpty {
                SICard(padding: 16) {
                    HStack(spacing: 10) {
                        Image(systemName: "shippingbox")
                            .font(.system(size: 16))
                            .foregroundStyle(SIPalette.tertiary)
                        Text("签名或打包后的 IPA / TIPA 会显示在这里。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SIPalette.secondary)
                    }
                }
                .modifier(SIRowInset())
            } else {
                ForEach(signedOutputs) { project in
                    packedNavRow(project)
                }
            }
        } header: {
            SISection(title: "已打包 / 已签名", subtitle: "\(signedOutputs.count)")
        }
    }

    /// 已打包单行：点击进入详情，左滑 分享 / 复制路径 / 删除产物。
    /// 同样用 Button + navigationDestination，避免系统箭头与手写箭头重复。
    private func packedNavRow(_ project: SIProject) -> some View {
        Button {
            navRoute = .project(project.id)
        } label: {
            signedRow(project)
        }
        .buttonStyle(.plain)
        .modifier(SIRowInset())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button { shareOutput(project) } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            .tint(SIPalette.celadon)
            Button {
                copyPath(workspace.outputURL(project) ?? SIPaths.projectDir(project.id))
            } label: {
                Label("复制路径", systemImage: "doc.on.doc")
            }
            .tint(theme.accentDeep)
            Button(role: .destructive) {
                deleteOutputTarget = project
            } label: {
                Label("删除产物", systemImage: "trash")
            }
        }
    }

    private func signedRow(_ project: SIProject) -> some View {
        let output = workspace.outputURL(project)
        return HStack(spacing: 12) {
            SLAppIcon(data: project.iconFile.flatMap {
                try? Data(contentsOf: SIPaths.projectDir(project.id).appendingPathComponent($0))
            }, size: 46)

            VStack(alignment: .leading, spacing: 5) {
                Text(output?.lastPathComponent ?? project.resolvedOutputName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(project.effectiveBundleID)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(SIPalette.secondary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    SIBadge(text: project.effectiveExportFormat.title, tone: .celadon)
                    SIBadge(text: project.configOnlyNoSign ? "仅配置" : (project.effectiveExportFormat == .tipa ? "已打包" : "已签名"),
                            tone: project.configOnlyNoSign ? .info : .success)
                    if let output { SIBadge(text: sizeText(output), tone: .neutral) }
                    if let at = project.lastSignedAt {
                        Text(dateText(at))
                            .font(.system(size: 10))
                            .foregroundStyle(SIPalette.tertiary)
                    }
                }
            }
            Spacer(minLength: 2)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SIPalette.tertiary)
        }
        .padding(13)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(SIPalette.hairline, lineWidth: 0.8)
        )
        .shadow(color: SIPalette.ink.opacity(0.035), radius: 7, x: 0, y: 2)
    }

    private func sizeText(_ url: URL) -> String {
        let value = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    private func shareOutput(_ project: SIProject) {
        guard let url = workspace.outputURL(project) else { return }
        let copies = SLShareExport.prepare([url])
        SLSharePresenter.present(SLShareItem(copies, cleanup: { SLShareExport.clean(copies) }))
    }

    // MARK: - 库入口

    private var libraryRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            SISection(title: "签名资产")
            Button {
                navRoute = .certificate
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(SIPalette.celadonSoft)
                        Image(systemName: "key.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("证书与描述文件")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                        Text("\(workspace.index.certificates.count) 张证书 · \(workspace.index.profiles.count) 份描述文件")
                            .font(.system(size: 11))
                            .foregroundStyle(SIPalette.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SIPalette.tertiary)
                }
                .padding(14)
                .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(SIPalette.hairline, lineWidth: 0.8)
                )
                .shadow(color: SIPalette.ink.opacity(0.035), radius: 8, x: 0, y: 3)
            }
            .buttonStyle(.plain)

            Button { navRoute = .storage } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(SIPalette.celadonSoft)
                        Image(systemName: "internaldrive")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("存储与缓存")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                        Text("总占用 \(formatBytes(storageTotal)) · 可清理 \(formatBytes(storageCleanable))")
                            .font(.system(size: 11))
                            .foregroundStyle(SIPalette.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SIPalette.tertiary)
                }
                .padding(14)
                .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(SIPalette.hairline, lineWidth: 0.8)
                )
                .shadow(color: SIPalette.ink.opacity(0.035), radius: 8, x: 0, y: 3)
            }
            .buttonStyle(.plain)
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var emptyProjects: some View {
        SICard(padding: 22) {
            VStack(spacing: 12) {
                ZStack {
                    Circle().fill(SIPalette.celadonSoft)
                    Image(systemName: "app.badge.plus")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(SIPalette.celadon)
                }
                .frame(width: 66, height: 66)
                Text("还没有项目")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                Text("点右上角 + 导入 IPA，或从「文件」App 分享进来")
                    .font(.system(size: 12))
                    .foregroundStyle(SIPalette.secondary)
                    .multilineTextAlignment(.center)
                Button { showIPAImport = true } label: {
                    Text("导入 IPA")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func projectCard(_ project: SIProject) -> some View {
        HStack(spacing: 13) {
            SLAppIcon(data: project.iconFile.flatMap {
                try? Data(contentsOf: SIPaths.projectDir(project.id).appendingPathComponent($0))
            }, size: 58)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(project.name)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(SIPalette.ink)
                        .lineLimit(1)
                    if project.isSigned {
                        SIBadge(text: "已签名", tone: .success)
                    } else if project.lastError != nil {
                        SIBadge(text: "失败", tone: .danger)
                    }
                }
                Text(project.effectiveBundleID)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SIPalette.secondary)
                    .lineLimit(1)

                // LCSign 风格徽章行：版本 / LoadControl（常显，开✓关⊗）/ 插件数
                HStack(spacing: 6) {
                    if !project.version.isEmpty {
                        SIBadge(text: "v\(project.version)", tone: .info)
                    }
                    SIBadge(text: project.useLoadControl ? "✓ LoadControl" : "⊗ LoadControl",
                            tone: project.useLoadControl ? .celadon : .neutral)
                    SIBadge(text: "插件 \(project.dylibs.filter { $0.enabled }.count)", tone: .neutral)
                }
            }
            Spacer(minLength: 2)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SIPalette.tertiary)
        }
        .padding(14)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(SIPalette.hairline, lineWidth: 0.8)
        )
        .shadow(color: SIPalette.ink.opacity(0.04), radius: 8, x: 0, y: 3)
    }

    // MARK: - 弹层

    /// 选择模式底部操作条：删除所选 / 完成。
    @ViewBuilder
    private var selectionBar: some View {
        if selectionMode {
            SIBottomBar {
                HStack(spacing: 10) {
                    Button {
                        selectedProjects.removeAll()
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
                        if !selectedProjects.isEmpty { showBatchDelete = true }
                    } label: {
                        Text("删除所选 (\(selectedProjects.count))")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(selectedProjects.isEmpty ? SIPalette.tertiary : SIPalette.danger,
                                        in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedProjects.isEmpty)
                }
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var confirmOverlay: some View {
        if showClearAllProjects {
            SLConfirmDialog(title: "清空所有项目？",
                            message: "会删除工作区里全部 \(workspace.index.projects.count) 个 IPA 项目的源文件、配置与签名产物，无法撤销。证书、描述文件与公共插件库不受影响。",
                            confirmTitle: "清空",
                            confirmRole: .destructive) {
                workspace.clearAllProjects()
                showClearAllProjects = false
                selectionMode = false
                selectedProjects.removeAll()
                withAnimation { toast = "已清空所有项目" }
            } onCancel: { showClearAllProjects = false }
        } else if showBatchDelete {
            SLConfirmDialog(title: "删除所选项目？",
                            message: "会删除选中的 \(selectedProjects.count) 个项目的源文件、配置与签名产物，无法撤销。",
                            confirmTitle: "删除",
                            confirmRole: .destructive) {
                workspace.deleteProjects(ids: selectedProjects)
                showBatchDelete = false
                selectedProjects.removeAll()
                selectionMode = false
                withAnimation { toast = "已删除所选项目" }
            } onCancel: { showBatchDelete = false }
        } else if let target = deleteTarget {
            SLConfirmDialog(title: "删除项目？",
                            message: "会删除 \(target.name) 的源 IPA、配置与签名产物。公共 dylib 库不受影响。",
                            confirmTitle: "删除",
                            confirmRole: .destructive) {
                workspace.deleteProject(id: target.id)
                deleteTarget = nil
                withAnimation { toast = "已删除" }
            } onCancel: { deleteTarget = nil }
        } else if let target = deleteOutputTarget {
            SLConfirmDialog(title: "删除签名产物？",
                            message: "只删除 \(target.name) 的 IPA / TIPA 产物，源 IPA、配置和插件都保留，可重新打包。",
                            confirmTitle: "删除", confirmRole: .destructive) {
                workspace.removeOutput(projectID: target.id)
                deleteOutputTarget = nil
                withAnimation { toast = "已删除产物" }
            } onCancel: { deleteOutputTarget = nil }
        }
    }

    private func renameSheet(_ target: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("重命名项目")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Text("只改工作区显示名称，不影响 IPA 内的 Bundle ID。")
                .font(.system(size: 11.5))
                .foregroundStyle(SIPalette.secondary)
            TextField("名称", text: $renameText)
                .font(.system(size: 14))
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            HStack(spacing: 10) {
                Button {
                    renameTarget = nil
                } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(SIPalette.ink)
                }
                .buttonStyle(.plain)
                Button {
                    let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty { workspace.renameProject(id: target.id, to: name) }
                    renameTarget = nil
                    withAnimation { toast = "已重命名" }
                } label: {
                    Text("保存")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SIPalette.card)
    }

    private var helpSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("IPA签名 · 使用说明")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            helpLine("1", "导入 IPA", "点 + 或把 IPA 从「文件」App 分享进来，每个 IPA 是一个独立项目。")
            helpLine("2", "配置", "在详情页改名称 / 包名 / 图标，选导入的 P12 + 描述文件（企业证书优先）。")
            helpLine("3", "注入", "添加 .dylib 或 zip/deb 包；LoadControl 支持开关、排序与崩溃自愈。")
            helpLine("4", "打包与安装", "底部「打包签名」生成 IPA；完成后在过程页点「安装」发送到设备，或返回首页分享。")
            Text("工具与 SLtool 自身的账号、证书、应用数据完全隔离。Bundle ID 需匹配描述文件的 App ID，或用通配描述文件。")
                .font(.system(size: 11))
                .foregroundStyle(SIPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SIPalette.card)
        .presentationDetents([.medium])
    }

    private func helpLine(_ n: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(n)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(SIPalette.celadon, in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(SIPalette.ink)
                Text(text).font(.system(size: 11)).foregroundStyle(SIPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            } else if signer.running {
                SLToast(text: "\(signer.stage.title)：\(signer.detail)", style: .info)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
            } else if let error = signer.errorText {
                SLToast(text: error, style: .danger)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .task(id: error) {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        withAnimation { signer.errorText = nil }
                    }
            }
        }
    }

    private func importIPA(_ url: URL) async {
        do {
            let project = try await workspace.importIPA(from: url)
            withAnimation { toast = "已导入 \(project.name)" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }
}

/// List 行的统一样式：左右留 16pt 与工具页卡片对齐（iOS26 适配，避免卡片贴到屏幕边），
/// 去背景 / 去分隔线，让自定义卡片在留白内铺满。
private struct SIRowInset: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}
