import SwiftUI
import UniformTypeIdentifiers

struct MyAppsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var pickedURL: URL?
    @State private var confirmDelete: InstalledApp?

    /// 同一个 view 上挂两个 .sheet 会互相顶掉，这里用单一入口
    enum ActiveSheet: Identifiable {
        case picker
        case pairing
        case install(URL)
        case refresh(InstalledApp)
        case signIn

        var id: String {
            switch self {
            case .picker: return "picker"
            case .pairing: return "pairing"
            case .install(let url): return url.absoluteString
            case .refresh(let app): return "refresh-" + app.bundleIdentifier
            case .signIn: return "sign-in"
            }
        }
    }

    @State private var activeSheet: ActiveSheet?

    /// .ipa 不是系统内建类型，动态生成的 UTType 会让文件变灰不可点；
    /// 这里用 Info.plist 声明的 UTI，并保留 public.data 兜底。
    private var ipaTypes: [UTType] {
        var types: [UTType] = []
        if let declared = UTType("com.apple.itunes.ipa") {
            types.append(declared)
        }
        types.append(.data)
        return types
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    hero
                    if !model.signedIn { signInPrompt }
                    if model.installed.isEmpty { emptyCard } else { appList }
                }
                .padding(.horizontal, 18)
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(SLTheme.background)
            .navigationTitle("我的应用")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        guard model.signedIn else {
                            activeSheet = .signIn
                            return
                        }
                        activeSheet = .picker
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.circle)
                    .tint(SLTheme.accent)
                }
            }
            .refreshable { await model.refreshAll() }
            .onChange(of: model.pendingImportURL) { _, url in
                guard let url else { return }
                model.pendingImportURL = nil
                startInstall(url)
            }
            .sheet(item: $activeSheet, onDismiss: handleSheetDismiss) { sheet in
                switch sheet {
                case .picker:
                    DocumentPicker(types: ipaTypes, asCopy: false) { url in
                        pickedURL = url
                        activeSheet = nil
                    }
                    .ignoresSafeArea()
                case .pairing:
                    NavigationStack { PairingView() }
                case .install(let url):
                    InstallProgressView(source: .file(url))
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.hidden)
                case .refresh(let app):
                    InstallProgressView(source: .refresh(app))
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.hidden)
                case .signIn:
                    SignInView()
                }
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
    }

    /// 选完文件先把选择器关掉，再弹安装进度；直接切换 sheet 会被系统忽略
    private func handleSheetDismiss() {
        guard let url = pickedURL else { return }
        pickedURL = nil
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            startInstall(url)
        }
    }

    /// 安装前先确认账号与配对文件，缺什么就去补什么，而不是弹一个必然失败的进度面板
    private func startInstall(_ url: URL) {
        guard model.signedIn else {
            activeSheet = .signIn
            return
        }
        guard model.pairing != nil else {
            activeSheet = .pairing
            model.banner = "安装需要配对文件，请先导入"
            return
        }
        activeSheet = .install(url)
    }

    // MARK: - 顶部

    private var hero: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("SLTOOL")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white.opacity(0.62))
                    Text(model.account?.displayName ?? "未登录")
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(model.account?.account.appleID ?? "登录后开始安装应用")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(12)
                    .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            HStack(spacing: 8) {
                heroPill(icon: "person.2.fill",
                         text: model.account?.team.type == .free ? "免费账号" : (model.account?.team.name ?? "无团队"))
                heroPill(icon: "iphone.gen3",
                         text: model.deviceState == .ready ? "设备已连接" : "设备未连接")
            }

            HStack(spacing: 0) {
                heroStat(value: "\(model.installed.count)", title: "已安装")
                heroDivider
                heroStat(value: "\(model.expiringCount)", title: "即将到期")
                heroDivider
                heroStat(value: model.cacheSizeText, title: "本地缓存")
            }
            .padding(.top, 2)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                LinearGradient(colors: [Color(red: 0.30, green: 0.32, blue: 0.90),
                                        Color(red: 0.56, green: 0.36, blue: 0.96)],
                               startPoint: .topLeading,
                               endPoint: .bottomTrailing)
                Circle()
                    .fill(.white.opacity(0.10))
                    .frame(width: 180, height: 180)
                    .offset(x: 120, y: -90)
                Circle()
                    .fill(.white.opacity(0.06))
                    .frame(width: 120, height: 120)
                    .offset(x: 40, y: 110)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(color: SLTheme.accent.opacity(0.25), radius: 18, y: 10)
    }

    private func heroPill(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10, weight: .semibold))
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.white.opacity(0.16), in: Capsule())
    }

    private func heroStat(value: String, title: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.6))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heroDivider: some View {
        Rectangle()
            .fill(.white.opacity(0.18))
            .frame(width: 1, height: 26)
            .padding(.horizontal, 10)
    }

    private var signInPrompt: some View {
        Button {
            activeSheet = .signIn
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "key.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                    .frame(width: 32, height: 32)
                    .background(SLTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("登录 Apple ID")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("安装与刷新都需要账号和证书")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.secondary.opacity(0.4))
            }
            .padding(14)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var emptyCard: some View {
        VStack(spacing: 16) {
            SLEmptyState(icon: "shippingbox",
                         title: "还没有应用",
                         message: "点右上角 + 选择 IPA 文件，安装完成后会出现在这里")
            SLPrimaryButton(title: "选择 IPA 文件", systemImage: "doc.badge.plus", enabled: model.signedIn) {
                if model.signedIn { activeSheet = .picker } else { activeSheet = .signIn }
            }
        }
        .padding(18)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var appList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已安装")
                    .font(.system(size: 15, weight: .semibold))
                Text("\(model.installed.count)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(SLTheme.accent.opacity(0.12), in: Capsule())
                Spacer()
                Button {
                    Task { await model.refreshAll() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text("全部刷新")
                    }
                    .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(SLTheme.accent)
                .disabled(model.isBusy)
            }
            .padding(.horizontal, 2)

            ForEach(model.installed) { app in
                AppCard(app: app,
                        onRefresh: {
                            if model.pairing == nil {
                                activeSheet = .pairing
                                model.banner = "刷新需要配对文件，请先导入"
                            } else {
                                activeSheet = .refresh(app)
                            }
                        },
                        onOpen: { model.openApp(app) },
                        onJIT: { Task { await model.enableJIT(app) } },
                        onDelete: { confirmDelete = app })
            }
        }
    }

}

