#if os(iOS) && canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers

private struct VideoClipSlot: Identifiable, Equatable {
    let id: Int
    var title: String
    var url: URL?
    var fileName: String = ""
    var totalDuration: Double = 0
    var startSeconds: Double = 0
    var naturalAspect: CGFloat = 16.0 / 9.0
}

private enum LiveStudioTab: String, CaseIterable {
    case clips = "片段与剪切"
    case lut = "LUT / 调色"
    case layout = "画幅与分辨率"
}

/// Transferable helper to extract a video file URL from `PhotosPickerItem`.
private struct PickedMovieFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sfc-live-videos", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let copy = dir.appendingPathComponent("vid_\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}

/// Video-to-Live-Photo Studio:
/// Supports trimming 1.5s-5.0s clips, 1-up or 3-panel horizontal-to-vertical cinema stack,
/// persistent `.cube` LUT library + Sony S-Log3 restore, and phone-resolution output.
struct LivePhotoStudioView: View {
    let lockLayoutMode: Bool
    let onClose: () -> Void

    @State private var exporter = LivePhotoExporter()
    @ObservedObject private var lutStore = LUTLibraryStore.shared

    @State private var layoutMode: LivePhotoLayoutMode
    @State private var borderStyle: LivePhotoBorderStyle
    @State private var resolutionPreset: LivePhotoResolutionPreset
    @State private var durationSeconds: Double = 3.0
    @State private var coverRatio: Double = 0.5

    init(
        initialMode: LivePhotoLayoutMode = .threePanelVertical,
        lockLayoutMode: Bool = false,
        onClose: @escaping () -> Void
    ) {
        self.lockLayoutMode = lockLayoutMode
        self.onClose = onClose
        _layoutMode = State(initialValue: initialMode)
        _borderStyle = State(initialValue: initialMode == .single ? .borderless : .cinemaBlack)
        _resolutionPreset = State(initialValue: initialMode == .single ? .original : .phoneNative)
    }

    @State private var slots: [VideoClipSlot] = [
        VideoClipSlot(id: 0, title: "上格视频"),
        VideoClipSlot(id: 1, title: "中格视频"),
        VideoClipSlot(id: 2, title: "下格视频")
    ]
    @State private var activeSlotIndex: Int = 0
    @State private var pickerItem: PhotosPickerItem?
    @State private var isLoadingVideo: Bool = false

    // Color look & LUT
    @State private var selectedLook: VideoColorLook = .none
    @State private var selectedStoredLUT: StoredLUTItem?
    @State private var lutIntensity: Double = 0.85
    @State private var showLUTImporter: Bool = false

    // Preview & Export
    @State private var selectedTab: LiveStudioTab = .clips
    @State private var previewImage: UIImage?
    @State private var previewPlayer: AVPlayer?
    @State private var previewMovieURL: URL?
    @State private var isRenderingPreview: Bool = false
    @State private var previewTask: Task<Void, Never>?
    @State private var showFramePicker: Bool = false
    @State private var isExporting: Bool = false
    @State private var exportProgress: Double = 0
    @State private var statusMessage: String?

    private var hasAnyVideo: Bool {
        slots.contains { $0.url != nil }
    }

    private var activeSlot: VideoClipSlot {
        slots[min(activeSlotIndex, slots.count - 1)]
    }

