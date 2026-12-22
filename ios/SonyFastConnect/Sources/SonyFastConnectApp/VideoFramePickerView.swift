#if os(iOS) && canImport(SwiftUI) && canImport(UIKit) && canImport(AVFoundation)
import SwiftUI
import UIKit
import AVFoundation

/// Frame-accurate scrubber for choosing the Live Photo start and cover frames
/// from the source video, instead of the coarse percentage sliders.
struct VideoFramePickerView: View {
    let videoURL: URL
    let liveDuration: Double
    let onApply: (Double, Double) -> Void
    let onClose: () -> Void

    private let initialStart: Double
    private let initialCoverRatio: Double

    @State private var player = AVPlayer()
    @State private var totalDuration: Double
    @State private var cursorSeconds: Double
    @State private var pendingStart: Double
    @State private var pendingCoverSeconds: Double
    @State private var frameRate: Double = 30
    @State private var isPlaying = false
    @State private var timeObserver: Any?
    @State private var loadError: String?

    init(
        videoURL: URL,
        totalDuration: Double,
        initialStart: Double,
        liveDuration: Double,
        initialCoverRatio: Double,
        onApply: @escaping (Double, Double) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.videoURL = videoURL
        self.liveDuration = liveDuration
        self.onApply = onApply
        self.onClose = onClose
        self.initialStart = initialStart
        self.initialCoverRatio = initialCoverRatio
        let safeTotal = max(totalDuration, 0.1)
        _totalDuration = State(initialValue: safeTotal)
        _cursorSeconds = State(initialValue: initialStart)
        _pendingStart = State(initialValue: initialStart)
        _pendingCoverSeconds = State(initialValue: min(safeTotal, initialStart + liveDuration * initialCoverRatio))
    }

    private var maxStart: Double {
        max(0, totalDuration - liveDuration)
    }

    private var pendingCoverTime: Double {
        min(max(pendingStart, pendingCoverSeconds), pendingStart + liveDuration)
    }

    private var pendingCoverRatio: Double {
        guard liveDuration > 0 else { return initialCoverRatio }
        return min(max(0, (pendingCoverTime - pendingStart) / liveDuration), 1)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            playerArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            controlDeck
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task { await setupPlayer() }
        .onAppear(perform: addTimeObserver)
        .onDisappear {
            removeTimeObserver()
            player.pause()
            isPlaying = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { note in
            if let finishedItem = note.object as? AVPlayerItem, finishedItem === player.currentItem {
                isPlaying = false
                player.pause()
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
                Text("精细选帧")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("\(String(format: "%.2f", totalDuration))s 原片 · \(String(format: "%.0f", frameRate))fps · 实况 \(String(format: "%.1f", liveDuration))s")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
            }

            Spacer()

            Button("应用") { apply() }
                .buttonStyle(AppleGlassPillStyle(highlighted: true))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(AppleTheme.studioDeck)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppleTheme.darkHairline).frame(height: 0.5)
        }
    }

    // MARK: - Player

