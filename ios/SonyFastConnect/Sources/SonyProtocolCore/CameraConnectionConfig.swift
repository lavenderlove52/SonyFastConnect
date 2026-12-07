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

public struct CameraDeviceSummary: Sendable, Equatable {
    public let manufacturer: String
    public let model: String
    public let firmwareVersion: String
    public let sonyProtocolVersion: UInt16?

    public init(
        manufacturer: String,
        model: String,
        firmwareVersion: String,
        sonyProtocolVersion: UInt16? = nil
    ) {
        self.manufacturer = manufacturer
        self.model = model
        self.firmwareVersion = firmwareVersion
        self.sonyProtocolVersion = sonyProtocolVersion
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
}

/// Abstraction for the mandatory SSH direct-tcpip tunnel on A7M5.
public protocol SSHTunnelProviding: Sendable {
    func openForwardChannel(config: CameraConnectionConfig) async throws -> UInt16
    func close() async
}

/// High-level protocol contract for Step 2 iOS verification.
public protocol SonyCameraClient: Sendable {
    func connect(config: CameraConnectionConfig) async throws -> CameraDeviceSummary
    func listContents() async throws -> [CameraMediaItem]
    func downloadJPEG(item: CameraMediaItem, destinationURL: URL) async throws -> String
    func triggerSingleShutter() async throws
    func disconnect() async
}
