package com.sonyfastconnect.android.creative

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import com.sonyfastconnect.android.gallery.ExportWatermarkConfig
import com.sonyfastconnect.android.gallery.PhotoWatermarkRenderer
import com.sonyfastconnect.android.monitor.CubeLut3D
import java.io.File
import java.io.FileOutputStream
import kotlin.math.max
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sqrt

data class ColorAdjustments(
    val exposure: Float = 0f,      // -2.0 .. +2.0 EV
    val contrast: Float = 0f,      // -100 .. +100
    val highlights: Float = 0f,    // -100 .. +100
    val shadows: Float = 0f,       // -100 .. +100
    val warmth: Float = 0f,        // -100 .. +100
    val tint: Float = 0f,          // -100 .. +100
    val saturation: Float = 0f,    // -100 .. +100
    val vignette: Float = 0f,      // 0 .. 100
    val grain: Float = 0f,         // 0 .. 100
    val lutStrength: Float = 1f    // 0 .. 1
) {
    val isNeutral: Boolean
        get() = exposure == 0f && contrast == 0f && highlights == 0f && shadows == 0f &&
            warmth == 0f && tint == 0f && saturation == 0f && vignette == 0f && grain == 0f
}

object PhotoColorEngine {
    /** Loads an image Uri with EXIF orientation corrected and bounded to [maxLongEdge] to prevent OOM. */
    fun loadBitmapBounded(context: Context, uri: Uri, maxLongEdge: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        context.contentResolver.openInputStream(uri)?.use {
            BitmapFactory.decodeStream(it, null, bounds)
        }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

        val longEdge = max(bounds.outWidth, bounds.outHeight)
        var sampleSize = 1
        while (longEdge / (sampleSize * 2) >= maxLongEdge) {
            sampleSize *= 2
        }

        val decodeOpts = BitmapFactory.Options().apply {
            inSampleSize = sampleSize
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        val decoded = context.contentResolver.openInputStream(uri)?.use {
            BitmapFactory.decodeStream(it, null, decodeOpts)
        } ?: return null

        val orientation = runCatching {
            context.contentResolver.openInputStream(uri)?.use { stream ->
                ExifInterface(stream).getAttributeInt(
                    ExifInterface.TAG_ORIENTATION,
                    ExifInterface.ORIENTATION_NORMAL
                )
            } ?: ExifInterface.ORIENTATION_NORMAL
        }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)

        val rotated = applyExifOrientation(decoded, orientation)
        if (rotated !== decoded) decoded.recycle()

        val rw = rotated.width
        val rh = rotated.height
        val rLong = max(rw, rh)
        if (rLong > maxLongEdge) {
            val scale = maxLongEdge.toFloat() / rLong.toFloat()
            val scaled = Bitmap.createScaledBitmap(
                rotated,
                (rw * scale).roundToInt().coerceAtLeast(1),
                (rh * scale).roundToInt().coerceAtLeast(1),
                true
            )
            if (scaled !== rotated) rotated.recycle()
            return scaled
        }
        return rotated
    }

