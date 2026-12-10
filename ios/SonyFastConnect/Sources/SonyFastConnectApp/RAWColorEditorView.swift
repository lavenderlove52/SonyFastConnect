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

private enum EditorTab: String, CaseIterable {
    case presets = "预设"
    case light = "光影"
    case color = "色彩"
    case detail = "降噪与细节"
}

/// Dark-room 14-bit Sony ARW & JPEG Color Grading Studio powered by LibRaw + Metal CoreImage.
struct RAWColorEditorView: View {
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
    @State private var selectedTab: EditorTab = .presets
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
    @State private var renderTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                topToolbar

                // Preview Canvas
                ZStack {
                    if let displayImg = isComparingOriginal ? (originalImage ?? previewImage) : previewImage {
                        GeometryReader { geo in
                            let fitted = fittedImageSize(displayImg, in: geo.size)
                            Image(uiImage: displayImg)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .scaleEffect(zoomScale)
                                .offset(panOffset)
                                .clipped()
                                .contentShape(Rectangle())
                                .gesture(panOrCompareGesture(fitted: fitted, container: geo.size))
                                .simultaneousGesture(zoomGesture(fitted: fitted, container: geo.size))
                                .simultaneousGesture(doubleTapZoomGesture)
                        }
                    } else if let err = errorMessage {
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.orange)
                            Text(err)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                            Button("重试") {
                                Task { await loadSource() }
                            }
                            .buttonStyle(.borderedProminent)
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

                // Bottom Grading Deck
                if previewImage != nil {
                    gradingDeck
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            await loadSource()
        }
        .onChange(of: adjustments) { _, _ in
            scheduleRender()
        }
        .onChange(of: activeLUT) { _, _ in
            scheduleRender()
        }
        .onChange(of: isCanvasDragging) { _, dragging in
            if !dragging {
                panStartTranslation = nil
                cancelCompareHold()
            }
        }
        .onDisappear {
            cancelCompareHold()
            renderTask?.cancel()
        }
        .fileImporter(
            isPresented: $showLUTImporter,
            allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data],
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
                    showHistogram.toggle()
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
                    showToast("已重置全部参数")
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
        .background(AppleTheme.studioDeck)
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
        MagnifyGesture()
            .updating($isPinching) { _, state, _ in
                state = true
            }
            .onChanged { value in
                cancelCompareHold()
                if panStartTranslation != nil {
                    lastPanOffset = panOffset
                    panStartTranslation = nil
                }
                zoomScale = min(max(lastZoomScale * value.magnification, 1), 6)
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

    // MARK: - Bottom Grading Deck

    private var gradingDeck: some View {
        VStack(spacing: 10) {
            // Mode Picker
            Picker("调色面板", selection: $selectedTab) {
                ForEach(EditorTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)

            Group {
                switch selectedTab {
                case .presets:
                    presetsPanel
                case .light:
                    lightPanel
                case .color:
                    colorPanel
                case .detail:
                    detailPanel
                }
            }
            .frame(height: 204)
        }
        .padding(.top, 10)
        .padding(.bottom, 14)
        .background(Color(white: 0.09))
    }

    private var presetsPanel: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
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
                                .padding(.vertical, 9)
                                .background(selected ? Color.white : AppleTheme.studioChip)
                                .clipShape(Capsule())
                        }
                    }
                }
                .padding(.horizontal, 14)
            }

            Divider().background(Color.white.opacity(0.12))

            // 3D .cube LUT row
            VStack(spacing: 8) {
                HStack {
                    Label(activeLUT?.name ?? "自定义 3D LUT (.cube)", systemImage: "cube.transparent")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                    Spacer()
                    if activeLUT != nil {
                        Button("清除") {
                            activeLUT = nil
                            activeLUTID = nil
                        }
                        .font(.caption)
                        .foregroundStyle(.red)
                    }
                    Button("导入 .cube") {
                        showLUTImporter = true
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)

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
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                }

                if activeLUT != nil {
                    gradingSlider(
                        title: "LUT 强度",
                        value: $adjustments.lutIntensity,
                        range: 0...1,
                        display: "\(Int(adjustments.lutIntensity * 100))%"
                    )
                } else if lutStore.savedLUTs.isEmpty {
                    Text("支持从「文件」App 导入任意索尼 / 电影级 3D .cube LUT，导入后自动永久保存在本机 LUT 库。")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                }
            }

            Spacer(minLength: 0)
        }
    }

    private var lightPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                gradingSlider(
                    title: "曝光 (EV)",
                    value: $adjustments.exposure,
                    range: -3.0...3.0,
                    display: String(format: "%+.2f", adjustments.exposure)
                )
                gradingSlider(
                    title: "高光",
                    value: $adjustments.highlights,
                    range: -1.0...1.0,
                    display: String(format: "%+.0f", adjustments.highlights * 100)
                )
                gradingSlider(
                    title: "阴影",
                    value: $adjustments.shadows,
                    range: -1.0...1.0,
                    display: String(format: "%+.0f", adjustments.shadows * 100)
                )
                gradingSlider(
                    title: "对比度",
                    value: $adjustments.contrast,
                    range: 0.5...1.5,
                    display: String(format: "%+.0f", (adjustments.contrast - 1.0) * 100)
                )
                gradingSlider(
                    title: "胶片褪色",
                    value: $adjustments.fade,
                    range: 0.0...0.30,
                    display: "\(Int(adjustments.fade * 100))"
                )
            }
            .padding(.bottom, 8)
        }
    }

    private var colorPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                gradingSlider(
                    title: "色温 (冷↔暖)",
                    value: $adjustments.temperature,
                    range: -100...100,
                    display: String(format: "%+.0f", adjustments.temperature)
                )
                gradingSlider(
                    title: "色调 (绿↔品红)",
                    value: $adjustments.tint,
                    range: -100...100,
                    display: String(format: "%+.0f", adjustments.tint)
                )
                gradingSlider(
                    title: "自然饱和度",
                    value: $adjustments.vibrance,
                    range: -1.0...1.0,
                    display: String(format: "%+.0f", adjustments.vibrance * 100)
                )
                gradingSlider(
                    title: "饱和度",
                    value: $adjustments.saturation,
                    range: 0.0...2.0,
                    display: String(format: "%+.0f", (adjustments.saturation - 1.0) * 100)
                )
            }
            .padding(.bottom, 8)
        }
    }

    private var detailPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                gradingSlider(
                    title: "明度降噪 (Luminance)",
                    value: $adjustments.luminanceNR,
                    range: 0.0...1.0,
                    display: "\(Int(adjustments.luminanceNR * 100))"
                )
                gradingSlider(
                    title: "细节保留 (Detail)",
                    value: $adjustments.noiseDetail,
                    range: 0.0...1.0,
                    display: "\(Int(adjustments.noiseDetail * 100))"
                )
                gradingSlider(
                    title: "减少杂色 / 彩噪 (Color)",
                    value: $adjustments.colorNR,
                    range: 0.0...1.0,
                    display: "\(Int(adjustments.colorNR * 100))"
                )
                Divider().background(Color.white.opacity(0.12)).padding(.horizontal, 14)
                gradingSlider(
                    title: "锐化",
                    value: $adjustments.sharpness,
                    range: 0.0...1.5,
                    display: "\(Int(adjustments.sharpness * 100))"
                )
                gradingSlider(
                    title: "暗角",
                    value: $adjustments.vignette,
                    range: 0.0...1.5,
                    display: "\(Int(adjustments.vignette * 100))"
                )
                Text("夜景高感建议先拉「减少杂色」消除红绿彩噪（不损清晰度），再适度调「明度降噪」。")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
            }
            .padding(.bottom, 8)
        }
    }

    private func gradingSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        display: String
    ) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                Text(display)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(AppleTheme.cameraGold)
            }
            Slider(value: value, in: range)
                .tint(.white)
        }
        .padding(.horizontal, 16)
    }

    // MARK: - Loading, Rendering & Exporting

    @MainActor
    private func loadSource() async {
        errorMessage = nil
        loadingStage = "正在准备源文件..."
        do {
            let localURL: URL
            switch source {
            case .localFile(let url):
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                // Copy into temp cache so LibRaw C FILE* can read even after security scope ends
                let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("sfc-raw-cache", isDirectory: true)
                try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let uniqueName = size > 0 ? "\(size)_\(url.lastPathComponent)" : url.lastPathComponent
                let cached = cacheDir.appendingPathComponent(uniqueName)
                if url.standardizedFileURL != cached.standardizedFileURL {
                    if !FileManager.default.fileExists(atPath: cached.path) {
                        try FileManager.default.copyItem(at: url, to: cached)
                    }
                    localURL = cached
                } else {
                    localURL = url
                }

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

            loadingStage = localURL.pathExtension.lowercased() == "arw"
                ? "正在用 LibRaw 解码 14-bit RAW..."
                : "正在加载原图..."

            let loaded = try await engine.load(fileURL: localURL)
            self.metadata = loaded.metadata
            self.originalImage = loaded.originalPreview
            self.previewImage = loaded.originalPreview
            self.loadingStage = nil
            self.zoomScale = 1
            self.lastZoomScale = 1
            self.panOffset = .zero
            self.lastPanOffset = .zero
            scheduleRender()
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
        renderTask = Task {
            // Coalesce rapid slider drags so the GPU actor doesn't queue back-to-back renders.
            try? await Task.sleep(nanoseconds: 24_000_000)
            guard !Task.isCancelled else { return }
            if let result = await engine.renderPreview(adjustments: adj, lut: lut), !Task.isCancelled {
                self.previewImage = result.previewImage
                self.rgbHistogram = result.histogram
            }
        }
    }

    @MainActor
    private func exportToPhotos() async {
        isExporting = true
        defer { isExporting = false }
        showToast("正在渲染全分辨率 Display P3 成片...")

        do {
            let jpegData = try await engine.exportFullResolutionJPEG(adjustments: adjustments, lut: activeLUT, quality: 0.95)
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
