import Foundation

/// Framing format for Sony HTTP LiveView streams.
public enum SonyLiveViewFrameFormat: Sendable {
    /// A7M5 / Creators' App PTP/IP HTTP port 60152 (16-byte LE header: imgOff, imgLen, metaOff, metaLen).
    case sonyPTP16Byte
    /// a6400 / Imaging Edge ScalarWebAPI `startLiveview` (8-byte common header 0xFF + 128-byte payload header 0x24356879).
    case scalarWebAPI
}

/// Live-view JPEG frame stream for Sony A7M5 (port 60152 via SSH) and a6400 (ScalarWebAPI HTTP).
/// Implemented as an `actor` for data-race safety, using buffered chunk reads and zero-extra-copy framing.
public actor SonyLiveViewStream {
    private let transport: any ByteStreamTransport
    private let format: SonyLiveViewFrameFormat
    private var closed = false
    private var readBuffer = Data()
    private var readOffset: Int = 0
    private var isChunked = false
    private var currentChunkRemaining = 0

    private static let crlf = Data([0x0D, 0x0A])
    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])

    public init(
        transport: any ByteStreamTransport,
        initialBody: Data = Data(),
        isChunked: Bool = false,
        format: SonyLiveViewFrameFormat = .sonyPTP16Byte
    ) {
        self.transport = transport
        self.readBuffer = initialBody
        self.isChunked = isChunked
        self.format = format
    }

    public static func open(
        host: String = "127.0.0.1",
        localPort: UInt16,
        requestPath: String,
        hostHeader: String,
        dialer: any ByteStreamDialer,
        format: SonyLiveViewFrameFormat = .sonyPTP16Byte
    ) async throws -> SonyLiveViewStream {
        let transport = try await dialer.dial(host: host, port: localPort)
        // A7M5 (5GHz PTP/IP) uses 3.5s stall detection; α6400 (2.4GHz ScalarWebAPI) pauses briefly during AF/shutter/Wi-Fi jitter,
        // so give it 7.0s before forcing a full HTTP reconnect to avoid unnecessary stutter.
        let stallTimeout: TimeInterval = (format == .scalarWebAPI) ? 7.0 : 3.5
        transport.configure(idleTimeout: stallTimeout, cancelOnTaskCancel: true)
        do {
            let req = "GET \(requestPath) HTTP/1.1\r\nHost: \(hostHeader)\r\nAccept-Encoding: identity\r\nConnection: keep-alive\r\n\r\n"
            print("[SonyFastConnect][LiveView] Sending HTTP GET \(requestPath)")
            try await transport.send(Data(req.utf8))

            // Read HTTP response headers in buffered chunks until \r\n\r\n
            var raw = Data()
            var headerEndRange: Range<Data.Index>?
            while raw.count < 16_384 {
                let chunk = try await transport.receiveSome(maxBytes: 4096)
                raw.append(chunk)
                if let r = raw.range(of: headerDelimiter) {
                    headerEndRange = r
                    break
                }
            }
            guard let endRange = headerEndRange,
                  let headerText = String(data: raw.subdata(in: raw.startIndex..<endRange.lowerBound), encoding: .utf8) else {
                throw PTPIPError.malformedPayload("LiveView HTTP header incomplete")
            }
            let statusLine = headerText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            print("[SonyFastConnect][LiveView] HTTP status: \(statusLine)")
            guard statusLine.contains(" 200 ") else {
                throw PTPIPError.malformedPayload("LiveView HTTP status not 200: \(statusLine)")
            }

            let chunked = headerText.lowercased().contains("transfer-encoding: chunked")
            let leftover = raw.subdata(in: endRange.upperBound..<raw.endIndex)
            return SonyLiveViewStream(transport: transport, initialBody: leftover, isChunked: chunked, format: format)
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Reads the next JPEG frame from the live-view stream.
    public func nextJPEGFrame() async throws -> Data {
        guard !closed else { throw PTPIPError.transportClosed }
        switch format {
        case .sonyPTP16Byte:
            return try await nextPTP16ByteFrame()
        case .scalarWebAPI:
            return try await nextScalarWebAPIFrame()
        }
    }

    private func nextPTP16ByteFrame() async throws -> Data {
        let header = try await readBodyBytes(16)
        var r = PTPBinaryReader(data: header)
        let imgOff = Int(try r.readUInt32())
        let imgLen = Int(try r.readUInt32())
        let metaOff = Int(try r.readUInt32())
        let metaLen = Int(try r.readUInt32())

        let total = max(imgOff + imgLen, metaOff + metaLen)
        guard total >= 16, total <= 8 * 1024 * 1024,
              (imgLen == 0 || imgOff >= 16),
              (metaLen == 0 || metaOff >= 16) else {
            throw PTPIPError.malformedPayload("Invalid LiveView frame header (imgOff=\(imgOff), imgLen=\(imgLen))")
        }

        let bodyLen = total - 16
        let body = try await readBodyBytes(bodyLen)
        guard imgLen > 0 else { return Data() }

        let relStart = imgOff - 16
        let relEnd = relStart + imgLen
        guard relStart >= 0, relEnd <= body.count else {
            return Data()
        }
        if relStart == 0 && relEnd == body.count {
            return body
        }
        return body.subdata(in: (body.startIndex + relStart)..<(body.startIndex + relEnd))
    }

    /// Parses Sony Camera Remote API / ScalarWebAPI binary LiveView packets:
    /// 8-byte common header (0xFF, payloadType, seq BE16, timestamp BE32) +
    /// 128-byte payload header (0x24 0x35 0x68 0x79, jpegSize BE24, paddingSize U8, reserved...) +
    /// payload bytes + padding bytes.
    private func nextScalarWebAPIFrame() async throws -> Data {
        while !closed {
            let common = try await readBodyBytes(8)
            let base = common.startIndex
            guard common[base] == 0xFF else {
                throw PTPIPError.malformedPayload("Invalid ScalarWebAPI LiveView start byte: 0x\(String(common[base], radix: 16))")
            }
            let payloadType = common[base + 1]

            let payloadHeader = try await readBodyBytes(128)
            let pBase = payloadHeader.startIndex
            guard payloadHeader[pBase] == 0x24,
                  payloadHeader[pBase + 1] == 0x35,
                  payloadHeader[pBase + 2] == 0x68,
                  payloadHeader[pBase + 3] == 0x79 else {
                throw PTPIPError.malformedPayload("Invalid ScalarWebAPI LiveView payload header magic")
            }

            let dataSize = (Int(payloadHeader[pBase + 4]) << 16)
                         | (Int(payloadHeader[pBase + 5]) << 8)
                         |  Int(payloadHeader[pBase + 6])
            let paddingSize = Int(payloadHeader[pBase + 7])

            guard dataSize >= 0, dataSize <= 8 * 1024 * 1024 else {
                throw PTPIPError.malformedPayload("Invalid ScalarWebAPI LiveView payload size: \(dataSize)")
            }

            let payload = dataSize > 0 ? try await readBodyBytes(dataSize) : Data()
            if paddingSize > 0 {
                _ = try await readBodyBytes(paddingSize)
            }

            // 0x01 = LiveView JPEG image; 0x02 = Frame Info metadata (skip and read next packet)
            if payloadType == 0x01 {
                return payload
            }
        }
        throw PTPIPError.transportClosed
    }

    public func close() async {
        if !closed {
            closed = true
            await transport.close()
        }
    }

    // MARK: - Buffered Body & Chunked Decoding

    private func readBodyBytes(_ count: Int) async throws -> Data {
        if !isChunked {
            return try await readRawBytes(count)
        }
        var out = Data(capacity: count)
        while out.count < count {
            if currentChunkRemaining == 0 {
                let sizeLine = try await readRawLine()
                let hexPart = sizeLine.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard let chunkLen = Int(hexPart, radix: 16) else {
                    throw PTPIPError.malformedPayload("Invalid HTTP chunk size: \(sizeLine)")
                }
                if chunkLen == 0 {
                    throw PTPIPError.transportClosed
                }
                currentChunkRemaining = chunkLen
            }
            let toRead = min(count - out.count, currentChunkRemaining)
            let piece = try await readRawBytes(toRead)
            out.append(piece)
            currentChunkRemaining -= toRead
            if currentChunkRemaining == 0 {
                _ = try await readRawBytes(2) // trailing \r\n
            }
        }
        return out
    }

    private func readRawLine() async throws -> String {
        while true {
            let searchStart = readBuffer.startIndex + readOffset
            if let range = readBuffer.range(of: Self.crlf, in: searchStart..<readBuffer.endIndex) {
                let lineData = readBuffer.subdata(in: searchStart..<range.lowerBound)
                readOffset = range.upperBound - readBuffer.startIndex
                compactBufferIfNeeded()
                return String(data: lineData, encoding: .utf8) ?? ""
            }
            guard (readBuffer.count - readOffset) < 16_384 else {
                throw PTPIPError.malformedPayload("HTTP chunk line too long")
            }
            let more = try await transport.receiveSome(maxBytes: 4096)
            readBuffer.append(more)
        }
    }

    private func readRawBytes(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        while (readBuffer.count - readOffset) < count {
            let want = max(16_384, count - (readBuffer.count - readOffset))
            let more = try await transport.receiveSome(maxBytes: want)
            readBuffer.append(more)
        }
        let start = readBuffer.startIndex + readOffset
        let end = start + count
        let out = readBuffer.subdata(in: start..<end)
        readOffset += count
        compactBufferIfNeeded()
        return out
    }

    private func compactBufferIfNeeded() {
        if readOffset == readBuffer.count {
            readBuffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65_536 {
            readBuffer.removeFirst(readOffset)
            readOffset = 0
        }
    }
}
