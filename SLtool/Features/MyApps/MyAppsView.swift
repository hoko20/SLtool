import SwiftUI
import UniformTypeIdentifiers

struct MyAppsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var showImporter = false
    @State private var pendingURL: URL?
    @State private var showInstall = false
    @State private var showSignIn = false
    @State private var confirmDelete: InstalledApp?

    private var ipaType: UTType {
        UTType(filenameExtension: "ipa") ?? .data
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                statusRow

                if !model.signedIn {
                    signInPrompt
                }

                if model.installed.isEmpty {
                    emptyCard
                } else {
                    appList
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
        .refreshable { await model.refreshAll() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [ipaType],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                pendingURL = url
                showInstall = true
            case .failure(let error):
                model.banner = error.localizedDescription
            }
        }
        .sheet(isPresented: $showInstall, onDismiss: { pendingURL = nil }) {
            InstallProgressView(source: pendingURL.map { InstallProgressView.Source.file($0) })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $showSignIn) {
            SignInView()
        }
        .confirmationDialog("移除 \(confirmDelete?.name ?? "")？",
                            isPresented: Binding(get: { confirmDelete != nil },
                                                 set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible) {
            Button("移除应用及记录", role: .destructive) {
                if let app = confirmDelete {
                    Task { await model.delete(app: app) }
                }
                confirmDelete = nil
            }
            Button("取消", role: .cancel) { confirmDelete = nil }
        } message: {
            Text("会从设备卸载该应用，并删除本地缓存的 IPA。")
        }
    }

    // MARK: - 区块

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("我的应用")
                    .font(.system(size: 28, weight: .bold))
                Text(model.signedIn ? "\(model.account?.team.name ?? "")" : "未登录 Apple ID")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                guard model.signedIn else {
                    showSignIn = true
                    return
                }
                showImporter = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(SLTheme.accent, in: Circle())
            }
            .buttonStyle(.plain)
        }
    }

    private var statusRow: some View {
        HStack(spacing: 10) {
            statusChip(icon: "person.crop.circle",
                       title: model.signedIn ? "已登录" : "未登录",
                       subtitle: model.account?.account.appleID ?? "点此登录",
                       tint: model.signedIn ? SLTheme.success : SLTheme.warning) {
                if !model.signedIn { showSignIn = true }
            }

            statusChip(icon: "iphone.gen3",
                       title: model.deviceState == .ready ? "设备已连接" : "设备未连接",
                       subtitle: model.deviceState == .ready ? (model.deviceUDID?.prefix(8).description ?? "") : "安装时自动连接",
                       tint: model.deviceState == .ready ? SLTheme.success : Color.secondary) {
                Task { await model.connectDevice() }
            }
        }
    }

    private func statusChip(icon: String, title: String, subtitle: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var signInPrompt: some View {
        SLCard {
            HStack(spacing: 12) {
                Image(systemName: "key.fill")
                    .foregroundStyle(SLTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("需要登录 Apple ID")
                        .font(.system(size: 14, weight: .semibold))
                    Text("安装与刷新应用都需要账号和证书")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("登录") { showSignIn = true }
                    .font(.system(size: 13, weight: .semibold))
            }
        }
    }

    private var emptyCard: some View {
        SLCard {
            VStack(spacing: 14) {
                SLEmptyState(icon: "shippingbox",
                             title: "还没有应用",
                             message: "点右上角 + 选择 IPA 文件，安装完成后会出现在这里")
                SLPrimaryButton(title: "选择 IPA 文件", systemImage: "doc.badge.plus", enabled: model.signedIn) {
                    showImporter = true
                }
            }
        }
    }

    private var appList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SLSectionTitle(text: "已安装 \(model.installed.count)")
                Spacer()
                Button {
                    Task { await model.refreshAll() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text("全部刷新")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy)
            }

            ForEach(model.installed) { app in
                AppCard(app: app,
                        onRefresh: { Task { await refresh(app) } },
                        onOpen: { model.openApp(app) },
                        onDelete: { confirmDelete = app })
            }
        }
    }

    private func refresh(_ app: InstalledApp) async {
        do {
            try await model.refresh(app: app)
        } catch {
            model.banner = error.localizedDescription
        }
    }
}

private struct AppCard: View {
    let app: InstalledApp
    let onRefresh: () -> Void
    let onOpen: () -> Void
    let onDelete: () -> Void

    private var expiryColor: Color {
        if app.daysLeft <= 1 { return SLTheme.danger }
        if app.isExpiringSoon { return SLTheme.warning }
        return SLTheme.success
    }

    var body: some View {
        SLCard(padding: 14) {
            HStack(spacing: 12) {
                SLAppIcon(data: app.icon, size: 52)

                VStack(alignment: .leading, spacing: 4) {
                    Text(app.name)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    Text("\(app.version) (\(app.buildVersion))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    SLBadge(text: "剩余 \(app.daysLeft) 天", color: expiryColor)
                }

                Spacer(minLength: 4)

                Menu {
                    Button { onRefresh() } label: { Label("刷新签名", systemImage: "arrow.clockwise") }
                    Button { onOpen() } label: { Label("打开应用", systemImage: "arrow.up.forward.app") }
                    Button(role: .destructive) { onDelete() } label: { Label("移除", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.05), in: Circle())
                }
            }
        }
    }
}