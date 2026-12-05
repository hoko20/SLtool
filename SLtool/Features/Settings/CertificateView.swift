import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

/// zip 包内的说明文件：交给安装器时一眼能看出这张证书属于谁、密码在哪。
private struct CertificateBundleManifest: Codable {
    var teamID: String
    var serial: String
    var expiry: Date
    var exportedAt: Date
    var hostBundleID: String
    var note: String
}

/// 签名证书（含容器身份）：创建/导出证书、让容器应用和 SLtool 本体用**同一张证书**签名。
///
/// 内核在 dlopen 时比的是镜像 CMS 里那张叶子证书本身（团队 ID 相同、换一把 key 一样被拒）。
/// 所以两条路：
///   1. 用自建证书把 SLtool 本体重签 + 覆盖安装 —— 装完宿主与 guest 天然同身份，不依赖任何安装器；
///   2. 手动导入一张 .p12（本地文件），前提是它正好是签 SLtool 本体的那张。
struct CertificateView: View {
    @EnvironmentObject private var model: AppModel
    @State private var imported: ImportedCertificate?
    @State private var hostTeam: String?
    @State private var activeSource = "未准备"
    @State private var activeMatched = false
    @State private var showPicker = false
    @State private var pendingData: Data?
    @State private var pendingName = ""
    @State private var password = ""
    @State private var showPasswordSheet = false
    @State private var confirmRemove = false
    /// 强制换新证书前确认：默认流程是复用本机有效证书，换新会吊销门户旧证书
    @State private var confirmForceNew = false
    @State private var pendingMismatch: ImportedCertificate?
    /// 导入的证书跟本机已有证书是同一张：不用导入，直接用它重签宿主即可对齐
    @State private var pendingSameAsLocal: ImportedCertificate?
    /// 导出后弹系统分享面板，用户可直接「存储到文件」，不必去沙盒里翻
    @State private var showShareSheet = false
    @State private var error: String?
    @State private var toast: String?
    /// 正在用自建证书重签并覆盖安装 SLtool 本体
    @State private var resigningSelf = false
    @State private var selfResignMessage: String?
    /// SideStore 模式的自动续签开关
    @State private var autoRenew = SelfRenew.isEnabled
    /// 导出的证书包 zip（p12 + 密码 + 宿主描述文件 + 说明）
    @State private var exportedBundle: URL?
    @State private var exportingBundle = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                statusCard
                localCertificateCard
                autoRenewCard
                selfResignCard
                importedCard
                errorCard
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("证书与容器")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .top) { toastView }
        .overlay { confirmOverlay }
        .sheet(isPresented: $showPicker) {
            // 同时接受 .p12 和 zip（SLtool 自己导出的证书包）
            DocumentPicker(types: [.zip, .data], asCopy: true) { url in
                showPicker = false
                load(url)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showPasswordSheet) {
            passwordSheet
                .presentationDetents([.height(280)])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showShareSheet) {
            if let exportedBundle {
                ActivityShareSheet(items: [exportedBundle])
                    .ignoresSafeArea()
            }
        }
        .onAppear {
            imported = ImportedCertificateStore.load()
            hostTeam = HostIdentity.teamID
            refreshActiveIdentity()
        }
    }

    // MARK: - 当前身份

    private var statusCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: activeMatched ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(activeMatched ? SLTheme.success : SLTheme.warning)
                    Text(activeMatched ? "身份已对齐" : "身份未对齐")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 6) {
                    infoRow("宿主（SLtool 本体）", hostTeam ?? "未读取到")
                    infoRow("guest 会使用", activeSource)
                    if let imported, !activeMatched {
                        infoRow("导入证书", imported.isExpired
                                ? "已过期（\(imported.expiryText)）"
                                : "与宿主不一致")
                    }
                }

                Text(activeMatched
                     ? "容器应用与宿主处于同一签名身份。若运行仍然闪退，说明问题不在证书，去看 APP 页那张失败报告。"
                     : "重装后宿主是被安装器签的，跟本机证书团队相同但不是同一张，所以内核不认。"
                       + "不用向 Apple 重新申请证书：点下面的「用本机证书重签并重装 SLtool」，"
                       + "用现有这张把宿主换成同一身份，重启后即可。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !activeMatched {
                    Button {
                        Task { await resignSelf() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            Text(resigningSelf ? "正在重签…" : "一键对齐：用本机证书重签 SLtool（不申请新证书）")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.glass)
                    .disabled(resigningSelf || !model.signedIn)
                }
            }
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 128, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    /// 原「签名证书」页的全部能力合并到这里：创建/重建 + 证书包导出。
    /// 分开两页时用户分不清该去哪一页，且两页都显示同一张证书的信息。
    private var localCertificateCard: some View {
        let record = CertificateService.shared.stored()
        let usable = record.map { !$0.isExpired } ?? false
        return SLCard {
            VStack(alignment: .leading, spacing: 12) {
                // 「强制换新」放到标题右上角：它是低频、危险的操作，
                // 不该和「校验并复用」「导出证书包」并排抢注意力。
                HStack(alignment: .center) {
                    SLSectionTitle(text: "本机开发证书")
                    Spacer()
                    if record != nil {
                        Button {
                            confirmForceNew = true
                        } label: {
                            Label("换新", systemImage: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(SLTheme.danger)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(SLTheme.danger.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(exportingBundle || !model.signedIn)
                        .accessibilityLabel("强制换新证书")
                    }
                }

                if let record = record {
                    VStack(alignment: .leading, spacing: 6) {
                        infoRow("团队", record.teamID)
                        infoRow("序列号", record.serial)
                        infoRow("有效期至", Self.dateText(record.expiry))
                    }
                } else {
                    Text("还没有自建证书。登录 Apple ID 后可以创建一张，安装应用时也会自动申请。\n"
                         + "如果刚清理过证书：私钥已随缓存删除，Apple 门户上的旧证书无法复用；重新创建时会先吊销它再签发新的一张，不会多占证书名额。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await createCertificate() }
                    } label: {
                        Text(exportingBundle ? "处理中…"
                             : (record == nil ? "创建证书"
                                : (usable ? "校验并复用证书" : "证书已过期，重新创建")))
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.glass)
                    .disabled(exportingBundle || !model.signedIn)

                    Button {
                        exportBundle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.and.arrow.up")
                            Text(exportingBundle ? "打包中…" : "导出证书包 zip")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(SLTheme.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.glass)
                    .disabled(exportingBundle)
                }

                if let exportedBundle {
                    ShareLink(item: exportedBundle,
                              preview: SharePreview(exportedBundle.lastPathComponent,
                                                    image: Image(systemName: "seal.fill"))) {
                        Label("分享证书包", systemImage: "square.and.arrow.up")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                // 名额满（Maximum number of certificates reached）时不用再跳去
                // developer.apple.com：门户列表 + 手动撤销都在 App 内完成。
                NavigationLink {
                    PortalCertificatesView()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "list.badge.rectangle")
                            .font(.system(size: 13))
                            .foregroundStyle(SLTheme.accent)
                        Text("查看 / 撤销门户证书")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.secondary.opacity(0.4))
                    }
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)

                Text("证书包含 certificate.p12、password.txt、宿主描述文件和说明文件，"
                     + "交给安装器签 SLtool 时，装完宿主与容器应用天然同身份。重新创建会吊销旧证书，免费账号同时只能持有一张。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var errorCard: some View {
        if let error {
            Text(error)
                .font(.system(size: 11.5))
                .foregroundStyle(SLTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func createCertificate(forceNew: Bool = false) async {
        guard let account = model.account else { return }
        error = nil
        exportingBundle = true
        defer { exportingBundle = false }
        do {
            // 默认 forceNew: false：本机证书仍有效时直接复用，不吊销、不占用新名额。
            // 只有用户明确点「强制换新」才走 forceNew。
            _ = try await CertificateService.shared.ensure(team: account.team,
                                                           session: account.session,
                                                           forceNew: forceNew)
            withAnimation { toast = forceNew ? "已换新证书" : "证书已就绪" }
            refreshActiveIdentity()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// 把当前可用证书打成 zip：p12 + 密码 + 宿主描述文件 + 说明。
    /// 导出到 Documents，用户可直接在「文件」里取走，也能用 ShareLink 分享。
    private func exportBundle() {
        guard let record = CertificateService.shared.stored() else {
            error = "还没有自建证书，先登录 Apple ID 创建证书。"
            return
        }
        exportingBundle = true
        error = nil
        defer { exportingBundle = false }

        do {
            let fm = FileManager.default
            let work = AppPaths.work.appendingPathComponent("cert-bundle-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: work) }
            try fm.createDirectory(at: work, withIntermediateDirectories: true)

            try record.p12.write(to: work.appendingPathComponent("certificate.p12"), options: .atomic)
            try record.password.write(to: work.appendingPathComponent("password.txt"),
                                      atomically: true, encoding: .utf8)

            let manifest = CertificateBundleManifest(teamID: record.teamID,
                                                     serial: record.serial,
                                                     expiry: record.expiry,
                                                     exportedAt: Date(),
                                                     hostBundleID: Bundle.main.bundleIdentifier ?? "com.hoko20.SLtool",
                                                     note: "certificate.p12 为带私钥的开发证书，密码见 password.txt。")
            let data = try JSONEncoder.sl.encode(manifest)
            try data.write(to: work.appendingPathComponent("manifest.json"), options: .atomic)

            if let profile = model.installed.first(where: { $0.isCurrentApp })?.profileData {
                try profile.write(to: work.appendingPathComponent("embedded.mobileprovision"), options: .atomic)
            }
            if let imported = ImportedCertificateStore.load() {
                try imported.p12.write(to: work.appendingPathComponent("imported.p12"), options: .atomic)
                try imported.password.write(to: work.appendingPathComponent("imported-password.txt"),
                                            atomically: true, encoding: .utf8)
            }

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmm"
            let name = "SLtool-证书包-\(record.teamID)-\(formatter.string(from: Date())).zip"
            let output = AppPaths.documents.appendingPathComponent(name)
            try? fm.removeItem(at: output)
            try fm.zipItem(at: work, to: output, shouldKeepParent: false)

            exportedBundle = output
            // 直接弹系统分享面板：用户可「存储到文件」或发给安装器，
            // 不必再去「文件」App 里翻沙盒目录（之前只弹一句 toast，多数人找不到）。
            showShareSheet = true
            withAnimation { toast = "已导出 \(name)，可直接存储到「文件」" }
            LogStore.shared.info("已导出证书包：\(name)")
        } catch {
            self.error = "导出失败：\(error.localizedDescription)"
        }
    }

    /// 真正会被用到的那张证书，以及它是不是宿主自己的
    private func refreshActiveIdentity() {
        guard let identity = try? ContainerSigner.signingIdentity(account: nil) else {
            activeSource = "未准备"
            activeMatched = false
            return
        }
        activeSource = "\(identity.source) · \(String(identity.serial.prefix(8)))"
        if HostIdentity.hasCertificateChain, let hostPath = HostIdentity.executablePath {
            activeMatched = SLCodeSignature.executable(hostPath,
                                                       embedsCertificate: identity.certificateDER)
        } else {
            activeMatched = identity.teamID == hostTeam
        }
    }

    // MARK: - 自动续签（SideStore 模式）

    private var autoRenewCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                SLSectionTitle(text: "自动续签")

                Toggle(isOn: $autoRenew) {
                    Text("到期前自动重签 SLtool 自身")
                        .font(.system(size: 13, weight: .medium))
                }
                .tint(SLTheme.accent)
                .onChange(of: autoRenew) { _, on in
                    SelfRenew.isEnabled = on
                    if on { model.autoMaintainSigning(force: true) }
                }

                VStack(alignment: .leading, spacing: 6) {
                    infoRow("上一次自动续签", SelfRenew.lastSuccess.map(Self.dateText) ?? "还没有")
                    if let next = SelfRenew.nextDate() {
                        infoRow("下次检查", Self.dateText(next))
                    }
                    if let first = SelfRenew.earliest() {
                        infoRow("最早到期", "\(Self.dateText(first.date)) · \(SelfRenew.remainingText(first.date))")
                    }
                }

                Text("""
                打开后 SLtool 会用自己这张证书签自己，并在描述文件到期之前自动续一遍。\
                身份不一致时先对齐一次，之后每次到期前自动重签并覆盖安装，\
                宿主与容器应用始终是同一张证书，不用你手动导入或续期。
                """)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                if let failure = SelfRenew.lastFailure, !failure.isEmpty {
                    Text("上次自动续签失败：\(failure)")
                        .font(.system(size: 11))
                        .foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("自动续签依赖已登录的 Apple ID 与配对文件；两者缺一时会跳过，等你补齐后的下次打开自动继续。")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider().opacity(0.35)

                Text("双保险：交给快捷指令")
                    .font(.system(size: 12.5, weight: .semibold))

                Text("打开「快捷指令 → 自动化 → 每天定时」，动作选「保持签名有效」。"
                     + "它会自己判断：身份不一致就先对齐，描述文件快到期就续签，没到期不做任何事。"
                     + "App 很久没打开时，这条自动化仍然能帮你把 7 天有效期接下去。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    openShortcuts()
                } label: {
                    Label("打开快捷指令", systemImage: "square.stack.3d.up")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var selfResignCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                SLSectionTitle(text: "重签宿主")

                Text("「刷新证书」只是领一张新证书，改不了已经装在设备上的这个 App 的签名。要让宿主换成 SLtool 自己的证书，必须重签后覆盖安装一次。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    Task { await resignSelf() }
                } label: {
                    HStack(spacing: 6) {
                        if resigningSelf {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(resigningSelf ? "正在重签并安装…" : "用自建证书重签并重装 SLtool")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(SLTheme.accent.opacity(resigningSelf ? 0.55 : 1),
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(resigningSelf)

                if !model.signedIn {
                    Text("需要先登录 Apple ID（重签要新建描述文件）。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SLTheme.warning)
                }

                if let selfResignMessage {
                    Text(selfResignMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SLTheme.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("重装是同 bundle id 的覆盖安装，容器里已导入的应用不会丢；证书到期后同样再点一次。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

            }
        }
    }

    private func resignSelf() async {
        selfResignMessage = nil
        error = nil
        resigningSelf = true
        defer { resigningSelf = false }
        do {
            // 与 APP 页的「一键对齐」走同一条路径：先确保容器证书就绪，
            // 再用**同一张**证书重签并覆盖安装自身，避免两边各拿一张证书。
            try await model.alignHostSigningIdentity()
            selfResignMessage = "已重签并覆盖安装。完全退出后重新打开 SLtool，新签名才会生效；之后再运行容器应用。"
            ContainerSigner.invalidateHostIdentityMatch()
            ContainerSigner.invalidateAll()
            refreshActiveIdentity()
        } catch {
            self.error = "重签失败：\(error.localizedDescription)"
        }
    }

    private func openShortcuts() {
        guard let url = URL(string: "shortcuts://") else { return }
        UIApplication.shared.open(url)
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // MARK: - 手动导入 .p12

    private var importedCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                SLSectionTitle(text: "手动导入证书")

                if let imported {
                    VStack(alignment: .leading, spacing: 6) {
                        infoRow("名称", imported.subject)
                        infoRow("团队", imported.teamID)
                        infoRow("序列号", imported.serial)
                        infoRow("有效期至", imported.expiryText)
                    }
                } else {
                    Text("有「签 SLtool 本体那张证书」的 .p12，或 SLtool 导出的证书包 zip，都能直接导进来（zip 会自动读取里面的密码）。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    showPicker = true
                } label: {
                    Text(imported == nil ? "选择 .p12 或证书包 zip" : "更换证书")
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)

                if imported != nil {
                    Button {
                        confirmRemove = true
                    } label: {
                        Text("移除证书")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .foregroundStyle(SLTheme.danger)
                    }
                    .buttonStyle(.plain)
                }

            }
        }
    }

    // MARK: - 密码输入

    private var passwordSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("输入 .p12 密码")
                    .font(.system(size: 16, weight: .semibold))
                Text(pendingName)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            SecureField("密码（没有就留空）", text: $password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 14))
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

            if let error {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SLTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    cancelImport()
                } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)

                Button {
                    performImport()
                } label: {
                    Text("导入")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SLTheme.card)
    }

    // MARK: - 弹层

    @ViewBuilder
    private var confirmOverlay: some View {
        if confirmForceNew {
            SLConfirmDialog(title: "强制换一张新证书？",
                            message: "会先吊销门户上 SLtool 创建的那张，再申请一张新的。免费账号证书名额有限，证书有效时默认会直接复用，通常不需要换新。",
                            confirmTitle: "换新",
                            confirmRole: .destructive) {
                confirmForceNew = false
                Task { await createCertificate(forceNew: true) }
            } onCancel: {
                confirmForceNew = false
            }
        } else if confirmRemove {
            SLConfirmDialog(title: "移除导入的证书？",
                            message: "容器应用会退回使用 SLtool 自建证书签名，身份不再和宿主一致，运行时可能再次被内核终止。",
                            confirmTitle: "移除",
                            confirmRole: .destructive) {
                ImportedCertificateStore.clear()
                imported = nil
                confirmRemove = false
                ContainerSigner.invalidateHostIdentityMatch()
                refreshActiveIdentity()
                withAnimation { toast = "已移除导入的证书" }
            } onCancel: {
                confirmRemove = false
            }
        } else if let pendingSameAsLocal {
            SLConfirmDialog(title: "这张就是本机已有的证书",
                            message: "序列号 \(String(pendingSameAsLocal.serial.prefix(12)))… 与「本机开发证书」相同，重复导入不会改变身份。\n\n"
                                + "宿主是重装时被安装器签的，跟这张证书团队相同但不是同一张。真正要做的是用这张证书重签一次 SLtool 本体——不用向 Apple 申请新证书。",
                            confirmTitle: "用它重签宿主",
                            confirmRole: .primary) {
                apply(pendingSameAsLocal)
                self.pendingSameAsLocal = nil
                Task { await resignSelf() }
            } onCancel: {
                self.pendingSameAsLocal = nil
            }
        } else if let pendingMismatch {
            SLConfirmDialog(title: "这张证书不是签 SLtool 的那张",
                            message: "它属于团队 \(pendingMismatch.teamID)，但没有出现在 SLtool 本体的签名里。\n\n内核只认「签宿主的那一张」，用它会继续在启动时被系统终止。",
                            confirmTitle: "仍然使用",
                            confirmRole: .destructive) {
                apply(pendingMismatch)
                self.pendingMismatch = nil
            } onCancel: {
                self.pendingMismatch = nil
            }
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

    // MARK: - 动作

    private func load(_ url: URL) {
        error = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            // 证书包 zip：解开后自动取 certificate.p12 + password.txt，
            // 不用先解压再手动选 p12、更不用猜密码（之前把 zip 当 p12 直接解析，必然失败且没反应）。
            if url.pathExtension.lowercased() == "zip" || data.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
                try loadBundle(data, name: url.lastPathComponent)
                return
            }
            pendingData = data
            pendingName = url.lastPathComponent
            password = ""
            showPasswordSheet = true
        } catch {
            withAnimation { self.error = "读取文件失败：\(error.localizedDescription)" }
        }
    }

    /// 解开 SLtool 导出的证书包，把里面的 p12 和密码喂给同一个导入流程。
    private func loadBundle(_ data: Data, name: String) throws {
        let fm = FileManager.default
        let work = AppPaths.work.appendingPathComponent("cert-bundle-in-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let zip = work.appendingPathComponent("bundle.zip")
        try data.write(to: zip)
        try fm.unzipItem(at: zip, to: work)

        // 新版包叫 certificate.p12 / password.txt，旧包可能叫 imported.p12
        let p12Name = ["certificate.p12", "imported.p12"].first {
            fm.fileExists(atPath: work.appendingPathComponent($0).path)
        }
        guard let p12Name else {
            throw SLToolError.message("这个 zip 里没有 certificate.p12，不是 SLtool 导出的证书包")
        }
        pendingData = try Data(contentsOf: work.appendingPathComponent(p12Name))
        pendingName = "\(name) / \(p12Name)"
        if let pass = try? String(contentsOf: work.appendingPathComponent("password.txt"), encoding: .utf8) {
            password = pass.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            password = ""
        }
        showPasswordSheet = true
    }

    private func performImport() {
        guard let data = pendingData else { return }
        do {
            let certificate = try ImportedCertificateStore.inspect(p12: data,
                                                                  password: password,
                                                                  expectedTeam: hostTeam)
            showPasswordSheet = false
            pendingData = nil
            password = ""

            if HostIdentity.matches(certificate) {
                apply(certificate)
            } else if let local = CertificateService.shared.stored(),
                      CertificateService.normalizedSerial(local.serial)
                          == CertificateService.normalizedSerial(certificate.serial) {
                // 用户导入的正是本机自己导出的那张：重复导入没意义，
                // 直接告诉他该做的是重签宿主，而不是再申请一张。
                pendingSameAsLocal = certificate
            } else {
                // 团队对得上、但证书不是签本体那张：内核照样不认，得让用户确认
                pendingMismatch = certificate
            }
        } catch {
            withAnimation { self.error = error.localizedDescription }
        }
    }

    private func apply(_ certificate: ImportedCertificate) {
        ImportedCertificateStore.save(certificate)
        imported = certificate
        error = nil
        // 这张证书如果是签宿主的那张，就把它钉住 —— 之后容器证书若被换成别的，
        // 会先要求重签自身，而不是悄悄拿新证书签 guest。
        if HostIdentity.matches(certificate) {
            SigningPinStore.pin(serial: certificate.serial, teamID: certificate.teamID)
        }
        refreshActiveIdentity()
        withAnimation { toast = "证书已导入" }
        LogStore.shared.info("导入容器签名证书 team=\(certificate.teamID) serial=\(certificate.serial.prefix(12))")

        // 换身份后旧签名全部作废，强制下次运行时重签
        ContainerSigner.invalidateAll()
        ContainerSigner.invalidateHostIdentityMatch()
    }

    private func cancelImport() {
        showPasswordSheet = false
        pendingData = nil
        password = ""
        error = nil
    }
}
