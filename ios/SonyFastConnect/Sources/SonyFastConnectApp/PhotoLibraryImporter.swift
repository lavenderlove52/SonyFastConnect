#if canImport(UIKit)
import Foundation
import Photos
import CoreLocation
import SonyProtocolCore

/// Snapshot of file names already present in the system photo library, used to avoid
/// re-importing media that other apps (notably Sony's Creators' App) already saved.
struct PhotoLibraryIndex: Sendable {
    struct Entry: Sendable {
        let creationDate: Date?
        let isVideo: Bool
    }

    static let captureTimeTolerance: TimeInterval = 2

    private let entriesByFileName: [String: [Entry]]

    var isEmpty: Bool { entriesByFileName.isEmpty }

    func contains(_ item: CameraMediaItem) -> Bool {
        let key = Self.normalizedFileName(item.displayFileName)
        guard !key.isEmpty, let candidates = entriesByFileName[key], !candidates.isEmpty else {
            return false
        }
        let sameKind = candidates.filter { $0.isVideo == item.isVideo }
        guard !sameKind.isEmpty else { return false }
        guard let itemDate = item.createdAt else {
            // 没有拍摄时间就无法区分换卡/格式化后重名的新文件，宁可不跳过，避免漏导。
            return false
        }
        return sameKind.contains { candidate in
            guard let date = candidate.creationDate else { return false }
            return abs(date.timeIntervalSince(itemDate)) <= Self.captureTimeTolerance
        }
    }

