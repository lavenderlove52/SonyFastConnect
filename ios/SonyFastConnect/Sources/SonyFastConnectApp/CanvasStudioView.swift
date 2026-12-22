#if os(iOS) && canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import Photos
import PhotosUI
import ImageIO
import UniformTypeIdentifiers

/// Disk-backed image transfer wrapper for PhotosPicker (avoids loading 20 full Data blobs into RAM).
private struct PickedCanvasImageFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sfc-canvas-cache", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let ext = received.file.pathExtension.isEmpty ? "jpg" : received.file.pathExtension
            let dest = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

// MARK: - Canvas Data Models

enum CanvasBackgroundPreset: String, CaseIterable, Identifiable {
    case white = "纯白"
    case black = "纯黑"
    case softGray = "浅灰"
    case cream = "奶油米"

    var id: String { rawValue }

    var uiColor: UIColor {
        switch self {
        case .white:    return .white
        case .black:    return UIColor(white: 0.06, alpha: 1)
        case .softGray: return UIColor(white: 0.92, alpha: 1)
        case .cream:    return UIColor(red: 0.96, green: 0.94, blue: 0.89, alpha: 1)
        }
    }

    var color: Color { Color(uiColor: uiColor) }
}

struct CanvasSizePreset: Identifiable {
    let id = UUID()
    let title: String
    let width: Int
    let height: Int

    static let all: [CanvasSizePreset] = [
        CanvasSizePreset(title: "默认长图", width: 1000, height: 10000),
        CanvasSizePreset(title: "中长图", width: 1080, height: 4000),
        CanvasSizePreset(title: "小红书 3:4", width: 1200, height: 1600),
        CanvasSizePreset(title: "竖版海报", width: 1080, height: 1920),
        CanvasSizePreset(title: "方形 1:1", width: 2000, height: 2000),
        CanvasSizePreset(title: "横版 16:9", width: 1920, height: 1080)
    ]
}

struct CanvasPhotoLayer: Identifiable {
    let id: UUID
    /// Original image file cached on disk for crisp full-resolution export.
    let originalURL: URL
    /// Downsampled proxy image (~1400px max edge) for 60fps low-memory editing.
    let previewImage: UIImage
    let aspectRatio: CGFloat // original width / height
    /// Position & size in exact canvas pixel coordinates (can extend outside canvas bounds).
    var frame: CGRect
    var zIndex: Double
    var isLocked: Bool = false
}

enum CanvasSizeControlMode: String, CaseIterable, Identifiable {
    case proportional = "等比"
    case widthOnly    = "调宽度"
    case heightOnly   = "调高度"

    var id: String { rawValue }
}

struct CanvasSnapGuide: Identifiable {
    enum Axis { case vertical, horizontal }
    let id = UUID()
    let axis: Axis
    /// Position in canvas pixel coordinates (X for vertical line, Y for horizontal line).
    let coordinate: CGFloat
    let isCanvasGuide: Bool
}

// MARK: - Full-Resolution Canvas Exporter

enum CanvasFullResExporter {
    static let maxSafePixels: Int = 60_000_000 // ~60 MP cap (~240 MB RGBA peak) safe on iPhone

    /// Renders the canvas into an 8-bit Display P3 CGContext and streams JPEG directly to a temp file URL,
    /// skipping layers outside the canvas and freeing the bitmap before PhotoKit import (~40MB lower peak RAM).
    static func renderJPEGFile(
        canvasSize: CGSize,
        background: UIColor,
        layers: [CanvasPhotoLayer],
        quality: CGFloat = 0.93
    ) throws -> (url: URL, byteCount: Int) {
        let w = max(1, Int(canvasSize.width.rounded()))
        let h = max(1, Int(canvasSize.height.rounded()))
        guard w * h <= maxSafePixels else {
            throw NSError(
                domain: "CanvasExporter",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "画布总像素（\(w)×\(h)）超过 iPhone 安全内存上限（6000 万像素），请适当缩小尺寸。"]
            )
        }

        let canvasRect = CGRect(x: 0, y: 0, width: w, height: h)
        let visibleSorted = layers
            .filter { $0.frame.intersects(canvasRect) }
            .sorted { $0.zIndex < $1.zIndex }

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sfc-canvas-export-\(UUID().uuidString).jpg")

        let cgImage: CGImage = try autoreleasepool {
            guard let cgCtx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                throw NSError(domain: "CanvasExporter", code: -2, userInfo: [NSLocalizedDescriptionKey: "创建 Display P3 画布缓冲失败"])
            }

            // Flip to top-left UIKit coordinate system for intuitive layer drawing
            cgCtx.translateBy(x: 0, y: CGFloat(h))
            cgCtx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(cgCtx)
            defer { UIGraphicsPopContext() }

            background.setFill()
            UIRectFill(canvasRect)

            for layer in visibleSorted {
                autoreleasepool {
                    // Estimate aspect-fill pixel requirement so cropped layers stay razor-sharp
                    let estAspect = max(layer.aspectRatio, 0.05)
                    let estFill = Self.aspectFillRect(
                        imageSize: CGSize(width: 1000 * estAspect, height: 1000),
                        targetRect: layer.frame
                    )
                    let targetMaxPx = max(estFill.width, estFill.height)
                    let drawImg = Self.loadDownsampledImage(at: layer.originalURL, maxPixel: max(targetMaxPx * 1.15, 512))
                        ?? layer.previewImage
                    cgCtx.saveGState()
                    cgCtx.clip(to: layer.frame)
                    let fillRect = Self.aspectFillRect(imageSize: drawImg.size, targetRect: layer.frame)
                    drawImg.draw(in: fillRect)
                    cgCtx.restoreGState()
                }
            }

