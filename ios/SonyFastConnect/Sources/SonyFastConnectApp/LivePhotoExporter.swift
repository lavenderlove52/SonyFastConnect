#if os(iOS) && canImport(UIKit) && canImport(AVFoundation) && canImport(CoreImage)
import Foundation
import UIKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import ImageIO
import Photos
import UniformTypeIdentifiers

// MARK: - Persistent LUT Library (`Documents/LUTs/`)

struct StoredLUTItem: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let fileURL: URL
}

@MainActor
final class LUTLibraryStore: ObservableObject {
    static let shared = LUTLibraryStore()

    @Published private(set) var savedLUTs: [StoredLUTItem] = []

    static var lutsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("LUTs", isDirectory: true)
    }

    init() {
        reload()
    }

    func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.lutsDirectory, withIntermediateDirectories: true)
        guard let urls = try? fm.contentsOfDirectory(at: Self.lutsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            savedLUTs = []
            return
        }
        savedLUTs = urls
            .filter { $0.pathExtension.lowercased() == "cube" }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            .map { StoredLUTItem(id: $0.lastPathComponent, name: $0.deletingPathExtension().lastPathComponent, fileURL: $0) }
    }

    func importLUT(from sourceURL: URL) throws -> StoredLUTItem {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        // Validate .cube format first
        _ = try ParsedCubeLUT.parse(from: sourceURL)

        let fm = FileManager.default
        try fm.createDirectory(at: Self.lutsDirectory, withIntermediateDirectories: true)

        let rawBase = sourceURL.deletingPathExtension().lastPathComponent
        let cleanBase = Self.sanitizeBaseName(rawBase) ?? "LUT"
        var dest = Self.lutsDirectory.appendingPathComponent("\(cleanBase).cube")

        // If user picked a file already inside our LUT library, return it directly instead of deleting it!
        if sourceURL.standardizedFileURL.path.caseInsensitiveCompare(dest.standardizedFileURL.path) == .orderedSame {
            reload()
            return StoredLUTItem(id: dest.lastPathComponent, name: dest.deletingPathExtension().lastPathComponent, fileURL: dest)
        }

        // Never silently overwrite an existing LUT; append a numeric suffix on name conflict.
        if fm.fileExists(atPath: dest.path) {
            var suffix = 2
            while fm.fileExists(atPath: dest.path) {
                dest = Self.lutsDirectory.appendingPathComponent("\(cleanBase)_\(suffix).cube")
                suffix += 1
            }
        }
        try fm.copyItem(at: sourceURL, to: dest)
        reload()
        return StoredLUTItem(id: dest.lastPathComponent, name: dest.deletingPathExtension().lastPathComponent, fileURL: dest)
    }

    func delete(_ item: StoredLUTItem) {
        try? FileManager.default.removeItem(at: item.fileURL)
        reload()
    }

    /// Renames a saved `.cube` LUT in `Documents/LUTs/` with dotfile protection,
    /// APFS case-only rename support, and conflict refusal.
    func rename(_ item: StoredLUTItem, to rawNewName: String) throws -> StoredLUTItem {
        guard let baseName = Self.sanitizeBaseName(rawNewName) else {
            throw NSError(domain: "LUTLibraryStore", code: -1, userInfo: [NSLocalizedDescriptionKey: "名称不能为空或以点号开头"])
        }
        let dest = Self.lutsDirectory.appendingPathComponent("\(baseName).cube")
        guard dest.standardizedFileURL != item.fileURL.standardizedFileURL else { return item }

        let isCaseOnlyRename = dest.lastPathComponent.caseInsensitiveCompare(item.fileURL.lastPathComponent) == .orderedSame
        if !isCaseOnlyRename && FileManager.default.fileExists(atPath: dest.path) {
            throw NSError(domain: "LUTLibraryStore", code: -2, userInfo: [NSLocalizedDescriptionKey: "已存在同名 LUT：\(baseName)"])
        }
        try FileManager.default.moveItem(at: item.fileURL, to: dest)
        reload()
        return StoredLUTItem(id: dest.lastPathComponent, name: baseName, fileURL: dest)
    }

    private static func sanitizeBaseName(_ raw: String) -> String? {
        var s = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        if s.lowercased().hasSuffix(".cube") {
            s = String(s.dropLast(5))
        }
        // Strip leading dots so the file can never become a hidden dotfile skipped by `reload()`.
        while s.hasPrefix(".") {
            s.removeFirst()
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}

// MARK: - Live Photo Export Configuration

enum LivePhotoLayoutMode: String, CaseIterable, Identifiable {
    case single = "单画面"
    case threePanelVertical = "三格竖屏"

    var id: String { rawValue }
}

enum LivePhotoBorderStyle: String, CaseIterable, Identifiable {
    case cinemaBlack = "电影黑框"
    case filmWhite = "胶片白框"
    case borderless = "无边框"

    var id: String { rawValue }

    var ciColor: CIColor {
        switch self {
        case .cinemaBlack, .borderless: return CIColor(red: 0, green: 0, blue: 0, alpha: 1)
        case .filmWhite:                return CIColor(red: 0.96, green: 0.96, blue: 0.95, alpha: 1)
        }
    }

    var borderFraction: CGFloat {
        switch self {
        case .borderless:  return 0.0
        case .cinemaBlack: return 0.024
        case .filmWhite:   return 0.032
        }
    }
}

enum LivePhotoResolutionPreset: String, CaseIterable, Identifiable {
    case phoneNative = "手机全屏"
    case vertical9x16 = "9:16 竖屏"
    case social3x4 = "3:4 小红书"
    case original = "原视频比例"

    var id: String { rawValue }

    @MainActor
    var subtitle: String {
        let size = resolvedPixelSize(sourceAspect: 16.0 / 9.0)
        return "\(Int(size.width))×\(Int(size.height))"
    }

    @MainActor
    func resolvedPixelSize(sourceAspect: CGFloat) -> CGSize {
        switch self {
        case .phoneNative:
            let bounds = UIScreen.main.nativeBounds
            // Cap width at 1080–1290 while keeping exact phone screen aspect ratio and even dimensions
            let rawW = min(bounds.width, bounds.height)
            let rawH = max(bounds.width, bounds.height)
            let scale = rawW > 1290 ? (1290.0 / rawW) : 1.0
            let w = Self.roundEven(rawW * scale)
            let h = Self.roundEven(rawH * scale)
            return CGSize(width: max(w, 720), height: max(h, 1280))
        case .vertical9x16:
            return CGSize(width: 1080, height: 1920)
        case .social3x4:
            return CGSize(width: 1080, height: 1440)
        case .original:
            let safeAspect = max(0.3, min(3.5, sourceAspect))
            if safeAspect >= 1.0 {
                let w: CGFloat = 1920
                let h = Self.roundEven(w / safeAspect)
                return CGSize(width: w, height: max(h, 480))
            } else {
                let h: CGFloat = 1920
                let w = Self.roundEven(h * safeAspect)
                return CGSize(width: max(w, 480), height: h)
            }
        }
    }

    private static func roundEven(_ v: CGFloat) -> CGFloat {
        CGFloat(Int((v / 2.0).rounded()) * 2)
    }
}

enum VideoColorLook: Equatable, Sendable {
    case none
    case slog3ToRec709
    case sonyFL
    case sonyFL2
    case sonyFL3
    case cinematic
    case japaneseFresh
    case customLUT(ParsedCubeLUT, intensity: Double)

    var displayName: String {
        switch self {
        case .none:                      return "原片"
        case .slog3ToRec709:             return "S-Log3 还原"
        case .sonyFL:                    return "FL 胶片"
        case .sonyFL2:                   return "FL2 暖胶片"
        case .sonyFL3:                   return "FL3 清透"
        case .cinematic:                 return "黑金电影"
        case .japaneseFresh:             return "日系清新"
        case .customLUT(let lut, _):     return "LUT: \(lut.name)"
        }
    }
}

struct LivePhotoClipInput: Sendable {
    let url: URL
    let startSeconds: Double
}

struct LivePhotoExportRequest: Sendable {
    let clips: [LivePhotoClipInput]       // 1 clip for .single; 1..3 clips for .threePanelVertical
    let layout: LivePhotoLayoutMode
    let borderStyle: LivePhotoBorderStyle
    let outputSize: CGSize
    let durationSeconds: Double           // 1.5 ... 5.0
    let coverPositionRatio: Double        // 0.0 ... 1.0 within duration
    let colorLook: VideoColorLook
}

/// Mature native iOS Live Photo synthesis engine:
/// Decodes 1 or 3 video clips with `AVAssetReader`, composites 1-up or 3-panel vertical stack + `.cube` 3D LUT on Metal GPU,
/// writes an Apple-compliant paired `.mov` (with `content.identifier` + `still-image-time` timed metadata track)
/// and Display P3 Key Photo `.jpg` (with MakerApple `"17"` UUID), then saves as a real iOS Live Photo via PhotoKit.
actor LivePhotoExporter {
    private let ciContext: CIContext
    private let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    init() {
        self.ciContext = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpaceCreateDeviceRGB(),
            .outputColorSpace: CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB(),
            .cacheIntermediates: true
        ])
    }

    /// Generates a fast static preview UIImage showing the exact layout, resolution aspect, borders, and LUT.
    func renderPreviewComposite(request: LivePhotoExportRequest) async throws -> UIImage {
        let previewScale: CGFloat = min(1.0, 900.0 / max(request.outputSize.width, request.outputSize.height))
        let previewSize = CGSize(
            width: max(2, CGFloat(Int((request.outputSize.width * previewScale / 2).rounded()) * 2)),
            height: max(2, CGFloat(Int((request.outputSize.height * previewScale / 2).rounded()) * 2))
        )

        var clipImages: [CIImage] = []
        let targetClips = normalizedClips(for: request)
        for clip in targetClips {
            let asset = AVURLAsset(url: clip.url)
            let assetDuration = try await asset.load(.duration).seconds
            guard assetDuration > 0.05 else {
                throw NSError(domain: "LivePhotoExporter", code: -15, userInfo: [NSLocalizedDescriptionKey: "视频时长过短，无法生成预览"])
            }
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            // Nearest-frame tolerance avoids noImageAtTime failures at clip edges.
            gen.requestedTimeToleranceBefore = .positiveInfinity
            gen.requestedTimeToleranceAfter = .positiveInfinity
            let rawSample = clip.startSeconds + request.durationSeconds * request.coverPositionRatio
            let sampleSec = min(max(0, rawSample), max(0, assetDuration - 0.05))
            let time = CMTime(seconds: sampleSec, preferredTimescale: 600)
            let (cg, _) = try await gen.image(at: time)
            clipImages.append(CIImage(cgImage: cg))
        }

        let composed = composeFrame(
            images: clipImages,
            layout: request.layout,
            borderStyle: request.borderStyle,
            canvasSize: previewSize,
            colorLook: request.colorLook
        )

        guard let outCG = ciContext.createCGImage(composed, from: CGRect(origin: .zero, size: previewSize), format: .RGBA8, colorSpace: displayP3) else {
            throw NSError(domain: "LivePhotoExporter", code: -1, userInfo: [NSLocalizedDescriptionKey: "预览帧渲染失败"])
        }
        return UIImage(cgImage: outCG)
    }

    /// Renders a short muted preview movie (~720p) through the same compositing path as export,
    /// so the studio can play the Live Photo result back inside the app.
    func renderPreviewMovie(request: LivePhotoExportRequest) async throws -> URL {
        let clips = normalizedClips(for: request)
        guard !clips.isEmpty else {
            throw NSError(domain: "LivePhotoExporter", code: -12, userInfo: [NSLocalizedDescriptionKey: "请先选择至少一段视频"])
        }

        let previewScale = min(1.0, 720.0 / max(request.outputSize.width, request.outputSize.height))
        func evenDimension(_ v: CGFloat) -> Int {
            let scaled = v * previewScale
            return max(2, Int((scaled / 2).rounded()) * 2)
        }
        let width = evenDimension(request.outputSize.width)
        let height = evenDimension(request.outputSize.height)
        let canvasSize = CGSize(width: CGFloat(width), height: CGFloat(height))

        let fps: Int32 = 30
        let duration = max(1.5, min(5.0, request.durationSeconds))
        let totalFrames = max(15, Int((duration * Double(fps)).rounded()))

        var readers: [ClipFrameReader] = []
        for clip in clips {
            readers.append(try await ClipFrameReader(url: clip.url, startSeconds: clip.startSeconds, durationSeconds: duration))
        }
        defer { for r in readers { r.cancel() } }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sfc-live-preview-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        defer {
            if writer.status != .completed {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: url)
            }
        }
        let bitRate = max(2_000_000, Int(Double(width * height) * 3.0))
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(videoInput)
        guard writer.startWriting() else {
            writer.cancelWriting()
            throw writer.error ?? NSError(domain: "LivePhotoExporter", code: -13, userInfo: [NSLocalizedDescriptionKey: "无法启动预览写入器"])
        }
        writer.startSession(atSourceTime: .zero)

        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        for frameIdx in 0..<totalFrames {
            try Task.checkCancellation()
            let relSec = Double(frameIdx) / Double(fps)
            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)

            var frameImages: [CIImage] = []
            for reader in readers {
                if let img = reader.frame(atRelativeSeconds: relSec) {
                    frameImages.append(img)
                }
            }
            guard !frameImages.isEmpty else { continue }

            let composed = composeFrame(
                images: frameImages,
                layout: request.layout,
                borderStyle: request.borderStyle,
                canvasSize: canvasSize,
                colorLook: request.colorLook
            )

            while !videoInput.isReadyForMoreMediaData {
                if writer.status == .failed {
                    throw writer.error ?? NSError(domain: "LivePhotoExporter", code: -14, userInfo: [NSLocalizedDescriptionKey: "预览视频写入失败"])
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let pool = adaptor.pixelBufferPool else {
                throw NSError(domain: "LivePhotoExporter", code: -5, userInfo: [NSLocalizedDescriptionKey: "无法分配 GPU 帧缓冲区"])
            }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            guard let pb = pixelBuffer else {
                throw NSError(domain: "LivePhotoExporter", code: -16, userInfo: [NSLocalizedDescriptionKey: "无法创建预览帧缓冲"])
            }
            ciContext.render(composed, to: pb, bounds: canvasRect, colorSpace: displayP3)
            guard adaptor.append(pb, withPresentationTime: pts) else {
                throw writer.error ?? NSError(domain: "LivePhotoExporter", code: -16, userInfo: [NSLocalizedDescriptionKey: "预览帧写入失败"])
            }
        }

        videoInput.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? NSError(domain: "LivePhotoExporter", code: -14, userInfo: [NSLocalizedDescriptionKey: "预览视频写入失败"])
        }
        return url
    }

    /// Exports and saves a genuine Apple Live Photo to the iPhone Photos library.
    func exportAndSave(
        request: LivePhotoExportRequest,
        onProgress: @Sendable (Double, String) -> Void
    ) async throws {
        let clips = normalizedClips(for: request)
        guard !clips.isEmpty else {
            throw NSError(domain: "LivePhotoExporter", code: -2, userInfo: [NSLocalizedDescriptionKey: "请先选择至少一段视频"])
        }

        let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard auth == .authorized || auth == .limited else {
            throw NSError(domain: "LivePhotoExporter", code: -3, userInfo: [NSLocalizedDescriptionKey: "未授予「照片」写入权限，请在系统设置开启"])
        }

        let assetIdentifier = UUID().uuidString
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("sfc-live-\(assetIdentifier)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let movURL = workDir.appendingPathComponent("live_video.mov")
        let jpgURL = workDir.appendingPathComponent("live_cover.jpg")

        let fps: Int32 = 30
        let duration = max(1.5, min(5.0, request.durationSeconds))
        let totalFrames = max(15, Int((duration * Double(fps)).rounded()))
        let coverFrameIndex = max(0, min(totalFrames - 1, Int((Double(totalFrames - 1) * request.coverPositionRatio).rounded())))

        onProgress(0.05, "正在初始化视频解码器...")

        // 1. Open one AVAssetReader per clip (each configured to its own trimmed start window)
        var readers: [ClipFrameReader] = []
        for clip in clips {
            let reader = try await ClipFrameReader(url: clip.url, startSeconds: clip.startSeconds, durationSeconds: duration)
            readers.append(reader)
        }
        defer {
            for r in readers { r.cancel() }
        }

        // 2. Configure AVAssetWriter with Apple Live Photo QuickTime metadata + `still-image-time` track
        let writer = try AVAssetWriter(outputURL: movURL, fileType: .mov)
        let idMeta = AVMutableMetadataItem()
        idMeta.keySpace = .quickTimeMetadata
        idMeta.key = "com.apple.quicktime.content.identifier" as (NSCopying & NSObjectProtocol)
        idMeta.dataType = kCMMetadataBaseDataType_UTF8 as String
        idMeta.value = assetIdentifier as (NSCopying & NSObjectProtocol)
        writer.metadata = [idMeta]

        let width = Int(request.outputSize.width)
        let height = Int(request.outputSize.height)
        let bitRate = max(6_000_000, Int(Double(width * height) * 5.0))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false

        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: bufferAttrs
        )
        writer.add(videoInput)

        // Timed metadata track for `still-image-time` (required for iOS Photos to recognize Live Photo)
        let stillTimeSpec: NSDictionary = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as NSString: "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as NSString: kCMMetadataBaseDataType_SInt8
        ]
        var metaFormatDesc: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [stillTimeSpec] as CFArray,
            formatDescriptionOut: &metaFormatDesc
        )
        let metaInput = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: metaFormatDesc)
        metaInput.expectsMediaDataInRealTime = false
        let metaAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metaInput)
        writer.add(metaInput)

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "LivePhotoExporter", code: -4, userInfo: [NSLocalizedDescriptionKey: "无法启动 Live 视频写入器"])
        }
        defer {
            if writer.status != .completed && writer.status != .unknown {
                writer.cancelWriting()
            }
        }
        writer.startSession(atSourceTime: .zero)

        // 3. Frame-by-frame Metal GPU composite + LUT grading + immediate cover CGImage capture
        // (rendering coverCG inside the loop avoids holding lazy CIImage references to recycled CVPixelBuffers).
        var coverCGImage: CGImage?
        let canvasRect = CGRect(x: 0, y: 0, width: width, height: height)

        for frameIdx in 0..<totalFrames {
            try Task.checkCancellation()
            let relSec = Double(frameIdx) / Double(fps)
            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)

            var frameImages: [CIImage] = []
            for reader in readers {
                if let img = reader.frame(atRelativeSeconds: relSec) {
                    frameImages.append(img)
                }
            }
            guard !frameImages.isEmpty else { continue }

            let composed = composeFrame(
                images: frameImages,
                layout: request.layout,
                borderStyle: request.borderStyle,
                canvasSize: request.outputSize,
                colorLook: request.colorLook
            )

            if frameIdx == coverFrameIndex || coverCGImage == nil {
                coverCGImage = ciContext.createCGImage(composed, from: canvasRect, format: .RGBA8, colorSpace: displayP3)
            }

            while !videoInput.isReadyForMoreMediaData {
                try Task.checkCancellation()
                if writer.status == .failed || writer.status == .cancelled {
                    throw writer.error ?? NSError(domain: "LivePhotoExporter", code: -6, userInfo: [NSLocalizedDescriptionKey: "Live 视频写入中断"])
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }

            guard let pool = adaptor.pixelBufferPool else {
                throw NSError(domain: "LivePhotoExporter", code: -5, userInfo: [NSLocalizedDescriptionKey: "无法分配 GPU 帧缓冲区"])
            }
            var pixelBuffer: CVPixelBuffer?
            let pbStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            guard pbStatus == kCVReturnSuccess, let pb = pixelBuffer else {
                throw NSError(domain: "LivePhotoExporter", code: -5, userInfo: [NSLocalizedDescriptionKey: "创建像素缓冲失败（\(pbStatus)）"])
            }

            ciContext.render(composed, to: pb, bounds: canvasRect, colorSpace: displayP3)
            guard adaptor.append(pb, withPresentationTime: pts) else {
                throw writer.error ?? NSError(domain: "LivePhotoExporter", code: -6, userInfo: [NSLocalizedDescriptionKey: "写入视频帧失败"])
            }

            if frameIdx % 5 == 0 || frameIdx == totalFrames - 1 {
                let p = 0.1 + 0.72 * (Double(frameIdx + 1) / Double(totalFrames))
                onProgress(p, "正在渲染 Live 图帧（\(frameIdx + 1)/\(totalFrames)）...")
            }
        }

        // Write `still-image-time` metadata group at the cover frame timestamp
        while !metaInput.isReadyForMoreMediaData {
            try Task.checkCancellation()
            if writer.status == .failed || writer.status == .cancelled {
                throw writer.error ?? NSError(domain: "LivePhotoExporter", code: -6, userInfo: [NSLocalizedDescriptionKey: "Live 元数据写入中断"])
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let stillItem = AVMutableMetadataItem()
        stillItem.key = "com.apple.quicktime.still-image-time" as (NSCopying & NSObjectProtocol)
        stillItem.keySpace = .quickTimeMetadata
        stillItem.value = NSNumber(value: Int8(0))
        stillItem.dataType = kCMMetadataBaseDataType_SInt8 as String
        let stillTime = CMTime(value: CMTimeValue(coverFrameIndex), timescale: fps)
        let stillRange = CMTimeRange(start: stillTime, duration: CMTime(value: 1, timescale: fps))
        metaAdaptor.append(AVTimedMetadataGroup(items: [stillItem], timeRange: stillRange))

        videoInput.markAsFinished()
        metaInput.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "LivePhotoExporter", code: -6, userInfo: [NSLocalizedDescriptionKey: "Live 视频封装失败"])
        }

        // 4. Write paired Key Photo JPEG with MakerApple `"17": assetIdentifier`
        onProgress(0.86, "正在生成配对封面图...")
        guard let coverCG = coverCGImage else {
            throw NSError(domain: "LivePhotoExporter", code: -7, userInfo: [NSLocalizedDescriptionKey: "生成封面图失败"])
        }
        try writePairedLivePhotoJPEG(cgImage: coverCG, assetIdentifier: assetIdentifier, to: jpgURL)

        // 5. Save paired (photo + pairedVideo) to iPhone Photos as a genuine Live Photo!
        onProgress(0.94, "正在保存到系统相册（Live Photo）...")
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            req.addResource(with: .photo, fileURL: jpgURL, options: nil)
            req.addResource(with: .pairedVideo, fileURL: movURL, options: nil)
        }
        onProgress(1.0, "已保存为实况照片 (Live Photo)！")
    }

    // MARK: - Frame Compositing & LUT Grading

    private func normalizedClips(for request: LivePhotoExportRequest) -> [LivePhotoClipInput] {
        switch request.layout {
        case .single:
            return Array(request.clips.prefix(1))
        case .threePanelVertical:
            if request.clips.count >= 3 {
                return Array(request.clips.prefix(3))
            } else if let first = request.clips.first {
                // If user only picked 1 or 2 clips, auto-fill remaining panels from the first clip
                var padded = request.clips
                while padded.count < 3 {
                    padded.append(first)
                }
                return padded
            }
            return []
        }
    }

    private func composeFrame(
        images: [CIImage],
        layout: LivePhotoLayoutMode,
        borderStyle: LivePhotoBorderStyle,
        canvasSize: CGSize,
        colorLook: VideoColorLook
    ) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        var bg = CIImage(color: borderStyle.ciColor).cropped(to: canvasRect)

        switch layout {
        case .single:
            if let first = images.first {
                let pad = canvasSize.width * borderStyle.borderFraction
                let targetRect = canvasRect.insetBy(dx: pad, dy: pad)
                let graded = applyColorLook(to: first, look: colorLook)
                let fitted = aspectFill(graded, into: targetRect)
                bg = fitted.composited(over: bg).cropped(to: canvasRect)
            }

        case .threePanelVertical:
            // Stack 3 landscape panels vertically (top, middle, bottom) in CoreImage bottom-up coordinates
            let padX = canvasSize.width * borderStyle.borderFraction
            let gap = canvasSize.width * borderStyle.borderFraction
            let topBottomMargin = max(gap * 1.4, (canvasSize.height - (canvasSize.width - padX * 2) * (9.0 / 16.0) * 3.0 - gap * 2.0) * 0.5)
            let clampedMargin = max(gap, min(topBottomMargin, canvasSize.height * 0.16))
            let panelW = canvasSize.width - padX * 2
            let panelH = (canvasSize.height - clampedMargin * 2 - gap * 2) / 3.0

            // Panel 0 = top, Panel 1 = middle, Panel 2 = bottom (CoreImage y=0 is bottom!)
            for idx in 0..<min(3, images.count) {
                let graded = applyColorLook(to: images[idx], look: colorLook)
                let rowFromBottom = CGFloat(2 - idx)
                let y = clampedMargin + rowFromBottom * (panelH + gap)
                let rect = CGRect(x: padX, y: y, width: panelW, height: panelH)
                let fitted = aspectFill(graded, into: rect)
                bg = fitted.composited(over: bg).cropped(to: canvasRect)
            }
        }

        return bg
    }

    private func aspectFill(_ image: CIImage, into target: CGRect) -> CIImage {
        let src = image.extent
        guard src.width > 0, src.height > 0, target.width > 0, target.height > 0 else { return image }
        let scale = max(target.width / src.width, target.height / src.height)
        let scaledW = src.width * scale
        let scaledH = src.height * scale
        let dx = target.midX - scaledW * 0.5 - src.minX * scale
        let dy = target.midY - scaledH * 0.5 - src.minY * scale
        let transform = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
        return image.transformed(by: transform).cropped(to: target)
    }

    private func applyColorLook(to input: CIImage, look: VideoColorLook) -> CIImage {
        var img = input
        switch look {
        case .none:
            return img

        case .slog3ToRec709:
            // Classic Sony S-Log3 -> Rec.709 S-curve in perceptual sRGB gamma space + saturation
            let toSRGB = CIFilter.linearToSRGBToneCurve()
            toSRGB.inputImage = img
            if let srgb = toSRGB.outputImage {
                let curve = CIFilter.toneCurve()
                curve.inputImage = srgb
                curve.point0 = CGPoint(x: 0.0, y: 0.0)
                curve.point1 = CGPoint(x: 0.22, y: 0.12)
                curve.point2 = CGPoint(x: 0.45, y: 0.48)
                curve.point3 = CGPoint(x: 0.72, y: 0.84)
                curve.point4 = CGPoint(x: 1.0, y: 1.0)
                if let curved = curve.outputImage {
                    let toLinear = CIFilter.sRGBToneCurveToLinear()
                    toLinear.inputImage = curved
                    if let out = toLinear.outputImage { img = out }
                }
            }

            let cc = CIFilter.colorControls()
            cc.inputImage = img
            cc.contrast = 1.16
            cc.saturation = 1.30
            if let out = cc.outputImage { img = out }
            return img

        case .sonyFL:
            let cc = CIFilter.colorControls()
            cc.inputImage = img
            cc.contrast = 1.12
            cc.saturation = 0.92
            if let out = cc.outputImage { img = out }
            let wb = CIFilter.temperatureAndTint()
            wb.inputImage = img
            wb.neutral = CIVector(x: 6500, y: 0)
            wb.targetNeutral = CIVector(x: 6150, y: 3)
            if let out = wb.outputImage { img = out }
            return img

        case .sonyFL2:
            let exp = CIFilter.exposureAdjust()
            exp.inputImage = img
            exp.ev = 0.14
            if let out = exp.outputImage { img = out }
            let cc = CIFilter.colorControls()
            cc.inputImage = img
            cc.contrast = 1.02
            cc.saturation = 0.86
            if let out = cc.outputImage { img = out }
            let wb = CIFilter.temperatureAndTint()
            wb.inputImage = img
            wb.neutral = CIVector(x: 6500, y: 0)
            wb.targetNeutral = CIVector(x: 5850, y: 5)
            if let out = wb.outputImage { img = out }
            let curve = CIFilter.toneCurve()
            curve.inputImage = img
            curve.point0 = CGPoint(x: 0.0, y: 0.04)
            curve.point1 = CGPoint(x: 0.25, y: 0.26)
            curve.point2 = CGPoint(x: 0.5, y: 0.51)
            curve.point3 = CGPoint(x: 0.75, y: 0.76)
            curve.point4 = CGPoint(x: 1.0, y: 0.96)
            if let out = curve.outputImage { img = out }
            return img

        case .sonyFL3:
            let exp = CIFilter.exposureAdjust()
            exp.inputImage = img
            exp.ev = 0.18
            if let out = exp.outputImage { img = out }
            let cc = CIFilter.colorControls()
            cc.inputImage = img
            cc.contrast = 1.15
            cc.saturation = 0.95
            if let out = cc.outputImage { img = out }
            let wb = CIFilter.temperatureAndTint()
            wb.inputImage = img
            wb.neutral = CIVector(x: 6500, y: 0)
            wb.targetNeutral = CIVector(x: 6950, y: -5)
            if let out = wb.outputImage { img = out }
            return img

        case .cinematic:
            let cc = CIFilter.colorControls()
            cc.inputImage = img
            cc.contrast = 1.22
            cc.saturation = 0.88
            if let out = cc.outputImage { img = out }
            let wb = CIFilter.temperatureAndTint()
            wb.inputImage = img
            wb.neutral = CIVector(x: 6500, y: 0)
            wb.targetNeutral = CIVector(x: 5950, y: 6)
            if let out = wb.outputImage { img = out }
            let vig = CIFilter.vignette()
            vig.inputImage = img
            vig.intensity = 0.40
            vig.radius = 1.8
            if let out = vig.outputImage { img = out }
            return img

        case .japaneseFresh:
            let exp = CIFilter.exposureAdjust()
            exp.inputImage = img
            exp.ev = 0.30
            if let out = exp.outputImage { img = out }
            let cc = CIFilter.colorControls()
            cc.inputImage = img
            cc.contrast = 0.90
            cc.saturation = 0.92
            if let out = cc.outputImage { img = out }
            let wb = CIFilter.temperatureAndTint()
            wb.inputImage = img
            wb.neutral = CIVector(x: 6500, y: 0)
            wb.targetNeutral = CIVector(x: 7000, y: 4)
            if let out = wb.outputImage { img = out }
            return img

        case .customLUT(let lut, let intensity):
            guard intensity > 0.01 else { return img }
            let cube = CIFilter.colorCubeWithColorSpace()
            cube.inputImage = img
            cube.cubeDimension = Float(lut.dimension)
            cube.cubeData = lut.cubeData
            cube.colorSpace = displayP3
            guard let lutOut = cube.outputImage else { return img }
            if intensity >= 0.99 {
                return lutOut
            }
            let dissolve = CIFilter.dissolveTransition()
            dissolve.inputImage = img
            dissolve.targetImage = lutOut
            dissolve.time = Float(intensity)
            return dissolve.outputImage ?? lutOut
        }
    }

    private func writePairedLivePhotoJPEG(cgImage: CGImage, assetIdentifier: String, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "LivePhotoExporter", code: -8, userInfo: [NSLocalizedDescriptionKey: "无法创建配对封面图文件"])
        }
        let metadata: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.94,
            kCGImagePropertyMakerAppleDictionary: ["17": assetIdentifier]
        ]
        CGImageDestinationAddImage(dest, cgImage, metadata as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "LivePhotoExporter", code: -9, userInfo: [NSLocalizedDescriptionKey: "写入 Live 封面图失败"])
        }
    }
}

