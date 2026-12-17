#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import os
import SonyProtocolCore

private struct LiveViewOverlayFlags: Sendable {
    var showHistogram: Bool
    var maxFPS: Int
}

private enum CaptureMode: String, CaseIterable {
    case photo = "照片"
    case video = "视频"
}

/// Immersive dark 1-screen professional camera monitor:
/// - Non-blocking inline horizontal parameter wheel (watch exposure/filter live while adjusting)
/// - Floating HUD toggles (Histogram / Focus Peaking / MF step bar)
/// - Classic circular shutter / REC button with haptic feedback & auto live-view
struct RemoteControlView: View {
    let client: (any SonyCameraClient)?
    let deviceModel: String
    let accessMode: CameraAccessMode
    let autoStartLiveView: Bool
    let directShutter: Bool
    @Binding var statusText: String
    @ObservedObject var batchManager: BatchTransferManager

    // LiveView & overlays (0Hz SwiftUI diff via @StateObject LiveViewController with zero @Published props)
    @StateObject private var liveViewController = LiveViewController()
    @Environment(\.scenePhase) private var scenePhase
    @State private var isLiveViewRunning: Bool = false
    @State private var isStartingLiveView: Bool = false
    @State private var liveViewReceiverTask: Task<Void, Never>?
    @State private var liveViewDecoderTask: Task<Void, Never>?
    @State private var liveViewStream: SonyLiveViewStream?
    @State private var liveViewSessionToken: UUID = UUID()
    @AppStorage(AppPrefs.liveViewMaxFPS) private var liveViewMaxFPS: Int = 30
    @State private var overlayFlagsLock = OSAllocatedUnfairLock(
        initialState: LiveViewOverlayFlags(showHistogram: true, maxFPS: 30)
    )
    @State private var showHistogram: Bool = true
    @State private var showFocusPeaking: Bool = false
    @State private var showZebra: Bool = false
    @State private var activeLUTItem: StoredLUTItem?
    @State private var lutLoadToken: UUID = UUID()
    @ObservedObject private var lutStore = LUTLibraryStore.shared
    @State private var showMFBar: Bool = false
    @State private var focusNormalizedPoint: CGPoint?
    @State private var focusBoxColor: Color = AppleTheme.cameraGold
    @State private var focusToken: UUID = UUID()
    @State private var isAFHeld: Bool = false
    @State private var hasTouchTracking: Bool = false
    @State private var showShutterFlash: Bool = false
    @State private var userStoppedLiveView: Bool = false
    @State private var isViewVisible: Bool = false
    @State private var liveViewReconnectTask: Task<Void, Never>?
    @State private var liveViewReconnectAttempts: Int = 0

    // Viewfinder magnification (1x ... 5x) for precise focus checking & Touch AF
    @State private var vfZoomScale: CGFloat = 1.0
    @State private var vfLastZoomScale: CGFloat = 1.0
    @State private var vfPanOffset: CGSize = .zero
    @State private var vfLastPanOffset: CGSize = .zero

    // Pure App-side self-timer (0 = off, 2/5/10s — never modifies camera drive mode)
    @State private var selfTimerSeconds: Int = 0
    @State private var selfTimerRemaining: Int = 0
    @State private var selfTimerTask: Task<Void, Never>?

    // Camera properties & inline non-blocking picker
    @State private var properties: [UInt16: SonyDeviceProperty] = [:]
    @State private var isRefreshingProps: Bool = false
    @State private var activeInlinePropCode: UInt16?
    @State private var propertyWriteTokens: [UInt16: UUID] = [:]

    // Shutter / Video / Intervalometer
    @State private var captureMode: CaptureMode = .photo
    @State private var isBusy: Bool = false
    @State private var showShutterConfirm: Bool = false
    @State private var isRecordingVideo: Bool = false
    @State private var recordingSeconds: Int = 0
    @State private var recordingTimerTask: Task<Void, Never>?
    @State private var recordingErrorAlert: String?

    @State private var showIntervalSheet: Bool = false
    @State private var intervalStartDelay: Int = 3    // 拍摄开始时间（秒，0 = 立即）
    @State private var intervalSeconds: Int = 3       // 拍摄间隔（秒）
    @State private var intervalTotalShots: Int = 10   // 拍摄张数（0 = 不限）
    @State private var intervalShotsDone: Int = 0
    @State private var intervalCountdown: Int = 0
    @State private var intervalTask: Task<Void, Never>?
    @State private var intervalToken: UUID = UUID()

    private let exposedPropCodes: [SonyPropertyCode] = [
        .focusMode, .focusArea, .driveMode, .shutterSpeed, .fNumber, .iso, .exposureBias, .whiteBalance, .creativeLook
    ]

    private var isCameraInMF: Bool {
        guard let fm = properties[SonyPropertyCode.focusMode.rawValue]?.currentInt else { return false }
        let raw = UInt16(truncatingIfNeeded: fm)
        return raw == 0x0001 || raw == 0x8005 // MF or DMF
    }

    private var isTransferOnly: Bool {
        accessMode == .transferOnly
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 10) {
                // 1. Top compact monitor status bar
                topMonitorBar

                // 2. Viewfinder with floating HUD & Touch AF
                viewfinderCanvas

                // 3. Inline non-blocking parameter picker OR MF step bar
                if let code = activeInlinePropCode, let prop = resolvedProperty(forRawCode: code), prop.isInteractive {
                    inlinePropertyWheel(for: prop)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if showMFBar || isCameraInMF {
                    manualFocusStrip
                        .transition(.opacity)
                }

                // 4. Compact horizontal exposure & filter readout bar
                exposureStrip

                Spacer(minLength: 4)

                // 5. Subtle status toast line
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                    .padding(.horizontal)

                // 6. Classic bottom shutter deck (zero scroll, thumb-friendly)
                shutterDeck
            }
            .padding(.bottom, 10)
            .disabled(isTransferOnly)

            if isTransferOnly {
                transferOnlyNotice
            }
        }
        .preferredColorScheme(.dark)
        .confirmationDialog(
            "确认单次拍摄",
            isPresented: $showShutterConfirm,
            titleVisibility: .visible
        ) {
            Button("立即拍摄一张", role: .destructive) {
                Task { await fireShutterOnce() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将发送一次 S1/S2 快门序列（0x9207）。可在“设置”中开启点击快门直拍。")
        }
        .sheet(isPresented: $showIntervalSheet) {
            intervalConfigSheet
        }
        .alert("无法开始/停止录像", isPresented: Binding(
            get: { recordingErrorAlert != nil },
            set: { if !$0 { recordingErrorAlert = nil } }
        )) {
            Button("知道了", role: .cancel) { recordingErrorAlert = nil }
        } message: {
            Text(recordingErrorAlert ?? "")
        }
        .onAppear {
            isViewVisible = true
            guard client != nil, !isTransferOnly else { return }
            Task {
                await refreshProperties()
                if autoStartLiveView && !isLiveViewRunning && !userStoppedLiveView && isViewVisible {
                    await startLiveView()
                }
            }
        }
        .onDisappear {
            isViewVisible = false
            liveViewReconnectTask?.cancel()
            liveViewReconnectTask = nil
            selfTimerTask?.cancel()
            selfTimerTask = nil
            selfTimerRemaining = 0
            if isAFHeld {
                isAFHeld = false
                Task { try? await client?.setAutofocusHold(false) }
            }
            Task { await stopLiveView(userInitiated: false) }
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .background:
                liveViewReconnectTask?.cancel()
                liveViewReconnectTask = nil
                Task { await stopLiveView(userInitiated: false, preserveFrame: true) }
            case .active:
                guard isViewVisible, !isTransferOnly, client != nil,
                      autoStartLiveView, !isLiveViewRunning, !userStoppedLiveView else { return }
                Task { await startLiveView() }
            default:
                break
            }
        }
        .onChange(of: client == nil) { isDisconnected in
            if isDisconnected {
                liveViewReconnectTask?.cancel()
                liveViewReconnectTask = nil
                Task {
                    await stopLiveView(userInitiated: false)
                    stopIntervalometer()
                    stopRecordingTimer()
                    selfTimerTask?.cancel()
                    selfTimerTask = nil
                    selfTimerRemaining = 0
                    isAFHeld = false
                    hasTouchTracking = false
                    properties = [:]
                    activeInlinePropCode = nil
                    focusNormalizedPoint = nil
                    resetViewfinderZoom()
                }
            } else {
                Task {
                    guard !isTransferOnly, isViewVisible else { return }
                    userStoppedLiveView = false
                    await refreshProperties()
                    if autoStartLiveView && !isLiveViewRunning && isViewVisible {
                        await startLiveView()
                    }
                }
            }
        }
    }

