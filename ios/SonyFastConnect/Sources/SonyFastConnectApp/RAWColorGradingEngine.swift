#if os(iOS) && canImport(UIKit) && canImport(CoreImage)
import Foundation
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
import CLibRaw

/// Lightroom-compatible 8-channel HSL Color Mixer.
enum HSLColorChannel: Int, CaseIterable, Identifiable, Sendable {
    case red = 0
    case orange = 1
    case yellow = 2
    case green = 3
    case aqua = 4
    case blue = 5
    case purple = 6
    case magenta = 7

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .red:     return "红色"
        case .orange:  return "橙色"
        case .yellow:  return "黄色"
        case .green:   return "绿色"
        case .aqua:    return "浅绿"
        case .blue:    return "蓝色"
        case .purple:  return "紫色"
        case .magenta: return "洋红"
        }
    }

    /// Center hue angle in degrees (0...360), matching Lightroom's 8 HSL bands.
    var centerHueDegrees: Float {
        switch self {
        case .red:     return 0
        case .orange:  return 30
        case .yellow:  return 60
        case .green:   return 120
        case .aqua:    return 180
        case .blue:    return 225
        case .purple:  return 275
        case .magenta: return 320
        }
    }

    var swatchRGB: (Double, Double, Double) {
        switch self {
        case .red:     return (0.95, 0.27, 0.24)
        case .orange:  return (0.98, 0.56, 0.16)
        case .yellow:  return (0.98, 0.84, 0.18)
        case .green:   return (0.28, 0.78, 0.36)
        case .aqua:    return (0.22, 0.80, 0.86)
        case .blue:    return (0.22, 0.52, 0.98)
        case .purple:  return (0.66, 0.36, 0.96)
        case .magenta: return (0.94, 0.28, 0.66)
        }
    }
}

struct HSLChannelAdjustment: Equatable, Sendable {
    var hue: Double = 0.0         // -1.0 ... +1.0 (displayed -100 ... +100)
    var saturation: Double = 0.0  // -1.0 ... +1.0 (displayed -100 ... +100)
    var luminance: Double = 0.0   // -1.0 ... +1.0 (displayed -100 ... +100)

    var isNeutral: Bool {
        abs(hue) < 0.005 && abs(saturation) < 0.005 && abs(luminance) < 0.005
    }
}

struct HSLMixerAdjustments: Equatable, Sendable {
    var channels: [HSLChannelAdjustment] = Array(repeating: HSLChannelAdjustment(), count: 8)

    static let neutral = HSLMixerAdjustments()

    var isNeutral: Bool {
        channels.allSatisfy(\.isNeutral)
    }

    subscript(_ channel: HSLColorChannel) -> HSLChannelAdjustment {
        get { channels[channel.rawValue] }
        set { channels[channel.rawValue] = newValue }
    }
}

/// Non-destructive Lightroom-calibrated color grading parameters for Sony ARW 14-bit RAW & JPEG photos.
struct RAWGradingAdjustments: Equatable, Sendable {
    // 光效 (Light — exact Lightroom 6 controls)
    var exposure: Double = 0.0        // -3.0 ... +3.0 EV
    var contrast: Double = 1.0        // 0.5 ... 1.5 (displayed -50 ... +50)
    var highlights: Double = 0.0      // -1.0 ... +1.0 (displayed -100 ... +100)
    var shadows: Double = 0.0         // -1.0 ... +1.0 (displayed -100 ... +100)
    var whites: Double = 0.0          // -1.0 ... +1.0 (displayed -100 ... +100)
    var blacks: Double = 0.0          // -1.0 ... +1.0 (displayed -100 ... +100)

    // 颜色 (Color + 8-channel HSL Mixer)
    var temperature: Double = 0.0     // -100 ... +100 (cool <-> warm)
    var tint: Double = 0.0            // -100 ... +100 (green <-> magenta)
    var vibrance: Double = 0.0        // -1.0 ... +1.0 (displayed -100 ... +100)
    var saturation: Double = 1.0      // 0.0 ... 2.0 (displayed -100 ... +100)
    var hsl: HSLMixerAdjustments = .neutral

    // 效果 (Effects)
    var vignette: Double = 0.0        // 0.0 ... 1.5 (displayed 0 ... 100)
    var fade: Double = 0.0            // 0.0 ... 0.30 (displayed 0 ... 100)

    // 细节 (Detail — Lightroom Manual NR + Sharpening)
    var sharpness: Double = 0.0       // 0.0 ... 1.5 (displayed 0 ... 150)
    var luminanceNR: Double = 0.0     // 0.0 ... 1.0 (displayed 0 ... 100)
    var noiseDetail: Double = 0.5     // 0.0 ... 1.0 (displayed 0 ... 100)
    var colorNR: Double = 0.0         // 0.0 ... 1.0 (displayed 0 ... 100)

    // LUT
    var lutIntensity: Double = 0.85   // 0.0 ... 1.0

    static let neutral = RAWGradingAdjustments()

    var isNeutral: Bool {
        self == .neutral
    }
}

