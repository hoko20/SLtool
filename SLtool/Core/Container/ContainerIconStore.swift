import Foundation
import ImageIO
import UIKit
import Combine

/// 容器应用图标的磁盘缩略图与内存缓存。
///
/// 老版本把原尺寸图标直接写在应用列表 JSON 里：每次启动都会把所有图标
/// 一次性解码进内存，应用一多就是几十 MB 常驻，和开不开网格无关。
/// 现在导入时生成 192px 缩略图落到应用目录，渲染时按需读取，
/// 再用 NSCache 限制峰值，内存和滚动耗电都能压住。
enum ContainerIconStore {
    /// 缩略图文件名，存在 `<容器>/<folder>/` 下
    static let fileName = "SLIcon-192.png"
    /// 64pt @3x = 192px，与列表/网格的显示尺寸一致
    private static let maxPixel = 192

    /// 持有内存警告订阅（静态单例，生命周期同 App），替代丢弃 token 的 addObserver。
    private static var memoryWarningCancellable: AnyCancellable?
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 12 * 1024 * 1024
        cache.countLimit = 120
        memoryWarningCancellable = NotificationCenter.default
            .publisher(for: UIApplication.didReceiveMemoryWarningNotification)
            .receive(on: RunLoop.main)
            .sink { _ in cache.removeAllObjects() }
        return cache
    }()

    /// 生成缩略图并写入应用目录，返回文件名；失败返回 nil。
    @discardableResult
    static func writeThumbnail(from data: Data, into directory: URL) -> String? {
        guard let image = downsample(data: data),
              let png = image.pngData() else { return nil }
        do {
            try png.write(to: directory.appendingPathComponent(fileName), options: .atomic)
            return fileName
        } catch {
            return nil
        }
    }

    /// 读取缩略图（带缓存）。还没迁移的老记录退回 JSON 里的原图，但同样降采样后再缓存。
    static func image(for app: ContainerApp) -> UIImage? {
        let key = app.folder as NSString
        if let cached = cache.object(forKey: key) { return cached }

        var image: UIImage?
        if let name = app.iconFile {
            image = downsampled(at: AppPaths.container
                .appendingPathComponent(app.folder, isDirectory: true)
                .appendingPathComponent(name))
        }
        if image == nil, let legacy = app.icon {
            image = downsample(data: legacy)
        }

        if let image {
            let pixels = image.size.width * image.scale * image.size.height * image.scale
            cache.setObject(image, forKey: key, cost: Int(pixels * 4))
        }
        return image
    }

    /// 给多窗口进程取图标用：优先缩略图文件，老记录退回原图。
    static func data(for app: ContainerApp) -> Data? {
        guard let name = app.iconFile else { return app.icon }
        return try? Data(contentsOf: AppPaths.container
            .appendingPathComponent(app.folder, isDirectory: true)
            .appendingPathComponent(name))
    }

    /// 应用被删除/重新导入时清掉旧图，避免同 folder 命中过期缓存。
    static func invalidate(folder: String) {
        cache.removeObject(forKey: folder as NSString)
    }

    // MARK: - 解码

    /// 用 ImageIO 直接产出目标尺寸，避免先解出 1024×1024 的全图。
    private static func downsampled(at url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        return thumbnail(from: source)
    }

    private static func downsample(data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        return thumbnail(from: source)
    }

    private static var sourceOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }

    private static func thumbnail(from source: CGImageSource) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}