private struct AppCard: View {
    let app: InstalledApp
    let onRefresh: () -> Void
    let onOpen: () -> Void
    let onJIT: () -> Void
    let onDelete: () -> Void

    private var expiryColor: Color {
        if app.daysLeft <= 1 { return SLTheme.danger }
        if app.isExpiringSoon { return SLTheme.warning }
        return SLTheme.success
    }

    private var progress: CGFloat {
        min(1, max(0.02, CGFloat(app.daysLeft) / 7))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 13) {
                SLAppIcon(data: app.icon, size: 56)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                        if app.isCurrentApp {
                            SLBadge(text: "本机")
                        }
                    }
                    Text("v\(app.version) · \(app.bundleIdentifier)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Menu {
                    if app.isCurrentApp {
                        Label("当前运行的 SLtool", systemImage: "checkmark.seal")
                        Button { onOpen() } label: { Label("打开应用", systemImage: "arrow.up.forward.app") }
                    } else {
                        Button { onRefresh() } label: { Label("刷新签名", systemImage: "arrow.clockwise") }
                        Button { onOpen() } label: { Label("打开应用", systemImage: "arrow.up.forward.app") }
                        Button { onJIT() } label: { Label("启用 JIT", systemImage: "bolt.fill") }
                        Button(role: .destructive) { onDelete() } label: { Label("移除", systemImage: "trash") }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.05), in: Circle())
                }
            }

            HStack(spacing: 8) {
                Text("剩余 \(app.daysLeft) 天")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(expiryColor)
                    .frame(width: 62, alignment: .leading)

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.07))
                        Capsule()
                            .fill(expiryColor)
                            .frame(width: max(6, geo.size.width * progress))
                    }
                }
                .frame(height: 5)
            }
        }
        .padding(14)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.primary.opacity(0.04), lineWidth: 1)
        )
    }
}