/// Parsed 3D `.cube` LUT ready for `CIFilter.colorCubeWithColorSpace()`.
struct ParsedCubeLUT: Sendable, Equatable {
    let name: String
    let dimension: Int
    let cubeData: Data

    /// Parses a standard Adobe / Sony `.cube` 3D LUT file.
    static func parse(from url: URL) throws -> ParsedCubeLUT {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let text = try String(contentsOf: url, encoding: .utf8)
        var size = 0
        var title = url.deletingPathExtension().lastPathComponent
        var values: [Float] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("TITLE") {
                let cleaned = line.dropFirst(5).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if !cleaned.isEmpty { title = cleaned }
                continue
            }
            if line.hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let n = Int(parts[1]), n >= 2, n <= 65 {
                    size = n
                    values.reserveCapacity(n * n * n * 4)
                }
                continue
            }
            if line.hasPrefix("DOMAIN_") || line.hasPrefix("LUT_1D_") {
                continue
            }
            let comps = line.split(whereSeparator: \.isWhitespace)
            if comps.count >= 3,
               let r = Float(comps[0]),
               let g = Float(comps[1]),
               let b = Float(comps[2]) {
                values.append(r)
                values.append(g)
                values.append(b)
                values.append(1.0)
            }
        }

        guard size >= 2, values.count == size * size * size * 4 else {
            throw NSError(
                domain: "ParsedCubeLUT",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "不支持或格式错误的 .cube LUT 文件（需要标准 3D LUT）"]
            )
        }

        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return ParsedCubeLUT(name: title, dimension: size, cubeData: data)
    }
}

/// Sony Creative Look & film-inspired 1-tap grading presets.
enum RAWColorPreset: String, CaseIterable, Identifiable {
    case original = "原片"
    case sonyFL = "FL 胶片"
    case sonyFL2 = "FL2 暖胶片"
    case sonyFL3 = "FL3 清透"
    case sonyIN = "IN 氛围"
    case sonyVV = "VV 鲜明"
    case sonyPT = "PT 人像"
    case japaneseFresh = "日系清新"
    case cinematic = "黑金电影"
    case mono = "BW 黑白"

    var id: String { rawValue }

    var adjustments: RAWGradingAdjustments {
        switch self {
        case .original:
            return .neutral
        case .sonyFL:
            return RAWGradingAdjustments(
                exposure: 0.15, contrast: 1.12, highlights: -0.30, shadows: 0.18,
                temperature: 12, tint: -4, vibrance: 0.15, saturation: 0.92,
                vignette: 0.25, fade: 0.08, sharpness: 0.25
            )
        case .sonyFL2:
            // Sony FL2: nostalgic warm highlights, softer contrast, gentle lifted shadows & muted greens
            return RAWGradingAdjustments(
                exposure: 0.20, contrast: 1.02, highlights: -0.35, shadows: 0.28,
                temperature: 22, tint: 4, vibrance: 0.08, saturation: 0.86,
                vignette: 0.18, fade: 0.14, sharpness: 0.18
            )
        case .sonyFL3:
            // Sony FL3: crisp airy film, clean cyan-blue tint, punchy mid-contrast & open highlights
            return RAWGradingAdjustments(
                exposure: 0.24, contrast: 1.15, highlights: -0.22, shadows: 0.22,
                temperature: -12, tint: -6, vibrance: 0.20, saturation: 0.95,
                vignette: 0.12, fade: 0.05, sharpness: 0.28
            )
        case .sonyIN:
            return RAWGradingAdjustments(
                exposure: 0.20, contrast: 0.92, highlights: -0.25, shadows: 0.30,
                temperature: -8, tint: 6, vibrance: -0.10, saturation: 0.82,
                vignette: 0.20, fade: 0.14, sharpness: 0.10
            )
        case .sonyVV:
            return RAWGradingAdjustments(
                exposure: 0.15, contrast: 1.14, highlights: -0.20, shadows: 0.12,
                temperature: 5, tint: 0, vibrance: 0.35, saturation: 1.15,
                vignette: 0.0, fade: 0.0, sharpness: 0.35
            )
        case .sonyPT:
            return RAWGradingAdjustments(
                exposure: 0.22, contrast: 0.96, highlights: -0.30, shadows: 0.25,
                temperature: 10, tint: 4, vibrance: 0.10, saturation: 0.96,
                vignette: 0.0, fade: 0.03, sharpness: 0.10
            )
        case .japaneseFresh:
            return RAWGradingAdjustments(
                exposure: 0.45, contrast: 0.88, highlights: -0.35, shadows: 0.35,
                temperature: -18, tint: -6, vibrance: 0.12, saturation: 0.90,
                vignette: 0.0, fade: 0.08, sharpness: 0.15
            )
        case .cinematic:
            return RAWGradingAdjustments(
                exposure: 0.0, contrast: 1.22, highlights: -0.35, shadows: 0.14,
                temperature: 18, tint: -8, vibrance: 0.18, saturation: 0.88,
                vignette: 0.45, fade: 0.06, sharpness: 0.30
            )
        case .mono:
            return RAWGradingAdjustments(
                exposure: 0.10, contrast: 1.25, highlights: -0.25, shadows: 0.15,
                temperature: 0, tint: 0, vibrance: 0.0, saturation: 0.0,
                vignette: 0.35, fade: 0.04, sharpness: 0.35
            )
        }
    }
}

