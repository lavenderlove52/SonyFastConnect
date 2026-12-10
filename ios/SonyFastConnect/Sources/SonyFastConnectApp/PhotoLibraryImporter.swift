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

    /// Scans the Creators' App albums when present, otherwise the whole library.
    /// Must run off the main actor; PhotoKit fetch results are safe to read there.
    static func buildFromLibrary(appAlbumName: String, peerKeywords: [String]) -> PhotoLibraryIndex {
        var entriesByFileName: [String: [Entry]] = [:]

        func ingest(_ assets: PHFetchResult<PHAsset>) {
            assets.enumerateObjects { asset, _, _ in
                autoreleasepool {
                    guard let fileName = originalFileName(for: asset) else { return }
                    let key = normalizedFileName(fileName)
                    guard !key.isEmpty else { return }
                    entriesByFileName[key, default: []].append(Entry(
                        creationDate: asset.creationDate,
                        isVideo: asset.mediaType == .video
                    ))
                }
            }
        }

        let peerCollections = peerAlbums(appAlbumName: appAlbumName, peerKeywords: peerKeywords)
        if peerCollections.isEmpty {
            ingest(PHAsset.fetchAssets(with: nil))
        } else {
            for collection in peerCollections {
                ingest(PHAsset.fetchAssets(in: collection, options: nil))
            }
            if let ownAlbum = album(named: appAlbumName) {
                ingest(PHAsset.fetchAssets(in: ownAlbum, options: nil))
            }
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

    private static func originalFileName(for asset: PHAsset) -> String? {
        let resources = PHAssetResource.assetResources(for: asset)
        let preferred: [PHAssetResourceType] = asset.mediaType == .video
            ? [.fullSizeVideo, .video]
            : [.fullSizePhoto, .photo]
        for type in preferred {
            if let resource = resources.first(where: { $0.type == type }) {
                return resource.originalFilename
            }
        }
        return resources.first?.originalFilename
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

    static func buildIndex() async -> PhotoLibraryIndex {
        if let task = indexBuildTask {
            return await task.value
        }
        let albumName = appAlbumName
        let keywords = peerAlbumKeywords
        let task = Task.detached(priority: .userInitiated) { [albumName, keywords] in
            PhotoLibraryIndex.buildFromLibrary(appAlbumName: albumName, peerKeywords: keywords)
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
