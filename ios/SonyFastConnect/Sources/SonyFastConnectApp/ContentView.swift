#if os(iOS) && canImport(SwiftUI)
import SwiftUI
import Security
#if canImport(UIKit)
import UIKit
#endif
import SonyProtocolCore

/// App-wide user preferences persisted across launches.
enum AppPrefs {
    static let autoStartLiveView = "sfc.pref.autoStartLiveView"
    static let directShutterWithoutConfirm = "sfc.pref.directShutter"
    static let thermalSaverMode = "sfc.pref.thermalSaverMode"
    static let autoPauseLiveViewOnIdle = "sfc.pref.autoPauseLiveViewOnIdle"
    static let liveViewMaxFPS = "sfc.pref.liveViewMaxFPS"
    static let liveViewFPSOptions = [10, 15, 20, 25, 30]
}

/// Productized iOS root container: Smart 1-Tap Connect, Pro Monitor Remote, and Native-style Photo Gallery.
public struct ContentView: View {
    @AppStorage("sfc.camera.host") private var host: String = "192.168.31.219"
    @AppStorage("sfc.camera.sshUser") private var sshUser: String = ""
    @AppStorage("sfc.camera.sshFingerprint") private var sshFingerprint: String = ""
    @AppStorage(AppPrefs.autoStartLiveView) private var autoStartLiveView: Bool = true
    @AppStorage(AppPrefs.directShutterWithoutConfirm) private var directShutter: Bool = true
    @AppStorage(AppPrefs.thermalSaverMode) private var thermalSaverMode: Bool = false
    @AppStorage(AppPrefs.autoPauseLiveViewOnIdle) private var autoPauseLiveViewOnIdle: Bool = true
    @AppStorage(AppPrefs.liveViewMaxFPS) private var liveViewMaxFPS: Int = 30
    @State private var sshPassword: String = KeychainPasswordStore.load() ?? ""

    @State private var selectedTab: Int = 0
    @State private var statusText: String = "准备就绪"
    @State private var errorHint: ConnectionErrorHint?
    @State private var deviceSummary: CameraDeviceSummary?
    @State private var isBusy: Bool = false
    @State private var connectionLost: Bool = false
    @State private var didBackground: Bool = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var connectTask: Task<Void, Never>?
    @State private var connectAttemptID: UUID = UUID()
    @State private var pendingClient: (any SonyCameraClient)?
    @State private var activeClient: (any SonyCameraClient)?
    @State private var mediaItems: [CameraMediaItem] = []
    @State private var selectedSlotFilter: Int = 1

    #if canImport(UIKit)
    @StateObject private var batchManager = BatchTransferManager()
    @State private var galleryImageCache = BoundedImageCache()
    #endif

    // Sheets & Discovery
    @State private var showSettingsSheet: Bool = false
    @State private var showQRScanner: Bool = false
    @State private var scannedWiFiQR: SonyWiFiQRPayload?

    private let clientFactory: @Sendable (CameraConnectionConfig) -> any SonyCameraClient

    public init(
        clientFactory: @escaping @Sendable (CameraConnectionConfig) -> any SonyCameraClient = { _ in
            AutoSonyCameraClient(dialer: NWByteStreamDialer())
        }
    ) {
        self.clientFactory = clientFactory
    }

