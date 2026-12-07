import SwiftUI
import UIKit
import ZIPFoundation

/// 系统分享面板。分享前必须先把文件导出到宿主临时目录：
/// 其他 App 沙盒内的路径对本进程可见（sandbox token），但分享扩展进程没有 token，
/// 直接分享原始路径会失败，和 WQFiles 的处理方式一致。
struct SLShareSheet: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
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
