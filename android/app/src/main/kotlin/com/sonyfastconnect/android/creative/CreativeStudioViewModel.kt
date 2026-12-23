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
    COLOR_DARKROOM("调色暗房"),
    COLLAGE("拼图"),
    VIDEO_GIF("视频转动图")
}

data class CreativeUiState(
    val activeSubTab: CreativeSubTab = CreativeSubTab.COLOR_DARKROOM,
    val statusMessage: String = "离机创作：选照片调色、拼图或视频转 GIF 动图",
    val isBusy: Boolean = false,
    val progress: Float = 0f,

    // 1. Color Darkroom
    val editUri: Uri? = null,
    val editOriginalPreview: Bitmap? = null,
    val editGradedPreview: Bitmap? = null,
    val showOriginalCompare: Boolean = false,
    val adjustments: ColorAdjustments = ColorAdjustments(),
    val selectedLookLabel: String = BuiltInFilmLook.NONE.label,
    val watermarkConfig: ExportWatermarkConfig = ExportWatermarkConfig(),

    // 2. Collage
    val collageUris: List<Uri> = emptyList(),
    val collageConfig: CollageConfig = CollageConfig(),
    val collagePreview: Bitmap? = null,

    // 3. Video to GIF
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
    private val _uiState = MutableStateFlow(
        CreativeUiState(watermarkConfig = ExportWatermarkConfig.load(application))
    )
    val uiState: StateFlow<CreativeUiState> = _uiState.asStateFlow()

    @Volatile
    private var activeEditLut: CubeLut3D? = null

    private var previewRenderJob: Job? = null
    private var collageRenderJob: Job? = null
    private var videoPreviewJob: Job? = null
    private var collageSourceBitmaps: List<Bitmap> = emptyList()

    fun selectSubTab(tab: CreativeSubTab) {
        _uiState.update { it.copy(activeSubTab = tab) }
    }

    // ==================== 1. COLOR DARKROOM ====================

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
                        showOriginalCompare = false,
                        isBusy = false,
                        statusMessage = "已载入照片（${preview.width}×${preview.height} 预览）"
                    )
                }
                scheduleDarkroomRender(immediate = true)
            } catch (e: Throwable) {
                _uiState.update { it.copy(isBusy = false, statusMessage = "载入失败：${e.message}") }
            }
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
                selectedLookLabel = BuiltInFilmLook.NONE.label,
                showOriginalCompare = false,
                statusMessage = "已重置全部调色参数"
            )
        }
        scheduleDarkroomRender(immediate = true)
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

    private fun scheduleDarkroomRender(immediate: Boolean) {
        previewRenderJob?.cancel()
        previewRenderJob = viewModelScope.launch(Dispatchers.Default) {
            if (!immediate) delay(45)
            val st = _uiState.value
            val src = st.editOriginalPreview ?: return@launch
            val rendered = PhotoColorEngine.render(
                source = src,
                adjustments = st.adjustments,
                lut = activeEditLut,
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

    // ==================== 2. COLLAGE ====================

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

    // ==================== 3. VIDEO TO GIF & FRAME GRAB ====================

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
                    onProgress = { p ->
                        _uiState.update { it.copy(progress = p) }
                    }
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
