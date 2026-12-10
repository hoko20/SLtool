import SwiftUI
import SideSign

@MainActor
final class SignInViewModel: ObservableObject {
    @Published var appleID = ""
    @Published var password = ""
    @Published var loading = false
    @Published var twoFactor: TwoFactorRequest?
    @Published var code = ""

    private var continuation: CheckedContinuation<TwoFactorResponse, Error>?
    /// 本轮登录是否已经自动切过一次受信任设备（切过一次就不再自动，避免死循环）
    @Published var didAutoRequestTrustedDevice = false
    /// Apple 临时拒绝（-22421 等）后换了设备信息重试，验证码会再问一次，给用户一句说明。
    @Published var authRetryNotice = false

    /// 登录时优先走「受信任设备」验证。默认开启。
    /// 很多账号默认是短信，而验证码经常收不到 —— 用户只能先发一条短信、等不到、
    /// 再切回设备批准，白跑一次往返。这里在出现"选择验证方式"时直接要求设备批准。
    static var preferTrustedDevice: Bool {
        (UserDefaults.standard.object(forKey: "signin.preferTrustedDevice") as? Bool) ?? true
    }

    var verification: DeveloperPortal.VerificationHandler {
        { [weak self] request in
            // 自动优先受信任设备：只对"选择验证方式"这一种请求生效，
            // 且整个登录过程只做一次。设备不可用时服务端会带着 error 回到
            // 短信/语音选项，那时交给用户自己点。
            let shouldAuto = await MainActor.run { () -> Bool in
                guard case .selectDeliveryMethod = request else { return false }
                guard Self.preferTrustedDevice else { return false }
                guard let self, !self.didAutoRequestTrustedDevice else { return false }
                self.didAutoRequestTrustedDevice = true
                self.twoFactor = request
                self.code = ""
                return true
            }
            if shouldAuto {
                return .requestTrustedDevice
            }
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TwoFactorResponse, Error>) in
                Task { @MainActor in
                    guard let self else {
                        continuation.resume(throwing: SLToolError.message("登录页面已关闭，验证中断"))
                        return
                    }
                    // SideSign 可能就同一个 2FA 请求回调多次（重试 / 重新发送）。
                    // 旧 continuation 若不 resume 会让登录永久挂起，先让它带错误结束。
                    let previous = self.continuation
                    self.continuation = continuation
                    self.twoFactor = request
                    self.code = ""
                    previous?.resume(throwing: SLToolError.message("验证请求已更新，请重新提交"))
                }
            }
        }
    }

    func respond(_ response: TwoFactorResponse) {
        // 先取出并清空，避免并发下重复 resume 同一个 continuation
        let pending = continuation
        continuation = nil
        twoFactor = nil
        pending?.resume(returning: response)
    }

    /// 登录结束（成功、失败或取消）时收尾，防止未响应的 continuation 泄漏
    func cancelPendingVerification() {
        let pending = continuation
        continuation = nil
        twoFactor = nil
        pending?.resume(throwing: SLToolError.message("登录已结束，验证请求已取消"))
    }

    var phoneNumbers: [TrustedPhoneNumber] {
        guard let request = twoFactor else { return [] }
        switch request {
        case .selectDeliveryMethod(_, let numbers): return numbers
        case .sms(let numbers, _, _): return numbers
        case .voice(let numbers, _, _): return numbers
        case .trustedDevice: return []
        }
    }
}

struct SignInView: View {
    enum Outcome: Equatable {
        case success(String)
        case failure(String)
    }

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm = SignInViewModel()

    @State private var outcome: Outcome?
    @State private var startedAt: Date?
    @State private var vaultEntries: [AccountVaultEntry] = []
    /// 当前登录任务引用，供「取消登录」中断底层网络请求。
    @State private var loginTask: Task<Void, Never>?
    /// 登录代次：每次启动新一轮登录或取消时自增。旧 Task 从 await 返回时
    /// 若代次已变就不再写任何 UI 状态，避免"取消后迟到的响应"或"重试 Task
    /// 没被取消"把等待态重新打开（表现为已显示「已取消登录」却仍「正在登录」）。
    @State private var loginGeneration = 0
    enum SheetKind: Identifiable {
        case anisette
        case importer

