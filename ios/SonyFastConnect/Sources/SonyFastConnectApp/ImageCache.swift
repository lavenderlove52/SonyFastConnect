#if canImport(UIKit)
import Foundation
import UIKit
import ImageIO
import CryptoKit
import SonyProtocolCore

/// Preview tier for two-tier progressive loading.
enum PreviewTier: String, Sendable {
    case thumb
    case screen
}

/// Stable content-fingerprint keying for RAM and persistent disk caches.
/// Never keys disk cache by volatile session IDs (`uniqueKey`), preventing cross-session
/// collisions on SD card swap/format or ScalarWebAPI list index shifts.
enum ThumbnailCacheKey {
    /// Returns a filesystem-safe SHA-256 hex digest when the item has a stable fingerprint
    /// (`sizeBytes > 0` or `createdAt != nil`), or `nil` for un-fingerprintable items (e.g. UPnP).
    static func diskKey(for item: CameraMediaItem, tier: PreviewTier) -> String? {
        guard item.sizeBytes > 0 || item.createdAt != nil else { return nil }
        let epochMs = item.createdAt.map { Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) } ?? -1
        let raw = "\(item.slot)|\(item.sizeBytes)|\(epochMs)|\(item.cameraPath)|\(tier.rawValue)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Fast, stable memory key (plain string, zero hashing overhead in SwiftUI `body`):
    /// prefers content fingerprint so RAM cache survives brief Wi-Fi drops,
    /// falling back to `item.uniqueKey` for un-fingerprintable UPnP items.
    static func memoryKey(for item: CameraMediaItem) -> String {
        guard item.sizeBytes > 0 || item.createdAt != nil else { return item.uniqueKey }
        let epochMs = item.createdAt.map { Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) } ?? -1
        return "\(item.slot)|\(item.sizeBytes)|\(epochMs)|\(item.cameraPath)"
    }
}

/// Off-main persistent LRU disk cache in `Library/Caches/sfc-thumb-cache/`.
actor ThumbnailDiskCache {
    static let shared = ThumbnailDiskCache()

    private let directory: URL
    private let maxBytes: Int64
    private var writesSincePrune: Int = 0

    init(maxBytes: Int64 = 150 * 1024 * 1024) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directory = caches.appendingPathComponent("sfc-thumb-cache", isDirectory: true)
        self.maxBytes = maxBytes
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func load(diskKey: String) -> Data? {
        let url = fileURL(for: diskKey)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        // Touch modification date for LRU ordering.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func store(_ data: Data, diskKey: String) {
        guard !data.isEmpty else { return }
        let url = fileURL(for: diskKey)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        writesSincePrune += 1
        if writesSincePrune >= 25 {
            writesSincePrune = 0
            pruneIfNeeded()
        }
    }

    private func fileURL(for diskKey: String) -> URL {
        directory.appendingPathComponent("\(diskKey).jpg")
    }

    private func pruneIfNeeded() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return
        }
        var entries: [(url: URL, date: Date, size: Int64)] = []
        var totalSize: Int64 = 0
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  let size = vals.fileSize else { continue }
            let s = Int64(size)
            totalSize += s
            entries.append((url, vals.contentModificationDate ?? .distantPast, s))
        }
        guard totalSize > maxBytes else { return }
        let target = Int64(Double(maxBytes) * 0.8)
        entries.sort { $0.date < $1.date }
        for entry in entries {
            guard totalSize > target else { break }
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }
}

/// Bounded in-memory image cache with pixel-accurate cost accounting, off-main ImageIO downsampling,
/// and `preparingForDisplay()` pre-decoding.
@MainActor
final class BoundedImageCache {
    private let gridCache = NSCache<NSString, UIImage>()
    private let fullCache = NSCache<NSString, UIImage>()

    init(gridCountLimit: Int = 240, fullCountLimit: Int = 10) {
        gridCache.countLimit = gridCountLimit
        gridCache.totalCostLimit = 48 * 1024 * 1024 // 48 MB max for grid thumbnails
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
        gridCache.setObject(image, forKey: key as NSString, cost: Self.pixelCost(of: image))
    }

