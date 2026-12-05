import SwiftUI

/// 多 Apple ID 保险库：每个 ID 的账号、团队、令牌、Anisette、p12 独立保存，
/// 切换即激活，不需要重新走登录和双重验证。
struct AccountVaultView: View {
    @EnvironmentObject private var model: AppModel
    @State private var busyID: String?
    @State private var confirmDelete: AccountVaultEntry?
    @State private var error: String?
    /// 添加另一个 Apple ID：登录成功后自动入保险库，当前账号先存好再切
    @State private var showSignIn = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                intro
                entries
                note
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("多账号保险库")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.refreshVault() }
        // 不用原生 confirmationDialog：iOS 26 会把它锚到视图边缘，离点按位置太远。
        .fullScreenCover(item: $confirmDelete) { entry in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { confirmDelete = nil }
                SLConfirmDialog(title: "删除 \(entry.appleID)？",
                                message: "只删除本机保险库里的这一份凭据，不会影响 Apple ID 本身，也不会卸载应用。",
                                confirmTitle: "删除",
                                confirmRole: .destructive) {
                    confirmDelete = nil
                    Task { await model.deleteVaultEntry(entry) }
                } onCancel: {
                    confirmDelete = nil
                }
            }
            .presentationBackground(.clear)
        }
        .alert("操作失败", isPresented: Binding(get: { error != nil },
                                                set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .sheet(isPresented: $showSignIn) {
            SignInView()
                .environmentObject(model)
        }
    }

    private var intro: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 8) {
                Label("切换账号不再重新登录", systemImage: "key.viewfinder")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                Text("登录成功后会自动把当前账号存进保险库。切到另一个 Apple ID 时，会话、团队、Anisette 和那张 p12 一起换掉，不会出现「账号换了但证书还是旧的」。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button {
                        showSignIn = true
                    } label: {
                        Label("添加 Apple ID", systemImage: "person.badge.plus")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        model.saveCurrentToVault()
                    } label: {
                        Label("保存当前", systemImage: "square.and.arrow.down.on.square")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!model.signedIn)
                }
            }
        }
    }

    @ViewBuilder
    private var entries: some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "已保存的账号 \(model.vaultEntries.count)")
            if model.vaultEntries.isEmpty {
                SLCard {
                    Text("还没有保存任何账号。登录一次 Apple ID 后会自动出现在这里。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(model.vaultEntries) { entry in
                    row(entry)
                }
            }
        }
    }

    private func row(_ entry: AccountVaultEntry) -> some View {
        let active = model.account?.account.appleID.lowercased() == entry.appleID.lowercased()
        return SLCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: active ? "checkmark.seal.fill" : "person.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(active ? SLTheme.success : SLTheme.accent)
                    Text(entry.appleID)
                        .font(.system(size: 13, weight: .semibold))
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    if active {
                        Text("当前")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SLTheme.success)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(SLTheme.success.opacity(0.12), in: Capsule())
                    }
                }

                infoLine("团队", "\(entry.teamName)（\(entry.teamID)）")
                infoLine("会话", entry.sessionExpiryText)
                infoLine("证书", entry.certificateText)
                infoLine("密码", entry.password?.isEmpty == false ? "已保存（用于自动续期）" : "未保存")

                HStack(spacing: 10) {
                    Button {
                        Task { await switchTo(entry) }
                    } label: {
                        if busyID == entry.id {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(active ? "重新激活" : "切换到这个账号",
                                  systemImage: "arrow.left.arrow.right")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(SLTheme.accent)
                    .controlSize(.small)
                    .disabled(busyID != nil)

                    Button(role: .destructive) {
                        confirmDelete = entry
                    } label: {
                        Text("删除")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(active || busyID != nil)
                }
            }
        }
    }

    private var note: some View {
        Text("凭据保存在 iOS 钥匙串（首次解锁后可访问），不参与 iCloud 同步。每份凭据都包含 p12 私钥，等同于账号临时钥匙，不要导出给他人。添加账号时会把当前账号先存好再切换；退出登录只清当前账号，保险库和其它账号、配对文件都会保留。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 2)
    }

    private func infoLine(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .leading)
            Text(value)
                .font(.system(size: 11.5))
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func switchTo(_ entry: AccountVaultEntry) async {
        busyID = entry.id
        defer { busyID = nil }
        if let message = await model.activateVaultEntry(entry) {
            error = message
        }
    }
}
