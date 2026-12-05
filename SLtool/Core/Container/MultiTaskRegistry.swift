import Foundation
import UIKit

/// 多窗口进程登记表。
///
/// 多窗口是用 `LiveProcess.appex` 为同一个应用另起一个独立进程，机制和
/// LiveContainer 的多任务一致：每个窗口是一份**完整**的 guest 运行时
/// （dyld 映射 + 框架 + 应用自己的堆）。切到后台时系统只会把它挂起，
/// 内存不会释放；一旦整机内存紧张，系统直接按 jetsam 杀掉，用户进度就没了。
///
/// 所以这里做的不是"让它更省电"，而是让它**有上限、能被回收**：
///   1. 同时最多 `maxConcurrent` 个窗口，超出直接拒绝并提示；
///   2. 主 App 收到内存警告时立刻结束全部窗口，把内存还回去；
///   3. 启动前先清理已经死掉的 pid，避免表越攒越大 / 误判已达上限；
///   4. 记录持久化，重启 App 后仍能认领并结束后台残留进程。
@MainActor
final class MultiTaskRegistry {
    static let shared = MultiTaskRegistry()

    struct Entry: Codable, Identifiable, Equatable {
        var bundleID: String
        var name: String
        var pid: Int32
        var startedAt: Date

        var id: String { "\(bundleID)#\(pid)" }
    }

    /// 同时最多几个窗口。每个窗口 200MB 起步，再多普通设备扛不住。
    /// 由设置页的「窗口上限」（1...4）控制，这里只做范围夹取。
    static var maxConcurrent: Int {
        min(4, max(1, AppModel.shared.settings.multiTaskLimit))
    }

    private let storeKey = "multiTask.windows"
    private(set) var entries: [Entry] = []

    private init() {
        load()
        prune()
    }

    // MARK: - 查询

    /// 仍然活着的窗口（顺便把已退出的从表里摘掉）
    func liveEntries() -> [Entry] {
        prune()
        return entries
    }

    func entries(forBundleID bundleID: String) -> [Entry] {
        liveEntries().filter { $0.bundleID == bundleID }
    }

    // MARK: - 生命周期

    /// 登记一个新窗口。超出上限时抛错，由调用方提示用户先关掉一个。
    func register(bundleID: String, name: String, pid: Int32) throws {
        prune()
        // 同一应用只允许一个窗口：两个进程共享同一个 Data 容器，既浪费内存也容易写坏数据。
        guard !entries.contains(where: { $0.bundleID == bundleID }) else {
            throw SLToolError.message("「\(name)」已经有一个独立窗口在运行。同一个应用只允许开一个多窗口（每个窗口约 200MB）。")
        }
        guard entries.count < Self.maxConcurrent else {
            throw SLToolError.message("最多同时开 \(Self.maxConcurrent) 个窗口（每个窗口都会常驻一份运行时）。请先结束一个：设置 - 容器 - 多窗口。")
        }
        entries.append(Entry(bundleID: bundleID,
                             name: name,
                             pid: pid,
                             startedAt: Date()))
        save()
        LogStore.shared.info("多窗口已登记：\(name)（pid \(pid)），当前 \(entries.count) 个")
    }

    /// 结束指定窗口。用 SIGKILL：guest 可能卡在 dlopen 或死循环里，
    /// SIGTERM 不一定会被它处理，进程会赖着不退。
    func terminate(_ entry: Entry) {
        kill(entry.pid, SIGKILL)
        entries.removeAll { $0.id == entry.id }
        save()
        LogStore.shared.info("已结束多窗口：\(entry.name)（pid \(entry.pid)）")
    }

    func terminate(bundleID: String) {
        for entry in entries(forBundleID: bundleID) {
            terminate(entry)
        }
    }

    /// 内存警告 / 用户手动清理时调用
    func terminateAll() {
        guard !entries.isEmpty else { return }
        for entry in entries {
            kill(entry.pid, SIGKILL)
        }
        LogStore.shared.info("已结束全部 \(entries.count) 个多窗口进程")
        entries.removeAll()
        save()
    }

    // MARK: - 内部

    /// 清掉已经退出的进程。`kill(pid, 0)` 只做存在性探测，不发送信号。
    func prune() {
        let alive = entries.filter { kill($0.pid, 0) == 0 || errno == EPERM }
        if alive.count != entries.count {
            LogStore.shared.info("清理了 \(entries.count - alive.count) 个已退出的多窗口记录")
            entries = alive
            save()
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        entries = list
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        UserDefaults.standard.set(data, forKey: storeKey)
    }
}
