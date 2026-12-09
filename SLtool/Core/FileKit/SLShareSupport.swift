import SwiftUI
import UIKit
import ZIPFoundation

/// 系统分享面板的数据载荷。
///
/// 用 `Identifiable` + `.sheet(item:)` 把「要分享的内容」和「面板呈现」绑成同一次
/// 状态更新，这是修复「第一次点击分享面板空白、关闭后再点才正常」的关键：
/// 旧写法是 `.sheet(isPresented:)` + 独立的 `@State shareItems`，面板首次呈现时
/// `makeUIViewController` 捕获到的还是尚未赋值的空数组，`UIActivityViewController`
/// 拿到空 items 就是截图里那样只有图标和关闭按钮的空白面板；关闭后 SwiftUI 用
/// 更新后的快照重建，第二次才正常。改成 item 绑定后，呈现时数据必定已就位。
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

/// 系统分享面板。
/// 分享前必须先把文件导出到宿主临时目录：其他 App 沙盒内的路径对本进程可见
/// （sandbox token），但分享扩展进程没有 token，直接分享原始路径会失败。
struct SLShareSheet: UIViewControllerRepresentable {
    let item: SLShareItem

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: item.items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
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