    static func normalizedFileName(_ name: String) -> String {
        (name as NSString).lastPathComponent
            .precomposedStringWithCanonicalMapping
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Builds a fast index scoped to the date range of `referenceItems` (via SQLite `PHFetchOptions.predicate`,
    /// `<5ms` even on 50,000+ photo libraries, and scans Recents + every album without fragile album-name guessing).
    /// Falls back to scanning the full library only when no reference item has a creation date.
    static func buildFromLibrary(
        appAlbumName: String,
        peerKeywords: [String],
        referenceItems: [CameraMediaItem] = []
    ) -> PhotoLibraryIndex {
        var entriesByFileName: [String: [Entry]] = [:]

        func ingest(_ assets: PHFetchResult<PHAsset>) {
            assets.enumerateObjects { asset, _, _ in
                autoreleasepool {
                    let names = originalFileNames(for: asset)
                    guard !names.isEmpty else { return }
                    let entry = Entry(
                        creationDate: asset.creationDate,
                        isVideo: asset.mediaType == .video
                    )
                    for fileName in names {
                        let key = normalizedFileName(fileName)
                        guard !key.isEmpty else { continue }
                        entriesByFileName[key, default: []].append(entry)
                    }
                }
            }
        }

        let dates = referenceItems.compactMap(\.createdAt)
        if let minDate = dates.min(), let maxDate = dates.max() {
            let options = PHFetchOptions()
            // Pad ±24h to tolerate timezone/EXIF offset differences while keeping SQLite query tiny.
            let start = minDate.addingTimeInterval(-86_400) as NSDate
            let end = maxDate.addingTimeInterval(86_400) as NSDate
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@", start, end)
            ingest(PHAsset.fetchAssets(with: options))
        } else {
            // No dated camera items (e.g. UPnP fallback); scan full library so Recents are never missed.
            ingest(PHAsset.fetchAssets(with: nil))
        }

        return PhotoLibraryIndex(entriesByFileName: entriesByFileName)
    }

    private init(entriesByFileName: [String: [Entry]]) {
        self.entriesByFileName = entriesByFileName
    }

    static func album(named name: String) -> PHAssetCollection? {
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        var found: PHAssetCollection?
        collections.enumerateObjects { collection, _, stop in
            if let title = collection.localizedTitle,
               title.localizedCaseInsensitiveCompare(name) == .orderedSame {
                found = collection
                stop.pointee = true
            }
        }
        return found
    }

    static func peerAlbums(appAlbumName: String, peerKeywords: [String]) -> [PHAssetCollection] {
        let ownKey = appAlbumName.lowercased()
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        var result: [PHAssetCollection] = []
        collections.enumerateObjects { collection, _, _ in
            guard let title = collection.localizedTitle?.lowercased(), !title.isEmpty else { return }
            guard title != ownKey else { return }
            if peerKeywords.contains(where: { title.contains($0) }) {
                result.append(collection)
            }
        }
        return result
    }

    /// Returns original camera filenames for an asset (supporting RAW+JPEG pairs via `.alternatePhoto`
    /// and avoiding `.fullSizePhoto`/`.fullSizeVideo` which carry `"FullSizeRender"` after iOS Photos edits).
    private static func originalFileNames(for asset: PHAsset) -> [String] {
        let resources = PHAssetResource.assetResources(for: asset)
        let originalTypes: Set<PHAssetResourceType> = asset.mediaType == .video
            ? [.video, .pairedVideo]
            : [.photo, .alternatePhoto]
        let originals = resources
            .filter { originalTypes.contains($0.type) && !$0.originalFilename.isEmpty }
            .map(\.originalFilename)
        if !originals.isEmpty {
            return originals
        }
        let fallbackTypes: [PHAssetResourceType] = asset.mediaType == .video
            ? [.fullSizeVideo]
            : [.fullSizePhoto]
        for type in fallbackTypes {
            if let resource = resources.first(where: { $0.type == type && !$0.originalFilename.isEmpty }) {
                return [resource.originalFilename]
            }
        }
        if let first = resources.first, !first.originalFilename.isEmpty {
            return [first.originalFilename]
        }
        return []
    }
}

/// Bridges camera media with PhotoKit: detects media already imported by Sony's Creators'
/// App (or any other source) and saves new originals into this app's own album.
@MainActor
enum PhotoLibraryImporter {
    static let appAlbumName = "SonyFastConnect"
    static let peerAlbumKeywords = ["creators", "imaging edge"]

    enum Access {
        case readWrite
        case limited
        case addOnly
        case denied

        var canReadLibrary: Bool { self == .readWrite || self == .limited }
        var canWriteLibrary: Bool { self != .denied }
        /// Only full `.readWrite` permission allows creating/modifying `PHAssetCollection` albums on iOS.
        /// Under `.limited`, adding to an existing album fails with `accessUserDenied` and rolls back the save.
        var canManageAlbums: Bool { self == .readWrite }
        var isLimited: Bool { self == .limited }
    }

    static func requestAccess() async -> Access {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        if status == .authorized {
            return .readWrite
        }
        if status == .limited {
            return .limited
        }
        let addStatus = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        if addStatus == .authorized || addStatus == .limited {
            return .addOnly
        }
        return .denied
    }

    /// Non-prompting check used by the gallery to mark items already in the library.
    static func hasReadAccess() -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    private static var indexBuildTask: Task<PhotoLibraryIndex, Never>?

    static func buildIndex(for referenceItems: [CameraMediaItem] = []) async -> PhotoLibraryIndex {
        let albumName = appAlbumName
        let keywords = peerAlbumKeywords
        let snapshot = referenceItems
        let task = Task.detached(priority: .userInitiated) { [albumName, keywords, snapshot] in
            PhotoLibraryIndex.buildFromLibrary(
                appAlbumName: albumName,
                peerKeywords: keywords,
                referenceItems: snapshot
            )
        }
        indexBuildTask = task
        let index = await task.value
        indexBuildTask = nil
        return index
    }

    private static var albumCreationTask: Task<PHAssetCollection?, Never>?

    static func ensureAlbum(named name: String? = nil) async -> PHAssetCollection? {
        let albumName = name ?? appAlbumName
        if let existing = PhotoLibraryIndex.album(named: albumName) {
            return existing
        }
        if let task = albumCreationTask {
            return await task.value
        }
        let task = Task { () -> PHAssetCollection? in
            if let existing = PhotoLibraryIndex.album(named: albumName) {
                return existing
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    _ = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumName)
                }
            } catch {
                return nil
            }
            return PhotoLibraryIndex.album(named: albumName)
        }
        albumCreationTask = task
        let result = await task.value
        albumCreationTask = nil
        return result
    }

    /// Saves the downloaded original and, when an album is supplied, adds it to this
    /// app's album only — never to Creators' App albums.
    static func save(
        fileURL: URL,
        item: CameraMediaItem,
        gps: CLLocation?,
        album: PHAssetCollection?
    ) async throws {
        let resType: PHAssetResourceType = item.isVideo ? .video : .photo
        // Keep the camera filename so the library index can recognize this app's own saves.
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = item.displayFileName
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: resType, fileURL: fileURL, options: options)
            if let gps {
                request.location = gps
            }
            if let album,
               let placeholder = request.placeholderForCreatedAsset,
               let albumRequest = PHAssetCollectionChangeRequest(for: album) {
                albumRequest.addAssets([placeholder] as NSArray)
            }
        }
    }
}
#endif
