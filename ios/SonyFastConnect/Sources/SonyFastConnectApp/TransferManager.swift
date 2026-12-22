#if canImport(UIKit)
import Foundation
import UIKit
import CoreLocation
import SonyProtocolCore

/// Persistent index of already-imported camera media items for incremental sync (FR-009 / FR-017).
@MainActor
final class ImportedIndexStore: ObservableObject {
    @Published private(set) var importedKeys: Set<String> = []
    private let fileURL: URL
    private var pendingSaveTask: Task<Void, Never>?

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("SonyFastConnect", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("imported_index.json")
        load()
    }

    func isImported(_ item: CameraMediaItem) -> Bool {
        importedKeys.contains(Self.dedupKey(for: item))
    }

    func markImported(_ item: CameraMediaItem) {
        let key = Self.dedupKey(for: item)
        guard importedKeys.insert(key).inserted else { return }
        scheduleDebouncedSave()
    }

    func clearHistory() {
        importedKeys.removeAll()
        flushSave()
    }

    private func scheduleDebouncedSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            self?.flushSave()
        }
    }

    private func flushSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        let snapshot = Array(importedKeys)
        let url = fileURL
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Stable dedupe key that does not depend on volatile list-order `id`/`fileID` (needed for ScalarWebAPI α6400).
    static func dedupKey(for item: CameraMediaItem) -> String {
        let ts = item.createdAt.map { Int($0.timeIntervalSince1970) } ?? 0
        return "\(item.slot)-\(item.sizeBytes)-\(ts)-\(item.displayFileName.lowercased())"
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        importedKeys = Set(list)
    }
}

/// Transfer queue item state (FR-011 / FR-013).
struct TransferQueueItem: Identifiable, Equatable {
    enum State: Equatable {
        case pending
        case downloading
        case done
        case skipped
        case failed(String)
    }

    var id: String { media.uniqueKey }
    let media: CameraMediaItem
    var state: State = .pending
}

/// Foreground batch transfer manager with disk space pre-check (FR-010),
/// incremental dedup (FR-009), atomic temp-file writes (FR-012), GPS tagging, and retry (FR-013).
@MainActor
final class BatchTransferManager: ObservableObject {
    @Published private(set) var queue: [TransferQueueItem] = []
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var isPausedForLiveView: Bool = false
    @Published private(set) var currentFileName: String = ""
    @Published private(set) var statusBanner: String = ""

    /// When true (e.g. user is editing in P图), background transfer runs at `.utility` priority
    /// so hashing and Photos library writes never stutter editing interactions.
    var lowPriorityMode: Bool = false

    private struct PausedBatchContext {
        let client: any SonyCameraClient
        let indexStore: ImportedIndexStore
        let skipAlreadyImported: Bool
        let checkLibraryDedup: Bool
        var libraryIndex: PhotoLibraryIndex?
        let gpsLocationProvider: () -> CLLocation?
    }

    private var runTask: Task<Void, Never>?
    private var batchID = UUID()
    private var activeContext: PausedBatchContext?
    private var savedInBatchKeys: Set<String> = []

    var completedCount: Int {
        queue.filter {
            if case .done = $0.state { return true }
            if case .skipped = $0.state { return true }
            return false
        }.count
    }

    var failedItems: [TransferQueueItem] {
        queue.filter {
            if case .failed = $0.state { return true }
            return false
        }
    }

    var progressFraction: Double {
        guard !queue.isEmpty else { return 0 }
        return Double(completedCount) / Double(queue.count)
    }

    /// Checks available iPhone storage (reserving 500 MB safety margin) before starting a batch (FR-010).
    static func checkAvailableDiskSpace(requiredBytes: UInt64) -> (ok: Bool, availableBytes: UInt64) {
        let safetyMargin: UInt64 = 500 * 1024 * 1024
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let rawAvailable = values?.volumeAvailableCapacityForImportantUsage else {
            return (true, 0) // Could not query; do not block spuriously
        }
        let available = UInt64(max(0, rawAvailable))
        return (available >= requiredBytes + safetyMargin, available)
    }

    // MARK: - Resumable partial files

    private static var transferCacheDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("SonyFastConnect/TransferCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var mutableDir = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableDir.setResourceValues(values)
        return dir
    }

    /// Stable per-media partial path. The key includes size and capture time so a partial
    /// from a different file that reuses slot/fileID/name (card swap or format) is not
    /// mistaken for this file's prefix. Scalar backends report unstable item ids, so those
    /// id fields are deliberately left out of the key.
    private static func partialURL(for item: CameraMediaItem) -> URL {
        let capturedAt = item.createdAt.map { String(Int64($0.timeIntervalSince1970)) } ?? "unknown"
        let key = "\(item.slot)-\(item.fileID)-\(item.sizeBytes)-\(capturedAt)-\(item.displayFileName)"
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let ext = item.fileExtension.isEmpty ? "bin" : item.fileExtension
        return transferCacheDirectory.appendingPathComponent(String(format: "%016llx", hash) + "." + ext + ".part")
    }

