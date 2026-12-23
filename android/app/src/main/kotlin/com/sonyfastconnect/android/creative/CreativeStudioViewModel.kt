package com.sonyfastconnect.android.creative

import android.app.Application
import android.graphics.Bitmap
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.sonyfastconnect.android.gallery.ExportWatermarkConfig
import com.sonyfastconnect.android.monitor.BuiltInFilmLook
import com.sonyfastconnect.android.monitor.CubeLut3D
import com.sonyfastconnect.android.monitor.SavedCubeLut
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

enum class CreativeSubTab(val label: String) {
    COLOR_DARKROOM("调色/文字"),
    LIVE_PHOTO("Live实况"),
    COLLAGE("拼图"),
    VIDEO_GIF("GIF动图")
}

data class CreativeUiState(
    val activeSubTab: CreativeSubTab = CreativeSubTab.COLOR_DARKROOM,
    val statusMessage: String = "离机创作：调色/加文字、做 Live 实况图、拼图或转 GIF",
    val isBusy: Boolean = false,
    val progress: Float = 0f,

    // 1. Color Darkroom + Text/Emoji Overlay + Pinch Zoom
    val editUri: Uri? = null,
    val editOriginalPreview: Bitmap? = null,
    val editGradedPreview: Bitmap? = null,
    val showOriginalCompare: Boolean = false,
    val adjustments: ColorAdjustments = ColorAdjustments(),
    val selectedLookLabel: String = BuiltInFilmLook.NONE.label,
    val watermarkConfig: ExportWatermarkConfig = ExportWatermarkConfig(),
    val overlays: List<PhotoOverlayItem> = emptyList(),
    val selectedOverlayId: String? = null,
    val editZoom: Float = 1f,
    val editPanX: Float = 0f,
    val editPanY: Float = 0f,

    // 2. Live Photo Studio (Single + 3-in-1 + Animated Preview)
    val liveMode: LiveLayoutMode = LiveLayoutMode.THREE_PANEL,
    val liveBorder: LiveBorderStyle = LiveBorderStyle.CINEMA_BLACK,
    val liveSlots: List<LiveVideoSlot> = listOf(
        LiveVideoSlot(0, "上格视频"),
        LiveVideoSlot(1, "中格视频"),
        LiveVideoSlot(2, "下格视频")
    ),
    val liveActiveSlotIndex: Int = 0,
    val liveClipDurationMs: Long = 3000L,
    val liveCoverRatio: Float = 0.5f,
    val liveLook: BuiltInFilmLook = BuiltInFilmLook.NONE,
    val liveOverlays: List<PhotoOverlayItem> = emptyList(),
    val liveSelectedOverlayId: String? = null,
    val livePreviewFrames: List<Bitmap> = emptyList(),
    val isLivePlaying: Boolean = true,

    // 3. Collage
    val collageUris: List<Uri> = emptyList(),
    val collageConfig: CollageConfig = CollageConfig(),
    val collagePreview: Bitmap? = null,

    // 4. Video to GIF
    val videoUri: Uri? = null,
    val videoDurationMs: Long = 0L,
    val videoStartMs: Long = 0L,
    val videoClipDurationMs: Long = 2500L,
    val gifFps: Int = 10,
    val gifWidth: Int = 480,
    val gifLook: BuiltInFilmLook = BuiltInFilmLook.NONE,
    val videoPreviewFrame: Bitmap? = null
)

class CreativeStudioViewModel(application: Application) : AndroidViewModel(application) {
    init {
        PhotoOverlayRenderer.init(application)
    }

    private val _uiState = MutableStateFlow(
        CreativeUiState(watermarkConfig = ExportWatermarkConfig.load(application))
    )
    val uiState: StateFlow<CreativeUiState> = _uiState.asStateFlow()

    @Volatile
    private var activeEditLut: CubeLut3D? = null

    private var previewRenderJob: Job? = null
    private var livePreviewJob: Job? = null
    private var collageRenderJob: Job? = null
    private var videoPreviewJob: Job? = null
    private var collageSourceBitmaps: List<Bitmap> = emptyList()