    private var currentOutputSize: CGSize {
        let aspect = slots.first(where: { $0.url != nil })?.naturalAspect ?? (16.0 / 9.0)
        return resolutionPreset.resolvedPixelSize(sourceAspect: aspect)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            previewCanvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            bottomDeck
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onChange(of: pickerItem) { newItem in
            guard let newItem else { return }
            Task {
                await loadPickedVideo(newItem, intoSlot: activeSlotIndex)
                pickerItem = nil
            }
        }
        .onChange(of: layoutMode) { newMode in
            if newMode == .threePanelVertical && resolutionPreset == .original {
                resolutionPreset = .phoneNative
            }
            schedulePreview()
        }
        .onChange(of: borderStyle) { _ in schedulePreview() }
        .onChange(of: resolutionPreset) { _ in schedulePreview() }
        .onChange(of: durationSeconds) { newDuration in
            for i in slots.indices where slots[i].url != nil {
                let maxS = max(0, slots[i].totalDuration - newDuration)
                if slots[i].startSeconds > maxS {
                    slots[i].startSeconds = maxS
                }
            }
            schedulePreview()
        }
        .onChange(of: selectedLook) { _ in schedulePreview() }
        .onChange(of: slots) { _ in schedulePreview() }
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
                    applyStoredLUT(stored)
                    showStatus("已导入并保存 LUT：\(stored.name)")
                } catch {
                    showStatus(error.localizedDescription)
                }
            case .failure(let err):
                showStatus("导入 LUT 失败：\(err.localizedDescription)")
            }
        }
        .fullScreenCover(isPresented: $showFramePicker) {
            if let url = activeSlot.url {
                VideoFramePickerView(
                    videoURL: url,
                    totalDuration: activeSlot.totalDuration,
                    initialStart: activeSlot.startSeconds,
                    liveDuration: durationSeconds,
                    initialCoverRatio: coverRatio,
                    onApply: { start, cover in
                        let idx = min(activeSlotIndex, slots.count - 1)
                        let startChanged = abs(slots[idx].startSeconds - start) > 0.005
                        slots[idx].startSeconds = start
                        coverRatio = cover
                        showFramePicker = false
                        if startChanged {
                            schedulePreview()
                        }
                    },
                    onClose: { showFramePicker = false }
                )
                .darkPresentationBackground()
            }
        }
        .onDisappear {
            previewPlayer?.pause()
            if !showFramePicker {
                previewPlayer = nil
                previewTask?.cancel()
                isRenderingPreview = false
                removePreviewMovie()
                let liveVideosDir = FileManager.default.temporaryDirectory.appendingPathComponent("sfc-live-videos", isDirectory: true)
                try? FileManager.default.removeItem(at: liveVideosDir)
            }
        }
        .onAppear {
            if let existing = previewPlayer {
                existing.play()
            } else if buildRequest() != nil {
                schedulePreview()
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { onClose() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(AppleCircleIconStyle())

            VStack(alignment: .leading, spacing: 2) {
                Text(layoutMode == .single ? "单视频转 Live 实况图" : "三格视频合 Live 实况图")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("\(Int(currentOutputSize.width))×\(Int(currentOutputSize.height)) • \(String(format: "%.1fs", durationSeconds)) • \(selectedLook.displayName)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
            }

            Spacer()

            Button {
                Task { await runExport() }
            } label: {
                if isExporting {
                    ProgressView()
                        .tint(.black)
                        .frame(width: 64, height: 16)
                } else {
                    Text("导出 Live")
                        .font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(AppleGlassPillStyle(highlighted: hasAnyVideo))
            .disabled(!hasAnyVideo || isExporting)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(AppleTheme.studioDeck.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppleTheme.darkHairline).frame(height: 0.5)
        }
    }

    // MARK: - Preview Canvas

    private var previewCanvas: some View {
        ZStack {
            if let player = previewPlayer {
                LoopingVideoPreview(player: player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(10)
            } else if let img = previewImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(10)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: layoutMode == .threePanelVertical ? "rectangle.split.1x2" : "livephoto")
                        .font(.system(size: 38, weight: .light))
                        .foregroundStyle(.white.opacity(0.65))
                    Text(layoutMode == .threePanelVertical
                         ? "选择 1~3 段横屏视频，拼合为竖屏电影感 Live 实况图"
                         : "从手机相册选择一段视频，剪切 1.5~5 秒导出 Live 实况图")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)

                    PhotosPicker(selection: $pickerItem, matching: .videos, photoLibrary: .shared()) {
                        Label("从手机相册选择视频", systemImage: "film.stack")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 11)
                            .background(Color.white)
                            .clipShape(Capsule())
                    }
                }
            }

            // LIVE badge & export progress overlay
            VStack {
                HStack {
                    if previewImage != nil || previewPlayer != nil {
                        Label("LIVE", systemImage: "livephoto")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AppleTheme.cameraGold)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.6))
                            .clipShape(Capsule())
                    }
                    Spacer()
                }
                .padding(12)

                if isRenderingPreview && !isExporting {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small).tint(.white)
                        Text("正在生成动态预览...")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.55))
                    .clipShape(Capsule())
                }

                Spacer()

                if isExporting {
                    VStack(spacing: 6) {
                        ProgressView(value: exportProgress)
                            .tint(AppleTheme.cameraGold)
                        Text(statusMessage ?? "正在渲染...")
                            .font(.caption2)
                            .foregroundStyle(.white)
                    }
                    .padding(12)
                    .background(.black.opacity(0.8))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
                } else if let msg = statusMessage {
                    Text(msg)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.78))
                        .clipShape(Capsule())
                        .padding(.bottom, 10)
                }
            }

            if isLoadingVideo {
                Color.black.opacity(0.55)
                VStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text("正在导入视频...")
                        .font(.caption)
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Bottom Control Deck

    private var bottomDeck: some View {
        VStack(spacing: 10) {
            Picker("Live 设置", selection: $selectedTab) {
                ForEach(LiveStudioTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)

            Group {
                switch selectedTab {
                case .clips:
                    clipsPanel
                case .lut:
                    lutPanel
                case .layout:
                    layoutPanel
                }
            }
            .frame(height: 220)
        }
        .padding(.top, 10)
        .padding(.bottom, 14)
        .background(Color(white: 0.09))
    }

    // MARK: - Tab 1: Clips & Trim

    private var clipsPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                // Layout quick toggle (hidden when opened in dedicated single-video mode)
                if !lockLayoutMode {
                    HStack(spacing: 8) {
                        ForEach(LivePhotoLayoutMode.allCases) { mode in
                            Button {
                                layoutMode = mode
                                if mode == .single { activeSlotIndex = 0 }
                            } label: {
                                Text(mode.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(layoutMode == mode ? .black : .white.opacity(0.88))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(layoutMode == mode ? Color.white : AppleTheme.studioChip)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }

                // Slot selector (for 3-panel vertical mode)
                if layoutMode == .threePanelVertical {
                    HStack(spacing: 8) {
                        ForEach(0..<3, id: \.self) { idx in
                            let s = slots[idx]
                            let selected = activeSlotIndex == idx
                            Button {
                                activeSlotIndex = idx
                            } label: {
                                VStack(spacing: 2) {
                                    Text(s.title)
                                        .font(.caption2.weight(.bold))
                                    Text(s.url != nil ? String(format: "%.1fs 起", s.startSeconds) : "未选")
                                        .font(.system(size: 9))
                                        .opacity(0.8)
                                }
                                .foregroundStyle(selected ? .black : .white.opacity(0.85))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(selected ? Color.white : AppleTheme.studioChip)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }

                // Pick video for active slot + auto-split 1 video into 3 panels
                HStack(spacing: 8) {
                    PhotosPicker(selection: $pickerItem, matching: .videos, photoLibrary: .shared()) {
                        Label(
                            activeSlot.url == nil
                                ? "选择\(layoutMode == .threePanelVertical ? activeSlot.title : "视频")"
                                : "更换视频（\(activeSlot.fileName)）",
                            systemImage: "video.badge.plus"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .padding(.horizontal, 12)
                        .background(AppleTheme.studioChip)
                        .clipShape(Capsule())
                    }

                    if layoutMode == .threePanelVertical, let primary = slots.first(where: { $0.url != nil }) {
                        Button("同片三段") {
                            autoSplitOneVideoIntoThree(primary)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(AppleTheme.studioChip)
                        .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 14)

                if activeSlot.url != nil {
                    Button {
                        previewPlayer?.pause()
                        showFramePicker = true
                    } label: {
                        Label("精细选帧（逐帧选起点 / 封面）", systemImage: "film")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(AppleTheme.studioChip)
                            .clipShape(Capsule())
                    }
                    .padding(.horizontal, 14)
                }

                // Start time slider for active slot
                if activeSlot.url != nil {
                    let rawMaxStart = activeSlot.totalDuration - durationSeconds
                    let canScrub = rawMaxStart > 0.05
                    let maxStart = max(0.05, rawMaxStart)
                    studioSlider(
                        title: "\(layoutMode == .threePanelVertical ? activeSlot.title : "剪切")起点",
                        value: Binding(
                            get: { canScrub ? min(slots[activeSlotIndex].startSeconds, maxStart) : 0 },
                            set: { if canScrub { slots[activeSlotIndex].startSeconds = $0 } }
                        ),
                        range: 0...maxStart,
                        display: String(format: "%.1fs / %.1fs", slots[activeSlotIndex].startSeconds, activeSlot.totalDuration)
                    )
                    .disabled(!canScrub)
                    .opacity(canScrub ? 1.0 : 0.45)
                }

                // Live duration & cover frame sliders
                studioSlider(
                    title: "Live 实况时长",
                    value: $durationSeconds,
                    range: 1.5...5.0,
                    display: String(format: "%.1f 秒", durationSeconds)
                )

                studioSlider(
                    title: "封面帧位置",
                    value: $coverRatio,
                    range: 0.0...1.0,
                    display: "\(Int(coverRatio * 100))%"
                )
            }
            .padding(.bottom, 8)
        }
    }

    // MARK: - Tab 2: LUT & Color

    private var lutPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                // Built-in Sony Looks
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        lookChip(title: "原片", look: .none)
                        lookChip(title: "S-Log3 还原", look: .slog3ToRec709)
                        lookChip(title: "FL 胶片", look: .sonyFL)
                        lookChip(title: "FL2 暖胶片", look: .sonyFL2)
                        lookChip(title: "FL3 清透", look: .sonyFL3)
                        lookChip(title: "黑金电影", look: .cinematic)
                        lookChip(title: "日系清新", look: .japaneseFresh)
                    }
                    .padding(.horizontal, 14)
                }

                Divider().background(Color.white.opacity(0.12))

                // Persistent .cube LUT Library
                HStack {
                    Label("我的 .cube LUT 库（永久保存）", systemImage: "cube.transparent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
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
                .padding(.horizontal, 14)

                if lutStore.savedLUTs.isEmpty {
                    Text("将相机同款或手机保存的 .cube LUT 导入一次，即可在此随时套用到视频与 Live 图。")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(lutStore.savedLUTs) { item in
                                let isSelected = selectedStoredLUT == item
                                Button {
                                    applyStoredLUT(item)
                                } label: {
                                    Text(item.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isSelected ? .black : .white.opacity(0.88))
                                        .padding(.horizontal, 13)
                                        .padding(.vertical, 8)
                                        .background(isSelected ? Color.white : AppleTheme.studioChip)
                                        .clipShape(Capsule())
                                }
                                .contextMenu {
                                    Button(role: .destructive) {
                                        if selectedStoredLUT == item {
                                            selectedStoredLUT = nil
                                            selectedLook = .none
                                        }
                                        lutStore.delete(item)
                                    } label: {
                                        Label("删除此 LUT", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                }

                if case .customLUT(let lut, _) = selectedLook {
                    studioSlider(
                        title: "LUT 强度",
                        value: Binding(
                            get: { lutIntensity },
                            set: { newVal in
                                lutIntensity = newVal
                                selectedLook = .customLUT(lut, intensity: newVal)
                            }
                        ),
                        range: 0.0...1.0,
                        display: "\(Int(lutIntensity * 100))%"
                    )
                }
            }
            .padding(.bottom, 8)
        }
    }

    // MARK: - Tab 3: Resolution & Borders

    private var layoutPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("输出分辨率（按手机分辨率自动适配）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 14)

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        let sourceAspect = slots.first(where: { $0.url != nil })?.naturalAspect ?? (16.0 / 9.0)
                        ForEach(LivePhotoResolutionPreset.allCases) { preset in
                            let disabled = (layoutMode == .threePanelVertical && preset == .original)
                            let selected = resolutionPreset == preset
                            let resolved = preset.resolvedPixelSize(sourceAspect: sourceAspect)
                            Button {
                                resolutionPreset = preset
                            } label: {
                                VStack(spacing: 2) {
                                    Text(preset.rawValue)
                                        .font(.caption.weight(.semibold))
                                    Text("\(Int(resolved.width))×\(Int(resolved.height))")
                                        .font(.system(size: 10, design: .monospaced))
                                        .opacity(0.75)
                                }
                                .foregroundStyle(selected ? .black : .white.opacity(0.88))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(selected ? Color.white : AppleTheme.studioChip)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .disabled(disabled)
                            .opacity(disabled ? 0.35 : 1.0)
                        }
                    }
                    .padding(.horizontal, 14)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("边框与分格间距")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 14)

                    HStack(spacing: 8) {
                        ForEach(LivePhotoBorderStyle.allCases) { style in
                            let selected = borderStyle == style
                            Button {
                                borderStyle = style
                            } label: {
                                Text(style.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(selected ? .black : .white.opacity(0.88))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(selected ? Color.white : AppleTheme.studioChip)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
            .padding(.bottom, 8)
        }
    }

    // MARK: - Helpers

    private func lookChip(title: String, look: VideoColorLook) -> some View {
        let selected = (selectedLook == look)
        return Button {
            selectedStoredLUT = nil
            selectedLook = look
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(selected ? .black : .white.opacity(0.88))
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(selected ? Color.white : AppleTheme.studioChip)
                .clipShape(Capsule())
        }
    }

    private func studioSlider(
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

    @MainActor
    private func applyStoredLUT(_ item: StoredLUTItem) {
        do {
            let parsed = try ParsedCubeLUT.parse(from: item.fileURL)
            selectedStoredLUT = item
            selectedLook = .customLUT(parsed, intensity: lutIntensity)
        } catch {
            showStatus("加载 LUT 失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    private func autoSplitOneVideoIntoThree(_ source: VideoClipSlot) {
        let total = max(source.totalDuration, durationSeconds)
        let usable = max(0, total - durationSeconds)
        let offsets = [0.0, usable * 0.5, usable]
        for i in 0..<3 {
            slots[i].url = source.url
            slots[i].fileName = source.fileName
            slots[i].totalDuration = source.totalDuration
            slots[i].naturalAspect = source.naturalAspect
            slots[i].startSeconds = offsets[i]
        }
        showStatus("已将视频自动切分为上 / 中 / 下三段")
    }

    @MainActor
    private func loadPickedVideo(_ item: PhotosPickerItem, intoSlot idx: Int) async {
        isLoadingVideo = true
        defer { isLoadingVideo = false }
        do {
            guard let picked = try await item.loadTransferable(type: PickedMovieFile.self) else {
                showStatus("无法读取所选视频")
                return
            }
            let asset = AVURLAsset(url: picked.url)
            let dur = try await asset.load(.duration).seconds
            var aspect: CGFloat = 16.0 / 9.0
            if let track = try await asset.loadTracks(withMediaType: .video).first {
                let nat = try await track.load(.naturalSize)
                let tf = try await track.load(.preferredTransform)
                let transformed = nat.applying(tf)
                if abs(transformed.height) > 0 {
                    aspect = abs(transformed.width) / abs(transformed.height)
                }
            }
            slots[idx].url = picked.url
            slots[idx].fileName = picked.url.lastPathComponent
            slots[idx].totalDuration = max(0.5, dur)
            slots[idx].startSeconds = 0
            slots[idx].naturalAspect = aspect

            // If in 3-panel mode and other slots are empty, auto-populate from this video so preview works immediately
            if layoutMode == .threePanelVertical && slots.filter({ $0.url != nil }).count == 1 {
                autoSplitOneVideoIntoThree(slots[idx])
            }
            schedulePreview()
        } catch {
            showStatus("导入视频失败：\(error.localizedDescription)")
        }
    }

    private func buildRequest() -> LivePhotoExportRequest? {
        let activeClips: [LivePhotoClipInput]
        switch layoutMode {
        case .single:
            guard let first = slots.first(where: { $0.url != nil }), let url = first.url else { return nil }
            activeClips = [LivePhotoClipInput(url: url, startSeconds: first.startSeconds)]
        case .threePanelVertical:
            let valid = slots.compactMap { s -> LivePhotoClipInput? in
                guard let url = s.url else { return nil }
                return LivePhotoClipInput(url: url, startSeconds: s.startSeconds)
            }
            guard !valid.isEmpty else { return nil }
            activeClips = valid
        }

        return LivePhotoExportRequest(
            clips: activeClips,
            layout: layoutMode,
            borderStyle: borderStyle,
            outputSize: currentOutputSize,
            durationSeconds: durationSeconds,
            coverPositionRatio: coverRatio,
            colorLook: selectedLook
        )
    }

    @MainActor
    private func schedulePreview() {
        previewTask?.cancel()
        // Rebuilding the preview movie mid-export competes with the export decode/render.
        guard !isExporting else { return }
        guard let req = buildRequest() else {
            previewPlayer?.pause()
            previewPlayer = nil
            previewImage = nil
            removePreviewMovie()
            isRenderingPreview = false
            return
        }
        isRenderingPreview = true
        previewTask = Task {
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
                let movieURL = try await exporter.renderPreviewMovie(request: req)
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: movieURL)
                    return
                }
                let player = AVPlayer(url: movieURL)
                player.isMuted = true
                self.previewPlayer?.pause()
                self.previewPlayer = player
                self.previewImage = nil
                self.replacePreviewMovie(with: movieURL)
                self.isRenderingPreview = false
            } catch is CancellationError {
                // A newer request is already rendering.
            } catch {
                guard !Task.isCancelled else { return }
                let fallback = try? await exporter.renderPreviewComposite(request: req)
                guard !Task.isCancelled else { return }
                self.previewPlayer?.pause()
                self.previewPlayer = nil
                self.removePreviewMovie()
                self.previewImage = fallback
                self.isRenderingPreview = false
                if fallback == nil {
                    self.statusMessage = "预览生成失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func replacePreviewMovie(with newURL: URL) {
        if let old = previewMovieURL, old != newURL {
            try? FileManager.default.removeItem(at: old)
        }
        previewMovieURL = newURL
    }

    private func removePreviewMovie() {
        if let old = previewMovieURL {
            try? FileManager.default.removeItem(at: old)
        }
        previewMovieURL = nil
    }

    @MainActor
    private func runExport() async {
        guard let req = buildRequest() else { return }
        previewTask?.cancel()
        isRenderingPreview = false
        isExporting = true
        exportProgress = 0.02
        defer {
            isExporting = false
            if previewPlayer == nil && previewImage == nil {
                schedulePreview()
            } else {
                previewPlayer?.play()
            }
        }

        do {
            try await exporter.exportAndSave(request: req) { progress, text in
                Task { @MainActor in
                    self.exportProgress = progress
                    self.statusMessage = text
                }
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            showStatus("已成功导出实况照片 (Live Photo) 到手机相册！")
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            showStatus("导出失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    private func showStatus(_ text: String) {
        withAnimation { statusMessage = text }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if statusMessage == text && !isExporting {
                withAnimation { statusMessage = nil }
            }
        }
    }
}

// MARK: - Looping Preview Player

/// Plays the rendered preview movie on a loop inside the canvas.
private struct LoopingVideoPreview: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PreviewPlayerSurface {
        let view = PreviewPlayerSurface()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        context.coordinator.start(player: player)
        return view
    }

    func updateUIView(_ uiView: PreviewPlayerSurface, context: Context) {
        guard uiView.playerLayer.player !== player else { return }
        uiView.playerLayer.player = player
        context.coordinator.start(player: player)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        private var endObserver: NSObjectProtocol?

        func start(player: AVPlayer) {
            stop()
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: player.currentItem,
                queue: .main
            ) { [weak player] _ in
                player?.seek(to: .zero)
                player?.play()
            }
            player.play()
        }

        func stop() {
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
            }
            endObserver = nil
        }

        deinit { stop() }
    }

    final class PreviewPlayerSurface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
#endif
