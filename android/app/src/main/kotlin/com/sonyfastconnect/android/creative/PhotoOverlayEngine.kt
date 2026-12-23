package com.sonyfastconnect.android.creative

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import java.util.UUID
import kotlin.math.max
import kotlin.math.min

/**
 * 12 curated editorial & artistic typography styles combining Android system font families
 * with real typographic effects (letter-spacing, hollow stroke, neon glow, 3D offset, seal stamp).
 */
enum class PhotoTextFontStyle(val label: String) {
    SANS_BOLD("黑体现代"),
    SERIF("衬线优雅"),
    MAGAZINE_WIDE("杂志宽距"),
    CINEMA_SUB("电影字幕"),
    POSTER_HEAVY("粗体海报"),
    HOLLOW_STROKE("空心描边"),
    NEON_GLOW("霓虹发光"),
    FILM_DATE("胶片日期"),
    SCRIPT_ART("手写艺术"),
    VINTAGE_STAMP("复古印章"),
    THIN_LUXURY("极细轻奢"),
    SHADOW_3D("立体浮雕");

    fun typeface(): Typeface = when (this) {
        SANS_BOLD -> Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        SERIF -> Typeface.create(Typeface.SERIF, Typeface.NORMAL)
        MAGAZINE_WIDE -> Typeface.create("sans-serif-light", Typeface.NORMAL)
        CINEMA_SUB -> Typeface.create("sans-serif-condensed", Typeface.BOLD)
        POSTER_HEAVY -> Typeface.create("sans-serif-black", Typeface.BOLD)
        HOLLOW_STROKE -> Typeface.create("sans-serif-black", Typeface.BOLD)
        NEON_GLOW -> Typeface.create("sans-serif-medium", Typeface.BOLD)
        FILM_DATE -> Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
        SCRIPT_ART -> Typeface.create("cursive", Typeface.BOLD)
        VINTAGE_STAMP -> Typeface.create(Typeface.SERIF, Typeface.BOLD)
        THIN_LUXURY -> Typeface.create("sans-serif-thin", Typeface.NORMAL)
        SHADOW_3D -> Typeface.create("sans-serif-black", Typeface.BOLD)
    }

    fun letterSpacing(): Float = when (this) {
        MAGAZINE_WIDE -> 0.28f
        THIN_LUXURY -> 0.22f
        FILM_DATE -> 0.14f
        CINEMA_SUB -> 0.06f
        VINTAGE_STAMP -> 0.10f
        else -> 0.02f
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
            val style = item.fontStyle

            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                textSize = fontSize
                typeface = style.typeface()
                letterSpacing = if (item.isEmoji) 0f else style.letterSpacing()
                color = item.swatch.argb
                this.alpha = alpha
                textAlign = Paint.Align.CENTER
                if (!item.isEmoji) {
                    when (style) {
                        PhotoTextFontStyle.NEON_GLOW -> {
                            setShadowLayer(fontSize * 0.35f, 0f, 0f, item.swatch.argb)
                        }
                        PhotoTextFontStyle.FILM_DATE -> {
                            setShadowLayer(fontSize * 0.25f, 0f, 0f, Color.rgb(255, 110, 20))
                        }
                        PhotoTextFontStyle.HOLLOW_STROKE -> {
                            this.style = Paint.Style.STROKE
                            strokeWidth = max(2f, fontSize * 0.055f)
                            strokeJoin = Paint.Join.ROUND
                        }
                        else -> if (!item.hasBackground && style != PhotoTextFontStyle.VINTAGE_STAMP) {
                            setShadowLayer(
                                fontSize * 0.12f,
                                0f,
                                fontSize * 0.05f,
                                Color.argb((alpha * 0.65f).toInt(), 0, 0, 0)
                            )
                        }
                    }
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

            // Optional frosted background pill OR vintage seal stamp frame
            if (!item.isEmoji && (item.hasBackground || style == PhotoTextFontStyle.VINTAGE_STAMP)) {
                val padX = fontSize * 0.42f
                val padY = fontSize * 0.24f
                val bgRect = RectF(
                    -maxLineW / 2f - padX,
                    -totalHeight / 2f - padY,
                    maxLineW / 2f + padX,
                    totalHeight / 2f + padY
                )
                if (style == PhotoTextFontStyle.VINTAGE_STAMP) {
                    val sealPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                        color = item.swatch.argb
                        this.alpha = alpha
                        this.style = Paint.Style.STROKE
                        strokeWidth = max(2.5f, fontSize * 0.065f)
                    }
                    canvas.drawRoundRect(bgRect, fontSize * 0.12f, fontSize * 0.12f, sealPaint)
                    val innerRect = RectF(
                        bgRect.left + fontSize * 0.10f,
                        bgRect.top + fontSize * 0.10f,
                        bgRect.right - fontSize * 0.10f,
                        bgRect.bottom - fontSize * 0.10f
                    )
                    sealPaint.strokeWidth = max(1.2f, fontSize * 0.028f)
                    canvas.drawRoundRect(innerRect, fontSize * 0.08f, fontSize * 0.08f, sealPaint)
                } else {
                    val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                        color = if (item.swatch == PhotoTextSwatch.BLACK) Color.argb((alpha * 0.85f).toInt(), 255, 255, 255)
                        else Color.argb((alpha * 0.65f).toInt(), 12, 12, 16)
                    }
                    canvas.drawRoundRect(bgRect, fontSize * 0.22f, fontSize * 0.22f, bgPaint)
                }
            }

            val startY = -totalHeight / 2f - fm.ascent

            // Extra artistic under-pass for Cinema Subtitle outline, 3D Shadow, or Neon Glow
            if (!item.isEmoji) {
                when (style) {
                    PhotoTextFontStyle.CINEMA_SUB -> {
                        val strokePaint = Paint(paint).apply {
                            this.style = Paint.Style.STROKE
                            strokeWidth = max(3f, fontSize * 0.09f)
                            strokeJoin = Paint.Join.ROUND
                            color = Color.argb((alpha * 0.88f).toInt(), 10, 10, 12)
                            clearShadowLayer()
                        }
                        for (i in lines.indices) {
                            canvas.drawText(lines[i], 0f, startY + i * lineHeight, strokePaint)
                        }
                    }
                    PhotoTextFontStyle.SHADOW_3D -> {
                        val depthPaint = Paint(paint).apply {
                            color = Color.argb((alpha * 0.85f).toInt(), 18, 18, 22)
                            clearShadowLayer()
                        }
                        val off = max(3f, fontSize * 0.08f)
                        for (i in lines.indices) {
                            canvas.drawText(lines[i], off, startY + i * lineHeight + off, depthPaint)
                        }
                    }
                    PhotoTextFontStyle.NEON_GLOW -> {
                        // Draw once with glow, then draw crisp white-tinted core on top
                        for (i in lines.indices) {
                            canvas.drawText(lines[i], 0f, startY + i * lineHeight, paint)
                        }
                        paint.color = Color.argb(alpha, 255, 255, 255)
                    }
                    else -> Unit
                }
            }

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