    /** Applies exposure/tone/color adjustments, optional 3D LUT with blend strength, text/emoji overlays, and optional watermark/border. */
    fun render(
        source: Bitmap,
        adjustments: ColorAdjustments,
        lut: CubeLut3D?,
        overlays: List<PhotoOverlayItem> = emptyList(),
        watermark: ExportWatermarkConfig = ExportWatermarkConfig(),
        cameraLabel: String = "SonyFastConnect"
    ): Bitmap {
        val w = source.width
        val h = source.height
        val count = w * h
        val pixels = IntArray(count)
        source.getPixels(pixels, 0, w, 0, 0, w, h)

        val expGain = 2f.pow(adjustments.exposure)
        val contrastFactor = 1f + (adjustments.contrast / 100f) * 0.75f
        val hlShift = adjustments.highlights / 100f
        val shShift = adjustments.shadows / 100f
        val warmShift = adjustments.warmth / 100f
        val tintShift = adjustments.tint / 100f
        val satFactor = (1f + adjustments.saturation / 100f).coerceIn(0f, 2f)
        val vigAmt = (adjustments.vignette / 100f).coerceIn(0f, 1f)
        val grainAmt = (adjustments.grain / 100f).coerceIn(0f, 1f)
        val lutBlend = adjustments.lutStrength.coerceIn(0f, 1f)

        val hasGrade = !adjustments.isNeutral
        if (hasGrade) {
            val cx = w * 0.5f
            val cy = h * 0.5f
            val invMaxR = 1f / sqrt(cx * cx + cy * cy).coerceAtLeast(1f)
            var seed = 0x12345678

            for (y in 0 until h) {
                val row = y * w
                val dy = y - cy
                val dy2 = dy * dy
                for (x in 0 until w) {
                    val idx = row + x
                    val px = pixels[idx]
                    var r = ((px ushr 16) and 0xFF) / 255f
                    var g = ((px ushr 8) and 0xFF) / 255f
                    var b = (px and 0xFF) / 255f

                    // Exposure
                    if (adjustments.exposure != 0f) {
                        r *= expGain
                        g *= expGain
                        b *= expGain
                    }

                    // Warmth & Tint
                    if (warmShift != 0f) {
                        r *= (1f + warmShift * 0.14f)
                        b *= (1f - warmShift * 0.14f)
                    }
                    if (tintShift != 0f) {
                        g *= (1f - tintShift * 0.10f)
                        r *= (1f + tintShift * 0.05f)
                        b *= (1f + tintShift * 0.05f)
                    }

                    // Highlights & Shadows selective luminance shaping
                    if (hlShift != 0f || shShift != 0f) {
                        val lum = (0.299f * r + 0.587f * g + 0.114f * b).coerceIn(0f, 1f)
                        var delta = 0f
                        if (shShift != 0f) {
                            val shadowMask = (1f - lum) * (1f - lum)
                            delta += shShift * 0.35f * shadowMask
                        }
                        if (hlShift != 0f) {
                            val hlMask = lum * lum
                            delta += hlShift * 0.32f * hlMask
                        }
                        r += delta
                        g += delta
                        b += delta
                    }

                    // Contrast around mid-gray
                    if (adjustments.contrast != 0f) {
                        r = (r - 0.5f) * contrastFactor + 0.5f
                        g = (g - 0.5f) * contrastFactor + 0.5f
                        b = (b - 0.5f) * contrastFactor + 0.5f
                    }

                    // Saturation
                    if (adjustments.saturation != 0f) {
                        val lum = 0.299f * r + 0.587f * g + 0.114f * b
                        r = lum + (r - lum) * satFactor
                        g = lum + (g - lum) * satFactor
                        b = lum + (b - lum) * satFactor
                    }

                    // Vignette
                    if (vigAmt > 0.001f) {
                        val dx = x - cx
                        val dist = sqrt(dx * dx + dy2) * invMaxR
                        val falloff = (1f - vigAmt * 0.65f * dist * dist).coerceIn(0.25f, 1f)
                        r *= falloff
                        g *= falloff
                        b *= falloff
                    }

                    // Film Grain (fast deterministic xorshift)
                    if (grainAmt > 0.001f) {
                        seed = seed xor (seed shl 13)
                        seed = seed xor (seed ushr 17)
                        seed = seed xor (seed shl 5)
                        val noise = ((seed and 0xFF) / 127.5f - 1f) * grainAmt * 0.09f
                        r += noise
                        g += noise
                        b += noise
                    }

                    val ri = (r.coerceIn(0f, 1f) * 255f + 0.5f).toInt()
                    val gi = (g.coerceIn(0f, 1f) * 255f + 0.5f).toInt()
                    val bi = (b.coerceIn(0f, 1f) * 255f + 0.5f).toInt()
                    pixels[idx] = (0xFF shl 24) or (ri shl 16) or (gi shl 8) or bi
                }
            }
        }

        // Apply 3D LUT with optional blend strength
        if (lut != null && lutBlend > 0.001f) {
            if (lutBlend >= 0.995f) {
                lut.applyInPlace(pixels)
            } else {
                val orig = pixels.copyOf()
                lut.applyInPlace(pixels)
                val inv = 1f - lutBlend
                for (i in 0 until count) {
                    val o = orig[i]
                    val p = pixels[i]
                    val r = (((o ushr 16) and 0xFF) * inv + ((p ushr 16) and 0xFF) * lutBlend + 0.5f).toInt()
                    val g = (((o ushr 8) and 0xFF) * inv + ((p ushr 8) and 0xFF) * lutBlend + 0.5f).toInt()
                    val b = ((o and 0xFF) * inv + (p and 0xFF) * lutBlend + 0.5f).toInt()
                    pixels[i] = (0xFF shl 24) or (r shl 16) or (g shl 8) or b
                }
            }
        }

        val graded = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        graded.setPixels(pixels, 0, w, 0, 0, w, h)

        if (overlays.isNotEmpty()) {
            val overlayCanvas = android.graphics.Canvas(graded)
            PhotoOverlayRenderer.drawOverlays(overlayCanvas, w, h, overlays)
        }

        if (watermark.isActive) {
            val today = java.text.SimpleDateFormat("yyyy.MM.dd", java.util.Locale.US).format(java.util.Date())
            val framed = PhotoWatermarkRenderer.render(
                src = graded,
                config = watermark,
                cameraModel = cameraLabel,
                captureDate = today
            )
            if (framed !== graded) graded.recycle()
            return framed
        }
        return graded
    }

    /** Saves a JPEG bitmap to `Pictures/SonyFastConnect`. */
    fun saveJpegToGallery(context: Context, bitmap: Bitmap, filePrefix: String): String {
        val stamp = java.text.SimpleDateFormat("yyyyMMdd_HHmmss", java.util.Locale.US).format(java.util.Date())
        val fileName = "${filePrefix}_$stamp.jpg"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
                put(MediaStore.MediaColumns.MIME_TYPE, "image/jpeg")
                put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/SonyFastConnect")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val resolver = context.contentResolver
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: error("无法创建相册图片")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    check(bitmap.compress(Bitmap.CompressFormat.JPEG, 95, out)) { "JPEG 压缩失败" }
                } ?: error("无法打开相册输出流")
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
            val file = File(dir, fileName)
            FileOutputStream(file).use { out ->
                check(bitmap.compress(Bitmap.CompressFormat.JPEG, 95, out)) { "JPEG 压缩失败" }
            }
        }
        return fileName
    }

    private fun applyExifOrientation(src: Bitmap, orientation: Int): Bitmap {
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.preScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.preScale(1f, -1f)
            else -> return src
        }
        return Bitmap.createBitmap(src, 0, 0, src.width, src.height, matrix, true)
    }
}
