package com.sonyfastconnect.android.creative

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import com.sonyfastconnect.android.monitor.CubeLut3D
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import kotlin.math.roundToInt

enum class LiveLayoutMode(val label: String) {
    SINGLE("单视频转 Live"),
    THREE_PANEL("三合一拼 Live")
}

enum class LiveBorderStyle(val label: String, val bgArgb: Int, val padRatio: Float) {
    BORDERLESS("无边框", Color.BLACK, 0f),
    CINEMA_BLACK("电影黑框", Color.rgb(12, 12, 14), 0.025f),
    CLASSIC_WHITE("经典白框", Color.rgb(250, 250, 248), 0.025f)
}

data class LiveVideoSlot(
    val index: Int,
    val title: String,
    val uri: Uri? = null,
    val durationMs: Long = 0L,
    val startMs: Long = 0L,
    val previewFrame: Bitmap? = null
)

/**
 * Generates standard Android Motion Photos (Google/Xiaomi/OPPO/vivo/Samsung/RedNote compatible
 * XMP + appended H.264 MP4 inside `MVIMG_*.jpg`) from either 1 video or a 3-panel vertical stack.
 */
object MotionPhotoEngine {

    /**
     * Renders a single composed frame (either 1-up or 3-panel vertical stack) at [outW]x[outH].
     */
    fun composeFrame(
        bitmaps: List<Bitmap?>,
        mode: LiveLayoutMode,
        border: LiveBorderStyle,
        outW: Int,
        outH: Int,
        lut: CubeLut3D?,
        overlays: List<PhotoOverlayItem> = emptyList()
    ): Bitmap {
        val out = Bitmap.createBitmap(outW, outH, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(out)
        canvas.drawColor(border.bgArgb)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)

        val pad = (minOf(outW, outH) * border.padRatio).roundToInt()

        if (mode == LiveLayoutMode.SINGLE) {
            val bmp = bitmaps.firstOrNull { it != null }
            if (bmp != null) {
                val dst = RectF(pad.toFloat(), pad.toFloat(), (outW - pad).toFloat(), (outH - pad).toFloat())
                drawCenterCrop(canvas, bmp, dst, paint)
            }
        } else {
            // 3-panel vertical cinema stack (上格 / 中格 / 下格)
            val panelCount = 3
            val innerW = (outW - pad * 2).coerceAtLeast(32)
            val totalPadY = pad * (panelCount + 1)
            val panelH = ((outH - totalPadY) / panelCount.toFloat()).coerceAtLeast(32f)
            for (i in 0 until panelCount) {
                val bmp = bitmaps.getOrNull(i)
                val top = pad + i * (panelH + pad)
                val dst = RectF(pad.toFloat(), top, (pad + innerW).toFloat(), top + panelH)
                if (bmp != null) {
                    drawCenterCrop(canvas, bmp, dst, paint)
                } else {
                    val emptyPaint = Paint().apply { color = Color.rgb(30, 30, 34) }
                    canvas.drawRect(dst, emptyPaint)
                }
            }
        }

        if (lut != null) {
            val px = IntArray(outW * outH)
            out.getPixels(px, 0, outW, 0, 0, outW, outH)
            lut.applyInPlace(px)
            out.setPixels(px, 0, outW, 0, 0, outW, outH)
        }
        if (overlays.isNotEmpty()) {
            PhotoOverlayRenderer.drawOverlays(canvas, outW, outH, overlays)
        }
        return out
    }

