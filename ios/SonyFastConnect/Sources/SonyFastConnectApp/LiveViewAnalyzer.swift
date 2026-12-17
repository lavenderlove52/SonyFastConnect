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
    let histogramBins: [Float]? // 64 normalized luminance bins (0...1), nil when skipped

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
        outputBGRXForMetal: Bool = true
    ) -> LiveViewAnalysis? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, sourceOpts as CFDictionary) else {
            return nil
        }

        let imageOpts: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, imageOpts as CFDictionary) else {
            return nil
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        frameCounter &+= 1

        var bgrxData: Data?
        let bytesPerRow = width * 4
        if outputBGRXForMetal {
            var data = Data(count: height * bytesPerRow)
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
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard ok else { return nil }
            bgrxData = data
        }

        var histOut: [Float]? = nil
        if enableHistogram {
            // Sample histogram at ~6–8 Hz (every 4 frames at 30fps, every 2 at 15fps, every frame at <=10fps).
            let stride: UInt64 = targetFPS > 20 ? 4 : (targetFPS > 12 ? 2 : 1)
            if frameCounter == 1 || (frameCounter % stride == 0) {
                histOut = computeDecimatedHistogram(from: source)
            }
        }

        return LiveViewAnalysis(
            bgrxData: bgrxData,
            fallbackCGImage: outputBGRXForMetal ? nil : cgImage,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            histogramBins: histOut
        )
    }

    private func computeDecimatedHistogram(from source: CGImageSource) -> [Float]? {
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 256
        ]
        guard let thumbCG = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }

        let width = thumbCG.width
        let height = thumbCG.height
        guard width > 2, height > 2 else { return nil }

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

        var result: [Float]?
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
                result = bins
            }
        }
        return result
    }
}
#endif
