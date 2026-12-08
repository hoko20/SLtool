import SwiftUI

/// 共享沙盒能力的访问日志：显示重置/授权/检查的结论，方便定位失败原因。
/// 设置页的检查中心与任意工具都可直接复用，不再属于 WQFiles 私有 UI。
struct SandboxAccessLogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = SandboxAccessLog.text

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
                        SandboxAccessLog.clear()
                        text = SandboxAccessLog.text
                    }
                    .disabled(text == "暂无记录")
                }
            }
            .task { text = SandboxAccessLog.text }
        }
    }
}
