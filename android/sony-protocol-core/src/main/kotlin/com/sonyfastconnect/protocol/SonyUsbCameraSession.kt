package com.sonyfastconnect.protocol

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicInteger

data class UsbCameraDeviceSummary(
    val manufacturer: String,
    val model: String,
    val firmwareVersion: String
)

/** A photo or video file stored on the camera's SD card, enumerated via USB-PTP. */
data class UsbCameraMediaItem(
    val handle: Int,
    val storageId: Int,
    val objectFormat: Int,
    val fileName: String,
    val sizeBytes: Long,
    val captureDate: String
) {
    val fileExtension: String
        get() = fileName.substringAfterLast('.', "").lowercase()

    val isJpeg: Boolean
        get() = fileExtension == "jpg" || fileExtension == "jpeg" || objectFormat == 0x3801

    val isRaw: Boolean
        get() = fileExtension == "arw" || objectFormat == 0xB101

    val formattedSize: String
        get() = when {
            sizeBytes >= 1024L * 1024L -> String.format("%.1f MB", sizeBytes / (1024.0 * 1024.0))
            sizeBytes >= 1024L -> String.format("%.0f KB", sizeBytes / 1024.0)
            else -> "$sizeBytes B"
        }
}

/**
 * High-level Sony USB PC Remote session supporting both α6400 (ILCE-6400) and A7M5 (ILCE-7M5).
 * Serializes all USB-PTP transactions through [commandMutex] so LiveView polling and user
 * actions (shutter, REC, exposure changes, touch AF, MF) never collide on the USB Bulk pipe.
 */
class SonyUsbCameraSession(private val transport: UsbBulkTransport) {
    private val channel = UsbPtpChannel(transport)
    private val commandMutex = Mutex()
    private val controlMutex = Mutex()
    private val controlActiveCount = AtomicInteger(0)
    private val traceLock = Any()
    private val recentTraces = ArrayDeque<String>(48)

    /** True while a user control sequence (shutter / REC / AF / property / MF) is active so LiveView yields cleanly. */
    val isControlActive: Boolean
        get() = controlActiveCount.get() > 0

    @Volatile
    var isConnected: Boolean = false
        private set

    @Volatile
    private var skipLiveViewObjectInfo: Boolean = false

    @Volatile
    private var liveViewPrimed: Boolean = false

    @Volatile
    var negotiatedProtocolVersion: Int = 0x0000012C
        private set

    @Volatile
    var isMtpOnlyMode: Boolean = false
        private set

    @Volatile
    var supportsMediaListing: Boolean = true
        private set

    var deviceSummary: UsbCameraDeviceSummary? = null
        private set

    private fun recordTrace(line: String) {
        synchronized(traceLock) {
            if (recentTraces.size >= 40) recentTraces.removeFirst()
            recentTraces.addLast(line)
        }
    }

    /** Formats a copyable plain-text diagnostic report of session state, key 0x9209 properties, and recent PTP traces. */
    fun buildDiagnosticReport(properties: Map<Int, SonyDeviceProperty>): String {
        val sb = StringBuilder()
        val s = deviceSummary
        sb.appendLine("Model: ${s?.model ?: "N/A"} (FW: ${s?.firmwareVersion ?: "N/A"})")
        sb.appendLine("Protocol: 0x${negotiatedProtocolVersion.toString(16).uppercase()} | MTP-only: $isMtpOnlyMode | MediaList: $supportsMediaListing | Connected: $isConnected")
        sb.appendLine("Total 0x9209 props: ${properties.size}")
        val keyCodes = listOf(
            SonyPropertyCode.SHUTTER_SPEED,
            SonyPropertyCode.F_NUMBER,
            SonyPropertyCode.ISO,
            SonyPropertyCode.EXPOSURE_BIAS,
            SonyPropertyCode.WHITE_BALANCE,
            SonyPropertyCode.FOCUS_MODE,
            SonyPropertyCode.FOCUS_AREA,
            SonyPropertyCode.FOCUS_INDICATION,
            SonyPropertyCode.DRIVE_MODE,
            SonyPropertyCode.RECORDING_STATE,
            SonyPropertyCode.BATTERY_LEVEL,
            SonyPropertyCode.CREATIVE_LOOK,
            SonyPropertyCode.LEGACY_CREATIVE_STYLE,
            SonyPropertyCode.PICTURE_PROFILE
        )
        sb.appendLine("--- Key Properties ---")
        for (c in keyCodes) {
            val p = properties[c]
            if (p != null) {
                sb.appendLine(p.diagnosticLine())
            }
        }
        sb.appendLine("--- Recent PTP Traces ---")
        val snapshot = synchronized(traceLock) { recentTraces.toList() }
        if (snapshot.isEmpty()) {
            sb.appendLine("(none)")
        } else {
            for (t in snapshot) sb.appendLine(t)
        }
        return sb.toString()
    }

