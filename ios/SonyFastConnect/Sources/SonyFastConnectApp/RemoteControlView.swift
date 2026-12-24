#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import os
import SonyProtocolCore

private struct LiveViewOverlayFlags: Sendable {
    var showHistogram: Bool
    var maxFPS: Int
    var thermalSaverMode: Bool
    var enableSharpnessMeter: Bool
    var focusROI: CGPoint
    var rotationQuarterTurns: Int
}

/// Isolated focus-region sharpness display state (zero SwiftUI diff on main monitor controls).
@MainActor
final class LiveViewSharpnessModel: ObservableObject {
    @Published var sharpnessScore: Float?
    @Published var peakSharpness: Float = 0

    func clear() {
        sharpnessScore = nil
        peakSharpness = 0
    }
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
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Namespace private var modeSwitchNS

    let client: (any SonyCameraClient)?
    let deviceModel: String
    let accessMode: CameraAccessMode
    let autoStartLiveView: Bool
    let directShutter: Bool
    let isActiveTab: Bool
    @Binding var statusText: String
    @ObservedObject var batchManager: BatchTransferManager

    // LiveView & overlays (0Hz SwiftUI diff via @StateObject LiveViewController with zero @Published props)
    @StateObject private var liveViewController = LiveViewController()
    @StateObject private var sharpnessModel = LiveViewSharpnessModel()
    @State private var isLiveViewRunning: Bool = false
    @State private var isStartingLiveView: Bool = false
    @State private var liveViewReceiverTask: Task<Void, Never>?
    @State private var liveViewDecoderTask: Task<Void, Never>?
    @State private var liveViewStream: SonyLiveViewStream?
    @State private var liveViewSessionToken: UUID = UUID()
    @AppStorage(AppPrefs.liveViewMaxFPS) private var liveViewMaxFPS: Int = 30
    @AppStorage(AppPrefs.thermalSaverMode) private var thermalSaverMode: Bool = false
    @AppStorage(AppPrefs.autoPauseLiveViewOnIdle) private var autoPauseLiveViewOnIdle: Bool = true
    @State private var isLiveViewIdleSleeping: Bool = false
    @State private var idleSleepTask: Task<Void, Never>?
    @State private var overlayFlagsLock = OSAllocatedUnfairLock(
        initialState: LiveViewOverlayFlags(
            showHistogram: true,
            maxFPS: 30,
            thermalSaverMode: false,
            enableSharpnessMeter: false,
            focusROI: CGPoint(x: 0.5, y: 0.5),
            rotationQuarterTurns: 0
        )
    )
    @State private var vfRotationQuarterTurns: Int = 0
    @State private var lastEffectiveQuarterTurns: Int = 0
    @State private var showHistogram: Bool = true
    @State private var showFocusPeaking: Bool = false
    @State private var showZebra: Bool = false
    @State private var activeLUTItem: StoredLUTItem?
    @State private var activeBuiltInLook: BuiltInMonitorLook?
    @State private var lutLoadToken: UUID = UUID()
    @State private var showShootingTips: Bool = false
    @ObservedObject private var lutStore = LUTLibraryStore.shared
    @State private var showMFBar: Bool = false
    @State private var mfBarCollapsed: Bool = false
    @State private var focusNormalizedPoint: CGPoint?
    @State private var lastFocusPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
    @State private var focusBoxColor: Color = AppleTheme.cameraGold
    @State private var focusToken: UUID = UUID()
    @State private var isAFHeld: Bool = false
    @State private var hasTouchTracking: Bool = false
    @State private var showShutterFlash: Bool = false
    @State private var userStoppedLiveView: Bool = false
    @State private var isViewVisible: Bool = false
    @State private var liveViewReconnectTask: Task<Void, Never>?
    @State private var liveViewReconnectAttempts: Int = 0

