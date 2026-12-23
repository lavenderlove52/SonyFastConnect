package com.sonyfastconnect.android.gallery

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.LruCache
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.sonyfastconnect.android.monitor.CubeLut3D
import com.sonyfastconnect.protocol.SonyUsbCameraSession
import com.sonyfastconnect.protocol.UsbCameraMediaItem
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.File

enum class GalleryFormatFilter(val label: String) {
    ALL("全部"),
    JPEG("JPG"),
    RAW("ARW")
}

data class GalleryUiState(
    val items: List<UsbCameraMediaItem> = emptyList(),
    val filter: GalleryFormatFilter = GalleryFormatFilter.ALL,
    val isLoadingList: Boolean = false,
    val selectedHandles: Set<Int> = emptySet(),
    val isExporting: Boolean = false,
    val exportProgress: String = "",
    val applyActiveLutToJpeg: Boolean = false,
    val watermarkConfig: ExportWatermarkConfig = ExportWatermarkConfig(),
    val statusMessage: String? = null
) {
    val filteredItems: List<UsbCameraMediaItem>
        get() = when (filter) {
            GalleryFormatFilter.ALL -> items
            GalleryFormatFilter.JPEG -> items.filter { it.isJpeg }
            GalleryFormatFilter.RAW -> items.filter { it.isRaw }
        }
}

class GalleryViewModel : ViewModel() {
    private val _uiState = MutableStateFlow(GalleryUiState())
    val uiState: StateFlow<GalleryUiState> = _uiState.asStateFlow()

    // Bounded 32 MB RAM LRU thumbnail cache
    private val thumbCache = object : LruCache<Int, Bitmap>(32 * 1024 * 1024) {
        override fun sizeOf(key: Int, value: Bitmap): Int = value.byteCount
    }
    private val thumbSemaphore = Semaphore(2)
    private var writesSincePrune: Int = 0
    private var exportJob: Job? = null

    fun getCachedThumb(handle: Int): Bitmap? = thumbCache.get(handle)

    fun setFilter(filter: GalleryFormatFilter) {
        _uiState.update { it.copy(filter = filter) }
    }

    fun initWatermarkPrefs(context: Context) {
        _uiState.update { it.copy(watermarkConfig = ExportWatermarkConfig.load(context.applicationContext)) }
    }

    fun updateWatermarkConfig(context: Context, config: ExportWatermarkConfig) {
        ExportWatermarkConfig.save(context.applicationContext, config)
        _uiState.update { it.copy(watermarkConfig = config) }
    }

    fun toggleApplyLutToJpeg() {
        _uiState.update { it.copy(applyActiveLutToJpeg = !it.applyActiveLutToJpeg) }
    }

    fun toggleSelection(handle: Int) {
        _uiState.update { cur ->
            val next = if (handle in cur.selectedHandles) cur.selectedHandles - handle else cur.selectedHandles + handle
            cur.copy(selectedHandles = next)
        }
    }

    fun clearSelection() {
        _uiState.update { it.copy(selectedHandles = emptySet()) }
    }

    fun cancelExport() {
        exportJob?.cancel()
        exportJob = null
        _uiState.update { it.copy(isExporting = false, exportProgress = "", statusMessage = "已取消导出") }
    }

    fun refreshList(session: SonyUsbCameraSession?) {
        if (session == null || !session.isConnected) {
            _uiState.update { it.copy(items = emptyList(), statusMessage = "请先用 USB 连接相机") }
            return
        }
        viewModelScope.launch {
            _uiState.update { it.copy(isLoadingList = true, statusMessage = "正在通过 USB 读取相机卡槽...") }
            try {
                val list = session.listMediaItems(limit = 200)
                _uiState.update {
                    it.copy(
                        items = list,
                        isLoadingList = false,
                        statusMessage = if (list.isEmpty()) "未读取到照片（部分机身需确认卡内有图或支持 PTP 列表）" else "已读取 ${list.size} 个文件"
                    )
                }
            } catch (e: Throwable) {
                _uiState.update {
                    it.copy(
                        isLoadingList = false,
                        statusMessage = "读取相册失败：${e.message}"
                    )
                }
            }
        }
    }

