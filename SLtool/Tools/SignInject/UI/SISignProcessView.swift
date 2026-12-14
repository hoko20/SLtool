import SwiftUI

/// 签名过程页（对齐 LCSign「已完成」页）：实时展示结构化日志，
/// 完成后提供分享 IPA / 安装到设备。由项目页「打包签名」拉起。
struct SISignProcessView: View {
    @ObservedObject var signer: SISigner
    @ObservedObject var workspace: SIWorkspace
    let project: SIProject
    let onClose: () -> Void

    @State private var toast: String?
    @State private var installing = false
    @State private var started = false
    /// 本次任务的最终结果。用本地状态而非 signer.errorText / lastSignedAt：
    /// errorText 会被其它页面（项目页 toast 的自动清除）改写，lastSignedAt 是上一次成功的旧值，
    /// 两者都会让「失败页」在几秒后误翻成「已完成」。结果只由本次 start() 决定。
    @State private var runResult: RunResult = .running

    private enum RunResult {
        case running
        case success
        case failure(String)
    }

    /// 实时项目：签名完成后 workspace 会更新 lastOutputIPA/lastSignedAt，必须用实时值而非进入时的快照。
    private var liveProject: SIProject? { workspace.index.projects.first { $0.id == project.id } }

    private var outputURL: URL? {
        guard let name = liveProject?.lastOutputIPA, !name.isEmpty else { return nil }
        let url = SIPaths.projectDir(project.id).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private var finished: Bool {
        if case .success = runResult { return true }
        return false
    }
    private var failed: Bool {
        if case .failure = runResult { return true }
        return false
    }
    private var failureMessage: String {
        if case .failure(let msg) = runResult { return msg }
        return ""
    }

    /// 六步进度：unpack/configure/inject/sign/package/install。
    private var progress: Double {
        let order: [SIStage] = [.unpack, .configure, .inject, .sign, .package, .install]
        if finished { return 1 }
        guard let idx = order.firstIndex(of: signer.stage) else { return 0 }
        return Double(idx) / Double(order.count - 1)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                resultCard
                logList
                bottomBar
            }
            .background(SIPalette.paper.ignoresSafeArea())
            .navigationTitle(finished ? "已完成" : (failed ? "签名失败" : "签名中"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.light, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { onClose() }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SIPalette.ink)
                }
            }
            .overlay(alignment: .top) { toastView }
            .task {
                guard !started else { return }
                started = true
                await start()
            }
        }
    }

    // MARK: - 执行

    private func start() async {
        do {
            _ = try await signer.sign(project: project, workspace: workspace)
            runResult = .success
        } catch {
            runResult = .failure(Self.friendly(error))
        }
    }

    private static func friendly(_ error: Error) -> String {
        if let e = error as? LocalizedError, let desc = e.errorDescription { return desc }
        return error.localizedDescription
    }

    // MARK: - 结果卡

    private var resultCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(failed ? SIPalette.danger.opacity(0.15) : SIPalette.success.opacity(0.16))
                    Image(systemName: failed ? "xmark" : (finished ? "checkmark" : "gearshape.2.fill"))
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(failed ? SIPalette.danger : SIPalette.success)
                }
                .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(failed ? "签名失败" : (finished ? "完成" : signer.detail))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(SIPalette.ink)
                    if failed {
                        Text(failureMessage)
                            .font(.system(size: 10.5))
                            .foregroundStyle(SIPalette.danger)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    } else if let name = outputURL?.lastPathComponent {
                        Text(name)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(SIPalette.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                if let at = liveProject?.lastSignedAt, finished {
                    Text(Self.timeText(at))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(SIPalette.tertiary)
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(SIPalette.celadonLine).frame(height: 5)
                    Capsule().fill(failed ? SIPalette.danger : SIPalette.success)
                        .frame(width: max(0, geo.size.width * progress), height: 5)
                        .animation(.easeInOut(duration: 0.25), value: progress)
                }
            }
            .frame(height: 5)
        }
        .padding(15)
        .background(SIPalette.card)
    }

    // MARK: - 日志列表

    private var logList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(signer.logs) { entry in
                        logRow(entry)
                        Divider().background(SIPalette.hairline)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .onChange(of: signer.logs.count) { _, _ in
                if let last = signer.logs.last {
                    withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private func logRow(_ entry: SILogEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(Self.millisText(entry.time))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(SIPalette.tertiary)
                .frame(width: 82, alignment: .leading)
            Text(entry.category.rawValue)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color(hex: entry.category.color))
                .frame(width: 62, alignment: .leading)
            Text(entry.message)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(SIPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .id(entry.id)
    }

    // MARK: - 底部操作

    private var bottomBar: some View {
        HStack(spacing: 10) {
            if let url = outputURL {
                Button {
                    let copies = SLShareExport.prepare([url])
                    SLSharePresenter.present(SLShareItem(copies, cleanup: { SLShareExport.clean(copies) }))
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                        Text("分享")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SIPalette.celadonDeep)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(SIPalette.celadonSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    install()
                } label: {
                    HStack(spacing: 6) {
                        if installing {
                            ProgressView().controlSize(.small).tint(.white)
                        }
                        Image(systemName: "square.and.arrow.down.on.square")
                        Text("安装")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(installing || !finished)
                .opacity(finished ? 1 : 0.5)
            } else {
                Text(failed ? "失败原因见上方日志，修正后重试" : "正在生成产物…")
                    .font(.system(size: 12))
                    .foregroundStyle(failed ? SIPalette.danger : SIPalette.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(SIPalette.card)
    }

    private func install() {
        guard let url = outputURL, !installing else { return }
        installing = true
        Task {
            do {
                try await signer.installIPA(url, bundleID: project.effectiveBundleID)
                withAnimation { toast = "已发送安装到设备" }
            } catch {
                signer.errorText = error.localizedDescription
            }
            installing = false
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
            } else if let error = signer.errorText {
                // 安装失败等后续动作的错误在这里呈现（签名本身失败已在结果卡与日志显示）
                SLToast(text: error, style: .danger)
                    .padding(.horizontal, 16).padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: error) {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        withAnimation { signer.errorText = nil }
                    }
            }
        }
    }

    // MARK: - 格式化

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()
    private static func millisText(_ d: Date) -> String { timeFmt.string(from: d) }
    private static func timeText(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: d)
    }
}
