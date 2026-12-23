package com.sonyfastconnect.android.creative

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import com.sonyfastconnect.android.monitor.CubeLut3D
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import kotlin.math.roundToInt

/**
 * Pure-Kotlin GIF89a animated encoder with fast 6x7x6 uniform color cube (252 colors)
 * + LZW compression and Netscape 2.0 infinite looping. Zero external dependencies,
 * deterministic speed (~20ms/frame at 480px wide), and crisp film-LUT color fidelity.
 */
class AnimatedGifEncoder(private val out: OutputStream) {
    private var started = false
    private var width = 0
    private var height = 0

    // 6 (R) x 7 (G) x 6 (B) = 252 colors + 4 neutral grays = 256-entry global palette
    private val palette = ByteArray(256 * 3)

    init {
        var idx = 0
        for (r in 0 until 6) {
            for (g in 0 until 7) {
                for (b in 0 until 6) {
                    palette[idx++] = (r * 255 / 5).toByte()
                    palette[idx++] = (g * 255 / 6).toByte()
                    palette[idx++] = (b * 255 / 5).toByte()
                }
            }
        }
        val extraGrays = intArrayOf(42, 106, 170, 224)
        for (gray in extraGrays) {
            palette[idx++] = gray.toByte()
            palette[idx++] = gray.toByte()
            palette[idx++] = gray.toByte()
        }
    }

    fun start(w: Int, h: Int) {
        width = w
        height = h
        started = true
        // Header: GIF89a
        out.write("GIF89a".toByteArray(Charsets.US_ASCII))
        // Logical Screen Descriptor
        writeShortLE(w)
        writeShortLE(h)
        out.write(0xF7) // Global Color Table flag (1), color res (7), sort (0), size=7 (256 colors)
        out.write(0x00) // Background color index
        out.write(0x00) // Pixel aspect ratio
        // Global Color Table (256 * 3 bytes)
        out.write(palette)
        // Netscape 2.0 Application Extension for infinite looping
        out.write(byteArrayOf(
            0x21, 0xFF.toByte(), 0x0B,
            'N'.code.toByte(), 'E'.code.toByte(), 'T'.code.toByte(), 'S'.code.toByte(),
            'C'.code.toByte(), 'A'.code.toByte(), 'P'.code.toByte(), 'E'.code.toByte(),
            '2'.code.toByte(), '.'.code.toByte(), '0'.code.toByte(),
            0x03, 0x01, 0x00, 0x00, 0x00
        ))
    }

    fun addFrame(bitmap: Bitmap, delayMs: Int) {
        check(started) { "Call start() before addFrame()" }
        val scaled = if (bitmap.width == width && bitmap.height == height) {
            bitmap
        } else {
            Bitmap.createScaledBitmap(bitmap, width, height, true)
        }
        val pixels = IntArray(width * height)
        scaled.getPixels(pixels, 0, width, 0, 0, width, height)
        if (scaled !== bitmap) scaled.recycle()

        // Quantize to 6x7x6 palette with ordered Bayer 2x2 dithering for smooth gradients
        val indices = ByteArray(pixels.size)
        val bayer = intArrayOf(-12, 12, 6, -6)
        for (y in 0 until height) {
            val row = y * width
            val by = (y and 1) shl 1
            for (x in 0 until width) {
                val px = pixels[row + x]
                val d = bayer[by or (x and 1)]
                val r = (((px ushr 16) and 0xFF) + d).coerceIn(0, 255)
                val g = (((px ushr 8) and 0xFF) + d).coerceIn(0, 255)
                val b = ((px and 0xFF) + d).coerceIn(0, 255)
                val ri = (r * 5 + 127) / 255
                val gi = (g * 6 + 127) / 255
                val bi = (b * 5 + 127) / 255
                indices[row + x] = (ri * 42 + gi * 6 + bi).toByte()
            }
        }

        // Graphic Control Extension
        val delayCs = (delayMs / 10).coerceIn(2, 65535)
        out.write(0x21)
        out.write(0xF9)
        out.write(0x04)
        out.write(0x00) // no transparency, disposal 0
        writeShortLE(delayCs)
        out.write(0x00) // transparent index
        out.write(0x00) // block terminator

        // Image Descriptor
        out.write(0x2C)
        writeShortLE(0)
        writeShortLE(0)
        writeShortLE(width)
        writeShortLE(height)
        out.write(0x00) // no local color table

        // LZW Image Data (min code size = 8)
        encodeLzw(indices, 8)
    }

