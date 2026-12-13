import SwiftUI
import UniformTypeIdentifiers

/// 项目详情：LCSign 式单页长卡片流。
/// 项目头 → 输出 → 已注入插件 → 项目配置 → 签名证书 → 主二进制信息，
/// 底部固定「修改并打包 / 签名并安装」。所有控件都对应真实能力，不放假入口。
struct SIProjectView: View {
    let projectID: UUID
    @StateObject private var workspace = SIWorkspace.shared
    @StateObject private var signer = SISigner.shared
    @State private var showIPAImport = false
    @State private var showIconPicker = false
    @State private var showDylibPicker = false
    @State private var showDylibFileManager = false
    @State private var showEdit = false
    @State private var infoExpanded = false
    @State private var showCrashInfo = false
    @State private var confirmSign = false
    @State private var confirmInstall = false
    @State private var showProcess = false
    @State private var processKind: SISignProcessKind = .sign
    @State private var toast: String?
    @State private var showMinOSAlert = false
    @State private var editMinOS = ""
    @State private var dependencies: [String] = []
    @State private var depsLoaded = false
    @State private var depsExpanded = false
    @State private var editingOutputName = false
    @State private var outputNameDraft = ""

    // 编辑表单的临时值
    @State private var editName = ""
    @State private var editDisplayName = ""
    @State private var editBundleID = ""
    @State private var editVersion = ""
    @State private var editBuild = ""

    private var project: SIProject? { workspace.index.projects.first { $0.id == projectID } }
    private var projectConfigOnly: Bool { project?.configOnlyNoSign ?? false }