    private inline fun <T> withLiveViewPaused(block: () -> T): T {
        controlActiveCount.incrementAndGet()
        return try {
            block()
        } finally {
            controlActiveCount.decrementAndGet()
        }
    }

    /**
     * Runs the Sony USB handshake:
     * - In "PC Remote" mode (`0x9201` advertised): OpenSession -> GetDeviceInfo -> SDIOConnect(1/2/3).
     * - In "MTP" mode (`0x1007` advertised, no `0x9201`): OpenSession -> GetDeviceInfo (for fast USB gallery import on α6400).
     */
    suspend fun connect(): UsbCameraDeviceSummary = withContext(Dispatchers.IO) {
        commandMutex.withLock {
            skipLiveViewObjectInfo = false
            liveViewPrimed = false
            isMtpOnlyMode = false

            // 1. Open PTP Session 1.
            // IMPORTANT for Sony α6400: NEVER send CLOSE_SESSION (0x1003) on disconnect or reconnect!
            // After receiving CLOSE_SESSION, α6400 shuts down its USB Bulk-Out PTP listener until
            // the cable is physically replugged or the camera is power-cycled (causing bulkWrite -1).
            // Accepting SESSION_ALREADY_OPEN (0x201E) lets the app reconnect cleanly without replugging.
            val openResp = try {
                channel.execute(PtpOpCode.OPEN_SESSION, intArrayOf(1), timeoutMs = 2500)
            } catch (_: UsbPtpException) {
                delay(250)
                runCatching { transport.recoverPipe() }
                channel.execute(PtpOpCode.OPEN_SESSION, intArrayOf(1), timeoutMs = 3000)
            }
            val alreadyOpen = (openResp.code == PtpResponseCode.SESSION_ALREADY_OPEN)
            if (openResp.code != PtpResponseCode.OK && !alreadyOpen) {
                throw UsbPtpException("OpenSession failed: 0x${openResp.code.toString(16)}", openResp.code)
            }

            // 2. GetDeviceInfo (parse model + supported PTP operations)
            val infoResp = channel.execute(PtpOpCode.GET_DEVICE_INFO)
            val parsedInfo = parseDeviceInfo(infoResp.data)
            val summary = parsedInfo.summary
            val ops = parsedInfo.operationsSupported
            val hasRemoteOps = ops.isEmpty() || (PtpOpCode.SONY_SDIO_CONNECT in ops)
            supportsMediaListing = ops.isEmpty() || (PtpOpCode.GET_OBJECT_HANDLES in ops)

            if (!hasRemoteOps && supportsMediaListing) {
                // Camera is in USB MTP mode (e.g. α6400 switched to MTP for wired SD card import).
                isMtpOnlyMode = true
                deviceSummary = summary
                isConnected = true
                return@withLock summary
            }

            // 3. Sony SDIO PC Remote handshake (phase 1 -> phase 2 -> GetExtDevInfo -> phase 3)
            channel.execute(PtpOpCode.SONY_SDIO_CONNECT, intArrayOf(1, 0, 0))
            channel.execute(PtpOpCode.SONY_SDIO_CONNECT, intArrayOf(2, 0, 0))

            // α6400 / older BIONZ X bodies natively use protocol 0xC8 (200); newer BIONZ XR (A7M5/A7IV) use 0x12C (300).
            val isLegacyBionzX = listOf("6400", "6100", "6600", "6500", "6300", "6000", "7M3", "7RM3", "7M2", "7RM2")
                .any { summary.model.contains(it, ignoreCase = true) }
            if (isLegacyBionzX) {
                // α6400 / BIONZ X in PC Remote mode does not expose SD card gallery handles; use MTP mode for gallery.
                supportsMediaListing = false
            }
            val primaryVer = if (isLegacyBionzX) 0x000000C8 else 0x0000012C
            val fallbackVer = if (isLegacyBionzX) 0x0000012C else 0x000000C8
            val extResp = channel.execute(PtpOpCode.SONY_SDIO_GET_EXT_DEV_INFO, intArrayOf(primaryVer))
            negotiatedProtocolVersion = if (extResp.code == PtpResponseCode.OK) {
                primaryVer
            } else {
                channel.execute(PtpOpCode.SONY_SDIO_GET_EXT_DEV_INFO, intArrayOf(fallbackVer))
                fallbackVer
            }

            val connect3 = channel.execute(PtpOpCode.SONY_SDIO_CONNECT, intArrayOf(3, 0, 0))
            if (connect3.code != PtpResponseCode.OK && !alreadyOpen) {
                throw UsbPtpException("Sony SDIOConnect(3) failed: 0x${connect3.code.toString(16)}", connect3.code)
            }

            // Give α6400 / BIONZ X time to finish entering PC Remote LiveView state after SDIOConnect(3)
            delay(500)

            deviceSummary = summary
            isConnected = true
            recordTrace("connect OK: ${summary.model} proto=0x${negotiatedProtocolVersion.toString(16)} alreadyOpen=$alreadyOpen")
            summary
        }
    }

