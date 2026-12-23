import Foundation

/// Well-known Sony PTP/SDIO device property codes (A7M5 / A6700 / A7RV).
public enum SonyPropertyCode: UInt16, CaseIterable, Sendable {
    case fNumber          = 0x5007
    case shutterSpeed     = 0xD20D
    case iso              = 0xD21E
    case exposureBias     = 0x5010
    case whiteBalance     = 0x5005
    case focusMode        = 0x500A
    case driveMode        = 0x5013
    case focusArea        = 0xD22C
    case focusIndication  = 0xD213
    case batteryLevel     = 0xD218
    case creativeLook     = 0xD0FA
    case legacyCreativeStyle = 0xD21B
    case pictureProfile   = 0xD24A
    case pictureEffect    = 0xD21C
    case recordingState   = 0xD21D
    case liveViewURL      = 0xD278

    public var displayName: String {
        switch self {
        case .fNumber:         return "Aperture"
        case .shutterSpeed:    return "Shutter"
        case .iso:             return "ISO"
        case .exposureBias:    return "EV"
        case .whiteBalance:    return "WB"
        case .focusMode:       return "Focus"
        case .driveMode:       return "Drive"
        case .focusArea:       return "AF Area"
        case .focusIndication: return "AF Status"
        case .batteryLevel:    return "Battery"
        case .creativeLook:        return "Look / Filter"
        case .legacyCreativeStyle: return "Creative Style"
        case .pictureProfile:      return "PP"
        case .pictureEffect:       return "Effect"
        case .recordingState:  return "Recording"
        case .liveViewURL:     return "LiveView URL"
        }
    }
}

/// Decoded Sony extended device property entry from 0x9209.
public struct SonyDeviceProperty: Sendable, Equatable, Identifiable {
    public var id: UInt16 { code }
    public let code: UInt16
    public let dataType: UInt16
    public let writable: Bool
    public let enabled: UInt8
    public let currentInt: Int64
    public let currentString: String
    public let settableValues: [Int64]

    public var isInteractive: Bool {
        writable && enabled == 1 && !settableValues.isEmpty
    }

    public func withCurrentInt(_ newValue: Int64) -> SonyDeviceProperty {
        SonyDeviceProperty(
            code: code,
            dataType: dataType,
            writable: writable,
            enabled: enabled,
            currentInt: newValue,
            currentString: currentString,
            settableValues: settableValues
        )
    }

    public func formattedCurrentValue() -> String {
        Self.format(code: code, value: currentInt)
    }

