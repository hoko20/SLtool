import SwiftUI

struct ContainerView: View {
    @ObservedObject private var manager = ContainerManager.shared
    @ObservedObject private var model = AppModel.shared

    @State private var showPicker = false
    @State private var error: String?
    @State private var confirmDelete: ContainerApp?
    @State private var launching: String?
    @State private var preparingCertificate = false
    @State private var showDeleteConfirm = false

    private var signedIn: Bool { model.signedIn }
    private var runtimeReady: Bool { signedIn && model.certificateReady }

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
                    } else {
                        ForEach(manager.apps) { app in
                            row(app)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        confirmDelete = app
                                        showDeleteConfirm = true
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                        }
                    }
                } header: {
                    HStack {
                        Text("已导入 \(manager.apps.count) 个")
                        Spacer()
                        Text(manager.totalSizeText)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    if !signedIn {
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
                        Text("点「运行」会以 SLtool 的证书在容器内启动应用，应用退出后自动回到这里。首次运行需要几秒准备时间。")
                    }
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
            .navigationTitle("APP")
            .overlay {
                if manager.importing {
                    ZStack {
                        Color.black.opacity(0.18).ignoresSafeArea()
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("正在解包导入…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(22)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
            }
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
            .task {
                // 从 guest 回到宿主时读取启动错误。用 task 而非只在 row 的 onAppear：
                // guest 失败重拉后 RootView 会把本页切到前台，必须保证错误一定被消费展示。
                if let message = manager.consumeLaunchError() {
                    error = message
                }
                model.syncContainerCertificateIfAvailable()
            }
            .overlay {
                if showDeleteConfirm, let app = confirmDelete {
                    SLConfirmDialog(title: "删除 \(app.name)？",
                                    message: "只删除本机容器里的副本，不影响已安装到桌面的应用。",
                                    confirmTitle: "从容器删除",
                                    confirmRole: .destructive) {
                        manager.remove(app)
                        confirmDelete = nil
                        showDeleteConfirm = false
                    } onCancel: {
                        confirmDelete = nil
                        showDeleteConfirm = false
                    }
                }
            }
        }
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
        launching = app.bundleIdentifier
        defer { launching = nil }
        do {
            // 首次运行需要 dylibify + 用证书重签，可能要几秒
            try await manager.launch(app)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func importApp(_ url: URL) async {
        do {
            let record = try await manager.importApp(from: url)
            error = nil
            model.refreshCacheSize()
            LogStore.shared.info("容器已导入 \(record.name)")
        } catch {
            self.error = error.localizedDescription
        }
    }
}