    // Viewfinder magnification (1x ... 5x) & Sony-style Focus Assist scrubbing
    @State private var vfZoomScale: CGFloat = 1.0
    @State private var vfLastZoomScale: CGFloat = 1.0
    @State private var vfPanOffset: CGSize = .zero
    @State private var vfLastPanOffset: CGSize = .zero
    @State private var vfContainerSize: CGSize = .zero
    @State private var isFocusScrubbing: Bool = false
    @State private var focusDriveGear: Int16 = 0 // Official Sony 0xD2D1 gears: -7, -3, -1, 0, +1, +3, +7
    @State private var focusThumbNormX: CGFloat = 0.5 // Visual thumb position while dragging
    @State private var focusDriveTask: Task<Void, Never>?
    @State private var focusScrubDidAutoZoom: Bool = false
    @State private var focusAutoZoomResetTask: Task<Void, Never>?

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
    @State private var isBurstShooting: Bool = false
    @State private var isShutterPressed: Bool = false
    @State private var burstArmTask: Task<Void, Never>?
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
        .focusMode, .focusArea, .driveMode, .shutterSpeed, .fNumber, .iso, .exposureBias, .whiteBalance, .creativeLook, .pictureProfile
    ]

    private var isDMFMode: Bool {
        guard let fm = properties[SonyPropertyCode.focusMode.rawValue]?.currentInt else { return false }
        return UInt16(truncatingIfNeeded: fm) == 0x8005
    }

    private var isCameraInMF: Bool {
        guard let fm = properties[SonyPropertyCode.focusMode.rawValue]?.currentInt else { return false }
        let raw = UInt16(truncatingIfNeeded: fm)
        return raw == 0x0001 || raw == 0x8005 // MF or DMF
    }

    private var isContinuousDriveMode: Bool {
        guard let dm = properties[SonyPropertyCode.driveMode.rawValue]?.currentInt else { return false }
        let raw = UInt32(truncatingIfNeeded: dm)
        return raw >= 0x0001_0001 && raw <= 0x0001_0005
    }

    private var isTransferOnly: Bool {
        accessMode == .transferOnly
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if horizontalSizeClass == .regular {
                iPadMonitorLayout
                    .disabled(isTransferOnly)
            } else {
                compactMonitorLayout
                    .disabled(isTransferOnly)
            }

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
            Text("将自动对焦并拍摄一张照片。可在「设置」中开启点击快门直接拍摄。")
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
            isViewVisible = isActiveTab
            guard isActiveTab, client != nil, !isTransferOnly else { return }
            Task {
                await refreshProperties()
                if autoStartLiveView && !isLiveViewRunning && !userStoppedLiveView && isViewVisible && isActiveTab {
                    await startLiveView()
                }
            }
        }
        .onDisappear {
            suspendRemoteActivities()
        }
        .onChange(of: isActiveTab) { active in
            if active {
                isViewVisible = true
                guard client != nil, !isTransferOnly else { return }
                Task {
                    await refreshProperties()
                    if autoStartLiveView && !isLiveViewRunning && !userStoppedLiveView && isActiveTab {
                        await startLiveView()
                    }
                }
            } else {
                suspendRemoteActivities()
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                suspendRemoteActivities()
            }
        }
        .onChange(of: thermalSaverMode) { enabled in
            overlayFlagsLock.withLock { $0.thermalSaverMode = enabled }
        }
        .onChange(of: showMFBar) { _ in syncSharpnessMeterFlag() }
        .onChange(of: vfZoomScale > 1.05) { _ in syncSharpnessMeterFlag() }
        .onChange(of: properties[SonyPropertyCode.focusMode.rawValue]?.currentInt) { _ in syncSharpnessMeterFlag() }
        .onChange(of: autoPauseLiveViewOnIdle) { enabled in
            if enabled && isLiveViewRunning {
                scheduleIdleLiveViewSleep()
            } else {
                idleSleepTask?.cancel()
                idleSleepTask = nil
            }
        }
        .sheet(isPresented: $showShootingTips) {
            SceneShootingTipsSheet(onDismiss: { showShootingTips = false })
                .preferredColorScheme(.dark)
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

    // MARK: - Responsive Layouts (iPhone Compact vs iPadOS Pro Monitor)

    private var compactMonitorLayout: some View {
        VStack(spacing: 10) {
            topMonitorBar
            viewfinderCanvas

            if let code = activeInlinePropCode, let prop = resolvedProperty(forRawCode: code), prop.isInteractive {
                inlinePropertyWheel(for: prop)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if showMFBar || (isCameraInMF && !mfBarCollapsed) {
                manualFocusStrip
                    .transition(.opacity)
            }

            exposureStrip
            Spacer(minLength: 4)

            Text(statusText)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.65))
                .lineLimit(1)
                .padding(.horizontal)

            shutterDeck
        }
        .padding(.bottom, 10)
    }

    private var iPadMonitorLayout: some View {
        HStack(spacing: 0) {
            // Left: Expansive pro field monitor
            VStack(spacing: 10) {
                topMonitorBar
                Spacer(minLength: 0)
                viewfinderCanvas
                Spacer(minLength: 0)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                    .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(AppleTheme.darkHairline)
                .frame(width: 0.5)

            // Right: Dedicated 330pt pro camera control deck
            VStack(spacing: 14) {
                // 3-column exposure & look grid (all 9 settings visible at a glance)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(exposedPropCodes, id: \.rawValue) { propCode in
                        let prop = resolvedProperty(for: propCode)
                        let blockedReason = unavailableReason(for: propCode, prop: prop)
                        let isEnabled = (blockedReason == nil)
                        let isActive = isEnabled && (activeInlinePropCode == propCode.rawValue)
                        Button {
                            handlePropertyButtonTap(propCode: propCode, prop: prop, isActive: isActive, blockedReason: blockedReason)
                        } label: {
                            VStack(spacing: 2) {
                                Text(localizedPropName(propCode))
                                    .font(.system(size: 10))
                                    .foregroundStyle(isActive ? .black.opacity(0.75) : .white.opacity(isEnabled ? 0.65 : 0.35))
                                Text(isEnabled ? (prop?.formattedCurrentValue() ?? "--") : (captureMode == .video && propCode == .driveMode ? "不可用" : (prop?.formattedCurrentValue() ?? "--")))
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(isActive ? .black : (isEnabled ? .white : .white.opacity(0.32)))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .padding(.horizontal, 4)
                            .background(isActive ? AppleTheme.cameraGold : (isEnabled ? AppleTheme.studioChip : Color.white.opacity(0.04)))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .opacity(isEnabled ? 1.0 : 0.6)
                        }
                        .buttonStyle(.plain)
                        .disabled(client == nil)
                    }
                }
                .padding(.horizontal, 14)

                if let code = activeInlinePropCode, let prop = resolvedProperty(forRawCode: code), prop.isInteractive {
                    inlinePropertyWheel(for: prop)
                } else if showMFBar || (isCameraInMF && !mfBarCollapsed) {
                    manualFocusStrip
                }

                Spacer(minLength: 8)
                shutterDeck
            }
            .padding(.vertical, 16)
            .frame(width: 330)
            .background(AppleTheme.studioDeck)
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

    /// Maps Sony Focus Area (0xD22C) to true-to-camera focus box proportions,
    /// compensating for viewfinder digital zoom so the overlay never balloons and blocks detail inspection.
    private func focusBoxSpec(in size: CGSize) -> FocusBoxSpec {
        let areaRaw = UInt16(truncatingIfNeeded: properties[SonyPropertyCode.focusArea.rawValue]?.currentInt ?? 0x0102)
        let h = max(size.height, 180)
        // Counter-scale during digital magnification so the focus box stays crisp & unobtrusive when zoomed 2x-5x.
        let zoomComp = 1.0 / max(1.0, vfZoomScale)
        let s: (CGFloat, CGFloat, Bool, Bool)
        switch areaRaw {
        case 0x0105: // 点: 超小(XS)
            s = (0.042, 0.042, false, false)
        case 0x0101: // 点: 小(S)
            s = (0.062, 0.062, false, false)
        case 0x0102: // 点: 中(M)
            s = (0.105, 0.105, false, false)
        case 0x0103: // 点: 大(L)
            s = (0.165, 0.165, false, false)
        case 0x0106: // 点: XL
            s = (0.23, 0.23, false, false)
        case 0x0104: // 扩展点
            s = (0.105, 0.105, false, true)
        case 0x0002: // 区
            s = (0.36, 0.26, false, false)
        case 0x0001: // 广域
            s = (0.56, 0.38, false, false)
        case 0x0003: // 中间固定
            s = (0.12, 0.12, false, false)
        case 0x0208: // 跟踪: 点XS
            s = (0.042, 0.042, true, false)
        case 0x0204: // 跟踪: 点S
            s = (0.062, 0.062, true, false)
        case 0x0205: // 跟踪: 点M
            s = (0.105, 0.105, true, false)
        case 0x0206: // 跟踪: 点L
            s = (0.165, 0.165, true, false)
        case 0x0209: // 跟踪: 点XL
            s = (0.23, 0.23, true, false)
        case 0x0207: // 跟踪: 扩展点
            s = (0.105, 0.105, true, true)
        case 0x0202: // 跟踪: 区
            s = (0.36, 0.26, true, false)
        case 0x0201: // 跟踪: 广域
            s = (0.56, 0.38, true, false)
        case 0x0203: // 跟踪: 中间
            s = (0.12, 0.12, true, false)
        default:
            s = (0.105, 0.105, false, false)
        }
        return FocusBoxSpec(
            width: h * s.0 * zoomComp,
            height: h * s.1 * zoomComp,
            isTracking: s.2,
            isExpandedSpot: s.3
        )
    }

    private func clampedViewfinderPan(_ proposed: CGSize, in size: CGSize, scale: CGFloat) -> CGSize {
        let maxX = max(0, (size.width * scale - size.width) / 2)
        let maxY = max(0, (size.height * scale - size.height) / 2)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }

    private func syncSharpnessMeterFlag() {
        let active = showMFBar || isCameraInMF || vfZoomScale > 1.05
        let roi = lastFocusPoint
        overlayFlagsLock.withLock {
            $0.enableSharpnessMeter = active
            $0.focusROI = roi
        }
    }

    /// Magnifies the viewfinder centered directly on `lastFocusPoint` (Sony MF Assist style).
    private func zoomToFocusPoint(scale: CGFloat) {
        let size = vfContainerSize
        guard size.width > 1, size.height > 1 else {
            withAnimation(.easeOut(duration: 0.2)) {
                vfZoomScale = scale
                vfLastZoomScale = scale
            }
            return
        }
        let imgRect = fittedLiveViewRect(in: size)
        let px = imgRect.minX + lastFocusPoint.x * imgRect.width
        let py = imgRect.minY + lastFocusPoint.y * imgRect.height
        let proposed = CGSize(
            width: -(px - size.width / 2) * scale,
            height: -(py - size.height / 2) * scale
        )
        let clamped = clampedViewfinderPan(proposed, in: size, scale: scale)
        withAnimation(.easeOut(duration: 0.22)) {
            vfZoomScale = scale
            vfLastZoomScale = scale
            vfPanOffset = clamped
            vfLastPanOffset = clamped
        }
        syncSharpnessMeterFlag()
    }

    private func resetViewfinderZoom() {
        focusAutoZoomResetTask?.cancel()
        focusAutoZoomResetTask = nil
        focusDriveTask?.cancel()
        focusDriveTask = nil
        isFocusScrubbing = false
        focusDriveGear = 0
        focusThumbNormX = 0.5
        focusScrubDidAutoZoom = false
        vfZoomScale = 1.0
        vfLastZoomScale = 1.0
        vfPanOffset = .zero
        vfLastPanOffset = .zero
        syncSharpnessMeterFlag()
    }

    private func cycleViewfinderZoom() {
        focusAutoZoomResetTask?.cancel()
        focusAutoZoomResetTask = nil
        focusScrubDidAutoZoom = false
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

                    // Persistent focus target reticle when manually focusing or magnified so the user always sees the exact focus point
                    if focusNormalizedPoint == nil && isLiveViewRunning && (showMFBar || isCameraInMF || vfZoomScale > 1.05) {
                        let imgRect = fittedLiveViewRect(in: geo.size)
                        let spec = focusBoxSpec(in: imgRect.size)
                        let pt = CGPoint(
                            x: imgRect.minX + lastFocusPoint.x * imgRect.width,
                            y: imgRect.minY + lastFocusPoint.y * imgRect.height
                        )
                        let reticleSide = max(14 / vfZoomScale, min(spec.width, 26 / vfZoomScale))
                        ZStack {
                            RoundedRectangle(cornerRadius: 2 / vfZoomScale)
                                .stroke(AppleTheme.cameraGold.opacity(0.9), lineWidth: 1.4 / vfZoomScale)
                                .frame(width: reticleSide, height: reticleSide)
                            // Fine center crosshair
                            Rectangle()
                                .fill(AppleTheme.cameraGold.opacity(0.95))
                                .frame(width: 8 / vfZoomScale, height: 1.0 / vfZoomScale)
                            Rectangle()
                                .fill(AppleTheme.cameraGold.opacity(0.95))
                                .frame(width: 1.0 / vfZoomScale, height: 8 / vfZoomScale)
                        }
                        .position(pt)
                        .allowsHitTesting(false)
                    }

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
                            registerRemoteInteraction()
                            guard client != nil, isLiveViewRunning, geo.size.width > 0, geo.size.height > 0,
                                  let norm = normalizedSensorPoint(from: value.location, in: geo.size) else { return }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            lastFocusPoint = norm
                            sharpnessModel.peakSharpness = 0
                            syncSharpnessMeterFlag()
                            if isCameraInMF && !isDMFMode {
                                if vfZoomScale > 1.05 {
                                    zoomToFocusPoint(scale: vfZoomScale)
                                }
                                statusText = "已移动对焦参考点"
                                return
                            }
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

                // Idle power-save sleep overlay: tap anywhere on viewfinder to wake LiveView instantly
                if isLiveViewIdleSleeping && !isLiveViewRunning && client != nil {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.black.opacity(0.45))
                        VStack(spacing: 8) {
                            Image(systemName: "moon.zzz.fill")
                                .font(.title2)
                                .foregroundStyle(AppleTheme.cameraGold)
                            Text("取景已休眠以省电")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text("轻点画面立即恢复实时取景")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        isLiveViewIdleSleeping = false
                        userStoppedLiveView = false
                        Task { await startLiveView() }
                    }
                    .transition(.opacity)
                }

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

                // Floating HUD overlays (distilled: max 3 pills top-right, live badges bottom-left, histogram bottom-right)
                VStack {
                    HStack(spacing: 6) {
                        Spacer()
                        hudPill(
                            vfZoomScale > 1.05 ? String(format: "%.1f×", vfZoomScale) : "放大",
                            active: vfZoomScale > 1.05,
                            activeColor: AppleTheme.cameraGold
                        ) {
                            cycleViewfinderZoom()
                        }
                        hudPill(
                            vfRotationQuarterTurns == 0 ? "竖拍" : "\(vfRotationQuarterTurns * 90)°",
                            active: vfRotationQuarterTurns != 0,
                            activeColor: AppleTheme.cameraGold
                        ) {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            vfRotationQuarterTurns = (vfRotationQuarterTurns + 1) % 4
                            overlayFlagsLock.withLock { $0.rotationQuarterTurns = vfRotationQuarterTurns }
                            resetViewfinderZoom()
                            focusNormalizedPoint = nil
                            statusText = vfRotationQuarterTurns == 0
                                ? "取景方向：正常横屏"
                                : "取景已顺时针旋转 \(vfRotationQuarterTurns * 90)°（触控对焦已自动映射）"
                        }
                        hudPill("人眼锁", active: isAFHeld, activeColor: .green) {
                            Task { await toggleAFHold() }
                        }
                        Menu {
                            Button {
                                showHistogram.toggle()
                                overlayFlagsLock.withLock { $0.showHistogram = showHistogram }
                                if !showHistogram {
                                    liveViewController.histogramModel.clear()
                                }
                            } label: {
                                Label(showHistogram ? "隐藏直方图" : "显示直方图", systemImage: "chart.bar.xaxis")
                            }
                            Button {
                                showFocusPeaking.toggle()
                                liveViewController.renderer.showFocusPeaking = showFocusPeaking
                            } label: {
                                Label(showFocusPeaking ? "关闭对焦峰值" : "开启对焦峰值", systemImage: "sparkles")
                            }
                            Button {
                                showZebra.toggle()
                                liveViewController.renderer.showZebra = showZebra
                            } label: {
                                Label(showZebra ? "关闭过曝斑马纹" : "开启过曝斑马纹", systemImage: "line.3.horizontal.decrease")
                            }
                            Menu {
                                Button {
                                    lutLoadToken = UUID()
                                    activeLUTItem = nil
                                    activeBuiltInLook = nil
                                    liveViewController.renderer.applyPreparedLUT(nil)
                                } label: {
                                    if activeLUTItem == nil && activeBuiltInLook == nil {
                                        Label("原片（无 LUT）", systemImage: "checkmark")
                                    } else {
                                        Text("原片（无 LUT）")
                                    }
                                }
                                Divider()
                                ForEach(BuiltInMonitorLook.allCases) { look in
                                    Button {
                                        let token = UUID()
                                        lutLoadToken = token
                                        Task.detached(priority: .userInitiated) {
                                            let prepared = PreparedMetalLUT.builtIn(look)
                                            await MainActor.run {
                                                guard self.lutLoadToken == token else { return }
                                                self.activeLUTItem = nil
                                                self.activeBuiltInLook = look
                                                self.liveViewController.renderer.applyPreparedLUT(prepared)
                                            }
                                        }
                                    } label: {
                                        if activeBuiltInLook == look {
                                            Label(look.rawValue, systemImage: "checkmark")
                                        } else {
                                            Text(look.rawValue)
                                        }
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
                                                        self.activeBuiltInLook = nil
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
                                let activeLabel = activeBuiltInLook?.rawValue ?? activeLUTItem?.name
                                Label(activeLabel == nil ? "实时监看 LUT / FL" : "监看：\(activeLabel!)", systemImage: "cube")
                            }
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    activeInlinePropCode = nil
                                    let currentlyVisible = showMFBar || (isCameraInMF && !mfBarCollapsed)
                                    if currentlyVisible {
                                        showMFBar = false
                                        mfBarCollapsed = true
                                    } else {
                                        showMFBar = true
                                        mfBarCollapsed = false
                                    }
                                }
                            } label: {
                                let currentlyVisible = showMFBar || (isCameraInMF && !mfBarCollapsed)
                                Label(currentlyVisible ? "隐藏手动调焦条" : "显示手动调焦条 (MF)", systemImage: "scope")
                            }
                            Divider()
                            Button {
                                showShootingTips = true
                            } label: {
                                Label("场景镜头与参数速查", systemImage: "lightbulb.fill")
                            }
                            Divider()
                            Button {
                                autoPauseLiveViewOnIdle.toggle()
                                statusText = autoPauseLiveViewOnIdle ? "已开启无操作 60 秒自动休眠取景" : "已关闭自动休眠取景"
                            } label: {
                                Label(
                                    autoPauseLiveViewOnIdle ? "关闭无操作休眠取景" : "开启无操作休眠取景 (60s)",
                                    systemImage: autoPauseLiveViewOnIdle ? "moon.zzz.fill" : "moon.zzz"
                                )
                            }
                            Button {
                                thermalSaverMode.toggle()
                                overlayFlagsLock.withLock { $0.thermalSaverMode = thermalSaverMode }
                                statusText = thermalSaverMode ? "已开启省电降温模式（18fps 温控）" : "已关闭省电降温模式（满帧流畅）"
                            } label: {
                                Label(
                                    thermalSaverMode ? "关闭省电降温模式" : "开启省电降温模式",
                                    systemImage: thermalSaverMode ? "leaf.fill" : "leaf"
                                )
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("辅助")
                                if showFocusPeaking || showZebra || activeLUTItem != nil || activeBuiltInLook != nil || showMFBar || thermalSaverMode {
                                    Circle()
                                        .fill(thermalSaverMode ? Color.green : AppleTheme.cameraGold)
                                        .frame(width: 5, height: 5)
                                }
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.62))
                            .clipShape(Capsule())
                        }
                    }
                    .padding(8)

                    Spacer()

                    HStack(alignment: .bottom) {
                        HStack(spacing: 6) {
                            if isRecordingVideo {
                                HStack(spacing: 5) {
                                    Circle().fill(Color.red).frame(width: 8, height: 8)
                                    Text("REC \(formatDuration(recordingSeconds))")
                                        .font(.caption2.monospacedDigit().bold())
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.75))
                                .clipShape(Capsule())
                            }
                            if hasTouchTracking {
                                hudPill("取消追踪", active: true, activeColor: AppleTheme.cameraGold) {
                                    Task { await performCancelTouchTracking() }
                                }
                            }
                        }
                        Spacer()
                        if showHistogram && isLiveViewRunning {
                            LiveViewHistogramContainer(model: liveViewController.histogramModel)
                                .frame(width: 108, height: 44)
                        }
                    }
                    .padding(8)
                }
            }
            .background(
                Color.clear
                    .onAppear { vfContainerSize = geo.size }
                    .onChange(of: geo.size) { vfContainerSize = $0 }
            )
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

    /// Filters noisy esoteric bracketing codes out of the Drive Mode wheel (while always keeping the current value).
    private func displayedValues(for prop: SonyDeviceProperty) -> [Int64] {
        guard prop.code == SonyPropertyCode.driveMode.rawValue else {
            return prop.settableValues
        }
        let commonDriveCodes: Set<UInt32> = [
            0x0000_0001, // 单张拍摄
            0x0001_0001, // 连拍: Hi+
            0x0001_0002, // 连拍: Hi
            0x0001_0003, // 连拍: Mid
            0x0001_0004, // 连拍: Lo
            0x0001_0005, // 单张连拍
            0x0000_8005, // 自拍 2s
            0x0000_8007, // 自拍 5s
            0x0000_8004  // 自拍 10s
        ]
        let filtered = prop.settableValues.filter { val in
            val == prop.currentInt || commonDriveCodes.contains(UInt32(truncatingIfNeeded: val))
        }
        return filtered.isEmpty ? prop.settableValues : filtered
    }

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
                        ForEach(displayedValues(for: prop), id: \.self) { val in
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

    /// Sony-style Focus Scrubbing Wheel + Auto-Magnify Loupe + Focus Peaking + Real-time Sharpness Meter.
    @ViewBuilder
    private var manualFocusStrip: some View {
        if isDMFMode {
            // Sony PTP/IP 0xD2D1 manual focus drive is firmware-gated to pure MF (0x0001); in DMF, S1 triggers Eye AF.
            HStack(spacing: 8) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    let prop = resolvedProperty(for: .focusMode)
                    let reason = unavailableReason(for: .focusMode, prop: prop)
                    handlePropertyButtonTap(propCode: .focusMode, prop: prop, isActive: false, blockedReason: reason)
                } label: {
                    HStack(spacing: 2) {
                        Text("DMF")
                            .font(.system(size: 10, weight: .bold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(AppleTheme.cameraGold)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Text("索尼远程调焦仅支持 MF 模式")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    if let prop = resolvedProperty(for: .focusMode) {
                        Task { await writeProperty(prop, value: 0x0001) }
                    }
                } label: {
                    Text("切到 MF")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(AppleTheme.cameraGold)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(client == nil)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showMFBar = false
                        mfBarCollapsed = true
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(white: 0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 10)
        } else {
        VStack(spacing: 7) {
            // Top bar: Mode badge (tappable to switch DMF/MF/AF) + Magnify Loupe + Focus Peaking + Sharpness + Close
            HStack(spacing: 6) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    let prop = resolvedProperty(for: .focusMode)
                    let reason = unavailableReason(for: .focusMode, prop: prop)
                    handlePropertyButtonTap(propCode: .focusMode, prop: prop, isActive: false, blockedReason: reason)
                } label: {
                    HStack(spacing: 2) {
                        Text(isDMFMode ? "DMF" : "MF")
                            .font(.system(size: 10, weight: .bold))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(AppleTheme.cameraGold)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if vfZoomScale > 1.05 {
                        withAnimation(.easeOut(duration: 0.2)) { resetViewfinderZoom() }
                    } else {
                        focusAutoZoomResetTask?.cancel()
                        focusScrubDidAutoZoom = false
                        sharpnessModel.peakSharpness = 0
                        zoomToFocusPoint(scale: 3.5)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: vfZoomScale > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass")
                            .font(.system(size: 10, weight: .semibold))
                        Text(vfZoomScale > 1.05 ? "退出放大" : "放大对焦")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(vfZoomScale > 1.05 ? .black : .white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(vfZoomScale > 1.05 ? AppleTheme.cameraGold : Color(white: 0.22))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showFocusPeaking.toggle()
                    liveViewController.renderer.showFocusPeaking = showFocusPeaking
                } label: {
                    Text("峰值")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(showFocusPeaking ? .white : .white.opacity(0.75))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(showFocusPeaking ? Color.red.opacity(0.85) : Color(white: 0.22))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                LiveViewSharpnessMeterView(model: sharpnessModel)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if isAFHeld, let client {
                        isAFHeld = false
                        Task { try? await client.setAutofocusHold(false) }
                    }
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showMFBar = false
                        mfBarCollapsed = true
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            // Bottom bar: Sony 3-speed continuous focus rocker (Left = Near, Right = Far; distance from center = speed)
            HStack(spacing: 8) {
                mfStepButton("近 −", steps: -1)

                GeometryReader { rulerGeo in
                    let trackW = max(1, rulerGeo.size.width)
                    let centerX = trackW * 0.5
                    let thumbX = max(14, min(trackW - 14, focusThumbNormX * trackW))

                    ZStack {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(white: 0.17))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(isFocusScrubbing ? AppleTheme.cameraGold.opacity(0.85) : Color.white.opacity(0.10), lineWidth: 1)
                            )

                        // Speed zone ticks: <<< << < | > >> >>>
                        HStack {
                            Text("<<<")
                                .foregroundStyle(focusDriveGear == -7 ? AppleTheme.cameraGold : .white.opacity(0.35))
                            Spacer()
                            Text("<<")
                                .foregroundStyle(focusDriveGear == -3 ? AppleTheme.cameraGold : .white.opacity(0.30))
                            Spacer()
                            Text("<")
                                .foregroundStyle(focusDriveGear == -1 ? AppleTheme.cameraGold : .white.opacity(0.28))
                            Spacer()
                            Rectangle()
                                .fill(Color.white.opacity(0.35))
                                .frame(width: 1.5, height: 14)
                            Spacer()
                            Text(">")
                                .foregroundStyle(focusDriveGear == 1 ? AppleTheme.cameraGold : .white.opacity(0.28))
                            Spacer()
                            Text(">>")
                                .foregroundStyle(focusDriveGear == 3 ? AppleTheme.cameraGold : .white.opacity(0.30))
                            Spacer()
                            Text(">>>")
                                .foregroundStyle(focusDriveGear == 7 ? AppleTheme.cameraGold : .white.opacity(0.35))
                        }
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .padding(.horizontal, 10)

                        // Active drag bar from center to finger
                        if isFocusScrubbing && abs(thumbX - centerX) > 3 {
                            let x0 = min(centerX, thumbX)
                            let w = abs(thumbX - centerX)
                            Capsule()
                                .fill(AppleTheme.cameraGold.opacity(0.35))
                                .frame(width: w, height: 6)
                                .position(x: x0 + w / 2, y: 16)
                        }

                        // Tactile thumb knob
                        Circle()
                            .fill(isFocusScrubbing ? AppleTheme.cameraGold : Color.white.opacity(0.85))
                            .frame(width: 20, height: 20)
                            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                            .position(x: isFocusScrubbing ? thumbX : centerX, y: 16)
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                handleFocusSliderChanged(locationX: value.location.x, trackWidth: trackW)
                            }
                            .onEnded { _ in
                                handleFocusSliderEnded()
                            }
                    )
                }
                .frame(height: 32)

                mfStepButton("远 +", steps: 1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(white: 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 10)
        }
    }

    private func handleFocusSliderChanged(locationX: CGFloat, trackWidth: CGFloat) {
        guard client != nil else { return }
        registerRemoteInteraction()
        let normX = min(1.0, max(0.0, locationX / max(1, trackWidth)))
        focusThumbNormX = normX

        // Map signed offset from center (-1.0 ... +1.0) to official Sony 0xD2D1 gears (-7, -3, -1, 0, +1, +3, +7)
        let signed = (normX - 0.5) * 2.0 // -1 (far left) ... +1 (far right)
        let absS = abs(signed)
        let newGear: Int16
        if absS < 0.08 {
            newGear = 0
        } else if absS < 0.36 {
            newGear = signed < 0 ? -1 : 1
        } else if absS < 0.68 {
            newGear = signed < 0 ? -3 : 3
        } else {
            newGear = signed < 0 ? -7 : 7
        }

        if newGear != focusDriveGear {
            focusDriveGear = newGear
            UISelectionFeedbackGenerator().selectionChanged()
        }

        if !isFocusScrubbing {
            isFocusScrubbing = true
            focusAutoZoomResetTask?.cancel()
            focusAutoZoomResetTask = nil
            sharpnessModel.peakSharpness = 0
            if vfZoomScale <= 1.05 {
                focusScrubDidAutoZoom = true
                zoomToFocusPoint(scale: 3.5)
            }
            startContinuousFocusDriveLoop()
        }
    }

    private func startContinuousFocusDriveLoop() {
        focusDriveTask?.cancel()
        focusDriveTask = Task { @MainActor in
            while !Task.isCancelled && isFocusScrubbing {
                let gear = focusDriveGear
                if gear != 0, let client {
                    let speedLabel: String
                    switch abs(gear) {
                    case 7:  speedLabel = "高速"
                    case 3:  speedLabel = "中速"
                    default: speedLabel = "微调"
                    }
                    let dir = gear < 0 ? "近焦" : "望远"
                    do {
                        try await client.adjustManualFocus(steps: gear)
                        statusText = "手动调焦 \(dir)（\(speedLabel)）"
                    } catch {
                        statusText = "调焦失败：\(error.localizedDescription)"
                    }
                }
                try? await Task.sleep(nanoseconds: 85_000_000)
            }
        }
    }

    private func handleFocusSliderEnded() {
        isFocusScrubbing = false
        focusDriveGear = 0
        focusDriveTask?.cancel()
        focusDriveTask = nil
        withAnimation(.easeOut(duration: 0.16)) {
            focusThumbNormX = 0.5
        }
        // Hold auto-magnified view for 2.5s so user can inspect sharpness, then smoothly return to 1x
        if focusScrubDidAutoZoom {
            focusAutoZoomResetTask?.cancel()
            focusAutoZoomResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled, !isFocusScrubbing, focusScrubDidAutoZoom else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    resetViewfinderZoom()
                }
            }
        }
    }

    private func mfStepButton(_ label: String, steps: Int16) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task { await stepManualFocus(steps) }
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 40, height: 32)
                .background(Color(white: 0.22))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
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

    /// Returns a clear photographer-friendly explanation when a parameter cannot be adjusted
    /// in the current capture mode (e.g. Video mode) or camera exposure mode.
    private func unavailableReason(for propCode: SonyPropertyCode, prop: SonyDeviceProperty?) -> String? {
        let name = localizedPropName(propCode)
        if captureMode == .video && propCode == .driveMode {
            return "视频模式下不可调节「\(name)」"
        }
        guard let prop else {
            return "正在同步「\(name)」参数，请稍候..."
        }
        if !prop.isInteractive {
            if isRecordingVideo {
                return "录像进行中无法修改「\(name)」"
            }
            return captureMode == .video
                ? "当前视频/机身档位不支持远程调节「\(name)」"
                : "当前机身档位（如自动挡）不支持远程调节「\(name)」"
        }
        return nil
    }

    private var exposureStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(exposedPropCodes, id: \.rawValue) { propCode in
                    let prop = resolvedProperty(for: propCode)
                    let blockedReason = unavailableReason(for: propCode, prop: prop)
                    let isEnabled = (blockedReason == nil)
                    let isActive = isEnabled && (activeInlinePropCode == propCode.rawValue)
                    Button {
                        handlePropertyButtonTap(propCode: propCode, prop: prop, isActive: isActive, blockedReason: blockedReason)
                    } label: {
                        VStack(spacing: 2) {
                            Text(localizedPropName(propCode))
                                .font(.system(size: 10))
                                .foregroundStyle(isActive ? .black.opacity(0.75) : .white.opacity(isEnabled ? 0.65 : 0.35))
                            Text(isEnabled ? (prop?.formattedCurrentValue() ?? "--") : (captureMode == .video && propCode == .driveMode ? "不可用" : (prop?.formattedCurrentValue() ?? "--")))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(isActive ? .black : (isEnabled ? .white : .white.opacity(0.32)))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(isActive ? AppleTheme.cameraGold : (isEnabled ? Color(white: 0.15) : Color(white: 0.10)))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .opacity(isEnabled ? 1.0 : 0.6)
                    }
                    .buttonStyle(.plain)
                    .disabled(client == nil)
                }
            }
            .padding(.horizontal, 10)
        }
    }

    // MARK: - 6. Classic Camera Bottom Shutter Deck

    private var shutterDeck: some View {
        VStack(spacing: 14) {
            // Tactile Apple Camera-style Photo / Video Segmented Pill Switcher
            HStack(spacing: 4) {
                ForEach(CaptureMode.allCases, id: \.rawValue) { mode in
                    let isSelected = (captureMode == mode)
                    let activeFill: Color = (mode == .video) ? Color.red : AppleTheme.cameraGold
                    let activeFG: Color = (mode == .video) ? .white : .black
                    Button {
                        guard captureMode != mode else { return }
                        UISelectionFeedbackGenerator().selectionChanged()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            captureMode = mode
                            if mode == .video && activeInlinePropCode == SonyPropertyCode.driveMode.rawValue {
                                activeInlinePropCode = nil
                            }
                        }
                        statusText = (mode == .video) ? "已切换到视频模式（单拍/连拍与定时拍已置灰）" : "已切换到照片模式"
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: mode == .photo ? "camera.fill" : "video.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Text(mode.rawValue)
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(isSelected ? activeFG : .white.opacity(0.68))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 9)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(activeFill)
                                    .matchedGeometryEffect(id: "captureModePill", in: modeSwitchNS)
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isRecordingVideo)
                }
            }
            .padding(4)
            .background(Color.white.opacity(0.11))
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
            )

            HStack {
                // Left: Pure App-side Timer / Intervalometer button (Photo mode only)
                Button {
                    if captureMode == .video {
                        UINotificationFeedbackGenerator().notificationOccurred(.warning)
                        statusText = "视频模式下不支持「定时/间隔拍摄」"
                        return
                    }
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
                                captureMode == .video
                                    ? .white.opacity(0.28)
                                    : ((intervalTask != nil || selfTimerSeconds > 0) ? AppleTheme.cameraGold : .white.opacity(0.85))
                            )
                        Text(captureMode == .video
                             ? "定时不可用"
                             : (intervalTask != nil
                                ? "\(intervalShotsDone)/\(intervalTotalShots == 0 ? "∞" : "\(intervalTotalShots)")"
                                : (selfTimerSeconds > 0 ? "定时 \(selfTimerSeconds)s" : "定时/间隔")))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(
                                captureMode == .video
                                    ? .white.opacity(0.28)
                                    : ((intervalTask != nil || selfTimerSeconds > 0) ? AppleTheme.cameraGold : .white.opacity(0.65))
                            )
                    }
                    .frame(width: 68)
                }
                .disabled(client == nil || (isBusy && intervalTask == nil))

                Spacer()

                // Center: Classic Circular Shutter / Record Button (supports Press-and-Hold Burst in Continuous Drive Mode)
                let shutterDisabled = (client == nil || (isBusy && !isBurstShooting) || (captureMode == .photo && intervalTask != nil))
                ZStack {
                    Circle()
                        .stroke(isBurstShooting ? AppleTheme.cameraGold : Color.white, lineWidth: isBurstShooting ? 5 : 4)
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
                            .fill(isBurstShooting ? AppleTheme.cameraGold : (isBusy ? Color.white.opacity(0.5) : Color.white))
                            .frame(width: isBurstShooting ? 52 : 58, height: isBurstShooting ? 52 : 58)
                            .animation(.easeOut(duration: 0.12), value: isBurstShooting)
                    }
                }
                .contentShape(Circle())
                .opacity(shutterDisabled ? 0.45 : 1.0)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !shutterDisabled, !isShutterPressed else { return }
                            isShutterPressed = true
                            guard captureMode == .photo, isContinuousDriveMode, selfTimerSeconds == 0 else { return }
                            // Arm continuous burst after 350ms hold so normal taps never mis-enter burst
                            burstArmTask?.cancel()
                            burstArmTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 350_000_000)
                                guard !Task.isCancelled, isShutterPressed, !isBurstShooting else { return }
                                await startBurstShooting()
                            }
                        }
                        .onEnded { _ in
                            guard isShutterPressed else { return }
                            isShutterPressed = false
                            burstArmTask?.cancel()
                            burstArmTask = nil

                            if isBurstShooting {
                                Task { await stopBurstShooting() }
                                return
                            }
                            guard !shutterDisabled else { return }
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            if captureMode == .video {
                                Task { await toggleVideoRecording() }
                            } else if directShutter {
                                Task { await fireShutterOnce() }
                            } else {
                                showShutterConfirm = true
                            }
                        }
                )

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

    /// Handles tapping any exposure/focus property chip. If S1 is currently held (e.g. after DMF focus scrubbing),
    /// automatically releases S1 first so Sony's firmware unlocks focus-mode & exposure changes immediately.
    @MainActor
    private func handlePropertyButtonTap(
        propCode: SonyPropertyCode,
        prop: SonyDeviceProperty?,
        isActive: Bool,
        blockedReason: String?
    ) {
        registerRemoteInteraction()
        if isAFHeld, let client {
            isAFHeld = false
            Task {
                try? await client.setAutofocusHold(false)
                try? await Task.sleep(nanoseconds: 80_000_000)
                await refreshProperties()
                let refreshed = resolvedProperty(for: propCode)
                if unavailableReason(for: propCode, prop: refreshed) == nil {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        activeInlinePropCode = propCode.rawValue
                    }
                }
            }
            return
        }
        if let reason = blockedReason {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            statusText = reason
            if prop == nil { Task { await refreshProperties() } }
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                activeInlinePropCode = isActive ? nil : propCode.rawValue
            }
        }
    }

    @MainActor
    private func writeProperty(_ prop: SonyDeviceProperty, value: Int64) async {
        guard let client else { return }
        // Release S1 half-press before writing any camera property (especially focusMode DMF -> MF / AF-C)
        if isAFHeld {
            isAFHeld = false
            try? await client.setAutofocusHold(false)
            try? await Task.sleep(nanoseconds: 70_000_000)
        }
        if prop.code == SonyPropertyCode.focusMode.rawValue {
            mfBarCollapsed = false
        }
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
            let raw32 = UInt32(truncatingIfNeeded: value)
            if prop.code == SonyPropertyCode.driveMode.rawValue && raw32 >= 0x0001_0001 && raw32 <= 0x0001_0005 {
                statusText = "已设为 \(label)（按住快门键不放即可连续连拍）"
            } else {
                statusText = "已设为 \(label)"
            }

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
        if isDMFMode {
            statusText = "DMF 下索尼不支持远程手动调焦，请点「切到 MF」"
            return
        }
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
            // Map display touch point back to the camera's landscape sensor coordinates when rotated.
            let sensorPt: (Double, Double)
            switch lastEffectiveQuarterTurns {
            case 1:  sensorPt = (ny, 1.0 - nx)       // 90° CW
            case 2:  sensorPt = (1.0 - nx, 1.0 - ny) // 180°
            case 3:  sensorPt = (1.0 - ny, nx)       // 270° CW
            default: sensorPt = (nx, ny)
            }
            let result = try await client.touchFocus(normalizedX: sensorPt.0, normalizedY: sensorPt.1)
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
    private func startBurstShooting() async {
        guard let client, !isBusy, !isBurstShooting else { return }
        if isAFHeld {
            isAFHeld = false
            try? await client.setAutofocusHold(false)
        }
        isBusy = true
        isBurstShooting = true
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        statusText = "连拍中... 松手停止"
        do {
            try await client.beginContinuousShutter()
            // If the user already released their finger while S1/S2 was starting, stop immediately
            if !isShutterPressed {
                await stopBurstShooting()
            }
        } catch {
            isBurstShooting = false
            isBusy = false
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            statusText = "连拍启动失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func stopBurstShooting() async {
        guard isBurstShooting else { return }
        isBurstShooting = false
        defer { isBusy = false }
        if let client {
            try? await client.endContinuousShutter()
        }
        triggerShutterFlash()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        statusText = "连拍已停止"
    }

    @MainActor
    private func fireShutterOnce() async {
        guard let client else { return }
        registerRemoteInteraction()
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

        // In DMF mode, keep S1 held into triggerSingleShutter so the camera shoots at the manually fine-tuned focus plane;
        // triggerSingleShutter releases S1 cleanly when finished.
        let preserveDMFFocus = isDMFMode && isAFHeld
        if isAFHeld && !preserveDMFFocus {
            isAFHeld = false
            try? await client.setAutofocusHold(false)
        }

        statusText = "正在拍摄..."
        do {
            try await client.triggerSingleShutter()
            if preserveDMFFocus {
                isAFHeld = false
            }
            triggerShutterFlash()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            statusText = "已拍摄完成"
        } catch {
            if preserveDMFFocus {
                isAFHeld = false
            }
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
            isLiveViewIdleSleeping = false
            scheduleIdleLiveViewSleep()
            statusText = "点击取景画面可触控对焦"

            overlayFlagsLock.withLock {
                $0.showHistogram = showHistogram
                $0.maxFPS = liveViewMaxFPS
                $0.thermalSaverMode = thermalSaverMode
                $0.enableSharpnessMeter = showMFBar || isCameraInMF || vfZoomScale > 1.05
                $0.focusROI = lastFocusPoint
                $0.rotationQuarterTurns = vfRotationQuarterTurns
            }
            liveViewController.renderer.showFocusPeaking = showFocusPeaking
            liveViewController.renderer.showZebra = showZebra

            // Decouple network drain from decode/analyze via bufferingNewest(1) so stale frames drop automatically.
            let (frameStream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let flagsLock = overlayFlagsLock
            let controller = liveViewController
            let sharpModel = sharpnessModel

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
                    let now = Date()
                    let flags = flagsLock.withLock { $0 }
                    let nowUptime = ProcessInfo.processInfo.systemUptime
                    var effectiveFPS = flags.maxFPS
                    var pauseHistForHeat = false
                    if flags.thermalSaverMode {
                        let thermal = ProcessInfo.processInfo.thermalState
                        if thermal == .serious || thermal == .critical {
                            effectiveFPS = min(effectiveFPS, 12)
                            pauseHistForHeat = true
                        } else {
                            effectiveFPS = min(effectiveFPS, 18)
                        }
                    }
                    if effectiveFPS < 30 {
                        let minInterval = (1.0 / Double(max(10, effectiveFPS))) - 0.002
                        if (nowUptime - lastDecodedUptime) < minInterval {
                            continue
                        }
                    }
                    guard let analysis = processor.process(
                        jpegData: jpeg,
                        enableHistogram: flags.showHistogram && !pauseHistForHeat,
                        targetFPS: effectiveFPS,
                        outputBGRXForMetal: useMetal,
                        enableSharpnessMeter: flags.enableSharpnessMeter,
                        focusROI: flags.focusROI,
                        extraQuarterTurns: flags.rotationQuarterTurns
                    ) else { continue }
                    lastDecodedUptime = nowUptime

                    frames += 1
                    let elapsed = now.timeIntervalSince(windowStart)
                    var computedFPS: Double?
                    if elapsed >= 1.0 {
                        computedFPS = Double(frames) / elapsed
                        frames = 0
                        windowStart = now
                    }
                    let keepSharpnessHidden = !flags.enableSharpnessMeter
                    await MainActor.run {
                        guard self.liveViewSessionToken == token, self.isLiveViewRunning else { return }
                        if self.liveViewReconnectAttempts != 0 {
                            self.liveViewReconnectAttempts = 0
                        }
                        if self.lastEffectiveQuarterTurns != analysis.effectiveQuarterTurns {
                            self.lastEffectiveQuarterTurns = analysis.effectiveQuarterTurns
                        }
                        controller.presentFrame(analysis)
                        if keepSharpnessHidden {
                            sharpModel.sharpnessScore = nil
                        } else if let sharp = analysis.sharpnessScore {
                            sharpModel.sharpnessScore = sharp
                            if sharp > sharpModel.peakSharpness {
                                sharpModel.peakSharpness = sharp
                            }
                        }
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

    /// Resets the 60-second idle LiveView sleep timer whenever the user interacts with remote controls.
    @MainActor
    private func registerRemoteInteraction() {
        guard autoPauseLiveViewOnIdle, isLiveViewRunning else { return }
        scheduleIdleLiveViewSleep()
    }

    @MainActor
    private func scheduleIdleLiveViewSleep() {
        idleSleepTask?.cancel()
        idleSleepTask = nil
        guard autoPauseLiveViewOnIdle, isLiveViewRunning else { return }
        idleSleepTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled, autoPauseLiveViewOnIdle, isLiveViewRunning, isViewVisible else { return }
            // Never auto-sleep while actively recording video, running intervalometer, bursting, or scrubbing focus.
            if isRecordingVideo || intervalTask != nil || isBurstShooting || isFocusScrubbing {
                scheduleIdleLiveViewSleep()
                return
            }
            isLiveViewIdleSleeping = true
            await stopLiveView(userInitiated: false, preserveFrame: true)
            statusText = "60 秒无操作，已休眠取景为相机省电（轻点画面恢复）"
        }
    }

    /// Immediately halts all remote viewfinder, decoder, focus-assist, and hold tasks when switching tabs or backgrounding.
    @MainActor
    private func suspendRemoteActivities() {
        isViewVisible = false
        idleSleepTask?.cancel()
        idleSleepTask = nil
        isLiveViewIdleSleeping = false
        liveViewReconnectTask?.cancel()
        liveViewReconnectTask = nil
        focusAutoZoomResetTask?.cancel()
        focusAutoZoomResetTask = nil
        focusDriveTask?.cancel()
        focusDriveTask = nil
        isFocusScrubbing = false
        focusDriveGear = 0
        focusThumbNormX = 0.5
        selfTimerTask?.cancel()
        selfTimerTask = nil
        selfTimerRemaining = 0
        if isAFHeld {
            isAFHeld = false
            Task { try? await client?.setAutofocusHold(false) }
        }
        if isBurstShooting {
            burstArmTask?.cancel()
            burstArmTask = nil
            isBurstShooting = false
            isShutterPressed = false
            Task { try? await client?.endContinuousShutter() }
        }
        Task { await stopLiveView(userInitiated: false) }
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
        case .pictureProfile:      return "PP"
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
        // Real Sony 0xD22C FocusArea codes:
        // 0x0001 Wide, 0x0002 Zone, 0x0003 Center,
        // 0x0101 Spot S, 0x0102 Spot M, 0x0103 Spot L, 0x0104 Expanded Spot, 0x0105 Spot XS, 0x0106 Spot XL,
        // 0x0201..0x0209 Tracking variants.
        let isTracking = (focusAreaRaw & 0xFF00) == 0x0200
        let side = min(size.width, size.height)
        let invZoom = 1.0 / max(1.0, vfZoomScale)
        let clampSide: (CGFloat) -> CGFloat = { max(14, $0 * invZoom) }

        switch focusAreaRaw {
        case 0x0001, 0x0201: // 广域 Wide
            return (max(24, size.width * 0.44 * invZoom), max(24, size.height * 0.34 * invZoom), isTracking, false)
        case 0x0002, 0x0202: // 区 Zone
            let s = clampSide(side * 0.28)
            return (s, s, isTracking, false)
        case 0x0003, 0x0203: // 中间固定 Center
            let s = clampSide(side * 0.14)
            return (s, s, isTracking, false)
        case 0x0105, 0x0208: // 点:XS
            let s = clampSide(side * 0.042)
            return (s, s, isTracking, false)
        case 0x0101, 0x0204: // 点:S
            let s = clampSide(side * 0.062)
            return (s, s, isTracking, false)
        case 0x0102, 0x0205: // 点:M
            let s = clampSide(side * 0.105)
            return (s, s, isTracking, false)
        case 0x0103, 0x0206: // 点:L
            let s = clampSide(side * 0.165)
            return (s, s, isTracking, false)
        case 0x0106, 0x0209: // 点:XL
            let s = clampSide(side * 0.23)
            return (s, s, isTracking, false)
        case 0x0104, 0x0207: // 扩展点 Expanded Spot
            let s = clampSide(side * 0.075)
            return (s, s, isTracking, true)
        default:
            let s = clampSide(side * 0.105)
            return (s, s, isTracking, false)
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

/// Real-time focus-region sharpness meter with glowing peak indicator (isolated via `LiveViewModel`).
private struct LiveViewSharpnessMeterView: View {
    @ObservedObject var model: LiveViewSharpnessModel

    var body: some View {
        let score = Double(model.sharpnessScore ?? 0)
        let peak = Double(max(model.peakSharpness, model.sharpnessScore ?? 0))
        let isNearPeak = peak > 12 && score >= peak * 0.92

        HStack(spacing: 5) {
            Text("清晰度")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let fillW = w * min(1, max(0, score / 100.0))
                let peakX = w * min(1, max(0, peak / 100.0))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                    Capsule()
                        .fill(isNearPeak ? Color.green : AppleTheme.cameraGold)
                        .frame(width: fillW)
                    if peak > 5 {
                        Rectangle()
                            .fill(Color.white)
                            .frame(width: 1.5, height: 8)
                            .offset(x: max(0, peakX - 1))
                    }
                }
            }
            .frame(width: 56, height: 6)

            Text(model.sharpnessScore != nil ? String(format: "%.0f", score) : "--")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(isNearPeak ? Color.green : .white.opacity(0.85))
                .frame(width: 22, alignment: .trailing)
        }
    }
}
#endif