    /**
     * Generates a lightweight sequence of preview frames (for live animated playback inside the app).
     */
    fun renderPreviewSequence(
        context: Context,
        slots: List<LiveVideoSlot>,
        mode: LiveLayoutMode,
        border: LiveBorderStyle,
        clipDurationMs: Long,
        lut: CubeLut3D?,
        overlays: List<PhotoOverlayItem> = emptyList(),
        frameCount: Int = 12
    ): List<Bitmap> {
        val activeSlots = if (mode == LiveLayoutMode.SINGLE) listOfNotNull(slots.firstOrNull { it.uri != null }) else slots
        if (activeSlots.none { it.uri != null }) return emptyList()

        val retrievers = activeSlots.map { slot ->
            slot.uri?.let { uri ->
                MediaMetadataRetriever().apply {
                    runCatching { setDataSource(context, uri) }
                }
            }
        }
        try {
            val (outW, outH) = resolveDimensions(mode, retrievers.firstOrNull { it != null }, targetLongEdge = 540)
            val frames = ArrayList<Bitmap>(frameCount)
            val stepMs = clipDurationMs / frameCount.coerceAtLeast(1)
            for (f in 0 until frameCount) {
                val perSlot = activeSlots.mapIndexed { idx, slot ->
                    val r = retrievers.getOrNull(idx) ?: return@mapIndexed null
                    val tMs = (slot.startMs + f * stepMs).coerceIn(0L, slot.durationMs.coerceAtLeast(0L))
                    extractScaledFrame(r, tMs, maxOf(outW, outH))
                }
                frames.add(composeFrame(perSlot, mode, border, outW, outH, lut, overlays))
                perSlot.forEach { it?.recycle() }
            }
            return frames
        } finally {
            retrievers.forEach { runCatching { it?.release() } }
        }
    }

    /**
     * Exports a standard Android Motion Photo (`MVIMG_yyyyMMdd_HHmmss.jpg`) to `Pictures/SonyFastConnect`.
     * Combines high-res cover JPEG + XMP MotionPhoto metadata + H.264 MP4 video stream.
     */
    fun exportMotionPhotoToGallery(
        context: Context,
        slots: List<LiveVideoSlot>,
        mode: LiveLayoutMode,
        border: LiveBorderStyle,
        clipDurationMs: Long,
        coverRatio: Float,
        lut: CubeLut3D?,
        overlays: List<PhotoOverlayItem> = emptyList(),
        onProgress: (Float) -> Unit
    ): String {
        val activeSlots = if (mode == LiveLayoutMode.SINGLE) {
            listOfNotNull(slots.firstOrNull { it.uri != null })
        } else {
            slots
        }
        require(activeSlots.any { it.uri != null }) { "请先选择至少一段视频" }

        val retrievers = activeSlots.map { slot ->
            slot.uri?.let { uri ->
                MediaMetadataRetriever().apply { setDataSource(context, uri) }
            }
        }

        val tempMp4 = File(context.cacheDir, "sfc_live_${System.currentTimeMillis()}.mp4")
        try {
            // Even dimensions required by H.264 encoders (multiple of 16 for universal hardware support)
            val (rawW, rawH) = resolveDimensions(mode, retrievers.firstOrNull { it != null }, targetLongEdge = 1080)
            val outW = (rawW / 16) * 16
            val outH = (rawH / 16) * 16

            val fps = 20
            val safeDurMs = clipDurationMs.coerceIn(1500L, 5000L)
            val totalFrames = ((safeDurMs / 1000f) * fps).roundToInt().coerceIn(20, 100)
            val coverIndex = (totalFrames * coverRatio.coerceIn(0f, 1f)).roundToInt().coerceIn(0, totalFrames - 1)
            val stepUs = 1_000_000L / fps

            var coverJpegBytes: ByteArray? = null

            encodeMp4FromFrames(tempMp4, outW, outH, fps, totalFrames) { frameIdx ->
                val offsetMs = (frameIdx * 1000L) / fps
                val perSlot = activeSlots.mapIndexed { idx, slot ->
                    val r = retrievers.getOrNull(idx) ?: return@mapIndexed null
                    val tMs = (slot.startMs + offsetMs).coerceIn(0L, slot.durationMs.coerceAtLeast(0L))
                    extractScaledFrame(r, tMs, maxOf(outW, outH))
                }
                val composed = composeFrame(perSlot, mode, border, outW, outH, lut, overlays)
                perSlot.forEach { it?.recycle() }

                if (frameIdx == coverIndex) {
                    val baos = ByteArrayOutputStream()
                    composed.compress(Bitmap.CompressFormat.JPEG, 94, baos)
                    coverJpegBytes = baos.toByteArray()
                }
                onProgress((frameIdx + 1).toFloat() / totalFrames.toFloat() * 0.92f)
                composed
            }

            val jpeg = coverJpegBytes ?: error("未能生成实况图封面")
            val mp4Bytes = tempMp4.readBytes()
            val coverTimestampUs = coverIndex * stepUs
            val motionPhotoBytes = injectMotionPhotoXmpAndAppendMp4(jpeg, mp4Bytes, coverTimestampUs)

            onProgress(0.98f)
            val fileName = saveMotionPhotoBytes(context, motionPhotoBytes)
            onProgress(1f)
            return fileName
        } finally {
            retrievers.forEach { runCatching { it?.release() } }
            runCatching { tempMp4.delete() }
        }
    }

