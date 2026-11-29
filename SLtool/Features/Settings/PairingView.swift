import SwiftUI
import UniformTypeIdentifiers

struct PairingView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var showImporter = false
    @State private var pasted = ""
    @State private var error: String?
    @State private var message: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SLCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("配对文件")
                            .font(.system(size: 15, weight: .semibold))
                        Text("配对文件用于在本机建立到设备的连接。由电脑端的 AltStore / SideServer 或同类工具生成，导入一次即可。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        if let pairing = model.pairing {
                            HStack(spacing: 8) {
                                SLBadge(text: "已导入 · \(pairing.modeText)", color: SLTheme.success)
                                Text(pairing.summary)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 2)
                        }
                    }
                }

                SLPrimaryButton(title: "选择配对文件", systemImage: "doc.badge.plus") {
                    showImporter = true
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("或粘贴内容")
                        .font(.system(size: 13, weight: .semibold))
                    TextEditor(text: $pasted)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(height: 140)
                        .padding(8)
                        .scrollContentBackground(.hidden)
                        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    Button("导入粘贴内容") {
                        do {
                            let imported = try PairingService.shared.importText(pasted)
                            pasted = ""
                            error = nil
                            model.reloadPairing()
                            message = "已保存配对文件（\(imported.summary)）"
                            LogStore.shared.info("配对文件已通过粘贴导入")
                        } catch {
                            message = nil
                            self.error = error.localizedDescription
                        }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let message {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.success)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(SLTheme.success.opacity(0.1),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if let error {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.danger)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(SLTheme.danger.opacity(0.1),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if model.pairing != nil {
                    Button("清除配对文件", role: .destructive) {
                        PairingService.shared.clear()
                        model.reloadPairing()
                        message = "已清除配对文件"
                    }
                    .font(.system(size: 13))
                }
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("配对文件")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showImporter) {
            DocumentPicker(types: [.data]) { url in
                showImporter = false
                do {
                    let imported = try PairingService.shared.importFile(at: url)
                    error = nil
                    model.reloadPairing()
                    message = "已保存配对文件（\(imported.summary)）"
                } catch {
                    message = nil
                    self.error = error.localizedDescription
                }
            }
            .ignoresSafeArea()
        }
    }
}