    public static func format(code: UInt16, value: Int64) -> String {
        switch code {
        case SonyPropertyCode.fNumber.rawValue:
            let f = Double(value) / 100.0
            if f <= 0 { return "F--" }
            return f == floor(f) ? String(format: "F%.0f", f) : String(format: "F%.1f", f)

        case SonyPropertyCode.shutterSpeed.rawValue:
            let raw = UInt32(truncatingIfNeeded: value)
            if raw == 0 { return "BULB" }
            let num = (raw >> 16) & 0xFFFF
            let den = raw & 0xFFFF
            if den == 0 { return "--" }
            if num == 1 && den > 1 { return "1/\(den)" }
            if den == 1 { return "\(num)\"" }
            let sec = Double(num) / Double(den)
            return sec >= 1.0 ? String(format: "%.1f\"", sec) : "1/\(Int(round(Double(den) / Double(max(num, 1)))))"

        case SonyPropertyCode.iso.rawValue:
            let raw = UInt32(truncatingIfNeeded: value)
            let isoVal = raw & 0x00FF_FFFF
            if isoVal == 0x00FF_FFFF || raw == 0xFFFF_FFFF { return "AUTO" }
            return "ISO \(isoVal)"

        case SonyPropertyCode.exposureBias.rawValue:
            let ev = Double(Int16(truncatingIfNeeded: value)) / 1000.0
            if abs(ev) < 0.01 { return "0.0 EV" }
            return String(format: "%+.1f EV", ev)

        case SonyPropertyCode.whiteBalance.rawValue:
            switch UInt16(truncatingIfNeeded: value) {
            case 0x0002: return "AWB"
            case 0x0004: return "Daylight"
            case 0x8011: return "Shade"
            case 0x8010: return "Cloudy"
            case 0x0006: return "Tungsten"
            case 0x8001: return "Fluor Warm"
            case 0x8002: return "Fluor Cool"
            case 0x8003: return "Fluor Day"
            case 0x8004: return "Fluor Dylt"
            case 0x0007: return "Flash"
            case 0x8012: return "C.Temp"
            case 0x8020: return "Custom 1"
            case 0x8021: return "Custom 2"
            case 0x8022: return "Custom 3"
            default:     return String(format: "0x%04X", UInt16(truncatingIfNeeded: value))
            }

        case SonyPropertyCode.focusMode.rawValue:
            switch UInt16(truncatingIfNeeded: value) {
            case 0x0001: return "MF"
            case 0x0002: return "AF-S"
            case 0x8004: return "AF-C"
            case 0x8005: return "DMF"
            case 0x8006: return "AF-A"
            default:     return String(format: "0x%04X", UInt16(truncatingIfNeeded: value))
            }

        case SonyPropertyCode.focusArea.rawValue:
            switch UInt16(truncatingIfNeeded: value) {
            case 0x0001: return "广域"
            case 0x0002: return "区"
            case 0x0003: return "中间固定"
            case 0x0101: return "点: 小(S)"
            case 0x0102: return "点: 中(M)"
            case 0x0103: return "点: 大(L)"
            case 0x0104: return "扩展点"
            case 0x0105: return "点: 超小(XS)"
            case 0x0106: return "点: XL"
            case 0x0201: return "跟踪: 广域"
            case 0x0202: return "跟踪: 区"
            case 0x0203: return "跟踪: 中间"
            case 0x0204: return "跟踪: 点S"
            case 0x0205: return "跟踪: 点M"
            case 0x0206: return "跟踪: 点L"
            case 0x0207: return "跟踪: 扩展点"
            case 0x0208: return "跟踪: 点XS"
            case 0x0209: return "跟踪: 点XL"
            default:     return String(format: "区域 0x%04X", UInt16(truncatingIfNeeded: value))
            }

        case SonyPropertyCode.driveMode.rawValue:
            let raw = UInt32(truncatingIfNeeded: value)
            switch raw {
            case 0x0000_0001: return "单张拍摄"
            case 0x0001_0001: return "连拍: Hi+"
            case 0x0001_0002: return "连拍: Hi"
            case 0x0001_0003: return "连拍: Mid"
            case 0x0001_0004: return "连拍: Lo"
            case 0x0001_0005: return "单张连拍"
            case 0x0000_8004: return "自拍 10s"
            case 0x0000_8005: return "自拍 2s"
            case 0x0000_8007: return "自拍 5s"
            case 0x0000_8008: return "自拍连拍 10s(3张)"
            case 0x0000_8009: return "自拍连拍 10s(5张)"
            case 0x0000_800C: return "自拍连拍 2s(3张)"
            case 0x0000_800D: return "自拍连拍 2s(5张)"
            case 0x0000_800E: return "自拍连拍 5s(3张)"
            case 0x0000_800F: return "自拍连拍 5s(5张)"
            case 0x0000_8018: return "白平衡包围 Lo"
            case 0x0000_8028: return "白平衡包围 Hi"
            case 0x0000_8019: return "DRO 包围 Lo"
            case 0x0000_8029: return "DRO 包围 Hi"
            case 0x0000_801A: return "对焦包围"
            default:
                // Sony exposure bracketing codes live in 0x83xx / 0x84xx / 0x85xx ranges
                if (raw & 0xFF00) == 0x8300 || (raw & 0xFF00) == 0x8400 || (raw & 0xFF00) == 0x8500 {
                    return "包围曝光"
                }
                return String(format: "其他模式 0x%X", raw)
            }

        case SonyPropertyCode.focusIndication.rawValue:
            switch UInt16(truncatingIfNeeded: value) {
            case 0x0001: return "未合焦"
            case 0x0002: return "已合焦"
            case 0x0003: return "对焦失败"
            case 0x0005: return "正在跟踪"
            case 0x0006: return "合焦(AF-C)"
            default:     return "状态 \(value)"
            }

        case SonyPropertyCode.creativeLook.rawValue, SonyPropertyCode.legacyCreativeStyle.rawValue:
            let raw = UInt16(truncatingIfNeeded: value)
            switch raw {
            case 0x0001: return "ST 标准"
            case 0x0002: return "PT 人像"
            case 0x0003: return "NT 中性"
            case 0x0004: return "VV 鲜明"
            case 0x0005: return "VV2 鲜明2"
            case 0x0006: return "FL 胶片"
            case 0x0007: return "IN 氛围"
            case 0x0008: return "SH 柔和"
            case 0x0009: return "BW 黑白"
            case 0x000A: return "SE 怀旧"
            case 0x000B: return "FL2 胶片2"
            case 0x000C: return "FL3 胶片3"
            case 0x0101...0x0106:
                return "自定义 \(raw - 0x0100)"
            default:
                return String(format: "Look 0x%04X", raw)
            }

        case SonyPropertyCode.pictureProfile.rawValue:
            let raw = UInt16(truncatingIfNeeded: value)
            if raw == 0 { return "关闭" }
            if raw <= 16 { return "PP\(raw)" }
            return String(format: "PP 0x%X", raw)

        default:
            return "\(value)"
        }
    }
}

