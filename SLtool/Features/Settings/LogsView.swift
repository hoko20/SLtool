import SwiftUI

struct LogsView: View {
    @ObservedObject private var logs = LogStore.shared

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if logs.entries.isEmpty {
                    SLCard {
                        SLEmptyState(icon: "text.alignleft", title: "暂无日志", message: "登录、安装、刷新时会产生记录")
                    }
                } else {
                    ForEach(logs.entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(entry.level.label)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(color(for: entry.level))
                                Text(Self.time(entry.date))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Text(entry.text)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.primary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("清空") { logs.clear() }
                    .disabled(logs.entries.isEmpty)
            }
        }
    }

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .info: return SLTheme.accent
        case .warn: return SLTheme.warning
        case .error: return SLTheme.danger
        }
    }

    private static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }
}