    suspend fun loadThumbnail(session: SonyUsbCameraSession?, item: UsbCameraMediaItem, cacheDir: File): Bitmap? {
        thumbCache.get(item.handle)?.let { return it }
        return thumbSemaphore.withPermit {
            thumbCache.get(item.handle)?.let { return@withPermit it }
            val thumbDir = File(cacheDir, "usb_thumbs").apply { mkdirs() }
            val safeName = item.fileName.replace(Regex("[^A-Za-z0-9._-]"), "_")
            val diskFile = File(thumbDir, "${safeName}_${item.sizeBytes}.jpg")

            val cachedBytes = withContext(Dispatchers.IO) {
                if (diskFile.exists() && diskFile.length() > 0) {
                    diskFile.setLastModified(System.currentTimeMillis())
                    diskFile.readBytes()
                } else null
            }
            val bytes = cachedBytes ?: run {
                if (session == null || !session.isConnected || _uiState.value.isExporting) return@withPermit null
                runCatching { session.fetchThumbnail(item.handle) }.getOrNull()?.also { fetched ->
                    withContext(Dispatchers.IO) {
                        runCatching {
                            diskFile.writeBytes(fetched)
                            writesSincePrune++
                            if (writesSincePrune >= 25) {
                                writesSincePrune = 0
                                pruneDiskCache(thumbDir, maxBytes = 50L * 1024 * 1024)
                            }
                        }
                    }
                }
            } ?: return@withPermit null

            val bmp = withContext(Dispatchers.Default) {
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            } ?: return@withPermit null
            thumbCache.put(item.handle, bmp)
            bmp
        }
    }

    fun exportSelected(
        context: Context,
        session: SonyUsbCameraSession?,
        activeLut: CubeLut3D?
    ) {
        val activeSession = session ?: return
        val targets = _uiState.value.filteredItems.filter { it.handle in _uiState.value.selectedHandles }
        if (targets.isEmpty() || _uiState.value.isExporting) return

        val appContext = context.applicationContext
        val bakeLut = _uiState.value.applyActiveLutToJpeg && activeLut != null
        val watermarkCfg = _uiState.value.watermarkConfig
        val needJpegProcess = bakeLut || watermarkCfg.isActive
        val cameraModel = activeSession.deviceSummary?.model ?: "Sony"
        exportJob?.cancel()
        exportJob = viewModelScope.launch(Dispatchers.IO) {
            _uiState.update { it.copy(isExporting = true, statusMessage = null) }
            var saved = 0
            var failed = 0
            try {
                for ((idx, item) in targets.withIndex()) {
                    _uiState.update {
                        it.copy(exportProgress = "正在导出 ${item.fileName} (${idx + 1}/${targets.size})...")
                    }
                    try {
                        if (needJpegProcess && item.isJpeg) {
                            exportProcessedJpeg(
                                context = appContext,
                                session = activeSession,
                                item = item,
                                lut = if (bakeLut) activeLut else null,
                                watermark = watermarkCfg,
                                cameraModel = cameraModel
                            )
                        } else {
                            // Zero-OOM streaming directly into MediaStore OutputStream (4 MiB chunk ceiling!)
                            streamOriginalToMediaStore(appContext, activeSession, item)
                        }
                        saved++
                    } catch (ce: CancellationException) {
                        throw ce
                    } catch (_: Throwable) {
                        failed++
                    }
                }
                _uiState.update {
                    it.copy(
                        isExporting = false,
                        exportProgress = "",
                        selectedHandles = emptySet(),
                        statusMessage = "导出完成：成功 $saved 张" + if (failed > 0) "，失败 $failed 张" else ""
                    )
                }
            } catch (_: CancellationException) {
                _uiState.update {
                    it.copy(isExporting = false, exportProgress = "", statusMessage = "已取消导出（已保存 $saved 张）")
                }
            }
        }
    }

    fun onDisconnected() {
        exportJob?.cancel()
        exportJob = null
        _uiState.value = GalleryUiState()
    }

