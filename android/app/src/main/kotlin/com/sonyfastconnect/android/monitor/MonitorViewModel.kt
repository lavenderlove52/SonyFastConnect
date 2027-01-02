package com.sonyfastconnect.android.monitor

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.os.SystemClock
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.sonyfastconnect.android.usb.AndroidUsbBulkTransport
import com.sonyfastconnect.protocol.SonyDeviceProperty
import com.sonyfastconnect.protocol.SonyPropertyCode
import com.sonyfastconnect.protocol.SonyUsbCameraSession
import com.sonyfastconnect.protocol.UsbCameraDeviceSummary
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

data class MonitorUiState(
    val isConnected: Boolean = false,
    val isDemoMode: Boolean = false,
    val isConnecting: Boolean = false,
    val connectedDeviceId: Int? = null,
    val deviceSummary: UsbCameraDeviceSummary? = null,
    val statusText: String = "请用 USB 数据线连接索尼相机（相机设「电脑遥控」）",
    val liveFrame: Bitmap? = null,
    val frameVersion: Long = 0L, // Increments even when reusing double-buffered Bitmaps so Compose redraws
    val fps: Int = 0,
    val properties: Map<Int, SonyDeviceProperty> = emptyMap(),
    val activePropCode: Int? = null,
    val isRecording: Boolean = false,
    val recordingSeconds: Int = 0,
    val isBusyAction: Boolean = false,
    val focusPoint: Pair<Float, Float>? = null,
    val hasTouchTracking: Boolean = false,
    val activeLookName: String = BuiltInFilmLook.NONE.label,
    val savedLuts: List<SavedCubeLut> = emptyList(),
    val customPresets: List<CameraScenePreset> = emptyList(),
    val isApplyingPreset: Boolean = false,
    val showFocusPeaking: Boolean = false,
    val showZebra: Boolean = false,
    val showHistogram: Boolean = true,
    val histogramBins: FloatArray? = null,
    val maxFps: Int = 30,
    val zoomScale: Float = 1f,
    val panX: Float = 0f,
    val panY: Float = 0f
)

class MonitorViewModel : ViewModel() {
    private val _uiState = MutableStateFlow(MonitorUiState())
    val uiState: StateFlow<MonitorUiState> = _uiState.asStateFlow()

    private var session: SonyUsbCameraSession? = null
    private var liveViewJob: Job? = null
    private var propertyPollJob: Job? = null
    private var recordingTimerJob: Job? = null
    private var focusFadeJob: Job? = null
    private val connectInFlight = AtomicBoolean(false)
    @Volatile
    private var lastPropertyWriteMs: Long = 0L
    private var lutStore: AndroidLutLibraryStore? = null
    private var presetStore: AndroidPresetStore? = null

    @Volatile
    private var activeLut: CubeLut3D? = null

    @Volatile
    private var pausedForGallery: Boolean = false

    @Volatile
    private var pausedForBackground: Boolean = false

    val currentSession: SonyUsbCameraSession? get() = session
    val currentActiveLut: CubeLut3D? get() = activeLut

    fun initStores(context: android.content.Context) {
        if (lutStore == null) {
            val store = AndroidLutLibraryStore(context.filesDir)
            lutStore = store
            _uiState.update { it.copy(savedLuts = store.listSaved()) }
        }
        if (presetStore == null) {
            val pStore = AndroidPresetStore(context)
            presetStore = pStore
            _uiState.update { it.copy(customPresets = pStore.loadCustomPresets()) }
        }
    }

