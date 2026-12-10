#if os(iOS) && canImport(UIKit) && canImport(CoreImage)
import Foundation
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import CLibRaw

/// Non-destructive color grading parameters for Sony ARW 14-bit RAW & JPEG photos.
struct RAWGradingAdjustments: Equatable, Sendable {
    var exposure: Double = 0.0        // -3.0 ... +3.0 EV
    var contrast: Double = 1.0        // 0.5 ... 1.5
    var highlights: Double = 0.0      // -1.0 ... +1.0 (Lightroom convention: negative recovers, positive lifts)
    var shadows: Double = 0.0         // -1.0 ... +1.0 (positive lifts dark shadows, negative deepens them)
    var temperature: Double = 0.0     // -100 ... +100 (cool <-> warm)
    var tint: Double = 0.0            // -100 ... +100 (green <-> magenta)
    var vibrance: Double = 0.0        // -1.0 ... +1.0
    var saturation: Double = 1.0      // 0.0 ... 2.0
    var sharpness: Double = 0.0       // 0.0 ... 1.5
    var vignette: Double = 0.0        // 0.0 ... 1.5
    var fade: Double = 0.0            // 0.0 ... 0.30 (lifted film blacks)
    var luminanceNR: Double = 0.0     // 0.0 ... 1.0 (Lightroom Luminance Noise Reduction)
    var noiseDetail: Double = 0.5     // 0.0 ... 1.0 (Lightroom Luminance Detail preservation)
    var colorNR: Double = 0.0         // 0.0 ... 1.0 (Lightroom Color / Chroma Noise Reduction)
    var lutIntensity: Double = 0.85   // 0.0 ... 1.0 when a .cube LUT is loaded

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
                sharpness: 0.25, vignette: 0.25, fade: 0.08
            )
        case .sonyIN:
            return RAWGradingAdjustments(
                exposure: 0.20, contrast: 0.92, highlights: -0.25, shadows: 0.30,
                temperature: -8, tint: 6, vibrance: -0.10, saturation: 0.82,
                sharpness: 0.10, vignette: 0.20, fade: 0.14
            )
        case .sonyVV:
            return RAWGradingAdjustments(
                exposure: 0.15, contrast: 1.14, highlights: -0.20, shadows: 0.12,
                temperature: 5, tint: 0, vibrance: 0.35, saturation: 1.15,
                sharpness: 0.35, vignette: 0.0, fade: 0.0
            )
        case .sonyPT:
            return RAWGradingAdjustments(
                exposure: 0.22, contrast: 0.96, highlights: -0.30, shadows: 0.25,
                temperature: 10, tint: 4, vibrance: 0.10, saturation: 0.96,
                sharpness: 0.10, vignette: 0.0, fade: 0.03
            )
        case .japaneseFresh:
            return RAWGradingAdjustments(
                exposure: 0.45, contrast: 0.88, highlights: -0.35, shadows: 0.35,
                temperature: -18, tint: -6, vibrance: 0.12, saturation: 0.90,
                sharpness: 0.15, vignette: 0.0, fade: 0.08
            )
        case .cinematic:
            return RAWGradingAdjustments(
                exposure: 0.0, contrast: 1.22, highlights: -0.35, shadows: 0.14,
                temperature: 18, tint: -8, vibrance: 0.18, saturation: 0.88,
                sharpness: 0.30, vignette: 0.45, fade: 0.06
            )
        case .mono:
            return RAWGradingAdjustments(
                exposure: 0.10, contrast: 1.25, highlights: -0.25, shadows: 0.15,
                temperature: 0, tint: 0, vibrance: 0.0, saturation: 0.0,
                sharpness: 0.35, vignette: 0.35, fade: 0.04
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
    let histogram: RGBHistogramBins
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
            let working = downscaleForPreview(ciImage, maxSide: 1600)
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
            let working = downscaleForPreview(fullCI, maxSide: 1600)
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

    /// Renders interactive preview (~1600px) + 64-bin R/G/B histogram on GPU.
    func renderPreview(adjustments: RAWGradingAdjustments, lut: ParsedCubeLUT?) -> RAWRenderResult? {
        guard let base = previewBaseImage else { return nil }
        let graded = applyColorPipeline(to: base, adjustments: adjustments, lut: lut)
        guard let cg = ciContext.createCGImage(graded, from: graded.extent, format: .RGBA8, colorSpace: displayP3) else {
            return nil
        }
        // Histogram directly on display-referred pixels (NSNull colorSpace prevents CoreImage from
        // re-linearizing into extendedLinearDisplayP3 and crushing shadows into bin 0).
        let displayImage = CIImage(cgImage: cg, options: [.colorSpace: NSNull()])
        let hist = computeRGBHistogram(from: displayImage)
        return RAWRenderResult(previewImage: UIImage(cgImage: cg), histogram: hist)
    }

    /// Re-decodes at full sensor resolution (33MP/24MP) and exports Display P3 JPEG Data.
    func exportFullResolutionJPEG(
        adjustments: RAWGradingAdjustments,
        lut: ParsedCubeLUT?,
        quality: CGFloat = 0.95
    ) throws -> Data {
        guard let sourceURL else {
            throw NSError(domain: "RAWColorGradingEngine", code: -3, userInfo: [NSLocalizedDescriptionKey: "未加载源文件"])
        }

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
        let options: [CIImageRepresentationOption: Any] = [
            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality
        ]
        guard let jpegData = ciContext.jpegRepresentation(of: graded, colorSpace: displayP3, options: options) else {
            throw NSError(domain: "RAWColorGradingEngine", code: -5, userInfo: [NSLocalizedDescriptionKey: "Display P3 JPEG 编码失败"])
        }
        return jpegData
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

        // 3. Highlight & Shadow Recovery (Lightroom convention: negative recovers, positive lifts)
        if abs(a.highlights) > 0.005 || abs(a.shadows) > 0.005 {
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = img
            // CIHighlightShadowAdjust can only compress highlights (1.0 = untouched, lower = darker).
            f.highlightAmount = Float(max(0.0, min(1.0, 1.0 + min(0.0, a.highlights) * 0.70)))
            f.shadowAmount = Float(max(-1.0, min(1.0, a.shadows * 0.90)))
            if let out = f.outputImage { img = out }
        }

        // 3b. highlightAmount cannot brighten, so positive highlights lift upper tones in perceptual sRGB gamma space.
        if a.highlights > 0.005 {
            let lift = CGFloat(a.highlights) * 0.09
            img = applyInPerceptualGamma(img) { srgb in
                let curve = CIFilter.toneCurve()
                curve.inputImage = srgb
                curve.point0 = CGPoint(x: 0.0, y: 0.0)
                curve.point1 = CGPoint(x: 0.25, y: 0.25)
                curve.point2 = CGPoint(x: 0.50, y: min(0.95, 0.50 + lift * 0.25))
                curve.point3 = CGPoint(x: 0.75, y: min(0.98, 0.75 + lift))
                curve.point4 = CGPoint(x: 1.0, y: 1.0)
                return curve.outputImage ?? srgb
            }
        }

        // 4. Contrast & Saturation
        if abs(a.contrast - 1.0) > 0.005 || abs(a.saturation - 1.0) > 0.005 {
            let f = CIFilter.colorControls()
            f.inputImage = img
            f.contrast = Float(a.contrast)
            f.saturation = Float(a.saturation)
            f.brightness = 0
            if let out = f.outputImage { img = out }
        }

        // 5. Vibrance
        if abs(a.vibrance) > 0.005 {
            let f = CIFilter.vibrance()
            f.inputImage = img
            f.amount = Float(a.vibrance)
            if let out = f.outputImage { img = out }
        }

        // 6. Optional 3D `.cube` LUT with adjustable intensity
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

        // 7. Film Fade (lifted blacks in perceptual sRGB gamma space so blacks lift smoothly instead of washing to 42% gray)
        if a.fade > 0.005 {
            img = applyInPerceptualGamma(img) { srgb in
                let f = CIFilter.toneCurve()
                f.inputImage = srgb
                f.point0 = CGPoint(x: 0.0, y: a.fade * 0.45)
                f.point1 = CGPoint(x: 0.25, y: 0.25 + a.fade * 0.16)
                f.point2 = CGPoint(x: 0.5, y: 0.5)
                f.point3 = CGPoint(x: 0.75, y: 0.75)
                f.point4 = CGPoint(x: 1.0, y: 1.0 - a.fade * 0.10)
                return f.outputImage ?? srgb
            }
        }

        // 8. Sharpness
        if a.sharpness > 0.01 {
            let f = CIFilter.sharpenLuminance()
            f.inputImage = img
            f.sharpness = Float(a.sharpness)
            f.radius = 1.6
            if let out = f.outputImage { img = out }
        }

        // 9. Vignette
        if a.vignette > 0.01 {
            let f = CIFilter.vignette()
            f.inputImage = img
            f.intensity = Float(a.vignette)
            f.radius = 1.8
            if let out = f.outputImage { img = out }
        }

        return img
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
