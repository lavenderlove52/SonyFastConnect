#if os(iOS) && canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import Photos
import CoreLocation
import UniformTypeIdentifiers
import SonyProtocolCore

/// In-memory recipe clipboard for 1-tap Copy/Paste grading across photos in the same session.
@MainActor
final class RAWGradingClipboard {
    static let shared = RAWGradingClipboard()
    var savedAdjustments: RAWGradingAdjustments?
    var savedLUT: ParsedCubeLUT?
}

/// Source for launching the ARW / Photo Color Grading Studio.
enum RAWEditorSource: Identifiable {
    case cameraItem(CameraMediaItem, any SonyCameraClient)
    case localFile(URL)

    var id: String {
        switch self {
        case .cameraItem(let item, _): return "cam:\(item.uniqueKey)"
        case .localFile(let url):      return "file:\(url.path)"
        }
    }

    var displayTitle: String {
        switch self {
        case .cameraItem(let item, _): return item.displayFileName
        case .localFile(let url):      return url.lastPathComponent
        }
    }
}

private enum EditorCategory: String, CaseIterable, Identifiable {
    case presets = "预设"
    case light = "光效"
    case color = "颜色"
    case hsl = "混合"
    case effects = "效果"
    case detail = "细节"
    case text = "贴纸"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .presets: return "wand.and.stars"
        case .light:   return "sun.max"
        case .color:   return "paintpalette"
        case .hsl:     return "circle.hexagongrid"
        case .effects: return "sparkles"
        case .detail:  return "aqi.medium"
        case .text:    return "textformat"
        }
    }
}

private enum StickerAdjustParam: String, CaseIterable, Identifiable {
    case scale = "大小"
    case rotation = "旋转"
    case opacity = "透明度"

    var id: String { rawValue }
}

private enum GradingParam: String, CaseIterable, Identifiable {
    // 光效 (Lightroom Light)
    case exposure, contrast, highlights, shadows, whites, blacks
    // 颜色 (Lightroom Color)
    case temperature, tint, vibrance, saturation
    // 效果 (Lightroom Effects)
    case vignette, fade
    // 细节 (Lightroom Detail)
    case sharpness, luminanceNR, noiseDetail, colorNR

    var id: String { rawValue }

    var title: String {
        switch self {
        case .exposure:    return "曝光度"
        case .contrast:    return "对比度"
        case .highlights:  return "高光"
        case .shadows:     return "阴影"
        case .whites:      return "白色色阶"
        case .blacks:      return "黑色色阶"
        case .temperature: return "色温"
        case .tint:        return "色调"
        case .vibrance:    return "自然饱和度"
        case .saturation:  return "饱和度"
        case .vignette:    return "暗角"
        case .fade:        return "胶片褪色"
        case .sharpness:   return "锐化"
        case .luminanceNR: return "明度降噪"
        case .noiseDetail: return "细节保留"
        case .colorNR:     return "减少杂色"
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .exposure:    return -3.0...3.0
        case .contrast:    return 0.5...1.5
        case .highlights:  return -1.0...1.0
        case .shadows:     return -1.0...1.0
        case .whites:      return -1.0...1.0
        case .blacks:      return -1.0...1.0
        case .temperature: return -100...100
        case .tint:        return -100...100
        case .vibrance:    return -1.0...1.0
        case .saturation:  return 0.0...2.0
        case .vignette:    return 0.0...1.5
        case .fade:        return 0.0...0.30
        case .sharpness:   return 0.0...1.5
        case .luminanceNR: return 0.0...1.0
        case .noiseDetail: return 0.0...1.0
        case .colorNR:     return 0.0...1.0
        }
    }

    var defaultValue: Double {
        switch self {
        case .contrast, .saturation: return 1.0
        case .noiseDetail:           return 0.5
        default:                     return 0.0
        }
    }

    static func params(for category: EditorCategory) -> [GradingParam] {
        switch category {
        case .light:   return [.exposure, .contrast, .highlights, .shadows, .whites, .blacks]
        case .color:   return [.temperature, .tint, .vibrance, .saturation]
        case .effects: return [.vignette, .fade]
        case .detail:  return [.sharpness, .luminanceNR, .noiseDetail, .colorNR]
        case .presets, .hsl, .text: return []
        }
    }

    func value(in adj: RAWGradingAdjustments) -> Double {
        switch self {
        case .exposure:    return adj.exposure
        case .contrast:    return adj.contrast
        case .highlights:  return adj.highlights
        case .shadows:     return adj.shadows
        case .whites:      return adj.whites
        case .blacks:      return adj.blacks
        case .temperature: return adj.temperature
        case .tint:        return adj.tint
        case .vibrance:    return adj.vibrance
        case .saturation:  return adj.saturation
        case .vignette:    return adj.vignette
        case .fade:        return adj.fade
        case .sharpness:   return adj.sharpness
        case .luminanceNR: return adj.luminanceNR
        case .noiseDetail: return adj.noiseDetail
        case .colorNR:     return adj.colorNR
        }
    }

    func setValue(_ v: Double, in adj: inout RAWGradingAdjustments) {
        switch self {
        case .exposure:    adj.exposure = v
        case .contrast:    adj.contrast = v
        case .highlights:  adj.highlights = v
        case .shadows:     adj.shadows = v
        case .whites:      adj.whites = v
        case .blacks:      adj.blacks = v
        case .temperature: adj.temperature = v
        case .tint:        adj.tint = v
        case .vibrance:    adj.vibrance = v
        case .saturation:  adj.saturation = v
        case .vignette:    adj.vignette = v
        case .fade:        adj.fade = v
        case .sharpness:   adj.sharpness = v
        case .luminanceNR: adj.luminanceNR = v
        case .noiseDetail: adj.noiseDetail = v
        case .colorNR:     adj.colorNR = v
        }
    }

    func isModified(in adj: RAWGradingAdjustments) -> Bool {
        abs(value(in: adj) - defaultValue) > 0.005
    }

