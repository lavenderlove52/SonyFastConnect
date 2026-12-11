import Foundation

/// PTP/IP packet types (ISO 15740 / CIPA DC-X005).
public enum PTPIPPacketType: UInt32, Sendable {
    case initCommandRequest = 0x0001
    case initCommandAck     = 0x0002
    case initEventRequest   = 0x0003
    case initEventAck       = 0x0004
    case initFail           = 0x0005
    case cmdRequest         = 0x0006
    case cmdResponse        = 0x0007
    case event              = 0x0008
    case startData          = 0x0009
    case data               = 0x000A
    case cancel             = 0x000B
    case endData            = 0x000C
    case probeRequest       = 0x000D
    case probeResponse      = 0x000E
}

/// Standard PTP and Sony SDIO operation codes verified on A7M5 (firmware 2.00).
public enum PTPOperationCode: UInt16, Sendable {
    case getDeviceInfo         = 0x1001
    case openSession           = 0x1002
    case closeSession          = 0x1003
    case sonySDIOConnect           = 0x9201
    case sonySDIOGetExtDevInfo     = 0x9202
    case sonySetExtDevicePropValue = 0x9205
    case sonySDIOControlDevice     = 0x9207
    case sonyGetAllExtProps        = 0x9209
    case sonyGetCapturedDates  = 0x923B
    case sonyGetContentsList   = 0x923C
    case sonyGetContentData    = 0x923D
    case sonyGetContentPreview = 0x923E
}

/// Sony SDIO control device codes verified on A7M5 / A6700.
public enum SonyControlCode: UInt32, Sendable {
    case shutterS1HalfPress = 0xD2C1
    case shutterS2FullPress = 0xD2C2
    case movieRecord        = 0xD2C8
    case manualFocusStep    = 0xD2D1
    case afAreaPosition     = 0xD2DC
    case remoteTouch        = 0xD2E4
    case remoteTouchCancel  = 0xD2E5
}

/// Standard PTP response codes.
public enum PTPResponseCode: UInt16, Sendable {
    case ok                 = 0x2001
    case generalError       = 0x2002
    case sessionNotOpen     = 0x2003
    case invalidTransaction = 0x2004
    case opNotSupported     = 0x2005
    case parameterNotSupp   = 0x2006
    case storeNotAvailable  = 0x2013
    case deviceBusy         = 0x2019
    case sessionAlreadyOpen = 0x201E
}

public enum PTPIPError: Error, LocalizedError, Equatable, Sendable {
    case invalidPacketLength(UInt32)
    case unexpectedPacketType(expected: UInt32, actual: UInt32)
    case initFailed(reason: UInt32)
    case responseError(operation: UInt16, code: UInt16)
    case malformedPayload(String)
    case transportClosed
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .invalidPacketLength(let length):
            return "Invalid PTP/IP packet length: \(length)"
        case .unexpectedPacketType(let expected, let actual):
            return String(format: "Unexpected PTP/IP packet type: expected 0x%04X, got 0x%04X", expected, actual)
        case .initFailed(let reason):
            return String(format: "PTP/IP Init_Fail received (reason: 0x%08X)", reason)
        case .responseError(let op, let code):
            return String(format: "PTP operation 0x%04X failed with response code 0x%04X", op, code)
        case .malformedPayload(let detail):
            return "Malformed PTP payload: \(detail)"
        case .transportClosed:
            return "PTP/IP transport connection closed unexpectedly"
        case .notConnected:
            return "PTP/IP session is not connected"
        }
    }
}

/// Raw PTP/IP frame: [length: UInt32 LE][type: UInt32 LE][payload: Data].
public struct PTPIPFrame: Sendable, Equatable {
    public let type: UInt32
    public let payload: Data

    public init(type: PTPIPPacketType, payload: Data = Data()) {
        self.type = type.rawValue
        self.payload = payload
    }

    public init(rawType: UInt32, payload: Data = Data()) {
        self.type = rawType
        self.payload = payload
    }

