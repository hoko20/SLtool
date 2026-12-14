import SwiftUI
import UIKit

/// App 图标缓存：图标解析需要磁盘 IO 和容器授权，统一放在一条串行队列，
/// 避免列表首次出现时把 HDAccess 的 token 缓存打满。
final class HotdogIconCache {
    static let shared = HotdogIconCache()

    private let cache = NSCache<NSString, UIImage>()
    private let queue = DispatchQueue(label: "hotdog.icons", qos: .userInitiated)

    private init() {
        cache.countLimit = 256
    }

    func cached(_ bundleID: String) -> UIImage? {
        guard let hit = cache.object(forKey: bundleID as NSString) else { return nil }
        // 旧版本把「灰色占位 PNG」写进了结果，命中时再判一次：近似纯灰就当没读到。
        return HotdogIconCache.isPlaceholder(hit) ? nil : hit
    }

    func image(for bundleID: String) async -> UIImage? {
        if let hit = cached(bundleID) { return hit }
        return await withCheckedContinuation { continuation in
            queue.async {
                let image: UIImage? = autoreleasepool {
                    guard let data = SLCrossAppAccess.iconPNG(forBundleID: bundleID) else { return nil }
                    guard let image = UIImage(data: data, scale: 2) else { return nil }
                    // 解析出来的若是近似纯灰的占位图，一律按「未读到真图标」处理，
                    // 让上层显示「灰色方块 + 白色齿轮」。
                    return HotdogIconCache.isPlaceholder(image) ? nil : image
                }
                if let image {
                    self.cache.setObject(image, forKey: bundleID as NSString)
                }
                continuation.resume(returning: image)
            }
        }
    }

    /// 判断一张图标是不是无内容的灰色占位：缩小到 8×8，逐像素看
    /// ① 是否近似灰阶（R/G/B 差值很小）② 亮度是否集中在一个中灰区间。
    /// 真图标几乎都有明显色彩或明暗结构，不会被误判。
    fileprivate static func isPlaceholder(_ image: UIImage) -> Bool {
        let side = 8
        let count = side * side
        // 明确申请 RGBA + 8bit 的位图上下文，保证字节序可预测。
        var pixels = [UInt8](repeating: 0, count: count * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let cgImage = image.cgImage else { return false }
        guard let context = CGContext(data: &pixels,
                                      width: side, height: side,
                                      bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return false
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        var grayish = 0
        var colored = 0
        for i in 0..<count {
            let offset = i * 4
            let r = Int(pixels[offset])
            let g = Int(pixels[offset + 1])
            let b = Int(pixels[offset + 2])
            let a = Int(pixels[offset + 3])
            if a < 8 { continue }
            let max = Swift.max(r, g, b)
            let min = Swift.min(r, g, b)
            // 通道差 > 18 视为有明显色彩（真图标）。
            if max - min > 18 { colored += 1 } else { grayish += 1 }
        }
        // 采样到足够多的彩色像素 → 真图标。
        if colored >= 3 { return false }
        // 全灰阶无色彩 → 占位灰块，按未读到真图标处理。
        return grayish > 0
    }
}

/// App 图标：能解析到真图标就显示真图标（水印相机、腾讯视频那样），
/// 解析不到时用灰色方块 + 白色齿轮占位（微信、公众号助手那样），不是彩色渐变。
struct HotdogAppIcon: View {
    let bundleID: String
    var size: CGFloat = 36

    /// 订阅主题驱动占位图标重绘（static SLTheme 不构成依赖）。
    @EnvironmentObject private var theme: AppTheme
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            // 占位底：跟工具页卡片同一套视觉语言——主题色淡底 + 主题色齿轮，
            // 跟随全局强调色；真图标分支不受影响，仍是原本的彩色 App 图标。
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                .fill(theme.accent.opacity(0.14))

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            } else {
                // 真图标读不到时用主题色齿轮占位（不再是灰块白齿轮）。
                Image(systemName: "gearshape.fill")
                    .font(.system(size: size * 0.52, weight: .bold))
                    .foregroundStyle(theme.accent)
            }
        }
        .frame(width: size, height: size)
        .task(id: bundleID) {
            if let hit = HotdogIconCache.shared.cached(bundleID) {
                image = hit
                return
            }
            image = await HotdogIconCache.shared.image(for: bundleID)
        }
    }
}