    var body: some View {
        Group {
            if let project {
                content(project)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "questionmark.folder").font(.system(size: 34)).foregroundStyle(SIPalette.tertiary)
                    Text("项目不存在").font(.system(size: 16, weight: .semibold)).foregroundStyle(SIPalette.ink)
                    Text("它可能已被删除").font(.system(size: 12)).foregroundStyle(SIPalette.secondary)
                }
            }
        }
        .background(SIPalette.paper.ignoresSafeArea())
        .navigationTitle(project?.effectiveName ?? "项目详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    // 第一项：仅修改配置（不签名），对齐 LCSign
                    Button {
                        update { $0.configOnlyNoSign = true }
                    } label: {
                        Label("仅修改配置（不签名）", systemImage: project?.configOnlyNoSign == true ? "checkmark" : "slider.horizontal.3")
                    }
                    if !workspace.index.certificates.isEmpty {
                        Divider()
                        ForEach(workspace.index.certificates) { cert in
                            Button {
                                update { p in
                                    p.configOnlyNoSign = false
                                    p.signingSource = .imported
                                    p.certificateID = cert.id
                                }
                            } label: {
                                Label(cert.teamName.isEmpty ? cert.subject : cert.teamName,
                                      systemImage: (!projectConfigOnly && project?.certificateID == cert.id) ? "checkmark" : "key.fill")
                                .lineLimit(1)
                            }
                        }
                    }
                    Divider()
                    Button {
                        update { $0.configOnlyNoSign = false }
                    } label: {
                        Label("使用 SLtool 账号签名", systemImage: (!projectConfigOnly && project?.signingSource == .sltool) ? "checkmark" : "person.badge.key")
                    }
                    Divider()
                    NavigationLink { SICertificateView() } label: {
                        Label("管理证书…", systemImage: "gearshape")
                    }
                } label: {
                    Text("选择")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SIPalette.celadon)
                }
            }
        }
        .sheet(isPresented: $showIconPicker) {
            DocumentPicker(types: [.image], asCopy: true) { url in
                showIconPicker = false
                Task { await pickIcon(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showIPAImport) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showIPAImport = false
                Task { await replaceSource(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showDylibPicker) {
            DocumentPicker(types: [.data], asCopy: true, allowsMultiple: true, onPick: { _ in }) { urls in
                showDylibPicker = false
                Task { await importAnyDylibs(urls) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showDylibFileManager) {
            NavigationStack {
                SLFileBrowserView(root: AppPaths.documents,
                                  title: "选择插件文件",
                                  onClose: { showDylibFileManager = false },
                                  onPickFile: { url in
                                      showDylibFileManager = false
                                      Task { await importAnyDylibs([url]) }
                                  })
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showCrashInfo) { crashInfoSheet }
        .sheet(isPresented: $showEdit) { editSheet }
        .fullScreenCover(isPresented: $showProcess) {
            if let project {
                SISignProcessView(signer: signer, workspace: workspace, project: project,
                                  kind: processKind) { showProcess = false }
            }
        }
        .alert("最低系统版本", isPresented: $showMinOSAlert) {
            TextField("例如 15.0", text: $editMinOS)
                .keyboardType(.decimalPad)
            Button("取消", role: .cancel) {}
            Button("确定") {
                let v = editMinOS.trimmingCharacters(in: .whitespaces)
                update { $0.minOSVersion = v }
            }
        } message: {
            Text("填写应用声明的最低 iOS 版本。留空则保持原始值。")
        }
        .overlay(alignment: .top) { toastView }
        .overlay { confirmOverlay }
    }

    // MARK: - 主体

    @ViewBuilder
    private func content(_ project: SIProject) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerCard(project)
                    outputCard(project)
                    pluginsCard(project)
                    configCard(project)
                    signingCard(project)
                    binaryInfoCard(project)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
            bottomBar(project)
        }
    }

    // MARK: - 项目头卡

    private func headerCard(_ project: SIProject) -> some View {
        SICard(padding: 15) {
            HStack(alignment: .top, spacing: 13) {
                Button { showIconPicker = true } label: {
                    ZStack(alignment: .bottomTrailing) {
                        SLAppIcon(data: project.iconFile.flatMap {
                            try? Data(contentsOf: SIPaths.projectDir(project.id).appendingPathComponent($0))
                        }, size: 70)
                        ZStack {
                            Circle().fill(SIPalette.celadon)
                            Image(systemName: "pencil")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 23, height: 23)
                        .overlay(Circle().stroke(SIPalette.card, lineWidth: 2))
                    }
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(project.effectiveName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                            .lineLimit(1)
                        if project.isSigned {
                            SIBadge(text: "已签名", tone: .success)
                        } else if project.lastError != nil {
                            SIBadge(text: "失败", tone: .danger)
                        }
                    }
                    Text(project.effectiveBundleID)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(SIPalette.secondary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if !project.version.isEmpty {
                            SIBadge(text: "v\(project.version)", tone: .info)
                        }
                        SIBadge(text: project.useLoadControl ? "✓ LoadControl" : "⊗ LoadControl",
                                tone: project.useLoadControl ? .celadon : .neutral)
                        SIBadge(text: "插件 \(project.dylibs.filter { $0.enabled }.count)", tone: .neutral)
                    }
                }
                Spacer(minLength: 0)

                Button { openEdit(project) } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(SIPalette.celadon)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 输出卡

    private func outputCard(_ project: SIProject) -> some View {
        SICard(padding: 15) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SISection(title: "输出文件名")
                    Spacer()
                    // 右上角铅笔：点击就地编辑文件名（图1 同款位置）
                    Button { beginOutputNameEdit(project) } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .buttonStyle(.plain)
                }

                // 文件名：点击文字即可编辑，输入即时写入（无需保存按钮）
                HStack(spacing: 8) {
                    Image(systemName: "doc.zipper")
                        .font(.system(size: 14))
                        .foregroundStyle(SIPalette.secondary)
                    if editingOutputName {
                        TextField("文件名", text: $outputNameDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(SIPalette.ink)
                            .disableAutocorrection(true)
                            .onChange(of: outputNameDraft) { _, v in
                                update { $0.outputFileName = v }
                            }
                            .onSubmit { editingOutputName = false }
                    } else {
                        Text(project.resolvedOutputName)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(SIPalette.ink)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .contentShape(Rectangle())
                            .onTapGesture { beginOutputNameEdit(project) }
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 10)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                // 导出格式：标签在左、IPA/TIPA 分段在右同行（对齐 LCSign 图1）
                HStack(spacing: 12) {
                    Text("导出格式")
                        .font(.system(size: 12))
                        .foregroundStyle(SIPalette.secondary)
                    Spacer(minLength: 8)
                    Picker("", selection: Binding(
                        get: { project.exportFormat },
                        set: { v in update { $0.exportFormat = v } }
                    )) {
                        ForEach(SIExportFormat.allCases) { f in
                            Text(f.title).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 168)
                }

                if let output = workspace.outputURL(project), let signedAt = project.lastSignedAt {
                    ShareLink(item: output,
                              preview: SharePreview(output.lastPathComponent, image: Image(systemName: "app.badge"))) {
                        HStack(spacing: 7) {
                            Image(systemName: "square.and.arrow.up")
                            Text("分享\(project.effectiveExportFormat.title)（\(Self.dateText(signedAt))）")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(SIPalette.celadon)
                        .background(SIPalette.celadonSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(project.effectiveExportFormat == .tipa
                         ? "TIPA 免签打包，供越狱 / TrollStore 使用。"
                         : "签名后在这里分享 IPA 安装包。")
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.secondary)
                }
            }
        }
    }

    /// 进入文件名就地编辑：草稿填当前完整文件名（含扩展名），保存时按导出格式统一后缀。
    private func beginOutputNameEdit(_ project: SIProject) {
        outputNameDraft = project.resolvedOutputName
        editingOutputName = true
    }

    // MARK: - 已注入插件卡

    private func pluginsCard(_ project: SIProject) -> some View {
        SICard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SISection(title: "已注入插件", subtitle: "\(project.dylibs.count)")
                    Spacer()
                    Menu {
                        Button { showDylibPicker = true } label: {
                            Label("系统文件", systemImage: "doc.badge.plus")
                        }
                        Button { showDylibFileManager = true } label: {
                            Label("从文件管理器选择", systemImage: "folder")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                }

                // LoadControl：插件加载方式开关（插件功能，放在插件区）
                SIToggleRow(title: "LoadControl",
                            subtitle: "由内置 Loader 运行时加载插件，支持开关 / 排序 / 崩溃自愈；关闭则用经典静态注入。切换后需重新签名。",
                            on: Binding(get: { project.useLoadControl },
                                        set: { v in update { $0.useLoadControl = v } }),
                            divider: !project.dylibs.isEmpty)

                if project.useLoadControl {
                    SIToggleRow(title: "崩溃自愈",
                                subtitle: "同一插件连续崩溃自动禁用，避免无限闪退",
                                on: Binding(get: { project.crashSelfHeal },
                                            set: { v in update { $0.crashSelfHeal = v } }))
                }

                if project.dylibs.isEmpty {
                    VStack(spacing: 7) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(SIPalette.tertiary)
                        Text("还没有插件。点右上角 + 导入 .dylib 或 zip/deb 包。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SIPalette.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                } else {
                    ForEach(Array(project.dylibs.indices), id: \.self) { i in
                        dylibRow(project.dylibs[i], index: i, total: project.dylibs.count, project: project)
                    }
                }
            }
        }
    }

    private func dylibRow(_ ref: SIDylibRef, index: Int, total: Int, project: SIProject) -> some View {
        let exists = workspace.dylibExists(ref)
        return HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(exists ? SIPalette.celadonSoft : SIPalette.fill)
                Image(systemName: exists ? "puzzlepiece.extension.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(exists ? SIPalette.celadon : SIPalette.danger)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(ref.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SIPalette.ink)
                    .lineLimit(1)
                if !exists {
                    Text("文件已丢失").font(.system(size: 10)).foregroundStyle(SIPalette.danger)
                } else if project.useLoadControl {
                    Text("加载顺序 \(index + 1) / \(total)").font(.system(size: 10)).foregroundStyle(SIPalette.secondary)
                }
            }
            Spacer(minLength: 0)

            if project.useLoadControl {
                VStack(spacing: 2) {
                    Button { moveDylib(id: ref.id, direction: -1) } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(index == 0 ? SIPalette.tertiary : SIPalette.celadon)
                    }
                    .disabled(index == 0)
                    Button { moveDylib(id: ref.id, direction: 1) } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(index == total - 1 ? SIPalette.tertiary : SIPalette.celadon)
                    }
                    .disabled(index == total - 1)
                }
                .buttonStyle(.plain)

                Button { update { $0.dylibs.removeAll { $0.id == ref.id } } } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.danger.opacity(0.75))
                }
                .buttonStyle(.plain)
            }

            Toggle("", isOn: Binding(
                get: { ref.enabled },
                set: { v in update { p in
                    if let i = p.dylibs.firstIndex(where: { $0.id == ref.id }) { p.dylibs[i].enabled = v }
                } }
            ))
            .labelsHidden()
            .tint(SIPalette.celadon)
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 2)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SIPalette.hairline).frame(height: 0.6)
        }
    }

    private func moveDylib(id: UUID, direction: Int) {
        update { p in
            guard let from = p.dylibs.firstIndex(where: { $0.id == id }) else { return }
            let to = from + direction
            guard to >= 0, to < p.dylibs.count else { return }
            p.dylibs.swapAt(from, to)
            for i in p.dylibs.indices { p.dylibs[i].order = i }
        }
    }

    // MARK: - 项目配置卡

    private func configCard(_ project: SIProject) -> some View {
        SICard(padding: 15) {
            VStack(alignment: .leading, spacing: 0) {
                SISection(title: "项目配置")
                    .padding(.bottom, 6)

                // ---- 信息改写类（对齐 LCSign，全部真实落地）----
                SIToggleRow(title: "开启文件访问",
                            subtitle: "在「文件」App 直接访问应用文档",
                            on: Binding(get: { project.enableFileAccess },
                                        set: { v in update { $0.enableFileAccess = v } }))

                SIToggleRow(title: "移除应用跳转",
                            subtitle: "移除 URL Scheme 配置，避免抢占已装应用的跳转",
                            on: Binding(get: { project.removeURLSchemes },
                                        set: { v in update { $0.removeURLSchemes = v } }))

                SIToggleRow(title: "修复深色图标",
                            subtitle: "禁止 iOS 18 图标自动深色/浅色切换",
                            on: Binding(get: { project.fixDarkIcon },
                                        set: { v in update { $0.fixDarkIcon = v } }))

                SIToggleRow(title: "移除 Watch",
                            subtitle: "删除 Watch App 与 WatchPlaceholder 目录",
                            on: Binding(get: { project.removeWatch },
                                        set: { v in update { $0.removeWatch = v } }))

                SIToggleRow(title: "移除所有扩展（PlugIns）",
                            subtitle: "省 App ID 名额；会同时移除多任务组件",
                            on: Binding(get: { project.removeExtensions },
                                        set: { v in update { $0.removeExtensions = v } }))

                SIToggleRow(title: "新插件放在最前",
                            subtitle: "仅影响之后新导入的插件顺序",
                            on: Binding(get: { project.newDylibFirst },
                                        set: { v in update { $0.newDylibFirst = v } }))

                // 游戏模式：Menu 选择
                Menu {
                    ForEach(SIGameMode.allCases) { mode in
                        Button {
                            update { $0.gameMode = mode }
                        } label: {
                            if mode == project.gameMode {
                                Label(mode.title, systemImage: "checkmark")
                            } else {
                                Text(mode.title)
                            }
                        }
                    }
                } label: {
                    SIValueRow(title: "游戏模式",
                               subtitle: "声明 App 是否支持游戏模式",
                               value: project.gameMode.title)
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottom) { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }

                // 最低系统版本：Menu 选择常用档 + 自定义
                Menu {
                    Button { update { $0.minOSVersion = "" } } label: {
                        if project.minOSVersion.isEmpty {
                            Label("保持原始设置", systemImage: "checkmark")
                        } else { Text("保持原始设置") }
                    }
                    ForEach(["12.0", "13.0", "14.0", "15.0", "16.0", "17.0"], id: \.self) { v in
                        Button { update { $0.minOSVersion = v } } label: {
                            if project.minOSVersion == v {
                                Label("iOS \(v)", systemImage: "checkmark")
                            } else { Text("iOS \(v)") }
                        }
                    }
                    Button { editMinOS = project.minOSVersion; showMinOSAlert = true } label: {
                        Text("自定义…")
                    }
                } label: {
                    SIValueRow(title: "最低系统版本",
                               subtitle: "修改应用声明的最低版本",
                               value: project.minOSVersion.isEmpty ? "保持原始设置" : "iOS \(project.minOSVersion)")
                }
                .buttonStyle(.plain)
                .overlay(alignment: .bottom) { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }

                SIToggleRow(title: "签完用 SLtool 证书重签",
                            subtitle: "备用方案：先按上面证书签，再用 SLtool 账号证书覆盖",
                            on: Binding(get: { workspace.index.useSLtoolResign },
                                        set: { workspace.setUseSLtoolResign($0) }),
                            divider: true)

                if project.useLoadControl {
                    Button { showCrashInfo = true } label: {
                        Label("崩溃自愈与日志说明", systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 8)
                }
            }
        }
    }

    // MARK: - 签名证书卡

    private func signingCard(_ project: SIProject) -> some View {
        SICard(padding: 15) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SISection(title: "签名证书")
                    Spacer()
                    NavigationLink { SICertificateView() } label: {
                        Text(workspace.index.certificates.isEmpty ? "去导入" : "管理")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                }

                // 两个 tab：导入的证书 / SLtool 自身证书
                Picker("签名来源", selection: Binding(
                    get: { project.signingSource },
                    set: { v in update { p in p.signingSource = v; if v == .sltool { p.configOnlyNoSign = false } } }
                )) {
                    ForEach(SISigningSource.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)

                if project.signingSource == .imported {
                    // 导入的证书：列表选择，首项「仅修改配置不签名」，其后自动匹配 + 证书列表
                    certList(project)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "person.badge.key.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(SIPalette.celadon)
                            Text("使用 SLtool 账号证书签名")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(SIPalette.ink)
                        }
                        Text(project.signingSource.detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(SIPalette.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(11)
                    .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
            }
        }
    }

    /// 证书选择列表：首项「仅修改配置不签名」，然后「自动匹配」与各证书，选中打勾。
    private func certList(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            signOptionRow(icon: "slider.horizontal.3",
                          title: "仅修改配置（不签名）",
                          subtitle: "只改写配置与装配插件，导出未签名 IPA",
                          selected: project.configOnlyNoSign) {
                update { $0.configOnlyNoSign = true }
            }

            signOptionRow(icon: "sparkles",
                          title: "自动匹配证书",
                          subtitle: "由签名引擎按 Bundle ID 选证书与描述文件",
                          selected: !project.configOnlyNoSign && project.certificateID == nil) {
                update { p in p.configOnlyNoSign = false; p.certificateID = nil }
            }

            ForEach(workspace.index.certificates) { cert in
                signOptionRow(icon: "key.fill",
                              title: cert.teamName.isEmpty ? cert.subject : cert.teamName,
                              subtitle: "\(cert.subject) · \(SICertificate.dateText(cert.expiry))",
                              selected: !project.configOnlyNoSign && project.certificateID == cert.id) {
                    update { p in p.configOnlyNoSign = false; p.certificateID = cert.id }
                }
            }

            // 描述文件：独立一行，避免与证书行都显示「自动匹配」造成重复
            if !project.configOnlyNoSign && !workspace.index.profiles.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "doc.badge.gearshape.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(SIPalette.secondary)
                        .frame(width: 18)
                    Text("描述文件")
                        .font(.system(size: 12))
                        .foregroundStyle(SIPalette.secondary)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { project.profileID?.uuidString ?? "" },
                        set: { v in update { $0.profileID = UUID(uuidString: v) } }
                    )) {
                        Text("自动匹配").tag("")
                        ForEach(workspace.index.profiles) { profile in
                            Text(profile.name).tag(profile.id.uuidString)
                        }
                    }
                    .pickerStyle(.menu)
                    .font(.system(size: 11.5))
                    .tint(SIPalette.celadon)
                }
                .padding(.vertical, 8)
                .overlay(alignment: .top) { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }
            }
        }
        .padding(11)
        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private func signOptionRow(icon: String, title: String, subtitle: String,
                               selected: Bool, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 19))
                    .foregroundStyle(selected ? SIPalette.celadon : SIPalette.tertiary)
                ZStack {
                    Circle().fill(SIPalette.card)
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? SIPalette.celadon : SIPalette.secondary)
                }
                .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(SIPalette.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(SIPalette.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }
    }

    // MARK: - 主二进制信息卡

    private func binaryInfoCard(_ project: SIProject) -> some View {
        SICard(padding: 15) {
            VStack(alignment: .leading, spacing: 4) {
                dependenciesCard(project)

                HStack {
                    SISection(title: "主二进制信息")
                    Spacer()
                    Button { withAnimation { infoExpanded.toggle() } } label: {
                        HStack(spacing: 3) {
                            Text(infoExpanded ? "收起" : "展开")
                            Image(systemName: infoExpanded ? "chevron.up" : "chevron.down")
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SIPalette.celadon)
                    }
                    .buttonStyle(.plain)
                }

                if infoExpanded {
                    infoRow("原始包名", project.originalBundleID.isEmpty ? "—" : project.originalBundleID, mono: true)
                    infoRow("当前包名", project.effectiveBundleID, mono: true)
                    infoRow("显示名称", project.effectiveName)
                    infoRow("版本", project.version.isEmpty ? "沿用原值" : project.version)
                    infoRow("构建号", project.build.isEmpty ? "沿用原值" : project.build)
                    infoRow("插件", "\(project.dylibs.count) 个（启用 \(project.dylibs.filter { $0.enabled }.count)）")
                    infoRow("加载方式", project.useLoadControl ? "LoadControl" : "经典注入")
                    infoRow("崩溃自愈", project.crashSelfHeal ? "开启" : "关闭")
                    infoRow("签名来源", project.signingSource.title)
                    infoRow("备用重签", workspace.index.useSLtoolResign ? "开启" : "关闭")
                    infoRow("创建时间", Self.dateText(project.createdAt), divider: false)

                    Button {
                        showIPAImport = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.arrow.down")
                            Text("重新导入 IPA（替换源文件）")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(SIPalette.celadon)
                        .background(SIPalette.celadonSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 6)
                }
            }
        }
    }

    /// 主二进制依赖列表（对齐 LCSign）：默认完全折叠，点「展开」才读取并显示。
    private func dependenciesCard(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SISection(title: "主二进制依赖", subtitle: depsLoaded ? "\(dependencies.count)" : nil)
                Spacer()
                Button {
                    withAnimation {
                        depsExpanded.toggle()
                        if depsExpanded && !depsLoaded { loadDependencies(project) }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(depsExpanded ? "收起" : "展开")
                        Image(systemName: depsExpanded ? "chevron.up" : "chevron.down")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SIPalette.celadon)
                }
                .buttonStyle(.plain)
            }

            if depsExpanded {
                if depsLoaded {
                    if dependencies.isEmpty {
                        Text("未读取到动态库依赖（可能无 LC_LOAD_DYLIB 或源文件已丢失）")
                            .font(.system(size: 11))
                            .foregroundStyle(SIPalette.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(dependencies, id: \.self) { dep in
                                HStack(spacing: 6) {
                                    Image(systemName: "link")
                                        .font(.system(size: 9))
                                        .foregroundStyle(SIPalette.tertiary)
                                    Text(dep)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(SIPalette.ink)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .padding(10)
                        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在读取依赖…").font(.system(size: 11)).foregroundStyle(SIPalette.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }
    }

    private func loadDependencies(_ project: SIProject) {
        Task {
            let list = await workspace.readDependencies(project: project)
            await MainActor.run { dependencies = list; depsLoaded = true }
        }
    }

    private func infoRow(_ title: String, _ value: String, mono: Bool = false, divider: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(SIPalette.secondary)
                .frame(width: 66, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: mono ? .monospaced : .default))
                .foregroundStyle(SIPalette.ink)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) {
            if divider { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }
        }
    }

    // MARK: - 底部操作栏

    private func bottomBar(_ project: SIProject) -> some View {
        let isTipa = project.effectiveExportFormat == .tipa
        let configOnly = project.configOnlyNoSign
        // 主按钮文案随模式变化：正常签名走「签名并安装」，免签走「打包」，仅改配置走「仅修改配置」
        let title = isTipa ? "打包 TIPA" : (configOnly ? "仅修改配置（不签名）" : "签名并安装")
        let symbol = isTipa ? "shippingbox" : (configOnly ? "slider.horizontal.3" : "signature")
        let installFlow = !isTipa && !configOnly
        // 主按钮即「签名并安装」，已含安装；去掉旁边重复的「只签名不安装」下载图标。
        return SIBottomBar {
            SIPrimaryButton(title: title, systemImage: symbol, loading: signer.running) {
                if installFlow { confirmInstall = true } else { confirmSign = true }
            }
        }
    }

    // MARK: - 编辑 / 详情弹层

    private func openEdit(_ project: SIProject) {
        editName = project.name
        editDisplayName = project.displayName
        editBundleID = project.bundleID
        editVersion = project.version
        editBuild = project.build
        showEdit = true
    }

    private var editSheet: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("编辑应用信息")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Text("留空沿用 IPA 原值。改 Bundle ID 时扩展标识会自动对齐。")
                .font(.system(size: 11))
                .foregroundStyle(SIPalette.secondary)
            editField("项目名", text: $editName, placeholder: "工作区显示名")
            editField("显示名称", text: $editDisplayName, placeholder: "App 名称")
            editField("Bundle ID", text: $editBundleID, placeholder: "留空沿用原包名", mono: true)
            HStack(spacing: 10) {
                editField("版本号", text: $editVersion, placeholder: "原版本")
                editField("构建号", text: $editBuild, placeholder: "原构建号")
            }
            HStack(spacing: 10) {
                Button { showEdit = false } label: {
                    Text("取消").font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(SIPalette.ink)
                }
                .buttonStyle(.plain)
                Button { applyEdit() } label: {
                    Text("保存").font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SIPalette.card)
        .presentationDetents([.height(500)])
    }

    private func editField(_ title: String, text: Binding<String>, placeholder: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11)).foregroundStyle(SIPalette.secondary)
            TextField(placeholder, text: text)
                .font(.system(size: 13, design: mono ? .monospaced : .default))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 11).padding(.vertical, 9)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func applyEdit() {
        update { p in
            let name = editName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { p.name = name }
            p.displayName = editDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            p.bundleID = editBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            p.version = editVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            p.build = editBuild.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        showEdit = false
        withAnimation { toast = "已保存，重新打包后生效" }
    }

    private var crashInfoSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "bolt.shield.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(SIPalette.celadon)
                Text("崩溃自愈与日志")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
            }
            Text("开启 LoadControl 后，loader 会在目标 App 内接管异常：同一个插件 2 分钟内连续崩溃 3 次，会自动把它列为禁用，下次启动跳过（安全模式），避免无限闪退。")
                .font(.system(size: 12))
                .foregroundStyle(SIPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider().background(SIPalette.hairline)
            VStack(alignment: .leading, spacing: 6) {
                Text("崩溃日志位置")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                Text("Library/Application Support/SILoader/crash.log")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(SIPalette.celadon)
                    .textSelection(.enabled)
                Text("签名注入工具与目标 App 相互隔离，读不到对方沙盒里的日志。要查看请用「沙盒APP应用」进到该 App 容器，按上面的路径打开 crash.log。")
                    .font(.system(size: 11))
                    .foregroundStyle(SIPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(20)
        .background(SIPalette.card)
        .presentationDetents([.medium])
    }

    // MARK: - 确认弹层

    @ViewBuilder
    private var confirmOverlay: some View {
        if confirmSign {
            let isTipa = project?.effectiveExportFormat == .tipa
            let configOnly = project?.configOnlyNoSign == true
            SLConfirmDialog(title: isTipa ? "打包 TIPA？" : (configOnly ? "仅修改配置？" : "签名打包？"),
                            message: isTipa
                                ? "按当前配置改写并装配 \(project?.dylibs.filter { $0.enabled }.count ?? 0) 个插件后，导出免签 TIPA（供越狱 / TrollStore 使用，不走签名）。"
                                : (configOnly
                                   ? "按当前配置改写并装配 \(project?.dylibs.filter { $0.enabled }.count ?? 0) 个插件后，导出未签名 IPA（不签名、不安装，需自行签名）。"
                                   : "会按当前配置改写 Info.plist、装配 \(project?.dylibs.filter { $0.enabled }.count ?? 0) 个插件，然后签名成 IPA。"),
                            confirmTitle: "开始") {
                confirmSign = false
                processKind = .sign
                showProcess = true
            } onCancel: { confirmSign = false }
        } else if confirmInstall {
            SLConfirmDialog(title: "签名并安装？",
                            message: "按当前配置改写并签名 \(project?.dylibs.filter { $0.enabled }.count ?? 0) 个插件后，直接传输到设备。需要 LocalDevVPN 隧道已连接、配对文件已导入。",
                            confirmTitle: "安装") {
                confirmInstall = false
                processKind = .install
                showProcess = true
            } onCancel: { confirmInstall = false }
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
            } else if let error = signer.errorText {
                SLToast(text: error, style: .danger)
                    .padding(.horizontal, 16).padding(.top, 6)
                    .task(id: error) {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        withAnimation { signer.errorText = nil }
                    }
            }
        }
    }

    // MARK: - 动作

    private func pickIcon(_ url: URL) async {
        do {
            try await workspace.replaceIcon(projectID: projectID, from: url)
            withAnimation { toast = "图标已更新" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    private func replaceSource(_ url: URL) async {
        guard let old = project else { return }
        let name = old.name
        workspace.deleteProject(id: projectID)
        do {
            let new = try await workspace.importIPA(from: url)
            workspace.renameProject(id: new.id, to: name)
            withAnimation { toast = "源 IPA 已替换" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    /// 把导入的插件并入项目。newDylibFirst 开启时插到最前并重排 order，
    /// 否则追加到末尾（对齐 LCSign「新插件放在最前」）。
    private func mergeDylibs(_ refs: [SIDylibRef], into p: inout SIProject) {
        let fresh = refs.filter { ref in !p.dylibs.contains(where: { $0.fileName == ref.fileName }) }
        if p.newDylibFirst {
            p.dylibs.insert(contentsOf: fresh, at: 0)
        } else {
            p.dylibs.append(contentsOf: fresh)
        }
        for i in p.dylibs.indices { p.dylibs[i].order = i }
    }

    /// 统一入口：按扩展名把 .dylib 与 zip/deb 分流，两个添加按钮都能处理全部支持格式。
    private func importAnyDylibs(_ urls: [URL]) async {
        let dylibs = urls.filter { $0.pathExtension.lowercased() == "dylib" }
        let archives = urls.filter { ["zip", "deb"].contains($0.pathExtension.lowercased()) }
        do {
            var refs: [SIDylibRef] = []
            if !dylibs.isEmpty { refs.append(contentsOf: try await workspace.importDylibs(from: dylibs)) }
            if !archives.isEmpty { refs.append(contentsOf: try await workspace.importDylibsFromArchives(from: archives)) }
            guard !refs.isEmpty else {
                throw SIError.message("请选择 .dylib 或 zip / deb 压缩包")
            }
            update { p in mergeDylibs(refs, into: &p) }
            withAnimation { toast = "已导入 \(refs.count) 个插件" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    private func update(_ mutate: (inout SIProject) -> Void) {
        workspace.updateProject(mutate, id: projectID)
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }
}
