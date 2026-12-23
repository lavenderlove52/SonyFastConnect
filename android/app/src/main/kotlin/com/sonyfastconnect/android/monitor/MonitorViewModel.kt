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
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.File

data class MonitorUiState(
    val isConnected: Boolean = false,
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

        val activeSession = session ?: run {
            _uiState.update { it.copy(statusText = "已应用监看偏好「${preset.name}」（连接相机后可自动下发机身参数）") }
            return
        }
        if (_uiState.value.isApplyingPreset) return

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
                    val ok = runCatching { activeSession.setProperty(prop, chosen) }.isSuccess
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

    fun connectUsbDevice(usbManager: UsbManager, device: UsbDevice) {
        if (_uiState.value.isConnecting) return
        viewModelScope.launch {
            disconnectInternal(force = false)
            _uiState.update {
                it.copy(
                    isConnecting = true,
                    statusText = "正在通过 USB-PTP 连接 ${device.productName ?: "Sony 相机"}..."
                )
            }
            try {
                val transport = AndroidUsbBulkTransport.open(usbManager, device)
                val newSession = SonyUsbCameraSession(transport)
                val summary = newSession.connect()
                session = newSession
                _uiState.update {
                    it.copy(
                        isConnected = true,
                        isConnecting = false,
                        connectedDeviceId = device.deviceId,
                        deviceSummary = summary,
                        statusText = "已连接 ${summary.model}（USB 有线）"
                    )
                }
                refreshProperties()
                startLiveViewLoop()
                startPropertyPollLoop()
            } catch (e: Throwable) {
                _uiState.update {
                    it.copy(
                        isConnected = false,
                        isConnecting = false,
                        connectedDeviceId = null,
                        statusText = "USB 连接失败：${e.message ?: "未知错误"}"
                    )
                }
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
                it.zoomScale < 3.0f -> 4f
                else -> 1f
            }
            it.copy(zoomScale = next, panX = if (next <= 1.01f) 0f else it.panX, panY = if (next <= 1.01f) 0f else it.panY)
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
        if (session?.isConnected == true && !pausedForBackground && liveViewJob == null) {
            startLiveViewLoop()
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
        val activeSession = session ?: return
        val prop = _uiState.value.properties[code] ?: return
        viewModelScope.launch {
            try {
                activeSession.setProperty(prop, newValue)
                refreshProperties()
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "设置参数失败：${e.message}") }
            }
        }
    }

    fun triggerShutter() {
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
        val activeSession = session ?: return
        if (_uiState.value.isBusyAction) return
        viewModelScope.launch {
            _uiState.update { it.copy(isBusyAction = true) }
            try {
                activeSession.toggleMovieRecord()
                delay(200)
                refreshProperties()
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "录影切换失败：${e.message}") }
            } finally {
                _uiState.update { it.copy(isBusyAction = false) }
            }
        }
    }

    fun stepManualFocus(step: Int) {
        val activeSession = session ?: return
        viewModelScope.launch {
            try {
                activeSession.stepManualFocus(step)
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "MF 微调失败：${e.message}") }
            }
        }
    }

    fun touchFocus(nx: Float, ny: Float) {
        val activeSession = session ?: return
        focusFadeJob?.cancel()
        _uiState.update { it.copy(focusPoint = nx to ny, hasTouchTracking = true) }
        focusFadeJob = viewModelScope.launch {
            delay(2500)
            _uiState.update { it.copy(focusPoint = null) }
        }
        viewModelScope.launch {
            try {
                activeSession.setTouchFocus(nx, ny)
                _uiState.update { it.copy(statusText = "触控对焦完成") }
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusText = "触控对焦不支持或失败：${e.message}") }
            }
        }
    }

    fun cancelTouchTracking() {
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

    private fun startLiveViewLoop() {
        if (pausedForGallery || pausedForBackground) return
        liveViewJob?.cancel()
        liveViewJob = viewModelScope.launch(Dispatchers.IO) {
            val processor = LiveViewMonitorProcessor()
            var frameCount = 0
            var windowStart = SystemClock.elapsedRealtime()
            var lastFrameMs = 0L
            val decodeOpts = BitmapFactory.Options().apply {
                inPreferredConfig = Bitmap.Config.ARGB_8888
            }

            while (isActive && !pausedForGallery && !pausedForBackground) {
                val activeSession = session ?: break
                val st = _uiState.value
                val targetFps = st.maxFps.coerceIn(10, 30)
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
                        delay(20)
                        continue
                    }
                    val decoded = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, decodeOpts)
                    if (decoded != null) {
                        lastFrameMs = SystemClock.elapsedRealtime()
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
                } catch (_: Throwable) {
                    if (!isActive) break
                    delay(120)
                }
            }
        }
    }

    private fun startPropertyPollLoop() {
        if (pausedForBackground) return
        propertyPollJob?.cancel()
        propertyPollJob = viewModelScope.launch(Dispatchers.IO) {
            while (isActive && !pausedForBackground) {
                delay(1500)
                refreshProperties()
            }
        }
    }

    private suspend fun disconnectInternal(force: Boolean) {
        liveViewJob?.cancel(); liveViewJob = null
        propertyPollJob?.cancel(); propertyPollJob = null
        recordingTimerJob?.cancel(); recordingTimerJob = null
        focusFadeJob?.cancel(); focusFadeJob = null
        if (force) {
            session?.forceClose()
        } else {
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
