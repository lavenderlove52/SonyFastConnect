import Foundation
import CryptoKit

/// Minimal Step 2 PTP/IP + Sony SDIO client implementing `SonyCameraClient`.
public actor PTPIPSonyCameraClient: SonyCameraClient {
    private let tunnelProvider: any SSHTunnelProviding
    private let dialer: any ByteStreamDialer
    private let friendlyName: String
    private let guid: Data

    private var commandTransport: (any ByteStreamTransport)?
    private var eventTransport: (any ByteStreamTransport)?
    private var eventLoopTask: Task<Void, Never>?
    private var nextTransactionID: UInt32 = 1
    private var sessionOpen = false
    private var transportFailed = false

    // Strict FIFO lock preventing Swift actor reentrancy from interleaving PTP/IP packets on commandTransport.
    private var commandBusy = false
    private var commandWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var controlSequenceBusy = false
    private var lastContinuousS2DownAt: Date?
    private var activeDownloadPaths: [String: [CheckedContinuation<Void, Never>]] = [:]

    private static let maxCommandFrameLength: UInt32 = 16 * 1024 * 1024
    private static let maxEventFrameLength: UInt32 = 1 * 1024 * 1024

    private func acquireCommandLock() async throws {
        try Task.checkCancellation()
        if !commandBusy {
            commandBusy = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                commandWaiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = commandWaiters.firstIndex(where: { $0.id == id }) {
            let entry = commandWaiters.remove(at: idx)
            entry.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseCommandLock() {
        while !commandWaiters.isEmpty {
            let next = commandWaiters.removeFirst()
            next.continuation.resume()
            return
        }
        commandBusy = false
    }

    public init(
        tunnelProvider: any SSHTunnelProviding,
        dialer: any ByteStreamDialer,
        friendlyName: String = "SonyFastConnect-iOS",
        guid: Data = Data(UUID().uuidString.utf8.prefix(16))
    ) {
        self.tunnelProvider = tunnelProvider
        self.dialer = dialer
        self.friendlyName = friendlyName
        self.guid = guid
    }

    public func connect(config: CameraConnectionConfig) async throws -> CameraDeviceSummary {
        await disconnect()
        transportFailed = false

        do {
            return try await performConnect(config: config)
        } catch {
            await disconnect()
        transportFailed = false
            throw error
        }
    }

    private func performConnect(config: CameraConnectionConfig) async throws -> CameraDeviceSummary {
        let localPort = try await tunnelProvider.openForwardChannel(config: config)
        print("[SonyFastConnect][PTP] Dialing local forward 127.0.0.1:\(localPort)...")
        let cmd = try await dialer.dial(host: "127.0.0.1", port: localPort)
        // Shared command channel: never cancel mid-packet because of a cancelled UI task;
        // 25s idle timeout allows A7M5 to finish rebuilding its media DB right after shooting.
        cmd.configure(idleTimeout: 25, cancelOnTaskCancel: false)
        self.commandTransport = cmd

        // 1. Command channel handshake
        print("[SonyFastConnect][PTP] Sending Init_Command_Request...")
        let initCmd = PTPIPCodec.makeInitCommandRequest(guid: guid, friendlyName: friendlyName)
        try await writeFrame(initCmd, to: cmd)
        let initCmdAck = try await readFrame(from: cmd)
        print("[SonyFastConnect][PTP] Received frame type 0x\(String(initCmdAck.type, radix: 16))")
        if initCmdAck.type == PTPIPPacketType.initFail.rawValue {
            var r = PTPBinaryReader(data: initCmdAck.payload)
            let reason = (try? r.readUInt32()) ?? 0
            throw PTPIPError.initFailed(reason: reason)
        }
        guard initCmdAck.type == PTPIPPacketType.initCommandAck.rawValue else {
            throw PTPIPError.unexpectedPacketType(
                expected: PTPIPPacketType.initCommandAck.rawValue,
                actual: initCmdAck.type
            )
        }
        let (connectionNumber, _) = try PTPIPCodec.parseInitCommandAck(payload: initCmdAck.payload)

        // 2. Event channel handshake
        let evt = try await dialer.dial(host: "127.0.0.1", port: localPort)
        evt.configure(idleTimeout: nil, cancelOnTaskCancel: false)
        self.eventTransport = evt
        let initEvt = PTPIPCodec.makeInitEventRequest(connectionNumber: connectionNumber)
        try await writeFrame(initEvt, to: evt)
        let initEvtAck = try await readFrame(from: evt)
        guard initEvtAck.type == PTPIPPacketType.initEventAck.rawValue else {
            throw PTPIPError.unexpectedPacketType(
                expected: PTPIPPacketType.initEventAck.rawValue,
                actual: initEvtAck.type
            )
        }

        // Start background event drain / probe keepalive loop so A7M5 keeps the session alive
        self.eventLoopTask = Task.detached(priority: .utility) { [weak self] in
            await Self.runEventLoop(transport: evt)
            await self?.eventLoopEnded()
        }

        // 3. OpenSession (0x1002)
        let (_, openCode) = try await performOperation(.openSession, parameters: [1])
        if openCode != PTPResponseCode.ok.rawValue && openCode != PTPResponseCode.sessionAlreadyOpen.rawValue {
            throw PTPIPError.responseError(operation: PTPOperationCode.openSession.rawValue, code: openCode)
        }
        sessionOpen = true

        // 4. GetDeviceInfo (0x1001)
        let (deviceInfoData, infoCode) = try await performOperation(.getDeviceInfo)
        guard infoCode == PTPResponseCode.ok.rawValue else {
            throw PTPIPError.responseError(operation: PTPOperationCode.getDeviceInfo.rawValue, code: infoCode)
        }
        let deviceInfo = try PTPDeviceInfo.parse(from: deviceInfoData)

        // 5. Sony SDIO Handshake (0x9201 phase 1 -> phase 2 -> 0x9202 -> phase 3)
        var sonyProtocolVersion: UInt16?
        if deviceInfo.operationsSupported.contains(PTPOperationCode.sonySDIOConnect.rawValue) {
            let (_, p1) = try await performOperation(.sonySDIOConnect, parameters: [1, 0, 0])
            guard p1 == PTPResponseCode.ok.rawValue else {
                throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOConnect.rawValue, code: p1)
            }
            let (_, p2) = try await performOperation(.sonySDIOConnect, parameters: [2, 0, 0])
            guard p2 == PTPResponseCode.ok.rawValue else {
                throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOConnect.rawValue, code: p2)
            }
            if deviceInfo.operationsSupported.contains(PTPOperationCode.sonySDIOGetExtDevInfo.rawValue) {
                let (extData, extCode) = try await performOperation(.sonySDIOGetExtDevInfo, parameters: [300])
                if extCode == PTPResponseCode.ok.rawValue, extData.count >= 2 {
                    var reader = PTPBinaryReader(data: extData)
                    sonyProtocolVersion = try? reader.readUInt16()
                }
            }
            let (_, p3) = try await performOperation(.sonySDIOConnect, parameters: [3, 0, 0])
            guard p3 == PTPResponseCode.ok.rawValue else {
                throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOConnect.rawValue, code: p3)
            }
        }

        return CameraDeviceSummary(
            manufacturer: deviceInfo.manufacturer,
            model: deviceInfo.model,
            firmwareVersion: deviceInfo.deviceVersion,
            sonyProtocolVersion: sonyProtocolVersion,
            accessMode: .remoteControl
        )
    }

    /// Lists media items for a single slot (1 or 2), or both when `slot == nil`.
    /// Returns items sorted newest-first.
    public func listContents(slot requestedSlot: UInt32? = nil) async throws -> [CameraMediaItem] {
        guard sessionOpen else { throw PTPIPError.notConnected }
        let slots: [UInt32] = requestedSlot.map { [$0] } ?? [1, 2]
        var items: [CameraMediaItem] = []

        for slot in slots {
            // Retry briefly if A7M5 is still finalizing its media DB right after shooting (0x2019 DeviceBusy).
            var dateData = Data()
            var dateCode: UInt16 = 0
            for attempt in 0..<3 {
                (dateData, dateCode) = try await performOperation(.sonyGetCapturedDates, parameters: [slot])
                print("[SonyFastConnect][Photos] Slot \(slot) 0x923B code=0x\(String(dateCode, radix: 16)) bytes=\(dateData.count)")
                if dateCode == PTPResponseCode.deviceBusy.rawValue && attempt < 2 {
                    try await Task.sleep(nanoseconds: 600_000_000)
                    continue
                }
                break
            }
            guard dateCode == PTPResponseCode.ok.rawValue, dateData.count >= 4 else {
                continue
            }
            var dateReader = PTPBinaryReader(data: dateData)
            let dateCount = (try? dateReader.readUInt32()) ?? 0
            print("[SonyFastConnect][Photos] Slot \(slot) captured dates count=\(dateCount)")
            if dateCount == 0 {
                continue
            }

            var seenContentIDs = Set<UInt32>()
            var afterMS: UInt64 = 0
            let pageSize: UInt32 = 100

            for pageIdx in 0..<1000 {
                var listData = Data()
                var listCode: UInt16 = 0
                for attempt in 0..<3 {
                    (listData, listCode) = try await performOperation(
                        .sonyGetContentsList,
                        parameters: [
                            UInt32(truncatingIfNeeded: afterMS),
                            UInt32(truncatingIfNeeded: afterMS >> 32),
                            pageSize,
                            slot,
                            0
                        ]
                    )
                    print("[SonyFastConnect][Photos] Slot \(slot) page \(pageIdx) 0x923C code=0x\(String(listCode, radix: 16)) bytes=\(listData.count)")
                    if listCode == PTPResponseCode.deviceBusy.rawValue && attempt < 2 {
                        try await Task.sleep(nanoseconds: 600_000_000)
                        continue
                    }
                    break
                }
                guard listCode == PTPResponseCode.ok.rawValue, !listData.isEmpty else {
                    break
                }
                let page = Self.parseSonyContentsInfoList(listData, slot: slot)
                print("[SonyFastConnect][Photos] Slot \(slot) page \(pageIdx) parsed \(page.count) entries")
                if page.isEmpty {
                    break
                }
                for entry in page {
                    if seenContentIDs.insert(entry.contentID).inserted {
                        items.append(contentsOf: entry.files)
                    }
                }
                if page.count < Int(pageSize) {
                    break
                }
                if let lastMS = page.last?.createdMS, lastMS > afterMS {
                    afterMS = lastMS
                } else {
                    break
                }
            }
        }

        items.sort { a, b in
            let ta = a.createdAt ?? .distantPast
            let tb = b.createdAt ?? .distantPast
            if ta != tb { return ta > tb }
            return a.cameraPath > b.cameraPath
        }
        return items
    }

    /// Downloads a JPEG original via Sony 0x923D in 4 MiB chunks, validates JPEG SOI/EOI markers and byte count,
    /// writes to `destinationURL`, and returns the lowercase hex SHA-256 digest.
    public func downloadJPEG(item: CameraMediaItem, destinationURL: URL) async throws -> String {
        try await downloadFile(item: item, destinationURL: destinationURL, validateJPEGSignature: true)
    }

    /// Downloads any original media file (JPEG, HEIF, ARW/RAW) via Sony 0x923D in 4 MiB chunks,
    /// validates byte count (and JPEG SOI/EOI when JPEG), writes to `destinationURL`, and returns SHA-256.
    public func downloadOriginal(item: CameraMediaItem, destinationURL: URL) async throws -> String {
        let lower = item.cameraPath.lowercased()
        let isJPEG = lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
        return try await downloadFile(item: item, destinationURL: destinationURL, validateJPEGSignature: isJPEG)
    }

    /// Resumable variant: continues from the on-disk size of `destinationURL` when possible and
    /// keeps the partial file on failure so the caller can retry later.
    /// SHA-256 is only returned when the transfer starts at byte 0.
    public func downloadOriginal(
        item: CameraMediaItem,
        destinationURL: URL,
        resumeFromByteOffset: UInt64
    ) async throws -> String {
        let lower = item.cameraPath.lowercased()
        let isJPEG = lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
        return try await downloadFile(
            item: item,
            destinationURL: destinationURL,
            validateJPEGSignature: isJPEG,
            startOffset: resumeFromByteOffset,
            keepPartialOnFailure: true
        )
    }

    private func acquireDownloadSlot(for path: String) async {
        if activeDownloadPaths[path] != nil {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                activeDownloadPaths[path, default: []].append(continuation)
            }
        } else {
            activeDownloadPaths[path] = []
        }
    }

    private func releaseDownloadSlot(for path: String) {
        if var waiters = activeDownloadPaths[path], !waiters.isEmpty {
            let next = waiters.removeFirst()
            activeDownloadPaths[path] = waiters
            next.resume()
        } else {
            activeDownloadPaths.removeValue(forKey: path)
        }
    }

    private func downloadFile(
        item: CameraMediaItem,
        destinationURL: URL,
        validateJPEGSignature: Bool,
        startOffset: UInt64 = 0,
        keepPartialOnFailure: Bool = false
    ) async throws -> String {
        guard sessionOpen else { throw PTPIPError.notConnected }
        guard item.sizeBytes > 0 else {
            throw PTPIPError.malformedPayload("Cannot download zero-byte media item")
        }

        // Serialize concurrent/reentrant downloads to the same path so a cancelling chunk can never
        // interleave writes with a fresh retry on the same `.part` file.
        let pathKey = destinationURL.standardizedFileURL.path
        await acquireDownloadSlot(for: pathKey)
        defer { releaseDownloadSlot(for: pathKey) }

        try Task.checkCancellation()

        // Trust the actual file size over the caller-provided hint.
        var effectiveStart: UInt64 = 0
        if startOffset > 0,
           let attrs = try? FileManager.default.attributesOfItem(atPath: destinationURL.path),
           let size = attrs[.size] as? UInt64,
           size <= item.sizeBytes {
            effectiveStart = size
        }
        if effectiveStart >= item.sizeBytes {
            if validateJPEGSignature && !Self.verifyOnDiskJPEGSignature(at: destinationURL) {
                try? FileManager.default.removeItem(at: destinationURL)
                effectiveStart = 0
            } else {
                return "" // Nothing left to transfer.
            }
        }

        let chunkSize: UInt32 = 4 * 1024 * 1024
        var offset: UInt64 = effectiveStart
        let isFreshStart = effectiveStart == 0
        var hasher = SHA256()
        var firstTwoBytes = Data()
        var lastTwoBytes = Data()

        if isFreshStart {
            FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        }
        let handle = isFreshStart
            ? try FileHandle(forWritingTo: destinationURL)
            : try FileHandle(forUpdating: destinationURL)
        if !isFreshStart {
            _ = try handle.seekToEnd()
        }
        var succeeded = false
        var removeCorruptFile = false
        defer {
            try? handle.close()
            if !succeeded && (!keepPartialOnFailure || removeCorruptFile) {
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        let slotAndFile = (item.slot << 24) | UInt32(item.fileID)

        while offset < item.sizeBytes {
            try Task.checkCancellation()
            let remaining = item.sizeBytes - offset
            var requestSize = UInt32(min(UInt64(chunkSize), remaining))
            let isLast = (offset + UInt64(requestSize)) >= item.sizeBytes
            if isLast {
                requestSize |= (UInt32(1) << 31)
            }
            let offsetLow = UInt32(truncatingIfNeeded: offset)
            let offsetHigh = UInt32(truncatingIfNeeded: offset >> 32)

            let (chunk, code) = try await performOperation(
                .sonyGetContentData,
                parameters: [item.id, slotAndFile, offsetLow, offsetHigh, requestSize]
            )
            guard code == PTPResponseCode.ok.rawValue else {
                throw PTPIPError.responseError(operation: PTPOperationCode.sonyGetContentData.rawValue, code: code)
            }
            guard !chunk.isEmpty else {
                throw PTPIPError.malformedPayload("Empty chunk returned at offset \(offset)")
            }

            if isFreshStart {
                if firstTwoBytes.count < 2 {
                    let needed = 2 - firstTwoBytes.count
                    firstTwoBytes.append(chunk.prefix(needed))
                }
                if chunk.count >= 2 {
                    lastTwoBytes = chunk.suffix(2)
                } else {
                    lastTwoBytes.append(chunk)
                    if lastTwoBytes.count > 2 {
                        lastTwoBytes = lastTwoBytes.suffix(2)
                    }
                }
                hasher.update(data: chunk)
            }
            try handle.write(contentsOf: chunk)
            offset += UInt64(chunk.count)
        }

        guard offset == item.sizeBytes else {
            removeCorruptFile = true
            throw PTPIPError.malformedPayload("Downloaded \(offset) bytes, expected \(item.sizeBytes)")
        }
        if validateJPEGSignature {
            let valid: Bool
            if isFreshStart {
                valid = (firstTwoBytes == Data([0xFF, 0xD8]) && lastTwoBytes == Data([0xFF, 0xD9]))
            } else {
                try? handle.synchronize()
                valid = Self.verifyOnDiskJPEGSignature(at: destinationURL)
            }
            guard valid else {
                removeCorruptFile = true
                throw PTPIPError.malformedPayload("JPEG SOI/EOI signature validation failed")
            }
        }

        succeeded = true
        guard isFreshStart else { return "" }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func verifyOnDiskJPEGSignature(at url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 2), head == Data([0xFF, 0xD8]) else { return false }
        let end = (try? fh.seekToEnd()) ?? 0
        guard end >= 4 else { return false }
        try? fh.seek(toOffset: end - 2)
        guard let tail = try? fh.read(upToCount: 2), tail == Data([0xFF, 0xD9]) else { return false }
        return true
    }

    /// Fetches a compact thumbnail (type 1) via Sony 0x923E.
    /// Falls back to type 2 screennail only if the camera refuses type 1 or returns empty data (e.g. HEIF/video).
    public func fetchThumbnail(item: CameraMediaItem) async throws -> Data {
        do {
            let thumb = try await fetchCompressedPreview(item: item, previewType: 1)
            if !thumb.isEmpty { return thumb }
        } catch PTPIPError.responseError {
            // Fall back to screennail if camera rejects previewType 1
        }
        return try await fetchCompressedPreview(item: item, previewType: 2)
    }

    /// Fetches a high-resolution screennail (type 2, ~1616x1080) via Sony 0x923E.
    /// Falls back to type 1 thumbnail only if the camera refuses type 2 for a given file.
    public func fetchScreennail(item: CameraMediaItem) async throws -> Data {
        do {
            let hd = try await fetchCompressedPreview(item: item, previewType: 2)
            if !hd.isEmpty { return hd }
        } catch PTPIPError.responseError {
            // Fall back to standard thumbnail if camera rejects previewType 2
        }
        return try await fetchCompressedPreview(item: item, previewType: 1)
    }

    private func fetchCompressedPreview(item: CameraMediaItem, previewType: UInt32) async throws -> Data {
        guard sessionOpen else { throw PTPIPError.notConnected }
        let slotAndFile = (item.slot << 24) | UInt32(item.fileID)
        let (data, code) = try await performOperation(
            .sonyGetContentPreview,
            parameters: [item.id, slotAndFile, previewType]
        )
        guard code == PTPResponseCode.ok.rawValue else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonyGetContentPreview.rawValue, code: code)
        }
        return data
    }

    /// Reads all Sony extended device properties via 0x9209 (aperture, shutter, ISO, EV, WB, focus, creative look).
    public func fetchProperties() async throws -> [UInt16: SonyDeviceProperty] {
        guard sessionOpen else { throw PTPIPError.notConnected }
        let (data, code) = try await performOperation(.sonyGetAllExtProps, parameters: [0])
        guard code == PTPResponseCode.ok.rawValue else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonyGetAllExtProps.rawValue, code: code)
        }
        return SonyPropertyCodec.parseAllProperties(from: data)
    }

    /// Writes a Sony extended device property value via 0x9205.
    public func setProperty(code: UInt16, dataType: UInt16, value: Int64) async throws {
        guard sessionOpen else { throw PTPIPError.notConnected }
        guard let payload = SonyPropertyCodec.encodeScalar(dataType: dataType, value: value) else {
            throw PTPIPError.malformedPayload("Unsupported property datatype 0x\(String(dataType, radix: 16))")
        }
        let resp = try await performWriteOperation(
            .sonySetExtDevicePropValue,
            parameters: [UInt32(code)],
            data: payload
        )
        guard resp == PTPResponseCode.ok.rawValue else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonySetExtDevicePropValue.rawValue, code: resp)
        }
    }

    /// Queries 0x9209 for the camera's LiveView URL (prop 0xD278, e.g. http://localhost:60152/liveviewstream?...),
    /// opens an SSH port forward to localhost:<port>, and starts streaming live-view JPEG frames.
    /// The HTTP dial/handshake runs outside actor isolation so shutter and photo operations never block.
    public nonisolated func openLiveViewStream() async throws -> SonyLiveViewStream {
        let endpoint = try await prepareLiveViewEndpoint()
        print("[SonyFastConnect][LiveView] Opening stream via 127.0.0.1:\(endpoint.localPort) -> \(endpoint.urlString)")
        return try await withThrowingTaskGroup(of: SonyLiveViewStream.self) { group in
            group.addTask {
                try await SonyLiveViewStream.open(
                    localPort: endpoint.localPort,
                    requestPath: endpoint.requestPath,
                    hostHeader: endpoint.hostHeader,
                    dialer: self.dialer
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

    private func prepareLiveViewEndpoint() async throws -> (localPort: UInt16, requestPath: String, hostHeader: String, urlString: String) {
        guard sessionOpen else { throw PTPIPError.notConnected }
        let (propsData, code) = try await performOperation(.sonyGetAllExtProps, parameters: [0])
        guard code == PTPResponseCode.ok.rawValue else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonyGetAllExtProps.rawValue, code: code)
        }
        guard let urlString = Self.extractLiveViewURL(from: propsData),
              let url = URL(string: urlString),
              let port = url.port else {
            throw PTPIPError.malformedPayload("LiveView URL (0xD278) not found in camera properties")
        }

        let remoteHost = url.host ?? "localhost"
        let localPort = try await tunnelProvider.openAdditionalForward(
            remoteHost: remoteHost,
            remotePort: UInt16(port)
        )
        let path = url.path.isEmpty ? "/liveviewstream" : url.path
        let requestPath = url.query.map { "\(path)?\($0)" } ?? path
        return (localPort, requestPath, "\(remoteHost):\(port)", urlString)
    }

    /// Sends one S1/S2 shutter sequence via Sony 0x9207:
    /// 1. Half-press S1 and wait (up to 650ms, returns immediately once AF locks) for camera AF lock (0xD213)
    /// 2. Hold S2 for 60ms (long enough to prevent SSH/TCP coalescing & firmware drop, short enough to fire 1 shot even in Hi+ burst)
    /// 3. Release S2, pause 50ms, release S1. Never auto-retries on failure.
    public func triggerSingleShutter() async throws {
        guard sessionOpen else { throw PTPIPError.notConnected }
        guard !controlSequenceBusy else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOControlDevice.rawValue, code: PTPResponseCode.deviceBusy.rawValue)
        }
        controlSequenceBusy = true
        defer { controlSequenceBusy = false }

        try await sendSonyControl(.shutterS1HalfPress, value: 2)
        do {
            _ = await pollAutofocusIndication(maxWaitMS: 650, pollIntervalMS: 65, doFinalFullFetch: false)
            try await sendSonyControl(.shutterS2FullPress, value: 2)
            do {
                try await Task.sleep(nanoseconds: 60_000_000)
                try await sendSonyControl(.shutterS2FullPress, value: 1)
            } catch {
                try? await sendSonyControl(.shutterS2FullPress, value: 1)
                throw error
            }
            try await Task.sleep(nanoseconds: 50_000_000)
            try await sendSonyControl(.shutterS1HalfPress, value: 1)
        } catch {
            try? await sendSonyControl(.shutterS1HalfPress, value: 1)
            throw error
        }
    }

    /// Presses and holds S1 + S2 for continuous burst shooting until `endContinuousShutter()` is called.
    public func beginContinuousShutter() async throws {
        guard sessionOpen else { throw PTPIPError.notConnected }
        guard !controlSequenceBusy else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOControlDevice.rawValue, code: PTPResponseCode.deviceBusy.rawValue)
        }
        controlSequenceBusy = true
        do {
            try await sendSonyControl(.shutterS1HalfPress, value: 2)
            _ = await pollAutofocusIndication(maxWaitMS: 220, pollIntervalMS: 55, doFinalFullFetch: false)
            try await sendSonyControl(.shutterS2FullPress, value: 2)
            lastContinuousS2DownAt = Date()
        } catch {
            lastContinuousS2DownAt = nil
            try? await sendSonyControl(.shutterS2FullPress, value: 1)
            try? await sendSonyControl(.shutterS1HalfPress, value: 1)
            controlSequenceBusy = false
            throw error
        }
    }

    /// Releases S2 then S1 to stop continuous burst shooting, guaranteeing a minimum 60ms S2 hold so a brief hold still captures cleanly.
    public func endContinuousShutter() async throws {
        defer {
            lastContinuousS2DownAt = nil
            controlSequenceBusy = false
        }
        guard sessionOpen else { return }
        if let downAt = lastContinuousS2DownAt {
            let elapsed = Date().timeIntervalSince(downAt)
            if elapsed < 0.060 {
                try? await Task.sleep(nanoseconds: UInt64((0.060 - elapsed) * 1_000_000_000))
            }
        }
        try? await sendSonyControl(.shutterS2FullPress, value: 1)
        try? await Task.sleep(nanoseconds: 50_000_000)
        try? await sendSonyControl(.shutterS1HalfPress, value: 1)
    }

    /// Holds or releases shutter S1 half-press (`0xD2C1`) so Sony's Real-time Eye AF & Subject Tracking stay actively locked.
    public func setAutofocusHold(_ active: Bool) async throws {
        guard sessionOpen else { throw PTPIPError.notConnected }
        try await sendSonyControl(.shutterS1HalfPress, value: active ? 2 : 1)
    }

    /// Cancels active Remote Touch Tracking (`0xD2E5`).
    public func cancelTouchTracking() async throws {
        guard sessionOpen else { throw PTPIPError.notConnected }
        try await sendSonyControl(.remoteTouchCancel, value: 2)
        try? await Task.sleep(nanoseconds: 40_000_000)
        try? await sendSonyControl(.remoteTouchCancel, value: 1)
    }

    /// Half-presses shutter S1 and verifies camera autofocus status via Sony prop 0xD213.
    public func triggerAutofocus() async throws -> AutofocusResult {
        guard sessionOpen else { throw PTPIPError.notConnected }
        guard !controlSequenceBusy else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOControlDevice.rawValue, code: PTPResponseCode.deviceBusy.rawValue)
        }
        controlSequenceBusy = true
        defer { controlSequenceBusy = false }
        return try await runAutofocusUnlocked()
    }

    private func runAutofocusUnlocked() async throws -> AutofocusResult {
        try await sendSonyControl(.shutterS1HalfPress, value: 2)
        do {
            let result = await pollAutofocusIndication(maxWaitMS: 750, pollIntervalMS: 90, doFinalFullFetch: true)
            try await sendSonyControl(.shutterS1HalfPress, value: 1)
            return result
        } catch {
            try? await sendSonyControl(.shutterS1HalfPress, value: 1)
            throw error
        }
    }

    private func pollAutofocusIndication(
        maxWaitMS: Int,
        pollIntervalMS: Int = 100,
        doFinalFullFetch: Bool = true
    ) async -> AutofocusResult {
        let deadline = Date().addingTimeInterval(Double(maxWaitMS) / 1000.0)
        let sleepNS = UInt64(max(30, pollIntervalMS)) * 1_000_000
        var lastVal: Int64 = 1
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: sleepNS)
            if let (data, code) = try? await performOperation(.sonyGetAllExtProps, parameters: [1]),
               code == PTPResponseCode.ok.rawValue {
                let changed = SonyPropertyCodec.parseAllProperties(from: data)
                if let ind = changed[SonyPropertyCode.focusIndication.rawValue]?.currentInt {
                    lastVal = ind
                    switch UInt16(truncatingIfNeeded: ind) {
                    case 0x0002, 0x0006: return .focused
                    case 0x0003:         return .failed
                    case 0x0005:         return .tracking
                    default:             break
                    }
                }
            }
        }
        guard doFinalFullFetch else { return .unknown(lastVal) }
        // Final full check if changed-only didn't report it
        if let props = try? await fetchProperties(),
           let ind = props[SonyPropertyCode.focusIndication.rawValue]?.currentInt {
            lastVal = ind
            switch UInt16(truncatingIfNeeded: ind) {
            case 0x0002, 0x0006: return .focused
            case 0x0003:         return .failed
            case 0x0005:         return .tracking
            default:             break
            }
        }
        return .unknown(lastVal)
    }

    /// Sends touch-AF coordinates mapped to Sony's 640x480 live-view grid and returns verified AF result.
    /// Tries Remote Touch (0xD2E4) first, falling back to AF Area Position (0xD2DC).
    public func touchFocus(normalizedX: Double, normalizedY: Double) async throws -> AutofocusResult {
        guard sessionOpen else { throw PTPIPError.notConnected }
        guard !controlSequenceBusy else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOControlDevice.rawValue, code: PTPResponseCode.deviceBusy.rawValue)
        }
        controlSequenceBusy = true
        defer { controlSequenceBusy = false }

        let clampedX = UInt32(max(0, min(639, Int(round(normalizedX * 639.0)))))
        let clampedY = UInt32(max(0, min(479, Int(round(normalizedY * 479.0)))))
        let packed: UInt32 = (clampedX << 16) | clampedY

        var payload = Data(capacity: 4)
        payload.appendLE(packed)

        let resp = try await performWriteOperation(
            .sonySDIOControlDevice,
            parameters: [SonyControlCode.remoteTouch.rawValue],
            data: payload
        )
        if resp != PTPResponseCode.ok.rawValue {
            let fallback = try await performWriteOperation(
                .sonySDIOControlDevice,
                parameters: [SonyControlCode.afAreaPosition.rawValue],
                data: payload
            )
            guard fallback == PTPResponseCode.ok.rawValue else {
                throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOControlDevice.rawValue, code: fallback)
            }
        }
        return try await runAutofocusUnlocked()
    }

    /// Drives lens manual focus motor via Sony 0xD2D1 (negative = Near, positive = Far, range -7...+7).
    public func adjustManualFocus(steps: Int16) async throws {
        guard sessionOpen else { throw PTPIPError.notConnected }
        let clamped = max(Int16(-7), min(Int16(7), steps))
        var payload = Data(capacity: 2)
        payload.appendLE(UInt16(bitPattern: clamped))
        let resp = try await performWriteOperation(
            .sonySDIOControlDevice,
            parameters: [SonyControlCode.manualFocusStep.rawValue],
            data: payload
        )
        guard resp == PTPResponseCode.ok.rawValue else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOControlDevice.rawValue, code: resp)
        }
    }

    /// Toggles movie recording via Sony 0xD2C8 (press + release).
    public func toggleMovieRecording() async throws {
        guard sessionOpen else { throw PTPIPError.notConnected }
        guard !controlSequenceBusy else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOControlDevice.rawValue, code: PTPResponseCode.deviceBusy.rawValue)
        }
        controlSequenceBusy = true
        defer { controlSequenceBusy = false }

        try await sendSonyControl(.movieRecord, value: 2)
        do {
            try await Task.sleep(nanoseconds: 80_000_000)
            try await sendSonyControl(.movieRecord, value: 1)
        } catch {
            try? await sendSonyControl(.movieRecord, value: 1)
            throw error
        }
    }

    /// True while the PTP/IP command session is believed healthy (no network I/O; used by UI health checks).
    public func isSessionAlive() async -> Bool {
        sessionOpen && commandTransport != nil
    }

    /// Called when the background event channel ends. A dead event channel means the camera session is gone.
    private func eventLoopEnded() {
        guard sessionOpen, eventLoopTask != nil else { return }
        print("[SonyFastConnect][PTP] event channel ended, marking session closed")
        sessionOpen = false
    }

    public func disconnect() async {
        sessionOpen = false
        // Fail every queued command so nothing can acquire the lock against a stale/new transport.
        let stale = commandWaiters
        commandWaiters.removeAll()
        for waiter in stale {
            waiter.continuation.resume(throwing: CancellationError())
        }
        eventLoopTask?.cancel()
        eventLoopTask = nil
        if let evt = eventTransport {
            await evt.close()
            eventTransport = nil
        }
        if let cmd = commandTransport {
            await cmd.close()
            commandTransport = nil
        }
        await tunnelProvider.close()
        nextTransactionID = 1
    }

    // MARK: - Background Event Drain & Keepalive

    private static func runEventLoop(transport: any ByteStreamTransport) async {
        while !Task.isCancelled {
            do {
                let header = try await transport.receiveExactly(8)
                var reader = PTPBinaryReader(data: header)
                let length = try reader.readUInt32()
                let packetType = try reader.readUInt32()
                guard length >= 8, length <= maxEventFrameLength else { break }
                let payloadLen = Int(length - 8)
                if payloadLen > 0 {
                    _ = try await transport.receiveExactly(payloadLen)
                }
                if packetType == PTPIPPacketType.probeRequest.rawValue {
                    let resp = PTPIPFrame(type: .probeResponse)
                    try? await transport.send(resp.encode())
                }
            } catch {
                break
            }
        }
    }

    // MARK: - Sony 0x923C & 0x9209 Parsers

    private struct ParsedContentEntry {
        let contentID: UInt32
        let createdMS: UInt64
        let files: [CameraMediaItem]
    }

    /// Parses Sony 0x923C contents list (exact layout verified on A7M5 / alpha2go).
    private static func parseSonyContentsInfoList(_ data: Data, slot: UInt32) -> [ParsedContentEntry] {
        let headerSize = 0x90
        guard data.count >= headerSize + 4 else { return [] }
        var r = PTPBinaryReader(data: data, offset: headerSize)
        guard let count = try? r.readUInt32(), count <= 10_000 else { return [] }

        var result: [ParsedContentEntry] = []
        result.reserveCapacity(Int(count))

        for _ in 0..<count {
            guard
                let _ = try? r.readUInt32(), // Type
                let contentID = try? r.readUInt32(),
                let _ = try? r.readUInt32(), // DirNumber
                let _ = try? r.readUInt32(), // FileNumber
                let _ = try? r.readUInt32(), // GroupType
                let _ = try? r.readUInt32(), // GroupID
                let _ = try? r.readUInt32(), // Representative
                let createdUTCMS = try? r.readUInt64(),
                let _ = try? r.readUInt64(), // ModifiedUTC
                let _ = try? r.readUInt64(), // CreatedLocal
                let _ = try? r.readUInt64(), // ModifiedLocal
                let _ = try? r.readUInt32(), // Rating
                let _ = try? r.readUInt32(), // Protected
                let _ = try? r.readUInt32(), // Dummy
                let shotMarksLen = try? r.readUInt32()
            else {
                break
            }
            if shotMarksLen > 0 {
                guard (try? r.readBytes(Int(shotMarksLen))) != nil else { break }
            }
            guard let fileCount = try? r.readUInt32(), fileCount <= 64 else { break }

            let createdDate: Date? = createdUTCMS > 0
                ? Date(timeIntervalSince1970: TimeInterval(createdUTCMS) / 1000.0)
                : nil

            var files: [CameraMediaItem] = []
            for _ in 0..<fileCount {
                guard
                    let fileID32 = try? r.readUInt32(),
                    let pathLen = try? r.readUInt32(),
                    let pathData = try? r.readBytes(Int(pathLen)),
                    let _ = try? r.readUInt32(), // Format
                    let size = try? r.readUInt64(),
                    let _ = try? r.readBytes(32), // UMID
                    let hasImg = try? r.readUInt32()
                else {
                    break
                }
                if hasImg != 0 {
                    _ = try? r.readUInt32() // Width
                    _ = try? r.readUInt32() // Height
                }
                if let hasVideo = try? r.readUInt32(), hasVideo != 0 {
                    _ = try? r.readBytes(0x4C)
                }
                if let hasAudio = try? r.readUInt32(), hasAudio != 0 {
                    _ = try? r.readBytes(0x10)
                }

                let trimmedPath = String(data: pathData, encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0")) ?? ""
                files.append(CameraMediaItem(
                    id: contentID,
                    slot: slot,
                    fileID: UInt16(truncatingIfNeeded: fileID32),
                    cameraPath: trimmedPath,
                    sizeBytes: size,
                    createdAt: createdDate
                ))
            }

            result.append(ParsedContentEntry(contentID: contentID, createdMS: createdUTCMS, files: files))
        }
        return result
    }

    /// Extracts the UTF-16LE `http://localhost:60152/...` LiveView URL from 0x9209 property payload.
    private static func extractLiveViewURL(from data: Data) -> String? {
        let needleUnits = Array("http://".utf16)
        var needle = Data(capacity: needleUnits.count * 2)
        for u in needleUnits { needle.appendLE(u) }

        guard let range = data.range(of: needle) else { return nil }
        var units: [UInt16] = []
        var idx = range.lowerBound
        while idx + 2 <= data.count && units.count < 512 {
            let unit = UInt16(data[idx]) | (UInt16(data[idx + 1]) << 8)
            // Stop at NUL or non-printable ASCII
            if unit < 0x21 || unit > 0x7E {
                break
            }
            units.append(unit)
            idx += 2
        }
        let candidate = String(decoding: units, as: UTF16.self)
        return candidate.hasPrefix("http://") ? candidate : nil
    }

    // MARK: - Low-level PTP/IP request/response

    private func sendSonyControl(_ code: SonyControlCode, value: UInt16) async throws {
        var payload = Data(capacity: 2)
        payload.appendLE(value)
        let responseCode = try await performWriteOperation(
            .sonySDIOControlDevice,
            parameters: [code.rawValue],
            data: payload
        )
        guard responseCode == PTPResponseCode.ok.rawValue else {
            throw PTPIPError.responseError(operation: PTPOperationCode.sonySDIOControlDevice.rawValue, code: responseCode)
        }
    }

    private func performWriteOperation(
        _ operation: PTPOperationCode,
        parameters: [UInt32],
        data: Data
    ) async throws -> UInt16 {
        try await acquireCommandLock()
        defer { releaseCommandLock() }

        guard !transportFailed, let cmd = commandTransport else {
            throw PTPIPError.notConnected
        }
        let txID = nextTransactionID
        nextTransactionID &+= 1

        do {
            let req = PTPIPCodec.makeCommandRequest(
                dataPhaseInfo: 2,
                operationCode: operation.rawValue,
                transactionID: txID,
                parameters: parameters
            )
            try await writeFrame(req, to: cmd)
            try await writeFrame(PTPIPCodec.makeStartData(transactionID: txID, totalLength: UInt64(data.count)), to: cmd)
            try await writeFrame(PTPIPCodec.makeEndData(transactionID: txID, data: data), to: cmd)

            let resp = try await readFrame(from: cmd)
            guard resp.type == PTPIPPacketType.cmdResponse.rawValue else {
                throw PTPIPError.unexpectedPacketType(
                    expected: PTPIPPacketType.cmdResponse.rawValue,
                    actual: resp.type
                )
            }
            guard resp.payload.count >= 6 else {
                throw PTPIPError.malformedPayload("Cmd_Response payload too short (\(resp.payload.count) bytes)")
            }
            var reader = PTPBinaryReader(data: resp.payload)
            return try reader.readUInt16()
        } catch is CancellationError {
            throw CancellationError()
        } catch let ptpErr as PTPIPError {
            switch ptpErr {
            case .transportClosed, .invalidPacketLength, .unexpectedPacketType:
                sessionOpen = false
                transportFailed = true
            default:
                break
            }
            throw ptpErr
        } catch {
            sessionOpen = false
            transportFailed = true
            throw error
        }
    }

    private func performOperation(
        _ operation: PTPOperationCode,
        parameters: [UInt32] = []
    ) async throws -> (data: Data, responseCode: UInt16) {
        try await acquireCommandLock()
        defer { releaseCommandLock() }

        guard !transportFailed, let cmd = commandTransport else {
            throw PTPIPError.notConnected
        }
        let txID = nextTransactionID
        nextTransactionID &+= 1

        do {
            let req = PTPIPCodec.makeCommandRequest(
                dataPhaseInfo: 1,
                operationCode: operation.rawValue,
                transactionID: txID,
                parameters: parameters
            )
            try await writeFrame(req, to: cmd)

            var receivedData = Data()
            while true {
                let frame = try await readFrame(from: cmd)
                switch frame.type {
                case PTPIPPacketType.startData.rawValue:
                    if frame.payload.count >= 12 {
                        var sr = PTPBinaryReader(data: frame.payload, offset: 4)
                        if let total = try? sr.readUInt64(), total > 0, total <= UInt64(Self.maxCommandFrameLength) {
                            receivedData.reserveCapacity(Int(total))
                        }
                    }
                case PTPIPPacketType.data.rawValue, PTPIPPacketType.endData.rawValue:
                    if frame.payload.count > 4 {
                        receivedData.append(frame.payload.dropFirst(4))
                    }
                case PTPIPPacketType.cmdResponse.rawValue:
                    guard frame.payload.count >= 6 else {
                        throw PTPIPError.malformedPayload("Cmd_Response payload too short (\(frame.payload.count) bytes)")
                    }
                    var reader = PTPBinaryReader(data: frame.payload)
                    let responseCode = try reader.readUInt16()
                    _ = try reader.readUInt32() // txID
                    return (receivedData, responseCode)
                default:
                    throw PTPIPError.unexpectedPacketType(
                        expected: PTPIPPacketType.cmdResponse.rawValue,
                        actual: frame.type
                    )
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let ptpErr as PTPIPError {
            switch ptpErr {
            case .transportClosed, .invalidPacketLength, .unexpectedPacketType:
                sessionOpen = false
                transportFailed = true
            default:
                break
            }
            throw ptpErr
        } catch {
            sessionOpen = false
            transportFailed = true
            throw error
        }
    }

    private func writeFrame(_ frame: PTPIPFrame, to transport: any ByteStreamTransport) async throws {
        try await transport.send(frame.encode())
    }

    private func readFrame(from transport: any ByteStreamTransport) async throws -> PTPIPFrame {
        let header = try await transport.receiveExactly(8)
        var reader = PTPBinaryReader(data: header)
        let length = try reader.readUInt32()
        let packetType = try reader.readUInt32()
        guard length >= 8, length <= Self.maxCommandFrameLength else {
            throw PTPIPError.invalidPacketLength(length)
        }
        let payloadLength = Int(length - 8)
        let payload = payloadLength > 0 ? try await transport.receiveExactly(payloadLength) : Data()
        return PTPIPFrame(rawType: packetType, payload: payload)
    }
}
