import Foundation
import Testing
@testable import SonyProtocolCore

@Suite("PTPIPSessionTests")
struct PTPIPSessionTests {
    @Test("A7M5 full handshake and DeviceInfo parsing")
    func testA7M5FullHandshakeAndDeviceInfoParsing() async throws {
        let cmdStream = MockByteStream(incoming: buildMockA7M5CommandResponses())
        let evtStream = MockByteStream(incoming: buildMockInitEventAck(), keepOpenUntilClosed: true)
        let dialer = MockDialer(streams: [cmdStream, evtStream])
        let tunnel = LocalForwardTunnelProvider(localPort: 15740)

        let client = PTPIPSonyCameraClient(
            tunnelProvider: tunnel,
            dialer: dialer,
            friendlyName: "SonyFastConnect-Test"
        )

        let config = CameraConnectionConfig(
            host: "192.168.31.219",
            sshUser: "user",
            sshPassword: "secret",
            sshHostFingerprintSHA256: "SHA256:test"
        )

        let summary = try await client.connect(config: config)
        #expect(summary.manufacturer == "Sony Corporation")
        #expect(summary.model == "ILCE-7M5")
        #expect(summary.firmwareVersion == "2.00")
        #expect(summary.sonyProtocolVersion == 300)

        await client.disconnect()
        let cmdClosed = await cmdStream.isClosed
        let evtClosed = await evtStream.isClosed
        #expect(cmdClosed)
        #expect(evtClosed)
    }