        var id: String {
            switch self {
            case .anisette: return "anisette"
            case .importer: return "importer"
            }
        }
    }

    @State private var activeSheet: SheetKind?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    intro

                    if !vaultEntries.isEmpty {
                        savedAccountsCard
                    }

                    if vm.twoFactor == nil {
                        credentialsForm
                    } else {
                        twoFactorForm
                    }

                    anisetteRow

                    importRow

                    if let outcome {
                        outcomeCard(outcome)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    if vm.loading, let startedAt {
                        VStack(alignment: .leading, spacing: 6) {
                            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                                let seconds = Int(context.date.timeIntervalSince(startedAt))
                                Text(waitMessage(seconds: seconds))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Button("取消登录") { cancelLogin() }
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(SLTheme.accent)
                        }
                    }
                }
                .padding(20)
                .animation(.easeInOut(duration: 0.22), value: outcome)
            }
            .background(SLTheme.background)
            .navigationTitle("登录 Apple ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                        .disabled(vm.loading)
                }
            }
            .onAppear {
                model.refreshVault()
                vaultEntries = model.vaultEntries
            }
            .sheet(item: $activeSheet) { kind in
                switch kind {
                case .anisette:
                    NavigationStack { AnisetteServersView() }
                case .importer:
                    DocumentPicker(types: [.json, .data]) { url in
                        activeSheet = nil
                        Task { await importArchive(url) }
                    }
                    .ignoresSafeArea()
                }
            }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("使用你的 Apple ID 申请开发证书")
                .font(.system(size: 15, weight: .semibold))
            Text("账号信息只保存在本机。免费账号签发的应用 7 天后需要刷新。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            // 说清楚为什么要留密码：不留就只能每次过期都让用户重登一次
            Text("登录成功后密码会存进 iOS 钥匙串，仅用于登录过期时自动续期；可在「账号与授权」里随时清除。")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    private var savedAccountsCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 9) {
                Label("保险库里还有这些账号", systemImage: "key.viewfinder")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                ForEach(vaultEntries.prefix(4)) { entry in
                    Button {
                        Task { await switchVault(entry) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "person.circle")
                                .font(.system(size: 13))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.appleID)
                                    .font(.system(size: 12.5, weight: .medium))
                                Text("\(entry.teamName) · 会话 \(entry.sessionExpiryText)")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.loading)
                }
            }
        }
    }

    private var credentialsForm: some View {
        VStack(spacing: 12) {
            field(title: "Apple ID", text: $vm.appleID, isSecure: false)
            field(title: "密码", text: $vm.password, isSecure: true)
            signInButton
        }
    }

    private var signInButton: some View {
        Button {
            startLogin()
        } label: {
            HStack(spacing: 9) {
                if vm.loading {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .scaleEffect(0.85)
                    Text(vm.twoFactor == nil ? "正在登录…" : "等待验证结果…")
                } else {
                    Image(systemName: "arrow.right.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                    Text("登录")
                }
            }
            .font(.system(size: 16, weight: .semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .foregroundStyle(.white)
            .background(vm.loading ? SLTheme.accent.opacity(0.65) : SLTheme.accent,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(vm.loading)
        .animation(.easeInOut(duration: 0.2), value: vm.loading)
    }

    private var anisetteSummary: String {
        let pinned = model.settings.pinnedAnisetteServer.trimmingCharacters(in: .whitespaces)
        if !pinned.isEmpty {
            return "已固定 · \(URL(string: pinned)?.host ?? pinned)"
        }
        if let last = AnisetteService.shared.lastServer, let host = URL(string: last)?.host {
            return "自动选择 · 最近 \(host)"
        }
        return "自动选择"
    }

    private var importRow: some View {
        Button {
            activeSheet = .importer
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "doc.badge.arrow.up")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                    .frame(width: 30, height: 30)
                    .background(SLTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("导入账号授权文件")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    Text("从之前导出的 JSON 恢复登录，不用输密码和验证码")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 6)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.secondary.opacity(0.4))
            }
            .padding(11)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(vm.loading)
        .opacity(vm.loading ? 0.55 : 1)
    }

    private var anisetteRow: some View {
        Button {
            activeSheet = .anisette
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "server.rack")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SLTheme.accent)
                    .frame(width: 30, height: 30)
                    .background(SLTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Anisette 服务器")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    Text(anisetteSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Text("更换")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.secondary.opacity(0.4))
            }
            .padding(11)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(vm.loading)
        .opacity(vm.loading ? 0.55 : 1)
    }

    private func field(title: String, text: Binding<String>, isSecure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Group {
                if isSecure {
                    SecureField("", text: text)
                } else {
                    TextField("", text: text)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(isSecure ? .default : .emailAddress)
            .font(.system(size: 15))
            .padding(12)
            .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .disabled(vm.loading)
        }
    }

    private var twoFactorForm: some View {
        VStack(spacing: 16) {
            VStack(spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
                    .frame(width: 54, height: 54)
                    .background(SLTheme.accent.opacity(0.12), in: Circle())

                Text("双重验证")
                    .font(.system(size: 18, weight: .semibold))
                Text(hint)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)

            HStack(spacing: 8) {
                ForEach(0..<6, id: \.self) { index in
                    Text(codeDigit(at: index))
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .frame(width: 40, height: 50)
                        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(vm.code.count == index ? SLTheme.accent : Color.primary.opacity(0.06),
                                        lineWidth: vm.code.count == index ? 1.6 : 1)
                        )
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
            .background {
                TextField("", text: $vm.code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .focused($focused)
                    .opacity(0.01)
                    .frame(width: 1, height: 1)
            }

            SLPrimaryButton(title: "提交验证码", systemImage: "checkmark.circle.fill",
                            enabled: vm.code.count >= 4) {
                vm.respond(.verificationCode(vm.code.trimmingCharacters(in: .whitespaces)))
            }

            VStack(spacing: 8) {
                Text("其他验证方式")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)

                HStack(spacing: 10) {
                    Button {
                        vm.respond(.requestTrustedDevice)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "desktopcomputer")
                            Text("受信任设备")
                        }
                        .font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.glass)

                    if let phone = vm.phoneNumbers.first {
                        Button {
                            vm.respond(.requestSMS(phoneID: phone.id))
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "message.fill")
                                Text("短信 \(phone.number.suffix(4))")
                            }
                            .font(.system(size: 13, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            }
            .padding(.top, 4)

            Button(role: .destructive) {
                vm.respond(.cancel)
            } label: {
                Text("取消登录")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SLTheme.danger)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.plain)
        }
        .padding(18)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onAppear { focused = true }
        .onChange(of: vm.code) { _, value in
            let digits = value.filter(\.isNumber)
            if digits.count > 6 {
                vm.code = String(digits.prefix(6))
            } else if digits != value {
                vm.code = digits
            }
        }
    }

    private func codeDigit(at index: Int) -> String {
        let chars = Array(vm.code)
        return index < chars.count ? String(chars[index]) : ""
    }

    private var hint: String {
        guard let request = vm.twoFactor else { return "" }
        if vm.authRetryNotice {
            return "Apple 暂时拒绝了这次登录。账号密码不用改，用下面的「重试登录」重新验证即可。"
        }
        switch request {
        case .trustedDevice: return "已在受信任设备上弹出确认，请批准后继续。"
        case .sms, .voice: return "验证码已发送，请输入 6 位验证码。"
        case .selectDeliveryMethod:
            return vm.didAutoRequestTrustedDevice
                ? "已请求受信任设备批准，请在那台设备上确认；也可以改用下面的其他方式。"
                : "请选择验证方式，或直接输入设备上显示的验证码。"
        }
    }

    @ViewBuilder
    private func outcomeCard(_ outcome: Outcome) -> some View {
        switch outcome {
        case .success(let message):
            resultCard(icon: "checkmark.seal.fill",
                       title: "登录成功",
                       message: message,
                       color: SLTheme.success)
        case .failure(let message):
            resultCard(icon: "xmark.octagon.fill",
                       title: "登录失败",
                       message: message,
                       color: SLTheme.danger,
                       retryAction: { startLogin(resetDevice: true) })
        }
    }

    private func resultCard(icon: String,
                            title: String,
                            message: String,
                            color: Color,
                            retryAction: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(color)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(color)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let retryAction {
                    Button {
                        retryAction()
                    } label: {
                        Label("重试登录", systemImage: "arrow.clockwise")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(color)
                    .controlSize(.small)
                    .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(color.opacity(0.25), lineWidth: 1)
        )
    }

    private func switchVault(_ entry: AccountVaultEntry) async {
        outcome = nil
        if let message = await model.activateVaultEntry(entry) {
            outcome = .failure(message)
            return
        }
        outcome = .success("已切换到 \(entry.appleID) · \(entry.teamName)")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        dismiss()
    }

    private func importArchive(_ url: URL) async {
        outcome = nil
        do {
            try await model.restoreArchive(from: url)
            let account = model.account?.account.appleID ?? ""
            let team = model.account?.team.name ?? ""
            withAnimation {
                outcome = .success("已恢复 \(account) · \(team)")
            }
            Task {
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                dismiss()
            }
        } catch {
            withAnimation {
                outcome = .failure(error.localizedDescription)
            }
        }
    }

    /// 等待文案按数据来源区分：本地模式要直连 Apple，超时/失败时给出可操作指引，
    /// 不再用一句万能的「正在与 Apple 通信」掩盖真实卡点。
    private func waitMessage(seconds: Int) -> String {
        if model.settings.anisetteSource == .local {
            return "本地生成中（需直连 Apple）· 已等 \(seconds) 秒，连不上会秒失败并提示切回远程节点"
        }
        return "已等待 \(seconds) 秒，正在与 Apple 通信…"
    }

    /// 所有登录入口（登录按钮、失败重试）的统一入口。
    /// 每次启动都递增代次并取消上一轮，且把当前 Task 存进 loginTask——
    /// 这样「取消登录」永远能中断当前这一轮，不会出现匿名重试 Task 打不断、
    /// 取消后它又把等待态写回来的情况。
    private func startLogin(resetDevice: Bool = false) {
        loginGeneration += 1
        let generation = loginGeneration
        loginTask?.cancel()
        loginTask = nil

        if resetDevice {
            AnisetteService.shared.resetForLoginRetry()
            // 新一轮登录：允许再次自动走受信任设备，避免重试时被迫手动选验证方式
            vm.didAutoRequestTrustedDevice = false
        }
        vm.loading = true
        vm.authRetryNotice = false
        startedAt = Date()
        outcome = nil

        loginTask = Task { await signIn(generation: generation) }
    }

    /// 取消登录：递增代次让在途 Task 的所有后续 UI 写入失效，中断 Task，
    /// 并释放可能挂起的 2FA continuation。不依赖 signIn 的 defer。
    private func cancelLogin() {
        // 先作废当前代次：即使底层 await 收尾慢或迟到，也不会把等待态写回来。
        loginGeneration += 1
        loginTask?.cancel()
        loginTask = nil
        vm.cancelPendingVerification()
        vm.loading = false
        startedAt = nil
        withAnimation {
            outcome = .failure("已取消登录")
        }
    }

    private func signIn(generation: Int) async {
        defer {
            // 只有当前代次才允许收尾，避免旧 Task 清掉新一轮的等待态。
            if generation == loginGeneration {
                vm.loading = false
                startedAt = nil
                vm.cancelPendingVerification()
            }
        }

        do {
            try await model.signIn(appleID: vm.appleID,
                                   password: vm.password,
                                   verification: vm.verification) {
                if generation == self.loginGeneration { self.vm.authRetryNotice = true }
            }
            // 从 await 返回后先确认仍是本轮，丢弃取消/重试后迟到的结果。
            guard generation == loginGeneration else { return }
            let account = model.account?.account.appleID ?? vm.appleID
            let team = model.account?.team.name ?? ""
            withAnimation {
                outcome = .success("\(account) · \(team)")
            }
            Task {
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                if generation == self.loginGeneration { dismiss() }
            }
        } catch {
            guard generation == loginGeneration else { return }
            let raw = error.localizedDescription
            // 取消/重试后旧 Task 的取消错误不该覆盖新界面的状态。
            if error is CancellationError || Task.isCancelled { return }
            let message: String
            if raw.contains("验证请求已更新") || raw.contains("验证请求已取消") || raw.contains("验证中断") || raw.contains("登录已结束") {
                message = "验证码请求已刷新，请重新输入一次验证码；账号密码不用改。"
            } else {
                message = raw
            }
            withAnimation {
                outcome = .failure(message)
            }
        }
    }
}