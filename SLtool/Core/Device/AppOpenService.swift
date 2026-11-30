import Foundation
import UIKit

/// 按 Bundle ID 打开已安装应用。
/// SideStore 用 installedApp.openAppURL（本质也是 scheme），但 scheme 依赖目标 App 注册
/// 对应 URL Type，很多 IPA 没有。这里优先用私有 LSApplicationWorkspace 按 bundleID 打开，
/// 失败再回退到 scheme，最后才提示去桌面手动打开。
enum AppOpenService {
    static func open(bundleID: String) -> Bool {
        if openViaWorkspace(bundleID: bundleID) { return true }
        guard let url = URL(string: "\(bundleID)://"),
              UIApplication.shared.canOpenURL(url) else { return false }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        return true
    }

    private static func openViaWorkspace(bundleID: String) -> Bool {
        guard let workspace = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
              let instance = workspace.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject else {
            return false
        }
        let selector = NSSelectorFromString("openApplicationWithBundleID:")
        guard instance.responds(to: selector) else { return false }
        // openApplicationWithBundleID: 返回 BOOL，用 unsafeBitCast 调用避免直接引用私有 API
        typealias OpenFn = @convention(c) (AnyObject, Selector, NSString?) -> Bool
        let impl = instance.method(for: selector)
        let fn = unsafeBitCast(impl, to: OpenFn.self)
        return fn(instance, selector, bundleID as NSString)
    }
}
