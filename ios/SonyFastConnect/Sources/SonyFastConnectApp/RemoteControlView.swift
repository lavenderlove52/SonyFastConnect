#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import os
import Observation
import SonyProtocolCore

private struct LiveViewOverlayFlags: Sendable {
    var showHistogram: Bool
    var showFocusPeaking: Bool
}

/// Isolated 30fps display state so updating viewfinder frames never re-evaluates
/// `RemoteControlView`'s exposure strip, MF bar, or shutter deck.
@MainActor
@Observable
final class LiveViewModel {
    var image: UIImage?
    var histogramBins: [Float]?
    var fps: Double = 0

    func clear() {
        image = nil
        histogramBins = nil
        fps = 0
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
    let client: (any SonyCameraClient)?
    let deviceModel: String
    let accessMode: CameraAccessMode
    let autoStartLiveView: Bool
    let directShutter: Bool
    @Binding var statusText: String

    // LiveView & overlays (30fps image/histogram/fps isolated in LiveViewModel)
    @State private var liveViewModel = LiveViewModel()
    @State private var isLiveViewRunning: Bool = false
    @State private var isStartingLiveView: Bool = false
    @State private var liveViewReceiverTask: Task<Void, Never>?
    @State private var liveViewDecoderTask: Task<Void, Never>?
    @State private var liveViewStream: SonyLiveViewStream?
    @State private var liveViewSessionToken: UUID = UUID()
    @State private var overlayFlagsLock = OSAllocatedUnfairLock(
        initialState: LiveViewOverlayFlags(showHistogram: true, showFocusPeaking: false)
    )
    @State private var showHistogram: Bool = true
    @State private var showFocusPeaking: Bool = false
    @State private var showMFBar: Bool = false
    @State private var focusPoint: CGPoint?
    @State private var focusBoxColor: Color = .yellow
    @State private var focusToken: UUID = UUID()

    // Camera properties & inline non-blocking picker
    @State private var properties: [UInt16: SonyDeviceProperty] = [:]
    @State private var isRefreshingProps: Bool = false
    @State private var activeInlinePropCode: UInt16?

    // Shutter / Video / Intervalometer
    @State private var captureMode: CaptureMode = .photo
    @State private var isBusy: Bool = false
    @State private var showShutterConfirm: Bool = false
    @State private var isRecordingVideo: Bool = false
    @State private var recordingSeconds: Int = 0
    @State private var recordingTimerTask: Task<Void, Never>?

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
                if let code = activeInlinePropCode, let prop = properties[code], prop.isInteractive {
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
        .onAppear {
            guard client != nil, !isTransferOnly else { return }
            Task {
                await refreshProperties()
                if autoStartLiveView && !isLiveViewRunning {
                    await startLiveView()
                }
            }
        }
        .onDisappear {
            if isLiveViewRunning {
                Task { await stopLiveView() }
            }
        }
        .onChange(of: client == nil) { _, isDisconnected in
            if isDisconnected {
                Task {
                    await stopLiveView()
                    stopIntervalometer()
                    stopRecordingTimer()
                    properties = [:]
                    activeInlinePropCode = nil
                    focusPoint = nil
                }
            } else {
                Task {
                    guard !isTransferOnly else { return }
                    await refreshProperties()
                    if autoStartLiveView && !isLiveViewRunning {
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

            if isLiveViewRunning {
                LiveViewFPSLabel(model: liveViewModel)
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
    }

    // MARK: - 2. Viewfinder Canvas + Floating HUD

    private var viewfinderCanvas: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(white: 0.08))

                LiveViewImageSurface(
                    model: liveViewModel,
                    isConnected: client != nil
                )

                // Touch AF indicator (yellow = focusing, green = AF locked, red = AF failed)
                if let pt = focusPoint {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(focusBoxColor, lineWidth: 2.5)
                        .frame(width: 56, height: 56)
                        .position(pt)
                        .transition(.opacity)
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
                        }
                        Spacer()
                        hudPill("直方图", active: showHistogram, activeColor: .blue) {
                            showHistogram.toggle()
                            overlayFlagsLock.withLock { $0.showHistogram = showHistogram }
                        }
                        hudPill("峰值", active: showFocusPeaking, activeColor: .red) {
                            showFocusPeaking.toggle()
                            overlayFlagsLock.withLock { $0.showFocusPeaking = showFocusPeaking }
                        }
                        hudPill("MF", active: showMFBar || isCameraInMF, activeColor: .orange) {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                activeInlinePropCode = nil
                                showMFBar.toggle()
                            }
                        }
                    }
                    .padding(8)

                    Spacer()

                    if showHistogram && isLiveViewRunning {
                        HStack {
                            Spacer()
                            LiveViewHistogramContainer(model: liveViewModel)
                                .frame(width: 108, height: 44)
                                .padding(8)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        guard client != nil, isLiveViewRunning, geo.size.width > 0, geo.size.height > 0 else { return }
                        let nx = max(0, min(1, value.location.x / geo.size.width))
                        let ny = max(0, min(1, value.location.y / geo.size.height))
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeOut(duration: 0.15)) {
                            focusPoint = value.location
                        }
                        Task { await performTouchFocus(nx: nx, ny: ny) }
                    }
            )
        }
        .aspectRatio(3.0 / 2.0, contentMode: .fit)
        .padding(.horizontal, 8)
    }

