#if canImport(UIKit) && canImport(CoreGraphics) && canImport(Accelerate)
import Foundation
import UIKit
import CoreGraphics
import ImageIO
import Accelerate

/// Decoded LiveView frame handed off from the background decoder task to `LiveViewController`.
/// When Metal is active, `bgrxData` is already rasterized off-main into native BGRX8888 so
/// `@MainActor` only uploads via `MTLTexture.replace(region:)` (zero main-thread JPEG decode!).
struct LiveViewAnalysis: Sendable {
    let bgrxData: Data?
    let fallbackCGImage: CGImage?
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let effectiveQuarterTurns: Int // 0=0°, 1=90° CW, 2=180°, 3=270° CW
    let histogramBins: [Float]? // 64 normalized luminance bins (0...1), nil when skipped
    let sharpnessScore: Float?  // 0...100 focus-region edge sharpness score

    var frameSize: CGSize {
        CGSize(width: width, height: height)
    }
}

/// Single-owner off-main-thread LiveView frame decoder & multi-rate decimated histogram analyzer:
/// - Rasterizes full JPEG into BGRX8888 off the main thread (never lazy-decodes on `@MainActor`)
/// - Computes luminance histogram at ~6–8 Hz on a 256px libjpeg DCT-subsampled thumbnail (~0.2ms)
/// - Reuses small 256px pixel/luma buffers across frames
/// - Focus peaking, zebra stripes, and 3D `.cube` LUT run on the GPU in `LiveViewMetalRenderer`.
final class LiveViewProcessor {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private var thumbRGBA: [UInt8] = []
    private var thumbLuma: [UInt8] = []
    private var lastThumbW: Int = 0
    private var lastThumbH: Int = 0
    private var frameCounter: UInt64 = 0

