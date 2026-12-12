import SwiftUI

/// 砸壳解密的目标：可以是商店已下载的 IPA，也可以是用户从文件 App 导入的临时副本。
/// `isTemporary` 为 true 时解密结束/关闭后删除源副本。
struct StoreDecryptTarget: Identifiable {
    let id = UUID()
    let fileURL: URL
    let displayName: String
    let isTemporary: Bool
}

/// 砸壳解密页。独立持有进度、日志与运行状态，供商店主页与下载页共用，
/// 避免把同一套解密 UI / 逻辑复制到两处。
struct StoreDecryptSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel

    let target: StoreDecryptTarget

    @State private var progress: SLDecryptProgress?
    @State private var log: [SLDecryptLine] = []
    @State private var running = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("砸壳解密").font(.system(size: 17, weight: .semibold))
                Text(target.displayName).font(.system(size: 12)).foregroundStyle(.secondary)
                if let progress {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear).tint(SLTheme.accent)
                    Text("\(progress.phase) · \(progress.detail)")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("适用边界").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Text("• 只对从 App Store 下载、带 FairPlay 加密的 IPA 有效；已解密或自签的包会原样复制，不会损坏。")
                    Text("• 需要下载该 App 的 Apple ID 曾在系统「App Store」登录过一次，否则系统 fairplayd 没有解密授权，会失败。")
                    Text("• 需要 iOS 17.4+、已导入 RPPairing 配对文件，且当前签名带 App Group 权限。")
                    Text("• 解密只去掉加密，产物仍是原开发者的签名，安装仍需原生安装或重签。")
                    Text("• 解密过程需联网向系统取授权，请保持 LocalDevVPN 连接。产物在「解密记录与结果」目录，可在缓存管理清理。")
                }
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                            Text(line.text).font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(line.kind == .fail ? SLTheme.danger : .secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer()
            }
            .padding(16)
            .navigationTitle("砸壳解密")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { close() }.disabled(running)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !running {
                        Button("开始") { Task { await run() } }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func run() async {
        running = true
        defer { running = false }
        do {
            let outcome = try await Task.detached(priority: .utility) {
                try SLFairPlayDecryptor.decrypt(ipaURL: target.fileURL,
                                                isCancelled: { Task.isCancelled },
                                                report: { p in
                                                    Task { @MainActor in self.progress = p }
                                                },
                                                log: { line in
                                                    Task { @MainActor in self.log.append(line) }
                                                })
            }.value
            if outcome.reused {
                model.banner = "源包未变化，已复用上次解密产物：\(outcome.outputURL.lastPathComponent)"
            } else {
                model.banner = outcome.partial
                    ? "解密完成（部分文件失败）：\(outcome.outputURL.lastPathComponent)"
                    : "解密完成：\(outcome.outputURL.lastPathComponent)"
            }
            close()
        } catch {
            model.banner = "解密失败：\(error.localizedDescription)"
        }
    }

    /// 关闭并清理外部导入的临时副本；商店已下载文件不删。
    private func close() {
        if target.isTemporary {
            try? FileManager.default.removeItem(at: target.fileURL)
        }
        dismiss()
    }
}
