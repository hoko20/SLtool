import SwiftUI
import UniformTypeIdentifiers

/// 容器签名证书：把「安装 SLtool 时用的那张 p12」导进来。
///
/// 这是目前唯一能和 LiveContainer 对齐的路径：
///   宿主（SLtool 本体）用证书 A 签名 → guest 也用证书 A 签 → 内核认为同一身份 → dlopen 放行。
/// 用 SLtool 自己申请的证书 B 签 guest，身份不一致，内核会在 dlopen 里直接 kill 进程。
struct ContainerCertificateView: View {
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
    /// 本机可用的安装器（SideStore / AltStore），决定要不要显示「一键导入」
    @State private var installer: StoreCertificateImport.Installer?
    /// 已经把用户送去安装器，等他点「导出」后回传
    @State private var waitingInstaller: StoreCertificateImport.Installer?
    /// 正在用自建证书重签并覆盖安装 SLtool 本体
    @State private var resigningSelf = false
    @State private var selfResignMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                statusCard
                importedCard
                // 已经对齐时不必再引导重装，避免用户白白重装一次
                if !activeMatched { selfResignCard }
                explainCard
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("容器签名证书")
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
            installer = StoreCertificateImport.preferredInstaller
            refreshActiveIdentity()
        }
        .onReceive(NotificationCenter.default.publisher(for: StoreCertificateImport.didImportNotification)) { _ in
            // 安装器把证书交回来了（RootView 已经解析并落盘），这里只刷新界面
            waitingInstaller = nil
            imported = ImportedCertificateStore.load()
            hostTeam = HostIdentity.teamID
            error = nil
            refreshActiveIdentity()
            withAnimation { toast = "证书已导入" }
        }
        .task(id: waitingInstaller) {
            // 用户可能在安装器里点了取消：20 秒后收回「等待中」提示，允许重试
            guard waitingInstaller != nil else { return }
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if waitingInstaller != nil { waitingInstaller = nil }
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
                     ? "容器应用与宿主处于同一签名身份，内核不会再在 dlopen 阶段终止进程。"
                     : "内核比的是签名里那张证书本身，团队 ID 相同也不算一致。没对齐时点「运行」会被系统直接终止——点下面的「从 \(installer?.name ?? "SideStore") 导入当前证书」，把安装 SLtool 时用的那张取过来即可。")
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

    // MARK: - 已导入证书

    private var importedCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                SLSectionTitle(text: "导入证书")

                if let imported {
                    VStack(alignment: .leading, spacing: 6) {
                        infoRow("名称", imported.subject)
                        infoRow("团队", imported.teamID)
                        infoRow("序列号", String(imported.serial.prefix(16)))
                        infoRow("有效期至", imported.expiryText)
                    }
                } else {
                    Text("还没有导入。安装器里就有这张证书，直接取过来即可。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // 首选路径：让安装器把当前证书交回来（和 LiveContainer 的
                // 「Import Certificate from SideStore」完全同一套机制）
                if let installer = installer {
                    Button {
                        waitingInstaller = StoreCertificateImport.request(from: installer) ? installer : nil
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text(imported == nil
                                 ? "从 \(installer.name) 导入当前证书"
                                 : "从 \(installer.name) 重新导入")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    if let waitingInstaller {
                        Text("已切到 \(waitingInstaller.name)。在它的弹窗里点「导出」，证书会自动带回 SLtool。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SLTheme.accent)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("这台设备上没有检测到 SideStore / AltStore，只能手动选择 .p12 文件。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    showPicker = true
                } label: {
                    Text(imported == nil ? "改为选择 .p12 文件" : "选择 .p12 文件替换")
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)

                if let imported {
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

                if let error {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SLTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var selfResignCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 12) {
                SLSectionTitle(text: "另一种做法：改用 SLtool 自建证书")

                Text("「刷新证书」只是让 SLtool 自己去开发者后台领一张新证书，**它不会改动已经装在设备上的这个 App** —— SLtool 本体的签名仍然是安装器当初签的那一张。所以光刷新，宿主和 guest 还是对不上。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("要让两边一致，只有一条路：把 SLtool 本体用自建证书重签、覆盖安装一次。装完重新打开 SLtool，它和容器应用就都是同一张自建证书了，不再需要 SideStore 的证书。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let record = CertificateService.shared.stored() {
                    infoRow("自建证书团队", record.teamID)
                }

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
                    .background(SLTheme.accent.opacity(resigningSelf ? 0.5 : 1),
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

                Text("注意：重装之后不要再让 SideStore「刷新」SLtool，否则签名会被换回 SideStore 那张，容器应用又要重新对齐一次。")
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
            try await model.refreshSelf()
            selfResignMessage = "已重签并覆盖安装。请完全退出后重新打开 SLtool，新的签名才会生效；之后再运行容器应用即可。"
            ContainerSigner.invalidateHostIdentityMatch()
            ContainerSigner.invalidateAll()
        } catch {
            self.error = "重签失败：\(error.localizedDescription)"
        }
    }

    private var explainCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                SLSectionTitle(text: "证书从哪来")

                bullet("1", "装 SLtool 的那个安装器（SideStore / AltStore）里，一直存着当时签名用的证书。点「从 \(installer?.name ?? "SideStore") 导入当前证书」，它会弹一个导出确认，点「导出」就自动传回来 —— 不用找文件、不用输密码。")
                bullet("2", "这和 LiveContainer 设置页里的「Import Certificate from SideStore」是同一套机制：它也是让自己的安装器把证书交回来，再用这张证书给容器应用重签。")
                bullet("3", "内核只认「签宿主的那一张」：团队 ID 相同、换了一把 key 一样会被拒。导错证书时本页会直接标成「身份未对齐」。")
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
                            message: "它属于团队 \(pendingMismatch.teamID)，但没有出现在 SLtool 本体的签名里。\n\n内核只认「签宿主的那一张」，用它会继续在启动时被系统终止。如果安装器里换过证书，先用安装器刷新一次 SLtool（重新签名），再回来导入。",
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
