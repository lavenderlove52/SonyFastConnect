#if os(iOS) && canImport(SwiftUI) && canImport(UIKit) && canImport(Metal) && canImport(MetalKit)
import Foundation
import SwiftUI
import UIKit
import Metal
import MetalKit
import CoreGraphics

// MARK: - Split LiveView Observable Models (0 Hz SwiftUI diff for frames)

/// Updates only on stream start/stop or aspect-ratio change (~0 Hz).
@MainActor
final class LiveViewLayoutModel: ObservableObject {
    @Published var hasFrame: Bool = false
    @Published var frameSize: CGSize = .zero

    func update(size: CGSize) {
        if !hasFrame { hasFrame = true }
        if frameSize != size { frameSize = size }
    }

    func clear() {
        if hasFrame { hasFrame = false }
        if frameSize != .zero { frameSize = .zero }
    }
}

/// Observed ONLY by `LiveViewHistogramContainer` (~6–8 Hz).
@MainActor
final class LiveViewHistogramModel: ObservableObject {
    @Published var bins: [Float]?

    func clear() {
        if bins != nil { bins = nil }
    }
}

/// Observed ONLY by `LiveViewFPSLabel` (1 Hz).
@MainActor
final class LiveViewFPSModel: ObservableObject {
    @Published var fps: Double = 0

    func clear() {
        if fps != 0 { fps = 0 }
    }
}

/// Owned via `@StateObject` on `RemoteControlView` (lazy-initialized once, avoiding eager
/// MSL shader recompilation on parent view updates) with ZERO `@Published` properties
/// so pushing 30fps frames through `renderer` triggers 0 Hz SwiftUI diff!
@MainActor
final class LiveViewController: ObservableObject {
    let layoutModel = LiveViewLayoutModel()
    let histogramModel = LiveViewHistogramModel()
    let fpsModel = LiveViewFPSModel()
    let renderer = LiveViewMetalRenderer()

    func presentFrame(_ analysis: LiveViewAnalysis) {
        layoutModel.update(size: analysis.frameSize)
        if let bins = analysis.histogramBins {
            histogramModel.bins = bins
        }
        renderer.present(analysis: analysis)
    }

    func clear() {
        layoutModel.clear()
        histogramModel.clear()
        fpsModel.clear()
        renderer.clear()
    }
}

/// Built-in Sony film-inspired monitor looks (FL / FL2 / FL3 + 10 classic film presets for α6400 & A7M5).
enum BuiltInMonitorLook: String, CaseIterable, Identifiable, Sendable {
    case sonyFL = "FL 胶片"
    case sonyFL2 = "FL2 暖胶片"
    case sonyFL3 = "FL3 清透"
    case portra400 = "Portra 400"
    case cineStill800T = "CineStill 800T"
    case fujiProvia = "Fuji Provia"
    case kodakGold = "Kodak Gold"
    case triX400 = "Tri-X 400"
    case classicChrome = "Classic Chrome"
    case agfaUltra100 = "Agfa Ultra 100"
    case polaroid669 = "Polaroid 669"
    case fujiAcros = "Fuji Acros"
    case polaroidPX680 = "Polaroid PX680+"

    var id: String { rawValue }

    var a6400Preset: A6400FilmPreset? {
        switch self {
        case .portra400:     return .portra400
        case .cineStill800T: return .cineStill800T
        case .fujiProvia:    return .fujiProvia
        case .kodakGold:     return .kodakGold
        case .triX400:       return .triX400
        case .classicChrome: return .classicChrome
        case .agfaUltra100:  return .agfaUltra100
        case .polaroid669:   return .polaroid669
        case .fujiAcros:     return .fujiAcros
        case .polaroidPX680: return .polaroidPX680
        default:             return nil
        }
    }
}

/// Pre-converted Float16 3D LUT payload built off-main so uploading to Metal never stalls `@MainActor`.
struct PreparedMetalLUT: Sendable {
    let dimension: Int
    let halfData: [UInt16]