    @Test("Download JPEG validates SOI/EOI signature and SHA-256")
    func testDownloadJPEGValidatesSignatureAndSHA256() async throws {
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        var cmdBytes = buildMockA7M5CommandResponses()
        cmdBytes.append(makeStartData(txID: 7, totalLength: UInt64(fakeJPEG.count)))
        cmdBytes.append(makeEndData(txID: 7, payload: fakeJPEG))
        cmdBytes.append(makeCmdResponse(code: .ok, txID: 7))

        let cmdStream = MockByteStream(incoming: cmdBytes)
        let evtStream = MockByteStream(incoming: buildMockInitEventAck(), keepOpenUntilClosed: true)
        let client = PTPIPSonyCameraClient(
            tunnelProvider: LocalForwardTunnelProvider(),
            dialer: MockDialer(streams: [cmdStream, evtStream])
        )
        let config = CameraConnectionConfig(
            host: "192.168.31.219",
            sshUser: "user",
            sshPassword: "secret",
            sshHostFingerprintSHA256: "SHA256:test"
        )
        _ = try await client.connect(config: config)

        let item = CameraMediaItem(
            id: 101,
            slot: 2,
            fileID: 1,
            cameraPath: "/DCIM/100MSDCF/DSC02704.JPG",
            sizeBytes: UInt64(fakeJPEG.count),
            createdAt: nil
        )
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("sfc-test-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: dest) }

        let sha256 = try await client.downloadJPEG(item: item, destinationURL: dest)
        #expect(sha256.count == 64)
        let saved = try Data(contentsOf: dest)
        #expect(saved == fakeJPEG)
        await client.disconnect()
    }

    @Test("Trigger single shutter sends S1/AF-poll/S2 sequence without retry")
    func testTriggerSingleShutterSendsS1S2SequenceWithoutRetry() async throws {
        var cmdBytes = buildMockA7M5CommandResponses()
        // tx 7: S1 down
        cmdBytes.append(makeCmdResponse(code: .ok, txID: 7))
        // tx 8: 0x9209 poll 0xD213 -> 0x0002 (AF locked)
        let afProps = makeMockSingleUInt16Property(code: SonyPropertyCode.focusIndication.rawValue, value: 0x0002)
        cmdBytes.append(makeStartData(txID: 8, totalLength: UInt64(afProps.count)))
        cmdBytes.append(makeEndData(txID: 8, payload: afProps))
        cmdBytes.append(makeCmdResponse(code: .ok, txID: 8))
        // tx 9..11: S2 down, S2 up, S1 up
        for tx in UInt32(9)...UInt32(11) {
            cmdBytes.append(makeCmdResponse(code: .ok, txID: tx))
        }

        let cmdStream = MockByteStream(incoming: cmdBytes)
        let evtStream = MockByteStream(incoming: buildMockInitEventAck(), keepOpenUntilClosed: true)
        let client = PTPIPSonyCameraClient(
            tunnelProvider: LocalForwardTunnelProvider(),
            dialer: MockDialer(streams: [cmdStream, evtStream])
        )
        let config = CameraConnectionConfig(
            host: "192.168.31.219",
            sshUser: "user",
            sshPassword: "secret",
            sshHostFingerprintSHA256: "SHA256:test"
        )
        _ = try await client.connect(config: config)
        try await client.triggerSingleShutter()

        // 7 frames from connect + 4 * 3 frames (S1/S2 down/up) + 1 frame (0x9209 AF poll) = 20 frames
        let sentCount = await cmdStream.sent.count
        #expect(sentCount == 20)
        await client.disconnect()
    }

    @Test("Trigger autofocus polls 0xD213 and returns locked status")
    func testTriggerAutofocusParsesLockedIndication() async throws {
        var cmdBytes = buildMockA7M5CommandResponses()
        // tx 7: S1 down
        cmdBytes.append(makeCmdResponse(code: .ok, txID: 7))
        // tx 8: 0x9209 poll 0xD213 -> 0x0002 (locked)
        let afProps = makeMockSingleUInt16Property(code: SonyPropertyCode.focusIndication.rawValue, value: 0x0002)
        cmdBytes.append(makeStartData(txID: 8, totalLength: UInt64(afProps.count)))
        cmdBytes.append(makeEndData(txID: 8, payload: afProps))
        cmdBytes.append(makeCmdResponse(code: .ok, txID: 8))
        // tx 9: S1 up
        cmdBytes.append(makeCmdResponse(code: .ok, txID: 9))

        let cmdStream = MockByteStream(incoming: cmdBytes)
        let evtStream = MockByteStream(incoming: buildMockInitEventAck(), keepOpenUntilClosed: true)
        let client = PTPIPSonyCameraClient(
            tunnelProvider: LocalForwardTunnelProvider(),
            dialer: MockDialer(streams: [cmdStream, evtStream])
        )
        let config = CameraConnectionConfig(
            host: "192.168.31.219",
            sshUser: "user",
            sshPassword: "secret",
            sshHostFingerprintSHA256: "SHA256:test"
        )
        _ = try await client.connect(config: config)
        let result = try await client.triggerAutofocus()
        #expect(result == .focused)
        await client.disconnect()
    }

    @Test("Event channel drop marks session as dead")
    func testEventChannelDropMarksSessionDead() async throws {
        let cmdStream = MockByteStream(incoming: buildMockA7M5CommandResponses())
        // Event stream closes right after Init_Event_Ack, simulating a dropped camera connection.
        let evtStream = MockByteStream(incoming: buildMockInitEventAck(), keepOpenUntilClosed: false)
        let client = PTPIPSonyCameraClient(
            tunnelProvider: LocalForwardTunnelProvider(),
            dialer: MockDialer(streams: [cmdStream, evtStream])
        )
        let config = CameraConnectionConfig(
            host: "192.168.31.219",
            sshUser: "user",
            sshPassword: "secret",
            sshHostFingerprintSHA256: "SHA256:test"
        )
        _ = try await client.connect(config: config)
        try await Task.sleep(nanoseconds: 50_000_000)
        let alive = await client.isSessionAlive()
        #expect(!alive)
        await client.disconnect()
    }

    // MARK: - Mock A7M5 wire fixtures

    private func buildMockInitEventAck() -> Data {
        PTPIPFrame(type: .initEventAck).encode()
    }

    private func buildMockA7M5CommandResponses() -> Data {
        var bytes = Data()

        // 1. Init_Command_Ack (connectionNumber = 42, 16-byte GUID, "ILCE-7M5\0")
        var initAckPayload = Data()
        initAckPayload.appendLE(UInt32(42))
        initAckPayload.append(Data(repeating: 0xAA, count: 16))
        initAckPayload.appendNullTerminatedUTF16LE("ILCE-7M5")
        bytes.append(PTPIPFrame(type: .initCommandAck, payload: initAckPayload).encode())

        // 2. OpenSession response (tx 1, OK)
        bytes.append(makeCmdResponse(code: .ok, txID: 1))

        // 3. GetDeviceInfo data + response (tx 2)
        let devInfoPayload = buildMockA7M5DeviceInfo()
        bytes.append(makeStartData(txID: 2, totalLength: UInt64(devInfoPayload.count)))
        bytes.append(makeEndData(txID: 2, payload: devInfoPayload))
        bytes.append(makeCmdResponse(code: .ok, txID: 2))

        // 4. SDIO_Connect phase 1 (tx 3, OK)
        bytes.append(makeCmdResponse(code: .ok, txID: 3))

        // 5. SDIO_Connect phase 2 (tx 4, OK)
        bytes.append(makeCmdResponse(code: .ok, txID: 4))

        // 6. SDIO_GetExtDeviceInfo (tx 5, protocol_version = 300)
        var extPayload = Data()
        extPayload.appendLE(UInt16(300))
        bytes.append(makeStartData(txID: 5, totalLength: UInt64(extPayload.count)))
        bytes.append(makeEndData(txID: 5, payload: extPayload))
        bytes.append(makeCmdResponse(code: .ok, txID: 5))

        // 7. SDIO_Connect phase 3 (tx 6, OK)
        bytes.append(makeCmdResponse(code: .ok, txID: 6))

        return bytes
    }

    private func buildMockA7M5DeviceInfo() -> Data {
        var d = Data()
        d.appendLE(UInt16(100)) // standardVersion
        d.appendLE(UInt32(17))  // Sony vendorExtensionID
        d.appendLE(UInt16(100)) // vendorExtensionVersion
        appendPTPString(&d, "Sony Corporation")
        d.appendLE(UInt16(0))   // functionalMode
        appendUInt16Array(&d, [0x1001, 0x1002, 0x9201, 0x9202, 0x9207, 0x923B, 0x923C, 0x923D])
        appendUInt16Array(&d, [])
        appendUInt16Array(&d, [])
        appendUInt16Array(&d, [])
        appendUInt16Array(&d, [0x3801])
        appendPTPString(&d, "Sony Corporation")
        appendPTPString(&d, "ILCE-7M5")
        appendPTPString(&d, "2.00")
        appendPTPString(&d, "00000000")
        return d
    }

    private func makeMockSingleUInt16Property(code: UInt16, value: UInt16) -> Data {
        var d = Data()
        var countLE = UInt64(1).littleEndian
        Swift.withUnsafeBytes(of: &countLE) { d.append(contentsOf: $0) }
        d.appendLE(code)
        d.appendLE(UInt16(0x0004)) // UInt16 datatype
        d.append(UInt8(0))         // writable
        d.append(UInt8(1))         // enabled
        d.appendLE(UInt16(0))      // default
        d.appendLE(value)          // current
        d.append(UInt8(0))         // form: none
        return d
    }

    private func makeCmdResponse(code: PTPResponseCode, txID: UInt32) -> Data {
        var payload = Data()
        payload.appendLE(code.rawValue)
        payload.appendLE(txID)
        return PTPIPFrame(type: .cmdResponse, payload: payload).encode()
    }

    private func makeStartData(txID: UInt32, totalLength: UInt64) -> Data {
        var payload = Data()
        payload.appendLE(txID)
        var le = totalLength.littleEndian
        Swift.withUnsafeBytes(of: &le) { payload.append(contentsOf: $0) }
        return PTPIPFrame(type: .startData, payload: payload).encode()
    }

    private func makeEndData(txID: UInt32, payload data: Data) -> Data {
        var payload = Data()
        payload.appendLE(txID)
        payload.append(data)
        return PTPIPFrame(type: .endData, payload: payload).encode()
    }

    private func appendUInt16Array(_ data: inout Data, _ values: [UInt16]) {
        data.appendLE(UInt32(values.count))
        for v in values {
            data.appendLE(v)
        }
    }

    private func appendPTPString(_ data: inout Data, _ value: String) {
        let units = Array(value.utf16) + [0]
        data.append(UInt8(units.count))
        for u in units {
            data.appendLE(u)
        }
    }
}

private actor MockByteStream: ByteStreamTransport {
    private var incoming: Data
    private var offset: Int = 0
    private let keepOpenUntilClosed: Bool
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var sent: [Data] = []
    private(set) var isClosed: Bool = false

    init(incoming: Data, keepOpenUntilClosed: Bool = false) {
        self.incoming = incoming
        self.keepOpenUntilClosed = keepOpenUntilClosed
    }

    func send(_ data: Data) async throws {
        sent.append(data)
    }

    func receiveExactly(_ byteCount: Int) async throws -> Data {
        if offset + byteCount <= incoming.count {
            let slice = incoming.subdata(in: offset..<(offset + byteCount))
            offset += byteCount
            return slice
        }
        if keepOpenUntilClosed && !isClosed {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if isClosed {
                    c.resume()
                } else {
                    closeWaiters.append(c)
                }
            }
        }
        throw PTPIPError.transportClosed
    }

    func close() async {
        isClosed = true
        let waiters = closeWaiters
        closeWaiters.removeAll()
        for w in waiters { w.resume() }
    }
}

private actor MockDialer: ByteStreamDialer {
    private var streams: [any ByteStreamTransport]

    init(streams: [any ByteStreamTransport]) {
        self.streams = streams
    }

    func dial(host: String, port: UInt16) async throws -> any ByteStreamTransport {
        guard !streams.isEmpty else {
            throw PTPIPError.transportClosed
        }
        return streams.removeFirst()
    }
}
