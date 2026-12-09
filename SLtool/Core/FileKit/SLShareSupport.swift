import SwiftUI
import UIKit
import ZIPFoundation

/// 系统分享面板的数据载荷。
///
/// 用 `Identifiable` + `.sheet(item:)` 把「要分享的内容」和「面板呈现」绑成同一次
/// 状态更新，保证面板出现时 items 已经就位。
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

/// `UIActivityViewController` 不能直接当 SwiftUI sheet 的 root view controller。
///
/// iOS 26 上直接嵌入时，分享面板会在 activity 列表异步加载完成前渲染，表现就是
/// 「第一次点分享只有一排图标和关闭按钮的空白面板」；长按菜单路径因为菜单先退场、
/// 多了一个 runloop，正好避开了这个窗口，所以看起来只有"点击"会中招。
///
/// 这里用一个空的宿主 VC 承载：等 sheet 呈现事务结束后再 `present` 分享面板。
final class SLShareHostViewController: UIViewController {
    let item: SLShareItem
    var onFinish: (() -> Void)?
    private var didPresent = false

    init(item: SLShareItem) {
        self.item = item
        super.init(nibName: nil, bundle: nil)
        view.backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didPresent else { return }
        didPresent = true
        // 让 SwiftUI 的 sheet 呈现事务先结束，再弹系统面板。
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isBeingDismissed else { return }
            let activity = UIActivityViewController(activityItems: self.item.items,
                                                    applicationActivities: nil)
            let finish = self.onFinish
            activity.completionWithItemsHandler = { _, _, _, _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.presentedViewController != nil {
                        self.dismiss(animated: false) { finish?() }
                    } else {
                        finish?()
                    }
                }
            }
            // iPad / 分屏下必须有锚点，否则会崩溃或贴边显示。
            if let popover = activity.popoverPresentationController {
                popover.sourceView = self.view
                popover.sourceRect = CGRect(x: self.view.bounds.midX,
                                            y: self.view.bounds.midY,
                                            width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
            self.present(activity, animated: false)
        }
    }
}

/// 系统分享面板。
/// 分享前必须先把文件导出到宿主临时目录：其他 App 沙盒内的路径对本进程可见
/// （sandbox token），但分享扩展进程没有 token，直接分享原始路径会失败。
struct SLShareSheet: UIViewControllerRepresentable {
    let item: SLShareItem
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> SLShareHostViewController {
        let host = SLShareHostViewController(item: item)
        // 先取出局部值，避免转义闭包隐式捕获整个 representable。
        let dismissAction = dismiss
        let sharedItem = item
        // 分享完成 / 取消后统一清理临时副本并关掉这层空宿主。
        // 不依赖 .onDisappear：宿主被 present 覆盖时的生命周期时机不稳定。
        host.onFinish = {
            DispatchQueue.main.async {
                sharedItem.cleanup?()
                dismissAction()
            }
        }
        return host
    }

    func updateUIViewController(_ controller: SLShareHostViewController, context: Context) {}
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
