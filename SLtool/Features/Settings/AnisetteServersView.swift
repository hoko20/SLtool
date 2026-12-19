import SwiftUI
import UniformTypeIdentifiers

struct AnisetteServersView: View {
    @EnvironmentObject private var model: AppModel

    @State private var servers: [AnisetteServer] = []
    @State private var testing: String?
    @State private var results: [String: AnisetteService.TestOutcome] = [:]
    @State private var refreshing = false
    @State private var showAdd = false
    @State private var customName = ""
    @State private var customAddress = ""
    @State private var error: String?
    @State private var listURL = ""
    @State private var syncing = false
    @State private var syncNote: String?
    /// 客户端信息编辑：直接编辑 clientInfo / User-Agent 文本，不再让用户碰 JSON
    @State private var showClientInfoEditor = false
    @State private var clientInfoDraft = ""
    @State private var userAgentDraft = ""
    /// 新版设备信息（内置默认或用户自定义）的编辑草稿
    @State private var showModernEditor = false
    @State private var modernClientInfoDraft = ""
    @State private var modernUserAgentDraft = ""
    /// 破坏性操作统一走居中确认；「应用客户端信息」已改为直接同步 + 文案提示，不再弹确认。
    @State private var pendingAction: PendingAction?
    /// 本地 Anisette 库：导入 / 检测 / 就绪状态。
    @State private var showLibImporter = false
    @State private var localReady = false
    @State private var importingLib = false
    /// 导入结果提示；导入即校验，不再单独做联网检测。
    @State private var localNote: String?
    @State private var localNoteOK = false

    private enum PendingAction: Identifiable {
        case clearOverrides
        case clearCache
        case deleteServer(AnisetteServer)
        case removeLocalLibs

        var id: String {
            switch self {
            case .clearOverrides: return "clearOverrides"
            case .clearCache: return "clearCache"
            case .deleteServer(let server): return "delete:\(server.address)"
            case .removeLocalLibs: return "removeLocalLibs"
            }
        }

        var title: String {
            switch self {
            case .clearOverrides: return "清除客户端信息覆盖？"
            case .clearCache: return "清除 Anisette 缓存？"
            case .deleteServer(let server): return "删除「\(server.name)」？"
            case .removeLocalLibs: return "删除本地 Anisette 库？"
            }
        }

        var message: String {
            switch self {
            case .clearOverrides:
                return "会清空本机保存的 clientInfo / User-Agent，并清空各节点的 ADI。"
                    + "当前登录态会被判失效，下一次续签需要重新登录，Apple 可能要求验证码；"
                    + "后台和快捷指令无法输入验证码。账号、证书和已安装应用不受影响。"
            case .clearCache:
                return "会清除本机保存的各节点 ADI、Anisette 设备标识和「最近可用」记录，"
                    + "相当于换一台新设备。当前登录态可能立即失效，下一次续签需要重新登录，"
                    + "Apple 可能要求验证码。固定节点和客户端信息不受影响。已导入的本地库文件会保留。"
            case .deleteServer:
                return "只从本机列表移除这个自定义节点，不影响服务器本身；如果它正被固定，会切回自动选择。"
            case .removeLocalLibs:
                return "会删除已导入的 ADI 原生库和本地生成的 ADI。删除后「本地生成」不可再用，"
                    + "需重新导入库文件；当前登录态可能失效，下一次续签需要重新登录。"
                    + "远程节点配置不受影响。"
            }
        }

        var confirmTitle: String {
            switch self {
            case .deleteServer: return "删除"
            case .removeLocalLibs: return "删除"
            default: return "清除"
            }
        }
    }

    private var pinned: String { model.settings.pinnedAnisetteServer }