    private var playerArea: some View {
        ZStack {
            FramePickerPlayerSurface(player: player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(10)

            if let loadError {
                Text(loadError)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            VStack {
                Spacer()
                HStack {
                    Button {
                        seek(to: pendingStart)
                    } label: {
                        Label("跳到起点", systemImage: "arrow.turn.down.right")
                    }
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.55))
                    .clipShape(Capsule())

                    Spacer()

                    Button {
                        togglePlayback()
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.black.opacity(0.55))
                            .clipShape(Circle())
                    }
                }
                .padding(14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Controls

    private var controlDeck: some View {
        VStack(spacing: 12) {
            HStack {
                Text(formatTimecode(cursorSeconds))
                    .font(.system(.body, design: .monospaced).weight(.semibold))
                    .foregroundStyle(AppleTheme.cameraGold)
                Spacer()
                Button {
                    stepFrames(-1)
                } label: {
                    Label("−1帧", systemImage: "backward.frame")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))

                Button {
                    stepFrames(1)
                } label: {
                    Label("+1帧", systemImage: "forward.frame")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
            }
            .padding(.horizontal, 14)

            Slider(
                value: Binding(
                    get: { cursorSeconds },
                    set: { seek(to: $0, tolerance: CMTime(seconds: 0.15, preferredTimescale: 600)) }
                ),
                in: 0...max(0.1, totalDuration),
                onEditingChanged: { editing in
                    if !editing {
                        seek(to: cursorSeconds, tolerance: .zero)
                    }
                }
            )
            .tint(.white)
            .disabled(loadError != nil)
            .padding(.horizontal, 14)

            HStack(spacing: 10) {
                Button {
                    setStartAtCursor()
                } label: {
                    VStack(spacing: 2) {
                        Text("设为起点")
                            .font(.caption.weight(.semibold))
                        Text(String(format: "%.2fs", pendingStart))
                            .font(.system(size: 10, design: .monospaced))
                            .opacity(0.8)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(AppleTheme.studioChip)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                Button {
                    setCoverAtCursor()
                } label: {
                    VStack(spacing: 2) {
                        Text("设为封面帧")
                            .font(.caption.weight(.semibold))
                        Text("\(Int(pendingCoverRatio * 100))% · \(String(format: "%.2fs", pendingCoverTime))")
                            .font(.system(size: 10, design: .monospaced))
                            .opacity(0.8)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(AppleTheme.studioChip)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(.horizontal, 14)

            Text("拖动滑杆或逐帧微调定位画面；先设起点，再在起点之后 \(String(format: "%.1f", liveDuration)) 秒内选封面帧。")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.5))
                .padding(.horizontal, 14)
        }
        .padding(.top, 12)
        .padding(.bottom, 16)
        .background(Color(white: 0.09))
    }

    // MARK: - Actions

    private func apply() {
        let start = min(max(0, pendingStart), maxStart)
        let coverRatio: Double
        if liveDuration > 0 {
            coverRatio = min(max(0, (pendingCoverTime - start) / liveDuration), 1)
        } else {
            coverRatio = initialCoverRatio
        }
        player.pause()
        onApply(start, coverRatio)
    }

    private func setStartAtCursor() {
        pendingStart = min(max(0, cursorSeconds), maxStart)
    }

    private func setCoverAtCursor() {
        pendingCoverSeconds = min(max(pendingStart, cursorSeconds), pendingStart + liveDuration)
    }

    private func stepFrames(_ frames: Int) {
        seek(to: cursorSeconds + Double(frames) / max(frameRate, 1))
    }

    private func seek(to seconds: Double, tolerance: CMTime = .zero) {
        isPlaying = false
        player.pause()
        let clamped = min(max(0, seconds), max(0, totalDuration - 0.01))
        cursorSeconds = clamped
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        )
    }

    private func togglePlayback() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            let startPos = cursorSeconds >= max(0, totalDuration - 0.05) ? 0 : cursorSeconds
            cursorSeconds = startPos
            player.seek(
                to: CMTime(seconds: startPos, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            player.play()
            isPlaying = true
        }
    }

    // MARK: - Player Setup

    @MainActor
    private func setupPlayer() async {
        let asset = AVURLAsset(url: videoURL)
        do {
            let duration = try await asset.load(.duration).seconds
            if duration.isFinite && duration > 0.05 {
                totalDuration = duration
            }
            if let track = try await asset.loadTracks(withMediaType: .video).first {
                let rate = try await track.load(.nominalFrameRate)
                if rate.isFinite && rate > 1 {
                    frameRate = Double(rate)
                }
            }
        } catch {
            loadError = "无法读取视频：\(error.localizedDescription)"
            return
        }
        guard !Task.isCancelled else { return }
        let item = AVPlayerItem(asset: asset)
        player.replaceCurrentItem(with: item)
        player.isMuted = true
        // A seek issued before the item is ready can be dropped.
        var waited = 0
        while item.status == .unknown && waited < 40 && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
        guard !Task.isCancelled else { return }
        if item.status == .failed {
            loadError = "视频加载失败：\(item.error?.localizedDescription ?? "未知错误")"
            return
        }
        seek(to: min(initialStart, maxStart))
    }

    private func addTimeObserver() {
        removeTimeObserver()
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.03, preferredTimescale: 600),
            queue: .main
        ) { time in
            let secs = time.seconds
            guard secs.isFinite else { return }
            Task { @MainActor in
                guard isPlaying else { return }
                cursorSeconds = min(max(0, secs), totalDuration)
            }
        }
    }

    private func removeTimeObserver() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
    }

    private func formatTimecode(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let minutes = Int(clamped) / 60
        let secs = clamped - Double(minutes * 60)
        return String(format: "%02d:%05.2f", minutes, secs)
    }
}

private struct FramePickerPlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: Surface, context: Context) {
        uiView.playerLayer.player = player
    }

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
#endif