    /** One-tap batch apply of a scene preference preset to the connected Sony camera + monitor HUD. */
    fun applyScenePreset(preset: CameraScenePreset) {
        // Apply monitor-side HUD & LUT immediately even if camera isn't connected yet.
        preset.monitorLook?.let { selectBuiltInLook(it) }
        _uiState.update { cur ->
            cur.copy(
                showZebra = preset.enableZebra ?: cur.showZebra,
                showFocusPeaking = preset.enablePeaking ?: cur.showFocusPeaking,
                showHistogram = preset.enableHistogram ?: cur.showHistogram
            )
        }

        val activeSession = session
        if (activeSession == null && !_uiState.value.isDemoMode) {
            _uiState.update { it.copy(statusText = "已应用监看偏好「${preset.name}」（连接相机后可自动下发机身参数）") }
            return
        }
        if (_uiState.value.isApplyingPreset) return

        if (activeSession == null && _uiState.value.isDemoMode) {
            val nextProps = _uiState.value.properties.toMutableMap()
            var applied = 0
            for ((code, target) in preset.propertyTargets) {
                val prop = nextProps[code] ?: continue
                val chosen = BuiltInCameraPresets.nearestSettableValue(prop, target) ?: continue
                nextProps[code] = prop.copy(currentInt = chosen)
                applied++
            }
            _uiState.update {
                it.copy(
                    properties = nextProps,
                    statusText = "演示模式已套用「${preset.name}」：${applied} 项参数生效"
                )
            }
            return
        }
        val realSession = activeSession ?: return

        viewModelScope.launch {
            _uiState.update { it.copy(isApplyingPreset = true, statusText = "正在一键套用「${preset.name}」...") }
            var applied = 0
            var skipped = 0
            try {
                // Refresh latest camera properties so we check up-to-date writability & settableValues.
                refreshProperties()
                val props = _uiState.value.properties
                for ((code, target) in preset.propertyTargets) {
                    val prop = props[code]
                    if (prop == null || !prop.isInteractive) {
                        skipped++
                        continue
                    }
                    val chosen = BuiltInCameraPresets.nearestSettableValue(prop, target)
                    if (chosen == null) {
                        skipped++
                        continue
                    }
                    if (chosen == prop.currentInt) {
                        applied++
                        continue
                    }
                    val ok = runCatching { realSession.setProperty(prop, chosen) }.isSuccess
                    if (ok) applied++ else skipped++
                }
                refreshProperties()
                _uiState.update {
                    it.copy(
                        statusText = "已套用「${preset.name}」：${applied} 项生效" +
                            if (skipped > 0) "，${skipped} 项受当前模式限制跳过" else ""
                    )
                }
            } finally {
                _uiState.update { it.copy(isApplyingPreset = false) }
            }
        }
    }

    /** Captures current camera parameters + monitor assist flags as a reusable custom preset. */
    fun saveCurrentAsPreset(rawName: String) {
        val name = rawName.trim().ifBlank { "我的偏好" }
        val st = _uiState.value
        val captureCodes = listOf(
            SonyPropertyCode.SHUTTER_SPEED,
            SonyPropertyCode.F_NUMBER,
            SonyPropertyCode.ISO,
            SonyPropertyCode.EXPOSURE_BIAS,
            SonyPropertyCode.WHITE_BALANCE,
            SonyPropertyCode.FOCUS_MODE,
            SonyPropertyCode.FOCUS_AREA,
            SonyPropertyCode.DRIVE_MODE,
            SonyPropertyCode.PICTURE_PROFILE
        )
        val targets = LinkedHashMap<Int, Long>()
        val summaryParts = ArrayList<String>()
        for (code in captureCodes) {
            val prop = st.properties[code] ?: continue
            targets[code] = prop.currentInt
            if (summaryParts.size < 5) {
                summaryParts.add(prop.formattedCurrentValue())
            }
        }
        val currentLook = BuiltInFilmLook.entries.firstOrNull { it.label == st.activeLookName }
        val newPreset = CameraScenePreset(
            id = "custom-${System.currentTimeMillis()}",
            name = name,
            summary = summaryParts.joinToString(" · ").ifBlank { "自定义监看偏好" },
            propertyTargets = targets,
            monitorLook = currentLook,
            enableZebra = st.showZebra,
            enablePeaking = st.showFocusPeaking,
            enableHistogram = st.showHistogram,
            isCustom = true
        )
        val nextList = listOf(newPreset) + st.customPresets
        presetStore?.saveCustomPresets(nextList)
        _uiState.update { it.copy(customPresets = nextList, statusText = "已保存当前参数为偏好「$name」") }
    }

    fun deleteCustomPreset(id: String) {
        val nextList = _uiState.value.customPresets.filterNot { it.id == id }
        presetStore?.saveCustomPresets(nextList)
        _uiState.update { it.copy(customPresets = nextList, statusText = "已删除自定义偏好") }
    }

    /** One-tap switch camera to MF (ideal right after tapping road to focus in car POV). */
    fun quickLockMF() {
        val prop = _uiState.value.properties[SonyPropertyCode.FOCUS_MODE]
        if (prop == null || !prop.isInteractive) {
            _uiState.update { it.copy(statusText = "当前镜头/机身不支持远程切 MF") }
            return
        }
        setPropertyValue(SonyPropertyCode.FOCUS_MODE, 0x0001L)
        _uiState.update { it.copy(statusText = "已切换至 MF 锁定当前焦距") }
    }

