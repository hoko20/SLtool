import Foundation
import SwiftUI

/// 替换文件工具里可选中的一个文件。
struct ReplaceMediaFile: Identifiable, Hashable {
    let path: String
    let name: String
    let relative: String
    let bytes: Int64
    let mtime: TimeInterval
    let origin: String

    var id: String { path }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var dateText: String {
        guard mtime > 0 else { return "" }
        return Self.dateFormatter.string(from: Date(timeIntervalSince1970: mtime))
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()
}

/// 目标 `.aud_tmp` → 源 `.aud / .amr` 的文件替换状态。
/// 源文件可以来自另一个沙盒目录，也可以从文件 App 导入单个文件或 zip / ipa 包。
final class ReplaceFileModel: ObservableObject {
    static let targetSuffixes = [".aud_tmp"]
    static let sourceSuffixes = [".aud", ".amr"]

    @Published var targetDir: String?
    @Published var targetDirTitle = ""
    @Published var targets: [ReplaceMediaFile] = []
    @Published var selectedTarget: String?
    @Published var targetRecursive = false

    @Published var sourceDir: String?
    @Published var sourceDirTitle = ""
    @Published var sources: [ReplaceMediaFile] = []
    @Published var selectedSource: String?
    @Published var recursive = true

    @Published var imported: [ReplaceMediaFile] = []
    @Published var importLog: [String] = []

    @Published var busy = false
    @Published var busyText = ""
    @Published var errorText: String?
    @Published var notice: String?
    @Published var result: ReplaceResult?

    struct ReplaceResult {
        let ok: Bool
        let title: String
        let detail: String
    }

    var selectedTargetFile: ReplaceMediaFile? {
        guard let selectedTarget else { return nil }
        return targets.first { $0.path == selectedTarget }
    }

    var selectedSourceFile: ReplaceMediaFile? {
        guard let selectedSource else { return nil }
        return (sources + imported).first { $0.path == selectedSource }
    }

    var canReplace: Bool {
        !busy && selectedTargetFile != nil && selectedSourceFile != nil
    }

    private var importedRoot: String {
        let docs = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? NSHomeDirectory()
        return (docs as NSString).appendingPathComponent("ReplaceInbox")
    }

    private var inboxDir: String { (importedRoot as NSString).appendingPathComponent("inbox") }
    private var packsDir: String { (importedRoot as NSString).appendingPathComponent("packs") }

    // MARK: - 目录

    func setTargetDirectory(path: String, title: String) {
        let normalized = Self.normalized(path)
        targetDir = normalized
        targetDirTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (normalized as NSString).lastPathComponent
            : title
        selectedTarget = nil
        targets = []
        result = nil
        notice = nil
        errorText = nil
        loadTargets()
    }

    func setSourceDirectory(path: String, title: String) {
        let normalized = Self.normalized(path)
        sourceDir = normalized
        sourceDirTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (normalized as NSString).lastPathComponent
            : title
        selectedSource = nil
        sources = []
        result = nil
        notice = nil
        errorText = nil
        loadSources()
    }

    func loadTargets() {
        guard let dir = targetDir, !busy else { return }
        busy = true
        busyText = "读取目标目录…"
        errorText = nil
        let deep = targetRecursive

        DispatchQueue.global(qos: .userInitiated).async {
            var rows = SLReplaceFileOps.listFiles(atPath: dir,
                                                  suffixes: Self.targetSuffixes,
                                                  recursive: deep)
            var autoDeep = false
            if rows.isEmpty && !deep {
                let deeper = SLReplaceFileOps.listFiles(atPath: dir,
                                                        suffixes: Self.targetSuffixes,
                                                        recursive: true)
                if !deeper.isEmpty {
                    rows = deeper
                    autoDeep = true
                }
            }
            let files = Self.newestFirst(rows, origin: "目标目录")

            DispatchQueue.main.async {
                self.busy = false
                self.targets = files
                if autoDeep { self.targetRecursive = true }
                if files.isEmpty {
                    self.notice = "这个目录里没有 .aud_tmp 文件"
                } else if autoDeep {
                    self.notice = "已在子目录中找到 \(files.count) 个 .aud_tmp"
                }
                if let current = self.selectedTarget,
                   files.contains(where: { $0.path == current }) {
                    // 保留用户已选目标
                } else {
                    self.selectedTarget = files.first?.path
                }
            }
        }
    }

