import SwiftUI
import UIKit

/// 系统分享面板：导出证书包后直接弹出来，用户可选「存储到文件」或发给别的 App。
/// 只做分享，不做任何文件改动。
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in
            // sheet 由 SwiftUI 的 isPresented 管理，回调里不需要手动 dismiss
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