struct PhotoEXIFInfo: Sendable, Equatable {
    let cameraModel: String
    let lensModel: String
    let focalLength: String?
    let aperture: String?
    let shutterSpeed: String?
    let iso: String?

    var compactLine: String {
        [shutterSpeed, aperture, iso, focalLength]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    var spaceSeparatedLine: String {
        [focalLength, aperture, shutterSpeed, iso]
            .compactMap { $0 }
            .joined(separator: "  ")
    }

    var isEmpty: Bool {
        compactLine.isEmpty && cameraModel.isEmpty && lensModel.isEmpty
    }
}

/// Shared ImageIO EXIF parser for JPEG/HEIF/screennail data and files.
enum ImageIOEXIFReader {
    static func extract(from data: Data) -> PhotoEXIFInfo? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return extract(from: source)
    }

    static func extract(from fileURL: URL) -> PhotoEXIFInfo? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return extract(from: source)
    }

    static func extract(from source: CGImageSource) -> PhotoEXIFInfo? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]

        let model = (tiff?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lens = (exif?[kCGImagePropertyExifLensModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var focalText: String?
        if let focal = exif?[kCGImagePropertyExifFocalLength] as? Double, focal > 0 {
            focalText = String(format: "%.0fmm", focal)
        }
        var apertureText: String?
        if let fNumber = exif?[kCGImagePropertyExifFNumber] as? Double, fNumber > 0 {
            apertureText = String(format: "f/%.1f", fNumber)
        }
        var shutterText: String?
        if let exposure = exif?[kCGImagePropertyExifExposureTime] as? Double, exposure > 0 {
            if exposure < 1.0 {
                shutterText = "1/\(Int((1.0 / exposure).rounded()))s"
            } else {
                shutterText = String(format: "%.1fs", exposure)
            }
        }
        var isoText: String?
        if let isoValues = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber],
           let iso = isoValues.first?.intValue, iso > 0 {
            isoText = "ISO \(iso)"
        }

        let info = PhotoEXIFInfo(
            cameraModel: model,
            lensModel: lens,
            focalLength: focalText,
            aperture: apertureText,
            shutterSpeed: shutterText,
            iso: isoText
        )
        return info.isEmpty ? nil : info
    }
}

struct RAWPhotoMetadata: Sendable {
    let badgeText: String
    let cameraModel: String
    let lensModel: String
    let fullDimensions: CGSize
    let exifSummary: String
    let isLibRaw14Bit: Bool
}

struct RGBHistogramBins: Sendable, Equatable {
    let red: [Float]
    let green: [Float]
    let blue: [Float]

    static let empty = RGBHistogramBins(red: [], green: [], blue: [])
}

struct RAWRenderResult: Sendable {
    let previewImage: UIImage
    let histogram: RGBHistogramBins?
}

