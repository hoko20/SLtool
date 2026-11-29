import SwiftUI

struct BackupView: View {
    @EnvironmentObject private var model: AppModel

    @State private var exported: URL?
    @State private var showPicker = false
    @State private var working = false
    @State private var message: String?
    @State private var failed = false
    @State private var includeCredentials = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SLCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("备份内容")
                            .font(.system(size: 14, weight: .semibold))
                        Text("包含安装记录（名称、版本、有效期、描述文件）与缓存的 IPA，换机或重装后可批量恢复列表。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text("不包含应用内部数据（聊天记录、账号等），那部分需要应用自己支持导出。")
                            .font(.system(size: 11))
                            .foregroundStyle(SLTheme.warning)
                        Text("默认不含 Apple ID 会话、配对与 Anisette 凭据，可安全分享。")
                            .font(.system(size: 11))
                            .foregroundStyle(SLTheme.success)
                        Toggle(isOn: $includeCredentials) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("包含登录凭据（仅自己保管）")
                                    .font(.system(size: 12, weight: .medium))
                                Text("勾选后备份含明文会话令牌，切勿发给他人")
                                    .font(.system(size: 10))
                                    .foregroundStyle(SLTheme.warning)
                            }
                        }
                        .tint(SLTheme.warning)
                    }
                }

                if let exported {
                    ShareLink(item: exported, preview: SharePreview("SLtool 备份", image: Image(systemName: "shippingbox.fill"))) {
                        HStack(spacing: 8) {
                            Image(systemName: "square.and.arrow.up")
                            Text("导出备份文件")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 16)
                        .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                } else {
                    SLPrimaryButton(title: working ? "正在打包…" : "生成备份文件",
                                    systemImage: "archivebox",
                                    enabled: !working && !model.installed.isEmpty) {
                        createBackup()
                    }
                }

                SLPrimaryButton(title: "从备份恢复", systemImage: "arrow.down.doc", enabled: !working) {
                    showPicker = true
                }

                if let message {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(failed ? SLTheme.danger : SLTheme.success)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background((failed ? SLTheme.danger : SLTheme.success).opacity(0.1),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if model.installed.isEmpty {
                    Text("当前没有已安装记录，生成的备份会是空的。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: includeCredentials) { _, _ in exported = nil }
        .sheet(isPresented: $showPicker) {
            DocumentPicker(types: [.data]) { url in
                showPicker = false
                restore(from: url)
            }
            .ignoresSafeArea()
        }
    }

    private func createBackup() {
        working = true
        failed = false
        message = nil
        defer { working = false }
        do {
            exported = try model.exportBackup(includeCredentials: includeCredentials)
        } catch {
            failed = true
            message = error.localizedDescription
        }
    }

    private func restore(from url: URL) {
        working = true
        failed = false
        message = nil
        defer { working = false }
        do {
            let count = try model.restoreBackup(from: url)
            message = "已恢复 \(count) 条记录，IPA 已回到缓存"
        } catch {
            failed = true
            message = error.localizedDescription
        }
    }
}