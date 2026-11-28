import SwiftUI

struct LogsView: View {
    @ObservedObject private var logs = LogStore.shared

    var body: some View {
        List {
            if logs.entries.isEmpty {
                Section {
                    SLEmptyState(icon: "text.alignleft",
                                 title: "暂无日志",
                                 message: "登录、安装、刷新时会产生记录")
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(logs.entries) { entry in
                        row(entry)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    logs.remove(ids: [entry.id])
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                    .onDelete { offsets in
                        let ids = Set(offsets.map { logs.entries[$0].id })
                        logs.remove(ids: ids)
                    }
                } header: {
                    HStack {
                        Text("最近 \(logs.entries.count) 条")
                        Spacer()
                        Text("左滑删除")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空") { logs.clear() }
                    .disabled(logs.entries.isEmpty)
            }
        }
    }

    private func row(_ entry: LogEntry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(entry.level.label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(color(for: entry.level))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(color(for: entry.level).opacity(0.12), in: Capsule())
                Text(Self.time(entry.date))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Text(entry.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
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