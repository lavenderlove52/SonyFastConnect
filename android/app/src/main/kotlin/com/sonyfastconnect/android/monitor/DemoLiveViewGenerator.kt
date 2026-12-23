package com.sonyfastconnect.android.monitor

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Shader
import android.graphics.Typeface
import com.sonyfastconnect.protocol.SonyDeviceProperty
import com.sonyfastconnect.protocol.SonyPropertyCode
import kotlin.math.cos
import kotlin.math.sin

/**
 * Generates an offline animated 960x640 camera test feed so users can try
 * all pro-monitor tools (13 film LUTs, custom .cube, focus peaking, zebra,
 * histogram, zoom/pan, presets, REC timer) without plugging in a Sony camera.
 */
class DemoLiveViewGenerator {
    private val width = 960
    private val height = 640
    // 3-slot ring buffer prevents RenderThread from reading a bitmap while Canvas is redrawing it (zero flicker).
    private val buffers = Array(3) { Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888) }
    private val canvases = Array(3) { Canvas(buffers[it]) }
    private var slotIdx = 0

    private val skyPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val roadPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val shapePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val linePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 2.5f
    }
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        textSize = 24f
        typeface = Typeface.MONOSPACE
        setShadowLayer(4f, 0f, 2f, Color.argb(180, 0, 0, 0))
    }

    private val colorPatchSwatches = intArrayOf(
        Color.rgb(218, 82, 74),   // Red / Skin warm
        Color.rgb(235, 165, 86),  // Amber / Sunset
        Color.rgb(242, 214, 98),  // Yellow
        Color.rgb(98, 178, 114),  // Foliage green
        Color.rgb(74, 168, 198),  // Sky cyan
        Color.rgb(78, 112, 196),  // Cobalt blue
        Color.rgb(164, 102, 186), // Magenta
        Color.rgb(236, 200, 172)  // Portrait skin tone
    )

    fun renderFrame(tick: Long, evBiasRaw: Long = 0L): Bitmap {
        val idx = slotIdx
        slotIdx = (slotIdx + 1) % buffers.size
        val buffer = buffers[idx]
        val canvas = canvases[idx]

        val t = tick * 0.045f
        val evFactor = (1f + (evBiasRaw.toFloat() / 3000f) * 0.45f).coerceIn(0.45f, 1.55f)

        // 1. Sunset-to-sky gradient with bright highlight area (triggers Zebra when EV >= 0)
        val topSky = scaleColor(Color.rgb(34, 68, 128), evFactor)
        val midSky = scaleColor(Color.rgb(120, 158, 204), evFactor)
        val horizon = scaleColor(Color.rgb(248, 210, 156), evFactor)
        skyPaint.shader = LinearGradient(
            0f, 0f, 0f, height * 0.56f,
            intArrayOf(topSky, midSky, horizon),
            floatArrayOf(0f, 0.6f, 1f),
            Shader.TileMode.CLAMP
        )
        canvas.drawRect(0f, 0f, width.toFloat(), height * 0.56f, skyPaint)

        // Bright sun disc (luma > 245 so Zebra stripes visibly appear on it!)
        val sunX = width * 0.72f + sin(t * 0.3f) * 28f
        val sunY = height * 0.22f + cos(t * 0.25f) * 10f
        shapePaint.color = scaleColor(Color.rgb(255, 252, 240), evFactor)
        canvas.drawCircle(sunX, sunY, 54f, shapePaint)
        shapePaint.color = Color.argb(90, 255, 244, 210)
        canvas.drawCircle(sunX, sunY, 86f, shapePaint)

        // Drifting soft clouds
        shapePaint.color = Color.argb(170, 250, 246, 242)
        val cloudOffset = ((tick * 1.6f) % (width + 260f)) - 130f
        canvas.drawOval(cloudOffset, 82f, cloudOffset + 190f, 128f, shapePaint)
        canvas.drawOval(cloudOffset + 55f, 62f, cloudOffset + 210f, 118f, shapePaint)

        // 2. Layered mountains (sharp edges for Focus Peaking test)
        drawMountain(canvas, baseY = height * 0.56f, peakOffset = 0f, color = scaleColor(Color.rgb(54, 72, 98), evFactor))
        drawMountain(canvas, baseY = height * 0.59f, peakOffset = 180f, color = scaleColor(Color.rgb(34, 48, 66), evFactor))

        // 3. Scenic highway foreground (simulating car POV road!)
        roadPaint.shader = LinearGradient(
            0f, height * 0.56f, 0f, height.toFloat(),
            scaleColor(Color.rgb(58, 62, 68), evFactor),
            scaleColor(Color.rgb(26, 28, 32), evFactor),
            Shader.TileMode.CLAMP
        )
        canvas.drawRect(0f, height * 0.56f, width.toFloat(), height.toFloat(), roadPaint)

        // Perspective road edges & moving dashed center line
        linePaint.color = scaleColor(Color.rgb(235, 235, 235), evFactor)
        linePaint.strokeWidth = 3f
        val vpX = width * 0.5f + sin(t * 0.4f) * 18f
        val vpY = height * 0.56f
        canvas.drawLine(vpX, vpY, width * 0.08f, height.toFloat(), linePaint)
        canvas.drawLine(vpX, vpY, width * 0.92f, height.toFloat(), linePaint)

        linePaint.color = scaleColor(Color.rgb(255, 209, 102), evFactor)
        linePaint.strokeWidth = 4f
        val dashPhase = (tick % 20) / 20f
        for (i in 0 until 5) {
            val p0 = ((i + dashPhase) / 5f)
            val p1 = ((i + dashPhase + 0.45f) / 5f).coerceAtMost(1f)
            val y0 = vpY + (height - vpY) * (p0 * p0)
            val y1 = vpY + (height - vpY) * (p1 * p1)
            canvas.drawLine(vpX, y0, vpX, y1, linePaint)
        }

        // 4. High-contrast focus resolution chart (top-left) for verifying Focus Peaking
        linePaint.color = Color.WHITE
        linePaint.strokeWidth = 2f
        val chartX = 36f
        val chartY = 34f
        for (i in 0..5) {
            canvas.drawLine(chartX + i * 10f, chartY, chartX + i * 10f, chartY + 46f, linePaint)
        }
        canvas.drawCircle(chartX + 92f, chartY + 23f, 18f, linePaint)

        // 5. Color checker strip (bottom-center) for comparing FL / Film 3D LUTs
        val swW = 54f
        val swH = 30f
        val totalW = colorPatchSwatches.size * (swW + 6f)
        val startX = (width - totalW) / 2f
        val patchY = height - 66f
        for (i in colorPatchSwatches.indices) {
            shapePaint.color = scaleColor(colorPatchSwatches[i], evFactor)
            val x = startX + i * (swW + 6f)
            canvas.drawRoundRect(x, patchY, x + swW, patchY + swH, 6f, 6f, shapePaint)
        }

        // 6. Subtle DEMO telemetry watermark
        val sec = (tick / 20) % 60
        val min = (tick / 1200) % 60
        canvas.drawText(String.format("DEMO α6400 • 18-135 OSS • TC 00:%02d:%02d", min, sec), 36f, height - 18f, textPaint)

        return buffer
    }

    private fun drawMountain(canvas: Canvas, baseY: Float, peakOffset: Float, color: Int) {
        val path = Path().apply {
            moveTo(0f, baseY)
            lineTo(140f + peakOffset * 0.2f, baseY - 125f)
            lineTo(310f + peakOffset * 0.1f, baseY - 58f)
            lineTo(480f, baseY - 155f)
            lineTo(660f - peakOffset * 0.15f, baseY - 72f)
            lineTo(830f, baseY - 138f)
            lineTo(width.toFloat(), baseY - 45f)
            lineTo(width.toFloat(), baseY)
            close()
        }
        shapePaint.color = color
        canvas.drawPath(path, shapePaint)
    }

    private fun scaleColor(color: Int, factor: Float): Int {
        val r = (Color.red(color) * factor).toInt().coerceIn(0, 255)
        val g = (Color.green(color) * factor).toInt().coerceIn(0, 255)
        val b = (Color.blue(color) * factor).toInt().coerceIn(0, 255)
        return Color.rgb(r, g, b)
    }

    companion object {
        /** Realistic α6400 mock property table so dials, presets, and MF lock work offline. */
        fun createMockProperties(): Map<Int, SonyDeviceProperty> {
            fun prop(code: Int, current: Long, settable: List<Long>) = SonyDeviceProperty(
                code = code,
                dataType = 0x0006,
                writable = true,
                enabled = 1,
                currentInt = current,
                settableValues = settable
            )

            return linkedMapOf(
                SonyPropertyCode.SHUTTER_SPEED to prop(
                    SonyPropertyCode.SHUTTER_SPEED,
                    (1L shl 16) or 125L,
                    listOf(
                        (1L shl 16) or 30L,
                        (1L shl 16) or 60L,
                        (1L shl 16) or 125L,
                        (1L shl 16) or 250L,
                        (1L shl 16) or 500L,
                        (1L shl 16) or 1000L
                    )
                ),
                SonyPropertyCode.F_NUMBER to prop(
                    SonyPropertyCode.F_NUMBER,
                    560L,
                    listOf(140L, 200L, 280L, 350L, 400L, 560L, 800L, 1100L)
                ),
                SonyPropertyCode.ISO to prop(
                    SonyPropertyCode.ISO,
                    0x00FFFFFFL,
                    listOf(0x00FFFFFFL, 100L, 125L, 200L, 400L, 800L, 1600L, 3200L, 6400L)
                ),
                SonyPropertyCode.EXPOSURE_BIAS to prop(
                    SonyPropertyCode.EXPOSURE_BIAS,
                    -700L,
                    listOf(-2000L, -1300L, -1000L, -700L, -300L, 0L, 300L, 700L, 1000L)
                ),
                SonyPropertyCode.WHITE_BALANCE to prop(
                    SonyPropertyCode.WHITE_BALANCE,
                    0x0004L,
                    listOf(0x0002L, 0x0004L, 0x0011L, 0x0010L, 0x0006L, 0x8012L)
                ),
                SonyPropertyCode.FOCUS_MODE to prop(
                    SonyPropertyCode.FOCUS_MODE,
                    0x0002L,
                    listOf(0x0001L, 0x0002L, 0x8004L, 0x8005L)
                ),
                SonyPropertyCode.FOCUS_AREA to prop(
                    SonyPropertyCode.FOCUS_AREA,
                    0x0102L,
                    listOf(0x0101L, 0x0102L, 0x0103L, 0x0104L, 0x0002L, 0x0001L, 0x0003L, 0x0204L, 0x0205L, 0x0206L)
                ),
                SonyPropertyCode.DRIVE_MODE to prop(
                    SonyPropertyCode.DRIVE_MODE,
                    0x0001L,
                    listOf(0x0001L, 0x0002L, 0x8015L, 0x8012L)
                ),
                SonyPropertyCode.PICTURE_PROFILE to prop(
                    SonyPropertyCode.PICTURE_PROFILE,
                    10L,
                    listOf(0L, 1L, 2L, 7L, 8L, 10L)
                ),
                SonyPropertyCode.RECORDING_STATE to prop(
                    SonyPropertyCode.RECORDING_STATE,
                    0L,
                    listOf(0L, 1L)
                )
            )
        }
    }
}
