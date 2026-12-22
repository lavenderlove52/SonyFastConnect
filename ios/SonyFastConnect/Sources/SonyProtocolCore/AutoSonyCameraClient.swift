import Foundation

/// Protocol-auto-detecting Sony camera client.
/// Transparently supports:
/// - **Sony A7M5 / Creators' App generation**: SSH (port 22) -> PTP/IP (localhost:15740) & LiveView (localhost:60152)
/// - **Sony α6400 / Imaging Edge Mobile generation**: ScalarWebAPI HTTP JSON-RPC (ports 8080/10000) & UPnP (64321/61000)
/// - **Direct Plaintext PTP/IP cameras**: TCP port 15740 without SSH tunnel
public actor AutoSonyCameraClient: SonyCameraClient {
    private let dialer: any ByteStreamDialer
    private let friendlyName: String
    private var backend: (any SonyCameraClient)?

    public init(
        dialer: any ByteStreamDialer = NWByteStreamDialer(),
        friendlyName: String = "SonyFastConnect-iOS"
    ) {
        self.dialer = dialer
        self.friendlyName = friendlyName
    }

    public func connect(config: CameraConnectionConfig) async throws -> CameraDeviceSummary {
        let host = config.host
        let kind = await CameraDiscovery.detectProtocol(ip: host, timeoutMS: 1200)
        print("[SonyFastConnect][Auto] Detected protocol for \(host): \(kind)")

        let chosen: any SonyCameraClient
        switch kind {
        case .sshPTPIP:
            chosen = PTPIPSonyCameraClient(
                tunnelProvider: LibSSH2TunnelProvider(),
                dialer: dialer,
                friendlyName: friendlyName
            )
        case .scalarWebAPI:
            chosen = SonyScalarWebAPIClient(dialer: dialer)
        case .directPTPIP:
            chosen = PTPIPSonyCameraClient(
                tunnelProvider: DirectPTPIPTunnelProvider(remotePort: 15740),
                dialer: DirectHostDialer(remoteHost: host, base: dialer),
                friendlyName: friendlyName
            )
        case .unknown:
            // If user supplied SSH credentials, attempt SSH/PTP first; otherwise try ScalarWebAPI (α6400).
            if !config.sshUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                chosen = PTPIPSonyCameraClient(
                    tunnelProvider: LibSSH2TunnelProvider(),
                    dialer: dialer,
                    friendlyName: friendlyName
                )
            } else {
                chosen = SonyScalarWebAPIClient(dialer: dialer)
            }
        }

        self.backend = chosen
        do {
            return try await chosen.connect(config: config)
        } catch {
            self.backend = nil
            throw error
        }
    }

    public func listContents(slot: UInt32?) async throws -> [CameraMediaItem] {
        guard let backend else { throw PTPIPError.notConnected }
        return try await backend.listContents(slot: slot)
    }

    public func downloadJPEG(item: CameraMediaItem, destinationURL: URL) async throws -> String {
        guard let backend else { throw PTPIPError.notConnected }
        return try await backend.downloadJPEG(item: item, destinationURL: destinationURL)
    }

    public func downloadOriginal(item: CameraMediaItem, destinationURL: URL) async throws -> String {
        guard let backend else { throw PTPIPError.notConnected }
        return try await backend.downloadOriginal(item: item, destinationURL: destinationURL)
    }

    public func downloadOriginal(
        item: CameraMediaItem,
        destinationURL: URL,
        resumeFromByteOffset: UInt64
    ) async throws -> String {
        guard let backend else { throw PTPIPError.notConnected }
        return try await backend.downloadOriginal(
            item: item,
            destinationURL: destinationURL,
            resumeFromByteOffset: resumeFromByteOffset
        )
    }

    public func fetchThumbnail(item: CameraMediaItem) async throws -> Data {
        guard let backend else { throw PTPIPError.notConnected }
        return try await backend.fetchThumbnail(item: item)
    }

    public func fetchScreennail(item: CameraMediaItem) async throws -> Data {
        guard let backend else { throw PTPIPError.notConnected }
        return try await backend.fetchScreennail(item: item)
    }

    public func fetchProperties() async throws -> [UInt16: SonyDeviceProperty] {
        guard let backend else { throw PTPIPError.notConnected }
        return try await backend.fetchProperties()
    }

    public func videoPreviewStreamURL(item: CameraMediaItem) async -> URL? {
        guard let backend else { return nil }
        return await backend.videoPreviewStreamURL(item: item)
    }

    public func setProperty(code: UInt16, dataType: UInt16, value: Int64) async throws {
        guard let backend else { throw PTPIPError.notConnected }
        try await backend.setProperty(code: code, dataType: dataType, value: value)
    }

    public nonisolated func openLiveViewStream() async throws -> SonyLiveViewStream {
        guard let backend = await currentBackend() else { throw PTPIPError.notConnected }
        return try await backend.openLiveViewStream()
    }

    public func triggerSingleShutter() async throws {
        guard let backend else { throw PTPIPError.notConnected }
        try await backend.triggerSingleShutter()
    }

    public func beginContinuousShutter() async throws {
        guard let backend else { throw PTPIPError.notConnected }
        try await backend.beginContinuousShutter()
    }

    public func endContinuousShutter() async throws {
        guard let backend else { throw PTPIPError.notConnected }
        try await backend.endContinuousShutter()
    }

    public func triggerAutofocus() async throws -> AutofocusResult {
        guard let backend else { throw PTPIPError.notConnected }
        return try await backend.triggerAutofocus()
    }

    public func touchFocus(normalizedX: Double, normalizedY: Double) async throws -> AutofocusResult {
        guard let backend else { throw PTPIPError.notConnected }
        return try await backend.touchFocus(normalizedX: normalizedX, normalizedY: normalizedY)
    }

    public func adjustManualFocus(steps: Int16) async throws {
        guard let backend else { throw PTPIPError.notConnected }
        try await backend.adjustManualFocus(steps: steps)
    }

    public func setAutofocusHold(_ active: Bool) async throws {
        guard let backend else { throw PTPIPError.notConnected }
        try await backend.setAutofocusHold(active)
    }

    public func cancelTouchTracking() async throws {
        guard let backend else { throw PTPIPError.notConnected }
        try await backend.cancelTouchTracking()
    }

    public func toggleMovieRecording() async throws {
        guard let backend else { throw PTPIPError.notConnected }
        try await backend.toggleMovieRecording()
    }

    public func isSessionAlive() async -> Bool {
        guard let backend else { return false }
        return await backend.isSessionAlive()
    }

    public func disconnect() async {
        if let backend {
            await backend.disconnect()
        }
        self.backend = nil
    }

    private func currentBackend() -> (any SonyCameraClient)? {
        backend
    }
}

/// No-op tunnel provider for direct plaintext PTP/IP cameras (TCP 15740 without SSH).
private struct DirectPTPIPTunnelProvider: SSHTunnelProviding {
    let remotePort: UInt16

    func openForwardChannel(config: CameraConnectionConfig) async throws -> UInt16 {
        remotePort
    }

    func openAdditionalForward(remoteHost: String, remotePort: UInt16) async throws -> UInt16 {
        remotePort
    }

    func close() async {}
}

/// Redirects loopback dials (`127.0.0.1`) to the camera's real IP for direct plaintext PTP/IP mode.
private struct DirectHostDialer: ByteStreamDialer {
    let remoteHost: String
    let base: any ByteStreamDialer

    func dial(host: String, port: UInt16) async throws -> any ByteStreamTransport {
        let targetHost = (host == "127.0.0.1" || host == "localhost") ? remoteHost : host
        return try await base.dial(host: targetHost, port: port)
    }
}
