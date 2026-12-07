import SwiftUI
import UIKit

/// App 图标缓存：图标解析需要磁盘 IO 和容器授权，统一放在一条串行队列，
/// 避免列表首次出现时把 WQAccess 的 token 缓存打满。
final class WQFilesIconCache {
    static let shared = WQFilesIconCache()

    private let cache = NSCache<NSString, UIImage>()
    private let queue = DispatchQueue(label: "wqfiles.icons", qos: .userInitiated)

    private init() {
        cache.countLimit = 256
    }

    func cached(_ bundleID: String) -> UIImage? {
        cache.object(forKey: bundleID as NSString)
    }

    func image(for bundleID: String) async -> UIImage? {
        if let hit = cached(bundleID) { return hit }
        return await withCheckedContinuation { continuation in
            queue.async {
                let image: UIImage? = autoreleasepool {
                    guard let data = SLCrossAppAccess.iconPNG(forBundleID: bundleID) else { return nil }
                    return UIImage(data: data, scale: 2)
                }
                if let image {
                    self.cache.setObject(image, forKey: bundleID as NSString)
                }
                continuation.resume(returning: image)
            }
        }
    }
}

/// 真实 App 图标；解析出来之前用确定性的彩色占位块，不会出现一片灰色。
struct WQFilesAppIcon: View {
    let bundleID: String
    var size: CGFloat = 36

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                .fill(image == nil ? Color(uiColor: .systemGray2) : Color.clear)

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            } else {
                // 解析不到图标时，和 WQ Files 一样显示灰色默认图标。
                Image(systemName: "gearshape.fill")
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(.white.opacity(0.95))
            }
        }
        .frame(width: size, height: size)
        .task(id: bundleID) {
            if let hit = WQFilesIconCache.shared.cached(bundleID) {
                image = hit
                return
            }
            image = await WQFilesIconCache.shared.image(for: bundleID)
        }
    }
}
