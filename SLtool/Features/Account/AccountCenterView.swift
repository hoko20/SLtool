import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// 账号与授权：把原来的「账号授权文件」和「多账号保险库」合并成一个入口。
///
/// 两者本来就是同一件事的两层：
///   · 保险库：每个 Apple ID 一份完整凭据，存在钥匙串里，用于切换账号；
///   · 授权文件：当前账号的一份明文 JSON，存在 Documents 里，用于重装后恢复。
/// 以前分成两个并列入口，用户要自己判断「想换号该点哪个」「保存和导出有什么区别」。
/// 现在按使用顺序排成三块：当前账号 → 已保存账号 → 授权文件（导入 / 导出 / 备份）。
struct AccountCenterView: View {
    @EnvironmentObject private var model: AppModel

    @State private var showSignIn = false
    @State private var showImporter = false
    @State private var showArchiveContent = false
    @State private var showPlain = false
    @State private var copied = false
    @State private var error: String?
    @State private var shareURL: URL?
    @State private var busyVaultID: String?
    @State private var pending: PendingAction?

    /// 删除 / 清除这类不可逆操作统一走确认弹窗
    private enum PendingAction: Identifiable {
        case signOut
        case clearPassword(String)
        case deleteArchive
        case deleteVault(AccountVaultEntry)

        var id: String {
            switch self {
            case .signOut: return "signOut"
            case .clearPassword: return "clearPassword"
            case .deleteArchive: return "deleteArchive"
            case .deleteVault(let entry): return "deleteVault-\(entry.id)"
            }
        }

        var title: String {
            switch self {
            case .signOut: return "退出当前 Apple ID？"
            case .clearPassword: return "清除本机保存的密码？"
            case .deleteArchive: return "删除授权文件？"
            case .deleteVault(let entry): return "删除 \(entry.appleID)？"
            }
        }

        var message: String {
            switch self {
            case .signOut:
                return "已安装的应用仍然保留，但需要重新登录才能刷新。授权文件和保险库里的账号都不会删除。"
            case .clearPassword:
                return "清除后无法自动续期，登录过期时需要手动重新登录。不会退出当前登录，也不影响保险库里的账号。"
            case .deleteArchive:
                return "会移除本机所有账号的明文登录态备份（每个 Apple ID 各一份），重装后不再自动恢复登录。不会退出当前会话，也不会删除保险库里的凭据，之后可以重新导出。"
            case .deleteVault:
                return "只删除本机保险库里的这一份凭据，不会影响 Apple ID 本身，也不会卸载应用。"
            }
        }

        var confirmTitle: String {
            switch self {
            case .signOut: return "退出"
            case .clearPassword: return "清除"
            case .deleteArchive: return "删除"
            case .deleteVault: return "删除"
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                currentBlock
                vaultBlock
                archiveBlock
                note
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("账号与授权")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            model.refreshVault()
            shareURL = model.archiveFileURL()
        }
        // 在这个页面里登录成功 / 切换账号后，导出项要立刻变成可用
        .onChange(of: model.account?.account.appleID) { _, _ in
            shareURL = model.archiveFileURL()
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.json, .data],
                      allowsMultipleSelection: false) { result in
            Task { await importFile(result) }
        }
        .sheet(isPresented: $showSignIn) {
            SignInView()
                .environmentObject(model)
        }
        .overlay {
            if let action = pending {
                SLConfirmDialog(title: action.title,
                                message: action.message,
                                confirmTitle: action.confirmTitle,
                                confirmRole: .destructive) {
                    perform(action)
                    pending = nil
                } onCancel: {
                    pending = nil
                }
            }
        }
        .alert("操作失败", isPresented: Binding(get: { error != nil },
                                                set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    // MARK: - 当前账号

    @ViewBuilder
    private var currentBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "当前账号")

            if let account = model.account {
                SLCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: "person.fill")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(SLTheme.accent)
                                .frame(width: 32, height: 32)
                                .background(SLTheme.accent.opacity(0.12),
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.displayName)
                                    .font(.system(size: 14, weight: .semibold))
                                Text(account.account.appleID)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }

                            Spacer(minLength: 6)