            guard let img = cgCtx.makeImage() else {
                throw NSError(domain: "CanvasExporter", code: -3, userInfo: [NSLocalizedDescriptionKey: "生成画布图像失败"])
            }
            return img
        }

        guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "CanvasExporter", code: -4, userInfo: [NSLocalizedDescriptionKey: "创建 JPEG 导出文件失败"])
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: outURL)
            throw NSError(domain: "CanvasExporter", code: -5, userInfo: [NSLocalizedDescriptionKey: "写入 Display P3 JPEG 失败"])
        }
        let byteCount = (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int) ?? 0
        return (outURL, byteCount)
    }

    private static func aspectFillRect(imageSize: CGSize, targetRect: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              targetRect.width > 0, targetRect.height > 0 else {
            return targetRect
        }
        let scale = max(targetRect.width / imageSize.width, targetRect.height / imageSize.height)
        let drawW = imageSize.width * scale
        let drawH = imageSize.height * scale
        return CGRect(
            x: targetRect.midX - drawW / 2,
            y: targetRect.midY - drawH / 2,
            width: drawW,
            height: drawH
        )
    }

    static func loadDownsampledImage(at url: URL, maxPixel: CGFloat) -> UIImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary) else {
            return UIImage(contentsOfFile: url.path)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(256, Int(maxPixel.rounded())),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else {
            return UIImage(contentsOfFile: url.path)
        }
        return UIImage(cgImage: cg)
    }
}

// MARK: - PS-Style Free Canvas Studio View

