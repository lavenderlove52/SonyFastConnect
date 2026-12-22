#if canImport(UIKit) && canImport(CoreGraphics) && canImport(Accelerate)
import Foundation
import UIKit
import CoreGraphics
import Accelerate

struct LiveViewAnalysis: Sendable {
    let image: UIImage
    let histogramBins: [Float]? // 64 normalized luminance bins (0...1)
    let sharpnessScore: Float?  // 0...100 focus-region edge sharpness score
}

/// Single-owner off-main-thread LiveView frame processor:
/// - Reuses pixel & luma buffers across frames (zero per-frame multi-MB heap churn)
/// - Uses native ARM64 BGRX8888 layout & preserves source colorSpace
/// - Eliminates double JPEG decode when only histogram is enabled
/// - Hardware SIMD histogram via Accelerate/vImage + UnsafeBufferPointer focus peaking
final class LiveViewProcessor {
    private var rgbaBuffer: [UInt8] = []
    private var lumaBuffer: [UInt8] = []
    private var lastWidth: Int = 0
    private var lastHeight: Int = 0

    func process(
        jpegData: Data,
        enableHistogram: Bool,
        enableFocusPeaking: Bool,
        enableSharpnessMeter: Bool = false,
        focusROI: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) -> LiveViewAnalysis? {
        guard let baseImage = UIImage(data: jpegData),
              let cgImage = baseImage.cgImage else {
            return nil
        }

        if !enableHistogram && !enableFocusPeaking && !enableSharpnessMeter {
            let ready = baseImage.preparingForDisplay() ?? baseImage
            return LiveViewAnalysis(image: ready, histogramBins: nil, sharpnessScore: nil)
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 4, height > 4 else {
            return LiveViewAnalysis(image: baseImage, histogramBins: nil, sharpnessScore: nil)
        }

        let bytesPerRow = width * 4
        let rgbaCount = height * bytesPerRow
        let pixelCount = width * height
        if width != lastWidth || height != lastHeight || rgbaBuffer.count != rgbaCount {
            rgbaBuffer = [UInt8](repeating: 0, count: rgbaCount)
            lumaBuffer = [UInt8](repeating: 0, count: pixelCount)
            lastWidth = width
            lastHeight = height
        }

        let colorSpace = cgImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        // Native ARM64 BGRX8888 (fast for opaque JPEG, zero byte-swizzle)
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        var histOut: [Float]?
        var sharpnessOut: Float?
        var outputCG: CGImage?

        rgbaBuffer.withUnsafeMutableBufferPointer { rgbaPtr in
            guard let rgbaBase = rgbaPtr.baseAddress,
                  let ctx = CGContext(
                    data: rgbaBase,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return
            }

            // Single JPEG decode into reusable BGRX buffer
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

            lumaBuffer.withUnsafeMutableBufferPointer { lumaPtr in
                guard let lumaBase = lumaPtr.baseAddress else { return }

                // Compute 8-bit luma plane via SIMD vImage matrix multiply (BGRX -> Planar8)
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

                // 1. Hardware SIMD 256-bin -> 64-bin luminance histogram
                if enableHistogram {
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
                    histOut = bins
                }

                // 2. Focus-region sharpness score (mean gradient energy in 24% ROI around focus point, <0.1ms)
                if enableSharpnessMeter {
                    let roiHalfW = max(16, Int(Double(width) * 0.12))
                    let roiHalfH = max(16, Int(Double(height) * 0.12))
                    let cx = max(roiHalfW + 1, min(width - roiHalfW - 2, Int(Double(width) * Double(focusROI.x))))
                    let cy = max(roiHalfH + 1, min(height - roiHalfH - 2, Int(Double(height) * Double(focusROI.y))))
                    let x0 = max(1, cx - roiHalfW)
                    let x1 = min(width - 2, cx + roiHalfW)
                    let y0 = max(1, cy - roiHalfH)
                    let y1 = min(height - 2, cy + roiHalfH)
                    var sumGrad: Double = 0
                    var count = 0
                    var y = y0
                    while y < y1 {
                        let row = y * width
                        var x = x0
                        while x < x1 {
                            let gx = Double(Int(lumaBase[row + x + 1]) - Int(lumaBase[row + x - 1]))
                            let gy = Double(Int(lumaBase[row + width + x]) - Int(lumaBase[row - width + x]))
                            sumGrad += abs(gx) + abs(gy)
                            count += 1
                            x += 2
                        }
                        y += 2
                    }
                    if count > 0 {
                        let meanGrad = sumGrad / Double(count)
                        // Empirically map typical LiveView JPEG edge gradient (0...38) to 0...100
                        sharpnessOut = Float(min(100.0, max(0.0, (meanGrad / 36.0) * 100.0)))
                    }
                }

                // 3. Fast unchecked-pointer Focus Peaking overlay (bright red in BGRX order)
                if enableFocusPeaking {
                    let threshold = 42
                    for y in 1..<(height - 1) {
                        let lumaRow = y * width
                        let pxRow = y * bytesPerRow
                        for x in 1..<(width - 1) {
                            let gx = abs(Int(lumaBase[lumaRow + x + 1]) - Int(lumaBase[lumaRow + x - 1]))
                            let gy = abs(Int(lumaBase[lumaRow + width + x]) - Int(lumaBase[lumaRow - width + x]))
                            if gx + gy > threshold {
                                let idx = pxRow + x * 4
                                rgbaBase[idx] = 65      // B
                                rgbaBase[idx + 1] = 45  // G
                                rgbaBase[idx + 2] = 255 // R
                            }
                        }
                    }
                }
            }

            // Immutable COW snapshot — safe to reuse rgbaBuffer on next frame, avoids double decode!
            outputCG = ctx.makeImage()
        }

        let finalImage = outputCG.map { UIImage(cgImage: $0) } ?? baseImage
        return LiveViewAnalysis(image: finalImage, histogramBins: histOut, sharpnessScore: sharpnessOut)
    }
}
#endif