    private suspend fun streamOriginalToMediaStore(
        context: Context,
        session: SonyUsbCameraSession,
        item: UsbCameraMediaItem
    ) {
        val resolver = context.contentResolver
        val uri = insertPendingMediaStoreRow(context, item.fileName, item.isJpeg)
        try {
            resolver.openOutputStream(uri)?.use { out ->
                session.downloadOriginal(item) { chunk, _ ->
                    out.write(chunk)
                }
                out.flush()
            } ?: error("Cannot open MediaStore stream")
            finalizePendingMediaStoreRow(context, uri)
        } catch (t: Throwable) {
            runCatching { resolver.delete(uri, null, null) }
            throw t
        }
    }

    private suspend fun exportProcessedJpeg(
        context: Context,
        session: SonyUsbCameraSession,
        item: UsbCameraMediaItem,
        lut: CubeLut3D?,
        watermark: ExportWatermarkConfig,
        cameraModel: String
    ) {
        val rawOut = ByteArrayOutputStream(item.sizeBytes.coerceIn(65536L, 12L * 1024 * 1024).toInt())
        session.downloadOriginal(item) { chunk, _ -> rawOut.write(chunk) }
        val rawBytes = rawOut.toByteArray()
        val opts = BitmapFactory.Options().apply { inMutable = true }
        val decoded = BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, opts)
            ?: error("JPEG decode failed")
        val base = item.fileName.substringBeforeLast('.')
        val suffix = buildString {
            if (lut != null) append("_").append(lut.name.replace(" ", ""))
            if (watermark.isActive) append("_frame")
        }
        val outName = "${base}${suffix}.jpg"
        val resolver = context.contentResolver
        val uri = insertPendingMediaStoreRow(context, outName, isJpeg = true)
        var graded: Bitmap? = null
        var framed: Bitmap? = null
        try {
            val baseForFrame = if (lut != null) {
                lut.applyToBitmap(decoded).also { graded = it }
            } else {
                decoded
            }
            val finalBmp = if (watermark.isActive) {
                PhotoWatermarkRenderer.render(
                    src = baseForFrame,
                    config = watermark,
                    cameraModel = cameraModel,
                    captureDate = item.captureDate
                ).also { if (it !== baseForFrame) framed = it }
            } else {
                baseForFrame
            }
            resolver.openOutputStream(uri)?.use { out ->
                finalBmp.compress(Bitmap.CompressFormat.JPEG, 95, out)
                out.flush()
            } ?: error("Cannot open MediaStore stream")
            finalizePendingMediaStoreRow(context, uri)
        } catch (t: Throwable) {
            runCatching { resolver.delete(uri, null, null) }
            throw t
        } finally {
            decoded.recycle()
            graded?.recycle()
            framed?.recycle()
        }
    }

    private fun insertPendingMediaStoreRow(context: Context, fileName: String, isJpeg: Boolean): Uri {
        val resolver = context.contentResolver
        val mime = when {
            isJpeg -> "image/jpeg"
            fileName.lowercase().endsWith(".arw") -> "image/x-sony-arw"
            else -> "application/octet-stream"
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val relDir = if (isJpeg) {
                    "${Environment.DIRECTORY_PICTURES}/SonyFastConnect"
                } else {
                    "${Environment.DIRECTORY_DOWNLOADS}/SonyFastConnect"
                }
                put(MediaStore.MediaColumns.RELATIVE_PATH, relDir)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
        }
        val collection = if (isJpeg) {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            MediaStore.Downloads.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Files.getContentUri("external")
        }
        return resolver.insert(collection, values) ?: error("MediaStore insert failed")
    }

    private fun finalizePendingMediaStoreRow(context: Context, uri: Uri) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val done = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
            context.contentResolver.update(uri, done, null, null)
        }
    }

    private fun pruneDiskCache(dir: File, maxBytes: Long) {
        val files = dir.listFiles()?.filter { it.isFile } ?: return
        var total = files.sumOf { it.length() }
        if (total <= maxBytes) return
        val target = (maxBytes * 0.8).toLong()
        for (f in files.sortedBy { it.lastModified() }) {
            if (total <= target) break
            val len = f.length()
            if (f.delete()) total -= len
        }
    }
}
