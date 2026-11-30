import SwiftUI
import UIKit

struct ContainerView: View {
    @ObservedObject private var manager = ContainerManager.shared
    @ObservedObject private var model = AppModel.shared

    @State private var showPicker = false
    @State private var error: String?
    @State private var confirmDelete: ContainerApp?
    @State private var launching: String?
    @State private var preparingCertificate = false
    @State private var showDeleteConfirm = false
    @State private var toast: String?
    @State private var showErrorDetail = false
    @State private var showCertificate = false
    /// 身份不一致时拦下的那次操作：现在运行按钮直接禁用，这里只用于导入完成后的引导
    @State private var showAlignPrompt = false
    /// 正在用容器证书重签并重装自身
    @State private var aligning = false
    /// 选好的 IPA 撞上了容器里已有的同一个 bundle id：等用户决定「覆盖」还是「再存一份」
    @State private var duplicateImport: DuplicateImport?
    /// 失败详情面板里可分享的诊断文件（首次打开面板时生成）
    @State private var diagnosticURL: URL?
    /// 触发这次失败的应用，写诊断时带进上下文
    @State private var lastFailureApp: ContainerApp?

    struct DuplicateImport: Identifiable {
        let id = UUID()
        let url: URL
        let name: String
        let version: String
        let existing: ContainerApp
    }

    /// 导入的证书就是宿主本体的签名身份，有它就不必再登录 Apple ID
    /// 只要有一张可用的签名证书就能跑，不一定非要登录
    private var availableCertificate: String? {
        if let imported = ImportedCertificateStore.load(), !imported.isExpired {
            return "导入证书 · \(imported.teamID)"
        }
        if let record = CertificateService.shared.stored(), !record.isExpired {
            return "自建证书 · \(record.teamID)"
        }
        return nil
    }
    private var signedIn: Bool { model.signedIn || availableCertificate != nil }
    private var runtimeReady: Bool { availableCertificate != nil || (model.signedIn && model.certificateReady) }

    /// 身份判定结果：nil 表示宿主没有 CMS 链、无从比对（ad-hoc 安装），此时不拦。
    private var identityDiagnosis: (matched: Bool, source: String)? {
        ContainerSigner.hostIdentityMatch(account: model.account)
    }

