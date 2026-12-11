import Foundation

/// 商店登录引擎（接口层）。
///
/// 真正的 Apple 登录要过 SAP 设备验证：在 WKWebView 里跑一套 WASM 运行时（约 55MB），
/// 由它生成设备证明，再调用 Apple 的 authenticate 接口换 dsid + passwordToken。
/// 该运行时体积大，按用户选择「首次登录时联网下载」，不打包进 App。
///
/// 本文件先定义稳定接口与可配置项；具体的 SAP/WASM 签名与 Apple 鉴权在第二批接入。
/// UI 与下载引擎只依赖这个接口，届时替换实现不影响调用方。
final class StoreAuthEngine {
    static let shared = StoreAuthEngine()
    private init() {}

    /// SAP 运行时下载地址。留空表示用户需要提供；填入后首次登录会下载这套资源。
    /// 资源是一个 zip，内含 sap.wasm / sap-signer.js / unicorn_x86.js / wasm_exec.js / index.html / ADI 库。
    static var sapRuntimeURL: String {
        // 用户提供的稳定托管地址填这里。空串时登录页会明确提示「等待配置下载地址」。
        ""
    }

    /// 运行时解压后的落点（持久，可手动清理）。
    static var sapRuntimeDirectory: URL {
        AppPaths.store.appendingPathComponent("SAPRuntime", isDirectory: true)
    }

    /// 运行时是否已就绪。
    static var runtimeReady: Bool {
        FileManager.default.fileExists(atPath: sapRuntimeDirectory
            .appendingPathComponent("sap.wasm").path)
    }

    /// 登录进度回调文案。
    enum Stage: String {
        case preparing = "准备验证环境"
        case downloading = "下载验证组件（首次约 55MB）"
        case authenticating = "连接 Apple"
        case verifying = "设备验证"
        case twoFactor = "需要验证码"
        case done = "完成"
    }

    enum AuthError: LocalizedError {
        case runtimeNotConfigured
        case invalidCredentials
        case cancelled
        case twoFactorRequired
        case message(String)

        var errorDescription: String? {
            switch self {
            case .runtimeNotConfigured:
                return "登录组件尚未配置下载地址。请在源码的 StoreAuthEngine.sapRuntimeURL 填入稳定的资源地址后重新构建。"
            case .invalidCredentials: return "Apple ID 或密码错误"
            case .cancelled: return "已取消登录"
            case .twoFactorRequired: return "需要输入验证码"
            case .message(let m): return m
            }
        }
    }

    /// 密码 + 2FA 登录。第二批实现 SAP 签名与 Apple 鉴权。
    /// - Parameters:
    ///   - email: Apple ID
    ///   - password: 密码
    ///   - code: 验证码（两步验证时二次提交）
    ///   - onStage: 进度回调
    /// - Returns: 登录成功后的下载账号
    func signIn(email: String, password: String, code: String? = nil,
                onStage: (Stage) -> Void) async throws -> StoreAccount {
        onStage(.preparing)
        guard !Self.sapRuntimeURL.isEmpty else { throw AuthError.runtimeNotConfigured }
        // SAP 运行时下载 + WKWebView 签名 + Apple authenticate 在第二批实现。
        throw AuthError.message("登录引擎正在接入中，请稍后更新版本")
    }
}