    private static func partialSize(for url: URL) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64 else { return 0 }
        return size
    }

    private static func pruneStalePartials(olderThan days: Double = 7) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: transferCacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-days * 86_400)
        for url in urls {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Rejects a partial JPEG whose SOI/EOI markers are missing and deletes it so the next
    /// attempt starts over instead of importing a corrupt file.
    private static func validatePartial(_ url: URL, item: CameraMediaItem) throws {
        let ext = item.fileExtension.lowercased()
        guard ext == "jpg" || ext == "jpeg" else { return }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw NSError(domain: "BatchTransferManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法读取已下载文件"])
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 2)) ?? Data()
        let end = (try? handle.seekToEnd()) ?? 0
        if end >= 2 {
            try? handle.seek(toOffset: end - 2)
        }
        let tail = (try? handle.read(upToCount: 2)) ?? Data()
        guard head == Data([0xFF, 0xD8]), tail == Data([0xFF, 0xD9]) else {
            try? FileManager.default.removeItem(at: url)
            throw NSError(domain: "BatchTransferManager", code: -3, userInfo: [NSLocalizedDescriptionKey: "断点文件校验失败，已清除，请重试"])
        }
    }

    func startBatch(
        items: [CameraMediaItem],
        client: any SonyCameraClient,
        indexStore: ImportedIndexStore,
        skipAlreadyImported: Bool,
        gpsLocationProvider: @escaping () -> CLLocation?
    ) {
        guard !isRunning, !isPausedForLiveView, !items.isEmpty else { return }
        Self.pruneStalePartials()
        batchID = UUID()
        savedInBatchKeys.removeAll()

        queue = items.map { TransferQueueItem(media: $0, state: .pending) }
        executeQueue(
            client: client,
            indexStore: indexStore,
            skipAlreadyImported: skipAlreadyImported,
            checkLibraryDedup: true,
            precomputedLibraryIndex: nil,
            gpsLocationProvider: gpsLocationProvider
        )
    }

    func retryFailed(
        client: any SonyCameraClient,
        indexStore: ImportedIndexStore,
        gpsLocationProvider: @escaping () -> CLLocation?
    ) {
        guard !isRunning, !isPausedForLiveView else { return }
        batchID = UUID()
        var hasRetry = false
        for idx in queue.indices {
            if case .failed = queue[idx].state {
                queue[idx].state = .pending
                hasRetry = true
            }
        }
        guard hasRetry else { return }
        executeQueue(
            client: client,
            indexStore: indexStore,
            skipAlreadyImported: false,
            checkLibraryDedup: false,
            precomputedLibraryIndex: nil,
            gpsLocationProvider: gpsLocationProvider
        )
    }

    func cancel() {
        let hadActiveWork = isRunning || queue.contains(where: { $0.state == .downloading || $0.state == .pending })
        // Reset the in-flight item here: cancel() replaces batchID, so the task's own
        // cancellation handler can no longer write queue state.
        if let idx = queue.firstIndex(where: { $0.state == .downloading }) {
            queue[idx].state = .pending
        }
        batchID = UUID()
        runTask?.cancel()
        runTask = nil
        isRunning = false
        isPausedForLiveView = false
        activeContext = nil
        savedInBatchKeys.removeAll()
        currentFileName = ""
        if hadActiveWork {
            statusBanner = "已取消批量传输"
        }
    }

    /// Option A concurrency: gracefully pauses the active batch at the current 4 MiB chunk boundary
    /// when Remote Control LiveView starts, preserving `.part` files for zero-loss resumption.
    func pauseForLiveView() {
        guard isRunning, !isPausedForLiveView else { return }
        if let idx = queue.firstIndex(where: { $0.state == .downloading }) {
            queue[idx].state = .pending
        }
        batchID = UUID()
        runTask?.cancel()
        runTask = nil
        isRunning = false
        isPausedForLiveView = true
        statusBanner = "已为遥控取景暂停传图（\(completedCount)/\(queue.count)），离开取景后自动续传"
    }

    /// Resumes a batch previously paused for LiveView from its on-disk `.part` byte offset.
    func resumeIfPausedForLiveView() {
        guard isPausedForLiveView, !isRunning else { return }
        isPausedForLiveView = false
        guard let ctx = activeContext, queue.contains(where: { $0.state == .pending }) else {
            activeContext = nil
            return
        }
        batchID = UUID()
        executeQueue(
            client: ctx.client,
            indexStore: ctx.indexStore,
            skipAlreadyImported: ctx.skipAlreadyImported,
            checkLibraryDedup: ctx.checkLibraryDedup,
            precomputedLibraryIndex: ctx.libraryIndex,
            gpsLocationProvider: ctx.gpsLocationProvider
        )
    }

    func clearFinished() {
        guard !isRunning, !isPausedForLiveView else { return }
        queue.removeAll()
        activeContext = nil
        savedInBatchKeys.removeAll()
        statusBanner = ""
    }

    private func executeQueue(
        client: any SonyCameraClient,
        indexStore: ImportedIndexStore,
        skipAlreadyImported: Bool,
        checkLibraryDedup: Bool,
        precomputedLibraryIndex: PhotoLibraryIndex?,
        gpsLocationProvider: @escaping () -> CLLocation?
    ) {
        isRunning = true
        isPausedForLiveView = false
        activeContext = PausedBatchContext(
            client: client,
            indexStore: indexStore,
            skipAlreadyImported: skipAlreadyImported,
            checkLibraryDedup: checkLibraryDedup,
            libraryIndex: precomputedLibraryIndex,
            gpsLocationProvider: gpsLocationProvider
        )
        statusBanner = "正在请求相册写入权限..."
        let myBatch = batchID

        runTask = Task(priority: lowPriorityMode ? .utility : .userInitiated) {
            defer {
                if myBatch == batchID && !isPausedForLiveView {
                    isRunning = false
                    activeContext = nil
                    currentFileName = ""
                }
            }

            guard await client.isSessionAlive() else {
                if myBatch == batchID {
                    statusBanner = "相机连接已断开，传输已停止"
                }
                return
            }
            guard myBatch == batchID else { return }

            let access = await PhotoLibraryImporter.requestAccess()
            guard access.canWriteLibrary else {
                if myBatch == batchID {
                    statusBanner = "未授予相册添加权限，请在 iOS 设置中开启"
                }
                return
            }
            guard myBatch == batchID else { return }

            var libraryIndex = precomputedLibraryIndex
            if libraryIndex == nil && checkLibraryDedup && access.canReadLibrary {
                statusBanner = "正在检查照片库中已存在的文件..."
                libraryIndex = await PhotoLibraryImporter.buildIndex(for: queue.map(\.media))
                guard myBatch == batchID else { return }
                activeContext?.libraryIndex = libraryIndex
            }

            // Disk space pre-check AFTER library dedupe so already-imported items don't falsely block the batch.
            var totalBytes: UInt64 = 0
            var largestRemaining: UInt64 = 0
            for entry in queue where entry.state == .pending {
                let item = entry.media
                if skipAlreadyImported && indexStore.isImported(item) { continue }
                if libraryIndex?.contains(item) == true { continue }
                let resume = Self.partialSize(for: Self.partialURL(for: item))
                let remaining = item.sizeBytes > resume ? item.sizeBytes - resume : 0
                totalBytes += remaining
                largestRemaining = max(largestRemaining, remaining)
            }
            totalBytes += largestRemaining
            if totalBytes > 0 {
                let disk = Self.checkAvailableDiskSpace(requiredBytes: totalBytes)
                if !disk.ok {
                    let needStr = ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
                    let availStr = ByteCountFormatter.string(fromByteCount: Int64(disk.availableBytes), countStyle: .file)
                    statusBanner = "手机剩余空间不足（需 \(needStr) + 500MB 余量，当前可用 \(availStr)）"
                    isRunning = false
                    return
                }
            }

            // Request brief background execution time so switching apps mid-chunk doesn't immediately kill transfer.
            var bgTaskID: UIBackgroundTaskIdentifier = .invalid
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "SonyFastConnect.BatchTransfer") {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
            defer {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            // 只有完整读写权限才能创建/加入本 App 相册；受限(.limited)或仅添加(.addOnly)退回系统「最近项目」避免回滚。
            let appAlbum = access.canManageAlbums ? await PhotoLibraryImporter.ensureAlbum() : nil
            guard myBatch == batchID else { return }

            var savedCount = 0
            var skippedCount = 0
            var existingCount = 0
            var failedCount = 0

            for idx in queue.indices {
                if Task.isCancelled || myBatch != batchID { break }
                guard case .pending = queue[idx].state else { continue }

                let item = queue[idx].media
                if savedInBatchKeys.contains(item.uniqueKey) {
                    queue[idx].state = .done
                    continue
                }
                if skipAlreadyImported && indexStore.isImported(item) {
                    queue[idx].state = .skipped
                    skippedCount += 1
                    continue
                }
                if libraryIndex?.contains(item) == true {
                    queue[idx].state = .skipped
                    existingCount += 1
                    continue
                }

                let partialURL = Self.partialURL(for: item)
                let expectedBytes = item.sizeBytes
                var resumeBytes = expectedBytes > 0 ? Self.partialSize(for: partialURL) : 0
                if expectedBytes > 0 && resumeBytes > expectedBytes {
                    // Stale or mismatched partial; restart from scratch.
                    try? FileManager.default.removeItem(at: partialURL)
                    resumeBytes = 0
                }
                guard myBatch == batchID else { return }

                queue[idx].state = .downloading
                currentFileName = item.displayFileName
                if expectedBytes > 0 && resumeBytes > 0 {
                    let pct = Int(Double(resumeBytes) / Double(expectedBytes) * 100)
                    statusBanner = "正在续传 \(item.displayFileName)（从 \(pct)% 继续，\(completedCount + 1)/\(queue.count)）..."
                } else {
                    statusBanner = "正在传输 \(item.displayFileName)（\(completedCount + 1)/\(queue.count)）..."
                }

                do {
                    if expectedBytes == 0 {
                        // Backend does not report sizes (Scalar WebAPI): always full download.
                        _ = try await client.downloadOriginal(item: item, destinationURL: partialURL)
                    } else if resumeBytes < expectedBytes {
                        _ = try await client.downloadOriginal(
                            item: item,
                            destinationURL: partialURL,
                            resumeFromByteOffset: resumeBytes
                        )
                        let finalBytes = Self.partialSize(for: partialURL)
                        if finalBytes != expectedBytes {
                            try? FileManager.default.removeItem(at: partialURL)
                            throw NSError(
                                domain: "BatchTransferManager",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "文件大小不一致（\(finalBytes)/\(expectedBytes) 字节），已清除断点"]
                            )
                        }
                    }
                    try Self.validatePartial(partialURL, item: item)
                    guard myBatch == batchID else { return }

                    let gpsLoc = gpsLocationProvider()
                    // Photos infers the resource type from the file extension, so link/copy the
                    // `.part` file under its real name before importing.
                    let importURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("sfc-import-\(UUID().uuidString)-\(item.displayFileName)")
                    defer { try? FileManager.default.removeItem(at: importURL) }
                    if (try? FileManager.default.linkItem(at: partialURL, to: importURL)) == nil {
                        try FileManager.default.copyItem(at: partialURL, to: importURL)
                    }
                    try await PhotoLibraryImporter.save(
                        fileURL: importURL,
                        item: item,
                        gps: gpsLoc,
                        album: appAlbum
                    )
                    // The save already landed in Photos; record it immediately, and only delete `.part`
                    // if this batch still owns it (prevents deleting a restarted batch's active `.part`).
                    indexStore.markImported(item)
                    savedInBatchKeys.insert(item.uniqueKey)
                    if myBatch == batchID {
                        try? FileManager.default.removeItem(at: partialURL)
                    }
                    guard myBatch == batchID else { return }
                    queue[idx].state = .done
                    savedCount += 1
                } catch is CancellationError {
                    if myBatch == batchID {
                        queue[idx].state = .pending
                    }
                    break
                } catch {
                    // Never leave a full-size or oversized corrupt partial on disk (would block retryFailed).
                    if expectedBytes > 0 && Self.partialSize(for: partialURL) >= expectedBytes {
                        try? FileManager.default.removeItem(at: partialURL)
                    }
                    if myBatch == batchID {
                        queue[idx].state = .failed(error.localizedDescription)
                    }
                    failedCount += 1
                }
            }

            guard myBatch == batchID else { return }
            currentFileName = ""
            isRunning = false
            activeContext = nil
            if !Task.isCancelled {
                var parts: [String] = []
                if savedCount > 0 { parts.append("成功 \(savedCount) 张") }
                if skippedCount > 0 { parts.append("跳过已导入 \(skippedCount) 张") }
                if existingCount > 0 { parts.append("跳过相册已存在 \(existingCount) 张") }
                if failedCount > 0 { parts.append("失败 \(failedCount) 张") }
                var banner = parts.isEmpty ? "传输结束" : "批量传输完成：" + parts.joined(separator: "，")
                if checkLibraryDedup {
                    if !access.canReadLibrary {
                        banner += "（无相册读取权限，仅按本地记录去重）"
                    } else if access.isLimited {
                        banner += "（相册权限为部分照片，可能无法完整去重）"
                    }
                }
                statusBanner = banner
            }
        }
    }
}
#endif
