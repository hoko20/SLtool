import SwiftUI
import UniformTypeIdentifiers

/// 签名注入工具独立的证书与描述文件库：导入 P12（带密码）/ mobileprovision。
/// 视觉：青瓷单色风，突出到期状态与团队信息。
struct SICertificateView: View {
    @StateObject private var workspace = SIWorkspace.shared
    @State private var showP12Picker = false
    @State private var showProfilePicker = false
    @State private var pendingP12: URL?
    @State private var password = ""
    @State private var showPasswordSheet = false
    @State private var importing = false
    @State private var error: String?
    @State private var toast: String?
    @State private var deleteCert: SICertificate?
    @State private var deleteProfile: SIProfile?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                introCard
                certSection
                profileSection
                if let error {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SIPalette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 28)
        }
        .background(SIPalette.paper.ignoresSafeArea())
        .navigationTitle("证书与描述文件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .sheet(isPresented: $showP12Picker) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showP12Picker = false
                pendingP12 = url
                password = ""
                showPasswordSheet = true
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showProfilePicker) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showProfilePicker = false
                Task { await importProfile(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showPasswordSheet) {
            passwordSheet
                .presentationDetents([.height(310)])
                .presentationDragIndicator(.visible)
        }
        .overlay(alignment: .top) { toastView }
        .overlay { deleteOverlay }
    }

    private var introCard: some View {
        SICard {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(SIPalette.celadonSoft)
                    Image(systemName: "key.horizontal.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(SIPalette.celadonDeep)
                }
                .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text("独立的签名证书库")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(SIPalette.ink)
                    Text("主用导入的企业证书，绕开个人账号 3 台设备限制；不走 SLtool 账号登录。")
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 证书

    private var certSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SISection(title: "签名证书", subtitle: "\(workspace.index.certificates.count)")
                Spacer()
                addButton { showP12Picker = true }
            }

            if workspace.index.certificates.isEmpty {
                hintCard(icon: "key.fill",
                         title: "还没有证书",
                         text: "导入带私钥的 .p12（企业证书优先）。到期状态、团队 ID、序列号一目了然。")
            } else {
                ForEach(workspace.index.certificates) { cert in
                    certCard(cert)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { deleteCert = cert } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            }
        }
    }

    private func certCard(_ cert: SICertificate) -> some View {
        let status = expiryStatus(cert.expiry)
        return SICard {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    ZStack {
                        Circle().fill(status.tone.color.opacity(0.13))
                        Image(systemName: cert.isExpired ? "key.slash.fill" : "key.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(status.tone.color)
                    }
                    .frame(width: 30, height: 30)
                    Text(cert.subject)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SIPalette.ink)
                        .lineLimit(1)
                    Spacer()
                    SIBadge(text: status.label, tone: status.tone)
                }
                Divider().background(SIPalette.hairline)
                siInfoRow("团队 ID", cert.teamID)
                siInfoRow("序列号", String(cert.serial.prefix(20)))
                siInfoRow("到期", SICertificate.dateText(cert.expiry))
                siInfoRow("剩余", status.detail)
            }
        }
    }

    // MARK: - 描述文件

    private var profileSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SISection(title: "描述文件", subtitle: "\(workspace.index.profiles.count)")
                Spacer()
                addButton { showProfilePicker = true }
            }

            if workspace.index.profiles.isEmpty {
                hintCard(icon: "doc.badge.gearshape.fill",
                         title: "还没有描述文件",
                         text: "导入 .mobileprovision。企业 In-House 不绑定设备 UDID，适合批量安装；通配 App ID 可适配任意包名。")
            } else {
                ForEach(workspace.index.profiles) { profile in
                    profileCard(profile)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { deleteProfile = profile } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            }
        }
    }

    private func profileCard(_ profile: SIProfile) -> some View {
        let status = expiryStatus(profile.expiry)
        return SICard {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    ZStack {
                        Circle().fill(status.tone.color.opacity(0.13))
                        Image(systemName: "doc.badge.gearshape.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(status.tone.color)
                    }
                    .frame(width: 30, height: 30)
                    Text(profile.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SIPalette.ink)
                        .lineLimit(1)
                    Spacer()
                    SIBadge(text: status.label, tone: status.tone)
                }
                Divider().background(SIPalette.hairline)
                siInfoRow("Bundle ID", profile.bundleIdentifier, mono: true)
                siInfoRow("团队", profile.teamIdentifier)
                siInfoRow("到期", SICertificate.dateText(profile.expiry))
                siInfoRow("剩余", status.detail)
                siInfoRow("设备数", profile.deviceCount == 0 ? "不限制（In-House）" : "\(profile.deviceCount)")
                if profile.isWildcard {
                    SIBadge(text: "通配 App ID", tone: .celadon)
                }
            }
        }
    }

    private func addButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 19))
                .foregroundStyle(SIPalette.celadon)
        }
        .buttonStyle(.plain)
    }

    private func hintCard(icon: String, title: String, text: String) -> some View {
        SICard(padding: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(SIPalette.celadon)
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(SIPalette.ink)
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SIPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func siInfoRow(_ title: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(SIPalette.secondary)
                .frame(width: 58, alignment: .leading)
            Text(value)
                .font(.system(size: 11.5, design: mono ? .monospaced : .default))
                .foregroundStyle(SIPalette.ink)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 到期状态

    private func expiryStatus(_ expiry: Date) -> (label: String, detail: String, tone: SIPalette.Tone) {
        let days = Calendar.current.dateComponents([.day], from: Date(), to: expiry).day ?? 0
        if days < 0 {
            return ("已过期", "过期 \(abs(days)) 天", .danger)
        }
        if days <= 30 {
            return ("即将过期", "剩 \(days) 天", .warning)
        }
        return ("有效", "剩 \(days) 天", .success)
    }

    // MARK: - 密码输入

    private var passwordSheet: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("输入 .p12 密码")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Text(pendingP12?.lastPathComponent ?? "")
                .font(.system(size: 11.5))
                .foregroundStyle(SIPalette.secondary)
                .lineLimit(1).truncationMode(.middle)
            SecureField("密码（没有就留空）", text: $password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 14))
                .padding(.horizontal, 12).padding(.vertical, 11)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            if let error {
                Text(error).font(.system(size: 11.5)).foregroundStyle(SIPalette.danger)
            }
            HStack(spacing: 10) {
                Button {
                    showPasswordSheet = false; pendingP12 = nil; error = nil
                } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(SIPalette.ink)
                }
                .buttonStyle(.plain)
                Button {
                    guard let url = pendingP12 else { return }
                    showPasswordSheet = false
                    Task { await importP12(url, password: password) }
                } label: {
                    Text(importing ? "导入中…" : "导入")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(importing)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SIPalette.card)
    }

    @ViewBuilder
    private var deleteOverlay: some View {
        if let cert = deleteCert {
            SLConfirmDialog(title: "删除证书？",
                            message: "会删除证书文件，并从所有项目的证书选择里移除。已签名的 IPA 不受影响。",
                            confirmTitle: "删除", confirmRole: .destructive) {
                workspace.deleteCertificate(id: cert.id)
                deleteCert = nil
                withAnimation { toast = "已删除证书" }
            } onCancel: { deleteCert = nil }
        } else if let profile = deleteProfile {
            SLConfirmDialog(title: "删除描述文件？",
                            message: "会删除 \(profile.name)。已签名的 IPA 不受影响。",
                            confirmTitle: "删除", confirmRole: .destructive) {
                workspace.deleteProfile(id: profile.id)
                deleteProfile = nil
                withAnimation { toast = "已删除描述文件" }
            } onCancel: { deleteProfile = nil }
        }
    }

    private var toastView: some View {
        Group {
            if let toast {
                SLToast(text: toast, style: .success)
                    .padding(.horizontal, 16).padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation { self.toast = nil }
                    }
            }
        }
    }

    private func importP12(_ url: URL, password: String) async {
        importing = true; error = nil
        defer { importing = false }
        do {
            let cert = try await workspace.importCertificate(from: url, password: password)
            pendingP12 = nil
            withAnimation { toast = "已导入证书 \(cert.teamID)" }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func importProfile(_ url: URL) async {
        error = nil
        do {
            let profile = try await workspace.importProfile(from: url)
            withAnimation { toast = "已导入 \(profile.name)" }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
