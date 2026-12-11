import Foundation
import UIKit

/// 商店图标缓存。落在 AppPaths.storeIcons，属「可手动清理、删了会重新下载」那一类。
enum SLStoreIconCache {
    static func fileURL(for appID: String) -> URL {
        let safe = appID.filter { $0.isASCII && ($0.isNumber || $0.isLetter) }
        return AppPaths.storeIcons.appendingPathComponent("\(safe).png")
    }

    static func cached(appID: String) -> UIImage? {
        let url = fileURL(for: appID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    @discardableResult
    static func store(appID: String, image: UIImage) -> Bool {
        guard let data = image.pngData() else { return false }
        return (try? data.write(to: fileURL(for: appID), options: .atomic)) != nil
    }

    /// 下载并缓存图标；失败返回 nil，UI 用占位图。
    static func load(appID: String, from url: URL) async -> UIImage? {
        if let existing = cached(appID: appID) { return existing }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true,
              let image = UIImage(data: data) else { return nil }
        store(appID: appID, image: image)
        return image
    }
}