    /// Generates a 17x17x17 3D LUT for built-in Sony FL / FL2 / FL3 and 10 classic film looks in ~1ms
    /// so they run in the exact same zero-extra-cost Metal 3D LUT shader pass as custom `.cube` files.
    static func builtIn(_ look: BuiltInMonitorLook, dimension dim: Int = 17) -> PreparedMetalLUT {
        if let preset = look.a6400Preset,
           let prepared = prepare(from: preset.bakeParsedCubeLUT(dimension: dim)) {
            return prepared
        }
        var halfData = [UInt16](repeating: 0, count: dim * dim * dim * 4)
        let denom = Float(dim - 1)
        var idx = 0
        for bIdx in 0..<dim {
            let b0 = Float(bIdx) / denom
            for gIdx in 0..<dim {
                let g0 = Float(gIdx) / denom
                for rIdx in 0..<dim {
                    let r0 = Float(rIdx) / denom
                    let (r, g, b) = gradeBuiltIn(r: r0, g: g0, b: b0, look: look)
                    halfData[idx] = floatToHalfBits(r)
                    halfData[idx + 1] = floatToHalfBits(g)
                    halfData[idx + 2] = floatToHalfBits(b)
                    halfData[idx + 3] = floatToHalfBits(1.0)
                    idx += 4
                }
            }
        }
        return PreparedMetalLUT(dimension: dim, halfData: halfData)
    }

    private static func gradeBuiltIn(r: Float, g: Float, b: Float, look: BuiltInMonitorLook) -> (Float, Float, Float) {
        let clamp01: (Float) -> Float = { min(max($0, 0.0), 1.0) }
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        switch look {
        case .sonyFL:
            // Classic FL: crisp contrast, subtle warm highlights, cool slate shadows, muted saturation
            var rr = luma + (r - luma) * 0.90
            var gg = luma + (g - luma) * 0.90
            var bb = luma + (b - luma) * 0.92
            rr = (rr - 0.5) * 1.12 + 0.5 + 0.025 * luma - 0.015 * (1.0 - luma)
            gg = (gg - 0.5) * 1.11 + 0.5 + 0.008 * luma
            bb = (bb - 0.5) * 1.10 + 0.5 - 0.018 * luma + 0.028 * (1.0 - luma)
            rr = rr * 0.94 + 0.03
            gg = gg * 0.94 + 0.03
            bb = bb * 0.95 + 0.03
            return (clamp01(rr), clamp01(gg), clamp01(bb))
        case .sonyFL2:
            // FL2: nostalgic warm amber highlights, softer contrast, gentle faded blacks
            var rr = luma + (r - luma) * 0.84
            var gg = luma + (g - luma) * 0.85
            var bb = luma + (b - luma) * 0.82
            rr = (rr - 0.5) * 1.02 + 0.52 + 0.045 * luma
            gg = (gg - 0.5) * 1.01 + 0.51 + 0.018 * luma
            bb = (bb - 0.5) * 0.98 + 0.49 - 0.045 * luma + 0.020 * (1.0 - luma)
            rr = rr * 0.91 + 0.045
            gg = gg * 0.91 + 0.042
            bb = bb * 0.90 + 0.040
            return (clamp01(rr), clamp01(gg), clamp01(bb))
        case .sonyFL3:
            // FL3: crisp airy film, clean cyan-blue cast, punchy mid-contrast
            var rr = luma + (r - luma) * 0.94
            var gg = luma + (g - luma) * 0.96
            var bb = luma + (b - luma) * 0.98
            rr = (rr - 0.5) * 1.14 + 0.52 - 0.022 * (1.0 - luma)
            gg = (gg - 0.5) * 1.14 + 0.53 + 0.012 * luma
            bb = (bb - 0.5) * 1.12 + 0.54 + 0.035 * luma + 0.015 * (1.0 - luma)
            rr = rr * 0.96 + 0.02
            gg = gg * 0.96 + 0.02
            bb = bb * 0.96 + 0.02
            return (clamp01(rr), clamp01(gg), clamp01(bb))
        default:
            return (r, g, b)
        }
    }

    static func prepare(from lut: ParsedCubeLUT) -> PreparedMetalLUT? {
        let dim = lut.dimension
        guard dim >= 2 else { return nil }
        let expectedFloats = dim * dim * dim * 4
        let byteSize = MemoryLayout<Float>.size
        guard lut.cubeData.count >= expectedFloats * byteSize else { return nil }

        var halfData = [UInt16](repeating: 0, count: expectedFloats)
        lut.cubeData.withUnsafeBytes { rawBuf in
            for i in 0..<expectedFloats {
                let f = rawBuf.loadUnaligned(fromByteOffset: i * byteSize, as: Float.self)
                halfData[i] = floatToHalfBits(f)
            }
        }
        return PreparedMetalLUT(dimension: dim, halfData: halfData)
    }