                            SLBadge(text: model.sessionCheck.text, color: sessionColor)
                        }

                        Divider()

                        Menu {
                            ForEach(account.teams, id: \.identifier) { team in
                                Button {
                                    model.switchTeam(team)
                                } label: {
                                    if team.identifier == account.team.identifier {
                                        Label(team.name, systemImage: "checkmark")
                                    } else {
                                        Text(team.name)
                                    }
                                }
                            }
                        } label: {
                            SLRow(icon: "person.2.fill",
                                  title: "开发团队",
                                  subtitle: account.team.type == .free ? "免费账号 · 7 天有效期" : "付费账号",
                                  value: account.team.name)
                        }

                        Divider()

                        Button {
                            Task { await model.verifySession() }
                        } label: {
                            SLRow(icon: "checkmark.shield",
                                  title: model.sessionCheck == .checking ? "正在校验…" : "校验授权是否有效",
                                  subtitle: "会真的问一次 Apple，确认令牌还能用",
                                  showsChevron: false)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.sessionCheck == .checking)

                        Divider()

                        // 自动续期依赖钥匙串里那份密码，状态和清除入口放在当前账号里
                        if CredentialVault.hasSavedCredential(for: account.account.appleID) {
                            HStack(spacing: 12) {
                                SLRow(icon: "key.slash",
                                      tint: SLTheme.accent,
                                      title: "自动续期密码",
                                      subtitle: "已保存，令牌过期会自动续期",
                                      showsChevron: false)
                                Button("清除") {
                                    pending = .clearPassword(account.account.appleID)
                                }
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(SLTheme.accentDeep)
                                .buttonStyle(.plain)
                            }
                        } else {
                            SLRow(icon: "key.slash",
                                  tint: Color.secondary,
                                  title: "自动续期密码",
                                  subtitle: "未保存，令牌过期时需要重新登录一次",
                                  showsChevron: false)
                        }

                        Divider()

                        // 退出登录收进账号中心：设置页只保留一张账号卡片，不再平铺这个按钮
                        Button {
                            pending = .signOut
                        } label: {
                            SLRow(icon: "rectangle.portrait.and.arrow.right",
                                  tint: SLTheme.danger,
                                  title: "退出登录",
                                  subtitle: "应用会保留，重新登录即可继续刷新",
                                  showsChevron: false)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                SLCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("当前未登录")
                            .font(.system(size: 13, weight: .semibold))
                        Text("登录后才能刷新应用；如果之前保存过账号，也可以在下面直接切换回来。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            showSignIn = true
                        } label: {
                            Label("登录 Apple ID", systemImage: "person.crop.circle.badge.plus")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - 已保存账号

    private var vaultBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SLSectionTitle(text: "已保存账号 \(model.vaultEntries.count)")
                Spacer()
                Button {
                    showSignIn = true
                } label: {
                    Label("添加", systemImage: "plus")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(SLTheme.accent)
            }

            if model.vaultEntries.isEmpty {
                SLCard {
                    Text("还没有保存任何账号。登录一次 Apple ID 后会自动出现在这里，之后切换不再需要重新登录。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ForEach(model.vaultEntries) { entry in
                    vaultRow(entry)
                }
            }
        }
    }

    private func vaultRow(_ entry: AccountVaultEntry) -> some View {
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
                        SLBadge(text: "当前", color: SLTheme.success)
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
                        if busyVaultID == entry.id {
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
                    .disabled(busyVaultID != nil)

                    Button(role: .destructive) {
                        pending = .deleteVault(entry)
                    } label: {
                        Text("删除")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(active || busyVaultID != nil)
                }
            }
        }
    }

    // MARK: - 授权文件

