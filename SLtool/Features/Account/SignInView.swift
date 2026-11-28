import SwiftUI
import SideSign

@MainActor
final class SignInViewModel: ObservableObject {
    @Published var appleID = ""
    @Published var password = ""
    @Published var loading = false
    @Published var error: String?
    @Published var twoFactor: TwoFactorRequest?
    @Published var code = ""

    private var continuation: CheckedContinuation<TwoFactorResponse, Error>?

    var verification: DeveloperPortal.VerificationHandler {
        { [weak self] request in
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TwoFactorResponse, Error>) in
                Task { @MainActor in
                    self?.continuation = continuation
                    self?.twoFactor = request
                    self?.code = ""
                }
            }
        }
    }

    func respond(_ response: TwoFactorResponse) {
        continuation?.resume(returning: response)
        continuation = nil
        twoFactor = nil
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
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm = SignInViewModel()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    intro

                    if vm.twoFactor == nil {
                        credentialsForm
                    } else {
                        twoFactorForm
                    }

                    if let error = vm.error {
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundStyle(SLTheme.danger)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(SLTheme.danger.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(20)
            }
            .background(SLTheme.background)
            .navigationTitle("登录 Apple ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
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
        }
    }

    private var credentialsForm: some View {
        VStack(spacing: 12) {
            field(title: "Apple ID", text: $vm.appleID, isSecure: false)
            field(title: "密码", text: $vm.password, isSecure: true)

            SLPrimaryButton(title: vm.loading ? "登录中…" : "登录",
                            systemImage: vm.loading ? nil : "arrow.right.circle.fill",
                            enabled: !vm.loading) {
                Task { await signIn() }
            }
            .padding(.top, 4)
        }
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
        }
    }

    private var twoFactorForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("双重验证")
                .font(.system(size: 17, weight: .semibold))
            Text(hint)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField("验证码", text: $vm.code)
                    .keyboardType(.numberPad)
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .padding(12)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                Button("提交") {
                    vm.respond(.verificationCode(vm.code.trimmingCharacters(in: .whitespaces)))
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .disabled(vm.code.isEmpty)
            }

            HStack(spacing: 10) {
                Button("受信任设备") { vm.respond(.requestTrustedDevice) }
                if let phone = vm.phoneNumbers.first {
                    Button("短信 \(phone.number.suffix(4))") {
                        vm.respond(.requestSMS(phoneID: phone.id))
                    }
                }
                Spacer()
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.top, 4)

            Button("取消登录", role: .destructive) {
                vm.respond(.cancel)
                vm.error = "已取消双重验证"
            }
            .font(.system(size: 13))
        }
    }

    private var hint: String {
        guard let request = vm.twoFactor else { return "" }
        switch request {
        case .trustedDevice: return "已在受信任设备上弹出确认，请批准后继续。"
        case .sms, .voice: return "验证码已发送，请输入 6 位验证码。"
        case .selectDeliveryMethod: return "请选择验证方式，或直接输入设备上显示的验证码。"
        }
    }

    private func signIn() async {
        guard !vm.loading else { return }
        vm.loading = true
        vm.error = nil
        defer { vm.loading = false }

        do {
            try await model.signIn(appleID: vm.appleID,
                                   password: vm.password,
                                   verification: vm.verification)
            dismiss()
        } catch {
            vm.error = error.localizedDescription
        }
    }
}