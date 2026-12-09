import Foundation
import Testing
@testable import SonyProtocolCore

@Suite("ScalarWebAPITests")
struct ScalarWebAPITests {
    @Test("ScalarWebAPI LiveView parser decodes 0xFF/0x24356879 JPEG frames and skips frame-info packets")
    func testScalarWebAPILiveViewFraming() async throws {
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22, 0x33, 0xFF, 0xD9])
        let frameInfoPayload = Data([0x01, 0x02, 0x03, 0x04])

        var wire = Data()
        // Packet 1: payloadType = 0x02 (Frame Info metadata, should be skipped)
        wire.append(makeScalarPacket(payloadType: 0x02, payload: frameInfoPayload, padding: 2))
        // Packet 2: payloadType = 0x01 (JPEG image frame)
        wire.append(makeScalarPacket(payloadType: 0x01, payload: fakeJPEG, padding: 3))

        let transport = ScalarMockTransport(data: wire)
        let stream = SonyLiveViewStream(transport: transport, isChunked: false, format: .scalarWebAPI)

        let decoded = try await stream.nextJPEGFrame()
        #expect(decoded == fakeJPEG)
        await stream.close()
    }

    @Test("ScalarWebAPI property string encoders map α6400 values to SonyPropertyCodec format")
    func testScalarWebAPIPropertyEncoders() {
        #expect(SonyScalarWebAPIClient.encodeFNumber("2.8") == 280)
        #expect(SonyScalarWebAPIClient.encodeFNumber("F1.4") == 140)
        #expect(SonyScalarWebAPIClient.encodeShutterSpeed("1/250") == Int64((1 << 16) | 250))
        #expect(SonyScalarWebAPIClient.encodeShutterSpeed("2\"") == Int64((20 << 16) | 10))
        #expect(SonyScalarWebAPIClient.encodeShutterSpeed("BULB") == 0)
        #expect(SonyScalarWebAPIClient.encodeISO("AUTO") == 0x00FF_FFFF)
        #expect(SonyScalarWebAPIClient.encodeISO("800") == 800)
        #expect(SonyScalarWebAPIClient.encodeFocusMode("AF-C") == 0x8004)
        #expect(SonyScalarWebAPIClient.encodeFocusMode("AF-S") == 0x0002)
        #expect(SonyScalarWebAPIClient.encodeFocusMode("MF") == 0x0001)
    }

    @Test("ScalarWebAPI XML helper parses α6400 dd.xml model and service endpoints")
    func testScalarWebAPIXMLParsing() {
        let xml = """
        <root>
          <device>
            <manufacturer>Sony Corporation</manufacturer>
            <modelName>ILCE-6400</modelName>
            <av:X_ScalarWebAPI_ServiceList>
              <av:X_ScalarWebAPI_Service>
                <av:X_ScalarWebAPI_ServiceType>camera</av:X_ScalarWebAPI_ServiceType>
                <av:X_ScalarWebAPI_ActionList_URL>http://192.168.122.1:8080/sony</av:X_ScalarWebAPI_ActionList_URL>
              </av:X_ScalarWebAPI_Service>
            </av:X_ScalarWebAPI_ServiceList>
          </device>
        </root>
        """
        #expect(SonyScalarWebAPIClient.extractXMLTag(in: xml, tag: "modelName") == "ILCE-6400")
        #expect(SonyScalarWebAPIClient.extractXMLTag(in: xml, tag: "av:X_ScalarWebAPI_ServiceType") == "camera")
        #expect(SonyScalarWebAPIClient.extractXMLTag(in: xml, tag: "av:X_ScalarWebAPI_ActionList_URL") == "http://192.168.122.1:8080/sony")
    }

    // MARK: - Helpers

    private func makeScalarPacket(payloadType: UInt8, payload: Data, padding: Int) -> Data {
        var packet = Data()
        // 8-byte common header
        packet.append(0xFF)
        packet.append(payloadType)
        packet.append(contentsOf: [0x00, 0x01])       // seq BE16
        packet.append(contentsOf: [0x00, 0x00, 0x00, 0x10]) // timestamp BE32
        // 128-byte payload header
        var ph = Data(repeating: 0, count: 128)
        ph[0] = 0x24; ph[1] = 0x35; ph[2] = 0x68; ph[3] = 0x79
        let size = payload.count
        ph[4] = UInt8((size >> 16) & 0xFF)
        ph[5] = UInt8((size >> 8) & 0xFF)
        ph[6] = UInt8(size & 0xFF)
        ph[7] = UInt8(padding & 0xFF)
        packet.append(ph)
        packet.append(payload)
        if padding > 0 {
            packet.append(Data(repeating: 0, count: padding))
        }
        return packet
    }
}

private actor ScalarMockTransport: ByteStreamTransport {
    private let data: Data
    private var offset = 0

    init(data: Data) { self.data = data }

    func send(_ data: Data) async throws {}

    func receiveExactly(_ byteCount: Int) async throws -> Data {
        guard offset + byteCount <= data.count else { throw PTPIPError.transportClosed }
        let slice = data.subdata(in: offset..<(offset + byteCount))
        offset += byteCount
        return slice
    }

    func receiveSome(maxBytes: Int) async throws -> Data {
        guard offset < data.count else { throw PTPIPError.transportClosed }
        let take = min(maxBytes, data.count - offset)
        let slice = data.subdata(in: offset..<(offset + take))
        offset += take
        return slice
    }

    func close() async {}
}