    private var archiveBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "授权文件")

            SLCard {
                VStack(spacing: 0) {
                    if let shareURL {
                        ShareLink(item: shareURL,
                                  preview: SharePreview("SLtool 账号授权",
                                                        image: Image(systemName: "key.fill"))) {
                            SLRow(icon: "square.and.arrow.up",
                                  title: "导出授权文件",
                                  subtitle: "保存到「文件」或发送到其他设备")
                        }
                        .buttonStyle(.plain)
                    } else {
                        SLRow(icon: "square.and.arrow.up",
                              tint: Color.secondary,
                              title: "导出授权文件",
                              subtitle: "登录后可导出",
                              showsChevron: false)
                    }

                    Divider().padding(.leading, 42)

                    Button {
                        showImporter = true
                    } label: {
                        SLRow(icon: "square.and.arrow.down",
                              title: "导入授权文件",
                              subtitle: "重装后导入已有 JSON，免二次登录")
                    }
                    .buttonStyle(.plain)

                    Divider().padding(.leading, 42)

                    Button {
                        showArchiveContent.toggle()
                    } label: {
                        SLRow(icon: "doc.text.magnifyingglass",
                              title: showArchiveContent ? "收起授权内容" : "查看授权内容",
                              subtitle: "默认脱敏，可切换显示明文")
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.signedIn)

                    Divider().padding(.leading, 42)

                    Button {
                        UIPasteboard.general.string = model.archiveJSON(masked: false)
                        copied = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_600_000_000)
                            copied = false
                        }
                    } label: {
                        SLRow(icon: "doc.on.doc",
                              title: copied ? "已复制" : "复制 JSON",
                              subtitle: "粘贴到备忘录等，便于长期保存",
                              showsChevron: false)
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.signedIn)

                    if AccountArchiveStore.existsInDocuments {
                        Divider().padding(.leading, 42)

                        Button {
                            pending = .deleteArchive
                        } label: {
                            SLRow(icon: "trash",
                                  tint: SLTheme.danger,
                                  title: "删除本机授权文件",
                                  subtitle: "清除所有账号的明文备份（每个 Apple ID 各一份）",
                                  showsChevron: false)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if showArchiveContent {
                archivePreview
            }
        }
    }

    private var archivePreview: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("授权内容")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(showPlain ? "隐藏令牌" : "显示明文") {
                    showPlain.toggle()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SLTheme.accent)
                .disabled(!model.signedIn)
            }

            ScrollView([.horizontal, .vertical]) {
                Text(model.archiveJSON(masked: !showPlain))
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: 260)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    // MARK: - 说明

    private var note: some View {
        Text("「已保存账号」存在 iOS 钥匙串里，每个 Apple ID 一份完整凭据（会话、团队、Anisette、p12 与密码），切换即生效，不参与 iCloud 同步。「授权文件」是明文 JSON，放在「文件」App → SLtool 里，每个 Apple ID 各自一份（文件名是账号标识，不含邮箱），多账号互不覆盖，用于重装后恢复；两者可以同时使用，导入授权文件后也会自动存入保险库。凭据包含 p12 私钥，等同于账号临时钥匙，不要发给他人。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 2)
    }

    // MARK: - 操作

    private var sessionColor: Color {
        switch model.sessionCheck {
        case .valid: return SLTheme.success
        case .invalid: return SLTheme.danger
        case .checking: return SLTheme.warning
        case .unknown: return .secondary
        }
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

    private func perform(_ action: PendingAction) {
        switch action {
        case .signOut:
            model.signOut()
            shareURL = nil
        case .clearPassword(let appleID):
            CredentialVault.delete(appleID: appleID)
            AccountVault.setPassword("", for: appleID)
            model.saveCurrentToVault(password: "")
            model.banner = "已清除当前账号保存的密码；之后登录过期需要手动重新登录"
        case .deleteArchive:
            model.deleteArchiveFile()
            shareURL = nil
        case .deleteVault(let entry):
            Task {
                if let message = await model.deleteVaultEntry(entry) {
                    error = message
                }
            }
        }
    }

    private func switchTo(_ entry: AccountVaultEntry) async {
        busyVaultID = entry.id
        defer { busyVaultID = nil }
        if let message = await model.activateVaultEntry(entry) {
            error = message
        } else {
            shareURL = model.archiveFileURL()
        }
    }

    private func importFile(_ result: Result<[URL], Error>) async {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                try await model.restoreArchive(from: url)
                error = nil
                shareURL = model.archiveFileURL()
            } catch {
                self.error = error.localizedDescription
            }
        case .failure(let err):
            error = err.localizedDescription
        }
    }
}
