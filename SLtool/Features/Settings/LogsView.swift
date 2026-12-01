import SwiftUI
import UIKit

struct LogsView: View {
    @ObservedObject private var logs = LogStore.shared

    private enum Tab: String, CaseIterable {
        case all = "全部"
        case container = "容器报错"
    }

    @State private var tab: Tab = .all
    @State private var detail: LogEntry?

    /// 当前 tab 展示的记录。容器报错固定只显示最新 5 条，
    /// 完整历史仍在「全部」里（总量 100 条，日志页不再无限增长）。
    private var shown: [LogEntry] {
        tab == .container ? logs.containerErrors : logs.entries
    }

    var body: some View {
        List {
            Section {
                Picker("分类", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
            }

            if shown.isEmpty {
                Section {
                    SLEmptyState(icon: tab == .container ? "exclamationmark.triangle" : "text.alignleft",
                                 title: tab == .container ? "暂无容器报错" : "暂无日志",
                                 message: tab == .container
                                     ? "容器应用启动失败时会自动记录在这里（最多显示最新 5 条）"
                                     : "登录、安装、刷新时会产生记录")
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(shown) { entry in
                        row(entry)
                            .contentShape(Rectangle())
                            .onTapGesture { detail = entry }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    logs.remove(ids: [entry.id])
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    HStack {
                        Text(tab == .container
                             ? "最近 \(shown.count) 条容器报错"
                             : "最近 \(shown.count) 条")
                        Spacer()
                        Text("左滑删除 · 点击查看全文")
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
        .sheet(item: $detail) { entry in
            detailView(entry)
        }
    }

    @ViewBuilder
    private func detailView(_ entry: LogEntry) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        Text(entry.level.label)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(color(for: entry.level))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(color(for: entry.level).opacity(0.12), in: Capsule())
                        Text(entry.category.label)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(SLTheme.accent.opacity(0.12), in: Capsule())
                        Text(Self.time(entry.date))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text(entry.text)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .background(SLTheme.background)
            .navigationTitle("日志详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = entry.text
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                }
            }
            .presentationDetents([.medium, .large])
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
                if entry.category == .container {
                    Text("容器")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(SLTheme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(SLTheme.accent.opacity(0.12), in: Capsule())
                }
                Text(Self.time(entry.date))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Text(entry.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                // 容器诊断里带整段启动快照，列表里只露前几行，点开看全文
                .lineLimit(tab == .container ? 5 : nil)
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