    private static func floatToHalfBits(_ value: Float) -> UInt16 {
        #if arch(arm64)
        return Float16(value).bitPattern
        #else
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127 + 15
        let frac = bits & 0x007F_FFFF
        if exp <= 0 { return sign }
        if exp >= 31 { return sign | 0x7C00 }
        return sign | UInt16(exp << 10) | UInt16(frac >> 13)
        #endif
    }
}

// MARK: - Runtime-Compiled Metal GPU Single-Pass Monitor Renderer

/// Single-pass Metal fragment renderer for LiveView monitoring:
/// - Aspect-fit letterboxing matching `fittedLiveViewRect(in:)`
/// - Hardware Sobel Focus Peaking (GPU)
/// - Zebra overexposure stripes (GPU)
/// - Real-time 3D `.cube` LUT monitoring via `.rgba16Float` 3D texture
/// - 3-slot `MTLTexture` ring buffer to prevent CPU/GPU data races during async commits
/// - Strictly on-demand `isPaused = true` drawing + background GPU safety guards
/// - Automatic `CALayer.contents` fallback if Metal device is unavailable
@MainActor
final class LiveViewMetalRenderer: NSObject, MTKViewDelegate {
    private struct Uniforms {
        var scaleX: Float
        var scaleY: Float
        var peakingEnabled: Float
        var zebraEnabled: Float
        var lutEnabled: Float
        var lutDimension: Float
        var lutIntensity: Float
        var zebraPhase: Float
    }

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private let linearSampler: MTLSamplerState?

    private weak var mtkView: MTKView?
    private weak var fallbackLayer: CALayer?

    // 3-slot texture ring buffer prevents overwriting a texture the GPU is still sampling.
    private var frameTextures: [MTLTexture] = []
    private var activeTextureIndex: Int = 0
    private var hasUploadedFrame: Bool = false
    private var texWidth: Int = 0
    private var texHeight: Int = 0
    private var fallbackCGImage: CGImage?

    private var lutTexture: MTLTexture?
    private var dummyLUTTexture: MTLTexture?
    private var lutDimension: Int = 0

    private var isAppActive: Bool = true
    private var lifecycleObservers: [NSObjectProtocol] = []

    var showFocusPeaking: Bool = false { didSet { if oldValue != showFocusPeaking { requestRedraw() } } }
    var showZebra: Bool = false { didSet { if oldValue != showZebra { requestRedraw() } } }
    var lutIntensity: Float = 0.85 { didSet { if oldValue != lutIntensity { requestRedraw() } } }

    nonisolated var isMetalAvailable: Bool {
        device != nil && commandQueue != nil && pipelineState != nil
    }

    override init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()

        if let dev {
            do {
                let library = try dev.makeLibrary(source: Self.mslSource, options: nil)
                if let vFunc = library.makeFunction(name: "liveViewVertex"),
                   let fFunc = library.makeFunction(name: "liveViewFragment") {
                    let desc = MTLRenderPipelineDescriptor()
                    desc.vertexFunction = vFunc
                    desc.fragmentFunction = fFunc
                    desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                    self.pipelineState = try dev.makeRenderPipelineState(descriptor: desc)

                    let samp = MTLSamplerDescriptor()
                    samp.minFilter = .linear
                    samp.magFilter = .linear
                    samp.sAddressMode = .clampToEdge
                    samp.tAddressMode = .clampToEdge
                    samp.rAddressMode = .clampToEdge
                    self.linearSampler = dev.makeSamplerState(descriptor: samp)

                    // 2x2x2 dummy 3D texture so [[texture(1)]] is always validly bound under Metal API validation.
                    let dummyDesc = MTLTextureDescriptor()
                    dummyDesc.textureType = .type3D
                    dummyDesc.pixelFormat = .rgba16Float
                    dummyDesc.width = 2
                    dummyDesc.height = 2
                    dummyDesc.depth = 2
                    dummyDesc.usage = [.shaderRead]
                    self.dummyLUTTexture = dev.makeTexture(descriptor: dummyDesc)
                } else {
                    self.pipelineState = nil
                    self.linearSampler = nil
                }
            } catch {
                print("[SonyFastConnect][Metal] LiveView shader compile failed: \(error.localizedDescription)")
                self.pipelineState = nil
                self.linearSampler = nil
            }
        } else {
            self.pipelineState = nil
            self.linearSampler = nil
        }

