import SwiftUI
import UniformTypeIdentifiers

/// 用 sheet 承载的系统文件选择器。
/// 直接在同一视图上挂 .fileImporter + .sheet 会互相顶掉，导致点了没反应。
struct DocumentPicker: UIViewControllerRepresentable {
    var types: [UTType] = [.data]
    /// true 会先整份复制到临时目录（小文件更安全）；大文件应传 false，直接读原地址，避免多一次拷贝
    var asCopy: Bool = true
    /// 是否需要多选；模块导入一次可以选多个 dylib
    var allowsMultiple = false
    var onPick: (URL) -> Void
    /// 设置后优先回调这里（一次拿到全部选择）
    var onPickMultiple: (([URL]) -> Void)? = nil

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: asCopy)
        picker.allowsMultipleSelection = allowsMultiple
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onPickMultiple: onPickMultiple)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        private let onPickMultiple: (([URL]) -> Void)?

        init(onPick: @escaping (URL) -> Void, onPickMultiple: (([URL]) -> Void)?) {
            self.onPick = onPick
            self.onPickMultiple = onPickMultiple
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let onPickMultiple {
                onPickMultiple(urls)
                return
            }
            guard let url = urls.first else { return }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {}
    }
}