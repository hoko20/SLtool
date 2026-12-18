import Foundation

/// 识别「App 被卸载后重装」并清理 Keychain 里上一个安装的账号。
///
/// iOS 卸载 App 只清沙盒，Keychain 会保留。所以重装后「登录 Apple ID」页还会
/// 出现上一个安装的保险库账号——用户会以为软件没删干净。
///
/// 做法：UserDefaults（随沙盒删除）和 Keychain 各存一个安装 ID。
/// 两边不一致（Keychain 有、沙盒没有）就是重装，清掉账号保险库和密码；
/// 证书是故意保留的——重装后复用原证书，避免再占一个 Apple 证书名额。
enum InstallIdentity {
    private static let key = "install.instanceID"

    static func reconcileKeychain() {
        let defaults = UserDefaults.standard
        let current = defaults.string(forKey: key)
        let vaultID = AccountVault.installID()

        var installID: String
        let supportExists = FileManager.default.fileExists(atPath: AppPaths.support.path)
        let legacyReinstall = current == nil
            && vaultID == nil
            && !AccountVault.all().isEmpty
            && !supportExists   // 老版本没存安装 ID；沙盒目录不在 ⇒ 是重装

        // 只有沙盒数据目录也消失了，才算真正的「卸载重装」。
        // 覆盖安装更新时 Application Support 仍在；此时即便 UserDefaults 的安装 ID
        // 丢失/漂移（系统清理偏好、升级写入失败），也绝不能清空保险库和密码——
        // 否则用户「上次登录过、这次更新后」凭据全没，自动续期随之失效，
        // 表现就是账号还在（从授权文件恢复）、但显示未保存密码/已保存账号 0。
        if let vaultID, (current ?? "") != vaultID, !supportExists {
            // 沙盒被清空、Keychain 还留着上一个安装的数据 ⇒ 重装
            AccountVault.clearAll()
            CredentialVault.clear()
            installID = UUID().uuidString
            LogStore.shared.info("检测到重新安装：已清理上一个安装残留的账号凭据（证书保留用于续签）")
        } else if legacyReinstall {
            // 0.6.112 及更早没有安装标记；升级后第一次启动时用「沙盒目录是否存在」
            // 区分「覆盖更新」和「卸载重装」。更新会保留 Application Support，
            // 重装则是全新的空沙盒。
            AccountVault.clearAll()
            CredentialVault.clear()
            installID = UUID().uuidString
            LogStore.shared.info("检测到重新安装（旧版本无安装标记）：已清理残留账号凭据")
        } else {
            installID = current ?? vaultID ?? UUID().uuidString
        }
        defaults.set(installID, forKey: key)
        AccountVault.setInstallID(installID)
    }
}
