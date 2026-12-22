import Foundation
import CryptoKit

/// Sony ScalarWebAPI (Camera Remote API over HTTP JSON-RPC) + UPnP ContentDirectory client
/// for Sony α6400 (`ILCE-6400`) and other Imaging Edge Mobile generation cameras
/// (α6100, α6600, α7 III, α7R III, RX100 series, etc.).
public actor SonyScalarWebAPIClient: SonyCameraClient {
    private let dialer: any ByteStreamDialer
    private let urlSession: URLSession
    private let downloadSession: URLSession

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
    private var keepaliveTask: Task<Void, Never>?
    private var sessionToken: UInt64 = 0
    private var getEventSupportsV13: Bool = true

    private struct MediaURLs: Sendable {
        let thumbURL: URL?
        let screennailURL: URL?
        let originalURL: URL?
        let videoPreviewURL: URL?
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
            self.downloadSession = urlSession
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 10
            cfg.timeoutIntervalForResource = 60
            cfg.waitsForConnectivity = false
            // Do NOT set allowsCellularAccess = false: when iPhone joins an offline camera Wi-Fi
            // (192.168.122.1 with no internet gateway), iOS keeps cellular as the default path and
            // rejects local requests with NSURLErrorDomain -1009 ("cellular is prohibited").
            self.urlSession = URLSession(configuration: cfg)

            let dlCfg = URLSessionConfiguration.ephemeral
            dlCfg.timeoutIntervalForRequest = 60
            dlCfg.timeoutIntervalForResource = 1800
            dlCfg.waitsForConnectivity = false
            self.downloadSession = URLSession(configuration: dlCfg)
        }
    }

    deinit {
        keepaliveTask?.cancel()
    }

    // MARK: - Connect / Disconnect

    public func connect(config: CameraConnectionConfig) async throws -> CameraDeviceSummary {
        self.host = config.host
        self.sessionToken &+= 1
        self.getEventSupportsV13 = true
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
        print("[SonyFastConnect][ScalarWebAPI] availableAPIs (\(availableAPIs.count)): \(availableAPIs.sorted().joined(separator: ", "))")
        startEventKeepaliveIfNeeded()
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
        keepaliveTask?.cancel()
        keepaliveTask = nil
        sessionToken &+= 1
        getEventSupportsV13 = true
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

    private func markSessionLost(token: UInt64) {
        guard token == sessionToken else { return }
        keepaliveTask?.cancel()
        keepaliveTask = nil
        connected = false
    }

    /// Runs a lightweight non-blocking heartbeat every 5s on `/sony/camera` (instant <20ms round-trip).
    /// Unlike `getEvent(true)` long-polling, this never holds the camera's single polling slot or delays
    /// `startMovieRec` / `actTakePicture` / `setProperty` commands while still keeping α6400 LiveView alive.
    /// Automatically stops and marks the session dead after 3 consecutive failures (e.g. camera powered off or Wi-Fi left).
    private func startEventKeepaliveIfNeeded() {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        guard let url = cameraEndpoint else { return }
        let session = urlSession
        let token = sessionToken
        keepaliveTask = Task.detached(priority: .utility) { [weak self] in
            var reqID = 9000
            var consecutiveFailures = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled || self == nil { break }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 3
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data(#"{"method":"getApplicationInfo","params":[],"id":\#(reqID),"version":"1.0"}"#.utf8)
                reqID += 1
                do {
                    let (_, resp) = try await session.data(for: req)
                    if Task.isCancelled || self == nil { break }
                    if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                        consecutiveFailures = 0
                    } else {
                        consecutiveFailures += 1
                    }
                } catch {
                    if Task.isCancelled || self == nil { break }
                    consecutiveFailures += 1
                }
                if consecutiveFailures >= 3 {
                    await self?.markSessionLost(token: token)
                    break
                }
            }
        }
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
        let result: Any
        if availableAPIs.contains("startLiveviewWithSize"),
           let sized = try? await callRPC(service: .camera, method: "startLiveviewWithSize", params: ["M"]) {
            result = sized
        } else {
            result = try await callRPC(service: .camera, method: "startLiveview", params: [])
        }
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
        do {
            _ = try await callRPC(service: .camera, method: "actTakePicture", params: [])
        } catch {
            if error.localizedDescription.contains("40400") {
                // Inspect camera state via getEvent to pinpoint why α6400 rejected actTakePicture (40400)
                if let events = try? await fetchEventArray() {
                    var camStatus = ""
                    var shootMode = ""
                    var contMode = ""
                    var focusStatus = ""
                    for case let dict as [String: Any] in events {
                        switch dict["type"] as? String {
                        case "cameraStatus":     camStatus = (dict["cameraStatus"] as? String) ?? ""
                        case "shootMode":        shootMode = (dict["currentShootMode"] as? String) ?? ""
                        case "contShootingMode": contMode = (dict["contShootingMode"] as? String) ?? ""
                        case "focusStatus":      focusStatus = (dict["focusStatus"] as? String) ?? ""
                        default: break
                        }
                    }
                    print("[SonyFastConnect][ScalarWebAPI] actTakePicture 40400 state: status=\(camStatus) shootMode=\(shootMode) contMode=\(contMode) focus=\(focusStatus)")
                    if !contMode.isEmpty && contMode != "Single" {
                        throw PTPIPError.malformedPayload("α6400 当前处于「\(contMode)」模式，Wi-Fi 远程快门需切回「单张拍摄」")
                    }
                    if !shootMode.isEmpty && shootMode != "still" {
                        throw PTPIPError.malformedPayload("α6400 当前处于「\(shootMode)」档位，请把模式拨盘切回拍照档（P/A/S/M）")
                    }
                    if focusStatus == "Failed" {
                        throw PTPIPError.malformedPayload("α6400 未合焦（40400），请对准光线充足且距离足够的物体")
                    }
                }
            }
            throw error
        }
    }

    public func triggerAutofocus() async throws -> AutofocusResult {
        guard connected, cameraEndpoint != nil else { throw PTPIPError.notConnected }
        do {
            _ = try await callRPC(service: .camera, method: "actHalfPressShutter", params: [])
        } catch {
            _ = try? await callRPC(service: .camera, method: "cancelHalfPressShutter", params: [])
            if error.localizedDescription.contains("40400") {
                return .failed
            }
            throw error
        }
        try? await Task.sleep(nanoseconds: 350_000_000)
        var afResult: AutofocusResult = .focused
        if let events = try? await fetchEventArray() {
            for case let dict as [String: Any] in events {
                if dict["type"] as? String == "focusStatus",
                   let status = dict["focusStatus"] as? String {
                    switch status {
                    case "Focused":  afResult = .focused
                    case "Failed":   afResult = .failed
                    case "Focusing": afResult = .tracking
                    default:         break
                    }
                }
            }
        }
        _ = try? await callRPC(service: .camera, method: "cancelHalfPressShutter", params: [])
        return afResult
    }

    public func touchFocus(normalizedX: Double, normalizedY: Double) async throws -> AutofocusResult {
        guard connected, cameraEndpoint != nil else { throw PTPIPError.notConnected }
        let xPct = max(0.0, min(100.0, normalizedX * 100.0))
        let yPct = max(0.0, min(100.0, normalizedY * 100.0))
        // α6400 Embedded Smart Remote may not expose or permit setTouchAFPosition depending on focus mode;
        // try setTouchAFPosition when advertised, otherwise gracefully fall back to standard half-press AF.
        if availableAPIs.contains("setTouchAFPosition"),
           let result = try? await callRPC(service: .camera, method: "setTouchAFPosition", params: [xPct, yPct]) {
            if let arr = result as? [Any], arr.count >= 2,
               let info = arr[1] as? [String: Any],
               let ok = info["AFResult"] as? Bool {
                return ok ? .focused : .failed
            }
            return .focused
        }
        return try await triggerAutofocus()
    }

    public func adjustManualFocus(steps: Int16) async throws {
        throw PTPIPError.malformedPayload("α6400 Wi-Fi 协议不支持远程步进手动对焦，请使用镜头对焦环或点击画面自动对焦")
    }

    public func toggleMovieRecording() async throws {
        guard connected, cameraEndpoint != nil else { throw PTPIPError.notConnected }
        guard availableAPIs.contains("startMovieRec") || availableAPIs.contains("stopMovieRec") else {
            throw PTPIPError.malformedPayload("α6400 当前未开放 Wi-Fi 远程录像（请先将机身顶部拨盘切到「视频」档后重连，或直接按机身 REC 键）")
        }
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

            case "contShootingMode":
                if let currentStr = dict["contShootingMode"] as? String,
                   let curVal = Self.encodeContShootingMode(currentStr) {
                    let candidates = (dict["candidate"] as? [String]) ?? []
                    var map: [Int64: String] = [curVal: currentStr]
                    var settable: [Int64] = []
                    var seenCodes: Set<Int64> = []
                    for c in candidates {
                        guard let v = Self.encodeContShootingMode(c) else { continue }
                        if map[v] == nil { map[v] = c }
                        if seenCodes.insert(v).inserted {
                            settable.append(v)
                        }
                    }
                    wireValueMap[SonyPropertyCode.driveMode.rawValue] = map
                    props[SonyPropertyCode.driveMode.rawValue] = SonyDeviceProperty(
                        code: SonyPropertyCode.driveMode.rawValue,
                        dataType: 0x0006,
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

        case SonyPropertyCode.driveMode.rawValue:
            let mode = wire ?? (value == 0x0000_0001 ? "Single" : "Continuous")
            _ = try await callRPC(service: .camera, method: "setContShootingMode", params: [["contShootingMode": mode]])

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
        guard let urls = mediaURLMap[item.id] else {
            throw PTPIPError.malformedPayload("No thumbnail URL for \(item.cameraPath)")
        }
        let target: URL? = item.isVideoMedia
            ? (urls.thumbURL ?? urls.screennailURL)
            : (urls.thumbURL ?? urls.screennailURL ?? urls.originalURL)
        guard let target else {
            throw PTPIPError.malformedPayload("No thumbnail URL for \(item.cameraPath)")
        }
        return try await downloadData(from: target)
    }

    public func fetchScreennail(item: CameraMediaItem) async throws -> Data {
        guard let urls = mediaURLMap[item.id] else {
            throw PTPIPError.malformedPayload("No screennail URL for \(item.cameraPath)")
        }
        let target: URL? = item.isVideoMedia
            ? (urls.screennailURL ?? urls.thumbURL)
            : (urls.screennailURL ?? urls.originalURL ?? urls.thumbURL)
        guard let target else {
            throw PTPIPError.malformedPayload("No screennail URL for \(item.cameraPath)")
        }
        return try await downloadData(from: target)
    }

    public func videoPreviewStreamURL(item: CameraMediaItem) async -> URL? {
        guard item.isVideoMedia, let urls = mediaURLMap[item.id] else { return nil }
        return urls.videoPreviewURL ?? urls.originalURL
    }

    public func downloadJPEG(item: CameraMediaItem, destinationURL: URL) async throws -> String {
        try await downloadOriginal(item: item, destinationURL: destinationURL)
    }

    public func downloadOriginal(item: CameraMediaItem, destinationURL: URL) async throws -> String {
        guard let urls = mediaURLMap[item.id],
              let target = urls.originalURL ?? urls.screennailURL else {
            throw PTPIPError.malformedPayload("No download URL for \(item.cameraPath)")
        }
        var req = URLRequest(url: target)
        req.timeoutInterval = 60
        let (tempURL, resp) = try await downloadSession.download(for: req)
        var moved = false
        defer {
            if !moved {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw PTPIPError.malformedPayload("HTTP \(http.statusCode) downloading \(target.lastPathComponent)")
        }
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        moved = true

        // Compute SHA256 off-actor so large video files don't block camera RPCs/thumbnails.
        return try await Task.detached(priority: .utility) {
            var hasher = SHA256()
            let fh = try FileHandle(forReadingFrom: destinationURL)
            defer { try? fh.close() }
            while true {
                try Task.checkCancellation()
                let chunk = try fh.read(upToCount: 512 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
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
                let isVid = CameraMediaItem.isVideoPath("/\(fileName)")
                mediaURLMap[id] = MediaURLs(
                    thumbURL: smallURL,
                    screennailURL: largeURL,
                    originalURL: origURL,
                    videoPreviewURL: isVid ? (origURL ?? largeURL) : nil
                )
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
        let startTime = Date()
        var items: [CameraMediaItem] = []
        var seenOrigURLs: Set<String> = []
        var visitedContainers: Set<String> = ["0"]
        var rootContainerSummary: [String] = []
        var photoCount = 0
        var videoCount = 0
        var browsedContainers = 0
        let maxDepth = 3
        let maxContainers = 30
        let timeBudgetSeconds: TimeInterval = 8.0

        let isoFormatter = ISO8601DateFormatter()
        let fallbackFormatter = DateFormatter()
        fallbackFormatter.locale = Locale(identifier: "en_US_POSIX")
        fallbackFormatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"

        // Sony α6400's embedded UPnP server on :64321 is single-threaded — keep requests strictly serial.
        let rootXML = try await soapBrowse(controlURL: controlURL, objectID: "0", startIndex: 0, count: 100)
        browsedContainers += 1
        let rootAdded = parseDIDLItems(
            from: rootXML,
            into: &items,
            seenOrigURLs: &seenOrigURLs,
            isoFormatter: isoFormatter,
            fallbackFormatter: fallbackFormatter
        )
        photoCount += rootAdded.photos
        videoCount += rootAdded.videos

        var queue: [(id: String, depth: Int)] = []
        for block in rootXML.components(separatedBy: "<container ").dropFirst() {
            let title = Self.extractXMLTag(in: block, tag: "dc:title") ?? "?"
            let header = block.split(separator: ">", maxSplits: 1).first.map(String.init) ?? ""
            let cid = Self.extractInlineAttr(in: header, name: "id") ?? ""
            let childCount = Self.extractInlineAttr(in: header, name: "childCount") ?? "?"
            rootContainerSummary.append("\(title)(id=\(cid),n=\(childCount))")
            if childCount == "0" || cid.isEmpty { continue }
            if visitedContainers.insert(cid).inserted {
                queue.append((cid, 1))
            }
        }
        print("[SonyFastConnect][ScalarWebAPI][UPnP] root containers: \(rootContainerSummary)")

        var consecutiveFailures = 0
        while !queue.isEmpty && browsedContainers < maxContainers {
            try Task.checkCancellation()
            if !items.isEmpty && Date().timeIntervalSince(startTime) >= timeBudgetSeconds {
                print("[SonyFastConnect][ScalarWebAPI][UPnP] hit \(timeBudgetSeconds)s budget, returning \(items.count) item(s)")
                break
            }
            let (cid, depth) = queue.removeFirst()
            browsedContainers += 1

            var xml: String
            do {
                xml = try await soapBrowse(controlURL: controlURL, objectID: cid, startIndex: 0, count: 100)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                consecutiveFailures += 1
                if consecutiveFailures >= 3 { break }
                continue
            }
            consecutiveFailures = 0

            // Sony α6400 lists both date folders and items within a day oldest-first.
            // If TotalMatches > NumberReturned, jump straight to the tail page so newest dates/items are never dropped.
            let returned = Int(Self.extractXMLTag(in: xml, tag: "NumberReturned") ?? "") ?? 0
            let total = Int(Self.extractXMLTag(in: xml, tag: "TotalMatches") ?? "") ?? 0
            if total > returned {
                let tailStart = max(0, total - 100)
                if let tailXML = try? await soapBrowse(controlURL: controlURL, objectID: cid, startIndex: tailStart, count: 100) {
                    xml = tailXML
                }
            }

            let added = parseDIDLItems(
                from: xml,
                into: &items,
                seenOrigURLs: &seenOrigURLs,
                isoFormatter: isoFormatter,
                fallbackFormatter: fallbackFormatter
            )
            photoCount += added.photos
            videoCount += added.videos

            if depth < maxDepth {
                var children: [String] = []
                for block in xml.components(separatedBy: "<container ").dropFirst() {
                    let header = block.split(separator: ">", maxSplits: 1).first.map(String.init) ?? ""
                    if Self.extractInlineAttr(in: header, name: "childCount") == "0" { continue }
                    if let childID = Self.extractInlineAttr(in: header, name: "id"), visitedContainers.insert(childID).inserted {
                        children.append(childID)
                    }
                }
                // Reverse so newest date folders are browsed first within the time budget.
                for childID in children.reversed().prefix(25) {
                    queue.append((childID, depth + 1))
                }
            }
        }

        let elapsed = String(format: "%.1f", Date().timeIntervalSince(startTime))
        print("[SonyFastConnect][ScalarWebAPI][UPnP] browsed \(browsedContainers) container(s) in \(elapsed)s, found \(items.count) item(s) (photos=\(photoCount), videos=\(videoCount))")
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
        req.timeoutInterval = 4
        req.httpBody = Data(soapBody.utf8)
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:ContentDirectory:1#Browse\"", forHTTPHeaderField: "SOAPACTION")
        req.setValue("close", forHTTPHeaderField: "Connection")

        let data: Data
        do {
            (data, _) = try await urlSession.data(for: req)
        } catch let err as URLError where err.code == .networkConnectionLost {
            try? await Task.sleep(nanoseconds: 100_000_000)
            (data, _) = try await urlSession.data(for: req)
        }
        let raw = String(data: data, encoding: .utf8) ?? ""
        return raw
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
    }

    @discardableResult
    private func parseDIDLItems(
        from xml: String,
        into items: inout [CameraMediaItem],
        seenOrigURLs: inout Set<String>,
        isoFormatter: ISO8601DateFormatter,
        fallbackFormatter: DateFormatter
    ) -> (photos: Int, videos: Int) {
        var photoCount = 0
        var videoCount = 0

        let blocks = xml.components(separatedBy: "<item ")
        for block in blocks.dropFirst() {
            let upnpClass = Self.extractXMLTag(in: block, tag: "upnp:class")?.lowercased() ?? ""
            let resEntries = Self.extractResEntries(in: block)
            guard !resEntries.isEmpty else { continue }

            let isVideo = upnpClass.contains("videoitem")
                || resEntries.contains { $0.protocolInfo.lowercased().contains("video/") || $0.url.pathExtension.uppercased() == "MP4" || $0.url.pathExtension.uppercased() == "MOV" }

            let origEntry: (protocolInfo: String, size: UInt64, url: URL)?
            let screenEntry: (protocolInfo: String, size: UInt64, url: URL)?
            let thumbEntry: (protocolInfo: String, size: UInt64, url: URL)?
            var videoPreviewEntry: (protocolInfo: String, size: UInt64, url: URL)? = nil

            if isVideo {
                let videoEntries = resEntries.filter { $0.protocolInfo.lowercased().contains("video/") || CameraMediaItem.isVideoPath($0.url.path) }
                let imageEntries = resEntries.filter { $0.protocolInfo.lowercased().contains("image/") || $0.url.pathExtension.uppercased() == "JPG" }
                origEntry = videoEntries.max(by: { $0.size < $1.size }) ?? videoEntries.first
                // Prefer lowest-bitrate / proxy video stream for smooth Wi-Fi low-res playback preview.
                let sizedVideos = videoEntries.filter { $0.size > 0 }
                videoPreviewEntry = videoEntries.first {
                    let s = ($0.protocolInfo + $0.url.absoluteString).uppercased()
                    return s.contains("PRX") || s.contains("SUB") || s.contains("AVC_MP4_BL_L3") || s.contains("_SM")
                } ?? sizedVideos.min(by: { $0.size < $1.size }) ?? videoEntries.last
                thumbEntry = imageEntries.first { $0.protocolInfo.contains("TN") || $0.url.absoluteString.contains("TN") }
                    ?? imageEntries.first { $0.protocolInfo.contains("SM") || $0.url.absoluteString.contains("SM") }
                    ?? imageEntries.first
                screenEntry = imageEntries.first { $0.protocolInfo.contains("LRG") || $0.url.absoluteString.contains("LRG") }
                    ?? thumbEntry
            } else {
                origEntry = resEntries.first { $0.protocolInfo.contains("ORG") || $0.url.absoluteString.contains("ORG") }
                    ?? resEntries.first { $0.protocolInfo.contains("LRG") || $0.url.absoluteString.contains("LRG") }
                    ?? resEntries.max(by: { $0.size < $1.size })
                    ?? resEntries.first
                screenEntry = resEntries.first { $0.protocolInfo.contains("LRG") || $0.url.absoluteString.contains("LRG") }
                    ?? resEntries.first { $0.protocolInfo.contains("SM") || $0.url.absoluteString.contains("SM") }
                    ?? origEntry
                thumbEntry = resEntries.first { $0.protocolInfo.contains("TN") || $0.url.absoluteString.contains("TN") }
                    ?? resEntries.first { $0.protocolInfo.contains("SM") || $0.url.absoluteString.contains("SM") }
                    ?? screenEntry
            }

            if let key = origEntry?.url.absoluteString, !seenOrigURLs.insert(key).inserted {
                continue
            }
            if isVideo { videoCount += 1 } else { photoCount += 1 }

            let rawTitle = Self.extractXMLTag(in: block, tag: "dc:title")
                ?? (isVideo ? "VID_\(items.count + 1).MP4" : "DSC_\(items.count + 1).JPG")
            let name: String
            if rawTitle.contains(".") {
                name = rawTitle
            } else if isVideo {
                let ext = origEntry?.url.pathExtension.uppercased()
                name = "\(rawTitle).\(ext?.isEmpty == false ? ext! : "MP4")"
            } else {
                name = "\(rawTitle).JPG"
            }

            let dateStr = Self.extractXMLTag(in: block, tag: "dc:date")
            let createdAt = dateStr.flatMap { isoFormatter.date(from: $0) ?? fallbackFormatter.date(from: $0) }

            let id = UInt32(items.count + 1)
            mediaURLMap[id] = MediaURLs(
                thumbURL: thumbEntry?.url,
                screennailURL: screenEntry?.url,
                originalURL: origEntry?.url,
                videoPreviewURL: videoPreviewEntry?.url
            )
            items.append(CameraMediaItem(
                id: id,
                slot: 1,
                fileID: UInt16(truncatingIfNeeded: id),
                cameraPath: "/\(name)",
                sizeBytes: origEntry?.size ?? 0,
                createdAt: createdAt
            ))
        }
        return (photoCount, videoCount)
    }

    static func extractResEntries(in xml: String) -> [(protocolInfo: String, size: UInt64, url: URL)] {
        var results: [(protocolInfo: String, size: UInt64, url: URL)] = []
        var cursor = xml.startIndex
        while let openRange = xml.range(of: "<res", range: cursor..<xml.endIndex) {
            guard openRange.upperBound < xml.endIndex else { break }
            let nextChar = xml[openRange.upperBound]
            guard nextChar == " " || nextChar == ">" || nextChar == "\t" || nextChar == "\n" else {
                cursor = openRange.upperBound
                continue
            }
            guard let gtRange = xml.range(of: ">", range: openRange.upperBound..<xml.endIndex) else { break }
            let header = String(xml[openRange.upperBound..<gtRange.lowerBound])
            if header.hasSuffix("/") {
                cursor = gtRange.upperBound
                continue
            }
            guard let closeRange = xml.range(of: "</res>", range: gtRange.upperBound..<xml.endIndex) else { break }
            let urlStr = String(xml[gtRange.upperBound..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: urlStr) {
                let proto = Self.extractInlineAttr(in: header, name: "protocolInfo") ?? ""
                let sizeStr = Self.extractInlineAttr(in: header, name: "size") ?? ""
                let size = UInt64(sizeStr) ?? 0
                results.append((proto, size, url))
            }
            cursor = closeRange.upperBound
        }
        return results
    }

    static func extractInlineAttr(in header: String, name: String) -> String? {
        let pattern = "\(name)=\""
        guard let start = header.range(of: pattern),
              let end = header.range(of: "\"", range: start.upperBound..<header.endIndex) else {
            return nil
        }
        return String(header[start.upperBound..<end.lowerBound])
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

        // 2. Direct fallback probes on ports 8080 and 10000 only if no service was found in dd.xml
        if result.cameraURL == nil && result.contentDirectoryURL == nil {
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
        // Cache v1.3 support so cameras that only support v1.0 never waste an extra round-trip on every command.
        if getEventSupportsV13 {
            do {
                let res = try await callRPC(service: .camera, method: "getEvent", params: [false], version: "1.3")
                if let arr = res as? [Any] {
                    return arr
                }
            } catch {
                let desc = error.localizedDescription
                // Only permanently downgrade to v1.0 on explicit unsupported-version/method JSON-RPC errors (12/14/15).
                if desc.contains("(12)") || desc.contains("(14)") || desc.contains("(15)") {
                    getEventSupportsV13 = false
                }
            }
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
            switch code {
            case 40400:
                throw PTPIPError.malformedPayload("对焦或拍摄失败（40400）：请确认目标未超最近对焦距离、光线充足且机身未处于录像/异常状态")
            case 40401:
                throw PTPIPError.malformedPayload("相机尚未就绪（40401），请稍候重试")
            case 40403:
                throw PTPIPError.malformedPayload("上一张照片仍在写入存储卡（40403），请稍候")
            default:
                throw PTPIPError.malformedPayload("Sony API \(method) 错误 (\(code)): \(msg)")
            }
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

    static func encodeContShootingMode(_ raw: String) -> Int64? {
        switch raw {
        case "Single":                      return 0x0000_0001
        case "Spd Priority Cont.", "Burst": return 0x0001_0001
        case "Continuous":                  return 0x0001_0002
        default:                            return nil
        }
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