    var body: some View {
        List {
            Section {
                Picker("数据来源", selection: Binding(
                    get: { model.settings.anisetteSource },
                    set: { newSource in
                        model.settings.anisetteSource = newSource
                        model.saveSettings()
                        // 切换来源只清内存里的 5 分钟指纹缓存，磁盘上的 ADI blob 保留。
                        // 远程 blob 按节点地址存、本地用独立 key，本就互不干扰；
                        // 之前误调 clearAllBlobs() 把远程节点的 ADI 全删了，
                        // 切回远程后每次续签都要重新走完整 V3 provisioning，明显变慢。
                        AnisetteService.shared.clearMemoryCacheForSourceSwitch()
                        localNote = nil
                    }
                )) {
                    ForEach(AnisetteSource.allCases) { source in
                        Text(source.title).tag(source)
                    }
                }
                .pickerStyle(.segmented)

                if model.settings.anisetteSource == .local {
                    // 本地模式是实验性兜底：必须设备直连 Apple，很多网络根本到不了，
                    // 到不了会秒失败并提示切回远程节点。明确标注，避免用户误当常规选项。
                    Text("实验性兜底：需本机直连 Apple（gsa.apple.com）。多数网络到不了，会秒失败并提示切回「远程节点」；日常登录请用默认的远程节点。")
                        .font(.system(size: 11))
                        .foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)

                    // 状态 + 操作压在一行：就绪时右侧是小垃圾桶，未就绪时显示转圈。
                    // 之前三个按钮并排（导入/检测/从目录载入），文案被挤成两行且层级混乱。
                    HStack(spacing: 10) {
                        Image(systemName: localReady ? "checkmark.shield.fill" : "exclamationmark.shield")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(localReady ? SLTheme.success : SLTheme.warning)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(localReady ? "本地库已就绪" : (importingLib ? "正在导入并校验…" : "本地库未导入"))
                                .font(.system(size: 13, weight: .medium))
                            Text(localReady
                                 ? AnisetteService.shared.localRequiredNames.joined(separator: " · ")
                                 : "导入 ODA zip 或两个 .so 即可")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        Spacer(minLength: 4)

                        if importingLib {
                            ProgressView().scaleEffect(0.8)
                        } else if localReady {
                            // 删除只留一个小图标，不再占一个整按钮；确认弹窗仍防误触。
                            Button(role: .destructive) {
                                pendingAction = .removeLocalLibs
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 13, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    // 唯一主按钮：导入即校验并直接生效，成功/失败都给出结果。
                    // 「检测」已并入导入流程（单独检测要连 Apple，长时间转圈），
                    // 「从导入目录载入」是多余的二次入口，一并移除。
                    Button {
                        showLibImporter = true
                    } label: {
                        Label(localReady ? "更换库文件" : "导入库文件", systemImage: "square.and.arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(importingLib)

                    if let note = localNote {
                        Text(note)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(localNoteOK ? SLTheme.success : SLTheme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text("数据来源")
            } footer: {
                Text("远程节点（默认，推荐）：走第三方 Anisette 服务器，零配置，日常登录用这个。本地生成（实验性兜底）：用外部导入的 Apple ADI 原生库在设备内生成指纹，摆脱节点依赖，但 provisioning 必须直连 Apple——网络到不了会秒失败，多数情况下请切回远程节点。库文件不打包进 IPA、不进备份。切换来源会清掉旧指纹，下一次续签需重新登录（Apple 可能要求验证码）。")
            }

            if model.settings.anisetteSource == .remote {
                Section {
                    Text("建议：先固定一个节点，再回登录页点登录。选中节点会自动同步客户端信息；若失败就换下一个，避免反复自动切换。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Button {
                    select("")
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SLTheme.accent)
                            .frame(width: 30, height: 30)
                            .background(SLTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自动选择")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.primary)
                            Text("按顺序尝试，失败自动切换")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18))
                            .frame(width: 22)
                            .foregroundStyle(pinned.isEmpty ? SLTheme.accent : Color.secondary.opacity(0.28))
                    }
                }
                .buttonStyle(.plain)
            } footer: {
                if let last = AnisetteService.shared.lastServer {
                    Text("最近成功：\(last)")
                }
            }
            }

            Section {
                // 整行可点：直接编辑 clientInfo / User-Agent。
                // 不再单列「手动编辑」按钮，也不把 JSON 暴露给用户。
                Button {
                    startEditingClientInfo()
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: hasSyncedOverrides ? "checkmark.shield.fill" : "exclamationmark.shield")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(hasSyncedOverrides ? SLTheme.success : SLTheme.warning)
                            .frame(width: 30, height: 30)
                            .background((hasSyncedOverrides ? SLTheme.success : SLTheme.warning).opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(hasSyncedOverrides ? "已同步客户端信息" : "未同步客户端信息")
                                    .font(.system(size: 13, weight: .medium))
                                if syncing {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.8)
                                }
                                Spacer(minLength: 4)
                                // 右侧显示这份客户端信息来自哪个 ani 服务器接口；
                                // 与当前节点/内容不一致时用红字，增强感知。
                                if !sourceName.isEmpty {
                                    HStack(spacing: 3) {
                                        Image(systemName: clientInfoMismatch ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                            .font(.system(size: 10))
                                        Text(sourceName)
                                            .font(.system(size: 10, weight: .semibold))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(clientInfoMismatch ? SLTheme.danger : SLTheme.success)
                                }
                            }
                            Text(AnisetteService.syncedClientInfoPreview(from: model.settings)
                                 ?? (syncing ? "正在从节点同步…" : "点这里可直接编辑 clientInfo / User-Agent"))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if clientInfoMismatch {
                                Text(mismatchHint)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(SLTheme.danger)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // 新版 Mac 指纹开关（对齐 iLoader）：节点上报的 client_info 过旧会 503，
                // 开启后直接用下方这份新版 client_info + UA，避免依赖节点上报质量。
                // 透镜式：不改底层 anisetteOverrides，关掉立刻恢复节点那份，两份互不污染。
                Toggle(isOn: Binding(
                    get: { model.settings.useModernClientInfo },
                    set: { setModernClientInfo($0) }
                )) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("使用新版设备信息（减少 503）")
                            .font(.system(size: 13, weight: .medium))
                        Text("打开后使用下方这份设备信息，不走节点上报的旧信息；关闭即恢复节点同步那份。切换后需重新登录一次。")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .tint(SLTheme.accent)

                // 新版设备信息内容：直接显示实际生效的 clientInfo / UA，
                // 整行可点进去自定义；右侧「默认」小按钮一键恢复内置值。
                // 开关关着也能看到打开后会用哪份，避免盲开。
                Button {
                    startEditingModernInfo()
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SLTheme.accent)
                            .frame(width: 30, height: 30)
                            .background(SLTheme.accent.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("新版设备信息内容")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.primary)
                                Text(modernIsCustom ? "自定义" : "默认")
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .foregroundStyle(modernIsCustom ? SLTheme.accent : .secondary)
                                    .background((modernIsCustom ? SLTheme.accent : Color.secondary).opacity(0.12), in: Capsule())
                                Spacer(minLength: 4)
                            }
                            Text(AnisetteService.modernClientInfoPreview(from: model.settings))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("UA: \(AnisetteService.modernUserAgentPreview(from: model.settings))")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if modernIsCustom {
                    Button {
                        resetModernToDefault()
                    } label: {
                        Label("恢复内置默认值", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 12))
                            .foregroundStyle(SLTheme.accent)
                    }
                    .buttonStyle(.borderless)
                }

                // 上游 #1745：Apple GSA 自 2026-11-20 起拒绝 `macOS;`，
                // 这是当时大范围 503 的唯一根因，命中时换节点也没用。
                if hasLegacyOSLabel {
                    VStack(alignment: .leading, spacing: 8) {
                        Label {
                            Text("客户端信息含 macOS;，Apple 会直接返回 503（登录必然失败）。")
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SLTheme.danger)

                        Button {
                            fixLegacyOSLabel()
                        } label: {
                            Text("一键改为 Mac OS X;")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(SLTheme.danger)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SLTheme.danger.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if hasOverrides {
                    Button(role: .destructive) {
                        pendingAction = .clearOverrides
                    } label: {
                        Label("清除客户端信息覆盖", systemImage: "trash")
                            .font(.system(size: 13))
                    }
                }
            } header: {
                Text("客户端信息")
            } footer: {
                Text("客户端信息与 User-Agent 是 Apple 看到的设备指纹，右侧显示当前信息来自哪个 ani 节点。选中节点会自动同步：内容一致则不打断登录态；内容不同会直接应用，并标红提示重新登录一次（Apple 可能要求验证码，后台无法输入）。手动点上方一栏可修改。Apple 会拒绝过时或被拉黑的信息，表现为 503；其中含 macOS; 的旧标签会被直接拒绝，上方会红字提示并可一键改成 Mac OS X;。打开「使用新版设备信息」开关后，改用下方那一份新版指纹（不依赖节点上报的旧信息，可减少 503）；那份内容可点进去自定义，也可用「恢复内置默认值」还原，默认内置 MacBookPro17,1 / macOS 27.2.1。手动同步节点或编辑节点客户端信息会自动关闭该开关。\(syncNote.map { "\n" + $0 } ?? "")")
            }

            // 登录环境原本散落在「连接与高级」里，和节点管理是同一件事，合并到这里
            Section {
                HStack {
                    Text("Xcode 版本标识")
                        .font(.system(size: 13))
                    Spacer()
                    TextField("26.0 (26A242)", text: Binding(
                        get: { model.settings.xcodeVersion },
                        set: {
                            model.settings.xcodeVersion = $0
                            model.saveSettings()
                        }
                    ))
                    .font(.system(size: 12, design: .monospaced))
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }

                Button(role: .destructive) {
                    pendingAction = .clearCache
                } label: {
                    Label("清除 Anisette 缓存", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 13))
                }
            } header: {
                Text("登录环境")
            } footer: {
                Text("Xcode 版本标识会随节点自动更新，也可手动改。清除缓存会更换本机 Anisette 设备身份，当前登录态可能立即失效并要求重新验证；只有持续出现 503/401 时才需要使用。正确顺序：先清缓存 → 到上方「客户端信息」点 Remote Server Sync 的 Fetch 并 Save as Overrides → 最后登录。上游实测顺序反了会让客户端信息回退成 macOS;，再次触发 503。")
            }

            Section {
                if servers.isEmpty {
                    Text(refreshing ? "正在加载服务器列表…" : "列表为空，点右上角刷新")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                ForEach(servers) { server in
                    row(server)
                }
            } header: {
                HStack {
                    Text("服务器")
                    Spacer()
                    Text("\(servers.count) 台")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("点一行即固定该节点，并自动同步它的客户端信息。节点名后的标签是实测可用性：Mac 节点优先；ADI 节点在上游常见于 -29003 environment mismatch；未验证节点出问题先换 Mac 节点。「检测」只向该节点申请一次 Anisette 数据，不会登录 Apple ID，也不消耗验证码次数；连续点击会被限速。固定后登录只用这一台，失败不会自动切换；想自动切换请回到上方选择「自动选择」。")
            }

            Section {
                TextField("https://servers.sidestore.io/servers.json", text: $listURL)
                    .font(.system(size: 11, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onSubmit { Task { await applyListURL() } }

                HStack {
                    Button {
                        Task { await applyListURL() }
                    } label: {
                        Text("保存并刷新")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                    }
                    .buttonStyle(.borderless)
                    .disabled(listURL.trimmingCharacters(in: .whitespaces).isEmpty || refreshing)

                    Spacer()

                    if listURL != Settings.defaultAnisetteListURL {
                        Button {
                            listURL = Settings.defaultAnisetteListURL
                            Task { await applyListURL() }
                        } label: {
                            Text("恢复默认")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            } header: {
                Text("列表来源")
            } footer: {
                Text("Anisette 服务器的 JSON 列表地址。改完点「保存并刷新」重新拉取节点；已经固定的节点不受影响。")
            }

            if let error {
                Section {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.danger)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("Anisette 服务器")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refreshList() }
                } label: {
                    if refreshing {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(refreshing)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAdd = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showAdd) { addSheet }
        .sheet(isPresented: $showClientInfoEditor) { clientInfoEditor }
        .sheet(isPresented: $showModernEditor) { modernInfoEditor }
        .sheet(isPresented: $showLibImporter) {
            DocumentPicker(types: [.zip, .data],
                           allowsMultiple: true,
                           onPick: { _ in },
                           onPickMultiple: { urls in
                               showLibImporter = false
                               Task { await importLocalLibs(urls) }
                           })
        }
        .overlay {
            if let action = pendingAction {
                SLConfirmDialog(title: action.title,
                                message: action.message,
                                confirmTitle: action.confirmTitle,
                                confirmRole: .destructive) {
                    perform(action)
                    pendingAction = nil
                } onCancel: {
                    pendingAction = nil
                }
            }
        }
        .task {
            listURL = model.settings.anisetteListURL
            servers = AnisetteServerCatalog.shared.servers
            if servers.isEmpty { await refreshList() }
            localReady = AnisetteService.shared.isLocalLibsReady
        }
    }

    // MARK: - 本地 Anisette 库

    /// 导入即校验并直接生效：解压 → 校验文件齐全 → 原子替换正式库目录 →
    /// 清掉选择器带来的临时副本。任何一步失败都不留半份脏库。
    private func importLocalLibs(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        importingLib = true
        localNote = nil
        defer { importingLib = false }
        do {
            let message = try await AnisetteService.shared.importLocalLibraries(from: urls)
            // 以正式目录的实际状态为准，不靠返回值猜成功
            localReady = AnisetteService.shared.isLocalLibsReady
            guard localReady else {
                localNoteOK = false
                localNote = "导入后未检测到完整库文件，请重试"
                return
            }
            localNoteOK = true
            localNote = message
            error = nil
            // 新库机器身份不同，只清本地那份 blob；远程节点的 ADI 不影响，继续保留
            AnisetteService.shared.clearLocalBlobForRelib()
            model.banner = "本地库已就绪，登录/续签时会自动用它生成指纹（首次可能要求验证码）"
        } catch {
            // 失败提示要具体，告诉用户缺什么；临时副本由服务层统一清理
            localNoteOK = false
            localNote = "导入失败：\(error.localizedDescription)"
        }
    }

    /// Mac 节点绿标、Android-ADI 红标、其余灰标；颜色对应能否走通完整 V3 provisioning。
    private func tierBadge(_ tier: AnisetteServerTier) -> some View {
        let color: Color = tier == .mac ? SLTheme.success
            : (tier == .androidADI ? SLTheme.danger : Color.secondary)
        return Text(tier.label)
            .font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func row(_ server: AnisetteServer) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(server.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                    if server.isCustom {
                        Text("自定义")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .foregroundStyle(SLTheme.accent)
                            .background(SLTheme.accent.opacity(0.12), in: Capsule())
                    }
                    tierBadge(server.tier)
                }
                Text(server.address)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let result = results[server.address] {
                    Text(result.message)
                        .font(.system(size: 10))
                        .foregroundStyle(result.ok ? SLTheme.success : SLTheme.danger)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 10) {
                if testing == server.address {
                    ProgressView().scaleEffect(0.8)
                } else {
                    Button {
                        Task { await test(server) }
                    } label: {
                        Text("检测")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(SLTheme.accent.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.borderless)
                    .disabled(testing != nil)
                }

                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .frame(width: 22)
                    .foregroundStyle(pinned == server.address ? SLTheme.accent : Color.secondary.opacity(0.28))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { select(server.address) }
        .deleteDisabled(!server.isCustom)
        .swipeActions(edge: .trailing) {
            if server.isCustom {
                Button(role: .destructive) {
                    pendingAction = .deleteServer(server)
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
    }

    /// 客户端信息编辑：只暴露 clientInfo / User-Agent 两个文本，
    /// 不再让用户直接编辑 JSON。
    private var clientInfoEditor: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $clientInfoDraft)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 260)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("客户端信息（clientInfo）")
                } footer: {
                    Text("直接编辑文本即可，不需要写 JSON。留空则使用系统默认值。")
                }

                Section {
                    TextEditor(text: $userAgentDraft)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 90)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("User-Agent")
                } footer: {
                    Text("通常与 clientInfo 一起由节点同步。保存后如果内容有变化，会清空各节点的 ADI 并需要重新登录一次；内容未变化则不会影响登录态。")
                }
            }
            .navigationTitle("客户端信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showClientInfoEditor = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveClientInfoDraft() }
                }
            }
        }
    }

    /// 新版设备信息编辑：只改「新版」这份（clientInfo / UA），独立于节点同步那份。
    private var modernInfoEditor: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $modernClientInfoDraft)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 140)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("客户端信息（clientInfo）")
                } footer: {
                    Text("这是 Apple 看到的设备指纹。clientInfo 与 User-Agent 要成对修改；只留一个为空会用内置默认值补齐。")
                }

                Section {
                    TextEditor(text: $modernUserAgentDraft)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 80)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("User-Agent")
                }

                Section {
                    Button {
                        modernClientInfoDraft = AnisetteService.defaultModernClientInfo
                        modernUserAgentDraft = AnisetteService.defaultModernUserAgent
                    } label: {
                        Label("填入内置默认值", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 13))
                            .foregroundStyle(SLTheme.accent)
                    }
                } footer: {
                    Text("此开关需处于打开状态才会使用这份信息。若内容变化且开关已打开，会清空各节点 ADI 并需要重新登录一次。")
                }
            }
            .navigationTitle("新版设备信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showModernEditor = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveModernInfoDraft() }
                }
            }
        }
    }

    private var modernIsCustom: Bool {
        AnisetteService.isModernCustomized(model.settings)
    }

    private func startEditingModernInfo() {
        let dict = AnisetteService.modernOverrideDictionary(model.settings)
        modernClientInfoDraft = dict["client_info"] ?? AnisetteService.defaultModernClientInfo
        modernUserAgentDraft = dict["user_agent"] ?? AnisetteService.defaultModernUserAgent
        showModernEditor = true
    }

    private func saveModernInfoDraft() {
        let info = modernClientInfoDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let ua = modernUserAgentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var dict: [String: String] = [:]
        if !info.isEmpty { dict["client_info"] = info }
        if !ua.isEmpty { dict["user_agent"] = ua }

        let json = dict.isEmpty ? "" : Self.normalizedOverrides(dict)
        // 内容没变：不折腾，不提示重新登录
        guard json != model.settings.modernClientInfoOverrides else {
            syncNote = "新版设备信息没有变化"
            error = nil
            showModernEditor = false
            return
        }

        let wasActive = model.settings.useModernClientInfo
        model.settings.modernClientInfoOverrides = json
        model.saveSettings()
        // 只有开关打开时这份信息才生效——变了才需要清 ADI、重新登录。
        if wasActive {
            AnisetteService.shared.clearAllBlobs()
            syncNote = "已更新新版设备信息，请重新登录一次（可能要验证码）"
        } else {
            syncNote = "新版设备信息已保存，打开「使用新版设备信息」开关后生效"
        }
        error = nil
        showModernEditor = false
    }

    /// 一键恢复内置默认：清空自定义 JSON，落回硬编码的 MacBookPro17,1 / macOS 27.2.1。
    private func resetModernToDefault() {
        guard modernIsCustom else { return }
        let wasActive = model.settings.useModernClientInfo
        model.settings.modernClientInfoOverrides = ""
        model.saveSettings()
        if wasActive {
            AnisetteService.shared.clearAllBlobs()
            syncNote = "新版设备信息已恢复内置默认，请重新登录一次"
        } else {
            syncNote = "新版设备信息已恢复内置默认，打开开关后生效"
        }
        error = nil
    }

    private func startEditingClientInfo() {
        // 手动编辑的是「节点同步那份」：先关新版开关，否则编辑值被透镜盖住不生效。
        if model.settings.useModernClientInfo {
            setModernClientInfo(false)
        }
        let dict = AnisetteService.overrideDictionary(model.settings)
        clientInfoDraft = dict["client_info"] ?? dict["clientInfo"] ?? ""
        userAgentDraft = dict["user_agent"] ?? dict["userAgent"] ?? ""
        showClientInfoEditor = true
    }

    private func saveClientInfoDraft() {
        var dict = AnisetteService.overrideDictionary(model.settings)
        // 兼容旧键名，保存时统一写 snake_case
        for key in ["client_info", "clientInfo", "user_agent", "userAgent"] {
            dict.removeValue(forKey: key)
        }
        let clientInfo = clientInfoDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let userAgent = userAgentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clientInfo.isEmpty { dict["client_info"] = clientInfo }
        if !userAgent.isEmpty { dict["user_agent"] = userAgent }

        let json = Self.normalizedOverrides(dict)
        // 内容没变（包括改错后又改回去）：不要清 ADI，也不要求重新登录
        guard json != model.settings.anisetteOverrides else {
            syncNote = "客户端信息没有变化，不需要重新登录"
            error = nil
            showClientInfoEditor = false
            return
        }

        // 不再弹二次确认：保存即应用，是否"不一致"改由上方卡片红字 + 提示呈现。
        applyClientInfo(json, source: nil)
    }

    /// 真正应用新的客户端信息。
    ///
    /// 覆盖是全局的：所有节点当初都是按旧指纹签发的 ADI，一旦换指纹就全部失效，
    /// 所以这里清空全部 ADI，而不是只清当前节点。内容没变时根本不会走到这里。
    /// - Parameter source: 来源节点地址；手动编辑传 nil，界面显示"手动设置"。
    private func applyClientInfo(_ json: String, source: String?) {
        model.settings.anisetteOverrides = json
        model.settings.clientInfoSource = source ?? ""
        // 快照记成"应用后的内容"：手动保存后本地即基准，不再与来源节点比较内容差异；
        // 只有节点切换带来的来源变化才会触发红字提示。
        model.settings.clientInfoSourceJSON = json
        model.saveSettings()
        AnisetteService.shared.clearAllBlobs()
        syncNote = "已应用新的客户端信息，请重新登录一次"
        error = nil
        showClientInfoEditor = false
    }

    /// 与保存时一致的排序 JSON，用来判断“内容是否真的变了”
    private static func normalizedOverrides(_ dict: [String: String]) -> String {
        guard !dict.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    private var addSheet: some View {
        NavigationStack {
            Form {
                Section("自定义服务器") {
                    TextField("名称（可空）", text: $customName)
                    TextField("https://ani.example.com", text: $customAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                if let error {
                    Text(error).font(.system(size: 12)).foregroundStyle(SLTheme.danger)
                }
            }
            .navigationTitle("添加服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAdd = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        do {
                            let address = customAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                            try AnisetteServerCatalog.shared.addCustom(name: customName, address: address)
                            servers = AnisetteServerCatalog.shared.servers
                            customName = ""
                            customAddress = ""
                            error = nil
                            showAdd = false
                            // 新加的节点直接选中并同步，少一步手动操作
                            select(address)
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                    .disabled(customAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var hasOverrides: Bool {
        model.settings.useModernClientInfo || !model.settings.anisetteOverrides.isEmpty
    }

    /// 顶部「已同步客户端信息」卡片只看节点那份，不受新版开关影响，
    /// 否则开关打开但没同步过节点时会显示「已同步」却提示「点这里可编辑」。
    private var hasSyncedOverrides: Bool {
        !model.settings.anisetteOverrides.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasLegacyOSLabel: Bool {
        AnisetteService.hasLegacyOSLabel(in: model.settings)
    }

    /// 只把致命的 `macOS;` 换成 `Mac OS X;`，其它指纹字段原样保留。
    /// 修的是「当前生效那份」：开关打开时改新版那份，关着时改节点那份，
    /// 否则会出现红字提示修了却不生效的 bug。指纹变了就要清 ADI 并重新登录。
    private func fixLegacyOSLabel() {
        let settings = model.settings
        if settings.useModernClientInfo {
            // 新版那份：把生效 clientInfo 里的 macOS; 改成 Mac OS X;，写回自定义 JSON。
            let dict = AnisetteService.modernOverrideDictionary(settings)
            guard let key = ["client_info", "clientInfo"].first(where: { dict[$0] != nil }),
                  let info = dict[key], info.localizedCaseInsensitiveContains("macOS;") else { return }
            var updated = dict
            updated[key] = info.replacingOccurrences(of: "macOS;", with: "Mac OS X;", options: .caseInsensitive)
            guard let data = try? JSONSerialization.data(withJSONObject: updated, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else { return }
            model.settings.modernClientInfoOverrides = json
        } else {
            // 节点那份：沿用原有规范化逻辑。
            guard let json = AnisetteService.normalizedOverrides(settings) else { return }
            model.settings.anisetteOverrides = json
            model.settings.clientInfoSourceJSON = json
        }
        model.saveSettings()
        AnisetteService.shared.clearAllBlobs()
        syncNote = "已修正 macOS; → Mac OS X;，请重新登录一次"
        error = nil
    }

    /// 切换内置新版指纹开关。透镜式：只改开关状态，不动底层 anisetteOverrides，
    /// 关掉立刻恢复用户原来的同步值。但 client_info 变了，所有节点签发的 ADI 都会失效，
    /// 所以和手动修改客户端信息一样清全部 ADI + 提示重新登录一次。
    private func setModernClientInfo(_ on: Bool) {
        guard model.settings.useModernClientInfo != on else { return }
        model.settings.useModernClientInfo = on
        model.saveSettings()
        AnisetteService.shared.clearAllBlobs()
        syncNote = on
            ? "已启用内置新版设备信息，请重新登录一次（可能要验证码）"
            : "已关闭内置新版，恢复原客户端信息，请重新登录一次"
        error = nil
    }

    private var syncSourceAddress: String? {
        let pinned = model.settings.pinnedAnisetteServer.trimmingCharacters(in: .whitespaces)
        if !pinned.isEmpty { return pinned }
        if let last = AnisetteService.shared.lastServer { return last }
        return servers.first?.address
    }

    /// 卡片右侧显示的接口名：优先显示客户端信息来源节点；手动编辑显示"手动设置"。
    private var sourceName: String {
        let source = model.settings.clientInfoSource.trimmingCharacters(in: .whitespaces)
        if source.isEmpty {
            return hasSyncedOverrides ? "手动设置" : ""
        }
        return URL(string: source)?.host ?? source
    }

    /// 当前客户端信息是否与它记录的来源"不一致"：
    /// 1) 有覆盖但内容被手动改过（与同步快照不同）；
    /// 2) 客户端信息来源节点与当前固定/最近节点不同（换了节点还没同步）。
    private var clientInfoMismatch: Bool {
        guard hasOverrides else { return false }
        let settings = model.settings
        // 内置新版指纹不比较来源快照，避免旧节点快照被误判为「手动修改不一致」
        if settings.useModernClientInfo { return false }
        // 内容被改过：来源快照与当前内容不一致
        if !settings.clientInfoSourceJSON.isEmpty,
           settings.clientInfoSourceJSON != settings.anisetteOverrides {
            return true
        }
        // 来源节点与当前使用的节点不同：提示当前指纹可能来自别的节点
        let source = settings.clientInfoSource.trimmingCharacters(in: .whitespaces)
        if source.isEmpty { return false } // 手动设置的，不与节点比较
        guard let current = syncSourceAddress else { return false }
        return sameHost(source, current) == false
    }

    private func sameHost(_ a: String, _ b: String) -> Bool {
        let hostA = URL(string: a)?.host ?? a
        let hostB = URL(string: b)?.host ?? b
        return hostA.caseInsensitiveCompare(hostB) == .orderedSame
    }

    private var mismatchHint: String {
        let settings = model.settings
        if !settings.clientInfoSourceJSON.isEmpty,
           settings.clientInfoSourceJSON != settings.anisetteOverrides {
            return "客户端信息已手动修改，与同步来源不一致，请重新登录一次。"
        }
        return "当前节点与客户端信息来源（\(sourceName)）不同，点该节点重新同步。"
    }

    private func syncClientInfo(from explicitAddress: String? = nil) async {
        guard let address = explicitAddress ?? syncSourceAddress else {
            error = "先在列表里选一个服务器"
            return
        }
        syncing = true
        defer { syncing = false }
        do {
            // 主动同步节点信息 = 要用节点的 client_info：关掉内置新版开关，
            // 否则透镜会盖住同步下来的值，用户看到"同步成功"却没生效。
            if model.settings.useModernClientInfo {
                model.settings.useModernClientInfo = false
                model.saveSettings()
            }
            let identity = try await AnisetteService.shared.fetchClientIdentity(from: address)
            if let version = identity.xcodeVersion, !version.isEmpty {
                model.settings.xcodeVersion = version
            }
            let json = AnisetteService.overridesJSON(identity)
            let host = URL(string: address)?.host ?? address

            // 同步结果与当前一致：说明本机指纹没变，不要清 ADI。
            // 仍记录来源节点，供卡片右侧显示；把来源快照对齐到当前内容，消除红字。
            guard json != model.settings.anisetteOverrides else {
                model.settings.clientInfoSource = address
                model.settings.clientInfoSourceJSON = model.settings.anisetteOverrides
                model.saveSettings()
                syncNote = "\(host) 的客户端信息与当前一致，不需要重新登录"
                error = nil
                return
            }

            // 内容不同：直接应用（不再弹确认框），由卡片红字 + 提示告知需重新登录。
            // 覆盖是全局的，applyClientInfo 会清空全部节点 ADI。
            applyClientInfo(json, source: address)
            syncNote = "已同步 \(host) 的客户端信息，与之前不一致，请重新登录一次"
            error = nil
        } catch {
            // 自动同步失败不算致命：节点仍已固定，用户还可以手动编辑或换节点
            self.error = "自动同步客户端信息失败：\(error.localizedDescription)"
        }
    }

    /// 确认后的破坏性操作
    private func perform(_ action: PendingAction) {
        switch action {
        case .clearOverrides:
            model.settings.anisetteOverrides = ""
            model.settings.clientInfoSource = ""
            model.settings.clientInfoSourceJSON = ""
            model.saveSettings()
            // 覆盖清掉后所有节点当初签发的 ADI 都和新指纹不一致了，必须一起丢弃
            AnisetteService.shared.clearAllBlobs()
            syncNote = "已清除客户端信息覆盖，请重新登录一次"
            error = nil
        case .clearCache:
            AnisetteService.shared.clearCache()
            syncNote = nil
            // 上游实测：清缓存会把客户端信息回退成 macOS;（503 的根因）。
            // 必须先重新 Fetch / Save as Overrides 再登录，顺序反了会再吃一次 503。
            model.banner = "Anisette 缓存已清除。请先在上方节点 Fetch 并 Save as Overrides，再重新登录；顺序反了会回退成 macOS; 并再次触发 503"
            error = nil
        case .deleteServer(let server):
            AnisetteServerCatalog.shared.remove(server)
            servers = AnisetteServerCatalog.shared.servers
            if pinned == server.address { select("") }
        case .removeLocalLibs:
            AnisetteService.shared.removeLocalLibraries()
            localReady = false
            localNoteOK = false
            localNote = "本地库已删除，可重新导入"
            model.banner = "本地 Anisette 库已删除。当前登录态可能失效，下一次续签需重新登录。"
            error = nil
        }
    }

    /// 选中节点 = 固定它 + 自动从它同步客户端信息。
    /// 不同节点的 clientInfo/User-Agent 不同，固定后如果继续用上一个节点的覆盖，
    /// Apple 会判指纹不一致（503/401）。这里选完就同步，省掉一次手动点击。
    private func select(_ address: String, autoSync: Bool = true) {
        model.settings.pinnedAnisetteServer = address
        model.saveSettings()
        error = nil
        guard autoSync, !address.isEmpty else { return }
        Task { await syncClientInfo(from: address) }
    }

    private func applyListURL() async {
        let trimmed = listURL.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: trimmed), url.host != nil else {
            error = "列表地址无效，需要以 http(s):// 开头"
            return
        }
        model.settings.anisetteListURL = trimmed
        model.saveSettings()
        error = nil
        await refreshList()
    }

    private func refreshList() async {
        refreshing = true
        defer { refreshing = false }
        servers = await AnisetteServerCatalog.shared.refresh(settings: model.settings)
        if servers.isEmpty {
            error = "没有取到服务器列表，检查网络或列表地址"
        } else {
            error = nil
        }
    }

    private func test(_ server: AnisetteServer) async {
        testing = server.address
        let outcome = await AnisetteService.shared.test(server, settings: model.settings)
        results[server.address] = outcome
        testing = nil
    }
}