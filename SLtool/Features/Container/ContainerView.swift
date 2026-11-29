import SwiftUI

struct ContainerView: View {
    @ObservedObject private var manager = ContainerManager.shared

    @State private var showPicker = false
    @State private var error: String?
    @State private var confirmDelete: ContainerApp?
    @State private var launching: String?

    private var runtimeReady: Bool {
        // 本地有证书即可运行：点「运行」时会把密码写进 standard defaults 供 JITLess 使用。
        // 不检查密码是否已写过，否则首次有证书时按钮会一直灰着。
        CertificateService.shared.stored() != nil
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
                    } else {
                        ForEach(manager.apps) { app in
                            row(app)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        confirmDelete = app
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
                    if runtimeReady {
                        Text("点「运行」会以 SLtool 的证书在容器内启动应用，应用退出后自动回到这里。首次运行需要几秒准备时间。")
                    } else {
                        Text("还没有可用的签名证书，容器无法以 JITLess 模式运行。请先在「账号」里登录并刷新证书。")
                            .foregroundStyle(SLTheme.warning)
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
            .confirmationDialog("删除 \(confirmDelete?.name ?? "")？",
                                isPresented: Binding(get: { confirmDelete != nil },
                                                     set: { if !$0 { confirmDelete = nil } }),
                                titleVisibility: .visible) {
                Button("从容器删除", role: .destructive) {
                    if let app = confirmDelete { manager.remove(app) }
                    confirmDelete = nil
                }
                Button("取消", role: .cancel) { confirmDelete = nil }
            } message: {
                Text("只删除本机容器里的副本，不影响已安装到桌面的应用。")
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
            .tint(SLTheme.accent)
            .disabled(!runtimeReady || launching != nil)
            .onAppear {
                // 从 guest 回到宿主时展示上一次的启动错误
                if let message = manager.consumeLaunchError() {
                    error = message
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func launch(_ app: ContainerApp) async {
        launching = app.bundleIdentifier
        defer { launching = nil }
        do {
            try manager.launch(app)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func importApp(_ url: URL) async {
        do {
            let record = try await manager.importApp(from: url)
            error = nil
            LogStore.shared.info("容器已导入 \(record.name)")
        } catch {
            self.error = error.localizedDescription
        }
    }
}