    fun selectSubTab(tab: CreativeSubTab) {
        _uiState.update { it.copy(activeSubTab = tab) }
    }

    // ==================== 1. COLOR DARKROOM + TEXT OVERLAY + ZOOM ====================

    fun loadEditPhoto(uri: Uri) {
        viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isBusy = true, statusMessage = "正在载入照片...") }
            try {
                val preview = PhotoColorEngine.loadBitmapBounded(getApplication(), uri, 1280)
                    ?: error("无法解码所选照片")
                _uiState.update {
                    it.copy(
                        editUri = uri,
                        editOriginalPreview = preview,
                        editGradedPreview = preview,
                        adjustments = ColorAdjustments(),
                        overlays = emptyList(),
                        selectedOverlayId = null,
                        editZoom = 1f,
                        editPanX = 0f,
                        editPanY = 0f,
                        showOriginalCompare = false,
                        isBusy = false,
                        statusMessage = "已载入照片（双指可放大缩小，可加文字/调色）"
                    )
                }
                scheduleDarkroomRender(immediate = true)
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "载入失败：${e.message}") }
            }
        }
    }

    fun applyEditZoomAndPan(zoomChange: Float, panDx: Float, panDy: Float, containerW: Float, containerH: Float) {
        _uiState.update {
            val nextScale = (it.editZoom * zoomChange).coerceIn(1f, 5f)
            if (nextScale <= 1.01f) {
                it.copy(editZoom = 1f, editPanX = 0f, editPanY = 0f)
            } else {
                val maxX = containerW * (nextScale - 1f) / 2f
                val maxY = containerH * (nextScale - 1f) / 2f
                it.copy(
                    editZoom = nextScale,
                    editPanX = (it.editPanX + panDx).coerceIn(-maxX, maxX),
                    editPanY = (it.editPanY + panDy).coerceIn(-maxY, maxY)
                )
            }
        }
    }

    fun toggleEditDoubleTapZoom() {
        _uiState.update {
            val next = if (it.editZoom > 1.2f) 1f else 2.5f
            it.copy(editZoom = next, editPanX = 0f, editPanY = 0f)
        }
    }

    fun updateAdjustments(transform: (ColorAdjustments) -> ColorAdjustments) {
        _uiState.update { it.copy(adjustments = transform(it.adjustments), showOriginalCompare = false) }
        scheduleDarkroomRender(immediate = false)
    }

    fun resetAdjustments() {
        activeEditLut = null
        _uiState.update {
            it.copy(
                adjustments = ColorAdjustments(),
                overlays = emptyList(),
                selectedOverlayId = null,
                editZoom = 1f,
                editPanX = 0f,
                editPanY = 0f,
                selectedLookLabel = BuiltInFilmLook.NONE.label,
                showOriginalCompare = false,
                statusMessage = "已重置全部调色与文字"
            )
        }
        scheduleDarkroomRender(immediate = true)
    }

    fun discardEditDraft() {
        previewRenderJob?.cancel()
        previewRenderJob = null
        activeEditLut = null
        _uiState.update {
            it.copy(
                editUri = null,
                editOriginalPreview = null,
                editGradedPreview = null,
                showOriginalCompare = false,
                adjustments = ColorAdjustments(),
                selectedLookLabel = BuiltInFilmLook.NONE.label,
                overlays = emptyList(),
                selectedOverlayId = null,
                editZoom = 1f,
                editPanX = 0f,
                editPanY = 0f,
                statusMessage = "已放弃当前调色草稿"
            )
        }
    }

    fun toggleCompareOriginal() {
        _uiState.update { it.copy(showOriginalCompare = !it.showOriginalCompare) }
    }

    fun selectBuiltInEditLook(look: BuiltInFilmLook) {
        viewModelScope.launch(Dispatchers.Default) {
            activeEditLut = CubeLut3D.builtIn(look)
            _uiState.update {
                it.copy(
                    selectedLookLabel = look.label,
                    showOriginalCompare = false,
                    statusMessage = if (look == BuiltInFilmLook.NONE) "滤镜：原片" else "已套用滤镜：${look.label}"
                )
            }
            scheduleDarkroomRender(immediate = true)
        }
    }

    fun selectSavedEditLut(saved: SavedCubeLut) {
        viewModelScope.launch(Dispatchers.IO) {
            try {
                val parsed = CubeLut3D.parse(saved.name, saved.file.readText())
                activeEditLut = parsed
                _uiState.update {
                    it.copy(
                        selectedLookLabel = "LUT: ${parsed.name}",
                        showOriginalCompare = false,
                        statusMessage = "已套用自定义 LUT：${parsed.name}"
                    )
                }
                scheduleDarkroomRender(immediate = true)
            } catch (e: Throwable) {
                _uiState.update { it.copy(statusMessage = "加载 LUT 失败：${e.message}") }
            }
        }
    }

    fun updateWatermarkConfig(config: ExportWatermarkConfig) {
        ExportWatermarkConfig.save(getApplication(), config)
        _uiState.update { it.copy(watermarkConfig = config) }
        scheduleDarkroomRender(immediate = true)
    }

    fun addTextOverlay(text: String) {
        val clean = text.trim()
        if (clean.isEmpty()) return
        val item = PhotoOverlayItem(content = clean, isEmoji = false)
        _uiState.update {
            it.copy(
                overlays = it.overlays + item,
                selectedOverlayId = item.id,
                showOriginalCompare = false,
                statusMessage = "已添加文字（可拖动位置、改字体/横竖排/颜色）"
            )
        }
        scheduleDarkroomRender(immediate = true)
    }

    fun addEmojiOverlay(emoji: String) {
        val item = PhotoOverlayItem(content = emoji, isEmoji = true, scale = 1.1f)
        _uiState.update {
            it.copy(
                overlays = it.overlays + item,
                selectedOverlayId = item.id,
                showOriginalCompare = false,
                statusMessage = "已添加贴纸 $emoji"
            )
        }
        scheduleDarkroomRender(immediate = true)
    }

    fun selectOverlay(id: String?) {
        _uiState.update { it.copy(selectedOverlayId = id) }
    }

    fun updateSelectedOverlay(transform: (PhotoOverlayItem) -> PhotoOverlayItem) {
        val selId = _uiState.value.selectedOverlayId ?: return
        _uiState.update { st ->
            st.copy(
                overlays = st.overlays.map { if (it.id == selId) transform(it) else it },
                showOriginalCompare = false
            )
        }
        scheduleDarkroomRender(immediate = false)
    }

    fun deleteSelectedOverlay() {
        val selId = _uiState.value.selectedOverlayId ?: return
        _uiState.update { st ->
            val remaining = st.overlays.filterNot { it.id == selId }
            st.copy(
                overlays = remaining,
                selectedOverlayId = remaining.lastOrNull()?.id,
                statusMessage = "已删除文字/贴纸层"
            )
        }
        scheduleDarkroomRender(immediate = true)
    }

    private fun scheduleDarkroomRender(immediate: Boolean) {
        previewRenderJob?.cancel()
        previewRenderJob = viewModelScope.launch(Dispatchers.Default) {
            if (!immediate) delay(40)
            val st = _uiState.value
            val src = st.editOriginalPreview ?: return@launch
            val rendered = PhotoColorEngine.render(
                source = src,
                adjustments = st.adjustments,
                lut = activeEditLut,
                overlays = st.overlays,
                watermark = st.watermarkConfig,
                cameraLabel = "SonyFastConnect"
            )
            _uiState.update { it.copy(editGradedPreview = rendered) }
        }
    }

    fun exportEditedPhoto() {
        val uri = _uiState.value.editUri ?: return
        if (_uiState.value.isBusy) return
        viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isBusy = true, statusMessage = "正在高清渲染并导出到相册...") }
            try {
                val st = _uiState.value
                val full = PhotoColorEngine.loadBitmapBounded(getApplication(), uri, 4096)
                    ?: error("无法读取原图")
                val out = try {
                    PhotoColorEngine.render(
                        source = full,
                        adjustments = st.adjustments,
                        lut = activeEditLut,
                        overlays = st.overlays,
                        watermark = st.watermarkConfig,
                        cameraLabel = "SonyFastConnect"
                    )
                } finally {
                    full.recycle()
                }
                val fileName = try {
                    PhotoColorEngine.saveJpegToGallery(getApplication(), out, "SFC_EDIT")
                } finally {
                    out.recycle()
                }
                _uiState.update { it.copy(isBusy = false, statusMessage = "已导出高清成片到相册：$fileName") }
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "导出失败：${e.message}") }
            }
        }
    }

    // ==================== 2. LIVE PHOTO STUDIO (SINGLE + 3-IN-1 + PREVIEW) ====================

    fun setLiveMode(mode: LiveLayoutMode) {
        _uiState.update {
            it.copy(
                liveMode = mode,
                liveBorder = if (mode == LiveLayoutMode.SINGLE) LiveBorderStyle.BORDERLESS else LiveBorderStyle.CINEMA_BLACK,
                liveActiveSlotIndex = 0
            )
        }
        scheduleLivePreview()
    }

    fun setLiveBorder(border: LiveBorderStyle) {
        _uiState.update { it.copy(liveBorder = border) }
        scheduleLivePreview()
    }

    fun selectLiveSlot(index: Int) {
        _uiState.update { it.copy(liveActiveSlotIndex = index.coerceIn(0, 2)) }
    }

    fun loadLiveVideo(slotIndex: Int, uri: Uri) {
        viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isBusy = true, statusMessage = "正在载入实况视频片段...") }
            try {
                val info = VideoToGifEngine.inspectVideo(getApplication(), uri, 0L)
                _uiState.update { st ->
                    val updated = st.liveSlots.mapIndexed { idx, slot ->
                        if (idx == slotIndex) {
                            slot.copy(
                                uri = uri,
                                durationMs = info.durationMs,
                                startMs = 0L,
                                previewFrame = info.previewBitmap
                            )
                        } else slot
                    }
                    st.copy(
                        liveSlots = updated,
                        isBusy = false,
                        statusMessage = "已载入${st.liveSlots[slotIndex].title}（${String.format("%.1fs", info.durationMs / 1000f)}）"
                    )
                }
                scheduleLivePreview()
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "载入视频失败：${e.message}") }
            }
        }
    }

    fun clearLiveSlot(slotIndex: Int) {
        _uiState.update { st ->
            val updated = st.liveSlots.mapIndexed { idx, slot ->
                if (idx == slotIndex) slot.copy(uri = null, durationMs = 0L, startMs = 0L, previewFrame = null)
                else slot
            }
            st.copy(liveSlots = updated)
        }
        scheduleLivePreview()
    }

    fun discardLiveDraft() {
        livePreviewJob?.cancel()
        livePreviewJob = null
        _uiState.update {
            it.copy(
                liveSlots = listOf(
                    LiveVideoSlot(0, "上格视频"),
                    LiveVideoSlot(1, "中格视频"),
                    LiveVideoSlot(2, "下格视频")
                ),
                liveActiveSlotIndex = 0,
                liveClipDurationMs = 3000L,
                liveCoverRatio = 0.5f,
                liveLook = BuiltInFilmLook.NONE,
                liveOverlays = emptyList(),
                liveSelectedOverlayId = null,
                livePreviewFrames = emptyList(),
                isLivePlaying = true,
                statusMessage = "已放弃当前实况草稿"
            )
        }
    }

    fun updateLiveSlotStartMs(slotIndex: Int, ms: Long) {
        _uiState.update { st ->
            val updated = st.liveSlots.mapIndexed { idx, slot ->
                if (idx == slotIndex) {
                    val maxS = (slot.durationMs - 500L).coerceAtLeast(0L)
                    slot.copy(startMs = ms.coerceIn(0L, maxS))
                } else slot
            }
            st.copy(liveSlots = updated)
        }
        scheduleLivePreview()
    }

    fun updateLiveDurationMs(ms: Long) {
        _uiState.update { it.copy(liveClipDurationMs = ms.coerceIn(1500L, 5000L)) }
        scheduleLivePreview()
    }

    fun updateLiveCoverRatio(ratio: Float) {
        _uiState.update { it.copy(liveCoverRatio = ratio.coerceIn(0f, 1f)) }
    }

    fun updateLiveLook(look: BuiltInFilmLook) {
        _uiState.update { it.copy(liveLook = look) }
        scheduleLivePreview()
    }

    fun toggleLivePlay() {
        _uiState.update { it.copy(isLivePlaying = !it.isLivePlaying) }
    }

    fun addLiveTextOverlay(text: String) {
        val clean = text.trim()
        if (clean.isEmpty()) return
        val item = PhotoOverlayItem(content = clean, isEmoji = false)
        _uiState.update {
            it.copy(
                liveOverlays = it.liveOverlays + item,
                liveSelectedOverlayId = item.id,
                statusMessage = "已为实况图添加艺术文字（可在画面上拖动位置）"
            )
        }
        scheduleLivePreview()
    }

    fun addLiveEmojiOverlay(emoji: String) {
        val item = PhotoOverlayItem(content = emoji, isEmoji = true, scale = 1.1f)
        _uiState.update {
            it.copy(
                liveOverlays = it.liveOverlays + item,
                liveSelectedOverlayId = item.id,
                statusMessage = "已为实况图添加贴纸 $emoji"
            )
        }
        scheduleLivePreview()
    }

    fun selectLiveOverlay(id: String?) {
        _uiState.update { it.copy(liveSelectedOverlayId = id) }
    }

    fun updateSelectedLiveOverlay(transform: (PhotoOverlayItem) -> PhotoOverlayItem) {
        val selId = _uiState.value.liveSelectedOverlayId ?: return
        _uiState.update { st ->
            st.copy(liveOverlays = st.liveOverlays.map { if (it.id == selId) transform(it) else it })
        }
        scheduleLivePreview()
    }

    fun deleteSelectedLiveOverlay() {
        val selId = _uiState.value.liveSelectedOverlayId ?: return
        _uiState.update { st ->
            val remaining = st.liveOverlays.filterNot { it.id == selId }
            st.copy(
                liveOverlays = remaining,
                liveSelectedOverlayId = remaining.lastOrNull()?.id,
                statusMessage = "已删除实况图文字层"
            )
        }
        scheduleLivePreview()
    }

    private fun scheduleLivePreview() {
        livePreviewJob?.cancel()
        livePreviewJob = viewModelScope.launch(Dispatchers.IO) {
            delay(120)
            val st = _uiState.value
            val hasVideo = if (st.liveMode == LiveLayoutMode.SINGLE) {
                st.liveSlots.firstOrNull()?.uri != null
            } else {
                st.liveSlots.any { it.uri != null }
            }
            if (!hasVideo) {
                _uiState.update { it.copy(livePreviewFrames = emptyList()) }
                return@launch
            }
            runCatching {
                val lut = CubeLut3D.builtIn(st.liveLook)
                val frames = MotionPhotoEngine.renderPreviewSequence(
                    context = getApplication(),
                    slots = st.liveSlots,
                    mode = st.liveMode,
                    border = st.liveBorder,
                    clipDurationMs = st.liveClipDurationMs,
                    lut = lut,
                    overlays = st.liveOverlays,
                    frameCount = 12
                )
                _uiState.update { it.copy(livePreviewFrames = frames) }
            }
        }
    }

    fun exportLivePhoto() {
        val st = _uiState.value
        if (st.isBusy) return
        viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isBusy = true, progress = 0f, statusMessage = "正在合成标准 Android Live 实况图...") }
            try {
                val lut = CubeLut3D.builtIn(st.liveLook)
                val fileName = MotionPhotoEngine.exportMotionPhotoToGallery(
                    context = getApplication(),
                    slots = st.liveSlots,
                    mode = st.liveMode,
                    border = st.liveBorder,
                    clipDurationMs = st.liveClipDurationMs,
                    coverRatio = st.liveCoverRatio,
                    lut = lut,
                    overlays = st.liveOverlays,
                    onProgress = { p -> _uiState.update { it.copy(progress = p) } }
                )
                _uiState.update {
                    it.copy(
                        isBusy = false,
                        progress = 1f,
                        statusMessage = "Live 实况图已保存到相册：$fileName"
                    )
                }
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "实况图导出失败：${e.message}") }
            }
        }
    }

    // ==================== 3. COLLAGE ====================

    fun loadCollagePhotos(uris: List<Uri>) {
        if (uris.isEmpty()) return
        val capped = uris.take(9)
        viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isBusy = true, statusMessage = "正在载入 ${capped.size} 张拼图照片...") }
            try {
                val loaded = capped.mapNotNull { PhotoColorEngine.loadBitmapBounded(getApplication(), it, 1200) }
                if (loaded.isEmpty()) error("未能解码所选照片")
                collageSourceBitmaps = loaded
                _uiState.update {
                    it.copy(
                        collageUris = capped,
                        isBusy = false,
                        statusMessage = "已选择 ${loaded.size} 张照片"
                    )
                }
                renderCollagePreview()
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "拼图载入失败：${e.message}") }
            }
        }
    }

    fun updateCollageConfig(transform: (CollageConfig) -> CollageConfig) {
        _uiState.update { it.copy(collageConfig = transform(it.collageConfig)) }
        renderCollagePreview()
    }

    fun discardCollageDraft() {
        collageRenderJob?.cancel()
        collageRenderJob = null
        collageSourceBitmaps = emptyList()
        _uiState.update {
            it.copy(
                collageUris = emptyList(),
                collageConfig = CollageConfig(),
                collagePreview = null,
                statusMessage = "已放弃当前拼图草稿"
            )
        }
    }

    private fun renderCollagePreview() {
        val sources = collageSourceBitmaps
        if (sources.isEmpty()) return
        collageRenderJob?.cancel()
        collageRenderJob = viewModelScope.launch(Dispatchers.Default) {
            val preview = PhotoCollageEngine.compose(sources, _uiState.value.collageConfig, targetWidth = 960)
            _uiState.update { it.copy(collagePreview = preview) }
        }
    }

    fun exportCollage() {
        val uris = _uiState.value.collageUris
        if (uris.isEmpty() || _uiState.value.isBusy) return
        viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isBusy = true, statusMessage = "正在合成高清拼图并保存到相册...") }
            val hdBitmaps = ArrayList<Bitmap>(uris.size)
            try {
                for (uri in uris) {
                    PhotoColorEngine.loadBitmapBounded(getApplication(), uri, 1800)?.let { hdBitmaps.add(it) }
                }
                if (hdBitmaps.isEmpty()) error("无法读取原图")
                val cfg = _uiState.value.collageConfig
                val scaledCfg = cfg.copy(
                    spacingPx = (cfg.spacingPx * 2.2f).toInt(),
                    cornerRadiusPx = cfg.cornerRadiusPx * 2.2f
                )
                val composed = PhotoCollageEngine.compose(hdBitmaps, scaledCfg, targetWidth = 2400)
                val fileName = try {
                    PhotoColorEngine.saveJpegToGallery(getApplication(), composed, "SFC_COLLAGE")
                } finally {
                    composed.recycle()
                }
                _uiState.update { it.copy(isBusy = false, statusMessage = "已保存高清拼图到相册：$fileName") }
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "拼图导出失败：${e.message}") }
            } finally {
                hdBitmaps.forEach { it.recycle() }
            }
        }
    }

    // ==================== 4. VIDEO TO GIF & FRAME GRAB ====================

    fun loadVideo(uri: Uri) {
        viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isBusy = true, statusMessage = "正在解析视频信息...") }
            try {
                val info = VideoToGifEngine.inspectVideo(getApplication(), uri, 0L)
                val defaultClip = info.durationMs.coerceIn(1000L, 3000L)
                _uiState.update {
                    it.copy(
                        videoUri = uri,
                        videoDurationMs = info.durationMs,
                        videoStartMs = 0L,
                        videoClipDurationMs = defaultClip,
                        videoPreviewFrame = info.previewBitmap,
                        isBusy = false,
                        statusMessage = String.format(
                            "已载入视频（%.1f 秒，%d×%d）",
                            info.durationMs / 1000f, info.width, info.height
                        )
                    )
                }
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "视频载入失败：${e.message}") }
            }
        }
    }

    fun updateVideoStartMs(ms: Long) {
        val dur = _uiState.value.videoDurationMs
        val clamped = ms.coerceIn(0L, (dur - 500L).coerceAtLeast(0L))
        _uiState.update { it.copy(videoStartMs = clamped) }
        refreshVideoPreview(clamped, _uiState.value.gifLook)
    }

    fun updateVideoClipDurationMs(ms: Long) {
        _uiState.update { it.copy(videoClipDurationMs = ms.coerceIn(1000L, 6000L)) }
    }

    fun updateGifFps(fps: Int) {
        _uiState.update { it.copy(gifFps = fps.coerceIn(6, 15)) }
    }

    fun updateGifWidth(width: Int) {
        _uiState.update { it.copy(gifWidth = width.coerceIn(320, 640)) }
    }

    fun updateGifLook(look: BuiltInFilmLook) {
        _uiState.update { it.copy(gifLook = look) }
        refreshVideoPreview(_uiState.value.videoStartMs, look)
    }

    fun discardGifDraft() {
        videoPreviewJob?.cancel()
        videoPreviewJob = null
        _uiState.update {
            it.copy(
                videoUri = null,
                videoDurationMs = 0L,
                videoStartMs = 0L,
                videoClipDurationMs = 2500L,
                gifLook = BuiltInFilmLook.NONE,
                videoPreviewFrame = null,
                statusMessage = "已放弃当前动图草稿"
            )
        }
    }

    private fun refreshVideoPreview(timeMs: Long, look: BuiltInFilmLook) {
        val uri = _uiState.value.videoUri ?: return
        videoPreviewJob?.cancel()
        videoPreviewJob = viewModelScope.launch(Dispatchers.IO) {
            delay(80)
            runCatching {
                val info = VideoToGifEngine.inspectVideo(getApplication(), uri, timeMs)
                val base = info.previewBitmap ?: return@launch
                val lut = CubeLut3D.builtIn(look)
                val preview = if (lut != null) {
                    val copy = base.copy(Bitmap.Config.ARGB_8888, true)
                    val px = IntArray(copy.width * copy.height)
                    copy.getPixels(px, 0, copy.width, 0, 0, copy.width, copy.height)
                    lut.applyInPlace(px)
                    copy.setPixels(px, 0, copy.width, 0, 0, copy.width, copy.height)
                    if (copy !== base) base.recycle()
                    copy
                } else {
                    base
                }
                _uiState.update { it.copy(videoPreviewFrame = preview) }
            }
        }
    }

    fun exportGif() {
        val st = _uiState.value
        val uri = st.videoUri ?: return
        if (st.isBusy) return
        viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isBusy = true, progress = 0f, statusMessage = "正在编码 GIF 动图...") }
            try {
                val lut = CubeLut3D.builtIn(st.gifLook)
                val fileName = VideoToGifEngine.exportGifToGallery(
                    context = getApplication(),
                    uri = uri,
                    startMs = st.videoStartMs,
                    clipDurationMs = st.videoClipDurationMs,
                    fps = st.gifFps,
                    targetWidth = st.gifWidth,
                    lut = lut,
                    onProgress = { p -> _uiState.update { it.copy(progress = p) } }
                )
                _uiState.update {
                    it.copy(
                        isBusy = false,
                        progress = 1f,
                        statusMessage = "GIF 动图已保存到相册：$fileName"
                    )
                }
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "GIF 导出失败：${e.message}") }
            }
        }
    }

    fun exportCurrentVideoFrame() {
        val st = _uiState.value
        val uri = st.videoUri ?: return
        if (st.isBusy) return
        viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isBusy = true, statusMessage = "正在高清抽帧...") }
            try {
                val lut = CubeLut3D.builtIn(st.gifLook)
                val frame = VideoToGifEngine.extractStillFrame(getApplication(), uri, st.videoStartMs, lut)
                val fileName = try {
                    PhotoColorEngine.saveJpegToGallery(getApplication(), frame, "SFC_FRAME")
                } finally {
                    frame.recycle()
                }
                _uiState.update { it.copy(isBusy = false, statusMessage = "已保存高清视频帧：$fileName") }
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "抽帧失败：${e.message}") }
            }
        }
    }
}
