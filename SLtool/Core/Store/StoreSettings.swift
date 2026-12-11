import Foundation
import Combine

// MARK: - 商店 / IPA 下载相关设置
//
// 这些设置只服务于「商店获取链」，与签名、容器、续签的设置完全分开。
// 集中放在商店页右上角的设置入口里，用户不用去全局设置里翻。
// 持久化走 Store（Application Support 下的小 JSON），不进钥匙串——
// 这里不含任何凭据，只是地址与偏好。

struct StoreSettings: Codable {
    /// 自定义 SAP 运行时下载地址（zip）。留空表示使用内置默认地址。
    /// 内置默认地址为空时，登录页会提示先配置。
    var runtimeURL = ""

    /// 期望的 zip SHA256（可选）。填了会在下载后严格校验，防篡改/损坏；
    /// 留空则跳过校验（此时仍会校验解压后关键文件是否存在）。
    var runtimeSHA256 = ""

    /// 下载 IPA 时的商店地区（两位码），如 CN / US / JP
    var country = "CN"

    /// 默认平台
    var platform: SLStorePlatform = .iphone

    /// 下载失败自动重试次数
    var retryCount = 2

    /// 单次请求超时（秒）
    var timeoutSeconds = 30

    /// 是否仅在 Wi-Fi 下下载 IPA / 运行时
    var wifiOnly = false

    /// 下载完成后自动用当前签名证书安装
    var autoInstall = true

    /// 校验输入的下载地址是否合法（http/https），避免用户粘贴错格式
    var hasValidRuntimeURL: Bool {
        let text = runtimeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    var trimmedRuntimeURL: String {
        runtimeURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 商店设置的共享仓库。ObservableObject 让设置页与登录页实时联动。
final class StoreSettingsStore: ObservableObject {
    static let shared = StoreSettingsStore()
    private static let storeName = "store-settings"

    @Published var settings: StoreSettings {
        didSet { persist() }
    }

    private init() {
        settings = Store.shared.read(StoreSettings.self, from: Self.storeName) ?? StoreSettings()
    }

    private func persist() {
        Store.shared.write(settings, to: Self.storeName)
    }

    func reset() {
        settings = StoreSettings()
    }
}
