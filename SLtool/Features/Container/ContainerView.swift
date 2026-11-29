import SwiftUI

struct ContainerView: View {
    @ObservedObject private var manager = ContainerManager.shared

    @State private var showPicker = false
    @State private var error: String?
    @State private var confirmDelete: ContainerApp?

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
                    Text("当前版本仅支持导入、归档与列表，容器内应用暂不可运行（进程入口接管尚未接入）。未来接入后，每个应用会用你自己的证书重签后在本进程内启动。")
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

            Text("暂不可运行")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(SLTheme.warning)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(SLTheme.warning.opacity(0.12), in: Capsule())
        }
        .padding(.vertical, 3)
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