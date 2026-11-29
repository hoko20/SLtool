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

    private var icon: Data? {
        if case .refresh(let app) = source { return app.icon }
        return nil
    }

    private var progressValue: Double {
        let total = Double(InstallStep.allCases.count)
        guard total > 0 else { return 0 }
        let finished = Double(pipeline.completed.count)
        let current = pipeline.step == nil ? 0 : 0.5
        return min(1, max(0, (finished + current) / total))
    }

    private var statusText: String {
        if pipeline.running { return "进行中" }
        return failed ? "已中断" : "已完成"
    }

    private var statusColor: Color {
        if pipeline.running { return SLTheme.accent }
        return failed ? SLTheme.danger : SLTheme.success
    }

    var body: some View {
        ZStack {
            SLTheme.background.ignoresSafeArea()

            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 16) {
                        summaryCard
                        stepsCard
                        messageCard
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 18)
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.hidden)

                footer
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 18)
            }
        }
        .presentationBackground(.clear)
        .interactiveDismissDisabled(pipeline.running)
        .task { await run() }
    }

    // MARK: - 概览

    private var summaryCard: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                SLAppIcon(data: icon, size: 52)

                VStack(alignment: .leading, spacing: 3) {
                    Text(targetName)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    Text(source?.title ?? "处理中")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                Text(statusText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(statusColor.opacity(0.15), in: Capsule())
            }

            VStack(spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(Int(progressValue * 100))")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .contentTransition(.numericText())
                        .monospacedDigit()
                    Text("%")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(pipeline.running ? "请保持屏幕常亮" : (failed ? "查看下方原因" : "可以关闭了"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                ProgressView(value: progressValue)
                    .progressViewStyle(.linear)
                    .tint(SLTheme.accent)
                    .scaleEffect(x: 1, y: 1.6, anchor: .center)
                    .clipShape(Capsule())
            }
        }
        .padding(18)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    // MARK: - 步骤

    private var stepsCard: some View {
        VStack(spacing: 0) {
            ForEach(InstallStep.allCases) { step in
                HStack(spacing: 11) {
                    indicator(for: step)

                    Text(step.title)
                        .font(.system(size: 14, weight: pipeline.step == step ? .semibold : .regular))
                        .foregroundStyle(pipeline.step == step ? Color.primary : Color.secondary)

                    Spacer(minLength: 4)

                    if pipeline.step == step, let detail = currentDetail(for: step) {
                        Text(detail)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .padding(.vertical, 9)
                .padding(.horizontal, 14)

                if step != InstallStep.allCases.last {
                    Divider().padding(.leading, 46).opacity(0.4)
                }
            }
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func currentDetail(for step: InstallStep) -> String? {
        guard pipeline.step == step, !pipeline.detail.isEmpty else { return nil }
        return pipeline.detail
    }

    @ViewBuilder
    private func indicator(for step: InstallStep) -> some View {
        if pipeline.completed.contains(step) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(SLTheme.success)
        } else if pipeline.step == step {
            ProgressView().frame(width: 20, height: 20)
        } else {
            Image(systemName: "circle")
                .font(.system(size: 20))
                .foregroundStyle(Color.secondary.opacity(0.28))
        }
    }

    // MARK: - 消息

    @ViewBuilder
    private var messageCard: some View {
        if let message = localError ?? pipeline.errorText {
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(SLTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .glassEffect(.regular.tint(SLTheme.danger.opacity(0.18)),
                             in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else if !pipeline.detail.isEmpty, !pipeline.running {
            Text(pipeline.detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    // MARK: - 底部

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
            .padding(.vertical, 14)
            .glassEffect(.regular, in: Capsule())
        } else if failed {
            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Text("关闭")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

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