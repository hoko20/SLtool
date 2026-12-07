import SwiftUI

/// WQFiles 工具根视图：与 WQtool 完全一致的「文件 / 工具 / 设置」三页结构。
/// 由宿主工具页以 sheet 打开，向下滑动即可回到 SLtool。
struct WQFilesRootView: View {
    @StateObject private var bookmarks = BookmarkStore()
    @StateObject private var settings = AccessSettings()
    @StateObject private var files = FileListModel()
    @StateObject private var sort = SortPreferences()
    @StateObject private var clipboard = ClipboardStore()

    var body: some View {
        RootTabView()
            .environmentObject(bookmarks)
            .environmentObject(settings)
            .environmentObject(files)
            .environmentObject(sort)
            .environmentObject(clipboard)
    }
}
