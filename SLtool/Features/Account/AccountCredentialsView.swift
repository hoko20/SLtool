import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct AccountCredentialsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var showPlain = false
    @State private var showImporter = false
    @State private var error: String?
    @State private var shareURL: URL?
    @State private var copied = false
    /// 删除凭据类操作先确认
    @State private var pendingAction: PendingAction?

    private enum PendingAction: Identifiable {
        case clearPassword(String)
        case deleteArchive

        var id: String {
            switch self {
            case .clearPassword: return "clearPassword"
            case .deleteArchive: return "deleteArchive"
            }
        }

        var title: String {
            switch self {
            case .clearPassword: return "清除本机保存的密码？"
            case .deleteArchive: return "删除授权文件？"
            }
        }

        var confirmTitle: String {
            switch self {
            case .clearPassword: return "清除"
            case .deleteArchive: return "删除"
            }
        }

        var message: String {
            switch self {
            case .clearPassword:
                return "清除后无法自动续期，登录过期时需要手动重新登录。不会退出当前登录，也不影响保险库里的账号。"
            case .deleteArchive:
                return "会移除本机这份明文登录态备份，重启后不再自动恢复登录。不会退出当前会话，之后可以重新导出。"
            }
        }
    }

    private var archive: AccountArchive? { model.archive }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                statusCard
                actionCard
                previewCard
                noteCard
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("账号授权文件")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: refreshShareURL)
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.json, .data],
                      allowsMultipleSelection: false) { result in
            Task { await importFile(result) }
        }
        .overlay {
            if let action = pendingAction {
                SLConfirmDialog(title: action.title,
                                message: action.message,
                                confirmTitle: action.confirmTitle,
                                confirmRole: .destructive) {
                    perform(action)
                    pendingAction = nil
                } onCancel: {
                    pendingAction = nil
                }
            }
        }
    }

    private func perform(_ action: PendingAction) {
        switch action {
        case .clearPassword(let appleID):
            CredentialVault.delete(appleID: appleID)
            AccountVault.setPassword("", for: appleID)
            model.saveCurrentToVault(password: "")
            model.banner = "已清除当前账号保存的密码；之后登录过期需要手动重新登录"
        case .deleteArchive:
            model.deleteArchiveFile()
            shareURL = nil
        }
    }

    private var statusCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("登录状态")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    SLBadge(text: model.sessionCheck.text,
                            color: model.sessionCheck == .valid ? SLTheme.success : SLTheme.warning)
                }

                if let archive {
                    infoLine("账号", archive.appleID)
                    infoLine("团队", archive.team.name)
                    infoLine("会话有效期", archive.expiryText)
                    infoLine("导出时间", Self.dateText(archive.exportedAt))
                    infoLine("文件位置", "「文件」App → SLtool → \(AccountArchiveStore.fileName)")
                } else {
                    Text("当前没有登录，也没有可用的授权文件。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                if model.signedIn {
                    Button {
                        Task { await model.verifySession() }
                    } label: {
                        HStack(spacing: 6) {
                            if model.sessionCheck == .checking {
                                ProgressView().scaleEffect(0.7)
                            } else {
                                Image(systemName: "checkmark.shield")
                            }
                            Text(model.sessionCheck == .checking ? "校验中…" : "校验授权是否有效")
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SLTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.sessionCheck == .checking)
                }
            }
        }
    }

    private var actionCard: some View {
        SLCard {
            VStack(spacing: 4) {
                if let shareURL {
                    ShareLink(item: shareURL, preview: SharePreview("SLtool 账号授权", image: Image(systemName: "key.fill"))) {
                        SLRow(icon: "square.and.arrow.up",
                              title: "导出授权文件",
                              subtitle: "保存到文件 / 发送到其他设备")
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
                          subtitle: "重装后导入，免二次登录")
                }
                .buttonStyle(.plain)

                Divider().padding(.leading, 42)

                // 自动续期依赖 Keychain 里那份密码：把状态和删除入口摆在明面上
                if let appleID = model.account?.account.appleID,
                   CredentialVault.hasSavedCredential(for: appleID) {
                    Button {
                        pendingAction = .clearPassword(appleID)
                    } label: {
                        SLRow(icon: "key.slash",
                              tint: SLTheme.warning,
                              title: "清除本机保存的密码",
                              subtitle: "已启用自动续期，清除后过期需手动登录")
                    }
                    .buttonStyle(.plain)
                } else {
                    SLRow(icon: "key.slash",
                          tint: Color.secondary,
                          title: "本机未保存密码",
                          subtitle: "在登录页重新登录一次即可启用自动续期",
                          showsChevron: false)
                }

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
                        pendingAction = .deleteArchive
                    } label: {
                        SLRow(icon: "trash",
                              tint: SLTheme.danger,
                              title: "删除授权文件",
                              subtitle: "本机不再保留登录态备份",
                              showsChevron: false)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SLSectionTitle(text: "授权内容")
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
            .frame(maxHeight: 280)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            if let error {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(SLTheme.danger)
            }
        }
    }

    private var noteCard: some View {
        Text("授权文件包含登录令牌与设备标识，等同于账号的临时钥匙，只保存在自己设备上，不要发给他人。令牌由 Apple 签发，过期时返回错误码 1100 —— 现在会用本机保存的密码自动续期，不再需要你重新登录；只有自动续期被 Apple 拒绝（需要验证码、密码变更）时才要手动登录一次。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 2)
    }

    private func infoLine(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func refreshShareURL() {
        shareURL = model.archiveFileURL()
    }

    private func importFile(_ result: Result<[URL], Error>) async {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                try await model.restoreArchive(from: url)
                error = nil
                refreshShareURL()
            } catch {
                self.error = error.localizedDescription
            }
        case .failure(let err):
            error = err.localizedDescription
        }
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}