struct CanvasStudioView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let onClose: () -> Void

    // Canvas dimensions in pixels (default 1000 x 10000 px as requested)
    @State private var canvasWidth: Int = 1000
    @State private var canvasHeight: Int = 10000
    @State private var backgroundPreset: CanvasBackgroundPreset = .white
    @State private var snapEnabled: Bool = true
    @State private var isCanvasLocked: Bool = false
    @State private var clipPreviewToCanvas: Bool = false
    @State private var sizeControlMode: CanvasSizeControlMode = .proportional

    // Layers & selection
    @State private var layers: [CanvasPhotoLayer] = []
    @State private var selectedLayerID: UUID?
    @State private var nextZIndex: Double = 1
    @State private var activeGuides: [CanvasSnapGuide] = []

    // Interactive gesture baselines (in canvas pixel space)
    @State private var dragStartFrame: [UUID: CGRect] = [:]
    @State private var pinchStartFrame: [UUID: CGRect] = [:]
    @State private var resizeStartFrame: [UUID: CGRect] = [:]

    // Viewport scale multiplier (1.0 = fit canvas width inside viewport with pasteboard margin)
    @State private var viewZoom: CGFloat = 1.0

    // Sheets & Picker
    @State private var selectedPickerItems: [PhotosPickerItem] = []
    @State private var showCanvasSizeSheet: Bool = false
    @State private var draftWidthText: String = "1000"
    @State private var draftHeightText: String = "10000"
    @State private var isImportingPhotos: Bool = false
    @State private var isExporting: Bool = false
    @State private var toastText: String?
    @State private var toastToken: UUID = UUID()

    private static var canvasCacheDir: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sfc-canvas-cache", isDirectory: true)
    }

    private var selectedLayerIndex: Int? {
        guard let id = selectedLayerID else { return nil }
        return layers.firstIndex(where: { $0.id == id })
    }

    var body: some View {
        VStack(spacing: 0) {
            topToolbar

            if horizontalSizeClass == .regular {
                HStack(spacing: 0) {
                    canvasPasteboardArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Rectangle()
                        .fill(AppleTheme.darkHairline)
                        .frame(width: 0.5)
                    VStack(spacing: 0) {
                        ScrollView(.vertical, showsIndicators: false) {
                            bottomControlDeck
                        }
                    }
                    .frame(width: 310)
                    .background(AppleTheme.studioDeck)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                canvasPasteboardArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                bottomControlDeck
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.11).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onDisappear {
            try? FileManager.default.removeItem(at: Self.canvasCacheDir)
        }
        .onChange(of: selectedPickerItems) { items in
            guard !items.isEmpty else { return }
            let picked = items
            selectedPickerItems = []
            Task { await importPickedPhotos(picked) }
        }
        .sheet(isPresented: $showCanvasSizeSheet) {
            canvasSizeConfigSheet
                .presentationDetents([.medium, .large])
                .preferredColorScheme(.dark)
        }
    }

    // MARK: - Pasteboard Canvas Area

    private var canvasPasteboardArea: some View {
        GeometryReader { geo in
            let pasteboardMargin: CGFloat = 34
            let baseFitScale = max(0.05, (geo.size.width - pasteboardMargin * 2) / CGFloat(max(canvasWidth, 1)))
            let displayScale = baseFitScale * viewZoom
            let displayW = CGFloat(canvasWidth) * displayScale
            let displayH = CGFloat(canvasHeight) * displayScale
            let padX = max(pasteboardMargin, (geo.size.width - displayW) / 2)
            let padY: CGFloat = 44

            ScrollView([.vertical, .horizontal], showsIndicators: true) {
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .frame(width: max(geo.size.width, displayW + padX * 2),
                               height: max(geo.size.height, displayH + padY * 2))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedLayerID = nil
                        }

                    Rectangle()
                        .fill(backgroundPreset.color)
                        .frame(width: displayW, height: displayH)
                        .shadow(color: .black.opacity(0.5), radius: 14, y: 4)
                        .overlay(alignment: .topLeading) {
                            ZStack(alignment: .topLeading) {
                                ForEach(layers.sorted(by: { $0.zIndex < $1.zIndex })) { layer in
                                    let isSelected = (selectedLayerID == layer.id)
                                    let canManipulate = isSelected && !isCanvasLocked && !layer.isLocked
                                    let dispRect = CGRect(
                                        x: layer.frame.origin.x * displayScale,
                                        y: layer.frame.origin.y * displayScale,
                                        width: layer.frame.size.width * displayScale,
                                        height: layer.frame.size.height * displayScale
                                    )

                                    ZStack {
                                        Image(uiImage: layer.previewImage)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: max(12, dispRect.width), height: max(12, dispRect.height))
                                            .clipped()
                                            .overlay {
                                                if isSelected {
                                                    Rectangle()
                                                        .stroke(
                                                            (isCanvasLocked || layer.isLocked) ? Color.white.opacity(0.65) : AppleTheme.cameraGold,
                                                            style: StrokeStyle(lineWidth: 2, dash: (isCanvasLocked || layer.isLocked) ? [5, 4] : [])
                                                        )
                                                }
                                            }
                                            .overlay(alignment: .topLeading) {
                                                if layer.isLocked {
                                                    Image(systemName: "lock.fill")
                                                        .font(.system(size: 10, weight: .bold))
                                                        .foregroundStyle(.white)
                                                        .padding(5)
                                                        .background(.black.opacity(0.65))
                                                        .clipShape(Circle())
                                                        .padding(6)
                                                }
                                            }
                                            .onTapGesture {
                                                guard !isCanvasLocked else {
                                                    showToast("画布已锁定（浏览模式），点右上角解锁后可编辑")
                                                    return
                                                }
                                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                selectAndRaise(layer.id)
                                            }
                                            .highPriorityGesture(
                                                layerDragGesture(for: layer, displayScale: displayScale),
                                                including: canManipulate ? .all : .none
                                            )
                                            .simultaneousGesture(
                                                layerPinchGesture(for: layer),
                                                including: canManipulate ? .all : .none
                                            )
                                    }
                                    .overlay(alignment: .trailing) {
                                        if canManipulate {
                                            edgeWidthHandle(for: layer, displayScale: displayScale)
                                        }
                                    }
                                    .overlay(alignment: .bottom) {
                                        if canManipulate {
                                            edgeHeightHandle(for: layer, displayScale: displayScale)
                                        }
                                    }
                                    .overlay(alignment: .bottomTrailing) {
                                        if canManipulate {
                                            resizeHandle(for: layer, displayScale: displayScale)
                                        }
                                    }
                                    .position(x: dispRect.midX, y: dispRect.midY)
                                }

                                Rectangle()
                                    .stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: clipPreviewToCanvas ? [] : [5, 4]))
                                    .frame(width: displayW, height: displayH)
                                    .allowsHitTesting(false)

                                ForEach(activeGuides) { guide in
                                    if guide.axis == .vertical {
                                        Rectangle()
                                            .fill(guide.isCanvasGuide ? Color.cyan : Color(red: 1.0, green: 0.25, blue: 0.72))
                                            .frame(width: 1.2, height: displayH)
                                            .position(x: guide.coordinate * displayScale, y: displayH / 2)
                                            .allowsHitTesting(false)
                                    } else {
                                        Rectangle()
                                            .fill(guide.isCanvasGuide ? Color.cyan : Color(red: 1.0, green: 0.25, blue: 0.72))
                                            .frame(width: displayW, height: 1.2)
                                            .position(x: displayW / 2, y: guide.coordinate * displayScale)
                                            .allowsHitTesting(false)
                                    }
                                }
                            }
                            .frame(width: displayW, height: displayH, alignment: .topLeading)
                        }
                        .modifier(ConditionalClipModifier(enabled: clipPreviewToCanvas))
                        .offset(x: padX, y: padY)
                }
            }
            .overlay {
                if layers.isEmpty && !isImportingPhotos {
                    emptyCanvasHint
                }
            }
            .overlay(alignment: .bottom) {
                if let toast = toastText {
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.82))
                        .clipShape(Capsule())
                        .padding(.bottom, 12)
                        .transition(.opacity)
                }
            }
        }
    }

    // MARK: - Top Toolbar (Safe below Dynamic Island)

    private var topToolbar: some View {
        HStack(spacing: 10) {
            Button { onClose() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(AppleCircleIconStyle())

            Button {
                draftWidthText = "\(canvasWidth)"
                draftHeightText = "\(canvasHeight)"
                showCanvasSizeSheet = true
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text("PS 自由画布")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Text("\(canvasWidth) × \(canvasHeight) px · \(layers.count) 张图")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(AppleTheme.cameraGold)
                }
            }
            .buttonStyle(.plain)

            Spacer()

            // Global lock (Browse Mode — prevents any accidental photo movement while scrolling)
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                isCanvasLocked.toggle()
                if isCanvasLocked {
                    selectedLayerID = nil
                    activeGuides = []
                    showToast("已锁定画布（防误触浏览模式，可放心上下滑动）")
                } else {
                    showToast("已解锁画布，点选照片后可拖动缩放")
                }
            } label: {
                Image(systemName: isCanvasLocked ? "lock.fill" : "lock.open")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isCanvasLocked ? .black : .white.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .background(isCanvasLocked ? AppleTheme.cameraGold : Color.white.opacity(0.12))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            // Toggle snap guides (universal SF Symbol 'grid' — valid on iOS 16.2+)
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                snapEnabled.toggle()
                showToast(snapEnabled ? "已开启磁吸对齐参考线" : "已关闭磁吸对齐")
            } label: {
                Image(systemName: "grid")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(snapEnabled ? .black : .white.opacity(0.8))
                    .frame(width: 32, height: 32)
                    .background(snapEnabled ? AppleTheme.cameraGold : Color.white.opacity(0.12))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            // Toggle preview clip (show/hide out-of-canvas bleed)
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                clipPreviewToCanvas.toggle()
                showToast(clipPreviewToCanvas ? "已裁切画布外区域（成片效果）" : "显示画布外溢出区域（PS 模式）")
            } label: {
                Image(systemName: clipPreviewToCanvas ? "crop" : "viewfinder")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(clipPreviewToCanvas ? .black : .white.opacity(0.9))
                    .frame(width: 32, height: 32)
                    .background(clipPreviewToCanvas ? AppleTheme.cameraGold : Color.white.opacity(0.12))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            Button {
                Task { await exportCanvasToPhotos() }
            } label: {
                if isExporting {
                    ProgressView()
                        .tint(.black)
                        .frame(width: 44, height: 16)
                } else {
                    Text("导出")
                        .font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(AppleGlassPillStyle(highlighted: true))
            .disabled(layers.isEmpty || isExporting)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(AppleTheme.studioDeck.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppleTheme.darkHairline).frame(height: 0.5)
        }
    }

    // MARK: - Empty Hint

    private var emptyCanvasHint: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 36))
                .foregroundStyle(.white.opacity(0.55))
            Text("点击底部「添加照片」开始排版")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
            Text("默认画布 \(canvasWidth) × \(canvasHeight) px，照片将自动适配进画布，支持自由拖动、缩放、移出画布外与磁吸对齐。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .padding(20)
        .background(.black.opacity(0.65))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .allowsHitTesting(false)
    }

    // MARK: - Bottom Control Deck

    private var bottomControlDeck: some View {
        VStack(spacing: 10) {
            if let idx = selectedLayerIndex {
                // Selected layer independent Width / Height / Proportional slider + pixel readout (ID-safe bindings)
                let layer = layers[idx]
                let layerID = layer.id
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(CanvasSizeControlMode.allCases) { mode in
                            let isSel = sizeControlMode == mode
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                sizeControlMode = mode
                            } label: {
                                Text(mode.rawValue)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(isSel ? .black : .white.opacity(0.8))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(isSel ? Color.white : AppleTheme.studioChip)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                        Text("\(Int(layer.frame.width.rounded())) × \(Int(layer.frame.height.rounded())) px")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(AppleTheme.cameraGold)
                    }

                    Group {
                        switch sizeControlMode {
                        case .proportional:
                            Slider(
                                value: Binding(
                                    get: { Double(layers.first(where: { $0.id == layerID })?.frame.width ?? 100) },
                                    set: { newW in
                                        guard let i = layers.firstIndex(where: { $0.id == layerID }),
                                              !layers[i].isLocked, !isCanvasLocked else { return }
                                        let clampedW = max(80, min(CGFloat(canvasWidth) * 2.5, CGFloat(newW)))
                                        let ratio = max(layers[i].frame.width / max(layers[i].frame.height, 1), 0.05)
                                        let newH = clampedW / ratio
                                        let midX = layers[i].frame.midX
                                        let midY = layers[i].frame.midY
                                        layers[i].frame = CGRect(
                                            x: midX - clampedW / 2,
                                            y: midY - newH / 2,
                                            width: clampedW,
                                            height: newH
                                        )
                                    }
                                ),
                                in: 80...Double(max(canvasWidth * 2, 1200))
                            )
                        case .widthOnly:
                            Slider(
                                value: Binding(
                                    get: { Double(layers.first(where: { $0.id == layerID })?.frame.width ?? 100) },
                                    set: { newW in
                                        guard let i = layers.firstIndex(where: { $0.id == layerID }),
                                              !layers[i].isLocked, !isCanvasLocked else { return }
                                        let clampedW = max(80, min(CGFloat(canvasWidth) * 2.5, CGFloat(newW)))
                                        let midX = layers[i].frame.midX
                                        layers[i].frame = CGRect(
                                            x: midX - clampedW / 2,
                                            y: layers[i].frame.origin.y,
                                            width: clampedW,
                                            height: layers[i].frame.height
                                        )
                                    }
                                ),
                                in: 80...Double(max(canvasWidth * 2, 1200))
                            )
                        case .heightOnly:
                            Slider(
                                value: Binding(
                                    get: { Double(layers.first(where: { $0.id == layerID })?.frame.height ?? 100) },
                                    set: { newH in
                                        guard let i = layers.firstIndex(where: { $0.id == layerID }),
                                              !layers[i].isLocked, !isCanvasLocked else { return }
                                        let maxH = max(CGFloat(canvasHeight), CGFloat(canvasWidth) * 3.0)
                                        let clampedH = max(80, min(maxH, CGFloat(newH)))
                                        let midY = layers[i].frame.midY
                                        layers[i].frame = CGRect(
                                            x: layers[i].frame.origin.x,
                                            y: midY - clampedH / 2,
                                            width: layers[i].frame.width,
                                            height: clampedH
                                        )
                                    }
                                ),
                                in: 80...Double(max(min(canvasHeight, 5000), 1500))
                            )
                        }
                    }
                    .tint(.white)
                    .disabled(layer.isLocked || isCanvasLocked)
                }
                .padding(.horizontal, 16)

                // 1-tap PS alignment & per-layer lock controls
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            selectedLayerID = nil
                        } label: {
                            Label("完成", systemImage: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(Color.white)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            layers[idx].isLocked.toggle()
                            showToast(layers[idx].isLocked ? "已锁定此图片（防误触）" : "已解锁此图片")
                        } label: {
                            Label(
                                layer.isLocked ? "已锁定" : "锁定此图",
                                systemImage: layer.isLocked ? "lock.fill" : "lock.open"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(layer.isLocked ? .black : .white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(layer.isLocked ? AppleTheme.cameraGold : AppleTheme.studioChip)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        alignChip("恢复原比例", icon: "aspectratio") {
                            guard !layers[idx].isLocked else { return }
                            let w = layers[idx].frame.width
                            layers[idx].frame.size.height = w / max(layers[idx].aspectRatio, 0.05)
                        }
                        alignChip("铺满宽度", icon: "arrow.left.and.right") {
                            guard !layers[idx].isLocked else { return }
                            fitLayerToCanvasWidth(index: idx)
                        }
                        alignChip("左对齐", icon: "align.horizontal.left") {
                            guard !layers[idx].isLocked else { return }
                            layers[idx].frame.origin.x = 0
                        }
                        alignChip("水平居中", icon: "align.horizontal.center") {
                            guard !layers[idx].isLocked else { return }
                            layers[idx].frame.origin.x = (CGFloat(canvasWidth) - layers[idx].frame.width) / 2
                        }
                        alignChip("右对齐", icon: "align.horizontal.right") {
                            guard !layers[idx].isLocked else { return }
                            layers[idx].frame.origin.x = CGFloat(canvasWidth) - layers[idx].frame.width
                        }
                        alignChip("顶对齐", icon: "align.vertical.top") {
                            guard !layers[idx].isLocked else { return }
                            layers[idx].frame.origin.y = 0
                        }
                        alignChip("贴紧上图", icon: "arrow.up.to.line") {
                            guard !layers[idx].isLocked else { return }
                            snapLayerBelowNearestAbove(index: idx)
                        }
                        alignChip("置顶", icon: "square.3.layers.3d.top.filled") {
                            selectAndRaise(layers[idx].id)
                        }
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            let removed = layers[idx]
                            layers.remove(at: idx)
                            try? FileManager.default.removeItem(at: removed.originalURL)
                            if selectedLayerID == removed.id { selectedLayerID = nil }
                        } label: {
                            Label("删除", systemImage: "trash")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(Color.red.opacity(0.85))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                }
            }

            Rectangle()
                .fill(AppleTheme.darkHairline)
                .frame(height: 0.5)

            // Main bottom bar: Add Photos, Canvas Size, Background, Viewport Zoom
            HStack(spacing: 10) {
                PhotosPicker(
                    selection: $selectedPickerItems,
                    maxSelectionCount: 20,
                    matching: .images
                ) {
                    HStack(spacing: 6) {
                        if isImportingPhotos {
                            ProgressView().controlSize(.small).tint(.black)
                        } else {
                            Image(systemName: "plus")
                        }
                        Text("添加照片")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.white)
                    .clipShape(Capsule())
                }

                Button {
                    draftWidthText = "\(canvasWidth)"
                    draftHeightText = "\(canvasHeight)"
                    showCanvasSizeSheet = true
                } label: {
                    Label("画布大小", systemImage: "aspectratio")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(AppleTheme.studioChip)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                if !layers.isEmpty {
                    Button {
                        trimCanvasHeightToContent()
                    } label: {
                        Label("裁去留白", systemImage: "crop")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 9)
                            .background(AppleTheme.studioChip)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                // Viewport zoom cycle (50% / 100% / 150%)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if viewZoom < 0.7 {
                            viewZoom = 1.0
                        } else if viewZoom < 1.25 {
                            viewZoom = 1.5
                        } else {
                            viewZoom = 0.5
                        }
                    }
                } label: {
                    Text("视图 \(Int((viewZoom * 100).rounded()))%")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(AppleTheme.studioChip)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
        }
        .padding(.top, 10)
        .background(AppleTheme.studioDeck.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(AppleTheme.darkHairline).frame(height: 0.5)
        }
    }

    private func alignChip(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.easeOut(duration: 0.14)) {
                action()
            }
        } label: {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(AppleTheme.studioChip)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Drag, Resize & PS Magnetic Snapping

    private func edgeWidthHandle(for layer: CanvasPhotoLayer, displayScale: CGFloat) -> some View {
        Capsule()
            .fill(Color.white)
            .frame(width: 7, height: 28)
            .overlay(Capsule().stroke(AppleTheme.cameraGold, lineWidth: 1.5))
            .shadow(color: .black.opacity(0.45), radius: 3)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .offset(x: 20)
            .highPriorityGesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        guard let idx = layers.firstIndex(where: { $0.id == layer.id }),
                              !layers[idx].isLocked, !isCanvasLocked else { return }
                        let start = resizeStartFrame[layer.id] ?? layers[idx].frame
                        if resizeStartFrame[layer.id] == nil {
                            resizeStartFrame[layer.id] = start
                        }
                        let dxCanvas = value.translation.width / max(displayScale, 0.01)
                        let newW = max(80, min(CGFloat(canvasWidth) * 3.0, start.width + dxCanvas))
                        layers[idx].frame = CGRect(x: start.minX, y: start.minY, width: newW, height: start.height)
                    }
                    .onEnded { _ in
                        resizeStartFrame.removeValue(forKey: layer.id)
                    }
            )
    }

    private func edgeHeightHandle(for layer: CanvasPhotoLayer, displayScale: CGFloat) -> some View {
        Capsule()
            .fill(Color.white)
            .frame(width: 28, height: 7)
            .overlay(Capsule().stroke(AppleTheme.cameraGold, lineWidth: 1.5))
            .shadow(color: .black.opacity(0.45), radius: 3)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .offset(y: 20)
            .highPriorityGesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        guard let idx = layers.firstIndex(where: { $0.id == layer.id }),
                              !layers[idx].isLocked, !isCanvasLocked else { return }
                        let start = resizeStartFrame[layer.id] ?? layers[idx].frame
                        if resizeStartFrame[layer.id] == nil {
                            resizeStartFrame[layer.id] = start
                        }
                        let dyCanvas = value.translation.height / max(displayScale, 0.01)
                        let maxH = max(CGFloat(canvasHeight), CGFloat(canvasWidth) * 3.0)
                        let newH = max(80, min(maxH, start.height + dyCanvas))
                        layers[idx].frame = CGRect(x: start.minX, y: start.minY, width: start.width, height: newH)
                    }
                    .onEnded { _ in
                        resizeStartFrame.removeValue(forKey: layer.id)
                    }
            )
    }

    private func resizeHandle(for layer: CanvasPhotoLayer, displayScale: CGFloat) -> some View {
        Circle()
            .fill(AppleTheme.cameraGold)
            .frame(width: 24, height: 24)
            .overlay {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.black)
            }
            .shadow(color: .black.opacity(0.4), radius: 3)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .offset(x: 16, y: 16)
            .highPriorityGesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        guard let idx = layers.firstIndex(where: { $0.id == layer.id }),
                              !layers[idx].isLocked, !isCanvasLocked else { return }
                        let start = resizeStartFrame[layer.id] ?? layers[idx].frame
                        if resizeStartFrame[layer.id] == nil {
                            resizeStartFrame[layer.id] = start
                        }
                        let dxCanvas = value.translation.width / max(displayScale, 0.01)
                        let newW = max(80, min(CGFloat(canvasWidth) * 3.0, start.width + dxCanvas))
                        let ratio = max(start.width / max(start.height, 1), 0.05)
                        let newH = newW / ratio
                        layers[idx].frame = CGRect(x: start.minX, y: start.minY, width: newW, height: newH)
                    }
                    .onEnded { _ in
                        resizeStartFrame.removeValue(forKey: layer.id)
                    }
            )
    }

    private func layerDragGesture(for layer: CanvasPhotoLayer, displayScale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                guard let idx = layers.firstIndex(where: { $0.id == layer.id }),
                      !layers[idx].isLocked, !isCanvasLocked else { return }
                if selectedLayerID != layer.id {
                    selectAndRaise(layer.id)
                }
                let start = dragStartFrame[layer.id] ?? layers[idx].frame
                if dragStartFrame[layer.id] == nil {
                    dragStartFrame[layer.id] = start
                }
                let dxCanvas = value.translation.width / max(displayScale, 0.01)
                let dyCanvas = value.translation.height / max(displayScale, 0.01)

                var proposed = CGRect(
                    x: start.origin.x + dxCanvas,
                    y: start.origin.y + dyCanvas,
                    width: start.width,
                    height: start.height
                )

                if snapEnabled {
                    let threshold = max(14, 14 / max(displayScale, 0.05))
                    let (snapped, guides) = computeMagneticSnap(
                        proposed: proposed,
                        excludingID: layer.id,
                        threshold: threshold
                    )
                    proposed = snapped
                    activeGuides = guides
                } else {
                    activeGuides = []
                }

                // Intentionally NOT clamped to canvas bounds: allows dragging outside canvas like Photoshop!
                layers[idx].frame = proposed
            }
            .onEnded { _ in
                dragStartFrame.removeValue(forKey: layer.id)
                activeGuides = []
            }
    }

    private func layerPinchGesture(for layer: CanvasPhotoLayer) -> some Gesture {
        MagnificationGesture()
            .onChanged { scale in
                guard let idx = layers.firstIndex(where: { $0.id == layer.id }),
                      !layers[idx].isLocked, !isCanvasLocked else { return }
                let start = pinchStartFrame[layer.id] ?? layers[idx].frame
                if pinchStartFrame[layer.id] == nil {
                    pinchStartFrame[layer.id] = start
                }
                let newW = max(80, min(CGFloat(canvasWidth) * 3.0, start.width * scale))
                let ratio = max(start.width / max(start.height, 1), 0.05)
                let newH = newW / ratio
                layers[idx].frame = CGRect(
                    x: start.midX - newW / 2,
                    y: start.midY - newH / 2,
                    width: newW,
                    height: newH
                )
            }
            .onEnded { _ in
                pinchStartFrame.removeValue(forKey: layer.id)
            }
    }

    /// Computes magnetic snapping against canvas edges/center AND every other photo's edges/centers.
    private func computeMagneticSnap(
        proposed: CGRect,
        excludingID: UUID,
        threshold: CGFloat
    ) -> (CGRect, [CanvasSnapGuide]) {
        var result = proposed
        var guides: [CanvasSnapGuide] = []

        let cw = CGFloat(canvasWidth)
        let ch = CGFloat(canvasHeight)

        // Candidate vertical lines (X coordinates): canvas edges/center + other photos' left/center/right
        var xTargets: [(coord: CGFloat, isCanvas: Bool)] = [
            (0, true),
            (cw / 2, true),
            (cw, true)
        ]
        var yTargets: [(coord: CGFloat, isCanvas: Bool)] = [
            (0, true),
            (ch / 2, true),
            (ch, true)
        ]

        for other in layers where other.id != excludingID {
            xTargets.append((other.frame.minX, false))
            xTargets.append((other.frame.midX, false))
            xTargets.append((other.frame.maxX, false))
            yTargets.append((other.frame.minY, false))
            yTargets.append((other.frame.midY, false))
            yTargets.append((other.frame.maxY, false))
        }

        // Find best X snap across dragged layer's left / center / right edges
        let draggedXAnchors: [(edgeVal: CGFloat, originOffset: CGFloat)] = [
            (proposed.minX, 0),
            (proposed.midX, -proposed.width / 2),
            (proposed.maxX, -proposed.width)
        ]
        var bestXDist = threshold
        var bestXMatch: (originX: CGFloat, guideCoord: CGFloat, isCanvas: Bool)?
        for anchor in draggedXAnchors {
            for target in xTargets {
                let d = abs(anchor.edgeVal - target.coord)
                if d < bestXDist {
                    bestXDist = d
                    bestXMatch = (target.coord + anchor.originOffset, target.coord, target.isCanvas)
                }
            }
        }
        if let match = bestXMatch {
            result.origin.x = match.originX
            guides.append(CanvasSnapGuide(axis: .vertical, coordinate: match.guideCoord, isCanvasGuide: match.isCanvas))
        }

        // Find best Y snap across dragged layer's top / center / bottom edges
        let draggedYAnchors: [(edgeVal: CGFloat, originOffset: CGFloat)] = [
            (proposed.minY, 0),
            (proposed.midY, -proposed.height / 2),
            (proposed.maxY, -proposed.height)
        ]
        var bestYDist = threshold
        var bestYMatch: (originY: CGFloat, guideCoord: CGFloat, isCanvas: Bool)?
        for anchor in draggedYAnchors {
            for target in yTargets {
                let d = abs(anchor.edgeVal - target.coord)
                if d < bestYDist {
                    bestYDist = d
                    bestYMatch = (target.coord + anchor.originOffset, target.coord, target.isCanvas)
                }
            }
        }
        if let match = bestYMatch {
            result.origin.y = match.originY
            guides.append(CanvasSnapGuide(axis: .horizontal, coordinate: match.guideCoord, isCanvasGuide: match.isCanvas))
        }

        return (result, guides)
    }

    private func selectAndRaise(_ id: UUID) {
        selectedLayerID = id
        if let idx = layers.firstIndex(where: { $0.id == id }) {
            nextZIndex += 1
            layers[idx].zIndex = nextZIndex
        }
    }

    private func trimCanvasHeightToContent() {
        guard !layers.isEmpty else { return }
        let maxBottom = layers.map { $0.frame.maxY }.max() ?? CGFloat(canvasHeight)
        let trimmedH = max(200, min(20000, Int(ceil(maxBottom))))
        guard canvasWidth * trimmedH <= CanvasFullResExporter.maxSafePixels else {
            showToast("内容高度超过 6000 万像素上限")
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        canvasHeight = trimmedH
        showToast("已按图片内容裁去留白：\(canvasWidth) × \(trimmedH) px")
    }

    private func fitLayerToCanvasWidth(index idx: Int) {
        let cw = CGFloat(canvasWidth)
        let newH = cw / max(layers[idx].aspectRatio, 0.05)
        layers[idx].frame = CGRect(x: 0, y: layers[idx].frame.origin.y, width: cw, height: newH)
    }

    private func snapLayerBelowNearestAbove(index idx: Int) {
        let current = layers[idx]
        let above = layers
            .filter { $0.id != current.id && $0.frame.maxY <= current.frame.midY }
            .max(by: { $0.frame.maxY < $1.frame.maxY })
        if let above {
            layers[idx].frame.origin.y = above.frame.maxY
            layers[idx].frame.origin.x = above.frame.minX
        } else {
            layers[idx].frame.origin.y = 0
        }
    }

    // MARK: - Canvas Size & Background Sheet

    private var canvasSizeConfigSheet: some View {
        NavigationStack {
            Form {
                Section("自定义画布尺寸（像素 px）") {
                    HStack {
                        Text("宽度")
                        Spacer()
                        TextField("1000", text: $draftWidthText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 110)
                        Text("px").foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("高度")
                        Spacer()
                        TextField("10000", text: $draftHeightText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 110)
                        Text("px").foregroundStyle(.secondary)
                    }
                }

                Section("常用预设") {
                    ForEach(CanvasSizePreset.all) { preset in
                        Button {
                            draftWidthText = "\(preset.width)"
                            draftHeightText = "\(preset.height)"
                        } label: {
                            HStack {
                                Text(preset.title)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text("\(preset.width) × \(preset.height) px")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("画布底色") {
                    Picker("底色", selection: $backgroundPreset) {
                        ForEach(CanvasBackgroundPreset.allCases) { bg in
                            Text(bg.rawValue).tag(bg)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("画布设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showCanvasSizeSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        let w = max(200, min(8000, Int(draftWidthText) ?? canvasWidth))
                        let h = max(200, min(20000, Int(draftHeightText) ?? canvasHeight))
                        if w * h > CanvasFullResExporter.maxSafePixels {
                            showToast("尺寸超过 6000 万像素安全上限，已自动限制")
                            return
                        }
                        canvasWidth = w
                        canvasHeight = h
                        showCanvasSizeSheet = false
                        showToast("画布已调整为 \(w) × \(h) px")
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    // MARK: - Import & Export

    @MainActor
    private func importPickedPhotos(_ items: [PhotosPickerItem]) async {
        isImportingPhotos = true
        defer { isImportingPhotos = false }
        try? FileManager.default.createDirectory(at: Self.canvasCacheDir, withIntermediateDirectories: true)

        var addedCount = 0
        var lastAddedID: UUID?
        for item in items {
            do {
                let fileURL: URL
                if let transferred = try await item.loadTransferable(type: PickedCanvasImageFile.self) {
                    fileURL = transferred.url
                } else if let data = try await item.loadTransferable(type: Data.self) {
                    let fallbackURL = Self.canvasCacheDir.appendingPathComponent("\(UUID().uuidString).jpg")
                    try await Task.detached(priority: .userInitiated) {
                        try data.write(to: fallbackURL, options: .atomic)
                    }.value
                    fileURL = fallbackURL
                } else {
                    continue
                }

                let proxy: UIImage? = await Task.detached(priority: .userInitiated) {
                    CanvasFullResExporter.loadDownsampledImage(at: fileURL, maxPixel: 1400)
                }.value
                guard let preview = proxy, preview.size.height > 0 else { continue }

                let aspect = preview.size.width / preview.size.height
                let cw = CGFloat(canvasWidth)
                let ch = CGFloat(canvasHeight)

                // Auto-fit photo cleanly into the canvas and stack below the lowest existing photo
                var fitW = cw
                var fitH = fitW / max(aspect, 0.05)
                if fitH > ch {
                    fitH = ch
                    fitW = fitH * aspect
                }
                let startY = layers.map { $0.frame.maxY }.max() ?? 0
                let originX = (cw - fitW) / 2
                let originY = startY

                nextZIndex += 1
                let layer = CanvasPhotoLayer(
                    id: UUID(),
                    originalURL: fileURL,
                    previewImage: preview,
                    aspectRatio: aspect,
                    frame: CGRect(x: originX, y: originY, width: fitW, height: fitH),
                    zIndex: nextZIndex
                )
                layers.append(layer)
                lastAddedID = layer.id
                addedCount += 1
            } catch {
                continue
            }
        }

        if addedCount == 1, let lastAddedID {
            selectedLayerID = lastAddedID
        } else if addedCount > 1 {
            // Keep unselected on multi-import so the user can immediately scroll the tall canvas without accidental drags
            selectedLayerID = nil
        }

        if addedCount > 0 {
            showToast("已放入 \(addedCount) 张照片并自动适配画布")
        }
    }

    @MainActor
    private func exportCanvasToPhotos() async {
        guard !layers.isEmpty else { return }
        isExporting = true
        defer { isExporting = false }
        showToast("正在合成 \(canvasWidth) × \(canvasHeight) px 全分辨率画布...")

        let size = CGSize(width: canvasWidth, height: canvasHeight)
        let bg = backgroundPreset.uiColor
        let snapshot = layers

        do {
            let exported = try await Task.detached(priority: .userInitiated) {
                try CanvasFullResExporter.renderJPEGFile(canvasSize: size, background: bg, layers: snapshot, quality: 0.93)
            }.value
            defer { try? FileManager.default.removeItem(at: exported.url) }

            let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard auth == .authorized || auth == .limited else {
                showToast("未获得「照片」写入权限，请在系统设置中开启")
                return
            }
            let fileURL = exported.url
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                let opts = PHAssetResourceCreationOptions()
                opts.shouldMoveFile = true
                req.addResource(with: .photo, fileURL: fileURL, options: opts)
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            let mb = String(format: "%.1f MB", Double(exported.byteCount) / (1024 * 1024))
            showToast("已导出 \(canvasWidth)×\(canvasHeight) px 到相册（\(mb)）")
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            showToast("导出失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    private func showToast(_ text: String) {
        let token = UUID()
        toastToken = token
        withAnimation { toastText = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if toastToken == token {
                withAnimation { toastText = nil }
            }
        }
    }
}

private struct ConditionalClipModifier: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.clipShape(Rectangle())
        } else {
            content
        }
    }
}
#endif
