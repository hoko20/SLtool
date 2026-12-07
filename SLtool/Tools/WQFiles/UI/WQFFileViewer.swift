import SwiftUI

/// 打开文件的入口与 WQtool 保持一致，但查看 / 编辑统一交给宿主共享的 FileKit
///（SLFilePreviewView）：文本可编辑保存，图片、视频、plist、SQLite、十六进制只读预览。
struct WQFFileViewer: View {
    let target: FileTarget

    @Environment(\.dismiss) private var dismiss
    @State private var presented = false

    var body: some View {
        Color.clear
            .onAppear { presented = true }
            .fullScreenCover(isPresented: $presented, onDismiss: { dismiss() }) {
                SLFilePreviewView(url: URL(fileURLWithPath: target.path))
            }
    }
}