    private var hasCredentials: Bool {
        !sshUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !sshPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isTransferOnly: Bool {
        deviceSummary?.accessMode == .transferOnly
    }

    private var accessModeBadge: String? {
        guard activeClient != nil, let mode = deviceSummary?.accessMode, mode != .unknown else { return nil }
        return mode == .transferOnly ? "传输模式" : "遥控模式"
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            connectionTab
                .tabItem {
                    Label("相机", systemImage: "camera.aperture")
                }
                .tag(0)

            #if canImport(UIKit)
            RemoteControlView(
                client: activeClient,
                deviceModel: deviceSummary?.model ?? "ILCE-7M5",
                accessMode: deviceSummary?.accessMode ?? .unknown,
                autoStartLiveView: autoStartLiveView,
                directShutter: directShutter,
                isActiveTab: selectedTab == 1,
                statusText: $statusText,
                batchManager: batchManager
            )
            .tabItem {
                Label("遥控", systemImage: "camera.viewfinder")
            }
            .tag(1)

            PhotoGalleryView(
                client: activeClient,
                mediaItems: $mediaItems,
                selectedSlotFilter: $selectedSlotFilter,
                batchManager: batchManager,
                cache: galleryImageCache,
                isGalleryActive: selectedTab == 2
            )
            .tabItem {
                Label("相册", systemImage: "photo.on.rectangle.angled")
            }
            .tag(2)

            RAWStudioTabView(
                isCameraConnected: activeClient != nil,
                onDisconnectCamera: {
                    Task { await disconnectCamera() }
                },
                batchManager: batchManager,
                onEnterHeavyEditor: { galleryImageCache.clearFull() }
            )
            .tabItem {
                Label("P图", systemImage: "slider.horizontal.3")
            }
            .tag(3)
            #endif
        }
        #if canImport(UIKit)
        .onChange(of: selectedTab) { newTab in
            // In P图 tab, keep transfer running at `.utility` priority and release full-res gallery RAM.
            batchManager.lowPriorityMode = (newTab == 3)
            if newTab == 3 {
                galleryImageCache.clearFull()
            }
            // Leaving Remote Control immediately resumes any batch transfer paused for LiveView.
            if newTab != 1 {
                batchManager.resumeIfPausedForLiveView()
            }
        }
        #endif
        .overlay(alignment: .top) {
            if connectionLost && activeClient == nil {
                reconnectBanner
            }
        }
        .task(id: activeClient != nil) {
            // Lightweight local health watch (no network I/O): surfaces dead sessions within seconds.
            guard let client = activeClient else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if Task.isCancelled { break }
                if !(await client.isSessionAlive()) {
                    await handleConnectionLost()
                    break
                }
            }
        }
        .onChange(of: selectedTab) { tab in
            #if canImport(UIKit)
            UIApplication.shared.isIdleTimerDisabled = (activeClient != nil && tab == 1)
            #endif
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .background:
                didBackground = true
            case .active:
                // Only after a real background trip (not permission sheets / Control Center `.inactive`).
                let wasBackgrounded = didBackground
                didBackground = false
                guard wasBackgrounded, let client = activeClient else { return }
                // Transfer-only mode (Send to Smartphone) does not expose shooting properties.
                guard deviceSummary?.accessMode != .transferOnly else { return }
                Task {
                    do {
                        _ = try await client.fetchProperties()
                    } catch {
                        if !(await client.isSessionAlive()) {
                            await handleConnectionLost()
                        }
                    }
                }
            default:
                break
            }
        }
    }

    private var reconnectBanner: some View {
        Button {
            if isBusy {
                cancelConnecting()
            } else {
                connectTask = Task { await smartConnect() }
            }
        } label: {
            HStack(spacing: 8) {
                if isBusy {
                    ProgressView().tint(.white)
                    Text("正在重连（轻点取消）")
                } else {
                    Image(systemName: "wifi.exclamationmark")
                    Text("连接已断开 · 点此一键重连")
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color.orange)
        }
        .buttonStyle(.plain)
    }

    @MainActor
    private func handleConnectionLost() async {
        guard let client = activeClient else { return }
        #if canImport(UIKit)
        batchManager.cancel()
        #endif
        await client.disconnect()
        activeClient = nil
        deviceSummary = nil
        connectionLost = true
        statusText = "连接已断开"
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = false
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        #endif
    }

    // MARK: - Tab 1: Smart 1-Tap Connect Home

    private var connectionTab: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    // Main Device Hero Card
                    deviceHeroCard

                    // First-time setup guide when credentials are missing
                    if !hasCredentials {
                        onboardingGuideCard
                    }

                    // Actionable error troubleshooting card
                    if let hint = errorHint {
                        errorGuidanceCard(hint)
                    }

                    // Quick workflow shortcuts once connected
                    if activeClient != nil {
                        connectedShortcutsSection
                    }
                }
                .padding()
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("SonyFastConnect")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("连接设置")
                }
            }
            .sheet(isPresented: $showSettingsSheet) {
                connectionSettingsSheet
            }
            #if canImport(UIKit) && canImport(AVFoundation)
            .sheet(isPresented: $showQRScanner) {
                QRScannerSheet(
                    onScanned: { raw in
                        showQRScanner = false
                        handleScannedQR(raw)
                    },
                    onCancel: { showQRScanner = false }
                )
            }
            .alert(
                "已识别相机 Wi-Fi 二维码",
                isPresented: Binding(
                    get: { scannedWiFiQR != nil },
                    set: { if !$0 { scannedWiFiQR = nil } }
                ),
                presenting: scannedWiFiQR
            ) { _ in
                Button("去系统设置连 Wi-Fi") {
                    openSystemSettings()
                    scannedWiFiQR = nil
                }
                Button("好的", role: .cancel) { scannedWiFiQR = nil }
            } message: { qr in
                Text("网络名称：\(qr.ssid)\n密码已自动复制到剪贴板，IP 已设为 \(qr.suggestedCameraIP)。\n\n在“设置 → 无线局域网”粘贴连接后，返回点“一键连接”即可。")
            }
            #endif
        }
    }

    private var deviceHeroCard: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(activeClient != nil ? Color.green.opacity(0.14) : Color.primary.opacity(0.06))
                        .frame(width: 52, height: 52)
                    Image(systemName: "camera.aperture")
                        .font(.title2.weight(.medium))
                        .foregroundStyle(activeClient != nil ? .green : .primary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(deviceSummary?.model ?? "Sony 相机 (A7M5 / α6400)")
                            .font(.title3.weight(.bold))
                        if let fw = deviceSummary?.firmwareVersion {
                            Text("v\(fw)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.15))
                                .clipShape(Capsule())
                        }
                        if let badge = accessModeBadge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(isTransferOnly ? Color.orange : Color.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background((isTransferOnly ? Color.orange : Color.green).opacity(0.15))
                                .clipShape(Capsule())
                        }
                    }

                    HStack(spacing: 6) {
                        Circle()
                            .fill(activeClient != nil ? Color.green : (isBusy ? Color.orange : Color.gray))
                            .frame(width: 8, height: 8)
                        Text(statusText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
            }

            // Primary 1-tap connect (or tap again to cancel while connecting) & QR scan buttons
            VStack(spacing: 10) {
                Button {
                    if isBusy {
                        cancelConnecting()
                    } else {
                        connectTask = Task { await smartConnect() }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isBusy {
                            ProgressView().tint(Color(uiColor: .systemBackground))
                            Text("正在连接（轻点取消）")
                        } else {
                            Image(systemName: activeClient == nil ? "bolt.horizontal.fill" : "arrow.triangle.2.circlepath")
                            Text(activeClient == nil ? "一键连接相机" : "重新连接")
                        }
                    }
                }
                .buttonStyle(
                    ApplePrimaryPillStyle(
                        background: isBusy ? Color.secondary : Color.primary,
                        foreground: Color(uiColor: .systemBackground)
                    )
                )

                HStack(spacing: 10) {
                    #if canImport(UIKit) && canImport(AVFoundation)
                    Button {
                        showQRScanner = true
                    } label: {
                        Label("扫码直连", systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(AppleSecondaryPillStyle())
                    .disabled(isBusy)
                    #endif

                    if activeClient != nil {
                        Button(role: .destructive) {
                            Task { await disconnectCamera() }
                        } label: {
                            Label("断开连接", systemImage: "xmark")
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(AppleSecondaryPillStyle())
                        .disabled(isBusy)
                    } else {
                        Button {
                            showSettingsSheet = true
                        } label: {
                            Label("连接设置", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(AppleSecondaryPillStyle())
                        .disabled(isBusy)
                    }
                }
            }
        }
        .padding(18)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var onboardingGuideCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("首次连接 2 步配置", systemImage: "sparkles")
                .font(.headline)
            Text("1. 打开 A7M5 菜单「网络 → 电脑遥控功能 → 访问验证信息」，查看用户名与密码。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("2. 点击上方「连接设置」填入一次即可加密保存在本机钥匙串，以后全程一键直连。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("相机模式区别：\n• 遥控拍摄 / 使用智能手机控制：支持遥控、实时取景与传图\n• 发送到智能手机：仅支持在「相册」浏览与下载，不能遥控")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.blue.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func errorGuidanceCard(_ hint: ConnectionErrorHint) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(hint.title, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text(hint.checklist)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                if hint.suggestWiFiSettings {
                    Button("打开系统设置") { openSystemSettings() }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Capsule())
                }
                if hint.suggestEditCredentials {
                    Button("核对相机凭证") { showSettingsSheet = true }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(Capsule())
                }
                #if canImport(UIKit) && canImport(AVFoundation)
                Button("扫码直连") { showQRScanner = true }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(Capsule())
                #endif
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.orange.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var connectedShortcutsSection: some View {
        HStack(spacing: 12) {
            Button {
                selectedTab = 1
            } label: {
                VStack(spacing: 8) {
                    Image(systemName: "camera.viewfinder")
                        .font(.title2)
                        .foregroundStyle(isTransferOnly ? Color.secondary : Color.blue)
                    Text("遥控与实时取景")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isTransferOnly ? Color.secondary : Color.primary)
                    Text(isTransferOnly ? "发送到手机模式不可用" : "触控对焦 • 曝光 • 录像")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .disabled(isTransferOnly)

            Button {
                selectedTab = 2
            } label: {
                VStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.title2)
                        .foregroundStyle(.green)
                    Text("浏览与传原图")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("高清预览 • 批量导入 • GPS")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    // MARK: - Settings Sheet (hides technical SSH details from main screen)

    private var connectionSettingsSheet: some View {
        NavigationStack {
            Form {
                Section("相机访问验证（保存至本机钥匙串）") {
                    TextField("用户名（相机访问验证）", text: $sshUser)
                        .autocorrectionDisabled()
                    SecureField("密码（相机访问验证）", text: $sshPassword)
                }

                Section("拍摄与取景习惯") {
                    Toggle("进入遥控页自动开启取景", isOn: $autoStartLiveView)
                    Toggle("点击快门直接拍摄（免弹窗确认）", isOn: $directShutter)
                    Picker("取景帧率上限", selection: $liveViewMaxFPS) {
                        ForEach(AppPrefs.liveViewFPSOptions, id: \.self) { fps in
                            Text("\(fps) fps").tag(fps)
                        }
                    }
                    Toggle(isOn: $autoPauseLiveViewOnIdle) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("遥控无操作自动休眠取景（60秒）")
                            Text("60 秒未操作自动暂停相机 30fps 取景推流以省电，轻点画面即可瞬间恢复")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $thermalSaverMode) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("省电降温模式（温控降频）")
                            Text("开启后取景限帧 18fps、机身偏热自动降帧并降低调色 GPU 频率；关闭则保持满帧流畅")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("高级网络参数") {
                    TextField("上次相机 IP", text: $host)
                        .autocorrectionDisabled()
                    TextField("SSH 主机指纹 SHA256（可选）", text: $sshFingerprint)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle("连接与拍摄设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        KeychainPasswordStore.save(sshPassword)
                        showSettingsSheet = false
                    }
                }
            }
        }
    }

    // MARK: - Smart 1-Tap Connect (Cached IP -> Auto-Discover Fallback, Cancellable)

    @MainActor
    private func cancelConnecting() {
        connectAttemptID = UUID()
        connectTask?.cancel()
        connectTask = nil
        let clientToClose = pendingClient
        pendingClient = nil
        isBusy = false
        errorHint = nil
        statusText = "已取消连接"
        if let clientToClose {
            Task { await clientToClose.disconnect() }
        }
    }

    @MainActor
    private func smartConnect() async {
        let attemptID = UUID()
        connectAttemptID = attemptID
        isBusy = true
        errorHint = nil
        connectionLost = false
        defer {
            if connectAttemptID == attemptID {
                isBusy = false
                pendingClient = nil
                connectTask = nil
            }
        }

        if let existing = activeClient {
            #if canImport(UIKit)
            batchManager.cancel()
            #endif
            await existing.disconnect()
            activeClient = nil
        }

        guard !Task.isCancelled else { return }
        KeychainPasswordStore.save(sshPassword)

        // Step 1: Fast probe on saved IP (or 192.168.122.1) first; if unreachable, auto-discover LAN/Direct/Hotspot
        var targetIP = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if targetIP.isEmpty { targetIP = "192.168.122.1" }

        statusText = "正在检测相机 \(targetIP)..."
        var detectedProto = await CameraDiscovery.detectProtocol(ip: targetIP, timeoutMS: 1200)
        guard !Task.isCancelled else { return }

        if detectedProto == .unknown {
            statusText = "未找到上次地址，正在自动扫描直连与局域网..."
            let found = await CameraDiscovery.discoverCameras(timeoutMS: 350)
            guard !Task.isCancelled else { return }
            if let first = found.first {
                targetIP = first.ip
                host = first.ip
                detectedProto = first.detectedProtocol
                statusText = "发现相机 \(first.ip)（\(first.detectedProtocol)），正在连接..."
            } else {
                statusText = "未发现可连接的相机"
                errorHint = ConnectionErrorHint(
                    title: "未发现 Sony 相机",
                    checklist: "请确认：\n1. A7M5：已开机，并开启「遥控拍摄」（遥控+取景）或「发送到智能手机」（仅浏览/传输）\n2. α6400：已开启「使用智能手机控制」或「发送到智能手机」，并连接相机 DIRECT-... Wi-Fi\n3. iOS「设置 → 隐私与安全性 → 本地网络」已允许本 App",
                    suggestWiFiSettings: true,
                    suggestEditCredentials: false
                )
                return
            }
        } else {
            statusText = "发现 \(detectedProto)（\(targetIP)），正在连接..."
        }

        // A7M5 (SSH + PTP/IP) requires SSH credentials; α6400 (ScalarWebAPI) connects passwordlessly.
        if detectedProto == .sshPTPIP && !hasCredentials {
            statusText = "检测到 A7M5，请先填写访问验证信息"
            showSettingsSheet = true
            return
        }

        let config = CameraConnectionConfig(
            host: targetIP,
            sshUser: sshUser,
            sshPassword: sshPassword,
            sshHostFingerprintSHA256: sshFingerprint
        )
        let client = clientFactory(config)
        pendingClient = client

        do {
            let summary = try await withThrowingTaskGroup(of: CameraDeviceSummary.self) { group in
                group.addTask { try await client.connect(config: config) }
                group.addTask {
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                    throw PTPIPError.malformedPayload("连接超时（15 秒）")
                }
                let result = try await group.next()!
                group.cancelAll()
                return result
            }
            guard !Task.isCancelled, connectAttemptID == attemptID else {
                await client.disconnect()
                return
            }
            activeClient = client
            deviceSummary = summary
            #if canImport(UIKit)
            UIApplication.shared.isIdleTimerDisabled = (selectedTab == 1)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            if summary.accessMode == .unknown {
                statusText = "已连接 • \(targetIP)"
            } else {
                statusText = "已连接 • \(targetIP) · \(summary.accessMode.localizedLabel)"
            }
        } catch is CancellationError {
            await client.disconnect()
            if connectAttemptID == attemptID {
                statusText = "已取消连接"
            }
        } catch {
            if Task.isCancelled || connectAttemptID != attemptID {
                await client.disconnect()
                if connectAttemptID == attemptID {
                    statusText = "已取消连接"
                }
                return
            }
            print("[SonyFastConnect][Connect] error: \(String(describing: error))")
            await client.disconnect()
            deviceSummary = nil
            #if canImport(UIKit)
            UIApplication.shared.isIdleTimerDisabled = false
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            #endif
            let desc = error.localizedDescription
            statusText = "连接失败"
            if desc.lowercased().contains("auth") {
                errorHint = ConnectionErrorHint(
                    title: "相机访问验证未通过",
                    checklist: "相机拒绝了当前用户名或密码，请核对 A7M5「访问验证信息」中的大小写字符。",
                    suggestWiFiSettings: false,
                    suggestEditCredentials: true
                )
            } else {
                errorHint = ConnectionErrorHint(
                    title: "无法建立连接",
                    checklist: "原因：\(desc)\n请确认相机屏幕未休眠，且已开启「遥控拍摄」或「发送到智能手机」。",
                    suggestWiFiSettings: true,
                    suggestEditCredentials: false
                )
            }
        }
    }

    @MainActor
    private func disconnectCamera() async {
        isBusy = true
        defer { isBusy = false }
        #if canImport(UIKit)
        batchManager.cancel()
        #endif
        if let client = activeClient {
            await client.disconnect()
        }
        activeClient = nil
        deviceSummary = nil
        mediaItems = []
        errorHint = nil
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
        statusText = "已断开连接"
    }

    #if canImport(UIKit)
    @MainActor
    private func handleScannedQR(_ raw: String) {
        if let qr = SonyWiFiQRPayload.parse(raw) {
            host = qr.suggestedCameraIP
            if !qr.password.isEmpty {
                UIPasteboard.general.string = qr.password
            }
            scannedWiFiQR = qr
            errorHint = nil
            statusText = "已扫码 \(qr.ssid)，请连上该 Wi-Fi 后点一键连接"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else {
            statusText = "未能识别该二维码，请对准相机 Wi-Fi Direct 二维码"
        }
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
    #endif
}

private struct ConnectionErrorHint {
    let title: String
    let checklist: String
    let suggestWiFiSettings: Bool
    let suggestEditCredentials: Bool
}

extension CameraMediaItem {
    var uniqueKey: String { "\(slot)-\(id)-\(fileID)-\(cameraPath)" }

    var displayFileName: String {
        let normalized = cameraPath.replacingOccurrences(of: "\\", with: "/")
        return (normalized as NSString).lastPathComponent
    }

    var fileExtension: String {
        (displayFileName as NSString).pathExtension.lowercased()
    }

    var isJPEG: Bool {
        fileExtension == "jpg" || fileExtension == "jpeg"
    }

    var isVideo: Bool {
        fileExtension == "mp4" || fileExtension == "mov" || fileExtension == "m4v"
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
    }
}

private enum KeychainPasswordStore {
    private static let service = "com.sonyfastconnect.ios.ssh"
    private static let account = "a7m5-password"

    static func save(_ password: String) {
        guard let data = password.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess {
            print("[SonyFastConnect][Keychain] SecItemAdd failed: \(status)")
        }
    }

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
#endif
