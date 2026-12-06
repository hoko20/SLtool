import SwiftUI
import SQLite3
import UIKit

/// SQLite 只读查看：列表、表内容、临时 SQL。
/// 以 SQLITE_OPEN_READONLY 打开，写语句会直接被数据库拒绝，不存在「显示能改但改不了」的假按钮。
struct SLSQLiteView: View {
    let url: URL

    @State private var tables: [String] = []
    @State private var selectedTable: String?
    @State private var columns: [String] = []
    @State private var rows: [[String]] = []
    @State private var query = ""
    @State private var errorText: String?
    @State private var database: OpaquePointer?

    var body: some View {
        List {
            Section {
                if tables.isEmpty {
                    Text("没有可读的表").font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(tables, id: \.self) { table in
                                Button {
                                    selectedTable = table
                                    query = "SELECT * FROM \"\(table)\" LIMIT 200;"
                                    run(query)
                                } label: {
                                    Text(table)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(selectedTable == table ? SLTheme.accent.opacity(0.16) : Color.secondary.opacity(0.10),
                                                    in: Capsule())
                                        .foregroundStyle(selectedTable == table ? SLTheme.accent : Color.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            } header: {
                Text("表与视图")
            }

            Section {
                HStack(spacing: 8) {
                    TextField("SELECT * FROM ...", text: $query)
                        .font(.system(size: 11, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("执行") { run(query) }
                        .font(.system(size: 12, weight: .semibold))
                        .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("只读 SQL")
            } footer: {
                Text("数据库以只读方式打开，UPDATE / DELETE / INSERT 会被拒绝。")
            }

            if let errorText {
                Section {
                    Text(errorText).font(.system(size: 12)).foregroundStyle(SLTheme.danger)
                }
            }

            Section {
                if columns.isEmpty {
                    Text("选一张表或执行一条查询").font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(columns.joined(separator: "  |  "))
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(SLTheme.accent)
                            Divider()
                            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                                Text(row.joined(separator: "  |  "))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            } header: {
                Text(rows.isEmpty ? "结果" : "结果（最多 200 行）")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .task { openAndLoad() }
        .onDisappear {
            if let database { sqlite3_close(database) }
            database = nil
        }
    }

    private func openAndLoad() {
        guard database == nil else { return }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            errorText = handle.map { "无法打开数据库：\(String(cString: sqlite3_errmsg($0)))" }
                ?? "无法打开数据库"
            if let handle { sqlite3_close(handle) }
            return
        }
        database = handle

        var statement: OpaquePointer?
        let sql = "SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name;"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            errorText = String(cString: sqlite3_errmsg(handle))
            return
        }
        defer { sqlite3_finalize(statement) }
        var names: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                names.append(String(cString: text))
            }
        }
        tables = names
        if let first = names.first {
            selectedTable = first
            query = "SELECT * FROM \"\(first)\" LIMIT 200;"
            run(query)
        }
    }

    private func run(_ sql: String) {
        guard let database else { return }
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, trimmed, -1, &statement, nil) == SQLITE_OK else {
            errorText = String(cString: sqlite3_errmsg(database))
            return
        }
        defer { sqlite3_finalize(statement) }
        errorText = nil

        let count = sqlite3_column_count(statement)
        columns = (0..<count).map { index in
            sqlite3_column_name(statement, index).map { String(cString: $0) } ?? "#\(index)"
        }

        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW && result.count < 200 {
            var row: [String] = []
            for index in 0..<count {
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER:
                    row.append(String(sqlite3_column_int64(statement, index)))
                case SQLITE_FLOAT:
                    row.append(String(sqlite3_column_double(statement, index)))
                case SQLITE_TEXT:
                    row.append(sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "")
                case SQLITE_BLOB:
                    row.append("<BLOB \(sqlite3_column_bytes(statement, index)) B>")
                default:
                    row.append("NULL")
                }
            }
            result.append(row)
        }
        rows = result
    }
}

/// 十六进制只读查看，分页读取，几 GB 的二进制也不会一次性进内存。
struct SLHexView: View {
    let url: URL

    private let chunkSize = 2048
    @State private var offset: UInt64 = 0
    @State private var data = Data()
    @State private var jumpText = ""
    @State private var fileSize: UInt64 = 0
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("0x\(String(offset, radix: 16, uppercase: true))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    offset = offset >= UInt64(chunkSize) ? offset - UInt64(chunkSize) : 0
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(offset == 0)
                Button {
                    let next = offset + UInt64(chunkSize)
                    if next < fileSize { offset = next }
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(offset + UInt64(chunkSize) >= fileSize)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            HStack(spacing: 8) {
                TextField("跳转到偏移（十六进制）", text: $jumpText)
                    .font(.system(size: 11, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Button("跳转") {
                    if let value = UInt64(jumpText, radix: 16), value < max(fileSize, 1) {
                        offset = value / UInt64(chunkSize) * UInt64(chunkSize)
                    }
                }
                .font(.system(size: 12, weight: .semibold))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            ScrollView([.horizontal, .vertical]) {
                Text(hexText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(SLTheme.card)

            if let errorText {
                Text(errorText).font(.system(size: 11)).foregroundStyle(SLTheme.danger)
                    .padding(8)
            }
        }
        .background(SLTheme.background)
        .task(id: offset) { load() }
    }

    private var hexText: String {
        guard !data.isEmpty else { return "（空文件）" }
        var lines: [String] = []
        var index = 0
        while index < data.count {
            let end = min(index + 16, data.count)
            let slice = data[index..<end]
            let address = String(format: "%08llX", offset + UInt64(index))
            let hex = slice.map { String(format: "%02X", $0) }.joined(separator: " ")
            let ascii = slice.map { byte -> String in
                (byte >= 32 && byte < 127) ? String(Character(UnicodeScalar(byte))) : "."
            }.joined()
            lines.append("\(address)  \(hex.padding(toLength: 47, withPad: " ", startingAt: 0))  \(ascii)")
            index = end
        }
        return lines.joined(separator: "\n")
    }

    private func load() {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            errorText = "无法读取文件"
            return
        }
        defer { try? handle.close() }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        fileSize = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        do {
            try handle.seek(toOffset: offset)
            data = try handle.read(upToCount: chunkSize) ?? Data()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
