package com.sonyfastconnect.android.creative

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Typeface
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

enum class CollageLayout(val label: String) {
    VERTICAL_STRIP("竖拼长图"),
    HORIZONTAL_STRIP("横拼宽幅"),
    GRID_2("2列网格"),
    GRID_3("3列九宫"),
    HERO_TOP("1大+多小")
}

enum class CollageBackground(val label: String, val argb: Int, val textArgb: Int) {
    WHITE("纯白", Color.rgb(252, 252, 250), Color.rgb(36, 36, 40)),
    WARM_PAPER("暖纸白", Color.rgb(245, 240, 230), Color.rgb(55, 48, 42)),
    BLACK("电影黑", Color.rgb(14, 14, 16), Color.rgb(232, 232, 236)),
    CHARCOAL("炭灰", Color.rgb(34, 36, 40), Color.rgb(225, 225, 230))
}

data class CollageConfig(
    val layout: CollageLayout = CollageLayout.VERTICAL_STRIP,
    val spacingPx: Int = 20,
    val cornerRadiusPx: Float = 16f,
    val background: CollageBackground = CollageBackground.WHITE,
    val footerText: String = ""
)

object PhotoCollageEngine {
    /**
     * Composes 2..9 bitmaps into a crisp collage bounded to [targetWidth] (for preview or HD export).
     */
    fun compose(bitmaps: List<Bitmap>, config: CollageConfig, targetWidth: Int): Bitmap {
        require(bitmaps.isNotEmpty()) { "请至少选择一张照片" }
        val pad = config.spacingPx.coerceIn(0, 80)
        val radius = config.cornerRadiusPx.coerceIn(0f, 64f)
        val footerHeight = if (config.footerText.isNotBlank()) max(72, (targetWidth * 0.065f).roundToInt()) else 0

        val rects = ArrayList<RectF>(bitmaps.size)
        val canvasW: Int
        val canvasH: Int

        when (config.layout) {
            CollageLayout.VERTICAL_STRIP -> {
                canvasW = targetWidth
                val innerW = (canvasW - pad * 2).coerceAtLeast(64)
                var y = pad.toFloat()
                for (bmp in bitmaps) {
                    val aspect = bmp.height.toFloat() / bmp.width.coerceAtLeast(1).toFloat()
                    val h = (innerW * aspect).coerceIn(innerW * 0.35f, innerW * 1.6f)
                    rects.add(RectF(pad.toFloat(), y, (pad + innerW).toFloat(), y + h))
                    y += h + pad
                }
                canvasH = (y + footerHeight).roundToInt().coerceAtLeast(120)
            }
            CollageLayout.HORIZONTAL_STRIP -> {
                val cellH = (targetWidth * 0.55f).roundToInt().coerceAtLeast(180)
                var x = pad.toFloat()
                for (bmp in bitmaps) {
                    val aspect = bmp.width.toFloat() / bmp.height.coerceAtLeast(1).toFloat()
                    val w = (cellH * aspect).coerceIn(cellH * 0.5f, cellH * 1.8f)
                    rects.add(RectF(x, pad.toFloat(), x + w, (pad + cellH).toFloat()))
                    x += w + pad
                }
                canvasW = x.roundToInt().coerceAtLeast(240)
                canvasH = cellH + pad * 2 + footerHeight
            }
            CollageLayout.GRID_2, CollageLayout.GRID_3 -> {
                val cols = if (config.layout == CollageLayout.GRID_2) 2 else 3
                val rows = ceil(bitmaps.size / cols.toFloat()).toInt().coerceAtLeast(1)
                canvasW = targetWidth
                val cellW = ((canvasW - pad * (cols + 1)) / cols.toFloat()).coerceAtLeast(64f)
                val cellH = cellW // Clean square tiles for grids
                for (i in bitmaps.indices) {
                    val r = i / cols
                    val c = i % cols
                    val left = pad + c * (cellW + pad)
                    val top = pad + r * (cellH + pad)
                    rects.add(RectF(left, top, left + cellW, top + cellH))
                }
                canvasH = (pad + rows * (cellH + pad) + footerHeight).roundToInt()
            }
            CollageLayout.HERO_TOP -> {
                canvasW = targetWidth
                val innerW = (canvasW - pad * 2).coerceAtLeast(64)
                val heroH = innerW * 0.68f
                rects.add(RectF(pad.toFloat(), pad.toFloat(), (pad + innerW).toFloat(), pad + heroH))
                val rest = bitmaps.size - 1
                if (rest > 0) {
                    val cols = min(rest, 3)
                    val rows = ceil(rest / cols.toFloat()).toInt()
                    val cellW = ((innerW - pad * (cols - 1)) / cols.toFloat()).coerceAtLeast(64f)
                    val cellH = cellW * 0.85f
                    val startY = pad + heroH + pad
                    for (i in 0 until rest) {
                        val r = i / cols
                        val c = i % cols
                        val left = pad + c * (cellW + pad)
                        val top = startY + r * (cellH + pad)
                        rects.add(RectF(left, top, left + cellW, top + cellH))
                    }
                    canvasH = (startY + rows * (cellH + pad) + footerHeight).roundToInt()
                } else {
                    canvasH = (pad + heroH + pad + footerHeight).roundToInt()
                }
            }
        }

        val out = Bitmap.createBitmap(canvasW, canvasH, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(out)
        canvas.drawColor(config.background.argb)

        val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        for (i in bitmaps.indices) {
            drawCenterCropped(canvas, bitmaps[i], rects[i], radius, paint)
        }

        if (footerHeight > 0) {
            val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = config.background.textArgb
                textSize = max(20f, footerHeight * 0.36f)
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                textAlign = Paint.Align.CENTER
            }
            val centerY = canvasH - footerHeight * 0.48f - (textPaint.ascent() + textPaint.descent()) * 0.5f
            canvas.drawText(config.footerText.trim(), canvasW * 0.5f, centerY, textPaint)
        }

        return out
    }

    private fun drawCenterCropped(
        canvas: Canvas,
        bmp: Bitmap,
        dst: RectF,
        cornerRadius: Float,
        paint: Paint
    ) {
        val dstAspect = dst.width() / dst.height().coerceAtLeast(1f)
        val srcAspect = bmp.width.toFloat() / bmp.height.coerceAtLeast(1).toFloat()
        val srcRect = if (srcAspect > dstAspect) {
            val cropW = (bmp.height * dstAspect).roundToInt().coerceIn(1, bmp.width)
            val left = (bmp.width - cropW) / 2
            Rect(left, 0, left + cropW, bmp.height)
        } else {
            val cropH = (bmp.width / dstAspect).roundToInt().coerceIn(1, bmp.height)
            val top = (bmp.height - cropH) / 2
            Rect(0, top, bmp.width, top + cropH)
        }

        canvas.save()
        if (cornerRadius > 0.5f) {
            val clipPath = Path().apply {
                addRoundRect(dst, cornerRadius, cornerRadius, Path.Direction.CW)
            }
            canvas.clipPath(clipPath)
        }
        canvas.drawBitmap(bmp, srcRect, dst, paint)
        canvas.restore()
    }
}
