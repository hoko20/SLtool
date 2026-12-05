import SwiftUI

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
    /// 编辑页内的二次确认：内容真的变了才弹，避免“改回去”也要求重新登录
    @State private var showClientInfoConfirm = false
    @State private var pendingClientInfoJSON: String?
    /// 破坏性操作统一走居中确认，避免误触清空客户端信息或删节点
    @State private var pendingAction: PendingAction?

    private enum PendingAction: Identifiable {
        case applyClientInfo(json: String)
        case clearOverrides
        case clearCache
        case deleteServer(AnisetteServer)

        var id: String {
            switch self {
            case .applyClientInfo: return "applyClientInfo"
            case .clearOverrides: return "clearOverrides"
            case .clearCache: return "clearCache"
            case .deleteServer(let server): return "delete:\(server.address)"
            }
        }

        var title: String {
            switch self {
            case .applyClientInfo: return "应用新的客户端信息？"
            case .clearOverrides: return "清除客户端信息覆盖？"
            case .clearCache: return "清除 Anisette 缓存？"
            case .deleteServer(let server): return "删除「\(server.name)」？"
            }
        }

        var message: String {
            switch self {
            case .applyClientInfo:
                return AnisetteServersView.clientInfoChangeWarning
            case .clearOverrides:
                return "会清空本机保存的 clientInfo / User-Agent，并清空各节点的 ADI。"
                    + "当前登录态会被判失效，下一次续签需要重新登录，Apple 可能要求验证码；"
                    + "后台和快捷指令无法输入验证码。账号、证书和已安装应用不受影响。"
            case .clearCache:
                return "会清除本机保存的各节点 ADI、Anisette 设备标识和「最近可用」记录，"
                    + "相当于换一台新设备。当前登录态可能立即失效，下一次续签需要重新登录，"
                    + "Apple 可能要求验证码。固定节点和客户端信息不受影响。"
            case .deleteServer:
                return "只从本机列表移除这个自定义节点，不影响服务器本身；如果它正被固定，会切回自动选择。"
            }
        }

        var confirmTitle: String {
            switch self {
            case .applyClientInfo: return "应用并重新登录"
            case .deleteServer: return "删除"
            default: return "清除"
            }
        }
    }

    /// 客户端信息变化的影响说明：二次确认和编辑页共用同一段文案，避免两处说法不一致。
    private static let clientInfoChangeWarning = """
    客户端信息与 User-Agent 一起决定 Apple 看到的设备指纹。换掉后当前登录态会被判失效（1100），\
    下一次续签需要用密码重新登录，Apple 可能要求验证码；后台和快捷指令无法输入验证码。
    账号、证书和已安装应用不会丢。内容没有变化时保存不会清空设备身份，也不需要重新登录。
    """

    private var pinned: String { model.settings.pinnedAnisetteServer }

    var body: some View {
        List {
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

            Section {
                // 整行可点：直接编辑 clientInfo / User-Agent。
                // 不再单列「手动编辑」按钮，也不把 JSON 暴露给用户。
                Button {
                    startEditingClientInfo()
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: hasOverrides ? "checkmark.shield.fill" : "exclamationmark.shield")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(hasOverrides ? SLTheme.success : SLTheme.warning)
                            .frame(width: 30, height: 30)
                            .background((hasOverrides ? SLTheme.success : SLTheme.warning).opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(hasOverrides ? "已同步客户端信息" : "未同步客户端信息")
                                    .font(.system(size: 13, weight: .medium))
                                if syncing {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.8)
                                }
                            }
                            Text(AnisetteService.clientInfoPreview(from: model.settings)
                                 ?? (syncing ? "正在从节点同步…" : "点这里可直接编辑 clientInfo / User-Agent"))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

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
                Text("客户端信息与 User-Agent 是 Apple 看到的设备指纹。点上方一栏可直接修改；只有内容真的变化时才会清空 ADI 并要求重新登录（Apple 可能要求验证码），内容没变则完全不影响登录态。选中节点会自动同步，同步结果与当前不一致时也会先询问。Apple 会拒绝过时或被拉黑的客户端信息，表现为 503 或无法解析的响应。\(syncNote.map { "\n" + $0 } ?? "")")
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
                Text("Xcode 版本标识会随节点自动更新，也可手动改。清除缓存会更换本机 Anisette 设备身份，当前登录态可能立即失效并要求重新验证；只有持续出现 503/401 时才需要使用。")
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
                Text("点一行即固定该节点，并自动同步它的客户端信息。「检测」只向该节点申请一次 Anisette 数据，不会登录 Apple ID，也不消耗验证码次数；连续点击会被限速。固定后登录只用这一台，失败不会自动切换；想自动切换请回到上方选择「自动选择」。")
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
        }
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
            .alert("应用新的客户端信息？", isPresented: $showClientInfoConfirm) {
                Button("取消", role: .cancel) {
                    pendingClientInfoJSON = nil
                }
                Button("应用并重新登录", role: .destructive) {
                    if let json = pendingClientInfoJSON {
                        applyClientInfo(json)
                    }
                    pendingClientInfoJSON = nil
                }
            } message: {
                Text(Self.clientInfoChangeWarning)
            }
        }
    }

    private func startEditingClientInfo() {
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

        pendingClientInfoJSON = json
        showClientInfoConfirm = true
    }

    /// 真正应用新的客户端信息。
    ///
    /// 覆盖是全局的：所有节点当初都是按旧指纹签发的 ADI，一旦换指纹就全部失效，
    /// 所以这里清空全部 ADI，而不是只清当前节点。内容没变时根本不会走到这里。
    private func applyClientInfo(_ json: String) {
        model.settings.anisetteOverrides = json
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
        !model.settings.anisetteOverrides.isEmpty
    }

    private var syncSourceAddress: String? {
        let pinned = model.settings.pinnedAnisetteServer.trimmingCharacters(in: .whitespaces)
        if !pinned.isEmpty { return pinned }
        if let last = AnisetteService.shared.lastServer { return last }
        return servers.first?.address
    }

    private func syncClientInfo(from explicitAddress: String? = nil) async {
        guard let address = explicitAddress ?? syncSourceAddress else {
            error = "先在列表里选一个服务器"
            return
        }
        syncing = true
        defer { syncing = false }
        do {
            let identity = try await AnisetteService.shared.fetchClientIdentity(from: address)
            if let version = identity.xcodeVersion, !version.isEmpty {
                model.settings.xcodeVersion = version
            }
            let json = AnisetteService.overridesJSON(identity)
            let host = URL(string: address)?.host ?? address

            // 同步结果与当前一致：说明本机指纹没变，不要清 ADI
            guard json != model.settings.anisetteOverrides else {
                model.saveSettings()
                syncNote = "\(host) 的客户端信息与当前一致，不需要重新登录"
                error = nil
                return
            }

            // 真正不同：先让用户确认，避免一次点选节点就把当前登录态弄失效
            model.saveSettings()
            syncNote = nil
            pendingAction = .applyClientInfo(json: json)
            error = nil
        } catch {
            // 自动同步失败不算致命：节点仍已固定，用户还可以手动编辑或换节点
            self.error = "自动同步客户端信息失败：\(error.localizedDescription)"
        }
    }

    /// 确认后的破坏性操作
    private func perform(_ action: PendingAction) {
        switch action {
        case .applyClientInfo(let json):
            applyClientInfo(json)
        case .clearOverrides:
            model.settings.anisetteOverrides = ""
            model.saveSettings()
            // 覆盖清掉后所有节点当初签发的 ADI 都和新指纹不一致了，必须一起丢弃
            AnisetteService.shared.clearAllBlobs()
            syncNote = "已清除客户端信息覆盖，请重新登录一次"
            error = nil
        case .clearCache:
            AnisetteService.shared.clearCache()
            syncNote = nil
            model.banner = "Anisette 缓存已清除，请重新登录"
            error = nil
        case .deleteServer(let server):
            AnisetteServerCatalog.shared.remove(server)
            servers = AnisetteServerCatalog.shared.servers
            if pinned == server.address { select("") }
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