    func loadSources() {
        guard let dir = sourceDir, !busy else { return }
        busy = true
        busyText = "读取源目录…"
        errorText = nil
        let deep = recursive
        let label = sourceDirTitle

        DispatchQueue.global(qos: .userInitiated).async {
            let rows = SLReplaceFileOps.listFiles(atPath: dir,
                                                  suffixes: Self.sourceSuffixes,
                                                  recursive: deep)
            let files = Self.newestFirst(rows, origin: label)

            DispatchQueue.main.async {
                self.busy = false
                self.sources = files
                if files.isEmpty { self.notice = "这个目录里没有 .aud / .amr 文件" }
                if let current = self.selectedSource,
                   !files.contains(where: { $0.path == current }) {
                    self.selectedSource = nil
                }
            }
        }
    }

    func toggleRecursive() {
        recursive.toggle()
        loadSources()
    }

    func toggleTargetRecursive() {
        targetRecursive.toggle()
        loadTargets()
    }

    // MARK: - 导入

    func refreshImported() {
        let root = importedRoot
        DispatchQueue.global(qos: .userInitiated).async {
            try? FileManager.default.createDirectory(atPath: root,
                                                     withIntermediateDirectories: true)
            let rows = SLReplaceFileOps.listFiles(atPath: root,
                                                  suffixes: Self.sourceSuffixes,
                                                  recursive: true)
            let files = Self.newestFirst(rows, origin: "导入")

            DispatchQueue.main.async {
                self.imported = files
                if let current = self.selectedSource,
                   !files.contains(where: { $0.path == current }),
                   !self.sources.contains(where: { $0.path == current }) {
                    self.selectedSource = nil
                }
            }
        }
    }

    /// 导入单文件 / zip / ipa；压缩包只保留里面的 .aud / .amr。
    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty, !busy else { return }
        busy = true
        busyText = "导入文件…"
        errorText = nil
        notice = nil
        result = nil

        let root = importedRoot
        let inbox = inboxDir
        let packs = packsDir

        DispatchQueue.global(qos: .userInitiated).async {
            let fileManager = FileManager.default
            try? fileManager.createDirectory(atPath: root, withIntermediateDirectories: true)
            try? fileManager.createDirectory(atPath: inbox, withIntermediateDirectories: true)
            try? fileManager.createDirectory(atPath: packs, withIntermediateDirectories: true)

            var log: [String] = []
            var audioFound = 0

            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }

                let name = url.lastPathComponent
                let ext = url.pathExtension.lowercased()

                if ext == "zip" || ext == "ipa" {
                    let staged = (inbox as NSString).appendingPathComponent(name)
                    try? fileManager.removeItem(atPath: staged)
                    do {
                        try fileManager.copyItem(at: url, to: URL(fileURLWithPath: staged))
                    } catch {
                        log.append("✗ \(name)：无法读取该包")
                        continue
                    }
                    let base = (name as NSString).deletingPathExtension
                    let destination = (packs as NSString).appendingPathComponent(base)
                    try? fileManager.removeItem(atPath: destination)
                    do {
                        try fileManager.createDirectory(atPath: destination,
                                                        withIntermediateDirectories: true)
                        try fileManager.unzipItem(at: URL(fileURLWithPath: staged),
                                                  to: URL(fileURLWithPath: destination))
                        let rows = SLReplaceFileOps.listFiles(atPath: destination,
                                                              suffixes: Self.sourceSuffixes,
                                                              recursive: true)
                        log.append("✓ \(name)：解出 \(rows.count) 个音频")
                        audioFound += rows.count
                    } catch {
                        log.append("✗ \(name)：解压失败 \(error.localizedDescription)")
                    }
                    try? fileManager.removeItem(atPath: staged)
                } else {
                    let destination = (inbox as NSString).appendingPathComponent(name)
                    try? fileManager.removeItem(atPath: destination)
                    do {
                        try fileManager.copyItem(at: url, to: URL(fileURLWithPath: destination))
                        log.append("✓ \(name)：已导入")
                        audioFound += 1
                    } catch {
                        log.append("✗ \(name)：导入失败")
                    }
                }
            }

