import SwiftUI
import UIKit
import ZIPFoundation

/// 系统分享面板的数据载荷（保留 Identifiable，兼容以 `.sheet(item:)` 呈现的旧入口）。
struct SLShareItem: Identifiable {
    let id = UUID()
    let items: [Any]
    /// 面板消失后要执行的清理（删除 SLShareExport 导出的临时副本）；无需清理时传 nil
    var cleanup: (() -> Void)?

    init(_ items: [Any], cleanup: (() -> Void)? = nil) {
        self.items = items
        self.cleanup = cleanup
    }
}

/// 系统分享面板呈现器。
///
/// 之前把 `UIActivityViewController` 包在 SwiftUI `.sheet` 的空宿主 VC 里再 present。
/// 当入口本身就在另一层 sheet 里（文件预览页、音频试听页）时，会形成
/// 「sheet 套 sheet 再套 activity」的多层模态：分享面板在呈现事务还没结束时渲染，
/// iOS 26 上 activity 列表的异步发现没回来，首次就是空白面板；第二次因为系统缓存了
/// 扩展发现结果才正常。长按菜单从单层页面触发，所以一直正常。
///
/// 这里改成从「当前最顶层、已经稳定呈现的 UIViewController」直接 present，
/// 所有入口（列表 / 长按菜单 / 预览页 / 试听页 / 证书）走同一条路径，
/// 分享面板永远是单层模态，从根上消除首次空白的时序竞争。
enum SLSharePresenter {
    /// 不标注 @MainActor：调用点里有同步的非隔离函数（证书导出、音频分享、
    /// Button action），直接标注会让那些调用点编译失败。
    /// 这里内部用 DispatchQueue.main.async 保证 UI 操作在主线程，
    /// 同时把呈现推到下一个 runloop，等调用方的 sheet 呈现事务结束。
    static func present(_ item: SLShareItem) {
        DispatchQueue.main.async {
            guard let top = topViewController() else {
                item.cleanup?()
                return
            }
            // 已有分享面板在显示时忽略重复触发（异步导出期间快速连点会撞上），
            // 否则会把 activity present 到另一个 activity 上。
            if top is UIActivityViewController || top.presentedViewController is UIActivityViewController {
                item.cleanup?()
                return
            }
            let activity = UIActivityViewController(activityItems: item.items,
                                                    applicationActivities: nil)
            let cleanup = item.cleanup
            activity.completionWithItemsHandler = { _, _, _, _ in
                DispatchQueue.main.async { cleanup?() }
            }
            // iPad / 分屏下必须有锚点，否则会崩溃或贴边显示。
            if let popover = activity.popoverPresentationController {
                popover.sourceView = top.view
                popover.sourceRect = CGRect(x: top.view.bounds.midX,
                                            y: top.view.bounds.midY,
                                            width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
            top.present(activity, animated: true)
        }
    }

    /// 取当前前台场景里最顶层的可见 VC：递归穿过 presented / 导航栈 / TabBar。
    /// 只在主线程调用（由 present 的 DispatchQueue.main.async 保证）。
    private static func topViewController(base: UIViewController? = nil) -> UIViewController? {
        let root: UIViewController?
        if let base {
            root = base
        } else {
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            root = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
                ?? scene?.windows.first?.rootViewController
        }
        guard let root else { return nil }
        if let presented = root.presentedViewController {
            return topViewController(base: presented)
        }
        if let nav = root as? UINavigationController, let top = nav.topViewController {
            return topViewController(base: top)
        }
        if let tab = root as? UITabBarController, let selected = tab.selectedViewController {
            return topViewController(base: selected)
        }
        return root
    }
}

/// 系统分享面板（旧入口兼容用）。
///
/// 新的分享入口请使用 `SLSharePresenter.present(_:)` 直接呈现，避免多层 sheet 嵌套。
/// 这个 representable 只留给暂时还没迁移的 `.sheet(item:)` 调用点。
struct SLShareSheet: UIViewControllerRepresentable {
    let item: SLShareItem

    func makeUIViewController(context: Context) -> UIViewController {
        let host = UIViewController()
        host.view.backgroundColor = .clear
        // 等 sheet 呈现事务结束后再 present 系统面板。
        Task { @MainActor [weak host] in
            guard let host, !host.isBeingDismissed else {
                item.cleanup?()
                return
            }
            SLSharePresenter.present(item)
        }
        return host
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

enum SLShareExport {
    /// 复制/打包到 `Temporary/SLtool/Share/<uuid>`，返回可安全分享的副本。
    static func prepare(_ urls: [URL]) -> [URL] {
        let fm = FileManager.default
        let folder = AppPaths.work
            .appendingPathComponent("Share", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)

        var result: [URL] = []
        for url in urls {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let name = url.lastPathComponent.isEmpty ? "文件" : url.lastPathComponent
            do {
                if isDirectory {
                    let zip = folder.appendingPathComponent(name).appendingPathExtension("zip")
                    try fm.zipItem(at: url, to: zip, shouldKeepParent: true)
                    result.append(zip)
                } else {
                    let target = folder.appendingPathComponent(name)
                    try fm.copyItem(at: url, to: target)
                    result.append(target)
                }
            } catch {
                // 单个文件失败不影响其他文件。
            }
        }
        return result
    }

    static func clean(_ urls: [URL]) {
        guard let first = urls.first else { return }
        try? FileManager.default.removeItem(at: first.deletingLastPathComponent())
    }
}
