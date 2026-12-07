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

/// App 图标：能解析到真图标就显示真图标（水印相机、腾讯视频那样），
/// 解析不到时用灰色方块 + 白色齿轮占位（微信、公众号助手那样），不是彩色渐变。
struct WQFilesAppIcon: View {
    let bundleID: String
    var size: CGFloat = 36

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            // 占位底色用中灰，保证白色齿轮有足够对比度（浅灰 #9A9AA1 上齿轮几乎看不见）。
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                .fill(Color(hex: "#8A8A90"))

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            } else {
                // 真图标读不到时显示灰色方块 + 白色齿轮（不是彩色渐变）。
                Image(systemName: "gearshape.fill")
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.15), radius: 0.5, x: 0, y: 0.5)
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