    /** Starts an offline animated demo feed so users can explore the pro monitor without a camera. */
    fun startDemoMode() {
        viewModelScope.launch {
            disconnectInternal(force = false)
            _uiState.update {
                it.copy(
                    isConnected = true,
                    isDemoMode = true,
                    isConnecting = false,
                    connectedDeviceId = null,
                    deviceSummary = UsbCameraDeviceSummary("Sony", "α6400 演示模式", "DEMO"),
                    properties = DemoLiveViewGenerator.createMockProperties(),
                    statusText = "已进入离线演示模式（可体验全部 LUT / 峰值 / 斑马 / 参数）"
                )
            }
            startDemoLiveViewLoop()
        }
    }

    fun reportStatus(message: String) {
        _uiState.update { it.copy(statusText = message) }
    }

    /** Builds a copyable diagnostic report of the current USB session, 0x9209 properties, and recent PTP traces. */
    fun buildDiagnosticReport(): String {
        val st = _uiState.value
        val activeSession = session
        val header = buildString {
            appendLine("=== SonyFastConnect Android USB 诊断 ===")
            appendLine("UI Connected: ${st.isConnected} | Demo: ${st.isDemoMode} | FPS: ${st.fps}/${st.maxFps} | REC: ${st.isRecording}")
            appendLine("Status: ${st.statusText}")
        }
        return if (activeSession != null) {
            header + activeSession.buildDiagnosticReport(st.properties)
        } else {
            header + "Session: null (未连接相机)\n"
        }
    }

    fun connectUsbDevice(usbManager: UsbManager, device: UsbDevice) {
        val cur = _uiState.value
        if (cur.isConnected && !cur.isDemoMode && cur.connectedDeviceId == device.deviceId && session?.isConnected == true) {
            return
        }
        // Synchronously claim connectInFlight BEFORE launching coroutine so concurrent onCreate /
        // ATTACHED / PERMISSION callbacks can never race to openDevice() + claimInterface().
        if (!connectInFlight.compareAndSet(false, true)) {
            _uiState.update { it.copy(statusText = "正在连接中，请稍候...") }
            return
        }
        _uiState.update {
            it.copy(
                isConnecting = true,
                statusText = "正在通过 USB-PTP 连接 ${device.productName ?: "Sony 相机"}..."
            )
        }
        viewModelScope.launch {
            var openedTransport: AndroidUsbBulkTransport? = null
            try {
                disconnectInternal(force = false)
                val transport = AndroidUsbBulkTransport.open(usbManager, device)
                openedTransport = transport
                val newSession = SonyUsbCameraSession(transport)
                val summary = kotlinx.coroutines.withTimeout(10_000L) {
                    newSession.connect()
                }
                session = newSession
                _uiState.update {
                    it.copy(
                        isConnected = true,
                        isDemoMode = false,
                        isConnecting = false,
                        connectedDeviceId = device.deviceId,
                        deviceSummary = summary,
                        statusText = if (newSession.isMtpOnlyMode) {
                            "已连接 ${summary.model}（USB MTP 相册模式）"
                        } else {
                            "已连接 ${summary.model}（USB 有线）"
                        }
                    )
                }
                if (!newSession.isMtpOnlyMode) {
                    startLiveViewLoop()
                    startPropertyPollLoop()
                }
            } catch (e: Throwable) {
                runCatching { openedTransport?.close() }
                _uiState.update {
                    it.copy(
                        isConnected = false,
                        isConnecting = false,
                        connectedDeviceId = null,
                        deviceSummary = null,
                        statusText = "USB 连接失败：${e.message ?: e.javaClass.simpleName}"
                    )
                }
            } finally {
                connectInFlight.set(false)
            }
        }
    }

    fun disconnect(force: Boolean = false) {
        if (force) {
            liveViewJob?.cancel(); liveViewJob = null
            propertyPollJob?.cancel(); propertyPollJob = null
            recordingTimerJob?.cancel(); recordingTimerJob = null
            focusFadeJob?.cancel(); focusFadeJob = null
            session?.forceClose()
            session = null
            val saved = lutStore?.listSaved() ?: emptyList()
            val presets = presetStore?.loadCustomPresets() ?: emptyList()
            _uiState.value = MonitorUiState(statusText = "USB 相机已断开", savedLuts = saved, customPresets = presets)
            return
        }
        viewModelScope.launch {
            disconnectInternal(force = false)
            val saved = lutStore?.listSaved() ?: emptyList()
            val presets = presetStore?.loadCustomPresets() ?: emptyList()
            _uiState.value = MonitorUiState(statusText = "已断开 USB 连接", savedLuts = saved, customPresets = presets)
        }
    }

