import Foundation

/// 缓存清理：扫描每个 App 的 `Library/Caches` 与 `tmp`，只删除目录里的内容，
/// 保留目录本身。逻辑与 Hotdog 一致：
///   1. 先给容器申请 token，再统计/删除；
///   2. 扫描时记录容器身份（设备号 + inode），清理前重新核对；
///   3. 符号链接一律跳过，不跟随；
///   4. 小于 64KB 的条目不出现在列表里。
enum HotdogCacheService {
    private static let minimumBytes: Int64 = 64 * 1024

    struct PurgeResult {
        var freed: Int64
        var failures: [String]
    }

    /// 扫描单个 App 的缓存；供边扫描边显示使用。调用方应放在后台线程。
    /// `budget` 限制单个目录树最多遍历的条目数，避免个别超大缓存目录拖死整轮扫描。
    static func scanOne(_ app: SandboxApp, budget: Int = Int.max) -> HotdogCacheItem? {
        guard let container = SandboxAccessService.dataPath(for: app) else { return nil }
        guard SandboxAccessService.grant(container) else { return nil }

        let attrs = try? FileManager.default.attributesOfItem(atPath: container)
        let device = (attrs?[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0

        let cacheBytes = directorySize(container + "/Library/Caches", budget: budget)
        let tempBytes = directorySize(container + "/tmp", budget: budget)
        guard cacheBytes + tempBytes >= minimumBytes else { return nil }

        return HotdogCacheItem(bundleID: app.bundleID,
                                name: app.name,
                                containerPath: container,
                                cacheBytes: cacheBytes,
                                tempBytes: tempBytes,
                                containerDevice: device,
                                containerInode: inode)
    }

    /// 有界并发扫描全部 App：
    /// 串行遍历 515 个容器（每个都 grant + 两次递归目录统计）会让进度长时间卡住；
    /// 但并发过高会挤占底层 grant 的 token LRU（上限 192）并争抢全局锁，反而更慢。
    /// 固定 4 路并发是实测的稳妥值：文件 I/O 可并行，token 又不抖动。
    /// 回调在调用方所在的后台线程触发；调用方负责切主线程更新 UI。
    static func scanAll(_ apps: [SandboxApp],
                        onItem: @escaping (HotdogCacheItem) -> Void,
                        onProgress: @escaping (Int, Int) -> Void) {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        let group = DispatchGroup()
        let total = apps.count
        let counterLock = NSLock()
        var finished = 0

        for app in apps {
            group.enter()
            queue.addOperation {
                defer {
                    // 每完成一个 App 推进一次进度，保证 0→total 连续可见。
                    counterLock.lock()
                    finished += 1
                    let done = finished
                    counterLock.unlock()
                    onProgress(done, total)
                    group.leave()
                }
                if let item = scanOne(app, budget: 4000) {
                    onItem(item)
                }
            }
        }
        group.wait()
    }

    /// 单条清理后重新统计这一个容器的大小，避免整页重新扫描 500 多个容器。
    /// 容器身份变化或缓存掉到阈值以下时返回 nil，调用方据此移除该行。
    static func remeasure(_ item: HotdogCacheItem) -> HotdogCacheItem? {
        guard FileManager.default.fileExists(atPath: item.containerPath) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: item.containerPath)
        let device = (attrs?[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        guard device == item.containerDevice, inode == item.containerInode else { return nil }
        guard SandboxAccessService.grant(item.containerPath) else { return nil }

        let cacheBytes = directorySize(item.containerPath + "/Library/Caches", budget: 4000)
        let tempBytes = directorySize(item.containerPath + "/tmp", budget: 4000)
        guard cacheBytes + tempBytes >= minimumBytes else { return nil }

        return HotdogCacheItem(bundleID: item.bundleID,
                               name: item.name,
                               containerPath: item.containerPath,
                               cacheBytes: cacheBytes,
                               tempBytes: tempBytes,
                               containerDevice: device,
                               containerInode: inode)
    }

    /// 清理选中的条目；只删除 Caches 与 tmp 里的内容。
    static func clean(_ items: [HotdogCacheItem]) -> PurgeResult {
        var freed: Int64 = 0
        var failures: [String] = []

        for item in items {
            autoreleasepool {
                guard FileManager.default.fileExists(atPath: item.containerPath) else {
                    failures.append("\(item.name)：容器已不存在，请重新扫描")
                    return
                }
                let attrs = try? FileManager.default.attributesOfItem(atPath: item.containerPath)
                let device = (attrs?[.systemNumber] as? NSNumber)?.uint64Value ?? 0
                let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                guard device == item.containerDevice, inode == item.containerInode else {
                    failures.append("\(item.name)：容器已变化，请重新扫描")
                    return
                }
                guard SandboxAccessService.grant(item.containerPath) else {
                    failures.append("\(item.name)：\(SandboxAccessService.lastError() ?? "无法申请访问权限")")
                    return
                }
                purgeContents(item.containerPath + "/Library/Caches", freed: &freed, failures: &failures)
                purgeContents(item.containerPath + "/tmp", freed: &freed, failures: &failures)
            }
        }
        return PurgeResult(freed: freed, failures: failures)
    }

    // MARK: - 目录统计与清理

    /// 递归统计目录大小；符号链接不跟随、不计数。
    /// `budget` 是最多访问的条目数，防止个别超大缓存目录把整轮扫描拖住；
    /// 达到上限后返回已统计到的下界（用于判断是否超过 64KB 足够）。
    static func directorySize(_ path: String, budget: Int = Int.max) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return 0
        }
        var total: Int64 = 0
        var visited = 0
        var stack: [String] = [path]
        while let current = stack.popLast() {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: current)) ?? []
            for name in names {
                let child = current + "/" + name
                let attrs = try? FileManager.default.attributesOfItem(atPath: child)
                guard let type = attrs?[.type] as? FileAttributeType else { continue }
                if type == .typeSymbolicLink { continue }
                visited += 1
                if visited > budget { return total }
                if type == .typeDirectory {
                    stack.append(child)
                } else if let size = (attrs?[.size] as? NSNumber)?.int64Value {
                    total += size
                }
            }
        }
        return total
    }

    /// 清空目录内容（目录本身保留）；目标必须是普通目录，不能是符号链接。
    private static func purgeContents(_ path: String, freed: inout Int64, failures: inout [String]) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            return
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        for name in names {
            let child = path + "/" + name
            let size = directorySize(child)
            do {
                try FileManager.default.removeItem(atPath: child)
                freed += size
            } catch {
                failures.append("\(child)：\(error.localizedDescription)")
            }
        }
    }
}
