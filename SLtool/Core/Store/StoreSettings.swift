import Foundation
import Combine

// MARK: - 商店 / IPA 下载相关设置
//
// 这些设置只服务于「商店获取链」，与签名、容器、续签的设置完全分开。
// 集中放在商店页右上角的设置入口里，用户不用去全局设置里翻。
// 持久化走 Store（Application Support 下的小 JSON），不进钥匙串——
// 这里不含任何凭据，只是地址与偏好。

struct StoreSettings: Codable {
    /// SAP 运行时 zip 下载地址。默认直接填入内置托管地址，可直接改；不再有「留空=用默认」的隐式逻辑。
    var runtimeURL = StoreAuthEngine.builtinRuntimeURL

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
        let text = trimmedRuntimeURL
        guard !text.isEmpty, let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// 去除首尾空白的地址。设置里默认就是内置地址，不会为空（除非用户手动清空）。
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
        var loaded = Store.shared.read(StoreSettings.self, from: Self.storeName) ?? StoreSettings()
        // 迁移旧版本：过去留空表示用内置地址，且曾存过 SHA256。现在默认地址直接写入、校验字段移除。
        if loaded.runtimeURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            loaded.runtimeURL = StoreAuthEngine.builtinRuntimeURL
        }
        settings = loaded
    }

    private func persist() {
        Store.shared.write(settings, to: Self.storeName)
    }

    func reset() {
        settings = StoreSettings()
    }
}