            let rows = SLReplaceFileOps.listFiles(atPath: root,
                                                  suffixes: Self.sourceSuffixes,
                                                  recursive: true)
            let files = Self.newestFirst(rows, origin: "导入")

            DispatchQueue.main.async {
                self.busy = false
                self.importLog = log
                self.imported = files
                self.notice = audioFound > 0
                    ? "导入完成，共 \(files.count) 个可选音频"
                    : "没有导入任何音频"
                if let first = files.first, self.selectedSource == nil {
                    self.selectedSource = first.path
                }
            }
        }
    }

    func clearImported() {
        busy = true
        busyText = "清空导入…"
        let root = importedRoot
        DispatchQueue.global(qos: .userInitiated).async {
            if let children = try? FileManager.default.contentsOfDirectory(atPath: root) {
                for child in children {
                    try? FileManager.default.removeItem(atPath: (root as NSString).appendingPathComponent(child))
                }
            }
            DispatchQueue.main.async {
                self.busy = false
                self.imported = []
                self.importLog = []
                self.notice = "已清空导入的文件"
                if let current = self.selectedSource,
                   !self.sources.contains(where: { $0.path == current }) {
                    self.selectedSource = nil
                }
            }
        }
    }

    // MARK: - 覆盖

    func replace() {
        guard let source = selectedSourceFile,
              let target = selectedTargetFile,
              !busy else { return }

        busy = true
        busyText = "正在覆盖 \(target.name)…"
        errorText = nil
        notice = nil
        result = nil

        let sourcePath = source.path
        let targetPath = target.path
        let sourceName = source.name
        let targetName = target.name

        DispatchQueue.global(qos: .userInitiated).async {
            let failure = SLReplaceFileOps.overwriteFile(atPath: targetPath, withFileAt: sourcePath)
            let attrs = SLReplaceFileOps.attributes(atPath: targetPath)

            DispatchQueue.main.async {
                self.busy = false
                if let failure {
                    self.errorText = failure
                    self.result = ReplaceResult(ok: false,
                                                title: "覆盖失败",
                                                detail: "\(sourceName) → \(targetName)\n\(failure)")
                } else {
                    let size = (attrs["size"] as? NSNumber).map {
                        ByteCountFormatter.string(fromByteCount: $0.int64Value, countStyle: .file)
                    } ?? ""
                    self.result = ReplaceResult(ok: true,
                                                title: "已覆盖 \(targetName)",
                                                detail: "来源 \(sourceName)（\(source.sizeText)）\n目标现在 \(size)，文件名保持不变，原文件已自动备份")
                }
                self.loadTargets()
            }
        }
    }

    // MARK: - 工具

    private static func normalized(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "/var" { return "/private/var" }
        if text.hasPrefix("/var/") { return "/private" + text }
        return text
    }

    private static func newestFirst(_ rows: [Any], origin: String) -> [ReplaceMediaFile] {
        rows.compactMap { raw -> ReplaceMediaFile? in
            guard let row = raw as? [String: Any],
                  let path = row["path"] as? String, !path.isEmpty else { return nil }
            let name = row["name"] as? String ?? (path as NSString).lastPathComponent
            let relative = row["relative"] as? String ?? name
            let bytes = (row["bytes"] as? NSNumber)?.int64Value ?? 0
            let mtime = (row["mtime"] as? NSNumber)?.doubleValue ?? 0
            var tag = origin
            if origin == "导入" {
                let parts = relative.components(separatedBy: "/")
                if parts.count >= 3, parts[0] == "packs" { tag = parts[1] }
            }
            return ReplaceMediaFile(path: path,
                                    name: name,
                                    relative: relative,
                                    bytes: bytes,
                                    mtime: mtime,
                                    origin: tag)
        }
        .sorted { a, b in
            if a.mtime != b.mtime { return a.mtime > b.mtime }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}
