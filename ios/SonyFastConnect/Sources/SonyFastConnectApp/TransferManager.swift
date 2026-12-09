#if canImport(UIKit)
import Foundation
import Photos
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

    static func dedupKey(for item: CameraMediaItem) -> String {
        "\(item.slot)-\(item.id)-\(item.fileID)-\(item.sizeBytes)-\(item.displayFileName)"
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
    @Published private(set) var currentFileName: String = ""
    @Published private(set) var statusBanner: String = ""

    private var runTask: Task<Void, Never>?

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
        let available = UInt64(max(0, values?.volumeAvailableCapacityForImportantUsage ?? 0))
        if available == 0 {
            return (true, 0) // Could not query; do not block spuriously
        }
        return (available >= requiredBytes + safetyMargin, available)
    }

    func startBatch(
        items: [CameraMediaItem],
        client: any SonyCameraClient,
        indexStore: ImportedIndexStore,
        skipAlreadyImported: Bool,
        gpsLocationProvider: @escaping () -> CLLocation?
    ) {
        guard !isRunning, !items.isEmpty else { return }

        let totalBytes = items.reduce(UInt64(0)) { acc, item in
            if skipAlreadyImported && indexStore.isImported(item) { return acc }
            return acc + item.sizeBytes
        }
        let disk = Self.checkAvailableDiskSpace(requiredBytes: totalBytes)
        if !disk.ok {
            let needStr = ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
            let availStr = ByteCountFormatter.string(fromByteCount: Int64(disk.availableBytes), countStyle: .file)
            statusBanner = "手机剩余空间不足（需 \(needStr) + 500MB 余量，当前可用 \(availStr)）"
            return
        }

        queue = items.map { TransferQueueItem(media: $0, state: .pending) }
        executeQueue(
            client: client,
            indexStore: indexStore,
            skipAlreadyImported: skipAlreadyImported,
            gpsLocationProvider: gpsLocationProvider
        )
    }

    func retryFailed(
        client: any SonyCameraClient,
        indexStore: ImportedIndexStore,
        gpsLocationProvider: @escaping () -> CLLocation?
    ) {
        guard !isRunning else { return }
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
            gpsLocationProvider: gpsLocationProvider
        )
    }

    func cancel() {
        runTask?.cancel()
        runTask = nil
        isRunning = false
        currentFileName = ""
        statusBanner = "已取消批量传输"
    }

    func clearFinished() {
        guard !isRunning else { return }
        queue.removeAll()
        statusBanner = ""
    }

    private func executeQueue(
        client: any SonyCameraClient,
        indexStore: ImportedIndexStore,
        skipAlreadyImported: Bool,
        gpsLocationProvider: @escaping () -> CLLocation?
    ) {
        isRunning = true
        statusBanner = "正在请求相册写入权限..."

        runTask = Task {
            let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard auth == .authorized || auth == .limited else {
                statusBanner = "未授予相册添加权限，请在 iOS 设置中开启"
                isRunning = false
                return
            }

            var savedCount = 0
            var skippedCount = 0
            var failedCount = 0

            for idx in queue.indices {
                if Task.isCancelled { break }
                guard case .pending = queue[idx].state else { continue }

                let item = queue[idx].media
                if skipAlreadyImported && indexStore.isImported(item) {
                    queue[idx].state = .skipped
                    skippedCount += 1
                    continue
                }

                queue[idx].state = .downloading
                currentFileName = item.displayFileName
                statusBanner = "正在传输 \(item.displayFileName)（\(completedCount + 1)/\(queue.count)）..."

                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sfc-batch-\(UUID().uuidString)-\(item.displayFileName)")
                defer { try? FileManager.default.removeItem(at: tempURL) }

                do {
                    _ = try await client.downloadOriginal(item: item, destinationURL: tempURL)
                    let gpsLoc = gpsLocationProvider()
                    let resType: PHAssetResourceType = item.isVideo ? .video : .photo
                    try await PHPhotoLibrary.shared().performChanges {
                        let req = PHAssetCreationRequest.forAsset()
                        req.addResource(with: resType, fileURL: tempURL, options: nil)
                        if let gpsLoc {
                            req.location = gpsLoc
                        }
                    }
                    indexStore.markImported(item)
                    queue[idx].state = .done
                    savedCount += 1
                } catch is CancellationError {
                    queue[idx].state = .pending
                    break
                } catch {
                    queue[idx].state = .failed(error.localizedDescription)
                    failedCount += 1
                }
            }

            currentFileName = ""
            isRunning = false
            if !Task.isCancelled {
                var parts: [String] = []
                if savedCount > 0 { parts.append("成功 \(savedCount) 张") }
                if skippedCount > 0 { parts.append("跳过已导入 \(skippedCount) 张") }
                if failedCount > 0 { parts.append("失败 \(failedCount) 张") }
                statusBanner = parts.isEmpty ? "传输结束" : "批量传输完成：" + parts.joined(separator: "，")
            }
        }
    }
}
#endif