    // MARK: - 1. Top Monitor Bar

    private var transferOnlyNotice: some View {
        VStack(spacing: 14) {
            Image(systemName: "paperplane.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.orange)
            Text("相机处于「发送到智能手机」模式")
                .font(.headline)
                .foregroundStyle(.white)
            Text("当前仅支持在「相册」中浏览与下载照片。\n如需遥控拍摄与实时取景，请在相机上切换到「遥控拍摄」（A7M5）或「使用智能手机控制」（α6400），再返回本页重新连接。")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: 340)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding()
    }

    private var topMonitorBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(client != nil ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                Text(client != nil ? deviceModel : "未连接")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }

            if let batt = properties[SonyPropertyCode.batteryLevel.rawValue]?.currentInt, batt >= 0, batt <= 100 {
                Label("\(batt)%", systemImage: batt > 20 ? "battery.75percent" : "battery.25percent")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(batt > 20 ? Color.white.opacity(0.85) : Color.red)
            }

            Spacer()

            Menu {
                ForEach(AppPrefs.liveViewFPSOptions, id: \.self) { fps in
                    Button {
                        liveViewMaxFPS = fps
                        overlayFlagsLock.withLock { $0.maxFPS = fps }
                    } label: {
                        if liveViewMaxFPS == fps {
                            Label("\(fps) fps", systemImage: "checkmark")
                        } else {
                            Text("\(fps) fps")
                        }
                    }
                }
            } label: {
                if isLiveViewRunning {
                    LiveViewFPSLabel(model: liveViewController.fpsModel)
                } else {
                    Text("\(liveViewMaxFPS) FPS")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Capsule())
                }
            }
            .onChange(of: liveViewMaxFPS) { newFPS in
                overlayFlagsLock.withLock { $0.maxFPS = newFPS }
            }

            Button {
                Task { await refreshProperties() }
            } label: {
                if isRefreshingProps {
                    ProgressView().scaleEffect(0.75).tint(.white)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .disabled(client == nil || isRefreshingProps)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .overlay(alignment: .bottom) {
            if batchManager.isPausedForLiveView {
                Label(
                    "已暂停传图（\(batchManager.completedCount)/\(batchManager.queue.count)）· 离开取景自动续传",
                    systemImage: "pause.circle.fill"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.82))
                .clipShape(Capsule())
                .offset(y: 26)
            }
        }
        .zIndex(1)
    }

    // MARK: - 2. Viewfinder Canvas + Floating HUD + Zoom & Dynamic Focus Box

    private struct FocusBoxSpec {
        let width: CGFloat
        let height: CGFloat
        let isTracking: Bool
        let isExpandedSpot: Bool
    }

    private func focusBoxSpec(in size: CGSize) -> FocusBoxSpec {
        let areaRaw = UInt16(truncatingIfNeeded: properties[SonyPropertyCode.focusArea.rawValue]?.currentInt ?? 0x0102)
        let h = max(size.height, 180)
        switch areaRaw {
        case 0x0101: // 点: 小(S)
            return FocusBoxSpec(width: h * 0.11, height: h * 0.11, isTracking: false, isExpandedSpot: false)
        case 0x0102: // 点: 中(M)
            return FocusBoxSpec(width: h * 0.19, height: h * 0.19, isTracking: false, isExpandedSpot: false)
        case 0x0103: // 点: 大(L)
            return FocusBoxSpec(width: h * 0.30, height: h * 0.30, isTracking: false, isExpandedSpot: false)
        case 0x0104: // 扩展点
            return FocusBoxSpec(width: h * 0.19, height: h * 0.19, isTracking: false, isExpandedSpot: true)
        case 0x0002: // 区
            return FocusBoxSpec(width: h * 0.46, height: h * 0.34, isTracking: false, isExpandedSpot: false)
        case 0x0001: // 广域
            return FocusBoxSpec(width: h * 0.64, height: h * 0.44, isTracking: false, isExpandedSpot: false)
        case 0x0003: // 中间固定
            return FocusBoxSpec(width: h * 0.21, height: h * 0.21, isTracking: false, isExpandedSpot: false)
        case 0x0204: // 跟踪: 点S
            return FocusBoxSpec(width: h * 0.11, height: h * 0.11, isTracking: true, isExpandedSpot: false)
        case 0x0205: // 跟踪: 点M
            return FocusBoxSpec(width: h * 0.19, height: h * 0.19, isTracking: true, isExpandedSpot: false)
        case 0x0206: // 跟踪: 点L
            return FocusBoxSpec(width: h * 0.30, height: h * 0.30, isTracking: true, isExpandedSpot: false)
        case 0x0207: // 跟踪: 扩展点
            return FocusBoxSpec(width: h * 0.19, height: h * 0.19, isTracking: true, isExpandedSpot: true)
        case 0x0202: // 跟踪: 区
            return FocusBoxSpec(width: h * 0.46, height: h * 0.34, isTracking: true, isExpandedSpot: false)
        case 0x0201: // 跟踪: 广域
            return FocusBoxSpec(width: h * 0.64, height: h * 0.44, isTracking: true, isExpandedSpot: false)
        case 0x0203: // 跟踪: 中间
            return FocusBoxSpec(width: h * 0.21, height: h * 0.21, isTracking: true, isExpandedSpot: false)
        default:
            return FocusBoxSpec(width: h * 0.19, height: h * 0.19, isTracking: false, isExpandedSpot: false)
        }
    }