    fun toggleFocusPeaking() {
        _uiState.update { it.copy(showFocusPeaking = !it.showFocusPeaking) }
    }

    fun toggleZebra() {
        _uiState.update { it.copy(showZebra = !it.showZebra) }
    }

    fun toggleHistogram() {
        _uiState.update {
            val next = !it.showHistogram
            it.copy(showHistogram = next, histogramBins = if (next) it.histogramBins else null)
        }
    }

    fun cycleMaxFps() {
        val levels = listOf(10, 15, 20, 25, 30)
        _uiState.update {
            val idx = levels.indexOf(it.maxFps)
            val next = levels[(idx + 1) % levels.size]
            it.copy(maxFps = next, statusText = "取景帧率上限：${next} fps")
        }
    }

    fun cycleZoom() {
        _uiState.update {
            val next = when {
                it.zoomScale < 1.5f -> 2f
                it.zoomScale < 3.5f -> 4f
                else -> 1f
            }
            it.copy(zoomScale = next, panX = if (next <= 1.01f) 0f else it.panX, panY = if (next <= 1.01f) 0f else it.panY)
        }
    }

    fun toggleDoubleTapZoom() {
        _uiState.update {
            val next = if (it.zoomScale > 1.2f) 1f else 2.5f
            it.copy(zoomScale = next, panX = 0f, panY = 0f)
        }
    }

    fun applyZoomAndPan(
        zoomChange: Float,
        panDx: Float,
        panDy: Float,
        containerW: Float,
        containerH: Float
    ) {
        _uiState.update {
            val nextScale = (it.zoomScale * zoomChange).coerceIn(1f, 5f)
            if (nextScale <= 1.01f) {
                it.copy(zoomScale = 1f, panX = 0f, panY = 0f)
            } else {
                val maxOffX = containerW * (nextScale - 1f) / 2f
                val maxOffY = containerH * (nextScale - 1f) / 2f
                it.copy(
                    zoomScale = nextScale,
                    panX = (it.panX + panDx).coerceIn(-maxOffX, maxOffX),
                    panY = (it.panY + panDy).coerceIn(-maxOffY, maxOffY)
                )
            }
        }
    }

    /** Cycles focus area size (点:S -> 点:M -> 点:L -> 扩展点 -> 区 -> 广域) and shows the resized reticle briefly. */
    fun cycleFocusAreaSize() {
        val prop = _uiState.value.properties[SonyPropertyCode.FOCUS_AREA]
        if (prop == null || !prop.isInteractive) {
            _uiState.update { it.copy(statusText = "当前模式不支持远程调整对焦区域") }
            return
        }
        val preferredOrder = listOf(0x0101L, 0x0102L, 0x0103L, 0x0104L, 0x0002L, 0x0001L)
        val available = preferredOrder.filter { it in prop.settableValues }.ifEmpty { prop.settableValues }
        if (available.isEmpty()) return
        val idx = available.indexOf(prop.currentInt)
        val next = available[(idx + 1) % available.size]
        setPropertyValue(SonyPropertyCode.FOCUS_AREA, next)
        // Briefly preview the focus reticle at the current focus point (or center) so the user sees the new box size
        focusFadeJob?.cancel()
        val previewPt = _uiState.value.focusPoint ?: (0.5f to 0.5f)
        _uiState.update {
            it.copy(
                focusPoint = previewPt,
                statusText = "对焦区域已切换：${SonyDeviceProperty.format(SonyPropertyCode.FOCUS_AREA, next)}"
            )
        }
        focusFadeJob = viewModelScope.launch {
            delay(2500)
            _uiState.update { it.copy(focusPoint = null) }
        }
    }

    fun updateZoomPan(dx: Float, dy: Float, maxOffsetX: Float, maxOffsetY: Float) {
        _uiState.update {
            if (it.zoomScale <= 1.01f) return@update it
            it.copy(
                panX = (it.panX + dx).coerceIn(-maxOffsetX, maxOffsetX),
                panY = (it.panY + dy).coerceIn(-maxOffsetY, maxOffsetY)
            )
        }
    }

    fun pauseLiveViewForGallery() {
        pausedForGallery = true
        liveViewJob?.cancel()
        liveViewJob = null
    }

