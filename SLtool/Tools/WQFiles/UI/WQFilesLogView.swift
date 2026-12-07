import SwiftUI

/// 访问日志：显示退出/重置/授权检查的结论，方便定位失败原因。
struct WQFilesLogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = WQFilesAccessLog.text

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(SLTheme.background)
            .navigationTitle("访问日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空") {
                        WQFilesAccessLog.clear()
                        text = WQFilesAccessLog.text
                    }
                    .disabled(text == "暂无记录")
                }
            }
            .task { text = WQFilesAccessLog.text }
        }
    }
}
