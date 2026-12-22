import Foundation
#if canImport(Network)
import Network
#endif

/// Minimal async byte-stream transport abstraction for PTP/IP command & event channels.
public protocol ByteStreamTransport: Sendable {
    func send(_ data: Data) async throws
    func receiveExactly(_ byteCount: Int) async throws -> Data
    func receiveSome(maxBytes: Int) async throws -> Data
    /// - Parameters:
    ///   - idleTimeout: if non-nil, a single read that makes no progress for this long closes the transport
    ///     (detects half-open TCP when the camera powers off or leaves Wi-Fi range).
    ///   - cancelOnTaskCancel: if true, cancelling the awaiting Swift Task closes the whole transport.
    ///     MUST be false for the shared PTP command channel, otherwise a cancelled UI task (e.g. a
    ///     scrolled-off thumbnail cell) would kill the entire camera session mid-packet.
    func configure(idleTimeout: TimeInterval?, cancelOnTaskCancel: Bool)
    func close() async
}

public extension ByteStreamTransport {
    func receiveSome(maxBytes: Int) async throws -> Data {
        try await receiveExactly(min(maxBytes, 1))
    }
    func configure(idleTimeout: TimeInterval?, cancelOnTaskCancel: Bool) {}
}

/// Factory that dials a TCP endpoint (for example, a local SSH-forwarded port on 127.0.0.1).
public protocol ByteStreamDialer: Sendable {
    func dial(host: String, port: UInt16) async throws -> any ByteStreamTransport
}

/// Pass-through tunnel provider for an already-established local port forward
/// (e.g., `ssh -L 15740:localhost:15740` during macOS development or integration tests).
public struct LocalForwardTunnelProvider: SSHTunnelProviding {
    public let localPort: UInt16

    public init(localPort: UInt16 = 15740) {
        self.localPort = localPort
    }

    public func openForwardChannel(config: CameraConnectionConfig) async throws -> UInt16 {
        localPort
    }

    public func close() async {}
}

#if canImport(Network)
private final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func runOnce(_ body: () -> Void) {
        lock.lock()
        let shouldRun = !fired
        fired = true
        lock.unlock()
        if shouldRun { body() }
    }
}

/// Native Apple Network.framework TCP dialer (works on both iOS 17+ and macOS 14+).
/// Properly cancels the underlying NWConnection when its parent Swift Task is cancelled.
public struct NWByteStreamDialer: ByteStreamDialer {
    public init() {}

    public func dial(host: String, port: UInt16) async throws -> any ByteStreamTransport {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw PTPIPError.malformedPayload("Invalid TCP port: \(port)")
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.serviceClass = .interactiveVideo
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        let queue = DispatchQueue(label: "com.sonyfastconnect.ptpip.nw.\(port)")
        let gate = OneShotGate()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.stateUpdateHandler = nil
                        gate.runOnce { continuation.resume() }
                    case .failed(let error):
                        connection.stateUpdateHandler = nil
                        gate.runOnce { continuation.resume(throwing: error) }
                    case .waiting(let error):
                        // Loopback forward port not accepting: fail fast instead of hanging forever.
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        gate.runOnce { continuation.resume(throwing: error) }
                    case .cancelled:
                        connection.stateUpdateHandler = nil
                        gate.runOnce { continuation.resume(throwing: CancellationError()) }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }

        return NWByteStreamTransport(connection: connection)
    }
}

final class NWByteStreamTransport: ByteStreamTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var idleTimeout: TimeInterval?
    private var cancelOnTaskCancel: Bool = true

    init(connection: NWConnection) {
        self.connection = connection
    }

    func configure(idleTimeout: TimeInterval?, cancelOnTaskCancel: Bool) {
        lock.lock()
        self.idleTimeout = idleTimeout
        self.cancelOnTaskCancel = cancelOnTaskCancel
        lock.unlock()
    }

    private func currentConfig() -> (TimeInterval?, Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (idleTimeout, cancelOnTaskCancel)
    }

    func send(_ data: Data) async throws {
        let (_, cancelOnCancel) = currentConfig()
        if cancelOnCancel { try Task.checkCancellation() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
            }
        } onCancel: {
            if cancelOnCancel { connection.cancel() }
        }
    }

    /// Accumulates partial TCP reads until exactly `byteCount` bytes have been received.
    /// Deliberately NOT cancellable mid-packet when `cancelOnTaskCancel == false`, so an in-flight
    /// PTP transaction always drains its response and the command stream never desynchronizes.
    func receiveExactly(_ byteCount: Int) async throws -> Data {
        guard byteCount > 0 else { return Data() }
        var accumulated = Data(capacity: byteCount)
        while accumulated.count < byteCount {
            let remaining = byteCount - accumulated.count
            let chunk = try await receiveSome(maxBytes: remaining)
            guard !chunk.isEmpty else {
                throw PTPIPError.transportClosed
            }
            accumulated.append(chunk)
        }
        return accumulated
    }

    /// Receives between 1 and `maxBytes` bytes in a single NWConnection read.
    func receiveSome(maxBytes: Int) async throws -> Data {
        guard maxBytes > 0 else { return Data() }
        let (idle, cancelOnCancel) = currentConfig()
        if cancelOnCancel { try Task.checkCancellation() }

        // Per-read inactivity watchdog: closes the connection if no bytes arrive in time.
        var watchdog: Task<Void, Never>?
        if let idle {
            watchdog = Task { [connection] in
                try? await Task.sleep(nanoseconds: UInt64(idle * 1_000_000_000))
                if !Task.isCancelled {
                    print("[SonyFastConnect][Transport] idle \(idle)s without data, closing connection")
                    connection.cancel()
                }
            }
        }
        defer { watchdog?.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: maxBytes) { data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(throwing: PTPIPError.transportClosed)
                    } else {
                        continuation.resume(throwing: PTPIPError.transportClosed)
                    }
                }
            }
        } onCancel: {
            if cancelOnCancel { connection.cancel() }
        }
    }

    func close() async {
        connection.cancel()
    }
}
#endif
