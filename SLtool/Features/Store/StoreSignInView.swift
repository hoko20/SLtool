import SwiftUI

/// 商店账号登录页：Apple ID 密码 + 两步验证码。
/// 与签名账号登录（SignInView）完全独立：这里拿的是商店会话（dsid/passwordToken）。
struct StoreSignInView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = StoreAccountStore.shared

    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var showingCodeField = false
    @State private var busy = false
    @State private var stage: String?
    @State private var errorMessage: String?
    /// 重登/验证码场景：预填同一 Apple ID 与已保存的密码，避免用户重复输入。
    private let prefill: StoreAccount?

    init(prefill: StoreAccount? = nil) {
        self.prefill = prefill
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    noteCard
                    formCard
                    if let errorMessage {
                        SLCard {
                            Text(errorMessage).font(.system(size: 12)).foregroundStyle(SLTheme.danger)
                        }
                    }
                    if StoreAuthEngine.sapRuntimeURL.isEmpty {
                        SLCard {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(SLTheme.warning)
                                    Text("尚未配置验证组件地址").font(.system(size: 12, weight: .semibold))
                                }
                                Text("请到「商店 → 右上角设置 → 验证组件」填写 zip 直链后再登录。")
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                        }
                    } else if !StoreAuthEngine.runtimeReady {
                        SLCard {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.down.circle").foregroundStyle(SLTheme.warning)
                                Text("首次登录会下载约 55MB 的验证组件，请保持网络稳定。")
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(18)
            }
            .background(SLTheme.background)
            .navigationTitle("登录下载账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                guard let prefill else { return }
                email = prefill.id
                password = prefill.password
            }
        }
    }

    private var noteCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill").foregroundStyle(SLTheme.accent)
                    Text("这是下载账号").font(.system(size: 13, weight: .semibold))
                }
                Text("用于从 Apple 商店搜索、下载 IPA。与「设置 → 账号与授权」里的签名账号是两套独立体系，互不干扰。登录一次长期复用，不容易过期。登录后可到「管理账号 → 导出凭证文件」备份，换机或重装时导入即可免验证码恢复登录态。")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var formCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 14) {
                field(title: "Apple ID", text: $email, placeholder: "name@example.com", keyboard: .emailAddress)
                field(title: "密码", text: $password, placeholder: "密码", secure: true)

                if showingCodeField {
                    field(title: "验证码", text: $code, placeholder: "两步验证码", keyboard: .numberPad)
                }

                if let stage {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.7)
                        Text(stage).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }

                Button {
                    Task { await signIn() }
                } label: {
                    HStack {
                        Spacer()
                        if busy { ProgressView().tint(.white) }
                        else { Text(showingCodeField ? "验证并登录" : "登录").font(.system(size: 14, weight: .semibold)) }
                        Spacer()
                    }
                    .padding(.vertical, 11)
                    .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(busy || email.isEmpty || password.isEmpty)
            }
        }
    }

    private func field(title: String, text: Binding<String>, placeholder: String,
                       secure: Bool = false, keyboard: UIKeyboardType = .default) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            Group {
                if secure { SecureField(placeholder, text: text) }
                else { TextField(placeholder, text: text) }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(keyboard)
            .font(.system(size: 13))
            .padding(11)
            .background(SLTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func signIn() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let account = try await StoreAuthEngine.shared.signIn(
                email: email, password: password,
                code: showingCodeField ? code : nil,
                onStage: { s in stage = s.rawValue }
            )
            try store.upsert(account)
            model.banner = "下载账号登录成功"
            dismiss()
        } catch StoreAuthEngine.AuthError.twoFactorRequired {
            showingCodeField = true
            stage = nil
        } catch {
            errorMessage = error.localizedDescription
            stage = nil
        }
    }
}
