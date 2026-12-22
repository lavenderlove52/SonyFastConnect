import Foundation
import Darwin
import CSSH2

public enum LibSSH2TunnelError: Error, LocalizedError, Sendable {
    case tcpConnectFailed(String)
    case sessionInitFailed
    case handshakeFailed(Int32, String)
    case hostKeyMismatch(expected: String, actual: String)
    case authenticationFailed(String)
    case localBindFailed(String)

    public var errorDescription: String? {
        switch self {
        case .tcpConnectFailed(let msg):
            return "TCP connect failed: \(msg)"
        case .sessionInitFailed:
            return "Failed to initialize libssh2 session."
        case .handshakeFailed(let code, let msg):
            return "SSH handshake failed (\(code)): \(msg)"
        case .hostKeyMismatch(let expected, let actual):
            return "SSH host key mismatch. Expected \(expected), got \(actual)."
        case .authenticationFailed(let msg):
            return "SSH authentication failed: \(msg)"
        case .localBindFailed(let msg):
            return "Failed to bind local forward port: \(msg)"
        }
    }
}

private final class KeyboardInteractiveContext {
    let password: String
    init(password: String) {
        self.password = password
    }
}

private let keyboardInteractiveCallback: @convention(c) (
    UnsafePointer<CChar>?,
    Int32,
    UnsafePointer<CChar>?,
    Int32,
    Int32,
    UnsafePointer<LIBSSH2_USERAUTH_KBDINT_PROMPT>?,
    UnsafeMutablePointer<LIBSSH2_USERAUTH_KBDINT_RESPONSE>?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Void = { _, _, _, _, numPrompts, _, responses, abstract in
    guard numPrompts > 0, let responses, let abstractPtr = abstract?.pointee else {
        return
    }
    let ctx = Unmanaged<KeyboardInteractiveContext>.fromOpaque(abstractPtr).takeUnretainedValue()
    let pwBytes = Array(ctx.password.utf8)
    for i in 0..<Int(numPrompts) {
        // libssh2 frees responses[i].text using C free(), so allocate via Darwin.malloc.
        guard let raw = Darwin.malloc(pwBytes.count + 1) else {
            responses[i].text = nil
            responses[i].length = 0
            continue
        }
        let buf = raw.assumingMemoryBound(to: CChar.self)
        pwBytes.withUnsafeBytes { src in
            if let base = src.baseAddress, !pwBytes.isEmpty {
                Darwin.memcpy(buf, base, pwBytes.count)
            }
        }
        buf[pwBytes.count] = 0
        responses[i].text = buf
        responses[i].length = UInt32(pwBytes.count)
    }
}

/// Built-in iOS/macOS SSH direct-tcpip tunnel backed by `libssh2` (`CSSH2`).
/// Natively supports Sony A7M5 (firmware 2.00) requirements:
/// - `aes128-ctr` + `hmac-sha2-256`
/// - `keyboard-interactive` authentication
/// - `direct-tcpip` forwarding to `localhost:15740`
public actor LibSSH2TunnelProvider: SSHTunnelProviding {
    private static let globalInit: Void = {
        _ = libssh2_init(0)
    }()

    private var worker: TunnelWorker?

    public init() {
        _ = Self.globalInit
    }

    public func openForwardChannel(config: CameraConnectionConfig) async throws -> UInt16 {
        await close()

        let cleanHost = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = config.sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = config.sshPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFingerprint = config.sshHostFingerprintSHA256.trimmingCharacters(in: .whitespacesAndNewlines)

        let cancelToken = TunnelConnectCancelToken()
        let newWorker: TunnelWorker = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Run blocking TCP + libssh2 handshake on a dedicated GCD thread (never starving Swift's cooperative pool!)
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let w = try TunnelWorker(
                            host: cleanHost,
                            sshPort: config.sshPort,
                            user: cleanUser,
                            password: cleanPassword,
                            expectedFingerprint: cleanFingerprint,
                            forwardHost: config.ptpForwardHost,
                            forwardPort: config.ptpForwardPort,
                            cancelToken: cancelToken
                        )
                        continuation.resume(returning: w)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelToken.cancel()
        }

        if Task.isCancelled {
            await newWorker.stopAndWait()
            throw CancellationError()
        }
        self.worker = newWorker
        return newWorker.localPort
    }

    public func openAdditionalForward(remoteHost: String, remotePort: UInt16) async throws -> UInt16 {
        guard let w = worker else {
            throw LibSSH2TunnelError.sessionInitFailed
        }
        return try w.addForwardListener(remoteHost: remoteHost, remotePort: remotePort)
    }

    public func close() async {
        if let w = worker {
            worker = nil
            await w.stopAndWait()
        }
    }
}

/// Allows `Task.cancel()` to immediately unblock a synchronous `connect()` / `libssh2_session_handshake()` by shutting down its socket.
private final class TunnelConnectCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var activeFD: Int32 = -1

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func registerSocket(_ fd: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        activeFD = fd
        return true
    }

    func clearSocket() {
        lock.lock()
        activeFD = -1
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let fd = activeFD
        lock.unlock()
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
    }
}

