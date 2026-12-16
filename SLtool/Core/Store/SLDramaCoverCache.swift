import Foundation
import UIKit

/// 追剧资源封面图缓存：内存 LRU，不落磁盘（避免攒几百个封面文件）。
enum SLDramaCoverCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 100
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()

    static func cached(id: Int) -> UIImage? { cache.object(forKey: key(id)) }

    static func load(id: Int, from url: URL) async -> UIImage? {
        if let hit = cached(id: id) { return hit }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true,
              let image = UIImage(data: data) else { return nil }
        let cost = Int(max(1, image.size.width * image.size.height * 4))
        cache.setObject(image, forKey: key(id), cost: cost)
        return image
    }

    private static func key(_ id: Int) -> NSString { NSString(string: "drama-\(id)") }
}
