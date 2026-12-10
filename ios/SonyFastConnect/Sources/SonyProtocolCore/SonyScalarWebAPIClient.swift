import Foundation
import CryptoKit

/// Sony ScalarWebAPI (Camera Remote API over HTTP JSON-RPC) + UPnP ContentDirectory client
/// for Sony α6400 (`ILCE-6400`) and other Imaging Edge Mobile generation cameras
/// (α6100, α6600, α7 III, α7R III, RX100 series, etc.).
public actor SonyScalarWebAPIClient: SonyCameraClient {
    private let dialer: any ByteStreamDialer
    private let urlSession: URLSession

    private var host: String = ""
    private var cameraEndpoint: URL?
    private var avContentEndpoint: URL?
    private var systemEndpoint: URL?
    private var contentDirectoryControlURL: URL?
    private var deviceModel: String = "ILCE-6400"
    private var deviceManufacturer: String = "Sony Corporation"
    private var availableAPIs: Set<String> = []
    private var connected: Bool = false
    private var rpcID: Int = 1
    private var accessMode: CameraAccessMode = .unknown

    // Cached camera-advertised strings per property code -> encoded Int64 value,
    // so setProperty() sends back the exact string the camera expects.
    private var wireValueMap: [UInt16: [Int64: String]] = [:]
    private var mediaURLMap: [UInt32: MediaURLs] = [:]

    private struct MediaURLs: Sendable {
        let thumbURL: URL?
        let screennailURL: URL?
        let originalURL: URL?
    }

    private struct DiscoveredEndpoints {
        var manufacturer: String = "Sony Corporation"
        var model: String = "ILCE-6400"
        var cameraURL: URL?
        var avContentURL: URL?
        var systemURL: URL?
        var contentDirectoryURL: URL?
    }

    public init(
        dialer: any ByteStreamDialer = NWByteStreamDialer(),
        urlSession: URLSession? = nil
    ) {
        self.dialer = dialer
        if let urlSession {
            self.urlSession = urlSession
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 10
            cfg.timeoutIntervalForResource = 60
            cfg.waitsForConnectivity = false
            self.urlSession = URLSession(configuration: cfg)
        }
    }

    // MARK: - Connect / Disconnect

    public func connect(config: CameraConnectionConfig) async throws -> CameraDeviceSummary {
        self.host = config.host
        print("[SonyFastConnect][ScalarWebAPI] Probing \(config.host)...")

        let discovered = try await discoverEndpoints(host: config.host)
        self.deviceManufacturer = discovered.manufacturer
        self.deviceModel = discovered.model
        self.cameraEndpoint = discovered.cameraURL
        self.avContentEndpoint = discovered.avContentURL
        self.systemEndpoint = discovered.systemURL
        self.contentDirectoryControlURL = discovered.contentDirectoryURL

        var firmwareLabel = "ScalarWebAPI"
        if cameraEndpoint != nil {
            if let appInfo = try? await callRPC(service: .camera, method: "getApplicationInfo", params: []),
               let arr = appInfo as? [Any], arr.count >= 2,
               let version = arr[1] as? String, !version.isEmpty {
                firmwareLabel = version
            }

            if let apiResult = try? await callRPC(service: .camera, method: "getAvailableApiList", params: []),
               let outer = apiResult as? [Any],
               let list = outer.first as? [String] {
                self.availableAPIs = Set(list)
            }

            // α6400 / Imaging Edge cameras may require startRecMode before remote shooting & LiveView.
            if availableAPIs.contains("startRecMode") {
                _ = try? await callRPC(service: .camera, method: "startRecMode", params: [])
                try? await Task.sleep(nanoseconds: 250_000_000)
                // Refresh available API list after entering RecMode
                if let apiResult = try? await callRPC(service: .camera, method: "getAvailableApiList", params: []),
                   let outer = apiResult as? [Any],
                   let list = outer.first as? [String] {
                    self.availableAPIs = Set(list)
                }
            }
        }

        // Remote-shoot mode exposes control APIs; `Send to Smartphone` (发送到智能手机) may
        // answer JSON-RPC but only with browsing endpoints, so endpoint presence alone is
        // not enough to call it remote control.
        let remoteAPIs: Set<String> = ["actTakePicture", "actHalfPressShutter", "startLiveview", "startRecMode"]
        let hasRemoteControlAPI = !availableAPIs.isDisjoint(with: remoteAPIs)
        let hasTransferService = (avContentEndpoint != nil || contentDirectoryControlURL != nil)
        let accessMode: CameraAccessMode
        if cameraEndpoint != nil && (hasRemoteControlAPI || (availableAPIs.isEmpty && !hasTransferService)) {
            accessMode = .remoteControl
        } else if hasTransferService {
            accessMode = .transferOnly
        } else {
            accessMode = .unknown
        }
        self.accessMode = accessMode

        self.connected = true
        print("[SonyFastConnect][ScalarWebAPI] Connected to \(deviceModel) (camera=\(cameraEndpoint?.absoluteString ?? "nil"), avContent=\(avContentEndpoint?.absoluteString ?? "nil"))")
        return CameraDeviceSummary(
            manufacturer: deviceManufacturer,
            model: deviceModel,
            firmwareVersion: firmwareLabel,
            sonyProtocolVersion: 100,
            accessMode: accessMode
        )
    }

    public func isSessionAlive() async -> Bool {
        connected
    }

    public func disconnect() async {
        if connected && cameraEndpoint != nil {
            _ = try? await callRPC(service: .camera, method: "stopLiveview", params: [])
        }
        connected = false
        cameraEndpoint = nil
        avContentEndpoint = nil
        systemEndpoint = nil
        contentDirectoryControlURL = nil
        availableAPIs.removeAll()
        accessMode = .unknown
        wireValueMap.removeAll()
        mediaURLMap.removeAll()
    }

    // MARK: - LiveView

    public nonisolated func openLiveViewStream() async throws -> SonyLiveViewStream {
        let lvURL = try await requestLiveViewURL()
        guard let lvHost = lvURL.host else {
            throw PTPIPError.malformedPayload("Invalid ScalarWebAPI LiveView URL: \(lvURL.absoluteString)")
        }
        let port = UInt16(lvURL.port ?? 80)
        let path = lvURL.path.isEmpty ? "/liveview/liveviewstream" : lvURL.path
        let requestPath = lvURL.query.map { "\(path)?\($0)" } ?? path
        let hostHeader = lvURL.port.map { "\(lvHost):\($0)" } ?? lvHost

        print("[SonyFastConnect][ScalarWebAPI][LiveView] Opening \(lvURL.absoluteString)")
        return try await withThrowingTaskGroup(of: SonyLiveViewStream.self) { group in
            group.addTask {
                try await SonyLiveViewStream.open(
                    host: lvHost,
                    localPort: port,
                    requestPath: requestPath,
                    hostHeader: hostHeader,
                    dialer: self.dialer,
                    format: .scalarWebAPI
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 8_000_000_000)
                throw PTPIPError.malformedPayload("LiveView HTTP handshake timed out after 8s")
            }
            let stream = try await group.next()!
            group.cancelAll()
            return stream
        }
    }

    private func requestLiveViewURL() async throws -> URL {
        guard connected, cameraEndpoint != nil else { throw PTPIPError.notConnected }
        let result = try await callRPC(service: .camera, method: "startLiveview", params: [])
        guard let arr = result as? [Any],
              let urlStr = arr.first as? String,
              let url = URL(string: urlStr) else {
            throw PTPIPError.malformedPayload("startLiveview did not return a valid URL")
        }
        return url
    }

    // MARK: - Shutter / AF / Video

    public func triggerSingleShutter() async throws {
        guard connected, cameraEndpoint != nil else { throw PTPIPError.notConnected }
        // Single-shot capture; never auto-retry on failure.
        _ = try await callRPC(service: .camera, method: "actTakePicture", params: [])
    }

    public func triggerAutofocus() async throws -> AutofocusResult {
        guard connected, cameraEndpoint != nil else { throw PTPIPError.notConnected }
        _ = try await callRPC(service: .camera, method: "actHalfPressShutter", params: [])
        defer {
            Task { [self] in
                _ = try? await self.callRPC(service: .camera, method: "cancelHalfPressShutter", params: [])
            }
        }
        try await Task.sleep(nanoseconds: 350_000_000)
        if let events = try? await fetchEventArray() {
            for case let dict as [String: Any] in events {
                if dict["type"] as? String == "focusStatus",
                   let status = dict["focusStatus"] as? String {
                    switch status {
                    case "Focused":  return .focused
                    case "Failed":   return .failed
                    case "Focusing": return .tracking
                    default:         break
                    }
                }
            }
        }
        return .focused
    }

    public func touchFocus(normalizedX: Double, normalizedY: Double) async throws -> AutofocusResult {
        guard connected, cameraEndpoint != nil else { throw PTPIPError.notConnected }
        let xPct = max(0.0, min(100.0, normalizedX * 100.0))
        let yPct = max(0.0, min(100.0, normalizedY * 100.0))
        let result = try await callRPC(service: .camera, method: "setTouchAFPosition", params: [xPct, yPct])
        if let arr = result as? [Any], arr.count >= 2,
           let info = arr[1] as? [String: Any],
           let ok = info["AFResult"] as? Bool {
            return ok ? .focused : .failed
        }
        return .focused
    }

    public func adjustManualFocus(steps: Int16) async throws {
        throw PTPIPError.malformedPayload("α6400 Wi-Fi 协议不支持远程步进手动对焦，请使用镜头对焦环或点击画面自动对焦")
    }

    public func toggleMovieRecording() async throws {
        guard connected, cameraEndpoint != nil else { throw PTPIPError.notConnected }
        let events = (try? await fetchEventArray()) ?? []
        var cameraStatus = ""
        var shootMode = ""
        for case let dict as [String: Any] in events {
            if dict["type"] as? String == "cameraStatus", let s = dict["cameraStatus"] as? String {
                cameraStatus = s
            } else if dict["type"] as? String == "shootMode", let m = dict["currentShootMode"] as? String {
                shootMode = m
            }
        }

        if cameraStatus == "MovieRecording" {
            _ = try await callRPC(service: .camera, method: "stopMovieRec", params: [])
        } else {
            if shootMode != "movie" && availableAPIs.contains("setShootMode") {
                _ = try? await callRPC(service: .camera, method: "setShootMode", params: ["movie"])
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            _ = try await callRPC(service: .camera, method: "startMovieRec", params: [])
        }
    }

    // MARK: - Shooting Parameters (getEvent -> SonyDeviceProperty)

    public func fetchProperties() async throws -> [UInt16: SonyDeviceProperty] {
        guard connected, cameraEndpoint != nil else { return [:] }
        let events = try await fetchEventArray()
        var props: [UInt16: SonyDeviceProperty] = [:]

        for case let dict as [String: Any] in events {
            guard let type = dict["type"] as? String else { continue }
            switch type {
            case "fNumber":
                if let currentStr = dict["currentFNumber"] as? String {
                    let candidates = (dict["fNumberCandidates"] as? [String]) ?? []
                    let curVal = Self.encodeFNumber(currentStr)
                    var map: [Int64: String] = [curVal: currentStr]
                    var settable: [Int64] = []
                    for c in candidates {
                        let v = Self.encodeFNumber(c)
                        map[v] = c
                        settable.append(v)
                    }
                    wireValueMap[SonyPropertyCode.fNumber.rawValue] = map
                    props[SonyPropertyCode.fNumber.rawValue] = SonyDeviceProperty(
                        code: SonyPropertyCode.fNumber.rawValue,
                        dataType: 0x0004,
                        writable: !settable.isEmpty,
                        enabled: settable.isEmpty ? 0 : 1,
                        currentInt: curVal,
                        currentString: "",
                        settableValues: settable
                    )
                }

            case "shutterSpeed":
                if let currentStr = dict["currentShutterSpeed"] as? String {
                    let candidates = (dict["shutterSpeedCandidates"] as? [String]) ?? []
                    let curVal = Self.encodeShutterSpeed(currentStr)
                    var map: [Int64: String] = [curVal: currentStr]
                    var settable: [Int64] = []
                    for c in candidates {
                        let v = Self.encodeShutterSpeed(c)
                        map[v] = c
                        settable.append(v)
                    }
                    wireValueMap[SonyPropertyCode.shutterSpeed.rawValue] = map
                    props[SonyPropertyCode.shutterSpeed.rawValue] = SonyDeviceProperty(
                        code: SonyPropertyCode.shutterSpeed.rawValue,
                        dataType: 0x0006,
                        writable: !settable.isEmpty,
                        enabled: settable.isEmpty ? 0 : 1,
                        currentInt: curVal,
                        currentString: "",
                        settableValues: settable
                    )
                }

            case "isoSpeedRate":
                if let currentStr = dict["currentIsoSpeedRate"] as? String {
                    let candidates = (dict["isoSpeedRateCandidates"] as? [String]) ?? []
                    let curVal = Self.encodeISO(currentStr)
                    var map: [Int64: String] = [curVal: currentStr]
                    var settable: [Int64] = []
                    for c in candidates {
                        let v = Self.encodeISO(c)
                        map[v] = c
                        settable.append(v)
                    }
                    wireValueMap[SonyPropertyCode.iso.rawValue] = map
                    props[SonyPropertyCode.iso.rawValue] = SonyDeviceProperty(
                        code: SonyPropertyCode.iso.rawValue,
                        dataType: 0x0006,
                        writable: !settable.isEmpty,
                        enabled: settable.isEmpty ? 0 : 1,
                        currentInt: curVal,
                        currentString: "",
                        settableValues: settable
                    )
                }

            case "exposureCompensation":
                if let currentIdx = dict["currentExposureCompensation"] as? Int,
                   let maxIdx = dict["maxExposureCompensation"] as? Int,
                   let minIdx = dict["minExposureCompensation"] as? Int {
                    // stepIndexOfExposureCompensation: 1 => 1/3 EV (333 milli-EV), 2 => 1/2 EV (500 milli-EV)
                    let stepDef = (dict["stepIndexOfExposureCompensation"] as? Int) ?? 1
                    let milliPerStep = stepDef == 2 ? 500 : 333
                    let curVal = Int64(currentIdx * milliPerStep)
                    var map: [Int64: String] = [:]
                    var settable: [Int64] = []
                    if minIdx <= maxIdx {
                        for idx in minIdx...maxIdx {
                            let v = Int64(idx * milliPerStep)
                            map[v] = "\(idx)"
                            settable.append(v)
                        }
                    }
                    wireValueMap[SonyPropertyCode.exposureBias.rawValue] = map
                    props[SonyPropertyCode.exposureBias.rawValue] = SonyDeviceProperty(
                        code: SonyPropertyCode.exposureBias.rawValue,
                        dataType: 0x0003,
                        writable: !settable.isEmpty,
                        enabled: settable.isEmpty ? 0 : 1,
                        currentInt: curVal,
                        currentString: "",
                        settableValues: settable
                    )
                }

            case "whiteBalance":
                if let currentMode = dict["currentWhiteBalanceMode"] as? String {
                    let curVal = Self.encodeWhiteBalance(currentMode)
                    // ScalarWebAPI getEvent does not always list WB candidates inline; fetch lazily or provide standard modes
                    let defaults = ["Auto WB", "Daylight", "Shade", "Cloudy", "Incandescent", "Fluorescent: Warm White", "Flash"]
                    var map: [Int64: String] = [curVal: currentMode]
                    var settable: [Int64] = []
                    for c in defaults {
                        let v = Self.encodeWhiteBalance(c)
                        map[v] = c
                        settable.append(v)
                    }
                    wireValueMap[SonyPropertyCode.whiteBalance.rawValue] = map
                    props[SonyPropertyCode.whiteBalance.rawValue] = SonyDeviceProperty(
                        code: SonyPropertyCode.whiteBalance.rawValue,
                        dataType: 0x0004,
                        writable: true,
                        enabled: 1,
                        currentInt: curVal,
                        currentString: "",
                        settableValues: settable
                    )
                }

            case "focusMode":
                if let currentStr = dict["currentFocusMode"] as? String {
                    let candidates = (dict["focusModeCandidates"] as? [String]) ?? []
                    let curVal = Self.encodeFocusMode(currentStr)
                    var map: [Int64: String] = [curVal: currentStr]
                    var settable: [Int64] = []
                    for c in candidates {
                        let v = Self.encodeFocusMode(c)
                        map[v] = c
                        settable.append(v)
                    }
                    wireValueMap[SonyPropertyCode.focusMode.rawValue] = map
                    props[SonyPropertyCode.focusMode.rawValue] = SonyDeviceProperty(
                        code: SonyPropertyCode.focusMode.rawValue,
                        dataType: 0x0004,
                        writable: !settable.isEmpty,
                        enabled: settable.isEmpty ? 0 : 1,
                        currentInt: curVal,
                        currentString: "",
                        settableValues: settable
                    )
                }

            case "batteryInfo":
                if let list = dict["batteryInfo"] as? [[String: Any]],
                   let first = list.first,
                   let numerator = first["levelNumer"] as? Int,
                   let denom = first["levelDenom"] as? Int, denom > 0 {
                    let pct = Int64((numerator * 100) / denom)
                    props[SonyPropertyCode.batteryLevel.rawValue] = SonyDeviceProperty(
                        code: SonyPropertyCode.batteryLevel.rawValue,
                        dataType: 0x0002,
                        writable: false,
                        enabled: 1,
                        currentInt: pct,
                        currentString: "",
                        settableValues: []
                    )
                }

            default:
                break
            }
        }

        return props
    }

    public func setProperty(code: UInt16, dataType: UInt16, value: Int64) async throws {
        guard connected, cameraEndpoint != nil else { throw PTPIPError.notConnected }
        let wire = wireValueMap[code]?[value]

        switch code {
        case SonyPropertyCode.fNumber.rawValue:
            let str = wire ?? String(format: "%.1f", Double(value) / 100.0)
            _ = try await callRPC(service: .camera, method: "setFNumber", params: [str])

        case SonyPropertyCode.shutterSpeed.rawValue:
            let str = wire ?? SonyDeviceProperty.format(code: code, value: value)
            _ = try await callRPC(service: .camera, method: "setShutterSpeed", params: [str])

        case SonyPropertyCode.iso.rawValue:
            let str = wire ?? (value == 0x00FF_FFFF ? "AUTO" : "\(value)")
            _ = try await callRPC(service: .camera, method: "setIsoSpeedRate", params: [str])

        case SonyPropertyCode.exposureBias.rawValue:
            let idx = Int(wire ?? "") ?? Int((Double(value) / 333.0).rounded())
            _ = try await callRPC(service: .camera, method: "setExposureCompensation", params: [idx])

        case SonyPropertyCode.whiteBalance.rawValue:
            let mode = wire ?? "Auto WB"
            _ = try await callRPC(service: .camera, method: "setWhiteBalance", params: [mode, false, 0])

        case SonyPropertyCode.focusMode.rawValue:
            let mode = wire ?? SonyDeviceProperty.format(code: code, value: value)
            _ = try await callRPC(service: .camera, method: "setFocusMode", params: [mode])

        default:
            throw PTPIPError.malformedPayload("α6400 暂不支持通过 Wi-Fi 修改该参数 (0x\(String(code, radix: 16)))")
        }
    }

    // MARK: - Media Listing & Downloads (avContent + UPnP ContentDirectory fallback)

    public func listContents(slot: UInt32?) async throws -> [CameraMediaItem] {
        guard connected else { throw PTPIPError.notConnected }
        mediaURLMap.removeAll()

        // 1. Try ScalarWebAPI avContent service if exposed by the camera
        if avContentEndpoint != nil {
            if let items = try? await listContentsViaAVContent(), !items.isEmpty {
                return items
            }
        }

        // 2. Fallback: UPnP ContentDirectory SOAP Browse (used by α6400 "Send to Smartphone" mode)
        if let cdURL = contentDirectoryControlURL {
            let items = try await listContentsViaUPnP(controlURL: cdURL)
            if !items.isEmpty {
                return items
            }
        }

        return []
    }

    public func fetchThumbnail(item: CameraMediaItem) async throws -> Data {
        guard let urls = mediaURLMap[item.id],
              let target = urls.thumbURL ?? urls.screennailURL ?? urls.originalURL else {
            throw PTPIPError.malformedPayload("No thumbnail URL for \(item.cameraPath)")
        }
        return try await downloadData(from: target)
    }

    public func fetchScreennail(item: CameraMediaItem) async throws -> Data {
        guard let urls = mediaURLMap[item.id],
              let target = urls.screennailURL ?? urls.originalURL ?? urls.thumbURL else {
            throw PTPIPError.malformedPayload("No screennail URL for \(item.cameraPath)")
        }
        return try await downloadData(from: target)
    }

    public func downloadJPEG(item: CameraMediaItem, destinationURL: URL) async throws -> String {
        try await downloadOriginal(item: item, destinationURL: destinationURL)
    }

    public func downloadOriginal(item: CameraMediaItem, destinationURL: URL) async throws -> String {
        guard let urls = mediaURLMap[item.id],
              let target = urls.originalURL ?? urls.screennailURL else {
            throw PTPIPError.malformedPayload("No download URL for \(item.cameraPath)")
        }
        let data = try await downloadData(from: target)
        let partURL = destinationURL.appendingPathExtension("part")
        try data.write(to: partURL, options: .atomic)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: partURL, to: destinationURL)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Private: avContent & UPnP ContentDirectory

    private func listContentsViaAVContent() async throws -> [CameraMediaItem] {
        // Listing switches the camera to Contents Transfer, which disables remote shooting.
        // Remember that we changed it and restore the remote function afterwards.
        let switched = await switchCameraFunction(to: "Contents Transfer")
        do {
            let items = try await fetchContentsViaAVContent()
            if switched { await restoreRemoteShootingFunction() }
            return items
        } catch {
            if switched { await restoreRemoteShootingFunction() }
            throw error
        }
    }

    private func fetchContentsViaAVContent() async throws -> [CameraMediaItem] {
        let sourcesResult = try await callRPC(
            service: .avContent,
            method: "getSourceList",
            params: [["scheme": "storage"]]
        )
        var sourceURI = "storage:memoryCard1"
        if let outer = sourcesResult as? [Any],
           let list = outer.first as? [[String: Any]],
           let first = list.first?["source"] as? String {
            sourceURI = first
        }

        var items: [CameraMediaItem] = []
        var startIdx = 0
        let pageSize = 50
        let isoParser = ISO8601DateFormatter()

        for _ in 0..<10 {
            let params: [[String: Any]] = [[
                "uri": sourceURI,
                "stIdx": startIdx,
                "cnt": pageSize,
                "view": "flat",
                "sort": "descending"
            ]]
            let res = try await callRPC(service: .avContent, method: "getContentList", params: params, version: "1.3")
            guard let outer = res as? [Any],
                  let entries = outer.first as? [[String: Any]],
                  !entries.isEmpty else {
                break
            }

            for entry in entries {
                guard let content = entry["content"] as? [String: Any] else { continue }
                let originals = (content["original"] as? [[String: Any]]) ?? []
                let origURLStr = originals.first?["url"] as? String
                let fileName = (originals.first?["fileName"] as? String)
                    ?? (entry["title"] as? String)
                    ?? "DSC_\(items.count + 1).JPG"
                let smallURL = (content["smallUrl"] as? String).flatMap(URL.init(string:))
                let largeURL = (content["largeUrl"] as? String).flatMap(URL.init(string:))
                let origURL = origURLStr.flatMap(URL.init(string:))
                guard origURL != nil || largeURL != nil else { continue }

                let createdAt = (entry["createdTime"] as? String).flatMap { isoParser.date(from: $0) }
                let id = UInt32(items.count + 1)
                mediaURLMap[id] = MediaURLs(thumbURL: smallURL, screennailURL: largeURL, originalURL: origURL)
                items.append(CameraMediaItem(
                    id: id,
                    slot: 1,
                    fileID: UInt16(truncatingIfNeeded: id),
                    cameraPath: "/\(fileName)",
                    sizeBytes: 0,
                    createdAt: createdAt
                ))
            }

            if entries.count < pageSize { break }
            startIdx += entries.count
        }
        return items
    }

    @discardableResult
    private func switchCameraFunction(to function: String) async -> Bool {
        guard availableAPIs.contains("setCameraFunction") else { return false }
        do {
            _ = try await callRPC(service: .camera, method: "setCameraFunction", params: [function])
            try? await Task.sleep(nanoseconds: 300_000_000)
            return true
        } catch {
            return false
        }
    }

    /// Restores remote shooting after a Contents Transfer listing so shutter/AF/LiveView keep working.
    private func restoreRemoteShootingFunction() async {
        guard accessMode == .remoteControl else { return }
        _ = try? await callRPC(service: .camera, method: "setCameraFunction", params: ["Remote Shooting"])
        try? await Task.sleep(nanoseconds: 200_000_000)
        await refreshAvailableAPIs()
    }

    private func refreshAvailableAPIs() async {
        if let apiResult = try? await callRPC(service: .camera, method: "getAvailableApiList", params: []),
           let outer = apiResult as? [Any],
           let list = outer.first as? [String] {
            availableAPIs = Set(list)
        }
    }

    private func listContentsViaUPnP(controlURL: URL) async throws -> [CameraMediaItem] {
        let rootXML = try await soapBrowse(controlURL: controlURL, objectID: "0", startIndex: 0, count: 50)
        // Extract container IDs (dates) or direct items
        var items: [CameraMediaItem] = []
        let containerIDs = Self.extractXMLAttributeValues(in: rootXML, tag: "container", attribute: "id")
        if containerIDs.isEmpty {
            parseDIDLItems(from: rootXML, into: &items)
        } else {
            for cid in containerIDs.prefix(15) {
                if let subXML = try? await soapBrowse(controlURL: controlURL, objectID: cid, startIndex: 0, count: 100) {
                    parseDIDLItems(from: subXML, into: &items)
                }
            }
        }
        return items
    }

    private func soapBrowse(controlURL: URL, objectID: String, startIndex: Int, count: Int) async throws -> String {
        let soapBody = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:Browse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
              <ObjectID>\(objectID)</ObjectID>
              <BrowseFlag>BrowseDirectChildren</BrowseFlag>
              <Filter>*</Filter>
              <StartingIndex>\(startIndex)</StartingIndex>
              <RequestedCount>\(count)</RequestedCount>
              <SortCriteria></SortCriteria>
            </u:Browse>
          </s:Body>
        </s:Envelope>
        """
        var req = URLRequest(url: controlURL)
        req.httpMethod = "POST"
        req.httpBody = Data(soapBody.utf8)
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:ContentDirectory:1#Browse\"", forHTTPHeaderField: "SOAPACTION")
        let (data, _) = try await urlSession.data(for: req)
        let raw = String(data: data, encoding: .utf8) ?? ""
        return raw
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
    }

    private func parseDIDLItems(from xml: String, into items: inout [CameraMediaItem]) {
        let blocks = xml.components(separatedBy: "<item ")
        for block in blocks.dropFirst() {
            let title = Self.extractXMLTag(in: block, tag: "dc:title") ?? "DSC_\(items.count + 1).JPG"
            let resURLs = Self.extractAllXMLTags(in: block, tag: "res").compactMap(URL.init(string:))
            guard !resURLs.isEmpty else { continue }
            let origURL = resURLs.first { $0.absoluteString.contains("ORG") || $0.absoluteString.contains("LRG") } ?? resURLs.first
            let screenURL = resURLs.first { $0.absoluteString.contains("LRG") || $0.absoluteString.contains("SM") } ?? origURL
            let thumbURL = resURLs.first { $0.absoluteString.contains("TN") || $0.absoluteString.contains("SM") } ?? screenURL

            let id = UInt32(items.count + 1)
            mediaURLMap[id] = MediaURLs(thumbURL: thumbURL, screennailURL: screenURL, originalURL: origURL)
            let name = title.contains(".") ? title : "\(title).JPG"
            items.append(CameraMediaItem(
                id: id,
                slot: 1,
                fileID: UInt16(truncatingIfNeeded: id),
                cameraPath: "/\(name)",
                sizeBytes: 0,
                createdAt: nil
            ))
        }
    }

    // MARK: - Private: Endpoint Discovery & JSON-RPC

    private enum RPCService {
        case camera
        case avContent
        case system
    }

    private func discoverEndpoints(host: String) async throws -> DiscoveredEndpoints {
        var result = DiscoveredEndpoints()

        // 1. Try common Sony UPnP device description XML URLs
        let ddCandidates = [
            "http://\(host):64321/dd.xml",
            "http://\(host):64321/DmsRmtDesc.xml",
            "http://\(host):61000/scalarwebapi_dd.xml",
            "http://\(host):8080/dd.xml"
        ]

        for urlStr in ddCandidates {
            guard let url = URL(string: urlStr) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 2.5
            guard let (data, resp) = try? await urlSession.data(for: req),
                  let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let xml = String(data: data, encoding: .utf8), !xml.isEmpty else {
                continue
            }

            if let model = Self.extractXMLTag(in: xml, tag: "modelName"), !model.isEmpty {
                result.model = model
            }
            if let mfr = Self.extractXMLTag(in: xml, tag: "manufacturer"), !mfr.isEmpty {
                result.manufacturer = mfr
            }

            // Parse ScalarWebAPI service entries
            let serviceBlocks = xml.components(separatedBy: "<av:X_ScalarWebAPI_Service>")
            for block in serviceBlocks.dropFirst() {
                let svcType = Self.extractXMLTag(in: block, tag: "av:X_ScalarWebAPI_ServiceType") ?? ""
                let baseURLStr = Self.extractXMLTag(in: block, tag: "av:X_ScalarWebAPI_ActionList_URL") ?? ""
                guard !svcType.isEmpty, !baseURLStr.isEmpty else { continue }
                let trimmedBase = baseURLStr.hasSuffix("/") ? String(baseURLStr.dropLast()) : baseURLStr
                let fullURL = URL(string: "\(trimmedBase)/\(svcType)")
                switch svcType {
                case "camera":    result.cameraURL = fullURL
                case "avContent": result.avContentURL = fullURL
                case "system":    result.systemURL = fullURL
                default:          break
                }
            }

            // Parse UPnP ContentDirectory controlURL
            if xml.contains("ContentDirectory:1"),
               let cdBlock = xml.components(separatedBy: "ContentDirectory:1").dropFirst().first,
               let ctrlPath = Self.extractXMLTag(in: cdBlock, tag: "controlURL"),
               let base = URL(string: "http://\(host):\(url.port ?? 64321)") {
                result.contentDirectoryURL = URL(string: ctrlPath, relativeTo: base)?.absoluteURL
            }

            if result.cameraURL != nil || result.avContentURL != nil || result.contentDirectoryURL != nil {
                break
            }
        }

        // 2. Direct fallback probes on ports 8080 and 10000 if dd.xml didn't list camera endpoint
        if result.cameraURL == nil {
            for port in [8080, 10000] {
                guard let url = URL(string: "http://\(host):\(port)/sony/camera") else { continue }
                if await probeCameraJSONRPC(url: url) {
                    result.cameraURL = url
                    result.avContentURL = URL(string: "http://\(host):\(port)/sony/avContent")
                    result.systemURL = URL(string: "http://\(host):\(port)/sony/system")
                    break
                }
            }
        }

        guard result.cameraURL != nil || result.avContentURL != nil || result.contentDirectoryURL != nil else {
            throw PTPIPError.malformedPayload("未在 \(host) 发现 Sony ScalarWebAPI / UPnP 服务，请确认 α6400 已开启「使用智能手机控制」并连接相机 Wi-Fi")
        }
        return result
    }

    private func probeCameraJSONRPC(url: URL) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 2.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"method":"getAvailableApiList","params":[],"id":1,"version":"1.0"}"#.utf8)
        guard let (data, resp) = try? await urlSession.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = json["result"] as? [Any] else {
            return false
        }
        // A JSON-RPC error reply (for example "Not Available Now") is not proof that the
        // camera service supports remote control. Require the advertised API list to include
        // a remote-shooting method; an empty/unknown shape keeps the legacy behavior.
        guard let list = result.first as? [String], !list.isEmpty else { return false }
        let remoteAPIs: Set<String> = ["actTakePicture", "actHalfPressShutter", "startLiveview", "startRecMode"]
        return !Set(list).isDisjoint(with: remoteAPIs)
    }

    private func fetchEventArray() async throws -> [Any] {
        // Try getEvent v1.3 first (includes focusStatus & more fields on α6400), fallback to v1.0
        if let res = try? await callRPC(service: .camera, method: "getEvent", params: [false], version: "1.3"),
           let arr = res as? [Any] {
            return arr
        }
        let res = try await callRPC(service: .camera, method: "getEvent", params: [false], version: "1.0")
        return (res as? [Any]) ?? []
    }

    @discardableResult
    private func callRPC(
        service: RPCService,
        method: String,
        params: [Any],
        version: String = "1.0"
    ) async throws -> Any {
        let targetURL: URL?
        switch service {
        case .camera:    targetURL = cameraEndpoint
        case .avContent: targetURL = avContentEndpoint
        case .system:    targetURL = systemEndpoint
        }
        guard let url = targetURL else {
            throw PTPIPError.notConnected
        }

        let id = rpcID
        rpcID += 1

        let payload: [String: Any] = [
            "method": method,
            "params": params,
            "id": id,
            "version": version
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, resp) = try await urlSession.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw PTPIPError.malformedPayload("ScalarWebAPI HTTP \(http.statusCode) on \(method)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PTPIPError.malformedPayload("Invalid JSON from ScalarWebAPI \(method)")
        }
        if let err = json["error"] as? [Any], err.count >= 2 {
            let code = (err[0] as? Int) ?? -1
            let msg = (err[1] as? String) ?? "unknown"
            throw PTPIPError.malformedPayload("Sony API \(method) 错误 (\(code)): \(msg)")
        }
        return json["result"] ?? []
    }

    private func downloadData(from url: URL) async throws -> Data {
        let (data, resp) = try await urlSession.data(from: url)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw PTPIPError.malformedPayload("HTTP \(http.statusCode) downloading \(url.lastPathComponent)")
        }
        return data
    }

    // MARK: - Wire Format Encoders (ScalarWebAPI String -> SonyPropertyCodec Int64)

    static func encodeFNumber(_ str: String) -> Int64 {
        let cleaned = str.replacingOccurrences(of: "F", with: "").trimmingCharacters(in: .whitespaces)
        guard let d = Double(cleaned) else { return 0 }
        return Int64((d * 100.0).rounded())
    }

    static func encodeShutterSpeed(_ str: String) -> Int64 {
        let s = str.trimmingCharacters(in: .whitespaces)
        if s.uppercased() == "BULB" { return 0 }
        if s.contains("/") {
            let parts = s.split(separator: "/")
            if parts.count == 2,
               let num = UInt32(parts[0]),
               let den = UInt32(parts[1]) {
                return Int64((num << 16) | (den & 0xFFFF))
            }
        }
        let cleaned = s.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "s", with: "")
        if let sec = Double(cleaned) {
            let num = UInt32((sec * 10.0).rounded())
            return Int64((num << 16) | 10)
        }
        return 0
    }

    static func encodeISO(_ str: String) -> Int64 {
        let upper = str.uppercased().trimmingCharacters(in: .whitespaces)
        if upper.contains("AUTO") { return 0x00FF_FFFF }
        let digits = upper.filter(\.isNumber)
        return Int64(digits) ?? 0
    }

    static func encodeWhiteBalance(_ str: String) -> Int64 {
        let lower = str.lowercased()
        if lower.contains("auto")         { return 0x0002 }
        if lower.contains("daylight")     { return 0x0004 }
        if lower.contains("shade")        { return 0x8011 }
        if lower.contains("cloudy")       { return 0x8010 }
        if lower.contains("incandescent") { return 0x0006 }
        if lower.contains("warm")         { return 0x8001 }
        if lower.contains("cool")         { return 0x8002 }
        if lower.contains("day white")    { return 0x8003 }
        if lower.contains("fluorescent")  { return 0x0005 }
        if lower.contains("flash")        { return 0x0007 }
        if lower.contains("color temp")   { return 0x8012 }
        return 0x0002
    }

    static func encodeFocusMode(_ str: String) -> Int64 {
        switch str.uppercased() {
        case "MF":   return 0x0001
        case "AF-S": return 0x0002
        case "AF-C": return 0x8004
        case "DMF":  return 0x8005
        case "AF-A": return 0x8006
        default:     return 0x0002
        }
    }

    // MARK: - Lightweight XML Parsing Helpers

    static func extractXMLTag(in xml: String, tag: String) -> String? {
        guard let openRange = xml.range(of: "<\(tag)") else { return nil }
        guard let gtRange = xml.range(of: ">", range: openRange.upperBound..<xml.endIndex) else { return nil }
        guard let closeRange = xml.range(of: "</\(tag)>", range: gtRange.upperBound..<xml.endIndex) else { return nil }
        return String(xml[gtRange.upperBound..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractAllXMLTags(in xml: String, tag: String) -> [String] {
        var results: [String] = []
        var cursor = xml.startIndex
        while let openRange = xml.range(of: "<\(tag)", range: cursor..<xml.endIndex),
              let gtRange = xml.range(of: ">", range: openRange.upperBound..<xml.endIndex),
              let closeRange = xml.range(of: "</\(tag)>", range: gtRange.upperBound..<xml.endIndex) {
            let val = String(xml[gtRange.upperBound..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty { results.append(val) }
            cursor = closeRange.upperBound
        }
        return results
    }

    static func extractXMLAttributeValues(in xml: String, tag: String, attribute: String) -> [String] {
        var results: [String] = []
        var cursor = xml.startIndex
        while let openRange = xml.range(of: "<\(tag) ", range: cursor..<xml.endIndex),
              let gtRange = xml.range(of: ">", range: openRange.upperBound..<xml.endIndex) {
            let header = String(xml[openRange.upperBound..<gtRange.lowerBound])
            let pattern = "\(attribute)=\""
            if let attrStart = header.range(of: pattern),
               let attrEnd = header.range(of: "\"", range: attrStart.upperBound..<header.endIndex) {
                results.append(String(header[attrStart.upperBound..<attrEnd.lowerBound]))
            }
            cursor = gtRange.upperBound
        }
        return results
    }
}