// MARK: - Sequential AVAssetReader helper with orientation correction

private final class ClipFrameReader {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let transform: CGAffineTransform
    private let startSeconds: Double
    private var lastImage: CIImage?
    private var nextImage: CIImage?
    private var nextPTS: Double = -1

    init(url: URL, startSeconds: Double, durationSeconds: Double) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "LivePhotoExporter", code: -10, userInfo: [NSLocalizedDescriptionKey: "视频文件不含视频轨道"])
        }
        let assetDuration = try await asset.load(.duration).seconds
        let clampedStart = max(0, min(startSeconds, max(0, assetDuration - 0.5)))
        let clampedDur = min(durationSeconds + 0.5, max(0.5, assetDuration - clampedStart))

        let prefTransform = try await track.load(.preferredTransform)
        // CoreImage origin is bottom-left while AVFoundation preferredTransform is top-left UIKit coordinates
        self.transform = prefTransform.inverted()
        self.startSeconds = clampedStart

        let r = try AVAssetReader(asset: asset)
        r.timeRange = CMTimeRange(
            start: CMTime(seconds: clampedStart, preferredTimescale: 600),
            duration: CMTime(seconds: clampedDur, preferredTimescale: 600)
        )
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        out.alwaysCopiesSampleData = false
        r.add(out)
        guard r.startReading() else {
            throw r.error ?? NSError(domain: "LivePhotoExporter", code: -11, userInfo: [NSLocalizedDescriptionKey: "无法读取视频帧"])
        }
        self.reader = r
        self.output = out
    }

    func frame(atRelativeSeconds relSec: Double) -> CIImage? {
        let targetAbs = startSeconds + relSec
        while nextPTS <= targetAbs {
            if let n = nextImage {
                lastImage = n
            }
            guard let sample = output.copyNextSampleBuffer(),
                  let pb = CMSampleBufferGetImageBuffer(sample) else {
                nextImage = nil
                break
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let rawCI = CIImage(cvPixelBuffer: pb)
            let oriented = rawCI.transformed(by: transform)
            // Normalize origin to (0, 0)
            let normalized = oriented.transformed(by: CGAffineTransform(translationX: -oriented.extent.minX, y: -oriented.extent.minY))
            nextImage = normalized
            nextPTS = pts
            if pts >= targetAbs {
                lastImage = normalized
                break
            }
        }
        return lastImage ?? nextImage
    }

    func cancel() {
        reader.cancelReading()
    }
}
#endif