/// Binary parser and encoder for Sony 0x9209 (GetAllExtDevicePropInfo) and 0x9205 (SetExtDevicePropValue).
enum SonyPropertyCodec {
    private static let ptpStringType: UInt16 = 0xFFFF
    private static let ptpArrayFlag: UInt16 = 0x4000

    static func parseAllProperties(from data: Data) -> [UInt16: SonyDeviceProperty] {
        var r = PTPBinaryReader(data: data)
        guard let count = try? r.readUInt64(), count <= 2048 else {
            return [:]
        }
        var result: [UInt16: SonyDeviceProperty] = [:]
        result.reserveCapacity(Int(count))

        for _ in 0..<count {
            guard
                let code = try? r.readUInt16(),
                let dataType = try? r.readUInt16(),
                let writableByte = try? r.readUInt8(),
                let enabledByte = try? r.readUInt8(),
                let _ = readValue(&r, type: dataType), // default
                let current = readValue(&r, type: dataType),
                let form = try? r.readUInt8()
            else {
                break
            }

            var settable: [Int64] = []
            var truncated = false
            switch form {
            case 1: // range: min, max, step
                if readValue(&r, type: dataType) == nil ||
                   readValue(&r, type: dataType) == nil ||
                   readValue(&r, type: dataType) == nil {
                    truncated = true
                }
            case 2: // enum: settable[], readable[]
                guard let setCount = try? r.readUInt16(), setCount <= 2048 else {
                    truncated = true
                    break
                }
                settable.reserveCapacity(Int(setCount))
                for _ in 0..<setCount {
                    guard let v = readValue(&r, type: dataType) else {
                        truncated = true
                        break
                    }
                    settable.append(v.intVal)
                }
                if truncated { break }
                guard let readCount = try? r.readUInt16(), readCount <= 2048 else {
                    truncated = true
                    break
                }
                for _ in 0..<readCount {
                    if readValue(&r, type: dataType) == nil {
                        truncated = true
                        break
                    }
                }
            default:
                break
            }
            if truncated { break }

            result[code] = SonyDeviceProperty(
                code: code,
                dataType: dataType,
                writable: writableByte != 0,
                enabled: enabledByte,
                currentInt: current.intVal,
                currentString: current.strVal,
                settableValues: settable
            )
        }
        return result
    }

    static func encodeScalar(dataType: UInt16, value: Int64) -> Data? {
        var out = Data()
        switch dataType {
        case 1, 2:
            out.append(UInt8(truncatingIfNeeded: value))
        case 3, 4:
            out.appendLE(UInt16(truncatingIfNeeded: value))
        case 5, 6:
            out.appendLE(UInt32(truncatingIfNeeded: value))
        case 7, 8:
            out.appendLE(UInt64(truncatingIfNeeded: value))
        default:
            return nil
        }
        return out
    }

    private struct DecodedValue {
        var intVal: Int64 = 0
        var strVal: String = ""
    }

    private static func readValue(_ r: inout PTPBinaryReader, type: UInt16) -> DecodedValue? {
        if type == ptpStringType {
            guard let s = try? r.readPTPString() else { return nil }
            return DecodedValue(intVal: 0, strVal: s)
        }
        if (type & ptpArrayFlag) != 0 {
            let elemType = type & ~ptpArrayFlag
            guard let elemSize = scalarSize(elemType),
                  let n = try? r.readUInt32(),
                  n <= 4096,
                  (try? r.readBytes(Int(n) * elemSize)) != nil else {
                return nil
            }
            return DecodedValue()
        }
        if type == 9 || type == 10 {
            guard (try? r.readBytes(16)) != nil else { return nil }
            return DecodedValue()
        }
        guard let scalar = readScalar(&r, type: type) else { return nil }
        return DecodedValue(intVal: scalar, strVal: "")
    }

    private static func scalarSize(_ t: UInt16) -> Int? {
        switch t {
        case 1, 2:  return 1
        case 3, 4:  return 2
        case 5, 6:  return 4
        case 7, 8:  return 8
        case 9, 10: return 16
        default:    return nil
        }
    }

    private static func readScalar(_ r: inout PTPBinaryReader, type: UInt16) -> Int64? {
        switch type {
        case 1:
            guard let v = try? r.readUInt8() else { return nil }
            return Int64(Int8(bitPattern: v))
        case 2:
            guard let v = try? r.readUInt8() else { return nil }
            return Int64(v)
        case 3:
            guard let v = try? r.readUInt16() else { return nil }
            return Int64(Int16(bitPattern: v))
        case 4:
            guard let v = try? r.readUInt16() else { return nil }
            return Int64(v)
        case 5:
            guard let v = try? r.readUInt32() else { return nil }
            return Int64(Int32(bitPattern: v))
        case 6:
            guard let v = try? r.readUInt32() else { return nil }
            return Int64(v)
        case 7, 8:
            guard let v = try? r.readUInt64() else { return nil }
            return Int64(bitPattern: v)
        default:
            return nil
        }
    }
}
