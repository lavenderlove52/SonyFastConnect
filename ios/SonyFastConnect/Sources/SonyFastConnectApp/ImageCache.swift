#if canImport(UIKit)
import Foundation
import UIKit
import ImageIO

/// Bounded in-memory image cache with off-main-thread ImageIO downsampling
/// to keep memory low and eliminate decode jank on grid scroll (FR-015 compliant).
@MainActor
final class BoundedImageCache {
    private let gridCache = NSCache<NSString, UIImage>()
    private let fullCache = NSCache<NSString, UIImage>()

    init(gridCountLimit: Int = 90, fullCountLimit: Int = 12) {
        gridCache.countLimit = gridCountLimit
        gridCache.totalCostLimit = 30 * 1024 * 1024 // 30 MB max for grid thumbnails
        fullCache.countLimit = fullCountLimit
        fullCache.totalCostLimit = 60 * 1024 * 1024 // 60 MB max for full-screen previews
    }

    func gridImage(for key: String) -> UIImage? {
        gridCache.object(forKey: key as NSString)
    }

    func fullImage(for key: String) -> UIImage? {
        fullCache.object(forKey: key as NSString)
    }

    func storeGrid(_ image: UIImage, for key: String) {
        let cost = Int(image.size.width * image.size.height * 4)
        gridCache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func storeFull(_ image: UIImage, for key: String) {
        let cost = Int(image.size.width * image.size.height * 4)
        fullCache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func clearAll() {
        gridCache.removeAllObjects()
        fullCache.removeAllObjects()
    }

    /// Decodes and downsamples off the main thread via ImageIO.
    nonisolated static func decodeOffMain(data: Data, maxPixelSize: CGFloat) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            Self.downsample(data: data, maxPixelSize: maxPixelSize)
        }.value
    }

    nonisolated static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        // For full-screen preview (>=1600px), decode directly via UIImage(data:) to preserve
        // original embedded ICC/Display P3/HLG HDR color metadata without SDR darkening.
        if maxPixelSize >= 1600, let native = UIImage(data: data) {
            return native.preparingForDisplay() ?? native
        }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return UIImage(data: data)?.preparingForDisplay()
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return UIImage(data: data)?.preparingForDisplay()
        }
        return UIImage(cgImage: cgImage)
    }
}
#endif