        super.init()

        self.isAppActive = UIApplication.shared.applicationState == .active
        let nc = NotificationCenter.default
        let bgObs = nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.isAppActive = false }
        }
        let fgObs = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isAppActive = true
                self?.requestRedraw()
            }
        }
        lifecycleObservers = [bgObs, fgObs]
    }

    deinit {
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func attach(mtkView: MTKView) {
        self.mtkView = mtkView
        mtkView.device = device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        mtkView.framebufferOnly = true
        mtkView.isUserInteractionEnabled = false
        mtkView.delegate = self
        requestRedraw()
    }

    func attach(fallbackLayer: CALayer) {
        self.fallbackLayer = fallbackLayer
        fallbackLayer.contentsGravity = .resizeAspect
        fallbackLayer.backgroundColor = UIColor.black.cgColor
        if let img = fallbackCGImage {
            fallbackLayer.contents = img
        }
    }

    func applyPreparedLUT(_ prepared: PreparedMetalLUT?) {
        guard let prepared, let dev = device else {
            lutTexture = nil
            lutDimension = 0
            requestRedraw()
            return
        }
        let dim = prepared.dimension
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = dim
        desc.height = dim
        desc.depth = dim
        desc.usage = [.shaderRead]
        guard let tex = dev.makeTexture(descriptor: desc) else {
            lutTexture = nil
            lutDimension = 0
            requestRedraw()
            return
        }

        let bytesPerRow = dim * 4 * MemoryLayout<UInt16>.size
        let bytesPerImage = bytesPerRow * dim
        prepared.halfData.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, dim, dim, dim),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        lutTexture = tex
        lutDimension = dim
        requestRedraw()
    }

    func present(analysis: LiveViewAnalysis) {
        guard isMetalAvailable, let dev = device, let bgrx = analysis.bgrxData else {
            if let cg = analysis.fallbackCGImage {
                fallbackCGImage = cg
                fallbackLayer?.contents = cg
            }
            return
        }

        let w = analysis.width
        let h = analysis.height
        guard w > 0, h > 0 else { return }

        if w != texWidth || h != texHeight || frameTextures.count != 3 {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: w,
                height: h,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            var ring: [MTLTexture] = []
            for _ in 0..<3 {
                if let t = dev.makeTexture(descriptor: desc) {
                    ring.append(t)
                }
            }
            guard ring.count == 3 else { return }
            frameTextures = ring
            activeTextureIndex = 0
            texWidth = w
            texHeight = h
        } else {
            activeTextureIndex = (activeTextureIndex + 1) % frameTextures.count
        }

        let tex = frameTextures[activeTextureIndex]
        bgrx.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: analysis.bytesPerRow
            )
        }
        hasUploadedFrame = true
        requestRedraw()
    }

    func clear() {
        frameTextures.removeAll(keepingCapacity: false)
        hasUploadedFrame = false
        fallbackCGImage = nil
        texWidth = 0
        texHeight = 0
        fallbackLayer?.contents = nil
        if let view = mtkView, canDraw(view) {
            view.draw()
        }
    }

    private func canDraw(_ view: MTKView) -> Bool {
        isAppActive &&
        view.window != nil &&
        view.drawableSize.width > 0 &&
        view.drawableSize.height > 0
    }

    private func requestRedraw() {
        guard hasUploadedFrame, let view = mtkView, canDraw(view) else { return }
        view.draw()
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        guard hasUploadedFrame, isAppActive, view.window != nil, size.width > 0, size.height > 0 else { return }
        view.draw()
    }

    func draw(in view: MTKView) {
        guard canDraw(view),
              let queue = commandQueue,
              let pipeline = pipelineState,
              let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = queue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        if hasUploadedFrame, frameTextures.indices.contains(activeTextureIndex), texWidth > 0, texHeight > 0 {
            let tex = frameTextures[activeTextureIndex]
            let viewSize = view.drawableSize
            let imgAspect = Float(texWidth) / Float(texHeight)
            let viewAspect = viewSize.height > 0 ? Float(viewSize.width / viewSize.height) : imgAspect
            let scaleX: Float = viewAspect > imgAspect ? (imgAspect / viewAspect) : 1.0
            let scaleY: Float = viewAspect > imgAspect ? 1.0 : (viewAspect / imgAspect)

            var uniforms = Uniforms(
                scaleX: scaleX,
                scaleY: scaleY,
                peakingEnabled: showFocusPeaking ? 1.0 : 0.0,
                zebraEnabled: showZebra ? 1.0 : 0.0,
                lutEnabled: (lutTexture != nil && lutDimension >= 2) ? 1.0 : 0.0,
                lutDimension: Float(max(lutDimension, 2)),
                lutIntensity: lutIntensity,
                zebraPhase: Float(fmod(ProcessInfo.processInfo.systemUptime * 30.0, 16.0))
            )

            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.size, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.size, index: 0)
            encoder.setFragmentTexture(tex, index: 0)
            if let lutTex = lutTexture ?? dummyLUTTexture {
                encoder.setFragmentTexture(lutTex, index: 1)
            }
            if let sampler = linearSampler {
                encoder.setFragmentSamplerState(sampler, index: 0)
            }
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    // MARK: - Runtime MSL Shader Source

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float scaleX;
        float scaleY;
        float peakingEnabled;
        float zebraEnabled;
        float lutEnabled;
        float lutDimension;
        float lutIntensity;
        float zebraPhase;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut liveViewVertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        const float2 pos[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 tex[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(pos[vid].x * u.scaleX, pos[vid].y * u.scaleY, 0.0, 1.0);
        out.uv = tex[vid];
        return out;
    }

    inline float luma709(float3 c) {
        return dot(c, float3(0.2126, 0.7152, 0.0722));
    }

    fragment float4 liveViewFragment(
        VertexOut in [[stage_in]],
        constant Uniforms &u [[buffer(0)]],
        texture2d<float> frameTex [[texture(0)]],
        texture3d<float> lutTex [[texture(1)]],
        sampler linearSampler [[sampler(0)]]
    ) {
        float3 baseRGB = frameTex.sample(linearSampler, in.uv).rgb;
        float3 rgb = baseRGB;

        // 1. Optional 3D .cube LUT monitoring (half-texel inset for exact corner mapping)
        if (u.lutEnabled > 0.5) {
            float dim = u.lutDimension;
            float3 coord = (clamp(rgb, 0.0, 1.0) * (dim - 1.0) + 0.5) / dim;
            float3 graded = lutTex.sample(linearSampler, coord).rgb;
            rgb = mix(rgb, graded, clamp(u.lutIntensity, 0.0, 1.0));
        }

        // 2. Optional GPU Sobel Focus Peaking (computed on source luma)
        if (u.peakingEnabled > 0.5) {
            float2 texel = float2(1.0 / float(frameTex.get_width()), 1.0 / float(frameTex.get_height()));
            float lL = luma709(frameTex.sample(linearSampler, in.uv + float2(-texel.x, 0.0)).rgb);
            float lR = luma709(frameTex.sample(linearSampler, in.uv + float2( texel.x, 0.0)).rgb);
            float lU = luma709(frameTex.sample(linearSampler, in.uv + float2(0.0, -texel.y)).rgb);
            float lD = luma709(frameTex.sample(linearSampler, in.uv + float2(0.0,  texel.y)).rgb);
            float grad = abs(lR - lL) + abs(lD - lU);
            if (grad > 0.165) {
                rgb = float3(1.0, 0.18, 0.25);
            }
        }

        // 3. Optional Zebra overexposure stripes (45-degree diagonal where source luma > 0.94)
        if (u.zebraEnabled > 0.5) {
            float lum = luma709(baseRGB);
            if (lum > 0.94) {
                float stripe = fmod(in.position.x + in.position.y + u.zebraPhase, 16.0);
                if (stripe < 6.0) {
                    rgb = float3(0.08, 0.08, 0.08);
                }
            }
        }

        return float4(rgb, 1.0);
    }
    """
}

// MARK: - Zero-SwiftUI-Diff Display Surface

struct LiveViewDisplayView: UIViewRepresentable {
    let renderer: LiveViewMetalRenderer

    func makeUIView(context: Context) -> UIView {
        if renderer.isMetalAvailable {
            let mtk = MTKView()
            renderer.attach(mtkView: mtk)
            return mtk
        } else {
            let fallback = UIView()
            fallback.isUserInteractionEnabled = false
            renderer.attach(fallbackLayer: fallback.layer)
            return fallback
        }
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        // Drawing is strictly driven on-demand by `renderer.present(analysis:)` / flag updates.
    }
}
#endif
