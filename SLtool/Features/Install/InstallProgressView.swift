import SwiftUI

struct InstallProgressView: View {
    enum Source {
        case file(URL)
        case refresh(InstalledApp)

        var title: String {
            switch self {
            case .file: return "安装应用"
            case .refresh: return "刷新签名"
            }
        }
    }

    let source: Source?

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var pipeline = InstallPipeline.shared

    @State private var started = false
    @State private var failed = false
    @State private var localError: String?

    private var targetName: String {
        switch source {
        case .file(let url): return url.deletingPathExtension().lastPathComponent
        case .refresh(let app): return app.name
        case .none: return ""
        }
    }

    private var progressValue: Double {
        let total = Double(InstallStep.allCases.count)
        guard total > 0 else { return 0 }
        let finished = Double(pipeline.completed.count)
        let current = pipeline.step == nil ? 0 : 0.5
        return min(1, max(0, (finished + current) / total))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    progressBar
                    stepList

                    if let message = localError ?? pipeline.errorText {
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(SLTheme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(SLTheme.danger.opacity(0.1),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else if !pipeline.detail.isEmpty {
                        Text(pipeline.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)

            footer
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 18)
                .background(.bar)
        }
        .interactiveDismissDisabled(pipeline.running)
        .task { await run() }
    }

    // MARK: - 内容

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(source?.title ?? "处理中")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                Text(pipeline.running ? "进行中" : (failed ? "已中断" : "已完成"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(failed ? SLTheme.danger : (pipeline.running ? SLTheme.accent : SLTheme.success))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (failed ? SLTheme.danger : (pipeline.running ? SLTheme.accent : SLTheme.success)).opacity(0.12),
                        in: Capsule()
                    )
            }
            Text(pipeline.running ? "请保持屏幕常亮，不要切到后台" : (failed ? "请查看下方原因" : "可以关闭了"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private var progressBar: some View {
        VStack(spacing: 6) {
            HStack {
                Text(targetName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Spacer()
                Text("\(Int(progressValue * 100))%")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: progressValue)
                .tint(SLTheme.accent)
        }
    }

    private var stepList: some View {
        VStack(spacing: 0) {
            ForEach(InstallStep.allCases) { step in
                HStack(spacing: 10) {
                    indicator(for: step)
                    Text(step.title)
                        .font(.system(size: 14, weight: pipeline.step == step ? .semibold : .regular))
                        .foregroundStyle(pipeline.step == step ? Color.primary : Color.secondary)
                    Spacer()
                }
                .padding(.vertical, 8)

                if step != InstallStep.allCases.last {
                    Divider().padding(.leading, 32).opacity(0.5)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder
    private func indicator(for step: InstallStep) -> some View {
        if pipeline.completed.contains(step) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(SLTheme.success)
        } else if pipeline.step == step {
            ProgressView().frame(width: 18, height: 18)
        } else {
            Image(systemName: "circle")
                .font(.system(size: 18))
                .foregroundStyle(Color.secondary.opacity(0.35))
        }
    }

    @ViewBuilder
    private var footer: some View {
        if pipeline.running {
            HStack(spacing: 8) {
                ProgressView()
                Text("正在处理…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        } else if failed {
            HStack(spacing: 10) {
                Button("关闭") { dismiss() }
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .foregroundStyle(.primary)
                    .buttonStyle(.plain)

                SLPrimaryButton(title: "重试") {
                    failed = false
                    localError = nil
                    started = false
                    Task { await run() }
                }
            }
        } else {
            SLPrimaryButton(title: "完成") { dismiss() }
        }
    }

    // MARK: - 执行

    private func run() async {
        guard let source, !started else { return }
        started = true
        failed = false
        localError = nil
        do {
            switch source {
            case .file(let url):
                try await model.install(ipa: url)
            case .refresh(let app):
                try await model.refresh(app: app)
            }
        } catch {
            failed = true
            localError = error.localizedDescription
        }
    }
}