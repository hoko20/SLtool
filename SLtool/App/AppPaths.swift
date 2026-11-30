import Foundation

/// 应用私有目录。所有数据都放在 App 沙盒内，不依赖 App Group。
enum AppPaths {
    private static let rootName = "SLtool"

    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(rootName, isDirectory: true)
    }

    /// 缓存的 IPA，用于刷新时重签
    static var ipaCache: URL { support.appendingPathComponent("IPAs", isDirectory: true) }

    /// 刷新时复用的已解包目录
    static var staging: URL { support.appendingPathComponent("Staging", isDirectory: true) }

    /// 容器应用库（已解包的应用）
    static var container: URL { support.appendingPathComponent("Container", isDirectory: true) }

    /// 解包、重签过程中的临时目录
    static var work: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(rootName, isDirectory: true)
    }

    /// 系统缓存目录（网络/图片等）
    static var caches: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    /// 交给 minimuxer 的 docs 路径（DDI 镜像会下载到这里）
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    @discardableResult
    static func prepare() -> Bool {
        var ok = true
        for url in [support, ipaCache, container, staging, work] {
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                ok = false
            }
        }
        return ok
    }

    static func sizeOfDirectory(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: url,
                                                              includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }
}