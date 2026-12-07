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

/// 真实 App 图标；未解析出来时用 WQtool-main 风格的确定性彩色渐变块 + 白色 app.fill，
/// 每个 App 颜色固定且互不相同，不会再是一片单调的灰色。
struct WQFilesAppIcon: View {
    let bundleID: String
    var size: CGFloat = 36

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                .fill(LinearGradient(colors: tileColors, startPoint: .top, endPoint: .bottom))

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: size * 0.40, weight: .medium))
                    .foregroundStyle(.white)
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

    /// 与 WQtool-main 的 AppIconView 完全一致：FNV-1a 哈希 bundleID 生成 hue，
    /// 同一个 App 每次颜色相同，不同 App 颜色分散。
    private var tileColors: [Color] {
        var hash: UInt64 = 1469598103934665603
        for byte in bundleID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let hue = Double(hash % 360) / 360.0
        let hue2 = (hue + 0.07).truncatingRemainder(dividingBy: 1.0)
        return [
            Color(hue: hue, saturation: 0.52, brightness: 0.95),
            Color(hue: hue2, saturation: 0.66, brightness: 0.78)
        ]
    }
}
