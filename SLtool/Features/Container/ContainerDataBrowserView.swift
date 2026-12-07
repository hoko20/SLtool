import SwiftUI

/// 容器应用的数据文件夹。
/// 直接复用共享的 SLFileBrowserView（只读模式），不再维护第二套目录列表。
struct ContainerDataBrowserView: View {
    let app: ContainerApp

    @Environment(\.dismiss) private var dismiss

    private var root: URL? {
        ContainerManager.shared.dataDirectory(for: app)
    }

    var body: some View {
        Group {
            if let root {
                NavigationStack {
                    SLFileBrowserView(root: root,
                                      title: "数据文件夹",
                                      allowsEditing: false,
                                      onClose: { dismiss() })
                }
            } else {
                NavigationStack {
                    SLEmptyState(icon: "folder.badge.questionmark",
                                 title: "还没有数据容器",
                                 message: "数据目录会在第一次启动这个应用时创建。先回列表点一次「启动」。")
                        .navigationTitle("数据文件夹")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("完成") { dismiss() }
                            }
                        }
                }
            }
        }
    }
}
