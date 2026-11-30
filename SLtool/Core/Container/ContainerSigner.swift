import Foundation
import SideSign

/// 给容器里的 guest 重新签名。
///
/// LiveContainer 的完整流程是：导入 → dylibify（filetype→MH_DYLIB）→ **用证书重签** → 运行时 dlopen。
/// dylibify 改写了 Mach-O 头部，原先的代码签名立刻失效；dyld 在 dlopen 时会校验签名，
/// 签名不合法就直接失败。所以只 patch 不重签，guest 一定起不来
/// （表现就是闪一下、退出码 1、没有具体错误）。
///
/// 重签用的是**宿主自己的**证书与描述文件——这也是 LiveContainer 的做法
/// （`signWithAppPath:bundleId:NSBundle.mainBundle.bundleIdentifier`）。
/// 这样不会额外占用 App ID 名额，guest 的 entitlements 与宿主一致，AMFI 才会放行。
enum ContainerSigner {
    /// 重签状态写在 LCAppInfo.plist 里，证书换了或首次运行才会重签。
    private static let markerKey = "SLSignMarker"

    /// 确保 guest 已用当前证书签名；已签过则直接返回。
    /// - Parameter fallbackProfile: 包内 embedded.mobileprovision 读不到时的兜底（安装记录里保存的那份）
    static func ensureSigned(bundleURL: URL,
                             account: AccountState,
                             fallbackProfile: Data? = nil) async throws {
        guard let record = CertificateService.shared.stored(), !record.isExpired else {
            throw SLToolError.message("没有可用的签名证书，请先在「账号」里登录并准备证书")
        }
        guard record.teamID == account.team.identifier else {
            throw SLToolError.message("本机证书属于团队 \(record.teamID)，与当前团队 \(account.team.identifier) 不一致，请先刷新证书")
        }

        let marker = "\(record.teamID)-\(record.serial)"
        if appInfoValue(bundleURL: bundleURL, key: markerKey) == marker,
           SLContainerRuntime.isGuestSignatureValid(bundleURL.path) {
            return
        }

        guard let profile = hostProfile(fallback: fallbackProfile) else {
            throw SLToolError.message("读取不到本机描述文件（embedded.mobileprovision），无法为容器应用签名")
        }
        let keyStore = try CertificateService.shared.keyStore(from: record)
        let signer = AppBundleSigner(team: account.team, keyStore: keyStore)

        LogStore.shared.info("容器重签：\(bundleURL.lastPathComponent)")
        try await signer.signApp(at: bundleURL, provisioningProfiles: [profile])

        setAppInfoValue(marker, bundleURL: bundleURL, key: markerKey)
        try? FileManager.default.removeItem(at: bundleURL.appendingPathComponent("LCAppInfo.plist.slbak"))
    }

    /// 宿主自己的描述文件：优先读包内 embedded.mobileprovision，
    /// 读不到时退回安装记录里保存的 profile 数据（两者都是当前生效的那份）。
    private static func hostProfile(fallback: Data?) -> ProvisioningProfile? {
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let profile = try? ProvisioningProfile(data: data) {
            return profile
        }
        if let fallback, let profile = try? ProvisioningProfile(data: fallback) {
            return profile
        }
        return nil
    }

    // MARK: - LCAppInfo.plist 读写

    private static func readAppInfo(bundleURL: URL) -> [String: Any] {
        let url = bundleURL.appendingPathComponent("LCAppInfo.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return [:]
        }
        return plist
    }

    private static func appInfoValue(bundleURL: URL, key: String) -> String? {
        readAppInfo(bundleURL: bundleURL)[key] as? String
    }

    private static func setAppInfoValue(_ value: String, bundleURL: URL, key: String) {
        var plist = readAppInfo(bundleURL: bundleURL)
        plist[key] = value
        let url = bundleURL.appendingPathComponent("LCAppInfo.plist")
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return }
        try? data.write(to: url)
    }
}
