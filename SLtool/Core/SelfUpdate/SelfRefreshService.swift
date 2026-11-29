import Foundation
import UIKit

/// 自身重装：安装前暂存新记录，重启后确认 bundlePath 变了才算生效。
/// 做法与 SideStore 的 StagedSelfReinstall 一致。
enum SelfRefreshService {
    private struct Staged: Codable {
        var record: InstalledApp
        var lastBundlePath: String
    }

    private static var stagingURL: URL {
        AppPaths.support.appendingPathComponent("staged-self.json")
    }

    static func stage(_ record: InstalledApp) {
        let staged = Staged(record: record, lastBundlePath: Bundle.main.bundlePath)
        guard let data = try? JSONEncoder.sl.encode(staged) else { return }
        try? data.write(to: stagingURL, options: .atomic)
        LogStore.shared.info("已暂存自身续签信息，等待重启生效")
    }

    /// 启动时调用：只有 bundle 路径变了（说明真的被替换过）才确认
    static func takeReconciled() -> InstalledApp? {
        guard let data = try? Data(contentsOf: stagingURL) else { return nil }
        defer { try? FileManager.default.removeItem(at: stagingURL) }

        guard let staged = try? JSONDecoder.sl.decode(Staged.self, from: data) else { return nil }
        guard staged.lastBundlePath != Bundle.main.bundlePath else {
            LogStore.shared.info("自身续签未完成（包路径未变化）")
            return nil
        }
        LogStore.shared.info("自身续签已生效：\(staged.record.version)")
        return staged.record
    }

    /// 重装自己时 installd 需要前台进程让位，否则会一直挂起
    @MainActor
    static func suspendToHomeScreen() {
        UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
    }
}