    func formattedValue(in adj: RAWGradingAdjustments) -> String {
        let v = value(in: adj)
        switch self {
        case .exposure:
            return String(format: "%+.2f", v)
        case .contrast:
            return String(format: "%+.0f", (v - 1.0) * 100)
        case .highlights, .shadows, .whites, .blacks, .vibrance:
            return String(format: "%+.0f", v * 100)
        case .temperature, .tint:
            return String(format: "%+.0f", v)
        case .saturation:
            return String(format: "%+.0f", (v - 1.0) * 100)
        case .vignette, .sharpness:
            return "\(Int((v * 100).rounded()))"
        case .fade:
            return "\(Int((v / 0.30 * 100).rounded()))"
        case .luminanceNR, .noiseDetail, .colorNR:
            return "\(Int((v * 100).rounded()))"
        }
    }
}

private enum HSLComponent: String, CaseIterable, Identifiable {
    case hue = "色相"
    case saturation = "饱和度"
    case luminance = "明亮度"

    var id: String { rawValue }
}

/// Dark-room 14-bit Sony ARW & JPEG Color Grading Studio powered by LibRaw + Metal CoreImage.
struct RAWColorEditorView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage(AppPrefs.thermalSaverMode) private var thermalSaverMode: Bool = false

    let source: RAWEditorSource
    let gpsLocation: CLLocation?
    let onClose: () -> Void

    @State private var engine = RAWColorGradingEngine()
    @ObservedObject private var lutStore = LUTLibraryStore.shared
    @State private var metadata: RAWPhotoMetadata?
    @State private var previewImage: UIImage?
    @State private var originalImage: UIImage?
    @State private var rgbHistogram: RGBHistogramBins?

    @State private var adjustments: RAWGradingAdjustments = .neutral
    @State private var activePreset: RAWColorPreset = .original
    @State private var activeLUT: ParsedCubeLUT?
    @State private var activeLUTID: String?
    @State private var exportWatermarkConfig: ExportWatermarkConfig = ExportWatermarkConfig.load()
    @State private var showWatermarkSheet: Bool = false
    @State private var selectedCategory: EditorCategory = .light
    @State private var selectedParam: GradingParam = .exposure
    @State private var selectedHSLChannel: HSLColorChannel = .red
    @State private var selectedHSLComponent: HSLComponent = .hue
    @State private var showHistogram: Bool = true
    @State private var isComparingOriginal: Bool = false

    @State private var zoomScale: CGFloat = 1
    @State private var lastZoomScale: CGFloat = 1
    @State private var panOffset: CGSize = .zero
    @State private var lastPanOffset: CGSize = .zero
    @State private var compareDelayTask: Task<Void, Never>?
    @GestureState private var isPinching: Bool = false
    @GestureState private var isCanvasDragging: Bool = false
    @State private var panStartTranslation: CGSize?

    @State private var loadingStage: String? = "正在准备图像..."
    @State private var errorMessage: String?
    @State private var isExporting: Bool = false
    @State private var toastText: String?
    @State private var toastToken: UUID = UUID()
    @State private var showLUTImporter: Bool = false
    @State private var loadTask: Task<Void, Never>?
    @State private var loadToken: UUID = UUID()
    @State private var loadedSourceID: String?
    @State private var renderTask: Task<Void, Never>?

    // Text & Apple Emoji Stickers
    @State private var overlays: [PhotoOverlayItem] = []
    @State private var selectedOverlayID: UUID?
    @State private var activeStickerParam: StickerAdjustParam = .scale
    @State private var showTextInputSheet: Bool = false
    @State private var editingOverlayID: UUID?
    @State private var draftText: String = ""
    @State private var showEmojiSheet: Bool = false
    @State private var selectedEmojiCategoryID: String = AppleEmojiCategory.all[0].id
    @State private var customEmojiInput: String = ""
    @State private var dragStartPos: [UUID: CGPoint] = [:]
    @State private var pinchStartScale: [UUID: CGFloat] = [:]
    @State private var rotateStartDeg: [UUID: Double] = [:]

    var body: some View {
        VStack(spacing: 0) {
            topToolbar

            if horizontalSizeClass == .regular {
                HStack(spacing: 0) {
                    editorPreviewCanvas
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if previewImage != nil {
                        Rectangle()
                            .fill(AppleTheme.darkHairline)
                            .frame(width: 0.5)
                        iPadGradingInspector
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                editorPreviewCanvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if previewImage != nil {
                    gradingDeck
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            startLoading(force: false)
        }
        .onChange(of: source.id) { _ in
            startLoading(force: true)
        }
        .onChange(of: adjustments) { _ in
            scheduleRender()
        }
        .onChange(of: activeLUT) { _ in
            scheduleRender()
        }
        .onChange(of: isCanvasDragging) { dragging in
            if !dragging {
                panStartTranslation = nil
                cancelCompareHold()
            }
        }
        .onDisappear {
            cancelCompareHold()
            loadTask?.cancel()
            loadTask = nil
            renderTask?.cancel()
        }
        .fileImporter(
            isPresented: $showLUTImporter,
            allowedContentTypes: [UTType(filenameExtension: "cube"), .plainText, .data].compactMap { $0 },
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    let stored = try lutStore.importLUT(from: url)
                    Task {
                        do {
                            let lut = try await Task.detached(priority: .userInitiated) {
                                try ParsedCubeLUT.parse(from: stored.fileURL)
                            }.value
                            activeLUTID = stored.id
                            activeLUT = lut
                            showToast("已导入并保存 LUT：\(stored.name) (\(lut.dimension)³)")
                        } catch {
                            showToast(error.localizedDescription)
                        }
                    }
                } catch {
                    showToast(error.localizedDescription)
                }
            case .failure(let err):
                showToast("选择 LUT 失败：\(err.localizedDescription)")
            }
        }
        .sheet(isPresented: $showTextInputSheet) {
            textInputSheet
                .presentationDetents([.medium])
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showEmojiSheet) {
            emojiPickerSheet
                .presentationDetents([.medium, .large])
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showWatermarkSheet) {
            ExportWatermarkSettingsSheet(
                config: $exportWatermarkConfig,
                onDismiss: { showWatermarkSheet = false }
            )
            .presentationDetents([.medium])
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Preview Canvas & iPad Side Inspector

    private var editorPreviewCanvas: some View {
        ZStack {
            if let displayImg = isComparingOriginal ? (originalImage ?? previewImage) : previewImage {
                GeometryReader { geo in
                    let fitted = fittedImageSize(displayImg, in: geo.size)
                    ZStack {
                        Image(uiImage: displayImg)
                            .resizable()
                            .scaledToFit()
                            .frame(width: fitted.width, height: fitted.height)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selectedOverlayID != nil {
                                    selectedOverlayID = nil
                                }
                            }
                            .gesture(panOrCompareGesture(fitted: fitted, container: geo.size))
                            .simultaneousGesture(zoomGesture(fitted: fitted, container: geo.size))
                            .simultaneousGesture(doubleTapZoomGesture)

                        if !isComparingOriginal && fitted.width > 0 && fitted.height > 0 {
                            ForEach(overlays) { item in
                                let isSelected = (selectedOverlayID == item.id)
                                PhotoOverlayStickerView(
                                    item: item,
                                    referenceSize: fitted,
                                    isSelected: isSelected
                                )
                                .contentShape(Rectangle())
                                .position(
                                    x: item.normalizedPosition.x * fitted.width,
                                    y: item.normalizedPosition.y * fitted.height
                                )
                                .onTapGesture(count: 2) {
                                    selectedOverlayID = item.id
                                    if item.kind == .text {
                                        editingOverlayID = item.id
                                        draftText = item.content
                                        showTextInputSheet = true
                                    }
                                }
                                .onTapGesture {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    selectedOverlayID = item.id
                                    if selectedCategory != .text {
                                        selectedCategory = .text
                                    }
                                }
                                .gesture(stickerDragGesture(for: item, fitted: fitted))
                                .simultaneousGesture(stickerPinchGesture(for: item))
                                .simultaneousGesture(stickerRotateGesture(for: item))
                            }
                        }
                    }
                    .frame(width: fitted.width, height: fitted.height)
                    .scaleEffect(zoomScale)
                    .offset(panOffset)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                }
            } else if let err = errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(AppleTheme.cameraGold)
                    Text(err)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("重试") {
                        startLoading(force: true)
                    }
                    .buttonStyle(AppleGlassPillStyle(highlighted: true))
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                        .scaleEffect(1.2)
                        .tint(.white)
                    Text(loadingStage ?? "正在解码...")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                }
            }

            // Top-left Before/After badge & Top-right Live Histogram
            VStack {
                HStack(alignment: .top) {
                    if isComparingOriginal {
                        Text("原图")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(AppleTheme.cameraGold)
                            .clipShape(Capsule())
                    } else if previewImage != nil && zoomScale <= 1.005 {
                        Text("长按对比原图")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.55))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.45))
                            .clipShape(Capsule())
                    }
                    Spacer()
                    if showHistogram, let rgbHistogram {
                        EditorHistogramView(histogram: rgbHistogram)
                            .frame(width: 112, height: 42)
                            .padding(5)
                            .background(.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                Spacer()
                if let toast = toastText {
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.78))
                        .clipShape(Capsule())
                        .padding(.bottom, 10)
                        .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Lightroom iPad-style right inspector panel shown when `horizontalSizeClass == .regular`.
    private var iPadGradingInspector: some View {
        VStack(spacing: 0) {
            categoryIconBar
                .padding(.top, 6)
            Rectangle()
                .fill(AppleTheme.darkHairline)
                .frame(height: 0.5)
            ScrollView(.vertical, showsIndicators: false) {
                Group {
                    switch selectedCategory {
                    case .presets:
                        presetsPanel
                    case .hsl:
                        hslPanel
                    case .text:
                        stickerPanel
                    case .light, .color, .effects, .detail:
                        singleSliderPanel(for: selectedCategory)
                    }
                }
                .padding(.vertical, 14)
            }
        }
        .frame(width: 340)
        .background(AppleTheme.studioDeck)
    }

    // MARK: - Top Toolbar

    private var topToolbar: some View {
        HStack(spacing: 10) {
            Button { onClose() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(AppleCircleIconStyle())

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(source.displayTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let badge = metadata?.badgeText {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(metadata?.isLibRaw14Bit == true ? AppleTheme.cameraGold : Color.white.opacity(0.6))
                                .frame(width: 5, height: 5)
                            Text(badge)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.10))
                        .clipShape(Capsule())
                    }
                }
                if let exif = metadata?.exifSummary, !exif.isEmpty {
                    Text(exif)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }

            Spacer()

            Menu {
                Button {
                    showWatermarkSheet = true
                } label: {
                    Label(
                        exportWatermarkConfig.isActive
                            ? "导出边框/水印（\(exportWatermarkConfig.borderStyle.rawValue)）"
                            : "导出边框与水印",
                        systemImage: exportWatermarkConfig.isActive ? "photo.artframe" : "rectangle.dashed"
                    )
                }
                Button {
                    showHistogram.toggle()
                    if showHistogram && rgbHistogram == nil {
                        scheduleRender()
                    }
                } label: {
                    Label(showHistogram ? "隐藏直方图" : "显示直方图", systemImage: "chart.bar.xaxis")
                }
                Button {
                    RAWGradingClipboard.shared.savedAdjustments = adjustments
                    RAWGradingClipboard.shared.savedLUT = activeLUT
                    showToast("已复制当前调色参数")
                } label: {
                    Label("复制调色参数", systemImage: "doc.on.doc")
                }
                if let copied = RAWGradingClipboard.shared.savedAdjustments {
                    Button {
                        adjustments = copied
                        activeLUT = RAWGradingClipboard.shared.savedLUT
                        showToast("已粘贴调色参数")
                    } label: {
                        Label("粘贴调色参数", systemImage: "doc.on.clipboard")
                    }
                }
                Divider()
                Button(role: .destructive) {
                    adjustments = .neutral
                    activePreset = .original
                    activeLUT = nil
                    overlays.removeAll()
                    selectedOverlayID = nil
                    showToast("已重置全部参数与贴纸")
                } label: {
                    Label("重置为原片", systemImage: "arrow.counterclockwise")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.12))
                    .clipShape(Circle())
            }

            Button {
                Task { await exportToPhotos() }
            } label: {
                if isExporting {
                    ProgressView()
                        .tint(.black)
                        .frame(width: 56, height: 16)
                } else {
                    Text("保存")
                        .font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(AppleGlassPillStyle(highlighted: true))
            .disabled(previewImage == nil || isExporting)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(AppleTheme.studioDeck.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppleTheme.darkHairline).frame(height: 0.5)
        }
    }

    // MARK: - Preview Zoom & Pan

    private func panOrCompareGesture(fitted: CGSize, container: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isCanvasDragging) { _, state, _ in
                state = true
            }
            .onChanged { value in
                guard !isPinching else {
                    cancelCompareHold()
                    panStartTranslation = nil
                    return
                }
                if zoomScale > 1.005 {
                    cancelCompareHold()
                    let anchor = panStartTranslation ?? value.translation
                    if panStartTranslation == nil {
                        panStartTranslation = value.translation
                    }
                    let dx = value.translation.width - anchor.width
                    let dy = value.translation.height - anchor.height
                    panOffset = clampedPanOffset(
                        CGSize(width: lastPanOffset.width + dx, height: lastPanOffset.height + dy),
                        fitted: fitted,
                        container: container,
                        scale: zoomScale
                    )
                } else {
                    let dist = hypot(value.translation.width, value.translation.height)
                    if dist > 10 {
                        cancelCompareHold()
                    } else {
                        beginCompareAfterHold()
                    }
                }
            }
            .onEnded { _ in
                panStartTranslation = nil
                if zoomScale > 1.005 {
                    lastPanOffset = panOffset
                } else {
                    cancelCompareHold()
                }
            }
    }

    // A short hold arms the compare view; taps and pinch starts never flash the original.
    private func beginCompareAfterHold() {
        guard compareDelayTask == nil, !isComparingOriginal else { return }
        compareDelayTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, isCanvasDragging, !isPinching else { return }
            isComparingOriginal = true
            compareDelayTask = nil
        }
    }

    private func cancelCompareHold() {
        compareDelayTask?.cancel()
        compareDelayTask = nil
        if isComparingOriginal {
            isComparingOriginal = false
        }
    }

    private func zoomGesture(fitted: CGSize, container: CGSize) -> some Gesture {
        MagnificationGesture()
            .updating($isPinching) { _, state, _ in
                state = true
            }
            .onChanged { scale in
                cancelCompareHold()
                if panStartTranslation != nil {
                    lastPanOffset = panOffset
                    panStartTranslation = nil
                }
                zoomScale = min(max(lastZoomScale * scale, 1), 6)
            }
            .onEnded { _ in
                panStartTranslation = nil
                lastZoomScale = zoomScale
                if zoomScale <= 1.005 {
                    zoomScale = 1
                    panOffset = .zero
                    lastPanOffset = .zero
                } else {
                    panOffset = clampedPanOffset(panOffset, fitted: fitted, container: container, scale: zoomScale)
                    lastPanOffset = panOffset
                }
            }
    }

    private var doubleTapZoomGesture: some Gesture {
        TapGesture(count: 2).onEnded {
            withAnimation(.easeInOut(duration: 0.22)) {
                if zoomScale > 1.005 {
                    zoomScale = 1
                } else {
                    zoomScale = 2.5
                }
                panOffset = .zero
                lastZoomScale = zoomScale
                lastPanOffset = .zero
            }
        }
    }

    private func fittedImageSize(_ image: UIImage, in container: CGSize) -> CGSize {
        guard image.size.width > 0, image.size.height > 0,
              container.width > 0, container.height > 0 else { return .zero }
        let scale = min(container.width / image.size.width, container.height / image.size.height)
        return CGSize(width: image.size.width * scale, height: image.size.height * scale)
    }

    private func clampedPanOffset(_ proposed: CGSize, fitted: CGSize, container: CGSize, scale: CGFloat) -> CGSize {
        let maxX = max(0, (fitted.width * scale - container.width) / 2)
        let maxY = max(0, (fitted.height * scale - container.height) / 2)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }

    // MARK: - Bottom Lightroom Grading Deck

    private var gradingDeck: some View {
        VStack(spacing: 0) {
            // Active tool control area
            Group {
                switch selectedCategory {
                case .presets:
                    presetsPanel
                case .hsl:
                    hslPanel
                case .text:
                    stickerPanel
                case .light, .color, .effects, .detail:
                    singleSliderPanel(for: selectedCategory)
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 8)

            Rectangle()
                .fill(AppleTheme.darkHairline)
                .frame(height: 0.5)

            // Bottom Lightroom-style category dock
            categoryIconBar
        }
        .background(AppleTheme.studioDeck.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(AppleTheme.darkHairline).frame(height: 0.5)
        }
    }

    private var categoryIconBar: some View {
        HStack(spacing: 0) {
            ForEach(EditorCategory.allCases) { category in
                let isSelected = selectedCategory == category
                let hasEdits = categoryHasEdits(category)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedCategory = category
                    if let first = GradingParam.params(for: category).first,
                       !GradingParam.params(for: category).contains(selectedParam) {
                        selectedParam = first
                    }
                } label: {
                    VStack(spacing: 4) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: category.icon)
                                .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                                .frame(width: 24, height: 20)
                            if hasEdits {
                                Circle()
                                    .fill(AppleTheme.cameraGold)
                                    .frame(width: 4.5, height: 4.5)
                                    .offset(x: 3, y: -1)
                            }
                        }
                        Text(category.rawValue)
                            .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
                    }
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.45))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 4)
    }

    private func categoryHasEdits(_ category: EditorCategory) -> Bool {
        switch category {
        case .presets:
            return activePreset != .original || activeLUT != nil
        case .hsl:
            return !adjustments.hsl.isNeutral
        case .text:
            return !overlays.isEmpty
        case .light, .color, .effects, .detail:
            return GradingParam.params(for: category).contains { $0.isModified(in: adjustments) }
        }
    }

    // MARK: - Text & Apple Emoji Sticker Panel + Gestures

    private var selectedOverlayIndex: Int? {
        guard let id = selectedOverlayID else { return nil }
        return overlays.firstIndex(where: { $0.id == id })
    }

    private func stickerDragGesture(for item: PhotoOverlayItem, fitted: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard fitted.width > 0, fitted.height > 0,
                      let idx = overlays.firstIndex(where: { $0.id == item.id }) else { return }
                if selectedOverlayID != item.id {
                    selectedOverlayID = item.id
                }
                let start = dragStartPos[item.id] ?? overlays[idx].normalizedPosition
                if dragStartPos[item.id] == nil {
                    dragStartPos[item.id] = start
                }
                let dx = value.translation.width / fitted.width
                let dy = value.translation.height / fitted.height
                overlays[idx].normalizedPosition = CGPoint(
                    x: min(max(start.x + dx, 0.04), 0.96),
                    y: min(max(start.y + dy, 0.04), 0.96)
                )
            }
            .onEnded { _ in
                dragStartPos.removeValue(forKey: item.id)
            }
    }

    private func stickerPinchGesture(for item: PhotoOverlayItem) -> some Gesture {
        MagnificationGesture()
            .onChanged { scale in
                guard let idx = overlays.firstIndex(where: { $0.id == item.id }) else { return }
                let start = pinchStartScale[item.id] ?? overlays[idx].scale
                if pinchStartScale[item.id] == nil {
                    pinchStartScale[item.id] = start
                }
                overlays[idx].scale = min(max(start * scale, 0.4), 3.5)
            }
            .onEnded { _ in
                pinchStartScale.removeValue(forKey: item.id)
            }
    }

    private func stickerRotateGesture(for item: PhotoOverlayItem) -> some Gesture {
        RotationGesture()
            .onChanged { angle in
                guard let idx = overlays.firstIndex(where: { $0.id == item.id }) else { return }
                let start = rotateStartDeg[item.id] ?? overlays[idx].rotationDegrees
                if rotateStartDeg[item.id] == nil {
                    rotateStartDeg[item.id] = start
                }
                var deg = start + angle.degrees
                while deg > 180 { deg -= 360 }
                while deg < -180 { deg += 360 }
                overlays[idx].rotationDegrees = deg
            }
            .onEnded { _ in
                rotateStartDeg.removeValue(forKey: item.id)
            }
    }

    private var stickerPanel: some View {
        VStack(spacing: 10) {
            // Action bar: Add Text, Add Apple Emoji, and selected-item quick toggles
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        editingOverlayID = nil
                        draftText = ""
                        showTextInputSheet = true
                    } label: {
                        Label("添加文字", systemImage: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.white)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        showEmojiSheet = true
                    } label: {
                        Label("苹果表情", systemImage: "face.smiling")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(AppleTheme.studioChip)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    if let idx = selectedOverlayIndex {
                        if overlays[idx].kind == .text {
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                overlays[idx].direction = (overlays[idx].direction == .horizontal) ? .vertical : .horizontal
                            } label: {
                                Label(
                                    overlays[idx].direction == .horizontal ? "横排" : "竖排",
                                    systemImage: overlays[idx].direction == .horizontal ? "arrow.right" : "arrow.down"
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(AppleTheme.cameraGold)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                editingOverlayID = overlays[idx].id
                                draftText = overlays[idx].content
                                showTextInputSheet = true
                            } label: {
                                Label("编辑", systemImage: "pencil")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                                    .background(AppleTheme.studioChip)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                overlays[idx].hasBackground.toggle()
                            } label: {
                                Text(overlays[idx].hasBackground ? "有底色" : "无底色")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(overlays[idx].hasBackground ? .black : .white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                                    .background(overlays[idx].hasBackground ? Color.white : AppleTheme.studioChip)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            let removedID = overlays[idx].id
                            overlays.remove(at: idx)
                            if selectedOverlayID == removedID {
                                selectedOverlayID = overlays.last?.id
                            }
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
                }
                .padding(.horizontal, 16)
            }

            if let idx = selectedOverlayIndex {
                if overlays[idx].kind == .text {
                    // 8 curated fonts strip
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(PhotoTextFontStyle.allCases) { style in
                                let active = overlays[idx].fontStyle == style
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    overlays[idx].fontStyle = style
                                } label: {
                                    Text(style.rawValue)
                                        .font(style.swiftUIFont(size: 13))
                                        .foregroundStyle(active ? .black : .white.opacity(0.88))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(active ? Color.white : AppleTheme.studioChip)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }

                    // 8 editorial text color dots
                    HStack(spacing: 0) {
                        ForEach(PhotoTextSwatch.allCases) { swatch in
                            let active = overlays[idx].swatch == swatch
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                overlays[idx].swatch = swatch
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(swatch.color)
                                        .frame(width: active ? 22 : 18, height: active ? 22 : 18)
                                        .overlay(
                                            Circle().stroke(Color.white.opacity(swatch == .black ? 0.45 : 0.2), lineWidth: 1)
                                        )
                                    if active {
                                        Circle()
                                            .stroke(Color.white, lineWidth: 2)
                                            .frame(width: 28, height: 28)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 28)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                }

                // Size / Rotation / Opacity single slider
                stickerTransformSlider(index: idx)
            } else {
                // Quick-add Apple Emoji strip when no sticker is selected
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(["✨", "📷", "🔥", "❤️", "🥹", "😎", "☀️", "🌸", "☕️", "🎉", "🫶", "🌙"], id: \.self) { em in
                            Button {
                                addEmojiSticker(em)
                            } label: {
                                Text(em)
                                    .font(.title2)
                                    .frame(width: 40, height: 40)
                                    .background(AppleTheme.studioChip)
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }

                Text("支持直接拖动、双指缩放与旋转贴纸；双击文字可重新编辑。")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
        }
    }

    private func stickerTransformSlider(index idx: Int) -> some View {
        let item = overlays[idx]
        let itemID = item.id
        let displayText: String = {
            switch activeStickerParam {
            case .scale:    return "\(Int((item.scale * 100).rounded()))%"
            case .rotation: return String(format: "%+.0f°", item.rotationDegrees)
            case .opacity:  return "\(Int((item.opacity * 100).rounded()))%"
            }
        }()

        return VStack(spacing: 6) {
            HStack(spacing: 8) {
                ForEach(StickerAdjustParam.allCases) { param in
                    let isSel = activeStickerParam == param
                    Button {
                        activeStickerParam = param
                    } label: {
                        Text(param.rawValue)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(isSel ? .black : .white.opacity(0.75))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(isSel ? Color.white : AppleTheme.studioChip)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text(displayText)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(AppleTheme.cameraGold)
            }
            .padding(.horizontal, 16)

            Group {
                switch activeStickerParam {
                case .scale:
                    Slider(
                        value: Binding(
                            get: { Double(overlays.first(where: { $0.id == itemID })?.scale ?? 1.0) },
                            set: { v in
                                if let i = overlays.firstIndex(where: { $0.id == itemID }) {
                                    overlays[i].scale = CGFloat(v)
                                }
                            }
                        ),
                        in: 0.4...3.5
                    )
                case .rotation:
                    Slider(
                        value: Binding(
                            get: { overlays.first(where: { $0.id == itemID })?.rotationDegrees ?? 0.0 },
                            set: { v in
                                if let i = overlays.firstIndex(where: { $0.id == itemID }) {
                                    overlays[i].rotationDegrees = v
                                }
                            }
                        ),
                        in: -180...180
                    )
                case .opacity:
                    Slider(
                        value: Binding(
                            get: { overlays.first(where: { $0.id == itemID })?.opacity ?? 1.0 },
                            set: { v in
                                if let i = overlays.firstIndex(where: { $0.id == itemID }) {
                                    overlays[i].opacity = v
                                }
                            }
                        ),
                        in: 0.2...1.0
                    )
                }
            }
            .tint(.white)
            .padding(.horizontal, 16)
        }
    }

    private func addEmojiSticker(_ emoji: String) {
        let clean = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let item = PhotoOverlayItem(
            kind: .emoji,
            content: clean,
            normalizedPosition: CGPoint(x: 0.5, y: 0.5),
            scale: 1.0
        )
        overlays.append(item)
        selectedOverlayID = item.id
    }

    private var textInputSheet: some View {
        NavigationStack {
            VStack(spacing: 16) {
                TextEditor(text: $draftText)
                    .font(.title3)
                    .scrollContentBackground(.hidden)
                    .padding(12)
                    .frame(minHeight: 120)
                    .background(Color.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        if draftText.isEmpty {
                            Text("输入文字（支持换行与竖排多列）...")
                                .font(.body)
                                .foregroundStyle(.white.opacity(0.35))
                                .padding(.horizontal, 17)
                                .padding(.vertical, 20)
                                .allowsHitTesting(false)
                        }
                    }

                Text("添加后可在底部一键切换横排 / 竖排、8 款字体、配色与底色，并直接在照片上拖动缩放。")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)

                Spacer()
            }
            .padding()
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(editingOverlayID == nil ? "添加文字贴纸" : "编辑文字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showTextInputSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        let cleaned = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty {
                            if let editID = editingOverlayID,
                               let idx = overlays.firstIndex(where: { $0.id == editID }) {
                                overlays[idx].content = cleaned
                                selectedOverlayID = editID
                            } else {
                                let newItem = PhotoOverlayItem(
                                    kind: .text,
                                    content: cleaned,
                                    normalizedPosition: CGPoint(x: 0.5, y: 0.5),
                                    scale: 1.0,
                                    fontStyle: .pingFang,
                                    direction: .horizontal,
                                    swatch: .white,
                                    hasBackground: false
                                )
                                overlays.append(newItem)
                                selectedOverlayID = newItem.id
                            }
                        }
                        showTextInputSheet = false
                    }
                    .fontWeight(.semibold)
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var emojiPickerSheet: some View {
        NavigationStack {
            VStack(spacing: 14) {
                // Direct iOS Emoji keyboard input for any Apple Emoji
                HStack(spacing: 10) {
                    TextField("或用系统表情键盘输入任意苹果表情...", text: $customEmojiInput)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(0.08))
                        .clipShape(Capsule())
                    Button("添加") {
                        addEmojiSticker(customEmojiInput)
                        customEmojiInput = ""
                        showEmojiSheet = false
                    }
                    .buttonStyle(AppleGlassPillStyle(highlighted: true))
                    .disabled(customEmojiInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal)

                // Category selector
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(AppleEmojiCategory.all) { cat in
                            let active = selectedEmojiCategoryID == cat.id
                            Button {
                                selectedEmojiCategoryID = cat.id
                            } label: {
                                Text(cat.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(active ? .black : .white.opacity(0.85))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(active ? Color.white : AppleTheme.studioChip)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }

                // Emoji Grid
                let activeCat = AppleEmojiCategory.all.first(where: { $0.id == selectedEmojiCategoryID }) ?? AppleEmojiCategory.all[0]
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6), spacing: 14) {
                        ForEach(activeCat.emojis, id: \.self) { emoji in
                            Button {
                                addEmojiSticker(emoji)
                                showEmojiSheet = false
                            } label: {
                                Text(emoji)
                                    .font(.system(size: 36))
                                    .frame(maxWidth: .infinity, minHeight: 52)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 16)
                }
            }
            .padding(.top, 8)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("苹果表情包贴纸")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showEmojiSheet = false }
                }
            }
        }
    }

    private func singleSliderPanel(for category: EditorCategory) -> some View {
        let params = GradingParam.params(for: category)
        let current = params.contains(selectedParam) ? selectedParam : (params.first ?? .exposure)
        let modified = current.isModified(in: adjustments)

        return VStack(spacing: 12) {
            // Spacious single active slider (double-tap header to reset)
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Text(current.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    if modified {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            current.setValue(current.defaultValue, in: &adjustments)
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.65))
                                .padding(5)
                                .background(Color.white.opacity(0.10))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    Text(current.formattedValue(in: adjustments))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(modified ? AppleTheme.cameraGold : .white.opacity(0.55))
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    current.setValue(current.defaultValue, in: &adjustments)
                }

                Slider(
                    value: Binding(
                        get: { current.value(in: adjustments) },
                        set: { current.setValue($0, in: &adjustments) }
                    ),
                    in: current.range
                )
                .tint(.white)
            }
            .padding(.horizontal, 16)

            // Horizontal parameter pill selector (double-tap pill to reset)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(params) { param in
                        let isSelected = param == current
                        let isMod = param.isModified(in: adjustments)
                        VStack(spacing: 4) {
                            Text(param.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isSelected ? .black : .white.opacity(0.86))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background(isSelected ? Color.white : AppleTheme.studioChip)
                                .clipShape(Capsule())
                            Circle()
                                .fill(isMod ? AppleTheme.cameraGold : Color.clear)
                                .frame(width: 4, height: 4)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            selectedParam = param
                            param.setValue(param.defaultValue, in: &adjustments)
                        }
                        .onTapGesture {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            selectedParam = param
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var hslPanel: some View {
        let channelAdj = adjustments.hsl[selectedHSLChannel]
        let currentVal: Double = {
            switch selectedHSLComponent {
            case .hue:        return channelAdj.hue
            case .saturation: return channelAdj.saturation
            case .luminance:  return channelAdj.luminance
            }
        }()
        let isMod = abs(currentVal) > 0.005

        return VStack(spacing: 10) {
            // 8 Lightroom color swatches
            HStack(spacing: 0) {
                ForEach(HSLColorChannel.allCases) { channel in
                    let rgb = channel.swatchRGB
                    let isSelected = selectedHSLChannel == channel
                    let modified = !adjustments.hsl[channel].isNeutral
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        selectedHSLChannel = channel
                    } label: {
                        VStack(spacing: 4) {
                            ZStack {
                                Circle()
                                    .fill(Color(red: rgb.0, green: rgb.1, blue: rgb.2))
                                    .frame(width: isSelected ? 24 : 20, height: isSelected ? 24 : 20)
                                if isSelected {
                                    Circle()
                                        .stroke(Color.white, lineWidth: 2)
                                        .frame(width: 30, height: 30)
                                }
                            }
                            .frame(height: 30)
                            Circle()
                                .fill(modified ? AppleTheme.cameraGold : Color.clear)
                                .frame(width: 4, height: 4)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)

            // Active HSL slider
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Text("\(selectedHSLChannel.title) · \(selectedHSLComponent.rawValue)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    if !channelAdj.isNeutral {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            adjustments.hsl[selectedHSLChannel] = HSLChannelAdjustment()
                        } label: {
                            Text("重置此色")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(0.10))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    Text(String(format: "%+.0f", currentVal * 100))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(isMod ? AppleTheme.cameraGold : .white.opacity(0.55))
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    setHSLValue(0)
                }

                Slider(
                    value: Binding(
                        get: { currentVal },
                        set: { setHSLValue($0) }
                    ),
                    in: -1.0...1.0
                )
                .tint(.white)
            }
            .padding(.horizontal, 16)

            // 3 HSL component pills (色相 / 饱和度 / 明亮度)
            HStack(spacing: 8) {
                ForEach(HSLComponent.allCases) { comp in
                    let isSelected = selectedHSLComponent == comp
                    let compVal: Double = {
                        switch comp {
                        case .hue:        return channelAdj.hue
                        case .saturation: return channelAdj.saturation
                        case .luminance:  return channelAdj.luminance
                        }
                    }()
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        selectedHSLComponent = comp
                    } label: {
                        HStack(spacing: 5) {
                            Text(comp.rawValue)
                                .font(.caption.weight(.semibold))
                            if abs(compVal) > 0.005 {
                                Circle()
                                    .fill(isSelected ? .black : AppleTheme.cameraGold)
                                    .frame(width: 4.5, height: 4.5)
                            }
                        }
                        .foregroundStyle(isSelected ? .black : .white.opacity(0.86))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(isSelected ? Color.white : AppleTheme.studioChip)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func setHSLValue(_ newValue: Double) {
        switch selectedHSLComponent {
        case .hue:        adjustments.hsl[selectedHSLChannel].hue = newValue
        case .saturation: adjustments.hsl[selectedHSLChannel].saturation = newValue
        case .luminance:  adjustments.hsl[selectedHSLChannel].luminance = newValue
        }
    }

    private var presetsPanel: some View {
        VStack(spacing: 12) {
            // 1-tap Sony Creative Looks & Film Presets
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(RAWColorPreset.allCases) { preset in
                        let selected = activePreset == preset
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            activePreset = preset
                            let keepLUT = adjustments.lutIntensity
                            let keepLumNR = adjustments.luminanceNR
                            let keepDetail = adjustments.noiseDetail
                            let keepColorNR = adjustments.colorNR
                            var next = preset.adjustments
                            if preset != .original {
                                next.lutIntensity = keepLUT
                                next.luminanceNR = keepLumNR
                                next.noiseDetail = keepDetail
                                next.colorNR = keepColorNR
                            }
                            adjustments = next
                        } label: {
                            Text(preset.rawValue)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(selected ? .black : .white.opacity(0.88))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(selected ? Color.white : AppleTheme.studioChip)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }

            // 10 Built-in Classic Film 3D LUTs (Portra 400, CineStill 800T, Classic Chrome, Acros, etc.)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(A6400FilmPreset.allCases) { film in
                        let lutID = "builtin-film-\(film.rawValue)"
                        let selected = activeLUTID == lutID
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            if selected {
                                activeLUT = nil
                                activeLUTID = nil
                            } else {
                                activeLUTID = lutID
                                activeLUT = film.bakeParsedCubeLUT(dimension: 17)
                                if adjustments.lutIntensity < 0.05 {
                                    adjustments.lutIntensity = 0.85
                                }
                            }
                        } label: {
                            Text(film.displayName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(selected ? .black : .white.opacity(0.88))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(selected ? AppleTheme.cameraGold : AppleTheme.studioChip)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }

            // 3D .cube LUT Bar
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Label(activeLUT?.name ?? "3D LUT (.cube)", systemImage: "cube.transparent")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(1)
                    Spacer()
                    if activeLUT != nil {
                        Button("清除") {
                            activeLUT = nil
                            activeLUTID = nil
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red.opacity(0.9))
                    }
                    Button {
                        showLUTImporter = true
                    } label: {
                        Label("导入 .cube", systemImage: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(AppleTheme.studioChip)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)

                if !lutStore.savedLUTs.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(lutStore.savedLUTs) { item in
                                let isSelected = activeLUTID == item.id
                                Button {
                                    Task {
                                        do {
                                            let parsed = try await Task.detached(priority: .userInitiated) {
                                                try ParsedCubeLUT.parse(from: item.fileURL)
                                            }.value
                                            activeLUTID = item.id
                                            activeLUT = parsed
                                        } catch {
                                            showToast("加载 LUT 失败：\(error.localizedDescription)")
                                        }
                                    }
                                } label: {
                                    Text(item.name)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(isSelected ? .black : .white.opacity(0.88))
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(isSelected ? Color.white : AppleTheme.studioChip)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                if activeLUT != nil {
                    HStack(spacing: 10) {
                        Text("强度")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                        Slider(value: $adjustments.lutIntensity, in: 0...1)
                            .tint(.white)
                        Text("\(Int(adjustments.lutIntensity * 100))%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(AppleTheme.cameraGold)
                            .frame(width: 36, alignment: .trailing)
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    // MARK: - Loading, Rendering & Exporting

    @MainActor
    private func startLoading(force: Bool) {
        if !force {
            if loadedSourceID == source.id && previewImage != nil { return }
            if loadTask != nil { return }
        }
        loadTask?.cancel()
        let token = UUID()
        loadToken = token
        loadTask = Task { @MainActor in
            await loadSource()
            if loadToken == token {
                loadTask = nil
            }
        }
    }

    @MainActor
    private func loadSource() async {
        errorMessage = nil
        loadingStage = "正在准备源文件..."
        do {
            let localURL: URL
            switch source {
            case .localFile(let url):
                localURL = try await Task.detached(priority: .userInitiated) {
                    let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("sfc-raw-cache", isDirectory: true)
                    try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                    // Avoid duplicating files already stored in sfc-raw-cache (prevents 2x 70MB ARW copies).
                    if url.standardizedFileURL.deletingLastPathComponent() == cacheDir.standardizedFileURL {
                        return url
                    }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    let uniqueName = size > 0 ? "\(size)_\(url.lastPathComponent)" : url.lastPathComponent
                    let cached = cacheDir.appendingPathComponent(uniqueName)
                    if !FileManager.default.fileExists(atPath: cached.path) {
                        try FileManager.default.copyItem(at: url, to: cached)
                    }
                    return cached
                }.value

            case .cameraItem(let item, let client):
                let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("sfc-raw-cache", isDirectory: true)
                try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                let safeName = "\(item.slot)_\(item.sizeBytes)_\(item.displayFileName)"
                let cached = cacheDir.appendingPathComponent(safeName)
                if !FileManager.default.fileExists(atPath: cached.path) {
                    loadingStage = "正在从相机下载 \(item.displayFileName)（\(item.formattedSize)）..."
                    _ = try await client.downloadOriginal(item: item, destinationURL: cached)
                }
                localURL = cached
            }

            try Task.checkCancellation()
            loadingStage = localURL.pathExtension.lowercased() == "arw"
                ? "正在用 LibRaw 解码 14-bit RAW..."
                : "正在加载原图..."

            let loaded = try await engine.load(fileURL: localURL)
            try Task.checkCancellation()
            self.loadedSourceID = source.id
            self.metadata = loaded.metadata
            self.originalImage = loaded.originalPreview
            self.previewImage = loaded.originalPreview
            self.loadingStage = nil
            self.zoomScale = 1
            self.lastZoomScale = 1
            self.panOffset = .zero
            self.lastPanOffset = .zero
            scheduleRender()
        } catch is CancellationError {
            // Never surface SwiftUI lifecycle cancellations as user-facing errors.
            return
        } catch {
            self.loadingStage = nil
            self.errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func scheduleRender() {
        renderTask?.cancel()
        let adj = adjustments
        let lut = activeLUT
        let needHist = showHistogram
        let debounceNS: UInt64
        if thermalSaverMode {
            let thermal = ProcessInfo.processInfo.thermalState
            debounceNS = (thermal == .serious || thermal == .critical) ? 75_000_000 : 50_000_000
        } else {
            debounceNS = 24_000_000
        }
        renderTask = Task {
            try? await Task.sleep(nanoseconds: debounceNS)
            guard !Task.isCancelled else { return }
            if let result = await engine.renderPreview(adjustments: adj, lut: lut, includeHistogram: needHist), !Task.isCancelled {
                self.previewImage = result.previewImage
                if needHist {
                    self.rgbHistogram = result.histogram
                }
            }
        }
    }

    @MainActor
    private func exportToPhotos() async {
        isExporting = true
        defer { isExporting = false }
        showToast("正在渲染全分辨率 Display P3 成片...")

        do {
            let rawJpegData = try await engine.exportFullResolutionJPEG(
                adjustments: adjustments,
                lut: activeLUT,
                overlays: overlays,
                quality: 0.95
            )
            let wmCfg = exportWatermarkConfig
            let camModel = metadata?.cameraModel ?? ""
            let exifLine = metadata?.exifSummary ?? ""
            let jpegData: Data
            if wmCfg.isActive {
                jpegData = await Task.detached(priority: .userInitiated) {
                    ExportWatermarkRenderer.applyToJPEG(
                        rawJpegData,
                        config: wmCfg,
                        cameraModel: camModel,
                        exifSummary: exifLine
                    )
                }.value
            } else {
                jpegData = rawJpegData
            }
            let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard auth == .authorized || auth == .limited else {
                showToast("未获得「照片」写入权限，请在系统设置中开启")
                return
            }
            let loc = gpsLocation
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: jpegData, options: nil)
                if let loc {
                    req.location = loc
                }
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            let mb = String(format: "%.1f MB", Double(jpegData.count) / (1024 * 1024))
            showToast("已保存全分辨率 Display P3 成片到相册（\(mb)）")
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            showToast("保存失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    private func showToast(_ text: String) {
        let token = UUID()
        toastToken = token
        withAnimation { toastText = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if toastToken == token {
                withAnimation { toastText = nil }
            }
        }
    }
}

private struct EditorHistogramView: View {
    let histogram: RGBHistogramBins

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                Color.black
                channelPath(histogram.red, width: w, height: h)
                    .fill(Color.red.opacity(0.9))
                    .blendMode(.screen)
                channelPath(histogram.green, width: w, height: h)
                    .fill(Color.green.opacity(0.9))
                    .blendMode(.screen)
                channelPath(histogram.blue, width: w, height: h)
                    .fill(Color.blue.opacity(0.9))
                    .blendMode(.screen)
            }
            .compositingGroup()
        }
    }

    private func channelPath(_ bins: [Float], width w: CGFloat, height h: CGFloat) -> Path {
        Path { path in
            path.move(to: CGPoint(x: 0, y: h))
            let step = w / CGFloat(max(bins.count, 1))
            for (i, val) in bins.enumerated() {
                let x = CGFloat(i) * step
                let y = h - CGFloat(min(max(val, 0), 1)) * h
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: w, y: h))
            path.closeSubpath()
        }
    }
}
#endif