    public func encode() -> Data {
        let totalLength = UInt32(8 + payload.count)
        var out = Data(capacity: Int(totalLength))
        out.appendLE(totalLength)
        out.appendLE(type)
        out.append(payload)
        return out
    }
}

/// Parsed PTP DeviceInfo dataset (ISO 15740).
public struct PTPDeviceInfo: Sendable, Equatable {
    public let standardVersion: UInt16
    public let vendorExtensionID: UInt32
    public let vendorExtensionVersion: UInt16
    public let vendorExtensionDesc: String
    public let functionalMode: UInt16
    public let operationsSupported: [UInt16]
    public let eventsSupported: [UInt16]
    public let devicePropertiesSupported: [UInt16]
    public let captureFormats: [UInt16]
    public let imageFormats: [UInt16]
    public let manufacturer: String
    public let model: String
    public let deviceVersion: String
    public let serialNumber: String

    public static func parse(from data: Data) throws -> PTPDeviceInfo {
        var reader = PTPBinaryReader(data: data)
        let standardVersion = try reader.readUInt16()
        let vendorExtensionID = try reader.readUInt32()
        let vendorExtensionVersion = try reader.readUInt16()
        let vendorExtensionDesc = try reader.readPTPString()
        let functionalMode = try reader.readUInt16()
        let operationsSupported = try reader.readUInt16Array()
        let eventsSupported = try reader.readUInt16Array()
        let devicePropertiesSupported = try reader.readUInt16Array()
        let captureFormats = try reader.readUInt16Array()
        let imageFormats = try reader.readUInt16Array()
        let manufacturer = try reader.readPTPString()
        let model = try reader.readPTPString()
        let deviceVersion = try reader.readPTPString()
        let serialNumber = try reader.readPTPString()

        return PTPDeviceInfo(
            standardVersion: standardVersion,
            vendorExtensionID: vendorExtensionID,
            vendorExtensionVersion: vendorExtensionVersion,
            vendorExtensionDesc: vendorExtensionDesc,
            functionalMode: functionalMode,
            operationsSupported: operationsSupported,
            eventsSupported: eventsSupported,
            devicePropertiesSupported: devicePropertiesSupported,
            captureFormats: captureFormats,
            imageFormats: imageFormats,
            manufacturer: manufacturer,
            model: model,
            deviceVersion: deviceVersion,
            serialNumber: serialNumber
        )
    }
}

/// Packet builders for PTP/IP handshake and operations.
public enum PTPIPCodec {
    public static func makeInitCommandRequest(
        guid: Data,
        friendlyName: String,
        protocolVersion: UInt32 = 0x0001_0000
    ) -> PTPIPFrame {
        var payload = Data()
        var paddedGUID = guid.prefix(16)
        if paddedGUID.count < 16 {
            paddedGUID.append(Data(repeating: 0, count: 16 - paddedGUID.count))
        }
        payload.append(paddedGUID)
        payload.appendNullTerminatedUTF16LE(friendlyName)
        payload.appendLE(protocolVersion)
        return PTPIPFrame(type: .initCommandRequest, payload: payload)
    }

    public static func makeInitEventRequest(connectionNumber: UInt32) -> PTPIPFrame {
        var payload = Data(capacity: 4)
        payload.appendLE(connectionNumber)
        return PTPIPFrame(type: .initEventRequest, payload: payload)
    }

    public static func makeCommandRequest(
        dataPhaseInfo: UInt32 = 1,
        operationCode: UInt16,
        transactionID: UInt32,
        parameters: [UInt32] = []
    ) -> PTPIPFrame {
        var payload = Data(capacity: 10 + parameters.count * 4)
        payload.appendLE(dataPhaseInfo)
        payload.appendLE(operationCode)
        payload.appendLE(transactionID)
        for param in parameters {
            payload.appendLE(param)
        }
        return PTPIPFrame(type: .cmdRequest, payload: payload)
    }

    public static func makeStartData(transactionID: UInt32, totalLength: UInt64) -> PTPIPFrame {
        var payload = Data(capacity: 12)
        payload.appendLE(transactionID)
        payload.appendLE(totalLength)
        return PTPIPFrame(type: .startData, payload: payload)
    }

