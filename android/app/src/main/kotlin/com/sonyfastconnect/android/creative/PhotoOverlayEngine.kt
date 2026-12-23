package com.sonyfastconnect.android.creative

import android.content.Context
import android.content.res.AssetManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.max
import kotlin.math.min

/**
 * 26 pure, clean typography faces (23 bundled real TTF fonts + 3 clean system faces).
 * Pure lettering only — no gaudy ad/neon/3D effects.
 */
enum class PhotoTextFontStyle(
    val label: String,
    val assetPath: String? = null
) {
    // 13 distinct bundled Chinese / CJK pure typefaces (SIL OFL)
    ZCOOL_XIAOWEI("小薇宋体", "fonts/zcool_xiaowei.ttf"),
    ZEN_OLD_MINCHO("古风明朝", "fonts/zen_old_mincho.ttf"),
    KLEE_ONE("教科书楷", "fonts/klee_one.ttf"),
    MA_SHAN_ZHENG("马善政楷书", "fonts/ma_shan_zheng.ttf"),
    YUJI_SYUKU("佑字毛笔", "fonts/yuji_syuku.ttf"),
    ZHI_MANG_XING("志莽行书", "fonts/zhi_mang_xing.ttf"),
    LONG_CANG("龙藏手写", "fonts/long_cang.ttf"),
    LIU_JIAN_MAO_CAO("流江草书", "fonts/liu_jian_mao_cao.ttf"),
    ZEN_MARU_GOTHIC("日系圆体", "fonts/zen_maru_gothic.ttf"),
    ZCOOL_HUANGYOU("庆科黄油", "fonts/zcool_huangyou.ttf"),
    HACHI_MARU_POP("少女手写", "fonts/hachi_maru_pop.ttf"),
    ZCOOL_KUAILE("站酷快乐", "fonts/zcool_kuaile.ttf"),
    DOT_GOTHIC16("复古像素", "fonts/dot_gothic16.ttf"),

    // 3 clean system pure faces
    THIN_SANS("极细黑体", null),
    SANS_BOLD("现代黑体", null),
    CLASSIC_SERIF("经典宋体", null),

    // 10 distinct bundled English / editorial pure typefaces (SIL OFL)
    CORMORANT("杂志衬线", "fonts/cormorant_garamond.ttf"),
    PLAYFAIR("时尚衬线", "fonts/playfair_display.ttf"),
    CINZEL("电影大写", "fonts/cinzel.ttf"),
    BEBAS_NEUE("海报窄黑", "fonts/bebas_neue.ttf"),
    JOSEFIN_SANS("几何极简", "fonts/josefin_sans.ttf"),
    DANCING_SCRIPT("英文花体", "fonts/dancing_script.ttf"),
    GREAT_VIBES("法式花体", "fonts/great_vibes.ttf"),
    SACRAMENTO("纤细签名", "fonts/sacramento.ttf"),
    CAVEAT("随性手写", "fonts/caveat.ttf"),
    SPACE_MONO("打字机", "fonts/space_mono.ttf");

    fun letterSpacing(): Float = when (this) {
        THIN_SANS -> 0.16f
        CINZEL, JOSEFIN_SANS -> 0.12f
        BEBAS_NEUE, SPACE_MONO -> 0.06f
        ZCOOL_XIAOWEI, ZEN_OLD_MINCHO, CLASSIC_SERIF, CORMORANT, PLAYFAIR -> 0.04f
        else -> 0.02f
    }

    fun fallbackTypeface(): Typeface = when (this) {
        THIN_SANS, JOSEFIN_SANS -> Typeface.create("sans-serif-thin", Typeface.NORMAL)
        SANS_BOLD, BEBAS_NEUE -> Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        CLASSIC_SERIF, ZCOOL_XIAOWEI, ZEN_OLD_MINCHO, CORMORANT, PLAYFAIR, CINZEL -> Typeface.create(Typeface.SERIF, Typeface.NORMAL)
        SPACE_MONO, DOT_GOTHIC16 -> Typeface.create(Typeface.MONOSPACE, Typeface.NORMAL)
        DANCING_SCRIPT, GREAT_VIBES, SACRAMENTO, CAVEAT, LONG_CANG, ZHI_MANG_XING, LIU_JIAN_MAO_CAO, KLEE_ONE, HACHI_MARU_POP -> Typeface.create("cursive", Typeface.NORMAL)
        else -> Typeface.create(Typeface.SANS_SERIF, Typeface.NORMAL)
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
    val fontStyle: PhotoTextFontStyle = PhotoTextFontStyle.ZCOOL_XIAOWEI,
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

    @Volatile
    private var appAssets: AssetManager? = null
    private val typefaceCache = ConcurrentHashMap<PhotoTextFontStyle, Typeface>()

    /** Call once with Application context so bundled TTF fonts under assets/fonts/ load cleanly. */
    fun init(context: Context) {
        appAssets = context.applicationContext.assets
    }

    private fun resolveTypeface(style: PhotoTextFontStyle): Typeface {
        return typefaceCache.getOrPut(style) {
            val path = style.assetPath
            val assets = appAssets
            if (path != null && assets != null) {
                runCatching { Typeface.createFromAsset(assets, path) }
                    .getOrElse { style.fallbackTypeface() }
            } else {
                style.fallbackTypeface()
            }
        }
    }

    /** Draws all pure text & emoji overlays onto [canvas] in exact normalized coordinates (preview == HD export). */
    fun drawOverlays(canvas: Canvas, width: Int, height: Int, overlays: List<PhotoOverlayItem>) {
        if (overlays.isEmpty()) return
        val shortSide = max(min(width, height), 1).toFloat()

        for (item in overlays) {
            if (item.content.isBlank()) continue
            val baseRatio = if (item.isEmoji) 0.13f else 0.068f
            val fontSize = (shortSide * baseRatio * item.scale).coerceIn(14f, shortSide * 0.45f)
            val alpha = (item.opacity.coerceIn(0.2f, 1f) * 255f).toInt()
            val style = item.fontStyle

            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                textSize = fontSize
                typeface = if (item.isEmoji) Typeface.DEFAULT else resolveTypeface(style)
                letterSpacing = if (item.isEmoji) 0f else style.letterSpacing()
                color = item.swatch.argb
                this.alpha = alpha
                textAlign = Paint.Align.CENTER
                // Pure typography: only a very subtle soft legibility shadow when there is no background pill
                if (!item.isEmoji && !item.hasBackground) {
                    setShadowLayer(
                        fontSize * 0.06f,
                        0f,
                        fontSize * 0.025f,
                        Color.argb((alpha * 0.35f).toInt(), 0, 0, 0)
                    )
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

            if (!item.isEmoji && item.hasBackground) {
                val padX = fontSize * 0.42f
                val padY = fontSize * 0.24f
                val bgRect = RectF(
                    -maxLineW / 2f - padX,
                    -totalHeight / 2f - padY,
                    maxLineW / 2f + padX,
                    totalHeight / 2f + padY
                )
                val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    color = if (item.swatch == PhotoTextSwatch.BLACK) Color.argb((alpha * 0.85f).toInt(), 255, 255, 255)
                    else Color.argb((alpha * 0.62f).toInt(), 12, 12, 16)
                }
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