    /** Hardware/Software H.264 MP4 encoder using Android MediaCodec Surface input + MediaMuxer. */
    private fun encodeMp4FromFrames(
        outputFile: File,
        width: Int,
        height: Int,
        fps: Int,
        totalFrames: Int,
        frameProvider: (Int) -> Bitmap
    ) {
        val mime = MediaFormat.MIMETYPE_VIDEO_AVC
        val format = MediaFormat.createVideoFormat(mime, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, 6_000_000)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }

        val codec = MediaCodec.createEncoderByType(mime)
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        var trackIndex = -1
        val bufferInfo = MediaCodec.BufferInfo()

        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            val inputSurface = codec.createInputSurface()
            codec.start()
            muxer = MediaMuxer(outputFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)

            fun drainEncoder(endOfStream: Boolean) {
                if (endOfStream) codec.signalEndOfInputStream()
                while (true) {
                    val outIdx = codec.dequeueOutputBuffer(bufferInfo, 10_000L)
                    if (outIdx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                        if (!endOfStream) break
                    } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        if (!muxerStarted) {
                            trackIndex = muxer!!.addTrack(codec.outputFormat)
                            muxer!!.start()
                            muxerStarted = true
                        }
                    } else if (outIdx >= 0) {
                        val encoded = codec.getOutputBuffer(outIdx)
                        if (encoded != null && bufferInfo.size > 0 && (bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                            if (muxerStarted) {
                                encoded.position(bufferInfo.offset)
                                encoded.limit(bufferInfo.offset + bufferInfo.size)
                                muxer!!.writeSampleData(trackIndex, encoded, bufferInfo)
                            }
                        }
                        codec.releaseOutputBuffer(outIdx, false)
                        if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) break
                    }
                }
            }

            for (i in 0 until totalFrames) {
                val frame = frameProvider(i)
                try {
                    val canvas = inputSurface.lockCanvas(null)
                    try {
                        canvas.drawBitmap(frame, 0f, 0f, null)
                    } finally {
                        inputSurface.unlockCanvasAndPost(canvas)
                    }
                } finally {
                    frame.recycle()
                }
                drainEncoder(endOfStream = false)
            }
            drainEncoder(endOfStream = true)
            inputSurface.release()
        } finally {
            runCatching { codec.stop() }
            runCatching { codec.release() }
            if (muxerStarted) runCatching { muxer?.stop() }
            runCatching { muxer?.release() }
        }
    }

    /**
     * Injects Google Motion Photo V1 + V2 XMP APP1 packet right after JPEG SOI (`FF D8`),
     * then appends the raw MP4 bytes at the tail.
     */
    private fun injectMotionPhotoXmpAndAppendMp4(jpeg: ByteArray, mp4: ByteArray, coverTimestampUs: Long): ByteArray {
        require(jpeg.size > 2 && jpeg[0] == 0xFF.toByte() && jpeg[1] == 0xD8.toByte()) { "无效 JPEG 封面" }
        val mp4Len = mp4.size
        val xmpBody = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="SonyFastConnect">
              <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about=""
                  xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
                  xmlns:Container="http://ns.google.com/photos/1.0/container/"
                  xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
                  GCamera:MotionPhoto="1"
                  GCamera:MotionPhotoVersion="1"
                  GCamera:MotionPhotoPresentationTimestampUs="$coverTimestampUs"
                  GCamera:MicroVideo="1"
                  GCamera:MicroVideoVersion="1"
                  GCamera:MicroVideoOffset="$mp4Len"
                  GCamera:MicroVideoPresentationTimestampUs="$coverTimestampUs">
                  <Container:Directory>
                    <rdf:Seq>
                      <rdf:li rdf:parseType="Resource">
                        <Container:Item Item:Semantic="Primary" Item:Mime="image/jpeg"/>
                      </rdf:li>
                      <rdf:li rdf:parseType="Resource">
                        <Container:Item Item:Semantic="MotionPhoto" Item:Mime="video/mp4" Item:Length="$mp4Len"/>
                      </rdf:li>
                    </rdf:Seq>
                  </Container:Directory>
                </rdf:Description>
              </rdf:RDF>
            </x:xmpmeta>
        """.trimIndent()

        val header = "http://ns.adobe.com/xap/1.0/\u0000".toByteArray(Charsets.US_ASCII)
        val payload = header + xmpBody.toByteArray(Charsets.UTF_8)
        val segLen = payload.size + 2

        val out = ByteArrayOutputStream(jpeg.size + segLen + 2 + mp4.size)
        // SOI
        out.write(0xFF)
        out.write(0xD8)
        // APP1 XMP segment
        out.write(0xFF)
        out.write(0xE1)
        out.write((segLen ushr 8) and 0xFF)
        out.write(segLen and 0xFF)
        out.write(payload)
        // Rest of JPEG
        out.write(jpeg, 2, jpeg.size - 2)
        // Appended MP4
        out.write(mp4)
        return out.toByteArray()
    }

    private fun saveMotionPhotoBytes(context: Context, bytes: ByteArray): String {
        val stamp = java.text.SimpleDateFormat("yyyyMMdd_HHmmss", java.util.Locale.US).format(java.util.Date())
        // MVIMG_ prefix is the standard Android Motion Photo naming convention recognized by galleries
        val fileName = "MVIMG_$stamp.jpg"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
                put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg")
                put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/SonyFastConnect")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val resolver = context.contentResolver
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: error("无法创建相册动态照片")
            try {
                resolver.openOutputStream(uri)?.use { it.write(bytes) } ?: error("无法打开输出流")
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            } catch (t: Throwable) {
                runCatching { resolver.delete(uri, null, null) }
                throw t
            }
        } else {
            @Suppress("DEPRECATION")
            val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), "SonyFastConnect")
            dir.mkdirs()
            FileOutputStream(File(dir, fileName)).use { it.write(bytes) }
        }
        return fileName
    }

    private fun resolveDimensions(
        mode: LiveLayoutMode,
        firstRetriever: MediaMetadataRetriever?,
        targetLongEdge: Int
    ): Pair<Int, Int> {
        if (mode == LiveLayoutMode.THREE_PANEL) {
            // 9:16 vertical cinema stack
            val h = targetLongEdge
            val w = (h * 9f / 16f).roundToInt()
            return w to h
        }
        val vw = firstRetriever?.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 16
        val vh = firstRetriever?.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 9
        val rot = firstRetriever?.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
        val effW = if (rot == 90 || rot == 270) vh else vw
        val effH = if (rot == 90 || rot == 270) vw else vh
        return if (effW >= effH) {
            val w = targetLongEdge
            val h = (targetLongEdge * effH.toFloat() / effW.coerceAtLeast(1)).roundToInt().coerceAtLeast(160)
            w to h
        } else {
            val h = targetLongEdge
            val w = (targetLongEdge * effW.toFloat() / effH.coerceAtLeast(1)).roundToInt().coerceAtLeast(160)
            w to h
        }
    }

    private fun extractScaledFrame(retriever: MediaMetadataRetriever, timeMs: Long, maxEdge: Int): Bitmap? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            retriever.getScaledFrameAtTime(
                timeMs * 1000L,
                MediaMetadataRetriever.OPTION_CLOSEST,
                maxEdge,
                maxEdge
            ) ?: retriever.getFrameAtTime(timeMs * 1000L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
        } else {
            retriever.getFrameAtTime(timeMs * 1000L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
        }
    }

    private fun drawCenterCrop(canvas: Canvas, bmp: Bitmap, dst: RectF, paint: Paint) {
        val dstAspect = dst.width() / dst.height().coerceAtLeast(1f)
        val srcAspect = bmp.width.toFloat() / bmp.height.coerceAtLeast(1f)
        val srcRect = if (srcAspect > dstAspect) {
            val cropW = (bmp.height * dstAspect).roundToInt().coerceIn(1, bmp.width)
            val left = (bmp.width - cropW) / 2
            Rect(left, 0, left + cropW, bmp.height)
        } else {
            val cropH = (bmp.width / dstAspect).roundToInt().coerceIn(1, bmp.height)
            val top = (bmp.height - cropH) / 2
            Rect(0, top, bmp.width, top + cropH)
        }
        canvas.drawBitmap(bmp, srcRect, dst, paint)
    }
}
