package com.sonyfastconnect.android.creative

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Typeface
import java.util.UUID
import kotlin.math.max
import kotlin.math.min

enum class PhotoTextFontStyle(val label: String) {
    SANS_BOLD("黑体现代"),
    SERIF("衬线优雅"),
    POSTER("粗体海报"),
    MONO("打字机"),
    ITALIC("斜体手写");

    fun typeface(): Typeface = when (this) {
        SANS_BOLD -> Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        SERIF -> Typeface.create(Typeface.SERIF, Typeface.NORMAL)
        POSTER -> Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        MONO -> Typeface.create(Typeface.MONOSPACE, Typeface.NORMAL)
        ITALIC -> Typeface.create(Typeface.SERIF, Typeface.BOLD_ITALIC)
    }
}

enum class PhotoTextDirection(val label: String) {
    HORIZONTAL("横排"),
    VERTICAL("竖排")
}

enum class PhotoTextSwatch(val label: String, val argb: Int) {
    WHITE("纯白", Color.WHITE),
    BLACK("墨黑", Color.rgb(18, 18, 20)),
    CAMERA_GOLD("相机金", Color.rgb(255, 214, 10)),
    FILM_RED("胶片红", Color.rgb(255, 69, 58)),
    CREAM("奶油米", Color.rgb(245, 230, 200)),
    SKY_BLUE("天空蓝", Color.rgb(56, 163, 255)),
    FOREST("森绿", Color.rgb(52, 199, 89)),
    BLUSH("樱花粉", Color.rgb(244, 182, 194))
}

data class PhotoOverlayItem(
    val id: String = UUID.randomUUID().toString(),
    val content: String,
    val isEmoji: Boolean = false,
    val normX: Float = 0.5f,          // 0..1 relative to photo width
    val normY: Float = 0.5f,          // 0..1 relative to photo height
    val scale: Float = 1.0f,          // 0.4..3.0
    val rotationDeg: Float = 0f,      // -180..180
    val fontStyle: PhotoTextFontStyle = PhotoTextFontStyle.SANS_BOLD,
    val direction: PhotoTextDirection = PhotoTextDirection.HORIZONTAL,
    val swatch: PhotoTextSwatch = PhotoTextSwatch.WHITE,
    val hasBackground: Boolean = false,
    val opacity: Float = 1.0f         // 0.2..1.0
)

object PhotoOverlayRenderer {
    val quickEmojis = listOf(
        "📷", "🎞️", "✨", "🌅", "🏔️", "🚗", "☕️", "🌸",
        "🔥", "🤍", "❤️", "📍", "✈️", "🎬", "🌙", "🌊"
    )

    /** Draws all text & emoji overlays onto [canvas] in exact normalized coordinates (preview == HD export). */
    fun drawOverlays(canvas: Canvas, width: Int, height: Int, overlays: List<PhotoOverlayItem>) {
        if (overlays.isEmpty()) return
        val shortSide = max(min(width, height), 1).toFloat()

        for (item in overlays) {
            if (item.content.isBlank()) continue
            val baseRatio = if (item.isEmoji) 0.13f else 0.064f
            val fontSize = (shortSide * baseRatio * item.scale).coerceIn(14f, shortSide * 0.45f)
            val alpha = (item.opacity.coerceIn(0.2f, 1f) * 255f).toInt()

            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                textSize = fontSize
                typeface = item.fontStyle.typeface()
                color = item.swatch.argb
                this.alpha = alpha
                textAlign = Paint.Align.CENTER
                if (!item.isEmoji && !item.hasBackground) {
                    setShadowLayer(fontSize * 0.12f, 0f, fontSize * 0.05f, Color.argb((alpha * 0.65f).toInt(), 0, 0, 0))
                }
            }

            val cx = item.normX.coerceIn(0.05f, 0.95f) * width
            val cy = item.normY.coerceIn(0.05f, 0.95f) * height

            canvas.save()
            canvas.translate(cx, cy)
            if (item.rotationDeg != 0f) {
                canvas.rotate(item.rotationDeg)
            }

            val lines = if (!item.isEmoji && item.direction == PhotoTextDirection.VERTICAL) {
                item.content.replace("\n", "").map { it.toString() }
            } else {
                item.content.split("\n")
            }

            val fm = paint.fontMetrics
            val lineHeight = (fm.descent - fm.ascent) * 1.15f
            val totalHeight = lineHeight * lines.size
            var maxLineW = 0f
            for (line in lines) {
                val w = paint.measureText(line)
                if (w > maxLineW) maxLineW = w
            }

            if (item.hasBackground && !item.isEmoji) {
                val padX = fontSize * 0.42f
                val padY = fontSize * 0.22f
                val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    color = if (item.swatch == PhotoTextSwatch.BLACK) Color.argb((alpha * 0.85f).toInt(), 255, 255, 255)
                    else Color.argb((alpha * 0.65f).toInt(), 12, 12, 16)
                }
                val bgRect = RectF(
                    -maxLineW / 2f - padX,
                    -totalHeight / 2f - padY,
                    maxLineW / 2f + padX,
                    totalHeight / 2f + padY
                )
                canvas.drawRoundRect(bgRect, fontSize * 0.22f, fontSize * 0.22f, bgPaint)
            }

            val startY = -totalHeight / 2f - fm.ascent
            for (i in lines.indices) {
                canvas.drawText(lines[i], 0f, startY + i * lineHeight, paint)
            }

            canvas.restore()
        }
    }

    /** Convenience helper to burn overlays onto a copy of [source]. */
    fun burnOntoBitmap(source: Bitmap, overlays: List<PhotoOverlayItem>): Bitmap {
        if (overlays.isEmpty()) return source
        val copy = source.copy(Bitmap.Config.ARGB_8888, true)
        val canvas = Canvas(copy)
        drawOverlays(canvas, copy.width, copy.height, overlays)
        return copy
    }
}