private final class TunnelWorker: @unchecked Sendable {
    let localPort: UInt16

    private let sshSocket: Int32
    private let session: OpaquePointer
    private let kbdContext: KeyboardInteractiveContext
    private let stateLock = NSLock()
    private var shouldStop = false
    private var loopFinished = false
    private var stopContinuations: [CheckedContinuation<Void, Never>] = []
    private var listeners: [ForwardListener] = []
    private let queue = DispatchQueue(label: "com.sonyfastconnect.libssh2.tunnel", qos: .userInitiated)

    private struct ForwardListener {
        let listenFD: Int32
        let localPort: UInt16
        let remoteHost: String
        let remotePort: UInt16
    }

    private final class ActivePipe {
        let localFD: Int32
        let channel: OpaquePointer
        var pendingToSSH = Data()
        var toSSHOffset = 0
        var pendingToLocal = Data()
        var toLocalOffset = 0

        static let maxPendingBytes = 4 * 1024 * 1024
        static let readResumeThreshold = 2 * 1024 * 1024

        init(localFD: Int32, channel: OpaquePointer) {
            self.localFD = localFD
            self.channel = channel
        }

        var hasPendingToSSH: Bool { toSSHOffset < pendingToSSH.count }
        var hasPendingToLocal: Bool { toLocalOffset < pendingToLocal.count }
        var pendingToSSHCount: Int { pendingToSSH.count - toSSHOffset }
        var pendingToLocalCount: Int { pendingToLocal.count - toLocalOffset }

        func compactIfNeeded() {
            if toSSHOffset > 0 && (toSSHOffset == pendingToSSH.count || toSSHOffset >= 65_536) {
                if toSSHOffset == pendingToSSH.count {
                    pendingToSSH.removeAll(keepingCapacity: true)
                } else {
                    pendingToSSH.removeFirst(toSSHOffset)
                }
                toSSHOffset = 0
            }
            if toLocalOffset > 0 && (toLocalOffset == pendingToLocal.count || toLocalOffset >= 65_536) {
                if toLocalOffset == pendingToLocal.count {
                    pendingToLocal.removeAll(keepingCapacity: true)
                } else {
                    pendingToLocal.removeFirst(toLocalOffset)
                }
                toLocalOffset = 0
            }
        }
    }