    fun resumeLiveViewFromGallery() {
        pausedForGallery = false
        if (!pausedForBackground && liveViewJob == null) {
            if (session?.isConnected == true) {
                startLiveViewLoop()
            } else if (_uiState.value.isDemoMode) {
                startDemoLiveViewLoop()
            }
        }
    }

    fun pauseForBackground() {
        pausedForBackground = true
        liveViewJob?.cancel(); liveViewJob = null
        propertyPollJob?.cancel(); propertyPollJob = null
    }

    fun resumeFromBackground() {
        pausedForBackground = false
        if (session?.isConnected == true) {
            if (!pausedForGallery && liveViewJob == null) startLiveViewLoop()
            if (propertyPollJob == null) startPropertyPollLoop()
        } else if (_uiState.value.isDemoMode) {
            if (!pausedForGallery && liveViewJob == null) startDemoLiveViewLoop()
        }
    }

    fun selectBuiltInLook(look: BuiltInFilmLook) {
        viewModelScope.launch(Dispatchers.Default) {
            val lut = CubeLut3D.builtIn(look)
            activeLut = lut
            _uiState.update {
                it.copy(
                    activeLookName = look.label,
                    statusText = if (lut == null) "监看滤镜：原片" else "已开启实时监看：${look.label}"
                )
            }
        }
    }