    public static func makeEndData(transactionID: UInt32, data: Data) -> PTPIPFrame {
        var payload = Data(capacity: 4 + data.count)
        payload.appendLE(transactionID)
        payload.append(data)
        return PTPIPFrame(type: .endData, payload: payload)
    }

    public static func parseInitCommandAck(payload: Data) throws -> (connectionNumber: UInt32, responderName: String) {
        guard payload.count >= 20 else {
            throw PTPIPError.malformedPayload("Init_Command_Ack payload too short (\(payload.count) bytes)")
        }
        var reader = PTPBinaryReader(data: payload)
        let connectionNumber = try reader.readUInt32()
        _ = try reader.readBytes(16) // responder GUID
        let responderName = reader.readRemainingNullTerminatedUTF16LE()
        return (connectionNumber, responderName)
    }
}

// MARK: - Binary helpers

struct PTPBinaryReader {
    let data: Data
    var offset: Int = 0

    private var baseIndex: Int { data.startIndex + offset }

    mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= data.count - offset else {
            throw PTPIPError.malformedPayload("Unexpected EOF at offset \(offset), need \(count) bytes")
        }
        let start = baseIndex
        let slice = data.subdata(in: start..<(start + count))
        offset += count
        return slice
    }

    mutating func readUInt8() throws -> UInt8 {
        guard 1 <= data.count - offset else {
            throw PTPIPError.malformedPayload("Unexpected EOF reading UInt8 at offset \(offset)")
        }
        let v = data[baseIndex]
        offset += 1
        return v
    }

    mutating func readUInt16() throws -> UInt16 {
        guard 2 <= data.count - offset else {
            throw PTPIPError.malformedPayload("Unexpected EOF reading UInt16 at offset \(offset)")
        }
        let i = baseIndex
        let v = UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
        offset += 2
        return v
    }

    mutating func readUInt32() throws -> UInt32 {
        guard 4 <= data.count - offset else {
            throw PTPIPError.malformedPayload("Unexpected EOF reading UInt32 at offset \(offset)")
        }
        let i = baseIndex
        let v = UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
        offset += 4
        return v
    }

    mutating func readUInt64() throws -> UInt64 {
        let low = UInt64(try readUInt32())
        let high = UInt64(try readUInt32())
        return low | (high << 32)
    }

    mutating func readUInt16Array() throws -> [UInt16] {
        let count = Int(try readUInt32())
        guard count <= 65_536 else {
            throw PTPIPError.malformedPayload("Unreasonable UInt16 array length: \(count)")
        }
        var result: [UInt16] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            result.append(try readUInt16())
        }
        return result
    }

    /// Reads a PTP length-prefixed UTF-16LE string (1-byte char count including trailing NUL).
    mutating func readPTPString() throws -> String {
        let charCount = Int(try readUInt8())
        if charCount == 0 {
            return ""
        }
        let byteCount = charCount * 2
        guard byteCount <= data.count - offset else {
            throw PTPIPError.malformedPayload("Unexpected EOF reading PTP string at offset \(offset)")
        }
        let start = baseIndex
        var units: [UInt16] = []
        units.reserveCapacity(charCount)
        for delta in stride(from: 0, to: byteCount, by: 2) {
            let unit = UInt16(data[start + delta]) | (UInt16(data[start + delta + 1]) << 8)
            if unit == 0 {
                break
            }
            units.append(unit)
        }
        offset += byteCount
        return String(decoding: units, as: UTF16.self)
    }

    mutating func readRemainingNullTerminatedUTF16LE() -> String {
        var units: [UInt16] = []
        while offset + 2 <= data.count {
            let i = baseIndex
            let unit = UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
            offset += 2
            if unit == 0 {
                break
            }
            units.append(unit)
        }
        return String(decoding: units, as: UTF16.self)
    }
}

extension Data {
    mutating func appendLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendNullTerminatedUTF16LE(_ string: String) {
        for unit in string.utf16 {
            appendLE(unit)
        }
        appendLE(UInt16(0))
    }
}