    private func clampedViewfinderPan(_ proposed: CGSize, in size: CGSize, scale: CGFloat) -> CGSize {
        let maxX = max(0, (size.width * scale - size.width) / 2)
        let maxY = max(0, (size.height * scale - size.height) / 2)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }

    private func resetViewfinderZoom() {
        vfZoomScale = 1.0
        vfLastZoomScale = 1.0
        vfPanOffset = .zero
        vfLastPanOffset = .zero
    }

    private func cycleViewfinderZoom() {
        withAnimation(.easeInOut(duration: 0.2)) {
            if vfZoomScale < 1.5 {
                vfZoomScale = 2.0
            } else if vfZoomScale < 3.0 {
                vfZoomScale = 4.0
            } else {
                vfZoomScale = 1.0
                vfPanOffset = .zero
                vfLastPanOffset = .zero
            }
            vfLastZoomScale = vfZoomScale
        }
    }

    /// Computes the exact fitted image sub-rect inside the viewfinder container (handles 16:9 video, 4:3, 1:1, 3:2).
    private func fittedLiveViewRect(in container: CGSize) -> CGRect {
        let imgSize = liveViewController.layoutModel.frameSize
        guard imgSize.width > 0, imgSize.height > 0,
              container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imgSize.width, container.height / imgSize.height)
        let w = imgSize.width * scale
        let h = imgSize.height * scale
        return CGRect(
            x: (container.width - w) / 2,
            y: (container.height - h) / 2,
            width: w,
            height: h
        )
    }

    /// Maps a tap point on the (possibly zoomed & panned) viewfinder back to true sensor `[0, 1] x [0, 1]` coordinates,
    /// returning `nil` if tapped in the letterbox margin outside the live-view image.
    private func normalizedSensorPoint(from viewPoint: CGPoint, in container: CGSize) -> CGPoint? {
        let cx = container.width / 2
        let cy = container.height / 2
        let unpannedX = (viewPoint.x - cx - vfPanOffset.width) / max(vfZoomScale, 1.0) + cx
        let unpannedY = (viewPoint.y - cy - vfPanOffset.height) / max(vfZoomScale, 1.0) + cy
        let imgRect = fittedLiveViewRect(in: container)
        guard imgRect.width > 1, imgRect.height > 1,
              imgRect.contains(CGPoint(x: unpannedX, y: unpannedY)) else {
            return nil
        }
        return CGPoint(
            x: max(0, min(1, (unpannedX - imgRect.minX) / imgRect.width)),
            y: max(0, min(1, (unpannedY - imgRect.minY) / imgRect.height))
        )
    }

    private var viewfinderCanvas: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(white: 0.08))

                // Zoomable & pannable viewfinder layer (gestures attached ONLY here, never on HUD overlays)
                ZStack {
                    LiveViewImageSurface(
                        layoutModel: liveViewController.layoutModel,
                        renderer: liveViewController.renderer,
                        isConnected: client != nil
                    )

                    if let norm = focusNormalizedPoint {
                        LiveViewFocusOverlay(
                            layoutModel: liveViewController.layoutModel,
                            containerSize: geo.size,
                            normalizedPoint: norm,
                            focusBoxColor: focusBoxColor,
                            vfZoomScale: vfZoomScale,
                            focusAreaRaw: UInt16(truncatingIfNeeded: properties[SonyPropertyCode.focusArea.rawValue]?.currentInt ?? 0x0102)
                        )
                    }
                }
                .scaleEffect(vfZoomScale)
                .offset(vfPanOffset)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture()
                        .onEnded { value in
                            guard client != nil, isLiveViewRunning, geo.size.width > 0, geo.size.height > 0,
                                  let norm = normalizedSensorPoint(from: value.location, in: geo.size) else { return }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(.easeOut(duration: 0.15)) {
                                focusNormalizedPoint = norm
                            }
                            Task { await performTouchFocus(nx: norm.x, ny: norm.y) }
                        }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { scale in
                            let next = min(max(vfLastZoomScale * scale, 1.0), 5.0)
                            vfZoomScale = next
                            vfPanOffset = clampedViewfinderPan(vfPanOffset, in: geo.size, scale: next)
                        }
                        .onEnded { _ in
                            if vfZoomScale <= 1.05 {
                                withAnimation(.easeOut(duration: 0.18)) { resetViewfinderZoom() }
                            } else {
                                vfLastZoomScale = vfZoomScale
                                vfPanOffset = clampedViewfinderPan(vfPanOffset, in: geo.size, scale: vfZoomScale)
                                vfLastPanOffset = vfPanOffset
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8)
                        .onChanged { value in
                            guard vfZoomScale > 1.05 else { return }
                            let proposed = CGSize(
                                width: vfLastPanOffset.width + value.translation.width,
                                height: vfLastPanOffset.height + value.translation.height
                            )
                            vfPanOffset = clampedViewfinderPan(proposed, in: geo.size, scale: vfZoomScale)
                        }
                        .onEnded { _ in
                            vfLastPanOffset = vfPanOffset
                        }
                )

                // Crisp 120ms shutter flash confirmation
                if showShutterFlash {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.white.opacity(0.65))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                // Pure App-side countdown overlay (self-timer / interval start delay)
                if selfTimerRemaining > 0 || intervalCountdown > 0 {
                    let count = selfTimerRemaining > 0 ? selfTimerRemaining : intervalCountdown
                    Text("\(count)")
                        .font(.system(size: 56, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.75), radius: 10)
                        .allowsHitTesting(false)
                }

                // Floating HUD overlays
                VStack {
                    HStack(spacing: 6) {
                        if isRecordingVideo {
                            HStack(spacing: 5) {
                                Circle().fill(Color.red).frame(width: 8, height: 8)
                                Text("REC \(formatDuration(recordingSeconds))")
                                    .font(.caption2.monospacedDigit().bold())
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.75))
                            .clipShape(Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                        }
                        if hasTouchTracking {
                            hudPill("取消追踪", active: true, activeColor: AppleTheme.cameraGold) {
                                Task { await performCancelTouchTracking() }
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                        }
                        Spacer(minLength: 4)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                hudPill(
                                    vfZoomScale > 1.05 ? String(format: "%.1f×", vfZoomScale) : "放大",
                                    active: vfZoomScale > 1.05,
                                    activeColor: AppleTheme.cameraGold
                                ) {
                                    cycleViewfinderZoom()
                                }
                                hudPill("人眼锁", active: isAFHeld, activeColor: .green) {
                                    Task { await toggleAFHold() }
                                }
                                hudPill("直方图", active: showHistogram, activeColor: .blue) {
                                    showHistogram.toggle()
                                    overlayFlagsLock.withLock { $0.showHistogram = showHistogram }
                                    if !showHistogram {
                                        liveViewController.histogramModel.clear()
                                    }
                                }
                                hudPill("峰值", active: showFocusPeaking, activeColor: .red) {
                                    showFocusPeaking.toggle()
                                    liveViewController.renderer.showFocusPeaking = showFocusPeaking
                                }
                                hudPill("斑马", active: showZebra, activeColor: .orange) {
                                    showZebra.toggle()
                                    liveViewController.renderer.showZebra = showZebra
                                }
                                Menu {
                                    Button {
                                        lutLoadToken = UUID()
                                        activeLUTItem = nil
                                        liveViewController.renderer.applyPreparedLUT(nil)
                                    } label: {
                                        if activeLUTItem == nil {
                                            Label("原片（无 LUT）", systemImage: "checkmark")
                                        } else {
                                            Text("原片（无 LUT）")
                                        }
                                    }
                                    if !lutStore.savedLUTs.isEmpty {
                                        Divider()
                                        ForEach(lutStore.savedLUTs) { item in
                                            Button {
                                                let token = UUID()
                                                lutLoadToken = token
                                                Task.detached(priority: .userInitiated) {
                                                    do {
                                                        let parsed = try ParsedCubeLUT.parse(from: item.fileURL)
                                                        let prepared = PreparedMetalLUT.prepare(from: parsed)
                                                        await MainActor.run {
                                                            guard self.lutLoadToken == token else { return }
                                                            self.activeLUTItem = item
                                                            self.liveViewController.renderer.applyPreparedLUT(prepared)
                                                        }
                                                    } catch {
                                                        await MainActor.run {
                                                            guard self.lutLoadToken == token else { return }
                                                            self.statusText = "加载 LUT 失败：\(error.localizedDescription)"
                                                        }
                                                    }
                                                }
                                            } label: {
                                                if activeLUTItem == item {
                                                    Label(item.name, systemImage: "checkmark")
                                                } else {
                                                    Text(item.name)
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    Text(activeLUTItem == nil ? "LUT" : "LUT✓")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(activeLUTItem != nil ? .white : .white.opacity(0.85))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(activeLUTItem != nil ? Color.purple : Color.black.opacity(0.55))
                                        .clipShape(Capsule())
                                }
                                hudPill("MF", active: showMFBar || isCameraInMF, activeColor: AppleTheme.cameraGold) {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        activeInlinePropCode = nil
                                        showMFBar.toggle()
                                    }
                                }
                            }
                        }
                    }
                    .padding(8)

                    Spacer()

                    if showHistogram && isLiveViewRunning {
                        HStack {
                            Spacer()
                            LiveViewHistogramContainer(model: liveViewController.histogramModel)
                                .frame(width: 108, height: 44)
                                .padding(8)
                        }
                    }
                }
            }
        }
        .aspectRatio(3.0 / 2.0, contentMode: .fit)
        .padding(.horizontal, 8)
    }

    private func hudPill(_ title: String, active: Bool, activeColor: Color, action: @escaping () -> Void) -> some View {
        let isLightActive = active && activeColor == AppleTheme.cameraGold
        return Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isLightActive ? .black : .white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(active ? activeColor.opacity(0.92) : Color.black.opacity(0.55))
                .clipShape(Capsule())
        }
    }

    // MARK: - 3. Inline Non-Blocking Parameter Wheel & MF Strip

    private func inlinePropertyWheel(for prop: SonyDeviceProperty) -> some View {
        let title = SonyPropertyCode(rawValue: prop.code).map(localizedPropName) ?? ""
        return VStack(spacing: 6) {
            HStack {
                Text("调节 \(title)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
                Spacer()
                Button("收起") {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeInlinePropCode = nil
                    }
                }
                .font(.caption2)
                .foregroundStyle(AppleTheme.cameraGold)
            }
            .padding(.horizontal, 14)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(prop.settableValues, id: \.self) { val in
                            let selected = (val == prop.currentInt)
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                Task { await writeProperty(prop, value: val) }
                            } label: {
                                Text(SonyDeviceProperty.format(code: prop.code, value: val))
                                    .font(.caption.weight(selected ? .bold : .medium).monospacedDigit())
                                    .foregroundStyle(selected ? .black : .white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(selected ? AppleTheme.cameraGold : Color(white: 0.2))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .id(val)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .onAppear {
                    proxy.scrollTo(prop.currentInt, anchor: .center)
                }
            }
            .id(prop.code)
        }
        .padding(.vertical, 6)
        .background(Color(white: 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 10)
    }

    private var manualFocusStrip: some View {
        HStack(spacing: 6) {
            Text("MF")
                .font(.caption2.bold())
                .foregroundStyle(AppleTheme.cameraGold)
                .padding(.trailing, 2)
            mfStepButton("近<<<", steps: -7)
            mfStepButton("近<<", steps: -3)
            mfStepButton("近<", steps: -1)
            mfStepButton("远>", steps: 1)
            mfStepButton("远>>", steps: 3)
            mfStepButton("远>>>", steps: 7)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(white: 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 10)
    }

    private func mfStepButton(_ label: String, steps: Int16) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task { await stepManualFocus(steps) }
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(Color(white: 0.22))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .disabled(client == nil)
    }

    // MARK: - 4. Exposure Strip

    private func resolvedProperty(for code: SonyPropertyCode) -> SonyDeviceProperty? {
        if code == .creativeLook {
            if let modern = properties[SonyPropertyCode.creativeLook.rawValue] {
                return modern
            }
            return properties[SonyPropertyCode.legacyCreativeStyle.rawValue]
        }
        return properties[code.rawValue]
    }

    private func resolvedProperty(forRawCode raw: UInt16) -> SonyDeviceProperty? {
        if raw == SonyPropertyCode.creativeLook.rawValue {
            return resolvedProperty(for: .creativeLook)
        }
        return properties[raw]
    }

    private var exposureStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(exposedPropCodes, id: \.rawValue) { propCode in
                    let prop = resolvedProperty(for: propCode)
                    let isActive = (activeInlinePropCode == propCode.rawValue)
                    Button {
                        if let prop, prop.isInteractive {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                activeInlinePropCode = isActive ? nil : propCode.rawValue
                            }
                        } else {
                            Task { await refreshProperties() }
                        }
                    } label: {
                        VStack(spacing: 2) {
                            Text(localizedPropName(propCode))
                                .font(.system(size: 10))
                                .foregroundStyle(isActive ? .black.opacity(0.75) : .white.opacity(0.6))
                            Text(prop?.formattedCurrentValue() ?? "--")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(isActive ? .black : (prop?.isInteractive == true ? .white : .white.opacity(0.4)))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(isActive ? AppleTheme.cameraGold : Color(white: 0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .disabled(client == nil)
                }
            }
            .padding(.horizontal, 10)
        }
    }

    // MARK: - 6. Classic Camera Bottom Shutter Deck

    private var shutterDeck: some View {
        VStack(spacing: 12) {
            // Photo / Video Mode Switcher
            HStack(spacing: 20) {
                ForEach(CaptureMode.allCases, id: \.rawValue) { mode in
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            captureMode = mode
                        }
                    } label: {
                        Text(mode.rawValue)
                            .font(.caption.weight(captureMode == mode ? .bold : .medium))
                            .foregroundStyle(captureMode == mode ? AppleTheme.cameraGold : .white.opacity(0.55))
                    }
                }
            }

            HStack {
                // Left: Pure App-side Timer / Intervalometer button
                Button {
                    if intervalTask != nil {
                        stopIntervalometer()
                    } else {
                        showIntervalSheet = true
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: intervalTask != nil ? "stop.circle.fill" : "timer")
                            .font(.title2)
                            .foregroundStyle(
                                (intervalTask != nil || selfTimerSeconds > 0)
                                    ? AppleTheme.cameraGold
                                    : .white.opacity(0.85)
                            )
                        Text(intervalTask != nil
                             ? "\(intervalShotsDone)/\(intervalTotalShots == 0 ? "∞" : "\(intervalTotalShots)")"
                             : (selfTimerSeconds > 0 ? "定时 \(selfTimerSeconds)s" : "定时/间隔"))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(
                                (intervalTask != nil || selfTimerSeconds > 0)
                                    ? AppleTheme.cameraGold
                                    : .white.opacity(0.65)
                            )
                    }
                    .frame(width: 68)
                }
                .disabled(client == nil || (isBusy && intervalTask == nil))

                Spacer()

                // Center: Classic Circular Shutter / Record Button
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    if captureMode == .video {
                        Task { await toggleVideoRecording() }
                    } else if directShutter {
                        Task { await fireShutterOnce() }
                    } else {
                        showShutterConfirm = true
                    }
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white, lineWidth: 4)
                            .frame(width: 72, height: 72)

                        if captureMode == .video {
                            if isRecordingVideo {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.red)
                                    .frame(width: 28, height: 28)
                            } else {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 58, height: 58)
                            }
                        } else {
                            Circle()
                                .fill(isBusy ? Color.white.opacity(0.5) : Color.white)
                                .frame(width: 58, height: 58)
                        }
                    }
                }
                .disabled(client == nil || isBusy || (captureMode == .photo && intervalTask != nil))

                Spacer()

                // Right: AF + LiveView quick stack
                HStack(spacing: 14) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        Task { await performAF() }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "viewfinder")
                                .font(.title3)
                            Text("AF")
                                .font(.caption2)
                        }
                        .foregroundStyle(.white.opacity(0.9))
                    }
                    .disabled(client == nil || isBusy)

                    Button {
                        if isLiveViewRunning {
                            Task { await stopLiveView(userInitiated: true) }
                        } else {
                            userStoppedLiveView = false
                            Task { await startLiveView() }
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: isLiveViewRunning ? "eye.fill" : "eye.slash")
                                .font(.title3)
                            Text(isLiveViewRunning ? "停流" : "取景")
                                .font(.caption2)
                        }
                        .foregroundStyle(isLiveViewRunning ? .blue : .white.opacity(0.75))
                    }
                    .disabled(client == nil)
                }
                .frame(width: 82)
            }
            .padding(.horizontal, 20)
        }
    }

    // MARK: - Interval Sheet (Aligned with Sony A7M5 Interval Shoot Menu)

    private var estimatedTotalDurationText: String {
        guard intervalTotalShots > 0 else { return "不限时长（手动停止）" }
        let totalSec = intervalStartDelay + max(0, intervalTotalShots - 1) * intervalSeconds
        if totalSec < 60 { return "\(totalSec) 秒" }
        let mins = totalSec / 60
        let secs = totalSec % 60
        return secs == 0 ? "\(mins) 分钟" : "\(mins) 分 \(secs) 秒"
    }

    private var intervalConfigSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("单张倒计时自拍", selection: $selfTimerSeconds) {
                        Text("关闭（立即拍摄）").tag(0)
                        Text("2 秒倒计时").tag(2)
                        Text("5 秒倒计时").tag(5)
                        Text("10 秒倒计时").tag(10)
                    }
                } header: {
                    Text("手机端单张定时拍摄")
                } footer: {
                    Text("纯手机端计时触发快门，绝不修改相机本身的驱动模式、自拍或间隔拍摄设置。")
                }

                Section("手机端间隔拍摄") {
                    Picker("拍摄开始时间", selection: $intervalStartDelay) {
                        Text("立即开始 (0 秒)").tag(0)
                        Text("1 秒后").tag(1)
                        Text("2 秒后").tag(2)
                        Text("3 秒后").tag(3)
                        Text("5 秒后").tag(5)
                        Text("10 秒后").tag(10)
                        Text("30 秒后").tag(30)
                        Text("60 秒后").tag(60)
                    }

                    Stepper(value: $intervalSeconds, in: 1...600) {
                        HStack {
                            Text("拍摄间隔")
                            Spacer()
                            Text("\(intervalSeconds) 秒")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }

                    Picker("拍摄张数", selection: $intervalTotalShots) {
                        Text("5 张").tag(5)
                        Text("10 张").tag(10)
                        Text("20 张").tag(20)
                        Text("30 张").tag(30)
                        Text("50 张").tag(50)
                        Text("100 张").tag(100)
                        Text("300 张").tag(300)
                        Text("不限张数 (∞)").tag(0)
                    }
                }

                Section("间隔拍摄预览") {
                    LabeledContent("预计总时长", value: estimatedTotalDurationText)
                }

                Section {
                    Button {
                        showIntervalSheet = false
                        startIntervalometer()
                    } label: {
                        Text(intervalStartDelay == 0 ? "立即开始间隔拍摄" : "\(intervalStartDelay) 秒后开始间隔拍摄")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle("定时与间隔拍摄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { showIntervalSheet = false }
                }
            }
        }
    }

    // MARK: - Camera Actions

    @MainActor
    private func refreshProperties() async {
        guard let client else { return }
        isRefreshingProps = true
        defer { isRefreshingProps = false }
        do {
            let props = try await client.fetchProperties()
            properties = props
            if let rec = props[SonyPropertyCode.recordingState.rawValue] {
                isRecordingVideo = (rec.currentInt != 0)
            }
            statusText = "参数已同步"
        } catch {
            statusText = "同步参数失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func writeProperty(_ prop: SonyDeviceProperty, value: Int64) async {
        guard let client else { return }
        let label = SonyDeviceProperty.format(code: prop.code, value: value)
        let token = UUID()
        propertyWriteTokens[prop.code] = token

        // Optimistically reflect the chosen value immediately so the UI responds on the 1st tap
        let previous = properties[prop.code]
        properties[prop.code] = prop.withCurrentInt(value)
        statusText = "正在应用 \(label)..."

        do {
            try await client.setProperty(code: prop.code, dataType: prop.dataType, value: value)
            guard propertyWriteTokens[prop.code] == token else { return }
            statusText = "已设为 \(label)"

            if prop.code == SonyPropertyCode.focusArea.rawValue {
                // Immediately preview the new S/M/L/Zone/Wide focus box size on the viewfinder
                let fToken = UUID()
                focusToken = fToken
                focusBoxColor = AppleTheme.cameraGold
                withAnimation(.easeOut(duration: 0.15)) {
                    focusNormalizedPoint = focusNormalizedPoint ?? CGPoint(x: 0.5, y: 0.5)
                }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    if focusToken == fToken {
                        withAnimation { focusNormalizedPoint = nil }
                    }
                }
            }

            // A7M5 returns 0x2001 OK before its internal state machine updates the 0x9209 table (~150ms).
            // Wait briefly before reading back so we never overwrite the UI with the stale pre-change value.
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard propertyWriteTokens[prop.code] == token else { return }
            if let synced = try? await client.fetchProperties() {
                guard propertyWriteTokens[prop.code] == token else { return }
                if synced[prop.code]?.currentInt == value {
                    properties = synced
                } else {
                    // Camera still committing — wait a moment and confirm once more
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard propertyWriteTokens[prop.code] == token else { return }
                    if let confirmed = try? await client.fetchProperties() {
                        properties = confirmed
                    }
                }
                if let rec = properties[SonyPropertyCode.recordingState.rawValue] {
                    isRecordingVideo = (rec.currentInt != 0)
                }
            }
        } catch {
            if propertyWriteTokens[prop.code] == token, let previous {
                properties[prop.code] = previous
            }
            statusText = "设置失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func stepManualFocus(_ steps: Int16) async {
        guard let client else { return }
        let dir = steps < 0 ? "近焦" : "远焦"
        statusText = "手动调焦 \(dir) (\(steps))..."
        do {
            try await client.adjustManualFocus(steps: steps)
            statusText = "手动调焦 \(dir) 完成"
        } catch {
            statusText = "调焦失败（请确认相机为 MF 模式）"
        }
    }

    @MainActor
    private func performAF() async {
        guard let client else { return }
        isBusy = true
        defer { isBusy = false }
        // Single-shot AF releases S1 at completion, so clear the hold badge to stay in sync.
        isAFHeld = false
        statusText = "正在启动机身自动对焦..."
        do {
            let result = try await client.triggerAutofocus()
            UINotificationFeedbackGenerator().notificationOccurred(result.isFocused ? .success : .warning)
            statusText = result.localizedLabel
        } catch {
            statusText = "对焦失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func toggleAFHold() async {
        guard let client else { return }
        let next = !isAFHeld
        do {
            try await client.setAutofocusHold(next)
            isAFHeld = next
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            statusText = next ? "已开启持续半按追焦（机身人眼识别实时生效）" : "已释放持续追焦"
        } catch {
            isAFHeld = false
            statusText = "持续追焦切换失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func performCancelTouchTracking() async {
        guard let client else { return }
        do {
            try await client.cancelTouchTracking()
            hasTouchTracking = false
            focusNormalizedPoint = nil
            statusText = "已取消触控追踪"
        } catch {
            statusText = "取消追踪失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func performTouchFocus(nx: Double, ny: Double) async {
        guard let client else { return }
        isAFHeld = false
        let token = UUID()
        focusToken = token
        focusBoxColor = AppleTheme.cameraGold
        statusText = "触控对焦 / 人眼识别中..."
        do {
            let result = try await client.touchFocus(normalizedX: nx, normalizedY: ny)
            focusBoxColor = result.isFocused ? .green : .red
            if result == .tracking {
                hasTouchTracking = true
            }
            UINotificationFeedbackGenerator().notificationOccurred(result.isFocused ? .success : .warning)
            statusText = "触控对焦：\(result.localizedLabel)"
        } catch {
            focusBoxColor = .red
            statusText = "触控对焦失败：\(error.localizedDescription)"
        }
        try? await Task.sleep(nanoseconds: 1_400_000_000)
        if focusToken == token {
            withAnimation { focusNormalizedPoint = nil }
        }
    }

    @MainActor
    private func triggerShutterFlash() {
        withAnimation(.easeIn(duration: 0.05)) {
            showShutterFlash = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 110_000_000)
            withAnimation(.easeOut(duration: 0.14)) {
                showShutterFlash = false
            }
        }
    }

    @MainActor
    private func fireShutterOnce() async {
        guard let client else { return }
        isBusy = true
        defer { isBusy = false }

        // Pure App-side self-timer countdown (never touches camera drive mode)
        if selfTimerSeconds > 0 {
            for rem in stride(from: selfTimerSeconds, through: 1, by: -1) {
                if Task.isCancelled { selfTimerRemaining = 0; return }
                selfTimerRemaining = rem
                statusText = "倒计时拍摄：\(rem) 秒..."
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            selfTimerRemaining = 0
        }

        if isAFHeld {
            isAFHeld = false
            try? await client.setAutofocusHold(false)
        }

        statusText = "正在拍摄..."
        do {
            try await client.triggerSingleShutter()
            triggerShutterFlash()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            statusText = "已拍摄完成"
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            statusText = "拍照失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func toggleVideoRecording() async {
        guard let client else { return }
        isBusy = true
        defer { isBusy = false }

        if isAFHeld {
            isAFHeld = false
            try? await client.setAutofocusHold(false)
        }

        let wasRecording = isRecordingVideo
        statusText = wasRecording ? "正在停止录像..." : "正在启动相机录像..."

        do {
            try await client.toggleMovieRecording()

            // Verify real camera recording state (0xD21D) instead of blindly toggling UI.
            try? await Task.sleep(nanoseconds: 350_000_000)
            var actualRecording = !wasRecording
            if let props = try? await client.fetchProperties(),
               let recProp = props[SonyPropertyCode.recordingState.rawValue] {
                properties = props
                actualRecording = (recProp.currentInt != 0)
                if actualRecording == wasRecording {
                    // Give the camera one more brief moment to finish state transition
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    if let retryProps = try? await client.fetchProperties(),
                       let retryRec = retryProps[SonyPropertyCode.recordingState.rawValue] {
                        properties = retryProps
                        actualRecording = (retryRec.currentInt != 0)
                    }
                }
            }

            if !wasRecording && !actualRecording {
                // Camera rejected movie start (e.g. "正在写入存储卡，无法操作")
                isRecordingVideo = false
                stopRecordingTimer()
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                statusText = "相机拒绝开始录像"
                recordingErrorAlert = """
                相机未能开始录像（机身可能提示“正在写入存储卡，无法操作”）。

                常见原因（并非 CFexpress 卡慢）：
                1. 相机「遥控拍摄设置 → 静态影像保存目的地」设为“目的地+拍摄装置”时，此前遥控拍的照片会留在机身待传缓存中，导致机身锁定录像功能。
                2. 当前拍摄模式或机内写入尚未完全结束。

                建议：将「静态影像保存目的地」改为「仅拍摄装置」，或在相机端退出并重进遥控拍摄后重试。
                """
                return
            }

            if wasRecording && actualRecording {
                // Camera failed to stop recording — keep existing timer running without resetting to 00:00!
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                statusText = "相机仍在录制中，请再试一次停止"
                return
            }

            isRecordingVideo = actualRecording
            if actualRecording {
                startRecordingTimer()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                statusText = "视频录制中..."
            } else {
                stopRecordingTimer()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                statusText = "已停止录像"
            }
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            statusText = "录像控制失败：\(error.localizedDescription)"
            recordingErrorAlert = "录像指令发送失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func startRecordingTimer() {
        stopRecordingTimer()
        recordingSeconds = 0
        recordingTimerTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                recordingSeconds += 1
            }
        }
    }

    @MainActor
    private func stopRecordingTimer() {
        recordingTimerTask?.cancel()
        recordingTimerTask = nil
        recordingSeconds = 0
    }

    @MainActor
    private func startIntervalometer() {
        guard let client else { return }
        stopIntervalometer()
        intervalShotsDone = 0
        intervalCountdown = intervalStartDelay
        let startDelay = max(0, intervalStartDelay)
        let total = intervalTotalShots
        let gapSec = max(1, intervalSeconds)
        let token = UUID()
        intervalToken = token

        intervalTask = Task {
            // 1. Start delay countdown (拍摄开始时间)
            if startDelay > 0 {
                for remaining in stride(from: startDelay, through: 1, by: -1) {
                    if Task.isCancelled { break }
                    intervalCountdown = remaining
                    statusText = "间隔拍摄：\(remaining) 秒后开始..."
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                intervalCountdown = 0
            }

            // 2. Shooting loop (拍摄间隔 × 拍摄张数)
            while !Task.isCancelled {
                if total > 0 && intervalShotsDone >= total { break }
                let shotNum = intervalShotsDone + 1
                let shotStartedAt = Date()
                statusText = "间隔拍摄第 \(shotNum)/\(total == 0 ? "∞" : "\(total)") 张..."
                do {
                    try await client.triggerSingleShutter()
                    triggerShutterFlash()
                    intervalShotsDone += 1
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    statusText = "已完成 \(intervalShotsDone)/\(total == 0 ? "∞" : "\(total)") 张"
                } catch {
                    statusText = "间隔拍出错已停止：\(error.localizedDescription)"
                    break
                }
                if total > 0 && intervalShotsDone >= total { break }

                // Maintain accurate cadence accounting for shutter execution time
                let elapsed = Date().timeIntervalSince(shotStartedAt)
                let waitSec = max(0.2, Double(gapSec) - elapsed)
                let wholeSec = Int(ceil(waitSec))
                if wholeSec >= 2 {
                    var rem = wholeSec
                    while rem > 0 && !Task.isCancelled {
                        intervalCountdown = rem
                        statusText = "已完成 \(intervalShotsDone)/\(total == 0 ? "∞" : "\(total)") 张 • 下一张 \(rem)s"
                        let sleepNS = rem == wholeSec
                            ? UInt64(max(0.1, waitSec - Double(wholeSec - 1)) * 1_000_000_000)
                            : 1_000_000_000
                        try? await Task.sleep(nanoseconds: sleepNS)
                        rem -= 1
                    }
                    intervalCountdown = 0
                } else {
                    try? await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                }
            }

            if intervalToken == token {
                intervalCountdown = 0
                intervalTask = nil
                if !Task.isCancelled && total > 0 && intervalShotsDone >= total {
                    statusText = "间隔拍摄全部完成（共 \(intervalShotsDone) 张）"
                }
            }
        }
    }

    @MainActor
    private func stopIntervalometer() {
        intervalToken = UUID()
        intervalTask?.cancel()
        intervalTask = nil
        intervalCountdown = 0
    }

    @MainActor
    private func startLiveView() async {
        guard let client, !isLiveViewRunning, !isStartingLiveView else { return }
        // Option A concurrency: gracefully pause active batch transfer at chunk boundary before LiveView.
        if batchManager.isRunning {
            batchManager.pauseForLiveView()
        }
        isStartingLiveView = true
        defer { isStartingLiveView = false }
        statusText = "正在开启实时取景..."
        do {
            let stream = try await client.openLiveViewStream()
            // Guard against the user leaving the Remote tab or stopping LiveView while opening.
            guard isViewVisible, !userStoppedLiveView, self.client != nil else {
                await stream.close()
                batchManager.resumeIfPausedForLiveView()
                return
            }
            let token = UUID()
            liveViewSessionToken = token
            liveViewStream = stream
            isLiveViewRunning = true
            statusText = "点击取景画面可触控对焦"

            overlayFlagsLock.withLock {
                $0.showHistogram = showHistogram
                $0.maxFPS = liveViewMaxFPS
            }
            liveViewController.renderer.showFocusPeaking = showFocusPeaking
            liveViewController.renderer.showZebra = showZebra

            // Decouple network drain from decode/analyze via bufferingNewest(1) so stale frames drop automatically.
            let (frameStream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let flagsLock = overlayFlagsLock
            let controller = liveViewController

            liveViewReceiverTask = Task.detached(priority: .userInitiated) {
                defer { continuation.finish() }
                while !Task.isCancelled {
                    do {
                        let jpeg = try await stream.nextJPEGFrame()
                        if !jpeg.isEmpty {
                            continuation.yield(jpeg)
                        }
                    } catch {
                        await MainActor.run {
                            if self.liveViewSessionToken == token {
                                Task { await self.handleLiveViewStreamInterruption(matching: token) }
                            }
                        }
                        break
                    }
                }
            }

            let useMetal = controller.renderer.isMetalAvailable
            liveViewDecoderTask = Task.detached(priority: .userInitiated) {
                let processor = LiveViewProcessor()
                var frames = 0
                var windowStart = Date()
                var lastDecodedUptime: TimeInterval = 0
                for await jpeg in frameStream {
                    if Task.isCancelled { break }
                    let flags = flagsLock.withLock { $0 }
                    let nowUptime = ProcessInfo.processInfo.systemUptime
                    if flags.maxFPS < 30 {
                        let minInterval = (1.0 / Double(max(10, flags.maxFPS))) - 0.002
                        if (nowUptime - lastDecodedUptime) < minInterval {
                            continue
                        }
                    }
                    guard let analysis = processor.process(
                        jpegData: jpeg,
                        enableHistogram: flags.showHistogram,
                        targetFPS: flags.maxFPS,
                        outputBGRXForMetal: useMetal
                    ) else { continue }
                    lastDecodedUptime = nowUptime

                    frames += 1
                    let now = Date()
                    let elapsed = now.timeIntervalSince(windowStart)
                    var computedFPS: Double?
                    if elapsed >= 1.0 {
                        computedFPS = Double(frames) / elapsed
                        frames = 0
                        windowStart = now
                    }
                    await MainActor.run {
                        guard self.liveViewSessionToken == token, self.isLiveViewRunning else { return }
                        if self.liveViewReconnectAttempts != 0 {
                            self.liveViewReconnectAttempts = 0
                        }
                        controller.presentFrame(analysis)
                        if let fps = computedFPS {
                            controller.fpsModel.fps = fps
                        }
                    }
                }
            }
        } catch {
            statusText = "开启取景失败：\(error.localizedDescription)"
            if liveViewReconnectAttempts == 0 {
                batchManager.resumeIfPausedForLiveView()
            }
        }
    }

    /// Automatically recovers stalled HTTP LiveView streams (e.g., after a 10-shot burst on A7M5)
    /// with a cancellable retry loop that stops immediately if the user leaves the tab or disconnects.
    @MainActor
    private func handleLiveViewStreamInterruption(matching token: UUID) async {
        guard liveViewSessionToken == token else { return }
        await stopLiveView(ifMatching: token, userInitiated: false, preserveFrame: true)

        guard !userStoppedLiveView, isViewVisible, client != nil else {
            liveViewController.clear()
            statusText = "实时取景已停止"
            return
        }

        liveViewReconnectTask?.cancel()
        liveViewReconnectTask = Task { @MainActor in
            for attempt in 1...5 {
                guard !Task.isCancelled, !userStoppedLiveView, isViewVisible, let activeClient = self.client else {
                    return
                }
                guard await activeClient.isSessionAlive() else { break }
                liveViewReconnectAttempts = attempt
                statusText = "取景流短暂中断，正在自动恢复（\(attempt)/5）..."
                try? await Task.sleep(nanoseconds: UInt64(450_000_000 * attempt))
                guard !Task.isCancelled, !userStoppedLiveView, isViewVisible, self.client != nil, !isLiveViewRunning else {
                    return
                }
                await startLiveView()
                if isLiveViewRunning {
                    return
                }
            }
            if !isLiveViewRunning {
                liveViewController.clear()
                statusText = "实时取景已断开，点击右下角重新开启"
                batchManager.resumeIfPausedForLiveView()
            }
        }
    }

    @MainActor
    private func stopLiveView(
        ifMatching token: UUID? = nil,
        userInitiated: Bool = false,
        preserveFrame: Bool = false
    ) async {
        if let token, liveViewSessionToken != token { return }
        if userInitiated {
            userStoppedLiveView = true
            liveViewReconnectAttempts = 0
        }
        liveViewSessionToken = UUID()
        liveViewReceiverTask?.cancel()
        liveViewReceiverTask = nil
        liveViewDecoderTask?.cancel()
        liveViewDecoderTask = nil
        if let stream = liveViewStream {
            await stream.close()
            liveViewStream = nil
        }
        isLiveViewRunning = false
        if !preserveFrame {
            liveViewController.clear()
        }
        if userInitiated || !isViewVisible {
            batchManager.resumeIfPausedForLiveView()
        }
        focusNormalizedPoint = nil
    }

    private func localizedPropName(_ code: SonyPropertyCode) -> String {
        switch code {
        case .focusMode:           return "对焦模式"
        case .focusArea:           return "对焦区域"
        case .driveMode:           return "单拍/连拍"
        case .focusIndication:     return "合焦状态"
        case .batteryLevel:        return "电量"
        case .shutterSpeed:        return "快门"
        case .fNumber:             return "光圈"
        case .iso:                 return "ISO"
        case .exposureBias:        return "EV"
        case .whiteBalance:        return "白平衡"
        case .creativeLook:        return "滤镜"
        case .legacyCreativeStyle: return "滤镜"
        case .pictureEffect:       return "效果"
        case .recordingState:      return "录像"
        case .liveViewURL:         return "取景"
        }
    }

    private func formatDuration(_ sec: Int) -> String {
        String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}

private struct LiveViewFocusOverlay: View {
    @ObservedObject var layoutModel: LiveViewLayoutModel
    let containerSize: CGSize
    let normalizedPoint: CGPoint
    let focusBoxColor: Color
    let vfZoomScale: CGFloat
    let focusAreaRaw: UInt16

    var body: some View {
        let imgRect = fittedRect()
        let spec = boxSpec(in: imgRect.size)
        let pt = CGPoint(
            x: imgRect.minX + normalizedPoint.x * imgRect.width,
            y: imgRect.minY + normalizedPoint.y * imgRect.height
        )
        ZStack {
            if spec.isExpandedSpot {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(focusBoxColor.opacity(0.75), style: StrokeStyle(lineWidth: 1.5 / vfZoomScale, dash: [5, 4]))
                    .frame(width: spec.width * 1.55, height: spec.height * 1.55)
            }
            if spec.isTracking {
                RoundedRectangle(cornerRadius: 5)
                    .stroke(focusBoxColor.opacity(0.85), lineWidth: 1.5 / vfZoomScale)
                    .frame(width: spec.width + 8, height: spec.height + 8)
            }
            RoundedRectangle(cornerRadius: 3)
                .stroke(focusBoxColor, lineWidth: 2.2 / vfZoomScale)
                .frame(width: spec.width, height: spec.height)
        }
        .position(pt)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func fittedRect() -> CGRect {
        let imgSize = layoutModel.frameSize
        guard imgSize.width > 0, imgSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return CGRect(origin: .zero, size: containerSize)
        }
        let scale = min(containerSize.width / imgSize.width, containerSize.height / imgSize.height)
        let w = imgSize.width * scale
        let h = imgSize.height * scale
        return CGRect(x: (containerSize.width - w) / 2, y: (containerSize.height - h) / 2, width: w, height: h)
    }

    private func boxSpec(in size: CGSize) -> (width: CGFloat, height: CGFloat, isTracking: Bool, isExpandedSpot: Bool) {
        let isTracking = (focusAreaRaw & 0x0400) != 0
        let base = focusAreaRaw & 0x03FF
        let side = min(size.width, size.height)
        switch base {
        case 0x0101: return (size.width * 0.42, size.height * 0.36, isTracking, false)
        case 0x0102: return (side * 0.36, side * 0.36, isTracking, false)
        case 0x0103: return (side * 0.24, side * 0.24, isTracking, false)
        case 0x0104: return (side * 0.14, side * 0.14, isTracking, false)
        case 0x0105: return (side * 0.22, side * 0.22, isTracking, false)
        case 0x0106: return (side * 0.32, side * 0.32, isTracking, false)
        case 0x0107: return (side * 0.17, side * 0.17, isTracking, true)
        default:     return (side * 0.22, side * 0.22, isTracking, false)
        }
    }
}

private struct LiveViewImageSurface: View {
    @ObservedObject var layoutModel: LiveViewLayoutModel
    let renderer: LiveViewMetalRenderer
    let isConnected: Bool

    var body: some View {
        ZStack {
            LiveViewDisplayView(renderer: renderer)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .opacity(layoutModel.hasFrame ? 1 : 0)

            if !layoutModel.hasFrame {
                VStack(spacing: 10) {
                    Image(systemName: isConnected ? "camera.viewfinder" : "wifi.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.35))
                    Text(isConnected ? "点击右下角开启实时取景" : "请先在“相机”页一键连接")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
        }
    }
}

private struct LiveViewFPSLabel: View {
    @ObservedObject var model: LiveViewFPSModel

    var body: some View {
        Text(String(format: "%.0f fps", model.fps))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white.opacity(0.7))
    }
}

private struct LiveViewHistogramContainer: View {
    @ObservedObject var model: LiveViewHistogramModel

    var body: some View {
        if let bins = model.bins {
            HistogramOverlayView(bins: bins)
        }
    }
}

private struct HistogramOverlayView: View {
    let bins: [Float]

    var body: some View {
        Canvas { context, size in
            guard !bins.isEmpty else { return }
            var path = Path()
            let stepX = size.width / CGFloat(max(bins.count - 1, 1))
            path.move(to: CGPoint(x: 0, y: size.height))
            for (idx, val) in bins.enumerated() {
                let x = CGFloat(idx) * stepX
                let y = size.height * (1.0 - CGFloat(min(max(val, 0), 1)))
                path.addLine(to: CGPoint(x: x, y: y))
            }
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()
            context.fill(path, with: .color(.white.opacity(0.75)))
        }
        .padding(4)
        .background(.black.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.white.opacity(0.25), lineWidth: 0.5)
        )
    }
}
#endif