    init(
        host: String,
        sshPort: UInt16,
        user: String,
        password: String,
        expectedFingerprint: String,
        forwardHost: String,
        forwardPort: UInt16,
        cancelToken: TunnelConnectCancelToken? = nil
    ) throws {
        self.kbdContext = KeyboardInteractiveContext(password: password)

        if cancelToken?.isCancelled == true { throw CancellationError() }
        print("[SonyFastConnect][SSH2] Connecting TCP to \(host):\(sshPort)...")
        let sock = try Self.connectTCP(host: host, port: sshPort, timeoutSeconds: 6, cancelToken: cancelToken)
        if let cancelToken, !cancelToken.registerSocket(sock) {
            Darwin.close(sock)
            throw CancellationError()
        }
        defer { cancelToken?.clearSocket() }

        let abstractPtr = Unmanaged.passUnretained(kbdContext).toOpaque()
        guard let sess = libssh2_session_init_ex(nil, nil, nil, abstractPtr) else {
            Darwin.close(sock)
            throw LibSSH2TunnelError.sessionInitFailed
        }

        libssh2_session_set_timeout(sess, 8_000)
        libssh2_session_set_blocking(sess, 1)

        print("[SonyFastConnect][SSH2] Performing SSH handshake...")
        let hs = libssh2_session_handshake(sess, sock)
        if hs != 0 {
            let errMsg = Self.lastErrorMessage(session: sess)
            libssh2_session_free(sess)
            Darwin.close(sock)
            if cancelToken?.isCancelled == true { throw CancellationError() }
            throw LibSSH2TunnelError.handshakeFailed(hs, errMsg)
        }

        // Verify SHA-256 host key fingerprint if provided (fail-closed)
        if !expectedFingerprint.isEmpty {
            guard let hashPtr = libssh2_hostkey_hash(sess, LIBSSH2_HOSTKEY_HASH_SHA256) else {
                libssh2_session_disconnect_ex(sess, SSH_DISCONNECT_HOST_KEY_NOT_VERIFIABLE, "Host key hash unavailable", "")
                libssh2_session_free(sess)
                Darwin.close(sock)
                throw LibSSH2TunnelError.hostKeyMismatch(expected: expectedFingerprint, actual: "<unavailable>")
            }
            let hashData = Data(bytes: hashPtr, count: 32)
            let b64 = hashData.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
            let actual = "SHA256:\(b64)"
            let normalizedExpected = expectedFingerprint.trimmingCharacters(in: CharacterSet(charactersIn: "="))
            if actual != normalizedExpected {
                libssh2_session_disconnect_ex(sess, SSH_DISCONNECT_HOST_KEY_NOT_VERIFIABLE, "Host key mismatch", "")
                libssh2_session_free(sess)
                Darwin.close(sock)
                throw LibSSH2TunnelError.hostKeyMismatch(expected: expectedFingerprint, actual: actual)
            }
        }

        // Authenticate: A7M5 uses keyboard-interactive; fall back to password if needed
        print("[SonyFastConnect][SSH2] Authenticating user '\(user)' via keyboard-interactive...")
        var authRC = user.withCString { userPtr in
            libssh2_userauth_keyboard_interactive_ex(
                sess,
                userPtr,
                UInt32(user.utf8.count),
                keyboardInteractiveCallback
            )
        }

        if authRC != 0 {
            print("[SonyFastConnect][SSH2] keyboard-interactive returned \(authRC), trying password...")
            authRC = user.withCString { userPtr in
                password.withCString { passPtr in
                    libssh2_userauth_password_ex(
                        sess,
                        userPtr,
                        UInt32(user.utf8.count),
                        passPtr,
                        UInt32(password.utf8.count),
                        nil
                    )
                }
            }
        }

        if authRC != 0 {
            let errMsg = Self.lastErrorMessage(session: sess)
            libssh2_session_disconnect_ex(sess, SSH_DISCONNECT_AUTH_CANCELLED_BY_USER, "Auth failed", "")
            libssh2_session_free(sess)
            Darwin.close(sock)
            throw LibSSH2TunnelError.authenticationFailed("\(errMsg) (rc=\(authRC))")
        }

        print("[SonyFastConnect][SSH2] SSH authentication succeeded!")
        libssh2_keepalive_config(sess, 1, 15)

        // Bind local 127.0.0.1 ephemeral port for PTP/IP (clean up session/socket on failure)
        let lfd: Int32
        let boundPort: UInt16
        do {
            (lfd, boundPort) = try Self.bindLocalListener()
        } catch {
            libssh2_session_disconnect_ex(sess, SSH_DISCONNECT_BY_APPLICATION, "Bind failed", "")
            libssh2_session_free(sess)
            Darwin.close(sock)
            throw error
        }
        print("[SonyFastConnect][SSH2] Local forward listener ready on 127.0.0.1:\(boundPort) -> \(forwardHost):\(forwardPort)")

        self.sshSocket = sock
        self.localPort = boundPort
        self.session = sess
        self.listeners = [
            ForwardListener(listenFD: lfd, localPort: boundPort, remoteHost: forwardHost, remotePort: forwardPort)
        ]

        startLoop()
    }

    func addForwardListener(remoteHost: String, remotePort: UInt16) throws -> UInt16 {
        stateLock.lock()
        if shouldStop {
            stateLock.unlock()
            throw LibSSH2TunnelError.sessionInitFailed
        }
        if let existing = listeners.first(where: { $0.remoteHost == remoteHost && $0.remotePort == remotePort }) {
            stateLock.unlock()
            return existing.localPort
        }
        stateLock.unlock()

        let (lfd, boundPort) = try Self.bindLocalListener()
        let entry = ForwardListener(listenFD: lfd, localPort: boundPort, remoteHost: remoteHost, remotePort: remotePort)
        stateLock.lock()
        if shouldStop {
            stateLock.unlock()
            Darwin.close(lfd)
            throw LibSSH2TunnelError.sessionInitFailed
        }
        if let existing = listeners.first(where: { $0.remoteHost == remoteHost && $0.remotePort == remotePort }) {
            stateLock.unlock()
            Darwin.close(lfd)
            return existing.localPort
        }
        listeners.append(entry)
        stateLock.unlock()
        print("[SonyFastConnect][SSH2] Added forward listener 127.0.0.1:\(boundPort) -> \(remoteHost):\(remotePort)")
        return boundPort
    }

