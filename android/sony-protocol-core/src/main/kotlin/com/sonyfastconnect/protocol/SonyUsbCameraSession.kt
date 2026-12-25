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

    @Volatile
    var isConnected: Boolean = false
        private set

    @Volatile
    private var skipLiveViewObjectInfo: Boolean = false

    @Volatile
    private var liveViewPrimed: Boolean = false

    @Volatile
    private var negotiatedProtocolVersion: Int = 0x0000012C

    @Volatile
    private var pendingCaptureInRam: Boolean = false

    @Volatile
    var isMtpOnlyMode: Boolean = false
        private set

    @Volatile
    var supportsMediaListing: Boolean = true
        private set

    var deviceSummary: UsbCameraDeviceSummary? = null
        private set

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
            pendingCaptureInRam = false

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
            summary
        }
    }

    /** Fetches a single LiveView JPEG frame via USB-PTP `GetObject(0xFFFFC002)`. Returns `null` if busy. */
    suspend fun fetchLiveViewFrame(): ByteArray? = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        if (isMtpOnlyMode) return@withContext null
        commandMutex.withLock {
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

    /** Updates an interactive property (ISO, Aperture, Shutter, EV, WB, FocusMode) via `0x9205`. */
    suspend fun setProperty(property: SonyDeviceProperty, newValue: Long) = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        val payload = SonyDeviceProperty.encodeValue(property.dataType, newValue)
        commandMutex.withLock {
            val resp = channel.execute(
                opCode = PtpOpCode.SONY_SET_EXT_DEVICE_PROP,
                parameters = intArrayOf(property.code),
                dataOut = payload
            )
            if (resp.code != PtpResponseCode.OK) {
                throw UsbPtpException("SetProp 0x${property.code.toString(16)} failed: 0x${resp.code.toString(16)}", resp.code)
            }
        }
    }

    /**
     * Drains any captured still photos waiting in the camera's PC Remote RAM buffer (`0xFFFFC001`).
     * In α6400 USB PC Remote mode ("PC Only" or "PC+Camera"), Sony holds each shot in RAM until
     * the host reads `0xFFFFC001`; while anything sits in that buffer, movie recording (`0xD2C8`)
     * is rejected by the camera with "Writing to memory card / 文件正在写入中".
     */
    suspend fun drainPendingCaptures(maxObjects: Int = 5): Int = withContext(Dispatchers.IO) {
        if (!isConnected) return@withContext 0
        var drained = 0
        for (i in 0 until maxObjects) {
            val hasPending = commandMutex.withLock {
                val info = channel.execute(
                    opCode = PtpOpCode.GET_OBJECT_INFO,
                    parameters = intArrayOf(PtpOpCode.SONY_CAPTURE_OBJECT_HANDLE),
                    timeoutMs = 1500
                )
                info.code == PtpResponseCode.OK
            }
            if (!hasPending) break
            val ok = commandMutex.withLock {
                val obj = channel.execute(
                    opCode = PtpOpCode.GET_OBJECT,
                    parameters = intArrayOf(PtpOpCode.SONY_CAPTURE_OBJECT_HANDLE),
                    timeoutMs = 15_000
                )
                obj.code == PtpResponseCode.OK
            }
            if (!ok) break
            drained++
            delay(50)
        }
        drained
    }

    /** Triggers S1 half-press -> S2 full-press -> guaranteed release via `0x9207`, then drains PC Remote buffer. */
    suspend fun triggerShutter() = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        pendingCaptureInRam = true
        sendControlU16(SonyControlCode.SHUTTER_S1_HALF_PRESS, 2)
        try {
            delay(120)
            sendControlU16(SonyControlCode.SHUTTER_S2_FULL_PRESS, 2)
            delay(80)
        } finally {
            withContext(NonCancellable) {
                runCatching { sendControlU16(SonyControlCode.SHUTTER_S2_FULL_PRESS, 1) }
                runCatching { sendControlU16(SonyControlCode.SHUTTER_S1_HALF_PRESS, 1) }
            }
        }
        // Let the shot land in the PC Remote RAM buffer and drain it so movie REC isn't blocked later.
        delay(250)
        val drained = runCatching { drainPendingCaptures(maxObjects = 3) }.getOrDefault(0)
        if (drained > 0) {
            pendingCaptureInRam = false
        }
    }

    /**
     * Toggles movie recording via `0xD2C8`.
     * Only drains `0xFFFFC001` if a still photo was actually captured in this session (never sends
     * `GetObjectInfo(0xFFFFC001)` while actively recording, which can stall α6400's USB pipe).
     */
    suspend fun toggleMovieRecord() = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        if (pendingCaptureInRam) {
            val drained = runCatching { drainPendingCaptures(maxObjects = 3) }.getOrDefault(0)
            pendingCaptureInRam = false
            if (drained > 0) {
                // Give α6400 a brief moment to exit PC Remote still-transfer state before starting REC.
                delay(300)
            }
        }
        sendControlU16(SonyControlCode.MOVIE_RECORD, 2)
        try {
            delay(150)
        } finally {
            withContext(NonCancellable) {
                runCatching { sendControlU16(SonyControlCode.MOVIE_RECORD, 1) }
            }
        }
    }

    /**
     * Steps manual focus (`step` in -7..+7, negative = near, positive = far) via `0x9207` (`0xD2D1`).
     */
    suspend fun stepManualFocus(step: Int) = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        val clamped = step.coerceIn(-7, 7).toShort()
        val payload = ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN).putShort(clamped).array()
        commandMutex.withLock {
            val resp = channel.execute(
                opCode = PtpOpCode.SONY_SDIO_CONTROL_DEVICE,
                parameters = intArrayOf(SonyControlCode.MANUAL_FOCUS_STEP),
                dataOut = payload
            )
            if (resp.code != PtpResponseCode.OK) {
                throw UsbPtpException("MF 调焦被相机拒绝 (0x${resp.code.toString(16)})，请确认相机在 MF 模式且镜头支持电控对焦", resp.code)
            }
        }
    }

    /**
     * Touch AF / Tracking at normalized `[0, 1] x [0, 1]` sensor coordinates (mapped to Sony 639x479 grid),
     * followed by an S1 half-press (`0xD2C1`) so the lens actually focuses immediately without pressing the
     * physical shutter button. Returns `true` if the camera accepted the AF point move, `false` if only S1 AF ran.
     */
    suspend fun setTouchFocus(nx: Float, ny: Float): Boolean = withContext(Dispatchers.IO) {
        if (!isConnected) throw UsbPtpException("Camera is not connected")
        val x = (nx.coerceIn(0f, 1f) * 639f).toInt()
        val y = (ny.coerceIn(0f, 1f) * 479f).toInt()
        val packed = (x shl 16) or (y and 0xFFFF)
        val payload = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(packed).array()
        val movedPoint = commandMutex.withLock {
            var resp = channel.execute(
                opCode = PtpOpCode.SONY_SDIO_CONTROL_DEVICE,
                parameters = intArrayOf(SonyControlCode.REMOTE_TOUCH),
                dataOut = payload
            )
            if (resp.code != PtpResponseCode.OK) {
                // α6400 / BIONZ X uses SetExtDeviceProp(0x9205) or SDIOControl(0x9207) on 0xD2DC (Flexible Spot)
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
            resp.code == PtpResponseCode.OK
        }
        // 0xD2DC only moves the AF point; trigger S1 half-press so the camera actually focuses immediately.
        sendControlU16(SonyControlCode.SHUTTER_S1_HALF_PRESS, 2)
        try {
            delay(450)
        } finally {
            withContext(NonCancellable) {
                runCatching { sendControlU16(SonyControlCode.SHUTTER_S1_HALF_PRESS, 1) }
            }
        }
        movedPoint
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
