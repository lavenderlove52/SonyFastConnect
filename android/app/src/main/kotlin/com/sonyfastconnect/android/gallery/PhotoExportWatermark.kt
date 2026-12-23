package com.sonyfastconnect.android.gallery

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import kotlin.math.max
import kotlin.math.roundToInt

enum class ExportBorderStyle(val label: String) {
    NONE("无边框"),
    FILM_WHITE("经典白框"),
    POLAROID_BOTTOM("拍立得底栏"),
    CINEMA_BLACK("电影黑框")
}

data class ExportWatermarkConfig(
    val borderStyle: ExportBorderStyle = ExportBorderStyle.NONE,
    val customText: String = "",
    val showCameraModel: Boolean = true,
    val showDate: Boolean = true
) {
    val isActive: Boolean
        get() = borderStyle != ExportBorderStyle.NONE || customText.isNotBlank()

    companion object {
        private const val PREFS_NAME = "sfc_export_watermark"

        fun load(context: Context): ExportWatermarkConfig {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val styleName = prefs.getString("borderStyle", ExportBorderStyle.NONE.name)
            val style = ExportBorderStyle.entries.firstOrNull { it.name == styleName } ?: ExportBorderStyle.NONE
            return ExportWatermarkConfig(
                borderStyle = style,
                customText = prefs.getString("customText", "") ?: "",
                showCameraModel = prefs.getBoolean("showCameraModel", true),
                showDate = prefs.getBoolean("showDate", true)
            )
        }

        fun save(context: Context, config: ExportWatermarkConfig) {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit()
                .putString("borderStyle", config.borderStyle.name)
                .putString("customText", config.customText)
                .putBoolean("showCameraModel", config.showCameraModel)
                .putBoolean("showDate", config.showDate)
                .apply()
        }
    }
}

/**
 * Renders editorial photo borders (white film frame, Polaroid bottom bar, cinema black)
 * and custom watermark / camera model / date typography onto exported JPEGs.
 */
object PhotoWatermarkRenderer {
    fun render(
        src: Bitmap,
        config: ExportWatermarkConfig,
        cameraModel: String,
        captureDate: String
    ): Bitmap {
        if (!config.isActive) return src

        val w = src.width
        val h = src.height
        val shortSide = minOf(w, h).toFloat()

        val sidePad: Int
        val topPad: Int
        val bottomPad: Int
        val bgColor: Int
        val textColor: Int
        val subTextColor: Int

        when (config.borderStyle) {
            ExportBorderStyle.NONE -> {
                sidePad = 0; topPad = 0; bottomPad = 0
                bgColor = Color.TRANSPARENT
                textColor = Color.argb(230, 255, 255, 255)
                subTextColor = Color.argb(190, 255, 255, 255)
            }
            ExportBorderStyle.FILM_WHITE -> {
                val pad = max(24, (shortSide * 0.042f).roundToInt())
                sidePad = pad; topPad = pad; bottomPad = (pad * 1.45f).roundToInt()
                bgColor = Color.rgb(250, 250, 248)
                textColor = Color.rgb(28, 28, 30)
                subTextColor = Color.rgb(115, 115, 120)
            }
            ExportBorderStyle.POLAROID_BOTTOM -> {
                val pad = max(24, (shortSide * 0.038f).roundToInt())
                sidePad = pad; topPad = pad; bottomPad = max(120, (shortSide * 0.14f).roundToInt())
                bgColor = Color.rgb(252, 252, 250)
                textColor = Color.rgb(22, 22, 24)
                subTextColor = Color.rgb(110, 110, 116)
            }
            ExportBorderStyle.CINEMA_BLACK -> {
                val pad = max(24, (shortSide * 0.04f).roundToInt())
                sidePad = pad; topPad = pad; bottomPad = max(100, (shortSide * 0.115f).roundToInt())
                bgColor = Color.rgb(14, 14, 16)
                textColor = Color.rgb(242, 242, 245)
                subTextColor = Color.rgb(165, 165, 172)
            }
        }

        val outW = w + sidePad * 2
        val outH = h + topPad + bottomPad
        val out = Bitmap.createBitmap(outW, outH, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(out)
        if (config.borderStyle != ExportBorderStyle.NONE) {
            canvas.drawColor(bgColor)
        }
        canvas.drawBitmap(src, sidePad.toFloat(), topPad.toFloat(), null)

        val leftTitle = buildString {
            if (config.customText.isNotBlank()) {
                append(config.customText.trim())
            } else if (config.showCameraModel && cameraModel.isNotBlank()) {
                append("Shot on ").append(cameraModel.trim())
            }
        }
        val rightSubtitle = buildString {
            val parts = ArrayList<String>()
            if (config.customText.isNotBlank() && config.showCameraModel && cameraModel.isNotBlank()) {
                parts.add(cameraModel.trim())
            }
            if (config.showDate && captureDate.isNotBlank()) {
                parts.add(formatCaptureDate(captureDate))
            }
            append(parts.joinToString("  •  "))
        }

        if (leftTitle.isBlank() && rightSubtitle.isBlank()) {
            return out
        }

        val titleSize = max(22f, shortSide * 0.028f)
        val subSize = max(17f, shortSide * 0.020f)
        val titlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = textColor
            textSize = titleSize
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            if (config.borderStyle == ExportBorderStyle.NONE) {
                setShadowLayer(4f, 0f, 2f, Color.argb(170, 0, 0, 0))
            }
        }
        val subPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = subTextColor
            textSize = subSize
            typeface = Typeface.MONOSPACE
            if (config.borderStyle == ExportBorderStyle.NONE) {
                setShadowLayer(4f, 0f, 2f, Color.argb(170, 0, 0, 0))
            }
        }

        if (config.borderStyle == ExportBorderStyle.NONE) {
            // Subtle bottom-right corner overlay when borderless
            val margin = max(28f, shortSide * 0.032f)
            val text = listOf(leftTitle, rightSubtitle).filter { it.isNotBlank() }.joinToString("  |  ")
            titlePaint.textAlign = Paint.Align.RIGHT
            canvas.drawText(text, outW - margin, outH - margin, titlePaint)
        } else {
            // Editorial bottom bar: left title, right metadata
            val textPadX = max(sidePad.toFloat(), shortSide * 0.045f)
            val barCenterY = topPad + h + bottomPad * 0.52f
            val titleBaseline = barCenterY - (titlePaint.ascent() + titlePaint.descent()) * 0.5f
            if (leftTitle.isNotBlank()) {
                titlePaint.textAlign = Paint.Align.LEFT
                canvas.drawText(leftTitle, textPadX, titleBaseline, titlePaint)
            }
            if (rightSubtitle.isNotBlank()) {
                val subBaseline = barCenterY - (subPaint.ascent() + subPaint.descent()) * 0.5f
                subPaint.textAlign = Paint.Align.RIGHT
                canvas.drawText(rightSubtitle, outW - textPadX, subBaseline, subPaint)
            }
        }

        return out
    }

    private fun formatCaptureDate(raw: String): String {
        // PTP CaptureDate is typically "YYYYMMDDTHHMMSS"
        val clean = raw.trim()
        if (clean.length >= 8 && clean.take(8).all { it.isDigit() }) {
            return "${clean.substring(0, 4)}.${clean.substring(4, 6)}.${clean.substring(6, 8)}"
        }
        return clean.take(16)
    }
}