    fun finish() {
        if (!started) return
        out.write(0x3B) // GIF Trailer
        out.flush()
        started = false
    }

    private fun writeShortLE(v: Int) {
        out.write(v and 0xFF)
        out.write((v ushr 8) and 0xFF)
    }

    private fun encodeLzw(indices: ByteArray, minCodeSize: Int) {
        out.write(minCodeSize)
        val clearCode = 1 shl minCodeSize
        val eoiCode = clearCode + 1
        var codeSize = minCodeSize + 1
        var nextCode = eoiCode + 1

        // Hash table for LZW dictionary (key = (prefix << 8) | suffix)
        val tableSize = 5003
        val keys = IntArray(tableSize) { -1 }
        val vals = IntArray(tableSize)

        val subBlock = ByteArray(256)
        var subLen = 0
        var bitBuf = 0
        var bitCount = 0

        fun flushSubBlock() {
            if (subLen > 0) {
                out.write(subLen)
                out.write(subBlock, 0, subLen)
                subLen = 0
            }
        }

        fun emit(code: Int) {
            bitBuf = bitBuf or (code shl bitCount)
            bitCount += codeSize
            while (bitCount >= 8) {
                subBlock[subLen++] = (bitBuf and 0xFF).toByte()
                if (subLen == 255) flushSubBlock()
                bitBuf = bitBuf ushr 8
                bitCount -= 8
            }
        }

        fun resetDict() {
            keys.fill(-1)
            codeSize = minCodeSize + 1
            nextCode = eoiCode + 1
        }

        emit(clearCode)
        if (indices.isNotEmpty()) {
            var prefix = indices[0].toInt() and 0xFF
            for (i in 1 until indices.size) {
                val k = indices[i].toInt() and 0xFF
                val key = (prefix shl 8) or k
                var slot = (key * 2654435761L).toInt().ushr(1) % tableSize
                var found = -1
                while (keys[slot] != -1) {
                    if (keys[slot] == key) {
                        found = vals[slot]
                        break
                    }
                    slot++
                    if (slot == tableSize) slot = 0
                }
                if (found != -1) {
                    prefix = found
                } else {
                    emit(prefix)
                    if (nextCode < 4096) {
                        keys[slot] = key
                        vals[slot] = nextCode
                        if (nextCode == (1 shl codeSize) && codeSize < 12) {
                            codeSize++
                        }
                        nextCode++
                    } else {
                        emit(clearCode)
                        resetDict()
                    }
                    prefix = k
                }
            }
            emit(prefix)
        }
        emit(eoiCode)
        if (bitCount > 0) {
            subBlock[subLen++] = (bitBuf and 0xFF).toByte()
        }
        flushSubBlock()
        out.write(0x00) // block terminator
    }
}

data class VideoMetadataInfo(
    val durationMs: Long,
    val width: Int,
    val height: Int,
    val previewBitmap: Bitmap?
)

