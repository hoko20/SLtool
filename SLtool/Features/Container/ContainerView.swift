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
    /// 身份不一致时拦住的那次运行（确认后才真正执行）
    @State private var identityGateApp: ContainerApp?
    @State private var identityGateSource = ""
    @State private var showIdentityGate = false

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
                    Task { await importApp(url) }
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
            .confirmationDialog("签名身份不一致",
                                isPresented: $showIdentityGate,
                                titleVisibility: .visible) {
                Button("去处理证书") {
                    identityGateApp = nil
                    showCertificate = true
                }
                Button("仍要尝试", role: .destructive) {
                    guard let app = identityGateApp else { return }
                    identityGateApp = nil
                    Task { await performLaunch(app) }
                }
                Button("取消", role: .cancel) { identityGateApp = nil }
            } message: {
                Text("当前用的是\(identityGateSource)，不是安装 SLtool 时的那张证书。"
                     + "容器应用会在进入 main 之后被系统终止，不会有可用的界面。")
            }
            .task {
                // 从 guest 回到宿主时读取启动错误。用 task 而非只在 row 的 onAppear：
                // guest 失败重拉后 RootView 会把本页切到前台，必须保证错误一定被消费展示。
                if let message = manager.consumeLaunchError() {
                    error = message
                }
                model.syncContainerCertificateIfAvailable()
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
        if let diagnosis = ContainerSigner.hostIdentityMatch(account: model.account), !diagnosis.matched {
            // 这一条是「点运行就闪退 / 跳回 APP 页」最根本的原因：
            // guest 不是用签宿主本体的那张证书签的，内核会在它真正跑起来时把它掐掉。
            // 与其让用户一遍遍点运行，不如把原因和出口直接摆在列表下面。
            VStack(alignment: .leading, spacing: 8) {
                Label("签名身份与宿主不一致", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SLTheme.warning)
                Text("当前用的是\(diagnosis.source)。容器应用会被系统当成外来程序，进入 main 之后立刻被终止。请导入安装 SLtool 时用的那个 .p12。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Button {
                    showCertificate = true
                } label: {
                    Label("导入容器签名证书", systemImage: "key.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        } else if let certificate = availableCertificate {
            Text("容器应用使用 \(certificate) 签名。改动签名身份后下次运行会自动重签。")
        } else if !signedIn {
            Text("容器以 JITLess 模式运行，需要先登录 Apple ID。登录后会自动准备签名证书；已导入的应用会保留。")
                .foregroundStyle(SLTheme.warning)
        } else if !runtimeReady {
            VStack(alignment: .leading, spacing: 8) {
                Text("正在准备容器签名证书，或证书尚未创建。证书就绪后即可运行，无需重复导入应用。")
                    .foregroundStyle(SLTheme.warning)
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
            .tint(runtimeReady ? SLTheme.accent : .gray)
            .disabled(!runtimeReady || launching != nil)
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
        await model.ensureCertificateForContainer()
        if model.certificateReady {
            error = nil
        } else {
            error = "证书准备失败，请检查网络与 Apple ID 登录状态后重试。"
        }
    }

    private func launch(_ app: ContainerApp) async {
        // 身份不一致时不要装作能跑：内核比的是签名里那张证书本身，
        // 用别的证书签出来的 guest 一定会在进入 main 之后被系统终止。
        // 与其让用户反复点出一个"闪退"，不如把选择摆出来。
        if let diagnosis = ContainerSigner.hostIdentityMatch(account: model.account), !diagnosis.matched {
            identityGateApp = app
            identityGateSource = diagnosis.source
            showIdentityGate = true
            return
        }
        await performLaunch(app)
    }

    private func performLaunch(_ app: ContainerApp) async {
        launching = app.bundleIdentifier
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

    private func importApp(_ url: URL) async {
        do {
            let record = try await manager.importApp(from: url)
            error = nil
            model.refreshCacheSize()
            LogStore.shared.info("容器已导入 \(record.name)")
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                toast = "已导入 \(record.name)"
            }
        } catch {
            withAnimation { self.error = error.localizedDescription }
        }
    }
}
