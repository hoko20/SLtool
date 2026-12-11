import Foundation
import UIKit

/// 商店图标：只在内存里做有上限的 LRU 缓存，不落磁盘。
///
/// 旧版本把每张图标写成 storeIcons/<appID>.png，榜单翻几页就会攒出几百个文件，
/// 图1 里的 Icons 文件夹就是这么来的。现在改成 NSCache（系统内存紧张时会自动回收），
/// 一次使用内复用、杀进程即清零；老文件在首次访问时清理一次。
enum SLStoreIconCache {
    private static let legacyMigrationKey = "SLtool.storeIcons.migratedToMemory"
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    static func clear() {
        cache.removeAllObjects()
    }

    static func cached(appID: String) -> UIImage? {
        cache.object(forKey: key(appID))
    }

    @discardableResult
    static func store(appID: String, image: UIImage) -> Bool {
        let pixels = image.size.width * image.size.height * 4
        cache.setObject(image, forKey: key(appID), cost: Int(max(1, pixels)))
        return true
    }

    /// 纯网络加载：内存命中直接返回，否则下载并放进 LRU，不写任何文件。
    static func load(appID: String, from url: URL) async -> UIImage? {
        clearLegacyDiskIfNeeded()
        if let existing = cached(appID: appID) { return existing }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true,
              let image = UIImage(data: data) else { return nil }
        store(appID: appID, image: image)
        return image
    }

    private static func key(_ appID: String) -> NSString {
        NSString(string: appID)
    }

    /// 老版本遗留的磁盘图标只清一次，避免每次启动都遍历目录。
    private static func clearLegacyDiskIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: legacyMigrationKey) else { return }
        defaults.set(true, forKey: legacyMigrationKey)
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: AppPaths.storeIcons,
                                                      includingPropertiesForKeys: nil) else { return }
        for item in items { try? fm.removeItem(at: item) }
    }
}