object VideoToGifEngine {
    fun inspectVideo(context: Context, uri: Uri, previewAtMs: Long = 0L): VideoMetadataInfo {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(context, uri)
            val durationMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            val w = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
            val h = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
            val preview = extractFrame(retriever, previewAtMs.coerceIn(0L, durationMs.coerceAtLeast(0L)), 720)
            VideoMetadataInfo(durationMs = durationMs, width = w, height = h, previewBitmap = preview)
        } finally {
            runCatching { retriever.release() }
        }
    }

    fun extractStillFrame(context: Context, uri: Uri, timeMs: Long, lut: CubeLut3D?): Bitmap {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(context, uri)
            val raw = retriever.getFrameAtTime(timeMs * 1000L, MediaMetadataRetriever.OPTION_CLOSEST)
                ?: retriever.getFrameAtTime(timeMs * 1000L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                ?: error("无法读取该时间点的视频画面")
            val argb = raw.copy(Bitmap.Config.ARGB_8888, true)
            if (argb !== raw) raw.recycle()
            if (lut != null) {
                val px = IntArray(argb.width * argb.height)
                argb.getPixels(px, 0, argb.width, 0, 0, argb.width, argb.height)
                lut.applyInPlace(px)
                argb.setPixels(px, 0, argb.width, 0, 0, argb.width, argb.height)
            }
            argb
        } finally {
            runCatching { retriever.release() }
        }
    }

    /**
     * Converts a local video clip [startMs .. startMs+clipDurationMs] into a looping GIF89a
     * saved directly into `Pictures/SonyFastConnect`, optionally graded with a 3D LUT.
     */
    fun exportGifToGallery(
        context: Context,
        uri: Uri,
        startMs: Long,
        clipDurationMs: Long,
        fps: Int,
        targetWidth: Int,
        lut: CubeLut3D?,
        onProgress: (Float) -> Unit
    ): String {
        val safeFps = fps.coerceIn(5, 15)
        val safeDur = clipDurationMs.coerceIn(800L, 6000L)
        val totalFrames = ((safeDur / 1000f) * safeFps).roundToInt().coerceIn(4, 75)
        val stepMs = safeDur / totalFrames.coerceAtLeast(1)

        val retriever = MediaMetadataRetriever()
        val stamp = java.text.SimpleDateFormat("yyyyMMdd_HHmmss", java.util.Locale.US).format(java.util.Date())
        val fileName = "SFC_GIF_$stamp.gif"

        val resolver = context.contentResolver
        var mediaUri: Uri? = null
        var legacyFile: File? = null

        try {
            retriever.setDataSource(context, uri)
            val first = extractFrame(retriever, startMs, targetWidth)
                ?: error("无法解码视频画面")
            val outW = first.width
            val outH = first.height

            val outputStream: OutputStream = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply {
                    put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
                    put(MediaStore.MediaColumns.MIME_TYPE, "image/gif")
                    put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/SonyFastConnect")
                    put(MediaStore.MediaColumns.IS_PENDING, 1)
                }
                mediaUri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                    ?: error("无法在相册创建 GIF 文件")
                resolver.openOutputStream(mediaUri!!) ?: error("无法打开相册输出流")
            } else {
                @Suppress("DEPRECATION")
                val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), "SonyFastConnect")
                dir.mkdirs()
                legacyFile = File(dir, fileName)
                FileOutputStream(legacyFile!!)
            }

            BufferedOutputStream(outputStream, 64 * 1024).use { bos ->
                val encoder = AnimatedGifEncoder(bos)
                encoder.start(outW, outH)

                val pxBuf = IntArray(outW * outH)
                for (i in 0 until totalFrames) {
                    val frame = if (i == 0) {
                        first
                    } else {
                        extractFrame(retriever, startMs + i * stepMs, targetWidth) ?: continue
                    }
                    val mutable = if (lut != null) {
                        val copy = frame.copy(Bitmap.Config.ARGB_8888, true)
                        if (copy.width == outW && copy.height == outH) {
                            copy.getPixels(pxBuf, 0, outW, 0, 0, outW, outH)
                            lut.applyInPlace(pxBuf)
                            copy.setPixels(pxBuf, 0, outW, 0, 0, outW, outH)
                        }
                        if (copy !== frame) frame.recycle()
                        copy
                    } else {
                        frame
                    }
                    encoder.addFrame(mutable, stepMs.toInt())
                    mutable.recycle()
                    onProgress((i + 1).toFloat() / totalFrames.toFloat())
                }
                encoder.finish()
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && mediaUri != null) {
                val done = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
                resolver.update(mediaUri!!, done, null, null)
            }
            return fileName
        } catch (t: Throwable) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && mediaUri != null) {
                runCatching { resolver.delete(mediaUri!!, null, null) }
            } else {
                legacyFile?.delete()
            }
            throw t
        } finally {
            runCatching { retriever.release() }
        }
    }

    private fun extractFrame(retriever: MediaMetadataRetriever, timeMs: Long, targetWidth: Int): Bitmap? {
        val raw = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            // Decode already scaled when API >= 27 for speed & low memory
            retriever.getScaledFrameAtTime(
                timeMs * 1000L,
                MediaMetadataRetriever.OPTION_CLOSEST,
                targetWidth,
                targetWidth
            ) ?: retriever.getFrameAtTime(timeMs * 1000L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
        } else {
            retriever.getFrameAtTime(timeMs * 1000L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
        } ?: return null

        val w = raw.width.coerceAtLeast(1)
        val h = raw.height.coerceAtLeast(1)
        if (w <= targetWidth) return raw
        val scale = targetWidth.toFloat() / w.toFloat()
        val outW = targetWidth
        val outH = (h * scale).roundToInt().coerceAtLeast(1)
        val scaled = Bitmap.createScaledBitmap(raw, outW, outH, true)
        if (scaled !== raw) raw.recycle()
        return scaled
    }
}