    func stopAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stateLock.lock()
            shouldStop = true
            if loopFinished {
                stateLock.unlock()
                continuation.resume()
            } else {
                stopContinuations.append(continuation)
                stateLock.unlock()
            }
        }
    }

    private func requestStop() {
        stateLock.lock()
        shouldStop = true
        stateLock.unlock()
    }

    private func isStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return shouldStop
    }

    private func snapshotListeners() -> [ForwardListener] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return listeners
    }

    private func startLoop() {
        queue.async { [self] in
            var pipes: [ActivePipe] = []
            var readBuf = [UInt8](repeating: 0, count: 65_536)
            var lastKeepalive = Date()

            libssh2_session_set_blocking(session, 0)

            while !isStopped() {
                var didWork = false

                // 0. Periodic SSH keepalive (every 10s)
                let now = Date()
                if now.timeIntervalSince(lastKeepalive) >= 10 {
                    var secondsToNext: Int32 = 0
                    let krc = libssh2_keepalive_send(session, &secondsToNext)
                    if krc < 0 && krc != Int32(LIBSSH2_ERROR_EAGAIN) {
                        print("[SonyFastConnect][SSH2] keepalive failed (\(krc)), tearing down dead tunnel")
                        requestStop()
                        break
                    }
                    lastKeepalive = now
                }

                // 1. Accept any new local TCP connections on all configured forward listeners
                for listener in snapshotListeners() {
                    var clientAddr = sockaddr_in()
                    var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            Darwin.accept(listener.listenFD, saPtr, &addrLen)
                        }
                    }
                    if clientFD >= 0 {
                        didWork = true
                        var one: Int32 = 1
                        var bufSize: Int32 = 1024 * 1024
                        setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                        setsockopt(clientFD, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
                        setsockopt(clientFD, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
                        let flags = fcntl(clientFD, F_GETFL, 0)
                        _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)

                        // Open SSH direct-tcpip channel (briefly blocking, bounded to 2s so it can't freeze other pipes)
                        libssh2_session_set_timeout(session, 2_000)
                        libssh2_session_set_blocking(session, 1)
                        let chan: OpaquePointer? = listener.remoteHost.withCString { hostPtr in
                            "127.0.0.1".withCString { srcPtr in
                                libssh2_channel_direct_tcpip_ex(
                                    session,
                                    hostPtr,
                                    Int32(listener.remotePort),
                                    srcPtr,
                                    Int32(listener.localPort)
                                )
                            }
                        }
                        libssh2_session_set_blocking(session, 0)
                        libssh2_session_set_timeout(session, 10_000)

                        if let chan {
                            print("[SonyFastConnect][SSH2] Opened direct-tcpip channel to \(listener.remoteHost):\(listener.remotePort)")
                            pipes.append(ActivePipe(localFD: clientFD, channel: chan))
                        } else {
                            print("[SonyFastConnect][SSH2] direct-tcpip failed: \(Self.lastErrorMessage(session: session))")
                            Darwin.close(clientFD)
                        }
                    }
                }

                // 2. Non-blocking bidirectional pump across all active pipes (zero usleep, zero head-of-line blocking)
                var closedIndices: [Int] = []
                for idx in pipes.indices {
                    let pipe = pipes[idx]
                    var closed = false

                    // 2a. Read from local socket into pendingToSSH when under backpressure threshold
                    if pipe.pendingToSSHCount < ActivePipe.readResumeThreshold {
                        let nLocal = readBuf.withUnsafeMutableBytes { raw in
                            Darwin.recv(pipe.localFD, raw.baseAddress, raw.count, 0)
                        }
                        if nLocal > 0 {
                            didWork = true
                            pipe.pendingToSSH.append(contentsOf: readBuf.prefix(nLocal))
                        } else if nLocal == 0 {
                            if !pipe.hasPendingToSSH { closed = true }
                        } else if errno != EAGAIN && errno != EWOULDBLOCK {
                            closed = true
                        }
                    }

                    // 2b. Flush pendingToSSH -> SSH channel (non-blocking)
                    if !closed && pipe.hasPendingToSSH {
                        let remaining = pipe.pendingToSSHCount
                        let rc = pipe.pendingToSSH.withUnsafeBytes { raw in
                            let ptr = raw.baseAddress!.advanced(by: pipe.toSSHOffset).assumingMemoryBound(to: CChar.self)
                            return libssh2_channel_write_ex(pipe.channel, 0, ptr, remaining)
                        }
                        if rc > 0 {
                            didWork = true
                            pipe.toSSHOffset += Int(rc)
                        } else if rc != Int(LIBSSH2_ERROR_EAGAIN) {
                            closed = true
                        } else if pipe.pendingToSSHCount > ActivePipe.maxPendingBytes {
                            print("[SonyFastConnect][SSH2] Closing overflowing pipe (toSSH > 4MB)")
                            closed = true
                        }
                    }

                    // 2c. Read from SSH channel into pendingToLocal when under backpressure threshold
                    if !closed && pipe.pendingToLocalCount < ActivePipe.readResumeThreshold {
                        let nSSH = readBuf.withUnsafeMutableBytes { raw in
                            let ptr = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                            return libssh2_channel_read_ex(pipe.channel, 0, ptr, raw.count)
                        }
                        if nSSH > 0 {
                            didWork = true
                            pipe.pendingToLocal.append(contentsOf: readBuf.prefix(Int(nSSH)))
                        } else if nSSH < 0 && nSSH != Int(LIBSSH2_ERROR_EAGAIN) {
                            closed = true
                        } else if nSSH == 0 && libssh2_channel_eof(pipe.channel) != 0 {
                            if !pipe.hasPendingToLocal { closed = true }
                        }
                    }

                    // 2d. Flush pendingToLocal -> local socket (non-blocking)
                    if !closed && pipe.hasPendingToLocal {
                        let remaining = pipe.pendingToLocalCount
                        let rc = pipe.pendingToLocal.withUnsafeBytes { raw in
                            Darwin.send(pipe.localFD, raw.baseAddress!.advanced(by: pipe.toLocalOffset), remaining, 0)
                        }
                        if rc > 0 {
                            didWork = true
                            pipe.toLocalOffset += rc
                        } else if rc < 0 && errno != EAGAIN && errno != EWOULDBLOCK {
                            closed = true
                        } else if pipe.pendingToLocalCount > ActivePipe.maxPendingBytes {
                            print("[SonyFastConnect][SSH2] Closing overflowing pipe (toLocal > 4MB)")
                            closed = true
                        }
                    }

                    pipe.compactIfNeeded()

                    if closed {
                        closedIndices.append(idx)
                    }
                }

                for idx in closedIndices.reversed() {
                    let pipe = pipes.remove(at: idx)
                    libssh2_channel_free(pipe.channel)
                    Darwin.close(pipe.localFD)
                }

                if !didWork {
                    // Event-driven poll across sshSocket, all listeners, and active local sockets (including POLLOUT when flushing)
                    var pollFDs: [pollfd] = []
                    let currentListeners = snapshotListeners()
                    pollFDs.reserveCapacity(1 + currentListeners.count + pipes.count)
                    var sshEvents: Int16 = Int16(POLLIN)
                    if pipes.contains(where: { $0.hasPendingToSSH }) {
                        sshEvents |= Int16(POLLOUT)
                    }
                    pollFDs.append(pollfd(fd: sshSocket, events: sshEvents, revents: 0))
                    for l in currentListeners {
                        pollFDs.append(pollfd(fd: l.listenFD, events: Int16(POLLIN), revents: 0))
                    }
                    for p in pipes {
                        var ev: Int16 = 0
                        if p.pendingToSSHCount < ActivePipe.readResumeThreshold {
                            ev |= Int16(POLLIN)
                        }
                        if p.hasPendingToLocal {
                            ev |= Int16(POLLOUT)
                        }
                        if ev != 0 {
                            pollFDs.append(pollfd(fd: p.localFD, events: ev, revents: 0))
                        }
                    }
                    _ = pollFDs.withUnsafeMutableBufferPointer { buf in
                        Darwin.poll(buf.baseAddress, nfds_t(buf.count), 250)
                    }
                    // Dead SSH socket (RST / hangup / error): stop the tunnel so every local pipe closes promptly.
                    let sshRevents = Int32(pollFDs[0].revents)
                    if sshRevents & (POLLERR | POLLHUP | POLLNVAL) != 0 {
                        print("[SonyFastConnect][SSH2] SSH socket error/hangup, tearing down tunnel")
                        requestStop()
                        break
                    }
                }
            }

            // Cleanup on stop
            for pipe in pipes {
                libssh2_channel_free(pipe.channel)
                Darwin.close(pipe.localFD)
            }
            for listener in snapshotListeners() {
                Darwin.close(listener.listenFD)
            }
            libssh2_session_disconnect_ex(session, SSH_DISCONNECT_BY_APPLICATION, "Closed", "")
            libssh2_session_free(session)
            Darwin.close(sshSocket)
            print("[SonyFastConnect][SSH2] Tunnel closed cleanly.")

            stateLock.lock()
            loopFinished = true
            let waiters = stopContinuations
            stopContinuations.removeAll()
            stateLock.unlock()
            for w in waiters { w.resume() }
        }
    }

    // MARK: - POSIX socket helpers

    private static func connectTCP(host: String, port: UInt16, timeoutSeconds: Int32, cancelToken: TunnelConnectCancelToken? = nil) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var res: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let gai = getaddrinfo(host, portStr, &hints, &res)
        guard gai == 0, let first = res else {
            throw LibSSH2TunnelError.tcpConnectFailed("getaddrinfo failed for \(host):\(port)")
        }
        defer { freeaddrinfo(res) }

        let sock = Darwin.socket(first.pointee.ai_family, first.pointee.ai_socktype, first.pointee.ai_protocol)
        guard sock >= 0 else {
            throw LibSSH2TunnelError.tcpConnectFailed("socket() failed (errno=\(errno))")
        }

        var one: Int32 = 1
        var bufSize: Int32 = 1024 * 1024
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        // Kernel TCP keepalive: detect a vanished camera (power off / out of Wi-Fi range) within ~11s.
        var keepIdle: Int32 = 5
        var keepIntvl: Int32 = 2
        var keepCnt: Int32 = 3
        setsockopt(sock, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, IPPROTO_TCP, TCP_KEEPALIVE, &keepIdle, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, IPPROTO_TCP, TCP_KEEPINTVL, &keepIntvl, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, IPPROTO_TCP, TCP_KEEPCNT, &keepCnt, socklen_t(MemoryLayout<Int32>.size))
        let origFlags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, origFlags | O_NONBLOCK)

        let rc = Darwin.connect(sock, first.pointee.ai_addr, first.pointee.ai_addrlen)
        if rc < 0 && errno != EINPROGRESS {
            let err = errno
            Darwin.close(sock)
            throw LibSSH2TunnelError.tcpConnectFailed("connect() failed (errno=\(err))")
        }

        if rc < 0 {
            let deadline = Date().addingTimeInterval(Double(timeoutSeconds))
            while true {
                if cancelToken?.isCancelled == true {
                    Darwin.close(sock)
                    throw CancellationError()
                }
                let remMS = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
                if remMS <= 0 {
                    Darwin.close(sock)
                    throw LibSSH2TunnelError.tcpConnectFailed("connect() timed out after \(timeoutSeconds)s")
                }
                var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                let prc = Darwin.poll(&pfd, 1, min(remMS, 150))
                if prc > 0 { break }
                if prc < 0 && errno != EINTR {
                    Darwin.close(sock)
                    throw LibSSH2TunnelError.tcpConnectFailed("poll() failed (errno=\(errno))")
                }
            }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len)
            if soErr != 0 {
                Darwin.close(sock)
                throw LibSSH2TunnelError.tcpConnectFailed("connect() failed (SO_ERROR=\(soErr))")
            }
        }

        // Restore blocking mode for libssh2 handshake/auth
        _ = fcntl(sock, F_SETFL, origFlags)
        return sock
    }

    private static func bindLocalListener() throws -> (Int32, UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LibSSH2TunnelError.localBindFailed("socket() failed")
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, Darwin.listen(fd, 8) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw LibSSH2TunnelError.localBindFailed("bind/listen failed (errno=\(err))")
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                getsockname(fd, saPtr, &len)
            }
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        return (fd, UInt16(bigEndian: boundAddr.sin_port))
    }

    private static func lastErrorMessage(session: OpaquePointer) -> String {
        var msgPtr: UnsafeMutablePointer<CChar>?
        var msgLen: Int32 = 0
        _ = libssh2_session_last_error(session, &msgPtr, &msgLen, 0)
        if let msgPtr {
            return String(cString: msgPtr)
        }
        return "unknown libssh2 error"
    }
}
