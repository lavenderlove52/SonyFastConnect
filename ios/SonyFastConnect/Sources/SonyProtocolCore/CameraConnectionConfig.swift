import Foundation

/// Connection parameters verified on Sony A7M5 (ILCE-7M5, firmware 2.00).
public struct CameraConnectionConfig: Sendable, Equatable {
    public var host: String
    public var sshPort: UInt16
    public var sshUser: String
    public var sshPassword: String
    public var sshHostFingerprintSHA256: String
    /// Must remain "localhost" on A7M5; "127.0.0.1" is rejected by the camera's SSH server.
    public var ptpForwardHost: String
    public var ptpForwardPort: UInt16

    public init(
        host: String,
        sshPort: UInt16 = 22,
        sshUser: String,
        sshPassword: String,
        sshHostFingerprintSHA256: String,
        ptpForwardHost: String = "localhost",
        ptpForwardPort: UInt16 = 15740
    ) {
        self.host = host
        self.sshPort = sshPort
        self.sshUser = sshUser
        self.sshPassword = sshPassword
        self.sshHostFingerprintSHA256 = sshHostFingerprintSHA256
        self.ptpForwardHost = ptpForwardHost
        self.ptpForwardPort = ptpForwardPort
    }
}

/// Which camera-side function the connection is serving.
/// `Send to Smartphone` (发送到智能手机) exposes browse/download only, while
/// remote-shoot mode (遥控拍摄 / 使用智能手机控制) additionally allows control and LiveView.
public enum CameraAccessMode: String, Sendable, Equatable {
    case remoteControl
    case transferOnly
    case unknown

    public var localizedLabel: String {
        switch self {
        case .remoteControl: return "遥控模式"
        case .transferOnly:  return "传输模式（仅浏览与下载）"
        case .unknown:       return "模式未知"
        }
    }
}

public struct CameraDeviceSummary: Sendable, Equatable {
    public let manufacturer: String
    public let model: String
    public let firmwareVersion: String
    public let sonyProtocolVersion: UInt16?
    public let accessMode: CameraAccessMode

    public init(
        manufacturer: String,
        model: String,
        firmwareVersion: String,
        sonyProtocolVersion: UInt16? = nil,
        accessMode: CameraAccessMode = .unknown
    ) {
        self.manufacturer = manufacturer
        self.model = model
        self.firmwareVersion = firmwareVersion
        self.sonyProtocolVersion = sonyProtocolVersion
        self.accessMode = accessMode
    }
}

public struct CameraMediaItem: Sendable, Identifiable, Equatable {
    public let id: UInt32
    public let slot: UInt32
    public let fileID: UInt16
    public let cameraPath: String
    public let sizeBytes: UInt64
    public let createdAt: Date?

    public init(
        id: UInt32,
        slot: UInt32,
        fileID: UInt16,
        cameraPath: String,
        sizeBytes: UInt64,
        createdAt: Date?
    ) {
        self.id = id
        self.slot = slot
        self.fileID = fileID
        self.cameraPath = cameraPath
        self.sizeBytes = sizeBytes
        self.createdAt = createdAt
    }

    public static func isVideoPath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "mp4" || ext == "mov" || ext == "m4v" || ext == "mts" || ext == "m2ts" || ext == "avi"
    }

    public var isVideoMedia: Bool {
        Self.isVideoPath(cameraPath)
    }
}

/// Abstraction for the mandatory SSH direct-tcpip tunnel on A7M5.
public protocol SSHTunnelProviding: Sendable {
    func openForwardChannel(config: CameraConnectionConfig) async throws -> UInt16
    /// Opens an additional local loopback listener forwarded over the existing SSH session
    /// (for example, `localhost:60152` for A7M5 LiveView HTTP streaming).
    func openAdditionalForward(remoteHost: String, remotePort: UInt16) async throws -> UInt16
    func close() async
}

public extension SSHTunnelProviding {
    func openAdditionalForward(remoteHost: String, remotePort: UInt16) async throws -> UInt16 {
        remotePort
    }
}

/// Result of camera autofocus indication (Sony prop 0xD213).
public enum AutofocusResult: Sendable, Equatable {
    case focused
    case failed
    case tracking
    case unknown(Int64)

    public var isFocused: Bool {
        self == .focused || self == .tracking
    }

    public var localizedLabel: String {
        switch self {
        case .focused:      return "已合焦 (AF 确认)"
        case .tracking:     return "已锁定跟踪"
        case .failed:       return "未合焦 / 对焦失败"
        case .unknown:      return "对焦状态未知"
        }
    }
}

/// High-level protocol contract for Step 2/3 iOS camera control & transfer.
public protocol SonyCameraClient: Sendable {
    func connect(config: CameraConnectionConfig) async throws -> CameraDeviceSummary
    func listContents(slot: UInt32?) async throws -> [CameraMediaItem]
    func downloadJPEG(item: CameraMediaItem, destinationURL: URL) async throws -> String
    func downloadOriginal(item: CameraMediaItem, destinationURL: URL) async throws -> String
    /// Resumable download. Backends without offset reads may ignore `resumeFromByteOffset`
    /// and fall back to a full transfer.
    func downloadOriginal(item: CameraMediaItem, destinationURL: URL, resumeFromByteOffset: UInt64) async throws -> String
    func fetchThumbnail(item: CameraMediaItem) async throws -> Data
    func fetchScreennail(item: CameraMediaItem) async throws -> Data
    /// Optional direct HTTP streaming URL (preferring low-res/proxy video stream) for in-place video preview.
    /// Returns `nil` for PTP/IP backends that require downloading to a local file before playback.
    func videoPreviewStreamURL(item: CameraMediaItem) async -> URL?
    func fetchProperties() async throws -> [UInt16: SonyDeviceProperty]
    func setProperty(code: UInt16, dataType: UInt16, value: Int64) async throws
    func openLiveViewStream() async throws -> SonyLiveViewStream
    func triggerSingleShutter() async throws
    /// Holds S1+S2 pressed for continuous burst shooting (when camera drive mode is Hi+/Hi/Mid/Lo).
    func beginContinuousShutter() async throws
    /// Releases S2 then S1 to stop continuous burst shooting.
    func endContinuousShutter() async throws
    func triggerAutofocus() async throws -> AutofocusResult
    /// Holds or releases S1 half-press (`0xD2C1`) so Real-time Eye AF / Subject Tracking stays live while composing.
    func setAutofocusHold(_ active: Bool) async throws
    func touchFocus(normalizedX: Double, normalizedY: Double) async throws -> AutofocusResult
    /// Cancels active Remote Touch Tracking (`0xD2E5`).
    func cancelTouchTracking() async throws
    func adjustManualFocus(steps: Int16) async throws
    func toggleMovieRecording() async throws
    /// Cheap local check (no network I/O) of whether the PTP/IP session is still believed alive.
    func isSessionAlive() async -> Bool
    func disconnect() async
}

public extension SonyCameraClient {
    func listContents() async throws -> [CameraMediaItem] {
        try await listContents(slot: nil)
    }

    func downloadOriginal(item: CameraMediaItem, destinationURL: URL, resumeFromByteOffset: UInt64) async throws -> String {
        try await downloadOriginal(item: item, destinationURL: destinationURL)
    }

    func setAutofocusHold(_ active: Bool) async throws {}
    func cancelTouchTracking() async throws {}
    func beginContinuousShutter() async throws { try await triggerSingleShutter() }
    func endContinuousShutter() async throws {}
    func videoPreviewStreamURL(item: CameraMediaItem) async -> URL? { nil }
}