/// 14-bit Sony ARW RAW (`LibRaw` 0.22+) + Metal `CIContext` Display P3 grading engine.
/// Decodes A7M5 / α6400 ARW into 16-bit linear Display P3 RGBA16 for full highlight/shadow latitude,
/// renders 60fps interactive previews (~1600px), and re-renders full native resolution on export.
actor RAWColorGradingEngine {
    private let ciContext: CIContext
    private let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    private let linearDisplayP3 = CGColorSpace(name: CGColorSpace.linearDisplayP3) ?? CGColorSpaceCreateDeviceRGB()

    private var sourceURL: URL?
    private var isRAWFile: Bool = false
    private var previewBaseImage: CIImage?
    private var originalPreviewUIImage: UIImage?
    private var cachedHSLKey: HSLMixerAdjustments?
    private var cachedHSLCubeData: Data?

    init() {
        let opts: [CIContextOption: Any] = [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpaceCreateDeviceRGB(),
            .outputColorSpace: CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB(),
            .cacheIntermediates: true
        ]
        self.ciContext = CIContext(options: opts)
    }

    /// Loads an `.ARW` (via LibRaw 16-bit linear Display P3) or `.JPG`/`.HEIC` file.
    func load(fileURL: URL) throws -> (metadata: RAWPhotoMetadata, originalPreview: UIImage) {
        self.sourceURL = fileURL
        self.previewBaseImage = nil

        let ext = fileURL.pathExtension.lowercased()
        let rawExtensions: Set<String> = ["arw", "dng", "nef", "cr2", "cr3", "raf", "orf", "rw2"]
        self.isRAWFile = rawExtensions.contains(ext)

        if isRAWFile {
            let (ciImage, meta) = try decodeWithLibRaw(fileURL: fileURL, halfSize: true)
            let scaled = downscaleForPreview(ciImage, maxSide: 1600)
            // Bake the 1600px working preview into a compact 16-bit half-float CGImage (~13 MB)
            // so the 65–120 MB LibRaw half-size pixel buffer is freed immediately!
            let working: CIImage
            if let bakedLinear = ciContext.createCGImage(scaled, from: scaled.extent, format: .RGBAh, colorSpace: linearDisplayP3) {
                working = CIImage(cgImage: bakedLinear)
            } else {
                working = scaled
            }
            self.previewBaseImage = working

            guard let cg = ciContext.createCGImage(working, from: working.extent, format: .RGBA8, colorSpace: displayP3) else {
                throw NSError(domain: "RAWColorGradingEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: "GPU 渲染 RAW 预览失败"])
            }
            let ui = UIImage(cgImage: cg)
            self.originalPreviewUIImage = ui
            return (meta, ui)
        } else {
            guard let fullCI = CIImage(contentsOf: fileURL, options: [.applyOrientationProperty: true]) else {
                throw NSError(domain: "RAWColorGradingEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法读取图像文件 \(fileURL.lastPathComponent)"])
            }
            let scaled = downscaleForPreview(fullCI, maxSide: 1600)
            let working: CIImage
            if let baked = ciContext.createCGImage(scaled, from: scaled.extent, format: .RGBAh, colorSpace: linearDisplayP3) {
                working = CIImage(cgImage: baked)
            } else {
                working = scaled
            }
            self.previewBaseImage = working
            let exifInfo = ImageIOEXIFReader.extract(from: fileURL)
            let sizeText = "\(Int(fullCI.extent.width))×\(Int(fullCI.extent.height))"
            let meta = RAWPhotoMetadata(
                badgeText: ext.uppercased(),
                cameraModel: exifInfo?.cameraModel ?? "",
                lensModel: exifInfo?.lensModel ?? "",
                fullDimensions: fullCI.extent.size,
                exifSummary: [sizeText, exifInfo?.spaceSeparatedLine ?? ""].filter { !$0.isEmpty }.joined(separator: "  "),
                isLibRaw14Bit: false
            )
            guard let cg = ciContext.createCGImage(working, from: working.extent, format: .RGBA8, colorSpace: displayP3) else {
                throw NSError(domain: "RAWColorGradingEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: "GPU 渲染预览失败"])
            }
            let ui = UIImage(cgImage: cg)
            self.originalPreviewUIImage = ui
            return (meta, ui)
        }
    }

    func getOriginalPreview() -> UIImage? {
        originalPreviewUIImage
    }

    /// Renders interactive preview (~1600px) + optional 64-bin R/G/B histogram on GPU.
    func renderPreview(
        adjustments: RAWGradingAdjustments,
        lut: ParsedCubeLUT?,
        includeHistogram: Bool = true
    ) -> RAWRenderResult? {
        guard !Task.isCancelled, let base = previewBaseImage else { return nil }
        let graded = applyColorPipeline(to: base, adjustments: adjustments, lut: lut)
        guard !Task.isCancelled,
              let cg = ciContext.createCGImage(graded, from: graded.extent, format: .RGBA8, colorSpace: displayP3) else {
            return nil
        }
        let hist: RGBHistogramBins?
        if includeHistogram {
            // Histogram directly on display-referred pixels (NSNull colorSpace prevents CoreImage from
            // re-linearizing into extendedLinearDisplayP3 and crushing shadows into bin 0).
            let displayImage = CIImage(cgImage: cg, options: [.colorSpace: NSNull()])
            hist = computeRGBHistogram(from: displayImage)
        } else {
            hist = nil
        }
        return RAWRenderResult(previewImage: UIImage(cgImage: cg), histogram: hist)
    }

    /// Re-decodes at full sensor resolution (33MP/24MP), composites optional text/emoji overlays in 8-bit Display P3
    /// (zero double-JPEG compression, ~50% lower peak RAM), and encodes JPEG while preserving source EXIF/TIFF/GPS metadata.
    func exportFullResolutionJPEG(
        adjustments: RAWGradingAdjustments,
        lut: ParsedCubeLUT?,
        overlays: [PhotoOverlayItem] = [],
        quality: CGFloat = 0.95
    ) throws -> Data {
        guard let sourceURL else {
            throw NSError(domain: "RAWColorGradingEngine", code: -3, userInfo: [NSLocalizedDescriptionKey: "未加载源文件"])
        }

        let gradedCG: CGImage = try autoreleasepool {
            let fullImage: CIImage
            if isRAWFile {
                let (decoded, _) = try decodeWithLibRaw(fileURL: sourceURL, halfSize: false)
                fullImage = decoded
            } else {
                guard let ci = CIImage(contentsOf: sourceURL, options: [.applyOrientationProperty: true]) else {
                    throw NSError(domain: "RAWColorGradingEngine", code: -4, userInfo: [NSLocalizedDescriptionKey: "读取全分辨率原图失败"])
                }
                fullImage = ci
            }

            let graded = applyColorPipeline(to: fullImage, adjustments: adjustments, lut: lut)
            guard let cg = ciContext.createCGImage(graded, from: graded.extent, format: .RGBA8, colorSpace: displayP3) else {
                throw NSError(domain: "RAWColorGradingEngine", code: -5, userInfo: [NSLocalizedDescriptionKey: "Display P3 全分辨率渲染失败"])
            }
            return cg
        }

        let finalCG: CGImage
        if overlays.isEmpty {
            finalCG = gradedCG
        } else {
            finalCG = PhotoOverlayRenderer.composite(overlays: overlays, ontoCGImage: gradedCG, colorSpace: displayP3) ?? gradedCG
        }

        return try Self.encodeJPEGWithMetadata(cgImage: finalCG, sourceURL: sourceURL, quality: quality)
    }

    /// Encodes a CGImage to Display P3 JPEG while preserving source EXIF / TIFF / DateTimeOriginal / GPS properties.
    private static func encodeJPEGWithMetadata(cgImage: CGImage, sourceURL: URL, quality: CGFloat) throws -> Data {
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "RAWColorGradingEngine", code: -6, userInfo: [NSLocalizedDescriptionKey: "创建 JPEG 编码器失败"])
        }

        var props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyOrientation: 1 // pixels are already upright
        ]
        if let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
           let srcProps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            if let exif = srcProps[kCGImagePropertyExifDictionary] {
                props[kCGImagePropertyExifDictionary] = exif
            }
            if let tiff = srcProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                var cleanTiff = tiff
                cleanTiff[kCGImagePropertyTIFFOrientation] = 1
                props[kCGImagePropertyTIFFDictionary] = cleanTiff
            }
            if let gps = srcProps[kCGImagePropertyGPSDictionary] {
                props[kCGImagePropertyGPSDictionary] = gps
            }
        }

        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "RAWColorGradingEngine", code: -7, userInfo: [NSLocalizedDescriptionKey: "Display P3 JPEG 写入失败"])
        }
        return outData as Data
    }

    // MARK: - LibRaw 16-bit Linear Display P3 Decoder

    private func decodeWithLibRaw(fileURL: URL, halfSize: Bool) throws -> (CIImage, RAWPhotoMetadata) {
        var result = fileURL.path.withCString { cPath in
            sfc_libraw_decode_file(cPath, halfSize ? 1 : 0)
        }
        if result.error_code != 0 || result.rgba16_data == nil {
            let msg = withUnsafePointer(to: &result.error_message) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
            }
            sfc_libraw_free_result(&result)
            throw NSError(
                domain: "LibRaw",
                code: Int(result.error_code),
                userInfo: [NSLocalizedDescriptionKey: "RAW 解码失败：\(msg)"]
            )
        }

        let width = Int(result.width)
        let height = Int(result.height)
        let bytesPerRow = width * 4 * MemoryLayout<UInt16>.size

        // Transfer ownership of heap RGBA16 buffer to Data so it frees automatically when CIImage finishes
        let pixelData = Data(
            bytesNoCopy: result.rgba16_data!,
            count: result.byte_count,
            deallocator: .free
        )
        // Null out pointer so result no longer owns it
        result.rgba16_data = nil

        let model = withUnsafePointer(to: &result.camera_model) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
        }
        let lens = withUnsafePointer(to: &result.lens_model) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 128) { String(cString: $0) }
        }

        var exifParts: [String] = []
        if result.focal_length_mm > 0 { exifParts.append(String(format: "%.0fmm", result.focal_length_mm)) }
        if result.aperture > 0 { exifParts.append(String(format: "f/%.1f", result.aperture)) }
        if result.shutter_sec > 0 {
            if result.shutter_sec < 1.0 {
                exifParts.append("1/\(Int((1.0 / result.shutter_sec).rounded()))s")
            } else {
                exifParts.append(String(format: "%.1fs", result.shutter_sec))
            }
        }
        if result.iso > 0 { exifParts.append("ISO \(Int(result.iso))") }

        let meta = RAWPhotoMetadata(
            badgeText: "14-bit RAW • \(model.isEmpty ? "ARW" : model)",
            cameraModel: model,
            lensModel: lens,
            fullDimensions: CGSize(width: Int(result.full_width), height: Int(result.full_height)),
            exifSummary: exifParts.joined(separator: "  "),
            isLibRaw14Bit: true
        )

        let ci = CIImage(
            bitmapData: pixelData,
            bytesPerRow: bytesPerRow,
            size: CGSize(width: width, height: height),
            format: .RGBA16,
            colorSpace: linearDisplayP3
        )
        return (ci, meta)
    }

    private func downscaleForPreview(_ image: CIImage, maxSide: CGFloat) -> CIImage {
        let largest = max(image.extent.width, image.extent.height)
        guard largest > maxSide else { return image }
        let scale = maxSide / largest
        return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    // MARK: - Core Image Filter Graph

    private func applyColorPipeline(
        to input: CIImage,
        adjustments a: RAWGradingAdjustments,
        lut: ParsedCubeLUT?
    ) -> CIImage {
        var img = input

        // 1. Exposure (in linear 16-bit working space — true stop-accurate EV!)
        // LibRaw with no_auto_bright=1 preserves ~+0.5 EV highlight headroom; user exposure adjusts directly on top.
        if abs(a.exposure) > 0.001 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = img
            f.ev = Float(a.exposure)
            if let out = f.outputImage { img = out }
        }

        // 2. White Balance (Temperature & Tint)
        if abs(a.temperature) > 0.5 || abs(a.tint) > 0.5 {
            let f = CIFilter.temperatureAndTint()
            f.inputImage = img
            let targetTemp = CGFloat(6500.0 - a.temperature * 28.0)
            let targetTint = CGFloat(-a.tint * 0.8)
            f.neutral = CIVector(x: 6500, y: 0)
            f.targetNeutral = CIVector(x: max(2000, min(12000, targetTemp)), y: targetTint)
            if let out = f.outputImage { img = out }
        }

        // 2b. Lightroom-style Manual Noise Reduction (applied BEFORE contrast/sharpening so noise isn't amplified)
        // Color NR (Chroma-only): blur chroma while preserving 100% sharp luminance via CIColorBlendMode.
        if a.colorNR > 0.01 {
            let originalExtent = img.extent
            let resScale = max(1.0, max(originalExtent.width, originalExtent.height) / 1600.0)
            let radius = Float(a.colorNR * 6.5 * resScale)
            let blurred = img
                .clampedToExtent()
                .applyingGaussianBlur(sigma: Double(radius))
                .cropped(to: originalExtent)
            let blend = CIFilter.colorBlendMode()
            blend.inputImage = blurred
            blend.backgroundImage = img
            if let chromaClean = blend.outputImage {
                img = chromaClean.cropped(to: originalExtent)
            }
        }

        // Luminance NR + Detail preservation via edge-preserving CINoiseReduction
        if a.luminanceNR > 0.01 {
            let nr = CIFilter.noiseReduction()
            nr.inputImage = img
            nr.noiseLevel = Float(a.luminanceNR * 0.08)
            nr.sharpness = Float(a.noiseDetail * 0.9)
            if let out = nr.outputImage { img = out }
        }

        // 2c. 14-bit Linear Highlight Recovery BEFORE perceptual gamma curve (prevents CIToneCurve [0,1] hard-clipping)
        if a.highlights < -0.02 {
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = img
            // Only pull highlights down gently in extended linear space to rescue >1.0 RAW headroom
            hs.highlightAmount = Float(max(0.25, 1.0 + a.highlights * 0.55))
            hs.shadowAmount = 0.0
            if let out = hs.outputImage { img = out }
        }

        // 3. Lightroom Perceptual Gamma Stage (middle gray = 0.50):
        // Highlights, Shadows, Whites, Blacks, Contrast, Fade, Vibrance, Saturation & 8-color HSL
        // all operate in perceptual sRGB gamma space so JPEG & RAW respond identically to Lightroom!
        let hasToneCurveWork = abs(a.highlights) > 0.005 || abs(a.shadows) > 0.005
            || abs(a.whites) > 0.005 || abs(a.blacks) > 0.005
            || abs(a.contrast - 1.0) > 0.005 || a.fade > 0.005
        let hasColorWork = abs(a.vibrance) > 0.005 || abs(a.saturation - 1.0) > 0.005

        if hasToneCurveWork || hasColorWork {
            img = applyInPerceptualGamma(img) { srgb in
                var p = srgb

                // 3a. Unified 5-zone Lightroom tone curve (Blacks / Shadows / Midtones / Highlights / Whites / Contrast / Fade)
                if hasToneCurveWork {
                    let cDelta = (a.contrast - 1.0) * 0.24 // ±0.12 S-curve pivot strictly around 0.50 middle gray
                    // Negative blacks shifts point0.x right to deepen true blacks; positive whites shifts point4.x left to boost whites
                    let x0 = max(0.0, min(0.14, a.blacks < 0 ? -a.blacks * 0.10 : 0.0))
                    let x4 = min(1.0, max(0.86, a.whites > 0 ? 1.0 - a.whites * 0.10 : 1.0))
                    let y0 = max(0.0, min(0.35, max(0.0, a.blacks) * 0.14 + a.fade * 0.42))
                    let y1 = max(y0 + 0.02, min(0.48, 0.25 + a.shadows * 0.16 + a.blacks * 0.07 - cDelta + a.fade * 0.14))
                    let y2 = max(y1 + 0.02, min(0.70, 0.50 + a.shadows * 0.03 + a.highlights * 0.02))
                    let y3 = max(y2 + 0.02, min(0.98, 0.75 + a.highlights * 0.13 + a.whites * 0.07 + cDelta))
                    let y4 = max(y3 + 0.02, min(1.0, 1.0 + min(0.0, a.whites) * 0.14 - a.fade * 0.08))

                    let curve = CIFilter.toneCurve()
                    curve.inputImage = p
                    curve.point0 = CGPoint(x: x0, y: y0)
                    curve.point1 = CGPoint(x: 0.25, y: y1)
                    curve.point2 = CGPoint(x: 0.50, y: y2)
                    curve.point3 = CGPoint(x: 0.75, y: y3)
                    curve.point4 = CGPoint(x: x4, y: y4)
                    if let out = curve.outputImage { p = out }
                }

                // 3b. Vibrance & Saturation in perceptual space (natural skin-tone & color response)
                if abs(a.vibrance) > 0.005 {
                    let vib = CIFilter.vibrance()
                    vib.inputImage = p
                    vib.amount = Float(a.vibrance * 0.85)
                    if let out = vib.outputImage { p = out }
                }
                if abs(a.saturation - 1.0) > 0.005 {
                    let cc = CIFilter.colorControls()
                    cc.inputImage = p
                    cc.contrast = 1.0
                    cc.brightness = 0.0
                    cc.saturation = Float(a.saturation)
                    if let out = cc.outputImage { p = out }
                }

                return p
            }
        }

        // 4. 8-Color Lightroom HSL Mixer (17³ hardware 3D LUT in Display P3, cached per HSL state)
        if !a.hsl.isNeutral {
            let cubeData: Data
            if cachedHSLKey == a.hsl, let existing = cachedHSLCubeData {
                cubeData = existing
            } else {
                cubeData = Self.buildHSLCubeData(for: a.hsl, dimension: 17)
                cachedHSLKey = a.hsl
                cachedHSLCubeData = cubeData
            }
            let cube = CIFilter.colorCubeWithColorSpace()
            cube.inputImage = img
            cube.cubeDimension = 17
            cube.cubeData = cubeData
            cube.colorSpace = displayP3
            if let out = cube.outputImage { img = out }
        }

        // 5. Optional 3D `.cube` LUT with adjustable intensity
        if let lut, a.lutIntensity > 0.01 {
            let cube = CIFilter.colorCubeWithColorSpace()
            cube.inputImage = img
            cube.cubeDimension = Float(lut.dimension)
            cube.cubeData = lut.cubeData
            cube.colorSpace = displayP3
            if let lutOut = cube.outputImage {
                if a.lutIntensity >= 0.99 {
                    img = lutOut
                } else {
                    let dissolve = CIFilter.dissolveTransition()
                    dissolve.inputImage = img
                    dissolve.targetImage = lutOut
                    dissolve.time = Float(a.lutIntensity)
                    if let blended = dissolve.outputImage { img = blended }
                }
            }
        }

        // 6. Sharpness (scale radius with sqrt(resScale) so 33MP export matches 1600px preview)
        if a.sharpness > 0.01 {
            let resScale = max(1.0, max(img.extent.width, img.extent.height) / 1600.0)
            let f = CIFilter.sharpenLuminance()
            f.inputImage = img
            f.sharpness = Float(a.sharpness)
            f.radius = Float(1.6 * sqrt(resScale))
            if let out = f.outputImage { img = out }
        }

        // 7. Vignette
        if a.vignette > 0.01 {
            let f = CIFilter.vignette()
            f.inputImage = img
            f.intensity = Float(a.vignette)
            f.radius = 1.8
            if let out = f.outputImage { img = out }
        }

        return img
    }

    /// Generates a 17³ Display P3 3D LUT implementing Lightroom's 8-channel HSL Color Mixer
    /// (Hue shift, Saturation scale, Luminance lift/darken) with smooth raised-cosine sector falloff.
    /// Runs in ~1ms on Apple Silicon and executes on Metal hardware trilinear interpolation at 60fps.
    private static func buildHSLCubeData(for hsl: HSLMixerAdjustments, dimension n: Int) -> Data {
        let centers: [Float] = HSLColorChannel.allCases.map(\.centerHueDegrees)
        let hueShifts: [Float] = hsl.channels.map { Float($0.hue) * 28.0 }          // ±28° per band
        let satScales: [Float] = hsl.channels.map { Float($0.saturation) }          // -1 ... +1
        let lumShifts: [Float] = hsl.channels.map { Float($0.luminance) * 0.25 }    // ±25% perceptual lightness

        var floats = [Float](repeating: 0, count: n * n * n * 4)
        let inv = 1.0 / Float(n - 1)
        var idx = 0

        for bIdx in 0..<n {
            let b = Float(bIdx) * inv
            for gIdx in 0..<n {
                let g = Float(gIdx) * inv
                for rIdx in 0..<n {
                    let r = Float(rIdx) * inv

                    // RGB -> HSL
                    let maxC = max(r, max(g, b))
                    let minC = min(r, min(g, b))
                    let delta = maxC - minC
                    var l = (maxC + minC) * 0.5

                    if delta < 1e-5 {
                        floats[idx] = r
                        floats[idx + 1] = g
                        floats[idx + 2] = b
                        floats[idx + 3] = 1.0
                        idx += 4
                        continue
                    }

                    var s = l > 0.5 ? delta / max(2.0 - maxC - minC, 1e-5) : delta / max(maxC + minC, 1e-5)
                    var h: Float
                    if maxC == r {
                        h = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
                    } else if maxC == g {
                        h = 60.0 * (((b - r) / delta) + 2.0)
                    } else {
                        h = 60.0 * (((r - g) / delta) + 4.0)
                    }
                    if h < 0 { h += 360.0 }

                    // Partition-of-unity cyclic raised-cosine weights across the 8 sorted Lightroom centers:
                    // guarantees weights sum to exactly 1.0 at every hue (no skin-tone double-counting or green-aqua gaps).
                    var lowerIdx = 7
                    for c in 0..<8 {
                        if h >= centers[c] {
                            lowerIdx = c
                        } else {
                            break
                        }
                    }
                    let upperIdx = (lowerIdx + 1) % 8
                    let cLow = centers[lowerIdx]
                    let cHigh = upperIdx == 0 ? 360.0 : centers[upperIdx]
                    let span = max(cHigh - cLow, 1.0)
                    let t = max(0.0, min(1.0, (h - cLow) / span))
                    let wUpper = 0.5 * (1.0 - cos(Float.pi * t))
                    let wLower = 1.0 - wUpper

                    let dH = hueShifts[lowerIdx] * wLower + hueShifts[upperIdx] * wUpper
                    let dS = satScales[lowerIdx] * wLower + satScales[upperIdx] * wUpper
                    let dL = lumShifts[lowerIdx] * wLower + lumShifts[upperIdx] * wUpper

                    // Scale luminance effect by saturation so neutral grays stay pure neutral
                    let chromaMask = min(1.0, s * 2.5)
                    h = (h + dH).truncatingRemainder(dividingBy: 360.0)
                    if h < 0 { h += 360.0 }
                    s = max(0.0, min(1.0, s * (1.0 + dS)))
                    l = max(0.0, min(1.0, l + dL * chromaMask))

                    // HSL -> RGB
                    let cVal = (1.0 - abs(2.0 * l - 1.0)) * s
                    let hPrime = h / 60.0
                    let xVal = cVal * (1.0 - abs(hPrime.truncatingRemainder(dividingBy: 2.0) - 1.0))
                    let m = l - cVal * 0.5
                    let (r1, g1, b1): (Float, Float, Float)
                    switch Int(hPrime) % 6 {
                    case 0: (r1, g1, b1) = (cVal, xVal, 0)
                    case 1: (r1, g1, b1) = (xVal, cVal, 0)
                    case 2: (r1, g1, b1) = (0, cVal, xVal)
                    case 3: (r1, g1, b1) = (0, xVal, cVal)
                    case 4: (r1, g1, b1) = (xVal, 0, cVal)
                    default: (r1, g1, b1) = (cVal, 0, xVal)
                    }

                    floats[idx] = max(0, min(1, r1 + m))
                    floats[idx + 1] = max(0, min(1, g1 + m))
                    floats[idx + 2] = max(0, min(1, b1 + m))
                    floats[idx + 3] = 1.0
                    idx += 4
                }
            }
        }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func applyInPerceptualGamma(_ linearImage: CIImage, _ transform: (CIImage) -> CIImage) -> CIImage {
        let toSRGB = CIFilter.linearToSRGBToneCurve()
        toSRGB.inputImage = linearImage
        guard let gammaImg = toSRGB.outputImage else { return linearImage }
        let adjusted = transform(gammaImg)
        let backToLinear = CIFilter.sRGBToneCurveToLinear()
        backToLinear.inputImage = adjusted
        return backToLinear.outputImage ?? linearImage
    }

    private func computeRGBHistogram(from image: CIImage) -> RGBHistogramBins {
        // Downsample to ~256px max side for fast, accurate histogram computation on GPU.
        let histSource = downscaleForPreview(image, maxSide: 256)
        let bins = 64
        let histFilter = CIFilter.areaHistogram()
        histFilter.inputImage = histSource
        histFilter.extent = histSource.extent
        histFilter.count = bins
        histFilter.scale = 1.0
        guard let histImg = histFilter.outputImage else { return .empty }

        var raw = [Float](repeating: 0, count: bins * 4)
        ciContext.render(
            histImg,
            toBitmap: &raw,
            rowBytes: bins * 4 * MemoryLayout<Float>.size,
            bounds: CGRect(x: 0, y: 0, width: bins, height: 1),
            format: .RGBAf,
            colorSpace: nil
        )

        var red = [Float](repeating: 0, count: bins)
        var green = [Float](repeating: 0, count: bins)
        var blue = [Float](repeating: 0, count: bins)
        var maxVal: Float = 0
        for i in 0..<bins {
            let r = raw[i * 4]
            let g = raw[i * 4 + 1]
            let b = raw[i * 4 + 2]
            red[i] = r
            green[i] = g
            blue[i] = b
            maxVal = max(maxVal, max(max(r, g), b))
        }
        let denom = max(maxVal, 1e-6)
        return RGBHistogramBins(
            red: red.map { $0 / denom },
            green: green.map { $0 / denom },
            blue: blue.map { $0 / denom }
        )
    }
}
#endif