    func storeFull(_ image: UIImage, for key: String) {
        fullCache.setObject(image, forKey: key as NSString, cost: Self.pixelCost(of: image))
    }

    /// Releases high-resolution full-screen previews (e.g. when entering RAM-heavy RAW/Canvas/Live editors).
    func clearFull() {
        fullCache.removeAllObjects()
    }

    func clearAll() {
        gridCache.removeAllObjects()
        fullCache.removeAllObjects()
    }

    private static func pixelCost(of image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        let scale = max(1.0, image.scale)
        return max(1, Int(image.size.width * scale * image.size.height * scale * 4))
    }

    /// Decodes and downsamples off the main thread via ImageIO + `preparingForDisplay()`.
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
        let uiImage = UIImage(cgImage: cgImage)
        return uiImage.preparingForDisplay() ?? uiImage
    }
}

/// Priority/LIFO network scheduler for camera previews:
/// - Priority lanes: `fullScreen > visibleGrid > prefetch`
/// - LIFO within `visibleGrid` so newly scrolled cells jump ahead of stale offscreen cells
/// - Safe pre-dispatch cancellation: queued jobs cancel immediately; the single in-flight PTP
///   request always drains cleanly without desynchronizing the shared TCP command stream.
actor CameraPreviewScheduler {
    enum Priority: Int, Comparable, Sendable {
        case prefetch = 0
        case visibleGrid = 1
        case fullScreen = 2

        static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private struct Waiter {
        let id: UUID
        let priority: Priority
        let sequence: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private var activeCount: Int = 0
    private var maxConcurrent: Int = 1
    private var isPaused: Bool = false
    private var lastPauseGeneration: UInt64 = 0
    private var nextSeq: UInt64 = 0
    private var waiters: [Waiter] = []

    func setMaxConcurrent(_ limit: Int) {
        maxConcurrent = max(1, limit)
        pump()
    }

    func setPaused(_ paused: Bool, generation: UInt64) {
        guard generation >= lastPauseGeneration else { return }
        lastPauseGeneration = generation
        isPaused = paused
        if !paused {
            pump()
        }
    }

    /// Runs `operation` under the priority/LIFO gate. Only pre-dispatch queueing is cancellable.
    func run<T: Sendable>(priority: Priority, operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire(priority: priority)
        defer { release() }
        return try await operation()
    }

    private func acquire(priority: Priority) async throws {
        try Task.checkCancellation()
        if !isPaused && activeCount < maxConcurrent && waiters.isEmpty {
            activeCount += 1
            return
        }
        let id = UUID()
        nextSeq &+= 1
        let seq = nextSeq
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, priority: priority, sequence: seq, continuation: continuation))
                pump()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let w = waiters.remove(at: idx)
            w.continuation.resume(throwing: CancellationError())
        }
    }

    private func release() {
        activeCount = max(0, activeCount - 1)
        pump()
    }

    private func pump() {
        guard !isPaused else { return }
        while activeCount < maxConcurrent, !waiters.isEmpty {
            // Pick highest priority; within the same priority, pick highest sequence (LIFO) for visibleGrid
            // and lowest sequence (FIFO) for fullScreen/prefetch.
            var bestIdx = 0
            for i in 1..<waiters.count {
                let candidate = waiters[i]
                let current = waiters[bestIdx]
                if candidate.priority > current.priority {
                    bestIdx = i
                } else if candidate.priority == current.priority {
                    if candidate.priority == .visibleGrid {
                        if candidate.sequence > current.sequence { bestIdx = i }
                    } else {
                        if candidate.sequence < current.sequence { bestIdx = i }
                    }
                }
            }
            let next = waiters.remove(at: bestIdx)
            activeCount += 1
            next.continuation.resume()
        }
    }
}
#endif