    func process(
        jpegData: Data,
        enableHistogram: Bool,
        targetFPS: Int = 30,
        outputBGRXForMetal: Bool = true,
        enableSharpnessMeter: Bool = false,
        focusROI: CGPoint = CGPoint(x: 0.5, y: 0.5),
        extraQuarterTurns: Int = 0
    ) -> LiveViewAnalysis? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, sourceOpts as CFDictionary) else {
            return nil
        }

        let imageOpts: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, imageOpts as CFDictionary) else {
            return nil
        }

        let srcWidth = cgImage.width
        let srcHeight = cgImage.height
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        // Respect EXIF Orientation if the camera tags vertical LiveView frames, plus any manual 90° rotation.
        var exifTurns = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let orientRaw = props[kCGImagePropertyOrientation] as? UInt32 {
            switch orientRaw {
            case 6: exifTurns = 1 // 90° CW
            case 3: exifTurns = 2 // 180°
            case 8: exifTurns = 3 // 270° CW (90° CCW)
            default: exifTurns = 0
            }
        }
        let totalTurns = ((exifTurns + extraQuarterTurns) % 4 + 4) % 4
        let width = (totalTurns == 1 || totalTurns == 3) ? srcHeight : srcWidth
        let height = (totalTurns == 1 || totalTurns == 3) ? srcWidth : srcHeight

        frameCounter &+= 1

        var bgrxData: Data?
        var rotatedFallback: CGImage? = outputBGRXForMetal ? nil : cgImage
        let bytesPerRow = width * 4
        if outputBGRXForMetal || totalTurns != 0 {
            var data = Data(count: height * bytesPerRow)
            var renderedCG: CGImage?
            let ok: Bool = data.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return false }
                let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                guard let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: Self.sRGBColorSpace,
                    bitmapInfo: bitmapInfo
                ) else {
                    return false
                }
                switch totalTurns {
                case 1: // 90° CW
                    ctx.translateBy(x: 0, y: CGFloat(height))
                    ctx.rotate(by: -.pi / 2)
                case 2: // 180°
                    ctx.translateBy(x: CGFloat(width), y: CGFloat(height))
                    ctx.rotate(by: .pi)
                case 3: // 270° CW (90° CCW)
                    ctx.translateBy(x: CGFloat(width), y: 0)
                    ctx.rotate(by: .pi / 2)
                default:
                    break
                }
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: srcWidth, height: srcHeight))
                if !outputBGRXForMetal {
                    renderedCG = ctx.makeImage()
                }
                return true
            }
            guard ok else { return nil }
            if outputBGRXForMetal {
                bgrxData = data
            } else if let renderedCG {
                rotatedFallback = renderedCG
            }
        }

        var histOut: [Float]? = nil
        var sharpnessOut: Float? = nil
        let stride: UInt64 = targetFPS > 20 ? 4 : (targetFPS > 12 ? 2 : 1)
        let shouldRunHist = enableHistogram && (frameCounter == 1 || (frameCounter % stride == 0))
        if shouldRunHist || enableSharpnessMeter {
            let metrics = computeDecimatedMetrics(
                from: source,
                computeHistogram: shouldRunHist,
                computeSharpness: enableSharpnessMeter,
                focusROI: focusROI
            )
            histOut = metrics.histogram
            sharpnessOut = metrics.sharpness
        }

        return LiveViewAnalysis(
            bgrxData: bgrxData,
            fallbackCGImage: rotatedFallback,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            effectiveQuarterTurns: totalTurns,
            histogramBins: histOut,
            sharpnessScore: sharpnessOut
        )
    }

    private func computeDecimatedMetrics(
        from source: CGImageSource,
        computeHistogram: Bool,
        computeSharpness: Bool,
        focusROI: CGPoint
    ) -> (histogram: [Float]?, sharpness: Float?) {
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 256
        ]
        guard let thumbCG = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return (nil, nil)
        }

        let width = thumbCG.width
        let height = thumbCG.height
        guard width > 2, height > 2 else { return (nil, nil) }

        let bytesPerRow = width * 4
        let rgbaCount = height * bytesPerRow
        let pixelCount = width * height
        if width != lastThumbW || height != lastThumbH || thumbRGBA.count != rgbaCount {
            thumbRGBA = [UInt8](repeating: 0, count: rgbaCount)
            thumbLuma = [UInt8](repeating: 0, count: pixelCount)
            lastThumbW = width
            lastThumbH = height
        }

        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        var histResult: [Float]?
        var sharpnessResult: Float?
        thumbRGBA.withUnsafeMutableBufferPointer { rgbaPtr in
            guard let rgbaBase = rgbaPtr.baseAddress,
                  let ctx = CGContext(
                    data: rgbaBase,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: Self.sRGBColorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return
            }

            ctx.draw(thumbCG, in: CGRect(x: 0, y: 0, width: width, height: height))

            thumbLuma.withUnsafeMutableBufferPointer { lumaPtr in
                guard let lumaBase = lumaPtr.baseAddress else { return }

                var srcBuf = vImage_Buffer(
                    data: rgbaBase,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: bytesPerRow
                )
                var lumaBuf = vImage_Buffer(
                    data: lumaBase,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width
                )
                // BGRX channel order: [B, G, R, X] -> luma = 0.114*B + 0.587*G + 0.299*R
                var matrix: [Int16] = [29, 150, 77, 0]
                vImageMatrixMultiply_ARGB8888ToPlanar8(
                    &srcBuf,
                    &lumaBuf,
                    &matrix,
                    256,
                    nil,
                    0,
                    vImage_Flags(kvImageNoFlags)
                )

                if computeHistogram {
                    var rawHist = [vImagePixelCount](repeating: 0, count: 256)
                    vImageHistogramCalculation_Planar8(&lumaBuf, &rawHist, vImage_Flags(kvImageNoFlags))

                    var bins = [Float](repeating: 0, count: 64)
                    var maxVal: Float = 1
                    for i in 0..<64 {
                        let sum = Float(rawHist[i * 4] + rawHist[i * 4 + 1] + rawHist[i * 4 + 2] + rawHist[i * 4 + 3])
                        bins[i] = sum
                        if sum > maxVal { maxVal = sum }
                    }
                    let inv = 1.0 / maxVal
                    for i in 0..<64 { bins[i] *= inv }
                    histResult = bins
                }

                if computeSharpness {
                    let roiHalfW = max(8, Int(Double(width) * 0.14))
                    let roiHalfH = max(8, Int(Double(height) * 0.14))
                    let cx = max(roiHalfW + 1, min(width - roiHalfW - 2, Int(Double(width) * Double(focusROI.x))))
                    let cy = max(roiHalfH + 1, min(height - roiHalfH - 2, Int(Double(height) * Double(focusROI.y))))
                    let x0 = max(1, cx - roiHalfW)
                    let x1 = min(width - 2, cx + roiHalfW)
                    let y0 = max(1, cy - roiHalfH)
                    let y1 = min(height - 2, cy + roiHalfH)
                    var sumGrad: Double = 0
                    var count = 0
                    for y in y0..<y1 {
                        let row = y * width
                        for x in x0..<x1 {
                            let gx = Double(Int(lumaBase[row + x + 1]) - Int(lumaBase[row + x - 1]))
                            let gy = Double(Int(lumaBase[row + width + x]) - Int(lumaBase[row - width + x]))
                            sumGrad += abs(gx) + abs(gy)
                            count += 1
                        }
                    }
                    if count > 0 {
                        let meanGrad = sumGrad / Double(count)
                        sharpnessResult = Float(min(100.0, max(0.0, (meanGrad / 36.0) * 100.0)))
                    }
                }
            }
        }
        return (histResult, sharpnessResult)
    }
}
#endif