    /** Fetches a single LiveView JPEG frame via USB-PTP `GetObject(0xFFFFC002)`. Returns `null` if busy or yielding. */
    suspend fun fetchLiveViewFrame(): ByteArray? = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        if (isMtpOnlyMode || isControlActive) return@withContext null
        commandMutex.withLock {
            if (isControlActive) return@withLock null
            // α6400 / BIONZ X (`0xC8`) REQUIRES GetObjectInfo(0xFFFFC002) before EVERY GetObject(0xFFFFC002)
            // to snapshot the next LiveView frame — skipping it causes α6400 to stall/timeout on frame #2!
            // Only newer BIONZ XR bodies (`0x12C`, e.g. A7M5) can skip per-frame GetObjectInfo once primed.
            val requiresPerFrameObjectInfo = negotiatedProtocolVersion < 0x0000012C
            if (!skipLiveViewObjectInfo && (requiresPerFrameObjectInfo || !liveViewPrimed)) {
                val infoResp = channel.execute(
                    opCode = PtpOpCode.GET_OBJECT_INFO,
                    parameters = intArrayOf(PtpOpCode.SONY_LIVEVIEW_OBJECT_HANDLE),
                    timeoutMs = 1500
                )
                when (infoResp.code) {
                    PtpResponseCode.OK -> liveViewPrimed = true
                    PtpResponseCode.DEVICE_BUSY, PtpResponseCode.INVALID_OBJECT_HANDLE -> return@withLock null
                    PtpResponseCode.OP_NOT_SUPPORTED -> skipLiveViewObjectInfo = true
                    else -> Unit
                }
            }
            val resp = channel.execute(
                opCode = PtpOpCode.GET_OBJECT,
                parameters = intArrayOf(PtpOpCode.SONY_LIVEVIEW_OBJECT_HANDLE),
                timeoutMs = 2000
            )
            if (resp.code == PtpResponseCode.DEVICE_BUSY || resp.code == PtpResponseCode.INVALID_OBJECT_HANDLE || resp.data.isEmpty()) {
                liveViewPrimed = false
                return@withLock null
            }
            if (resp.code != PtpResponseCode.OK) {
                liveViewPrimed = false
                throw UsbPtpException("LiveView GetObject failed: 0x${resp.code.toString(16)}", resp.code)
            }
            liveViewPrimed = true
            extractJpegFromLiveViewPayload(resp.data)
        }
    }

    /** Reads all extended Sony properties via `0x9209`. */
    suspend fun fetchProperties(): Map<Int, SonyDeviceProperty> = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        if (isMtpOnlyMode) return@withContext emptyMap()
        commandMutex.withLock {
            val resp = channel.execute(PtpOpCode.SONY_GET_ALL_EXT_PROPS, intArrayOf(0))
            if (resp.code != PtpResponseCode.OK) {
                throw UsbPtpException("GetAllExtProps failed: 0x${resp.code.toString(16)}", resp.code)
            }
            SonyDeviceProperty.parseAllFrom9209(
                data = resp.data,
                dualEnumArrays = negotiatedProtocolVersion >= 0x0000012C
            )
        }
    }

    /**
     * Updates an interactive property via `0x9205`.
     * On α6400 / BIONZ X (`0xC8`), exposure controls (ISO/Shutter/Aperture/EV) reject direct `0x9205`
     * writes and require relative `Int16` stepping via `0x9207` (`SDIO_ControlDevice`), so we fall back
     * automatically when both current and target values exist in `settableValues`.
     */
    suspend fun setProperty(property: SonyDeviceProperty, newValue: Long) = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        withLiveViewPaused {
            val payload = SonyDeviceProperty.encodeValue(property.dataType, newValue)
            val respCode = commandMutex.withLock {
                channel.execute(
                    opCode = PtpOpCode.SONY_SET_EXT_DEVICE_PROP,
                    parameters = intArrayOf(property.code),
                    dataOut = payload
                ).code
            }
            recordTrace("0x9205 prop=0x${property.code.toString(16)} val=$newValue -> 0x${respCode.toString(16)}")
            if (respCode == PtpResponseCode.OK) return@withLiveViewPaused

            if (property.supportsStepControl) {
                val curIdx = property.settableValues.indexOf(property.currentInt)
                val tgtIdx = property.settableValues.indexOf(newValue)
                if (curIdx >= 0 && tgtIdx >= 0 && curIdx != tgtIdx) {
                    stepPropertyInternal(property.code, tgtIdx - curIdx)
                    return@withLiveViewPaused
                }
            }
            throw UsbPtpException("SetProp 0x${property.code.toString(16)} failed: 0x${respCode.toString(16)}", respCode)
        }
    }

    /**
     * Steps a relative exposure property (ISO / Shutter / Aperture / EV) on Sony `0xC8` bodies (α6400)
     * via `0x9207` (`SONY_SDIO_CONTROL_DEVICE`) using signed Int16 step deltas.
     */
    suspend fun stepProperty(code: Int, delta: Int) = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        withLiveViewPaused {
            stepPropertyInternal(code, delta)
        }
    }

    private suspend fun stepPropertyInternal(code: Int, delta: Int) {
        val clamped = delta.coerceIn(-12, 12)
        if (clamped == 0) return
        val stepSign = if (clamped > 0) 1 else -1
        val count = kotlin.math.abs(clamped)
        val singlePayload = ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN).putShort(stepSign.toShort()).array()
        for (i in 0 until count) {
            val resp = commandMutex.withLock {
                channel.execute(
                    opCode = PtpOpCode.SONY_SDIO_CONTROL_DEVICE,
                    parameters = intArrayOf(code),
                    dataOut = singlePayload
                )
            }
            if (i == 0 || resp.code != PtpResponseCode.OK) {
                recordTrace("0x9207 step prop=0x${code.toString(16)} d=$stepSign (${i + 1}/$count) -> 0x${resp.code.toString(16)}")
            }
            if (resp.code != PtpResponseCode.OK) {
                throw UsbPtpException("StepProp 0x${code.toString(16)} failed: 0x${resp.code.toString(16)}", resp.code)
            }
            if (i + 1 < count) delay(35)
        }
    }

    /**
     * Polls Sony `0xD213` (FocusIndication) via changed-only `0x9209(1)` until AF locks or [maxWaitMs] expires.
     * Matches proven iOS `PTPIPSession.pollAutofocusIndication` behavior.
     */
    private suspend fun pollAutofocusLock(maxWaitMs: Long, pollIntervalMs: Long = 75L): Int {
        val deadline = System.currentTimeMillis() + maxWaitMs
        var lastInd = 1
        while (System.currentTimeMillis() < deadline) {
            delay(pollIntervalMs)
            val resp = runCatching {
                commandMutex.withLock {
                    channel.execute(PtpOpCode.SONY_GET_ALL_EXT_PROPS, intArrayOf(1), timeoutMs = 1500)
                }
            }.getOrNull()
            if (resp != null && resp.code == PtpResponseCode.OK && resp.data.size >= 8) {
                val changed = SonyDeviceProperty.parseAllFrom9209(
                    data = resp.data,
                    dualEnumArrays = negotiatedProtocolVersion >= 0x0000012C
                )
                val ind = changed[SonyPropertyCode.FOCUS_INDICATION]?.currentInt?.toInt()?.and(0xFFFF)
                if (ind != null) {
                    lastInd = ind
                    if (ind == 0x0002 || ind == 0x0006 || ind == 0x0003) {
                        return ind
                    }
                }
            }
        }
        return lastInd
    }

    /**
     * Triggers S1 half-press -> AF lock poll (up to 650ms, returns early on focus lock) ->
     * S2 full-press (100ms) -> S2 release -> 50ms -> S1 release via `0x9207`, with LiveView paused
     * so `0xFFFFC002` polling cannot interrupt α6400's AF/shutter state machine.
     */
    suspend fun triggerShutter() = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        controlMutex.withLock {
            withLiveViewPaused {
                sendControlU16(SonyControlCode.SHUTTER_S1_HALF_PRESS, 2)
                var afInd = 0
                try {
                    afInd = pollAutofocusLock(maxWaitMs = 650L, pollIntervalMs = 75L)
                    sendControlU16(SonyControlCode.SHUTTER_S2_FULL_PRESS, 2)
                    delay(100)
                } finally {
                    withContext(NonCancellable) {
                        runCatching { sendControlU16(SonyControlCode.SHUTTER_S2_FULL_PRESS, 1) }
                        delay(50)
                        runCatching { sendControlU16(SonyControlCode.SHUTTER_S1_HALF_PRESS, 1) }
                    }
                }
                recordTrace("shutter OK (afInd=0x${afInd.toString(16)})")
            }
        }
    }

    /** Toggles movie recording via `0xD2C8` with LiveView paused. */
    suspend fun toggleMovieRecord() = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        controlMutex.withLock {
            withLiveViewPaused {
                sendControlU16(SonyControlCode.MOVIE_RECORD, 2)
                try {
                    delay(150)
                } finally {
                    withContext(NonCancellable) {
                        runCatching { sendControlU16(SonyControlCode.MOVIE_RECORD, 1) }
                    }
                }
                recordTrace("movieRecord toggled")
            }
        }
    }

    /**
     * Steps manual focus via `0x9207` (`0xD2D1`), clamping to `-3..+3` on α6400 (`0xC8`)
     * and `-7..+7` on newer `0x12C` bodies, with LiveView paused to prevent command contention.
     */
    suspend fun stepManualFocus(step: Int) = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        val maxStep = if (negotiatedProtocolVersion < 0x0000012C) 3 else 7
        val clamped = step.coerceIn(-maxStep, maxStep).toShort()
        val payload = ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN).putShort(clamped).array()
        withLiveViewPaused {
            val resp = commandMutex.withLock {
                channel.execute(
                    opCode = PtpOpCode.SONY_SDIO_CONTROL_DEVICE,
                    parameters = intArrayOf(SonyControlCode.MANUAL_FOCUS_STEP),
                    dataOut = payload
                )
            }
            recordTrace("0x9207 MF step=$clamped -> 0x${resp.code.toString(16)}")
            if (resp.code != PtpResponseCode.OK) {
                throw UsbPtpException("MF 调焦被相机拒绝 (0x${resp.code.toString(16)})，请确认相机在 MF 模式且镜头支持电控对焦", resp.code)
            }
        }
    }

    /**
     * Touch AF / Tracking at normalized `[0, 1] x [0, 1]` sensor coordinates (mapped to Sony 639x479 grid),
     * followed by S1 half-press (`0xD2C1`) + AF lock poll with LiveView paused.
     */
    suspend fun setTouchFocus(nx: Float, ny: Float): Boolean = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        val x = (nx.coerceIn(0f, 1f) * 639f).toInt()
        val y = (ny.coerceIn(0f, 1f) * 479f).toInt()
        val packed = (x shl 16) or (y and 0xFFFF)
        val payload = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(packed).array()
        controlMutex.withLock {
            withLiveViewPaused {
                val movedPoint = commandMutex.withLock {
                    var resp: UsbPtpResponse? = null
                    if (negotiatedProtocolVersion >= 0x0000012C) {
                        resp = channel.execute(
                            opCode = PtpOpCode.SONY_SDIO_CONTROL_DEVICE,
                            parameters = intArrayOf(SonyControlCode.REMOTE_TOUCH),
                            dataOut = payload
                        )
                    }
                    if (resp == null || resp.code != PtpResponseCode.OK) {
                        resp = channel.execute(
                            opCode = PtpOpCode.SONY_SET_EXT_DEVICE_PROP,
                            parameters = intArrayOf(SonyControlCode.AF_AREA_POSITION),
                            dataOut = payload
                        )
                    }
                    if (resp.code != PtpResponseCode.OK) {
                        resp = channel.execute(
                            opCode = PtpOpCode.SONY_SDIO_CONTROL_DEVICE,
                            parameters = intArrayOf(SonyControlCode.AF_AREA_POSITION),
                            dataOut = payload
                        )
                    }
                    recordTrace("touchAF ($x,$y) -> 0x${resp.code.toString(16)}")
                    resp.code == PtpResponseCode.OK
                }
                sendControlU16(SonyControlCode.SHUTTER_S1_HALF_PRESS, 2)
                try {
                    pollAutofocusLock(maxWaitMs = 550L, pollIntervalMs = 75L)
                } finally {
                    withContext(NonCancellable) {
                        runCatching { sendControlU16(SonyControlCode.SHUTTER_S1_HALF_PRESS, 1) }
                    }
                }
                movedPoint
            }
        }
    }

    /** Cancels active Touch Tracking via `0xD2E5`. */
    suspend fun cancelTouchTracking() = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        runCatching { sendControlU16(SonyControlCode.REMOTE_TOUCH_CANCEL, 2) }
        delay(60)
        runCatching { sendControlU16(SonyControlCode.REMOTE_TOUCH_CANCEL, 1) }
    }

    /** Enumerates photos/RAW files on the camera's SD card via standard USB-PTP (newest first, cancellable). */
    suspend fun listMediaItems(limit: Int = 200): List<UsbCameraMediaItem> = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        if (!supportsMediaListing) {
            throw UsbPtpException("当前相机在 USB「电脑遥控」模式下不开放 SD 卡相册；如需有线读卡导图，请把相机「USB 连接」切为「MTP」后重新连接")
        }
        val allHandles = commandMutex.withLock {
            val storageResp = channel.execute(PtpOpCode.GET_STORAGE_IDS, timeoutMs = 8000)
            val storageIds = if (storageResp.code == PtpResponseCode.OK) {
                parseU32Array(storageResp.data).filter { it != 0 }
            } else {
                listOf(0xFFFF_FFFF.toInt())
            }

            val list = ArrayList<Pair<Int, Int>>() // (storageId, handle)
            for (sid in storageIds.ifEmpty { listOf(0xFFFF_FFFF.toInt()) }) {
                val handlesResp = channel.execute(
                    PtpOpCode.GET_OBJECT_HANDLES,
                    intArrayOf(sid, 0, 0),
                    timeoutMs = 20_000
                )
                if (handlesResp.code == PtpResponseCode.OK) {
                    val handles = parseU32Array(handlesResp.data)
                    for (h in handles) {
                        if (h != 0 && h != PtpOpCode.SONY_LIVEVIEW_OBJECT_HANDLE) {
                            list.add(sid to h)
                        }
                    }
                }
            }
            list
        }

        // Newest handles are typically at the end; fetch metadata per-item so cancellation & commands stay responsive.
        val recent = allHandles.asReversed().take(limit)
        val items = ArrayList<UsbCameraMediaItem>(recent.size)
        for ((sid, handle) in recent) {
            currentCoroutineContext().ensureActive()
            val infoResp = commandMutex.withLock {
                runCatching {
                    channel.execute(PtpOpCode.GET_OBJECT_INFO, intArrayOf(handle), timeoutMs = 2500)
                }.getOrNull()
            } ?: continue
            if (infoResp.code != PtpResponseCode.OK || infoResp.data.size < 52) continue
            val parsed = parseObjectInfo(handle = handle, fallbackStorageId = sid, data = infoResp.data)
            if (parsed != null && parsed.fileName.isNotBlank() && parsed.objectFormat != 0x3001) {
                items.add(parsed)
            }
        }
        items
    }

    /** Fetches the compact JPEG thumbnail for [handle] via USB-PTP `GetThumb (0x100A)`. */
    suspend fun fetchThumbnail(handle: Int): ByteArray? = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        commandMutex.withLock {
            val resp = channel.execute(PtpOpCode.GET_THUMB, intArrayOf(handle), timeoutMs = 4000)
            if (resp.code == PtpResponseCode.OK && resp.data.isNotEmpty()) resp.data else null
        }
    }

    /** Downloads the full original file (JPEG / ARW / video) over USB-PTP in 4 MiB chunks when supported. */
    suspend fun downloadOriginal(
        item: UsbCameraMediaItem,
        onChunk: (bytes: ByteArray, totalRead: Long) -> Unit
    ) = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        val chunkSize = 4 * 1024 * 1024
        var offset = 0L

        if (item.sizeBytes > chunkSize) {
            // Try GetPartialObject (0x101B) for large ARWs so memory stays bounded at 4 MiB.
            // Only fall back to GetObject if the very first chunk (offset == 0) is unsupported;
            // a failure mid-transfer MUST throw so partial bytes are never concatenated with GetObject!
            while (offset < item.sizeBytes) {
                currentCoroutineContext().ensureActive()
                val reqSize = minOf(chunkSize.toLong(), item.sizeBytes - offset).toInt()
                val resp = commandMutex.withLock {
                    channel.execute(
                        PtpOpCode.GET_PARTIAL_OBJECT,
                        intArrayOf(item.handle, offset.toInt(), reqSize),
                        timeoutMs = 15_000
                    )
                }
                if (resp.code == PtpResponseCode.OK && resp.data.isNotEmpty()) {
                    offset += resp.data.size
                    onChunk(resp.data, offset)
                } else if (offset == 0L && resp.code == PtpResponseCode.OP_NOT_SUPPORTED) {
                    break // Camera doesn't support GetPartialObject; fall back to GetObject below.
                } else {
                    throw UsbPtpException(
                        "GetPartialObject failed at offset $offset/${item.sizeBytes}: 0x${resp.code.toString(16)}",
                        resp.code
                    )
                }
            }
            if (offset >= item.sizeBytes) return@withContext
        }

        // Standard single-shot GetObject (0x1009)
        val fullResp = commandMutex.withLock {
            channel.execute(PtpOpCode.GET_OBJECT, intArrayOf(item.handle), timeoutMs = 30_000)
        }
        if (fullResp.code != PtpResponseCode.OK || fullResp.data.isEmpty()) {
            throw UsbPtpException("GetObject failed: 0x${fullResp.code.toString(16)}", fullResp.code)
        }
        onChunk(fullResp.data, fullResp.data.size.toLong())
    }

    /** Immediately closes the underlying USB transport without waiting on [commandMutex] (safe for onCleared / detach). */
    fun forceClose() {
        isConnected = false
        runCatching { transport.close() }
    }

    suspend fun disconnect() = withContext(Dispatchers.IO) {
        isConnected = false
        try {
            commandMutex.withLock {
                // Do NOT send CLOSE_SESSION (0x1003): on Sony α6400, CLOSE_SESSION shuts down the
                // camera's USB PTP listener until the cable is replugged or the camera is restarted.
                // Simply releasing the USB interface allows instant reconnect via SESSION_ALREADY_OPEN.
                transport.close()
            }
        } catch (_: Throwable) {
            runCatching { transport.close() }
        }
    }

    private suspend fun sendControlU16(controlCode: Int, value: Int) {
        val payload = ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN).putShort(value.toShort()).array()
        commandMutex.withLock {
            val resp = channel.execute(
                opCode = PtpOpCode.SONY_SDIO_CONTROL_DEVICE,
                parameters = intArrayOf(controlCode),
                dataOut = payload
            )
            if (resp.code != PtpResponseCode.OK) {
                throw UsbPtpException("Control 0x${controlCode.toString(16)} failed: 0x${resp.code.toString(16)}", resp.code)
            }
        }
    }

    companion object {
        /**
         * Extracts the embedded JPEG (`0xFF 0xD8` .. `0xFF 0xD9`) from a Sony USB LiveView `0xFFFFC002` payload.
         */
        fun extractJpegFromLiveViewPayload(payload: ByteArray): ByteArray? {
            var soi = -1
            val searchLimit = minOf(payload.size - 1, 4096)
            for (i in 0 until searchLimit) {
                if ((payload[i].toInt() and 0xFF) == 0xFF && (payload[i + 1].toInt() and 0xFF) == 0xD8) {
                    soi = i
                    break
                }
            }
            if (soi < 0) return null
            if (soi == 0) return payload
            return payload.copyOfRange(soi, payload.size)
        }

        fun parseU32Array(data: ByteArray): List<Int> {
            if (data.size < 4) return emptyList()
            val buf = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
            val count = buf.int.coerceIn(0, (buf.remaining() / 4))
            return List(count) { buf.int }
        }

        fun parseObjectInfo(handle: Int, fallbackStorageId: Int, data: ByteArray): UsbCameraMediaItem? {
            if (data.size < 52) return null
            return try {
                val buf = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
                val storageId = buf.int
                val objectFormat = buf.short.toInt() and 0xFFFF
                buf.short // protectionStatus
                val compressedSize = buf.int.toLong() and 0xFFFF_FFFFL
                // Skip thumbFormat(2), thumbSize(4), thumbW(4), thumbH(4), imgW(4), imgH(4),
                // imgBitDepth(4), parentObject(4), assocType(2), assocDesc(4), seqNum(4) = 40 bytes
                buf.position(52)
                val fileName = readPtpString(buf)
                val captureDate = readPtpString(buf)
                UsbCameraMediaItem(
                    handle = handle,
                    storageId = if (storageId != 0) storageId else fallbackStorageId,
                    objectFormat = objectFormat,
                    fileName = fileName,
                    sizeBytes = compressedSize,
                    captureDate = captureDate
                )
            } catch (_: Throwable) {
                null
            }
        }

        private data class ParsedDeviceInfo(
            val summary: UsbCameraDeviceSummary,
            val operationsSupported: Set<Int>
        )

        private fun parseDeviceInfo(data: ByteArray): ParsedDeviceInfo {
            if (data.size < 16) return ParsedDeviceInfo(UsbCameraDeviceSummary("Sony", "Sony Camera", ""), emptySet())
            return try {
                val buf = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
                buf.short // standardVersion
                buf.int   // vendorExtensionId
                buf.short // vendorExtensionVersion
                skipPtpString(buf) // vendorExtensionDesc
                buf.short // functionalMode
                val ops = readU16Set(buf) // operationsSupported
                skipU16Array(buf) // eventsSupported
                skipU16Array(buf) // devicePropertiesSupported
                skipU16Array(buf) // captureFormats
                skipU16Array(buf) // imageFormats
                val manufacturer = readPtpString(buf).ifBlank { "Sony" }
                val model = readPtpString(buf).ifBlank { "Sony Camera" }
                val version = readPtpString(buf)
                ParsedDeviceInfo(UsbCameraDeviceSummary(manufacturer, model, version), ops)
            } catch (_: Throwable) {
                ParsedDeviceInfo(UsbCameraDeviceSummary("Sony", "Sony Camera", ""), emptySet())
            }
        }

        private fun readU16Set(buf: ByteBuffer): Set<Int> {
            if (buf.remaining() < 4) return emptySet()
            val n = buf.int.coerceIn(0, buf.remaining() / 2)
            val set = HashSet<Int>(n)
            for (i in 0 until n) {
                set.add(buf.short.toInt() and 0xFFFF)
            }
            return set
        }

        private fun skipU16Array(buf: ByteBuffer) {
            val n = buf.int
            buf.position(buf.position() + n * 2)
        }

        private fun skipPtpString(buf: ByteBuffer) {
            val n = buf.get().toInt() and 0xFF
            buf.position(buf.position() + n * 2)
        }

        private fun readPtpString(buf: ByteBuffer): String {
            if (buf.remaining() < 1) return ""
            val n = buf.get().toInt() and 0xFF
            if (n == 0 || buf.remaining() < n * 2) return ""
            val chars = CharArray(n) { buf.short.toInt().toChar() }
            return String(chars).trimEnd('\u0000')
        }
    }
}