    private func hudPill(_ title: String, active: Bool, activeColor: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(active ? activeColor.opacity(0.85) : Color.black.opacity(0.55))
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
                .foregroundStyle(.yellow)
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
                                    .background(selected ? Color.yellow : Color(white: 0.2))
                                    .clipShape(Capsule())
                            }
                            .id(val)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .onAppear {
                    proxy.scrollTo(prop.currentInt, anchor: .center)
                }
            }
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
                .foregroundStyle(.orange)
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

    private var exposureStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(exposedPropCodes, id: \.rawValue) { propCode in
                    let prop = properties[propCode.rawValue]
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
                        .background(isActive ? Color.yellow : Color(white: 0.15))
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
                            .foregroundStyle(captureMode == mode ? .yellow : .white.opacity(0.55))
                    }
                }
            }

            HStack {
                // Left: Intervalometer button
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
                            .foregroundStyle(intervalTask != nil ? .orange : .white.opacity(0.85))
                        Text(intervalTask != nil
                             ? "\(intervalShotsDone)/\(intervalTotalShots == 0 ? "∞" : "\(intervalTotalShots)")"
                             : "间隔拍")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(intervalTask != nil ? .orange : .white.opacity(0.65))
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
                            Task { await stopLiveView() }
                        } else {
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
                Section("按 Sony 相机间隔拍摄参数设置") {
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

                Section("拍摄预览") {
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
            .navigationTitle("间隔拍摄功能")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showIntervalSheet = false }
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
        statusText = "正在应用 \(label)..."
        do {
            try await client.setProperty(code: prop.code, dataType: prop.dataType, value: value)
            statusText = "已设为 \(label)"
            await refreshProperties()
        } catch {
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
    private func performTouchFocus(nx: Double, ny: Double) async {
        guard let client else { return }
        let token = UUID()
        focusToken = token
        focusBoxColor = .yellow
        statusText = "触控对焦中（等待机身 AF 确认）..."
        do {
            let result = try await client.touchFocus(normalizedX: nx, normalizedY: ny)
            focusBoxColor = result.isFocused ? .green : .red
            UINotificationFeedbackGenerator().notificationOccurred(result.isFocused ? .success : .warning)
            statusText = "触控对焦：\(result.localizedLabel)"
        } catch {
            focusBoxColor = .red
            statusText = "触控对焦失败：\(error.localizedDescription)"
        }
        try? await Task.sleep(nanoseconds: 1_400_000_000)
        if focusToken == token {
            withAnimation { focusPoint = nil }
        }
    }

    @MainActor
    private func fireShutterOnce() async {
        guard let client else { return }
        isBusy = true
        defer { isBusy = false }
        statusText = "正在拍摄..."
        do {
            try await client.triggerSingleShutter()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            statusText = "拍摄完成"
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
        do {
            try await client.toggleMovieRecording()
            isRecordingVideo.toggle()
            if isRecordingVideo {
                startRecordingTimer()
                statusText = "视频录制中..."
            } else {
                stopRecordingTimer()
                statusText = "已停止录像"
            }
        } catch {
            statusText = "录像控制失败：\(error.localizedDescription)"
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
        isStartingLiveView = true
        defer { isStartingLiveView = false }
        statusText = "正在开启实时取景..."
        do {
            let stream = try await client.openLiveViewStream()
            let token = UUID()
            liveViewSessionToken = token
            liveViewStream = stream
            isLiveViewRunning = true
            statusText = "点击取景画面可触控对焦"

            overlayFlagsLock.withLock {
                $0.showHistogram = showHistogram
                $0.showFocusPeaking = showFocusPeaking
            }

            // Decouple network drain from decode/analyze via bufferingNewest(1) so stale frames drop automatically.
            let (frameStream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let flagsLock = overlayFlagsLock
            let model = liveViewModel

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
                                self.statusText = "实时取景已停止"
                                Task { await self.stopLiveView(ifMatching: token) }
                            }
                        }
                        break
                    }
                }
            }

            liveViewDecoderTask = Task.detached(priority: .userInitiated) {
                let processor = LiveViewProcessor()
                var frames = 0
                var windowStart = Date()
                for await jpeg in frameStream {
                    if Task.isCancelled { break }
                    let flags = flagsLock.withLock { $0 }
                    guard let analysis = processor.process(
                        jpegData: jpeg,
                        enableHistogram: flags.showHistogram,
                        enableFocusPeaking: flags.showFocusPeaking
                    ) else { continue }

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
                        model.image = analysis.image
                        model.histogramBins = analysis.histogramBins
                        if let fps = computedFPS {
                            model.fps = fps
                        }
                    }
                }
            }
        } catch {
            statusText = "开启取景失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func stopLiveView(ifMatching token: UUID? = nil) async {
        if let token, liveViewSessionToken != token { return }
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
        liveViewModel.clear()
        focusPoint = nil
    }

    private func localizedPropName(_ code: SonyPropertyCode) -> String {
        switch code {
        case .focusMode:       return "对焦模式"
        case .focusArea:       return "对焦区域"
        case .driveMode:       return "单拍/连拍"
        case .focusIndication: return "合焦状态"
        case .batteryLevel:    return "电量"
        case .shutterSpeed:    return "快门"
        case .fNumber:         return "光圈"
        case .iso:             return "ISO"
        case .exposureBias:    return "EV"
        case .whiteBalance:    return "白平衡"
        case .creativeLook:    return "滤镜"
        case .pictureEffect:   return "效果"
        case .recordingState:  return "录像"
        case .liveViewURL:     return "取景"
        }
    }

    private func formatDuration(_ sec: Int) -> String {
        String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}

private struct LiveViewImageSurface: View {
    let model: LiveViewModel
    let isConnected: Bool

    var body: some View {
        if let img = model.image {
            Image(uiImage: img)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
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

private struct LiveViewFPSLabel: View {
    let model: LiveViewModel

    var body: some View {
        Text(String(format: "%.0f fps", model.fps))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white.opacity(0.7))
    }
}

private struct LiveViewHistogramContainer: View {
    let model: LiveViewModel

    var body: some View {
        if let bins = model.histogramBins {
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