    /// 运行按钮是否必须禁用。
    /// 内核比的是 CMS 里那张叶子证书本身 —— 确认不一致时点下去只会闪退一次，
    /// 所以按钮直接灰掉，把「怎么修」摆到列表下方。
    private var launchBlocked: Bool {
        ContainerSigner.shouldBlockLaunch(account: model.account)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if manager.apps.isEmpty {
                        SLEmptyState(icon: "shippingbox",
                                     title: "容器里还没有应用",
                                     message: "点右上角 + 选择 IPA，应用会解包后存放在本机")
                            .frame(maxWidth: .infinity)
                            .listRowBackground(Color.clear)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    } else {
                        ForEach(manager.apps) { app in
                            row(app)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        presentDelete(app)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                                .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                                        removal: .scale(scale: 0.94).combined(with: .opacity)))
                        }
                    }
                } header: {
                    HStack {
                        Text("已导入 \(manager.apps.count) 个")
                            .contentTransition(.numericText())
                        Spacer()
                        Text(manager.totalSizeText)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                } footer: {
                    footer
                }

                if let error {
                    Section {
                        Button {
                            showErrorDetail = true
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text("容器应用启动失败")
                                        .font(.system(size: 13, weight: .semibold))
                                    Spacer(minLength: 6)
                                    Text("详情")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .foregroundStyle(SLTheme.danger)

                                // dyld 的原文很长，这里只露前几行，完整内容点进详情看
                                Text(error)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(4)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                withAnimation(.easeInOut(duration: 0.2)) { self.error = nil }
                            } label: {
                                Label("清除", systemImage: "xmark")
                            }
                        }
                    }
                }
            }
            // 行增删统一交给这里做动画：容器包体积大，解包/删除耗时较长，
            // 没有显式动画时 List 会先移除数据再补画一帧，看起来就是"残影"。
            // 用 folder 而不是 bundleIdentifier 作为动画键：
            // 同 ID 的两条记录（旧版本遗留）会让 key 不变，行被 SwiftUI 原地复用 →
            // 删掉一条看着还留在列表里。
            .animation(.snappy(duration: 0.3), value: manager.apps.map(\.folder))
            .animation(.easeInOut(duration: 0.22), value: error)
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(SLTheme.background)
            .navigationTitle("APP")
            .overlay { importOverlay }
            .overlay(alignment: .top) { toastView }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showPicker = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .tint(SLTheme.accent)
                }
            }
            .sheet(isPresented: $showPicker) {
                DocumentPicker(types: [.data], asCopy: false) { url in
                    showPicker = false
                    Task { await prepareImport(url) }
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showErrorDetail) {
                errorDetailSheet
            }
            .sheet(isPresented: $showCertificate) {
                NavigationStack {
                    ContainerCertificateView()
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") { showCertificate = false }
                            }
                        }
                }
            }
            .confirmationDialog("签名身份与宿主不一致",
                                isPresented: $showAlignPrompt,
                                titleVisibility: .visible) {
                Button("用自建证书重签并重装 SLtool") {
                    Task { await alignIdentity() }
                }
                Button("改为导入宿主同身份的 .p12") {
                    showCertificate = true
                }
                Button("稍后处理", role: .cancel) {}
            } message: {
                Text("容器应用必须和 SLtool 本体由同一张证书签名才能被内核放行。"
                     + "「重签自身」会把 SLtool 用容器这张证书覆盖安装一次，装完两边天然一致，这是 SideStore 用的办法。")
            }
            .confirmationDialog("容器里已经有这个应用",
                                isPresented: Binding(get: { duplicateImport != nil },
                                                     set: { if !$0 { duplicateImport = nil } }),
                                titleVisibility: .visible,
                                presenting: duplicateImport) { item in
                Button("覆盖现有（保留数据）") {
                    let url = item.url
                    duplicateImport = nil
                    Task { await importApp(url, policy: .overwrite) }
                }
                Button("再存一份（独立数据）") {
                    let url = item.url
                    duplicateImport = nil
                    Task { await importApp(url, policy: .keepBoth) }
                }
                Button("取消", role: .cancel) { duplicateImport = nil }
            } message: { item in
                Text("\(item.name) \(item.version) 的标识 \(item.existing.bundleIdentifier) 已经在容器里"
                     + "（已装版本 \(item.existing.version)）。\n\n"
                     + "覆盖：替换应用包，登录状态与数据保留。\n"
                     + "再存一份：两份同时存在，各自独立的登录与数据。")
            }
            .task {
                // 从 guest 回到宿主时读取启动错误。用 task 而非只在 row 的 onAppear：
                // guest 失败重拉后 RootView 会把本页切到前台，必须保证错误一定被消费展示。
                if let message = manager.consumeLaunchError() {
                    error = message
                }
                model.syncContainerCertificateIfAvailable()
                // 登录了却还没有证书时现在补一次：没有证书就判不出「宿主与 guest 是否同一身份」，
                // 运行按钮会停在可点状态，用户点下去又是一次莫名的失败。
                if availableCertificate == nil, model.signedIn {
                    await model.ensureCertificateForContainer()
                    ContainerSigner.invalidateHostIdentityMatch()
                }
            }
            // 用原始名字串而不是 ObjC 常量：Swift 会把 …Notification 结尾的常量改名成
            // NSNotification.Name.…（不同 SDK 桥接规则还会变），直接写名字串最稳。
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name(rawValue: "SLGuestRestartDidFail"))) { _ in
                // 「重启进入容器」是异步的：系统拒绝打开 SLtool 时不会杀进程，
                // 而是回到这里。必须把错误补上，否则用户只会看到按钮转一圈又恢复。
                launching = nil
                if let message = manager.consumeLaunchError() {
                    withAnimation { error = message }
                }
            }
            .overlay {
                if showDeleteConfirm, let app = confirmDelete {
                    SLConfirmDialog(title: "删除 \(app.name)？",
                                    message: "只删除本机容器里的副本，不影响已安装到桌面的应用。",
                                    confirmTitle: "从容器删除",
                                    confirmRole: .destructive) {
                        dismissDelete(removing: app)
                    } onCancel: {
                        cancelDelete()
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.easeOut(duration: 0.2), value: showDeleteConfirm)
        }
    }

    // MARK: - 片段

    @ViewBuilder
    private var footer: some View {
        if let diagnosis = identityDiagnosis, !diagnosis.matched {
            // 这一条是「点运行就闪退 / 跳回 APP 页」最根本的原因：
            // guest 不是用签宿主本体的那张证书签的，内核会在它真正跑起来时把它掐掉。
            // 运行按钮已按这个结论灰掉，这里负责把唯一的出路摆出来。
            VStack(alignment: .leading, spacing: 10) {
                Label("签名身份与宿主不一致，运行已禁用", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SLTheme.warning)

                Text("当前用的是\(diagnosis.source)，不是安装 SLtool 时的那张证书。"
                     + "内核只认宿主自己那张，点运行一定会被终止，所以按钮已置灰。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    Task { await alignIdentity() }
                } label: {
                    HStack(spacing: 6) {
                        if aligning {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(aligning ? "正在重签并重装 SLtool…" : "一键对齐：用这张证书重签 SLtool 本体")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(aligning || model.isBusy)

                if !model.signedIn {
                    Text("对齐要新建描述文件，需要先登录 Apple ID。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SLTheme.warning)
                } else if model.pairing == nil {
                    Text("对齐是一次覆盖安装，需要先导入配对文件。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SLTheme.warning)
                }

                Button {
                    showCertificate = true
                } label: {
                    Label("改为导入宿主同身份的 .p12", systemImage: "key.fill")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(SLTheme.accent)
                .disabled(aligning)

                Text("重签会覆盖安装 SLtool 本身（同 bundle id，数据与容器应用都保留），装完完全退出重开即生效。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        } else if let certificate = availableCertificate {
            if identityDiagnosis?.matched == true {
                VStack(alignment: .leading, spacing: 4) {
                    Text("容器应用使用 \(certificate) 签名，与宿主一致。")
                    if SelfRenew.isEnabled, let next = SelfRenew.nextDate() {
                        Text("自动续签已开启：\(SelfRenew.dateText(next)) 之后会自动重签自身，到期不会突然打不开。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            } else {
                Text("容器应用使用 \(certificate) 签名；宿主本体的签名里没有被工具重签掉的证书链（ad-hoc），无法做身份比对。可以尝试运行，失败时再看下方报告。")
            }
        } else if !signedIn {
            Text("容器以 JITLess 模式运行，需要先登录 Apple ID。登录后会自动准备签名证书；已导入的应用会保留。")
                .foregroundStyle(SLTheme.warning)
        } else if !runtimeReady {
            VStack(alignment: .leading, spacing: 8) {
                Text(model.certificateError ?? "容器签名证书尚未就绪。证书就绪后即可运行，无需重复导入应用。")
                    .foregroundStyle(SLTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    Task { await prepareCertificate() }
                } label: {
                    if preparingCertificate {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("准备签名证书", systemImage: "key.fill")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(preparingCertificate)
            }
        } else {
            Text("点「运行」会在容器内启动应用，应用退出后自动回到这里。首次运行需要几秒准备时间。")
        }
    }

    @ViewBuilder
    private var importOverlay: some View {
        if manager.importing {
            ZStack {
                Color.black.opacity(0.22)
                    .ignoresSafeArea()
                    .transition(.opacity)

                VStack(spacing: 13) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(SLTheme.accent.opacity(0.12))
                            .frame(width: 54, height: 54)
                        Image(systemName: "shippingbox.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                    }

                    VStack(spacing: 3) {
                        Text("正在导入")
                            .font(.system(size: 14, weight: .semibold))
                        Text(manager.importingName ?? "解压 Payload 并统计体积…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 190)
                    }

                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(SLTheme.accent)
                        .frame(width: 168)
                        .clipShape(Capsule())
                }
                .padding(.vertical, 22)
                .padding(.horizontal, 26)
                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.16), radius: 24, y: 10)
                .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: manager.importing)
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            SLToast(text: toast, style: .success)
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: toast) {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    withAnimation(.easeInOut(duration: 0.2)) { self.toast = nil }
                }
        }
    }

    @ViewBuilder
    private var errorDetailSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("这是什么")
                            .font(.system(size: 13, weight: .semibold))
                        Text("容器应用是把 IPA 主程序当动态库加载进当前进程运行的，失败时系统会把 dyld 的原始结论整段抛回来。下面这段就是系统原文。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(error ?? "")
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding(16)
            }
            .background(SLTheme.background)
            .navigationTitle("启动失败详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { showErrorDetail = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        // 分享一份可直接发出来的 txt：宿主快照 + guest 阶段日记 + 日志，
                        // 比让用户手抄一段错误原文可靠得多。
                        if let diagnosticURL {
                            ShareLink(item: diagnosticURL) {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        Button {
                            UIPasteboard.general.string = error
                            toast = "错误已复制"
                            showErrorDetail = false
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                    }
                }
            }
            .task {
                if diagnosticURL == nil {
                    diagnosticURL = LaunchDiagnostics.write(error: error ?? "", app: lastFailureApp)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ app: ContainerApp) -> some View {
        HStack(spacing: 12) {
            SLAppIcon(data: app.icon, size: 46)

            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text("v\(app.version) · \(app.sizeText)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(app.bundleIdentifier)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if launchBlocked {
                    Text("签名不一致，已禁用运行")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(SLTheme.warning)
                }
            }

            Spacer(minLength: 4)

            Button {
                Task { await launch(app) }
            } label: {
                if launching == app.bundleIdentifier {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 44, height: 26)
                } else {
                    Text("运行")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 44, height: 26)
                }
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(runtimeReady && !launchBlocked ? SLTheme.accent : .gray)
            .disabled(!runtimeReady || launchBlocked || launching != nil)
        }
        .padding(.vertical, 3)
    }

    // MARK: - 动作

    private func presentDelete(_ app: ContainerApp) {
        withAnimation(.easeOut(duration: 0.18)) {
            confirmDelete = app
            showDeleteConfirm = true
        }
    }

    private func cancelDelete() {
        withAnimation(.easeOut(duration: 0.16)) {
            showDeleteConfirm = false
        }
        // 等遮罩淡出后再清数据，避免行被移除时弹窗还在画
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            confirmDelete = nil
        }
    }

    private func dismissDelete(removing app: ContainerApp) {
        withAnimation(.easeOut(duration: 0.16)) {
            showDeleteConfirm = false
        }
        confirmDelete = nil
        // 先让弹窗退场，再驱动行删除：两步同时在一次布局里发生最容易出现残影
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            manager.remove(app)
            model.refreshCacheSize()
        }
    }

    private func prepareCertificate() async {
        preparingCertificate = true
        defer { preparingCertificate = false }
        // 直接把真实失败原因抛给界面：1100（令牌过期）、证书名额满、团队不符
        // 是三种完全不同的处理方式，统一成「请检查网络」等于什么都没说。
        if let reason = await model.ensureCertificateForContainer() {
            error = reason
        } else {
            error = nil
            withAnimation { toast = "签名证书已就绪" }
        }
    }

    /// 用容器证书重签并覆盖安装 SLtool 本体 —— 让宿主与 guest 天生同一张证书。
    /// 这是 SideStore 对自身做的事：它安装的所有 App（包括它自己）都由它管理的那张证书签。
    private func alignIdentity() async {
        aligning = true
        defer { aligning = false }
        do {
            try await model.alignHostSigningIdentity()
            withAnimation {
                toast = "已重装，完全退出 SLtool 后重新打开再运行"
                error = nil
            }
        } catch {
            withAnimation { self.error = error.localizedDescription }
        }
    }

    private func launch(_ app: ContainerApp) async {
        // 身份确认不一致时按钮已经禁用，这里再兜一层：万一状态在点击瞬间变了，
        // 也不能放进去换一次无信号 SIGKILL，而是把修复入口摆出来。
        guard !launchBlocked else {
            showAlignPrompt = true
            return
        }
        await performLaunch(app)
    }

    private func performLaunch(_ app: ContainerApp) async {
        launching = app.bundleIdentifier
        lastFailureApp = app
        // 新一轮启动：丢掉上一次的诊断文件，免得分享出来的是旧现场
        diagnosticURL = nil
        defer { launching = nil }
        do {
            // 首次运行需要 dylibify + 用证书重签，可能要几秒
            try await manager.launch(app)
            error = nil
            // 正常路径下进程紧接着会被重启进 guest，这句只是过渡提示。
            // 系统拒绝重启时会通过通知把真实错误补上来。
            toast = "正在进入 \(app.name)…"
        } catch {
            withAnimation { self.error = error.localizedDescription }
        }
    }

    /// 选完文件先探一下：撞上已有的 bundle id 就先问「覆盖 / 再存一份」，
    /// 而不是像以前那样直接删掉旧目录 —— 那等于静默覆盖，用户的登录态也会一起没。
    private func prepareImport(_ url: URL) async {
        do {
            let meta = try await Task.detached(priority: .userInitiated) {
                try ContainerManager.probe(url: url)
            }.value
            if let existing = manager.existingApp(bundleIdentifier: meta.bundleIdentifier) {
                duplicateImport = DuplicateImport(url: url,
                                                  name: meta.name,
                                                  version: meta.version,
                                                  existing: existing)
                return
            }
        } catch {
            // 读不出元信息（包损坏 / 结构不标准）就直接走导入，让真实错误在那一步暴露
            LogStore.shared.warn("读取 IPA 信息失败：\(error.localizedDescription)")
        }
        await importApp(url, policy: .overwrite)
    }

    private func importApp(_ url: URL, policy: ContainerImportPolicy = .overwrite) async {
        do {
            let record = try await manager.importApp(from: url, policy: policy)
            error = nil
            model.refreshCacheSize()
            LogStore.shared.info("容器已导入 \(record.name)")
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                toast = policy == .keepBoth ? "已新建副本 \(record.name)" : "已导入 \(record.name)"
            }

            // 导入就顺手把闭环检查做完，而不是等用户点运行才知道跑不起来：
            //   1. 没有证书 → 现在补（登录后自动签发）；
            //   2. 有证书但和宿主不是同一张 → 立刻引导「重签自身」对齐。
            if availableCertificate == nil, model.signedIn {
                await model.ensureCertificateForContainer()
            }
            ContainerSigner.invalidateHostIdentityMatch()
            if launchBlocked {
                showAlignPrompt = true
            }
        } catch {
            withAnimation { self.error = error.localizedDescription }
        }
    }
}
