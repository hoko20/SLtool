import SwiftUI
import UniformTypeIdentifiers

/// 工具独立的证书与描述文件库：导入 P12（带密码）/ mobileprovision，展示团队/序列号/到期。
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
            VStack(alignment: .leading, spacing: 18) {
                certSection
                profileSection
                if let error {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SLTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
        }
        .background(SLTheme.background)
        .navigationTitle("证书与描述文件")
        .navigationBarTitleDisplayMode(.inline)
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
                .presentationDetents([.height(300)])
                .presentationDragIndicator(.visible)
        }
        .overlay(alignment: .top) { toastView }
        .overlay { deleteOverlay }
    }

    // MARK: - 证书

    private var certSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SLSectionTitle(text: "签名证书（\(workspace.index.certificates.count)）")
                Spacer()
                Button {
                    showP12Picker = true
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(SLTheme.accent)
                }
            }

            if workspace.index.certificates.isEmpty {
                hintCard(icon: "key.fill",
                         title: "还没有证书",
                         text: "导入带私钥的 .p12（企业证书优先）。工具用它签名，不走 SLtool 账号登录，也不占个人账号的证书名额。")
            } else {
                ForEach(workspace.index.certificates) { cert in
                    certCard(cert)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteCert = cert
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            }
        }
    }

    private func certCard(_ cert: SICertificate) -> some View {
        SLCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: cert.isExpired ? "key.slash.fill" : "key.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(cert.isExpired ? SLTheme.danger : SLTheme.warning)
                    Text(cert.subject)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    SLBadge(text: cert.isExpired ? "已过期" : "有效",
                            color: cert.isExpired ? SLTheme.danger : SLTheme.success)
                }
                infoRow("团队 ID", cert.teamID)
                infoRow("序列号", String(cert.serial.prefix(16)))
                infoRow("到期", SICertificate.dateText(cert.expiry))
                infoRow("名称", cert.name)
            }
        }
    }

    // MARK: - 描述文件

    private var profileSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SLSectionTitle(text: "描述文件（\(workspace.index.profiles.count)）")
                Spacer()
                Button {
                    showProfilePicker = true
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(SLTheme.accent)
                }
            }

            if workspace.index.profiles.isEmpty {
                hintCard(icon: "doc.badge.gearshape.fill",
                         title: "还没有描述文件",
                         text: "导入 .mobileprovision。企业 In-House 描述文件不绑定设备 UDID，适合批量安装。")
            } else {
                ForEach(workspace.index.profiles) { profile in
                    profileCard(profile)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteProfile = profile
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            }
        }
    }

    private func profileCard(_ profile: SIProfile) -> some View {
        SLCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "doc.badge.gearshape.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(SLTheme.accent)
                    Text(profile.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    SLBadge(text: profile.isExpired ? "已过期" : "有效",
                            color: profile.isExpired ? SLTheme.danger : SLTheme.success)
                }
                infoRow("Bundle ID", profile.bundleIdentifier, mono: true)
                infoRow("团队", profile.teamIdentifier)
                infoRow("到期", SICertificate.dateText(profile.expiry))
                infoRow("设备数", profile.deviceCount == 0 ? "不限制（In-House）" : "\(profile.deviceCount)")
                if profile.isWildcard {
                    SLBadge(text: "通配", color: SLTheme.accent)
                }
            }
        }
    }

    private func hintCard(icon: String, title: String, text: String) -> some View {
        SLCard {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(SLTheme.accent)
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func infoRow(_ title: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            Text(value)
                .font(.system(size: 11.5, design: mono ? .monospaced : .default))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 密码输入

    private var passwordSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("输入 .p12 密码")
                .font(.system(size: 16, weight: .semibold))
            Text(pendingP12?.lastPathComponent ?? "")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            SecureField("密码（没有就留空）", text: $password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 14))
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            if let error {
                Text(error).font(.system(size: 11.5)).foregroundStyle(SLTheme.danger)
            }
            HStack(spacing: 10) {
                Button {
                    showPasswordSheet = false
                    pendingP12 = nil
                    error = nil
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
                    guard let url = pendingP12 else { return }
                    showPasswordSheet = false
                    Task { await importP12(url, password: password) }
                } label: {
                    Text(importing ? "导入中…" : "导入")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(importing)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SLTheme.card)
    }

    // MARK: - 删除确认 / toast

    @ViewBuilder
    private var deleteOverlay: some View {
        if let cert = deleteCert {
            SLConfirmDialog(title: "删除证书？",
                            message: "会删除证书文件，并从所有项目的证书选择里移除。已签名的 IPA 不受影响。",
                            confirmTitle: "删除",
                            confirmRole: .destructive) {
                workspace.deleteCertificate(id: cert.id)
                deleteCert = nil
                withAnimation { toast = "已删除证书" }
            } onCancel: { deleteCert = nil }
        } else if let profile = deleteProfile {
            SLConfirmDialog(title: "删除描述文件？",
                            message: "会删除 \(profile.name)。已签名的 IPA 不受影响。",
                            confirmTitle: "删除",
                            confirmRole: .destructive) {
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

    // MARK: - 动作

    private func importP12(_ url: URL, password: String) async {
        importing = true
        error = nil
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
