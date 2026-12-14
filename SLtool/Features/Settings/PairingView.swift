import SwiftUI
import UniformTypeIdentifiers

struct PairingView: View {
    @EnvironmentObject private var model: AppModel
    /// 订阅主题：下面自助配对入口用主题色绘制，改色后即时生效。
    @EnvironmentObject private var theme: AppTheme

    @State private var showImporter = false
    @State private var pasted = ""
    @State private var error: String?
    @State private var message: String?
    @State private var saving = false
    /// 清除配对文件前二次确认
    @State private var confirmClear = false

    private var trimmed: String {
        pasted.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                statusCard
                importButtons
                pasteCard
                footerNote
            }
            .padding(18)
        }
        .slPageBackground()
        .navigationTitle("配对文件")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showImporter) {
            DocumentPicker(types: [.data], asCopy: false) { url in
                showImporter = false
                importFile(url)
            }
            .ignoresSafeArea()
        }
        .overlay {
            if confirmClear {
                SLConfirmDialog(title: "清除已保存的配对文件？",
                                message: "清除后无法恢复，安装、刷新和续签都会提示缺少配对文件，需要重新从电脑导入。退出登录不会删除它。",
                                confirmTitle: "清除",
                                confirmRole: .destructive) {
                    PairingService.shared.clear()
                    model.reloadPairing()
                    message = "已清除配对文件，安装或刷新前需要重新导入"
                    error = nil
                    confirmClear = false
                } onCancel: {
                    confirmClear = false
                }
            }
        }
    }

    // MARK: - 状态

    private var statusCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("配对文件")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    if let pairing = model.pairing {
                        SLBadge(text: "已保存 · \(pairing.modeText)", color: SLTheme.success)
                    } else {
                        SLBadge(text: "未保存", color: SLTheme.warning)
                    }
                }

                if let pairing = model.pairing {
                    Text(pairing.summary)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    Text("还没有配对文件：安装、刷新和续签都会失败。退出登录不会删除它，只有这里的「清除」或清理缓存才会。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SLTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("由电脑端的 AltStore / SideServer / jitterbugpair 生成。支持传统配对与 iOS 17+ 的远程配对（含 public_key / private_key）。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var importButtons: some View {
        VStack(spacing: 10) {
            SLPrimaryButton(title: "从文件导入", systemImage: "doc.badge.plus") {
                showImporter = true
            }

            // iOS 27 上旧的浅灰整条按钮与卡片/主按钮风格割裂，
            // 改成与功能入口一致的卡片行：主题色图标块 + 标题副标题 + 主题色箭头。
            NavigationLink {
                OnDevicePairingView().environmentObject(model)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "iphone.and.computer")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .frame(width: 38, height: 38)
                        .background(theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        Text("在设备上自助配对")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("iOS 27+ · 无需电脑，直接生成配对文件")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.accent.opacity(0.75))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(theme.accent.opacity(0.18), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            if model.pairing != nil {
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Text("清除已保存的配对文件")
                        .font(.system(size: 13))
                }
            }
        }
    }

    // MARK: - 粘贴

    private var pasteCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("或粘贴内容")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("\(pasted.count) 字符")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            TextEditor(text: $pasted)
                .font(.system(size: 11, design: .monospaced))
                .frame(height: 180)
                .padding(8)
                .scrollContentBackground(.hidden)
                .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                )
                .onChange(of: pasted) { _, _ in
                    message = nil
                    error = nil
                }

            Button {
                savePasted()
            } label: {
                HStack(spacing: 8) {
                    if saving {
                        ProgressView().tint(.white).scaleEffect(0.85)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    Text(saving ? "保存中…" : "保存配对文件")
                        .font(.system(size: 16, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .foregroundStyle(.white)
                .background(trimmed.isEmpty ? Color(uiColor: .systemGray3) : SLTheme.accent,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(trimmed.isEmpty || saving)

            if let message {
                feedback(message, color: SLTheme.success)
            }

            if let error {
                feedback(error, color: SLTheme.danger)
            }
        }
    }

    private func feedback(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var footerNote: some View {
        Text("保存后会自动写入 App 私有目录，重启 App 依然有效。若提示缺少字段，说明这份内容不完整，需要用电脑重新生成。")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
    }

    // MARK: - 动作

    private func savePasted() {
        guard !trimmed.isEmpty else { return }
        saving = true
        defer { saving = false }
        do {
            let imported = try PairingService.shared.importText(trimmed)
            model.reloadPairing()
            error = nil
            message = "已保存（\(imported.modeText)）· \(imported.summary)"
            LogStore.shared.info("配对文件已保存：\(imported.modeText)")
        } catch {
            message = nil
            self.error = error.localizedDescription
            LogStore.shared.warn("配对文件保存失败：\(error.localizedDescription)")
        }
    }

    private func importFile(_ url: URL) {
        do {
            let imported = try PairingService.shared.importFile(at: url)
            model.reloadPairing()
            error = nil
            message = "已保存（\(imported.modeText)）· \(imported.summary)"
        } catch {
            message = nil
            self.error = error.localizedDescription
        }
    }
}