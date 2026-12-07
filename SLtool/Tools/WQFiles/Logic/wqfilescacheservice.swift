import Foundation

/// 缓存清理：扫描每个 App 的 `Library/Caches` 与 `tmp`，只删除目录里的内容，
/// 保留目录本身。逻辑与 WQFiles 一致：
///   1. 先给容器申请 token，再统计/删除；
///   2. 扫描时记录容器身份（设备号 + inode），清理前重新核对；
///   3. 符号链接一律跳过，不跟随；
///   4. 小于 64KB 的条目不出现在列表里。
enum WQFilesCacheService {
    private static let minimumBytes: Int64 = 64 * 1024
    /// 同一进程内复用上次结果；页面返回不重新扫，点「重新扫描」才强制刷新。
    private static var cachedItems: [WQFilesCacheItem]?

    struct PurgeResult {
        var freed: Int64
        var failures: [String]
    }

    /// 扫描缓存占用；调用方应放在后台线程。
    /// onItem 每找到一项就回调一次，界面据此实时插入列表。
    static func scan(apps: [WQFilesSandboxApp],
                     force: Bool = false,
                     onItem: ((WQFilesCacheItem) -> Void)? = nil) -> [WQFilesCacheItem] {
        if !force, let cachedItems {
            cachedItems.forEach { onItem?($0) }
            return cachedItems
        }
        var result: [WQFilesCacheItem] = []
        result.reserveCapacity(apps.count)
        for app in apps {
            autoreleasepool {
                guard let container = WQFilesSandboxService.dataPath(for: app) else { return }
                guard WQFilesSandboxService.grant(container) else { return }

                let attrs = try? FileManager.default.attributesOfItem(atPath: container)
                let device = (attrs?[.systemNumber] as? NSNumber)?.uint64Value ?? 0
                let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0

                let cacheBytes = directorySize(container + "/Library/Caches")
                let tempBytes = directorySize(container + "/tmp")
                guard cacheBytes + tempBytes >= minimumBytes else { return }

                let item = WQFilesCacheItem(bundleID: app.bundleID,
                                            name: app.name,
                                            containerPath: container,
                                            cacheBytes: cacheBytes,
                                            tempBytes: tempBytes,
                                            containerDevice: device,
                                            containerInode: inode)
                result.append(item)
                onItem?(item)
            }
        }
        let sorted = result.sorted { $0.totalBytes > $1.totalBytes }
        cachedItems = sorted
        return sorted
    }

    static func invalidateCache() { cachedItems = nil }

    /// 清理选中的条目；只删除 Caches 与 tmp 里的内容。
    static func clean(_ items: [WQFilesCacheItem]) -> PurgeResult {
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
                guard WQFilesSandboxService.grant(item.containerPath) else {
                    failures.append("\(item.name)：\(WQFilesSandboxService.lastError() ?? "无法申请访问权限")")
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
    static func directorySize(_ path: String) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return 0
        }
        var total: Int64 = 0
        var stack: [String] = [path]
        while let current = stack.popLast() {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: current)) ?? []
            for name in names {
                let child = current + "/" + name
                let attrs = try? FileManager.default.attributesOfItem(atPath: child)
                guard let type = attrs?[.type] as? FileAttributeType else { continue }
                if type == .typeSymbolicLink { continue }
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
