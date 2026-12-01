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
    @State private var pendingMismatch: ImportedCertificate?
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
                explainCard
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
            DocumentPicker(types: [.data], asCopy: true) { url in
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
                                : "不在宿主签名中")
                    }
                }

                Text(activeMatched
                     ? "容器应用与宿主处于同一签名身份。若运行仍然闪退，说明问题不在证书，去看 APP 页那张失败报告。"
                     : "内核只认「签宿主的那一张」。点下面的「用自建证书重签并重装 SLtool」，装完重启，宿主就会换成 SLtool 自己的证书，容器应用随之同身份，不需要任何安装器。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                SLSectionTitle(text: "本机开发证书")

                if let record = CertificateService.shared.stored() {
                    VStack(alignment: .leading, spacing: 6) {
                        infoRow("团队", record.teamID)
                        infoRow("序列号", String(record.serial.prefix(16)))
                        infoRow("有效期至", Self.dateText(record.expiry))
                    }
                } else {
                    Text("还没有自建证书。登录 Apple ID 后可以创建一张，安装应用时也会自动申请。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await createCertificate() }
                    } label: {
                        Text(exportingBundle ? "处理中…" :
                             (CertificateService.shared.stored() == nil ? "创建证书" : "重新创建证书"))
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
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
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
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

    private func createCertificate() async {
        guard let account = model.account else { return }
        error = nil
        exportingBundle = true
        defer { exportingBundle = false }
        do {
            _ = try await CertificateService.shared.ensure(team: account.team,
                                                           session: account.session,
                                                           forceNew: true)
            withAnimation { toast = "证书已创建" }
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
            withAnimation { toast = "证书包已导出，可在「文件」中找到" }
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
                SideStore 之所以永远不需要你导入证书，是因为它用自己那张证书签自己，\
                并且在描述文件到期之前自己把自己续一遍。打开这一项后 SLtool 走同一条路：\
                身份不一致就先对齐一次，之后到期前自动重签并覆盖安装，\
                宿主与容器应用始终是同一张证书。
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
                SLSectionTitle(text: "手动导入 .p12")

                if let imported {
                    VStack(alignment: .leading, spacing: 6) {
                        infoRow("名称", imported.subject)
                        infoRow("团队", imported.teamID)
                        infoRow("序列号", String(imported.serial.prefix(16)))
                        infoRow("有效期至", imported.expiryText)
                    }
                } else {
                    Text("如果你手里有「签 SLtool 本体那张证书」的 .p12，也可以直接导进来。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    showPicker = true
                } label: {
                    Text(imported == nil ? "选择 .p12 文件" : "更换 .p12")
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

    private var explainCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                SLSectionTitle(text: "为什么这么麻烦")

                bullet("1", "代码签名是写在二进制里的：Mach-O → LC_CODE_SIGNATURE → CMS 里装着签名者证书链。宿主是什么身份，在安装那一刻就定了。")
                bullet("2", "App 改不了自己：bundle 只读、代码页正在执行，改签名块内核立刻杀进程。所以「刷新证书」换不掉本体签名，只有「重签 + 覆盖安装」才行。")
                bullet("3", "内核只比一张：镜像 CMS 的叶子证书 == 宿主被信任的那张。团队 ID 相同、key 不同的证书一样会被拒。")
                bullet("4", "证书和私钥只保存在本机，不会上传到任何地方。")
            }
        }
    }

    private func bullet(_ index: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(index)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(SLTheme.accent)
                .frame(width: 16, height: 16)
                .background(SLTheme.accent.opacity(0.14), in: Circle())
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
        if confirmRemove {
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
            pendingData = data
            pendingName = url.lastPathComponent
            password = ""
            showPasswordSheet = true
        } catch {
            withAnimation { self.error = "读取文件失败：\(error.localizedDescription)" }
        }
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
