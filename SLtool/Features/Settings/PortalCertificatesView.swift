import SwiftUI
import SideSign

/// Apple 开发者门户里的证书列表：查看 + 手动撤销。
///
/// 免费账号只有 2 张 iOS 开发证书名额。名额满时以前只能让用户跳去
/// developer.apple.com 手动删，这里直接读门户列表并撤销，省掉跳出 App。
/// 撤销本机正在用的那张时，CertificateService 会同步清掉本地缓存/Keychain 备份，
/// 下次续签自动申请新证书。
struct PortalCertificatesView: View {
    @EnvironmentObject private var model: AppModel

    @State private var certificates: [X509Certificate] = []
    @State private var loading = false
    @State private var error: String?
    @State private var toast: String?
    @State private var pendingRevoke: X509Certificate?

    private var team: Team? { model.account?.team }
    private var session: Session? { model.account?.session }
    private var isFree: Bool { team?.type == .free }

    private var revokeBinding: Binding<Bool> {
        Binding(get: { pendingRevoke != nil },
                set: { if !$0 { pendingRevoke = nil } })
    }

    var body: some View {
        List {
            Section {
                if let team {
                    infoRow("团队", team.name)
                    infoRow("团队 ID", team.identifier)
                    infoRow("账号类型", isFree ? "免费 · 2 张开发证书名额" : "付费")
                    infoRow("门户证书", "\(certificates.count) 张")
                } else {
                    Text("还没有登录 Apple ID。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Text(isFree
                     ? "免费账号最多同时持有 2 张 iOS 开发证书。名额满、无法新建时，在这里撤销一张不再使用的即可。撤销不可恢复；如果撤的是本机正在用的证书，下次续签会自动申请新证书。"
                     : "撤销不可恢复。撤掉本机正在用的证书后，下次续签会自动申请一张新的。已有应用不受影响。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("当前团队")
            }

            Section {
                if loading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在读取 Apple 开发者门户…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                } else if certificates.isEmpty {
                    Text(error == nil
                         ? "这个团队还没有开发证书，安装应用时会自动申请。"
                         : "读取失败：\(error ?? "")。点右上角刷新重试。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(certificates) { cert in
                        certificateRow(cert)
                    }
                }
            } header: {
                Text("证书列表")
            } footer: {
                Text("序列号与设备名来自 Apple 门户，删掉后无法恢复。")
            }

            if let error, !certificates.isEmpty {
                Section {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SLTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text("提示")
                }
            }
        }
        .navigationTitle("门户证书")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await load() }
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .disabled(loading || team == nil)
            }
        }
        .task { await load() }
        .alert("撤销证书", isPresented: revokeBinding) {
            Button("取消", role: .cancel) { pendingRevoke = nil }
            Button("撤销", role: .destructive) {
                if let cert = pendingRevoke {
                    Task { await revoke(cert) }
                }
            }
        } message: {
            if let cert = pendingRevoke {
                Text(CertificateService.shared.isCurrent(cert)
                     ? "「\(cert.name)」是本机当前在用的证书。撤销后本机证书记录会被清除，下次续签会自动申请新证书。此操作不可恢复。"
                     : "确定撤销「\(cert.name)」？此操作在 Apple 开发者门户执行，不可恢复。")
            }
        }
        .overlay(alignment: .top) { toastView }
    }

    private func certificateRow(_ cert: X509Certificate) -> some View {
        let current = CertificateService.shared.isCurrent(cert)
        let ours = (cert.machineName ?? "").localizedCaseInsensitiveContains("SLtool")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: current ? "checkmark.seal.fill" : "seal")
                    .font(.system(size: 13))
                    .foregroundStyle(current ? SLTheme.success : Color.secondary)
                Text(cert.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 2)
                if current { tag("在用", color: SLTheme.success) }
                if ours { tag("SLtool", color: SLTheme.accent) }
            }
            infoRow("序列号", cert.serialNumberHex)
            if let machine = cert.machineName, !machine.isEmpty {
                infoRow("设备", machine)
            }
            infoRow("类型", cert.certificateTypeName ?? cert.certificateType ?? "-")
            infoRow("到期", Self.dateText(cert.expiryDate))
            HStack {
                Button(role: .destructive) {
                    pendingRevoke = cert
                } label: {
                    Label("撤销这张证书", systemImage: "trash")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 5)
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Text(toast)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.72), in: Capsule())
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: toast) {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    withAnimation(.easeInOut(duration: 0.2)) { self.toast = nil }
                }
        }
    }

    private func load() async {
        guard let team, let session else {
            error = "请先登录 Apple ID"
            return
        }
        loading = true
        error = nil
        defer { loading = false }
        do {
            certificates = try await CertificateService.shared.listCertificates(team: team, session: session)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func revoke(_ cert: X509Certificate) async {
        guard let team, let session else { return }
        pendingRevoke = nil
        loading = true
        defer { loading = false }
        do {
            _ = try await CertificateService.shared.revoke(certificate: cert, team: team, session: session)
            toast = "已撤销 \(cert.name)"
            await load()
        } catch {
            self.error = "撤销失败：\(error.localizedDescription)"
        }
    }

    private static func dateText(_ date: Date) -> String {
        guard date > .distantPast else { return "-" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }
}