    fun selectSavedLut(saved: SavedCubeLut) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val text = saved.file.readText()
                val parsed = CubeLut3D.parse(saved.name, text)
                activeLut = parsed
                _uiState.update {
                    it.copy(
                        activeLookName = "LUT: ${parsed.name}",
                        statusText = "已切换 LUT：${parsed.name}"
                    )
                }
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "加载 LUT 失败：${e.message}") }
            }
        }
    }

    fun deleteSavedLut(saved: SavedCubeLut) {
        viewModelScope.launch(Dispatchers.IO) {
            val store = lutStore ?: return@launch
            store.delete(saved)
            val wasActive = _uiState.value.activeLookName == "LUT: ${saved.name}"
            if (wasActive) activeLut = null
            _uiState.update {
                it.copy(
                    savedLuts = store.listSaved(),
                    activeLookName = if (wasActive) BuiltInFilmLook.NONE.label else it.activeLookName,
                    statusText = "已删除 LUT：${saved.name}"
                )
            }
        }
    }

    fun loadCustomCubeLut(name: String, content: String) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val store = lutStore
                val parsed = if (store != null) {
                    val (_, lut) = store.importCube(name, content)
                    _uiState.update { it.copy(savedLuts = store.listSaved()) }
                    lut
                } else {
                    CubeLut3D.parse(name, content)
                }
                activeLut = parsed
                _uiState.update {
                    it.copy(
                        activeLookName = "LUT: ${parsed.name}",
                        statusText = "已导入并保存 .cube LUT：${parsed.name} (${parsed.dimension}³)"
                    )
                }
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "导入 .cube 失败：${e.message}") }
            }
        }
    }

    fun selectProperty(code: Int?) {
        _uiState.update { it.copy(activePropCode = if (it.activePropCode == code) null else code) }
    }

    fun setPropertyValue(code: Int, newValue: Long) {
        val prop = _uiState.value.properties[code] ?: return
        if (_uiState.value.isDemoMode && session == null) {
            val next = _uiState.value.properties.toMutableMap()
            next[code] = prop.copy(currentInt = newValue)
            _uiState.update { it.copy(properties = next, statusText = "演示参数已更新：${next[code]?.formattedCurrentValue()}") }
            return
        }
        val activeSession = session ?: return
        lastPropertyWriteMs = SystemClock.elapsedRealtime()
        // Optimistic update so the selected chip responds immediately on the first tap.
        _uiState.update { cur ->
            val next = cur.properties.toMutableMap()
            next[code] = prop.copy(currentInt = newValue)
            cur.copy(properties = next)
        }
        viewModelScope.launch {
            try {
                activeSession.setProperty(prop, newValue)
                delay(180)
                refreshProperties()
                // α6400 occasionally drops a property write if it collided with LiveView/AF settle; retry once.
                if (_uiState.value.properties[code]?.currentInt != newValue) {
                    activeSession.setProperty(prop, newValue)
                    delay(180)
                    refreshProperties()
                }
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "设置参数失败：${e.message}") }
                refreshProperties()
            }
        }
    }

    fun stepPropertyValue(code: Int, delta: Int) {
        val activeSession = session ?: return
        lastPropertyWriteMs = SystemClock.elapsedRealtime()
        viewModelScope.launch {
            try {
                activeSession.stepProperty(code, delta)
                delay(160)
                refreshProperties()
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "调节参数失败：${e.message}") }
            }
        }
    }

    fun triggerShutter() {
        if (_uiState.value.isDemoMode && session == null) {
            _uiState.update { it.copy(statusText = "演示模式：咔嚓！已模拟释放快门") }
            return
        }
        val activeSession = session ?: return
        if (_uiState.value.isBusyAction) return
        viewModelScope.launch {
            _uiState.update { it.copy(isBusyAction = true, statusText = "拍摄中...") }
            try {
                activeSession.triggerShutter()
                _uiState.update { it.copy(statusText = "已释放快门") }
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "快门失败：${e.message}") }
            } finally {
                _uiState.update { it.copy(isBusyAction = false) }
            }
        }
    }

    fun toggleRecord() {
        if (_uiState.value.isDemoMode && session == null) {
            val nextRec = !_uiState.value.isRecording
            _uiState.update {
                it.copy(
                    isRecording = nextRec,
                    statusText = if (nextRec) "演示模式：开始模拟录影" else "演示模式：已停止录影"
                )
            }
            if (nextRec) startRecordingTimer() else stopRecordingTimer()
            return
        }
        val activeSession = session ?: return
        if (_uiState.value.isBusyAction) return
        val wasRecording = _uiState.value.isRecording
        viewModelScope.launch {
            _uiState.update {
                it.copy(
                    isBusyAction = true,
                    statusText = if (wasRecording) "正在停止录影..." else "正在启动录影..."
                )
            }
            try {
                activeSession.toggleMovieRecord()
                delay(350)
                refreshProperties()
                val nowRecording = _uiState.value.isRecording
                _uiState.update {
                    it.copy(
                        statusText = when {
                            nowRecording && !wasRecording -> "已开始录影"
                            !nowRecording && wasRecording -> "已停止录影"
                            !nowRecording -> "相机未启动录影：请确认拨盘在视频档（或菜单「MOVIE 按钮」设为「始终」）"
                            else -> "录影指令已发送"
                        }
                    )
                }
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "录影切换失败：${e.message}") }
            } finally {
                _uiState.update { it.copy(isBusyAction = false) }
            }
        }
    }

    suspend fun stepManualFocusSync(step: Int) {
        if (_uiState.value.isDemoMode && session == null) {
            _uiState.update { it.copy(statusText = "演示模式：MF 微调 ${if (step > 0) "+$step" else "$step"}") }
            return
        }
        val activeSession = session ?: return
        try {
            activeSession.stepManualFocus(step)
        } catch (e: Throwable) {
            _uiState.update { it.copy(statusText = "MF 微调失败：${e.message}") }
        }
    }

    fun stepManualFocus(step: Int) {
        viewModelScope.launch {
            stepManualFocusSync(step)
        }
    }

    fun touchFocus(nx: Float, ny: Float) {
        val isDemo = _uiState.value.isDemoMode && session == null
        val activeSession = session
        if (!isDemo && activeSession == null) return
        focusFadeJob?.cancel()
        _uiState.update { it.copy(focusPoint = nx to ny, hasTouchTracking = true) }
        focusFadeJob = viewModelScope.launch {
            delay(2500)
            _uiState.update { it.copy(focusPoint = null) }
        }
        if (isDemo) {
            _uiState.update { it.copy(statusText = String.format("演示触控对焦：(%.0f%%, %.0f%%)", nx * 100f, ny * 100f)) }
            return
        }
        viewModelScope.launch {
            try {
                val movedPoint = activeSession!!.setTouchFocus(nx, ny)
                _uiState.update {
                    it.copy(
                        statusText = if (movedPoint) "触控对焦完成"
                        else "已触发对焦（请把对焦区域切为「点:S/M/L」自由点以精确指哪打哪）"
                    )
                }
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "触控对焦不支持或失败：${e.message}") }
            }
        }
    }

    fun cancelTouchTracking() {
        if (_uiState.value.isDemoMode && session == null) {
            _uiState.update { it.copy(hasTouchTracking = false, focusPoint = null, statusText = "演示模式：已取消追踪对焦") }
            return
        }
        val activeSession = session ?: return
        viewModelScope.launch {
            activeSession.cancelTouchTracking()
            _uiState.update { it.copy(hasTouchTracking = false, focusPoint = null, statusText = "已取消追踪对焦") }
        }
    }

    private suspend fun refreshProperties() {
        val activeSession = session ?: return
        runCatching {
            val props = activeSession.fetchProperties()
            val recState = props[SonyPropertyCode.RECORDING_STATE]?.currentInt ?: 0L
            val isRecNow = recState == 1L
            val wasRec = _uiState.value.isRecording
            _uiState.update { it.copy(properties = props, isRecording = isRecNow) }
            if (isRecNow && !wasRec) {
                startRecordingTimer()
            } else if (!isRecNow && wasRec) {
                stopRecordingTimer()
            }
        }
    }

    private fun startRecordingTimer() {
        recordingTimerJob?.cancel()
        _uiState.update { it.copy(recordingSeconds = 0) }
        recordingTimerJob = viewModelScope.launch {
            while (isActive) {
                delay(1000)
                _uiState.update { it.copy(recordingSeconds = it.recordingSeconds + 1) }
            }
        }
    }

    private fun stopRecordingTimer() {
        recordingTimerJob?.cancel()
        recordingTimerJob = null
        _uiState.update { it.copy(recordingSeconds = 0) }
    }

    private fun startDemoLiveViewLoop() {
        if (pausedForGallery || pausedForBackground) return
        liveViewJob?.cancel()
        liveViewJob = viewModelScope.launch(Dispatchers.Default) {
            val generator = DemoLiveViewGenerator()
            val processor = LiveViewMonitorProcessor()
            var tick = 0L
            var frameCount = 0
            var windowStart = SystemClock.elapsedRealtime()

            while (isActive && !pausedForGallery && !pausedForBackground && _uiState.value.isDemoMode) {
                val st = _uiState.value
                val targetFps = st.maxFps.coerceIn(10, 30)
                val frameStart = SystemClock.elapsedRealtime()
                val evRaw = st.properties[SonyPropertyCode.EXPOSURE_BIAS]?.currentInt ?: 0L
                val rawFrame = generator.renderFrame(tick++, evRaw)
                val processed = processor.process(
                    src = rawFrame,
                    lut = activeLut,
                    enablePeaking = st.showFocusPeaking,
                    enableZebra = st.showZebra,
                    enableHistogram = st.showHistogram,
                    targetFps = targetFps
                )
                frameCount++
                val now = SystemClock.elapsedRealtime()
                var computedFps: Int? = null
                if (now - windowStart >= 1000L) {
                    computedFps = ((frameCount * 1000.0) / (now - windowStart)).toInt()
                    frameCount = 0
                    windowStart = now
                }
                _uiState.update { cur ->
                    cur.copy(
                        liveFrame = processed.bitmap,
                        frameVersion = cur.frameVersion + 1L,
                        fps = computedFps ?: cur.fps,
                        histogramBins = if (cur.showHistogram) {
                            processed.histogramBins ?: cur.histogramBins
                        } else {
                            null
                        }
                    )
                }
                val minIntervalMs = 1000L / targetFps
                val elapsed = SystemClock.elapsedRealtime() - frameStart
                if (elapsed < minIntervalMs) {
                    delay(minIntervalMs - elapsed)
                }
            }
        }
    }

    private fun startLiveViewLoop() {
        if (pausedForGallery || pausedForBackground) return
        liveViewJob?.cancel()
        liveViewJob = viewModelScope.launch(Dispatchers.IO) {
            // 2-stage Producer-Consumer pipeline:
            // Producer (Dispatchers.IO) fetches USB frames back-to-back while Consumer (Dispatchers.Default)
            // decodes JPEG & runs LUT/histogram/peaking in parallel, eliminating serial CPU stalls.
            val frameChannel = Channel<ByteArray>(Channel.CONFLATED)
            coroutineScope {
                val consumer = launch(Dispatchers.Default) {
                    val processor = LiveViewMonitorProcessor()
                    var frameCount = 0
                    var windowStart = SystemClock.elapsedRealtime()
                    val decodeOpts = BitmapFactory.Options().apply {
                        inPreferredConfig = Bitmap.Config.ARGB_8888
                    }
                    for (jpeg in frameChannel) {
                        if (!isActive || pausedForGallery || pausedForBackground) break
                        val st = _uiState.value
                        val targetFps = st.maxFps.coerceIn(10, 30)
                        val decoded = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, decodeOpts) ?: continue
                        val processed = processor.process(
                            src = decoded,
                            lut = activeLut,
                            enablePeaking = st.showFocusPeaking,
                            enableZebra = st.showZebra,
                            enableHistogram = st.showHistogram,
                            targetFps = targetFps
                        )
                        frameCount++
                        val now = SystemClock.elapsedRealtime()
                        var computedFps: Int? = null
                        if (now - windowStart >= 1000L) {
                            computedFps = ((frameCount * 1000.0) / (now - windowStart)).toInt()
                            frameCount = 0
                            windowStart = now
                        }
                        _uiState.update { cur ->
                            cur.copy(
                                liveFrame = processed.bitmap,
                                frameVersion = cur.frameVersion + 1L,
                                fps = computedFps ?: cur.fps,
                                histogramBins = if (cur.showHistogram) {
                                    processed.histogramBins ?: cur.histogramBins
                                } else {
                                    null
                                }
                            )
                        }
                    }
                }

                try {
                    var lastFrameMs = 0L
                    var consecutiveErrors = 0
                    var consecutiveNulls = 0

                    while (isActive && !pausedForGallery && !pausedForBackground) {
                        val activeSession = session ?: break
                        if (activeSession.isControlActive) {
                            delay(25)
                            continue
                        }
                        val targetFps = _uiState.value.maxFps.coerceIn(10, 30)
                        if (targetFps < 30) {
                            val minIntervalMs = 1000L / targetFps
                            val elapsed = SystemClock.elapsedRealtime() - lastFrameMs
                            if (elapsed < minIntervalMs) {
                                delay(minIntervalMs - elapsed)
                            }
                        }
                        try {
                            val jpeg = activeSession.fetchLiveViewFrame()
                            if (jpeg == null) {
                                if (!activeSession.isControlActive) {
                                    consecutiveNulls++
                                    if (consecutiveNulls == 25 && _uiState.value.liveFrame == null) {
                                        _uiState.update {
                                            it.copy(statusText = "等待相机出画面：请退出相机菜单/回放并轻按快门")
                                        }
                                    }
                                }
                                delay(if (activeSession.isControlActive) 25L else if (consecutiveNulls < 5) 6L else 25L)
                                continue
                            }
                            consecutiveNulls = 0
                            consecutiveErrors = 0
                            lastFrameMs = SystemClock.elapsedRealtime()
                            frameChannel.trySend(jpeg)
                        } catch (e: Throwable) {
                            if (!isActive) break
                            consecutiveErrors++
                            if (consecutiveErrors == 3 || consecutiveErrors % 15 == 0) {
                                _uiState.update {
                                    it.copy(statusText = "取景异常：${e.message ?: e.javaClass.simpleName}")
                                }
                            }
                            delay(120)
                        }
                    }
                } finally {
                    frameChannel.close()
                    consumer.cancel()
                }
            }
        }
    }

    private fun startPropertyPollLoop() {
        if (pausedForBackground) return
        propertyPollJob?.cancel()
        propertyPollJob = viewModelScope.launch(Dispatchers.IO) {
            // Fetch properties immediately on connect so exposure/focus chips populate right away instead of showing "--" for 3s.
            refreshProperties()
            while (isActive && !pausedForBackground) {
                delay(3000)
                if (SystemClock.elapsedRealtime() - lastPropertyWriteMs < 1500L) continue
                if (session?.isControlActive == true) continue
                refreshProperties()
            }
        }
    }

    private suspend fun disconnectInternal(force: Boolean) {
        val oldLv = liveViewJob; liveViewJob = null
        val oldPoll = propertyPollJob; propertyPollJob = null
        recordingTimerJob?.cancel(); recordingTimerJob = null
        focusFadeJob?.cancel(); focusFadeJob = null
        if (force) {
            oldLv?.cancel()
            oldPoll?.cancel()
            session?.forceClose()
        } else {
            // Wait briefly for in-flight bulkTransfer loops to unwind cleanly before releasing the USB interface.
            withTimeoutOrNull(1200L) {
                oldLv?.cancelAndJoin()
                oldPoll?.cancelAndJoin()
            } ?: run {
                oldLv?.cancel()
                oldPoll?.cancel()
            }
            session?.disconnect()
        }
        session = null
    }

    override fun onCleared() {
        super.onCleared()
        liveViewJob?.cancel()
        propertyPollJob?.cancel()
        recordingTimerJob?.cancel()
        focusFadeJob?.cancel()
        // Immediately release USB interface & connection so next launch can claim it cleanly.
        session?.forceClose()
        session = null
    }
}
