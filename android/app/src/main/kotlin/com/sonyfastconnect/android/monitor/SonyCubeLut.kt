package com.sonyfastconnect.android.monitor

import android.graphics.Bitmap

enum class BuiltInFilmLook(val label: String) {
    NONE("原片"),
    FL("FL 胶片"),
    FL2("FL2 暖胶片"),
    FL3("FL3 清透"),
    PORTRA_400("Portra 400"),
    CINESTILL_800T("CineStill 800T"),
    FUJI_PROVIA("Fuji Provia"),
    KODAK_GOLD("Kodak Gold"),
    TRI_X_400("Tri-X 400"),
    CLASSIC_CHROME("Classic Chrome"),
    AGFA_ULTRA_100("Agfa Ultra 100"),
    POLAROID_669("Polaroid 669"),
    FUJI_ACROS("Fuji Acros"),
    POLAROID_PX680("Polaroid PX680+")
}

/**
 * 3D `.cube` LUT & built-in Sony FL / FL2 / FL3 look engine for real-time Android USB LiveView monitoring.
 * Enables FL / FL2 / FL3 and custom A7M5-derived `.cube` LUT preview on α6400.
 */
class CubeLut3D(
    val name: String,
    val dimension: Int,
    private val rgbTable: FloatArray // size = dimension^3 * 3, R-fastest, G-middle, B-slowest
) {
    /** Applies this 3D LUT in-place onto an ARGB_8888 [pixels] array (zero extra allocation). */
    fun applyInPlace(pixels: IntArray) {
        val dim = dimension
        val dim2 = dim * dim
        val maxIdx = dim - 1
        val scale = maxIdx / 255f
        val table = rgbTable

        for (i in pixels.indices) {
            val px = pixels[i]
            val rF = ((px ushr 16) and 0xFF) * scale
            val gF = ((px ushr 8) and 0xFF) * scale
            val bF = (px and 0xFF) * scale

            val r0 = rF.toInt().coerceIn(0, maxIdx)
            val g0 = gF.toInt().coerceIn(0, maxIdx)
            val b0 = bF.toInt().coerceIn(0, maxIdx)
            val r1 = (r0 + 1).coerceAtMost(maxIdx)
            val g1 = (g0 + 1).coerceAtMost(maxIdx)
            val b1 = (b0 + 1).coerceAtMost(maxIdx)

            val fr = rF - r0
            val fg = gF - g0
            val fb = bF - b0

            val c000 = (b0 * dim2 + g0 * dim + r0) * 3
            val c100 = (b0 * dim2 + g0 * dim + r1) * 3
            val c010 = (b0 * dim2 + g1 * dim + r0) * 3
            val c110 = (b0 * dim2 + g1 * dim + r1) * 3
            val c001 = (b1 * dim2 + g0 * dim + r0) * 3
            val c101 = (b1 * dim2 + g0 * dim + r1) * 3
            val c011 = (b1 * dim2 + g1 * dim + r0) * 3
            val c111 = (b1 * dim2 + g1 * dim + r1) * 3

            val outR = trilinear(table, c000, c100, c010, c110, c001, c101, c011, c111, 0, fr, fg, fb)
            val outG = trilinear(table, c000, c100, c010, c110, c001, c101, c011, c111, 1, fr, fg, fb)
            val outB = trilinear(table, c000, c100, c010, c110, c001, c101, c011, c111, 2, fr, fg, fb)

            val rByte = (outR * 255f + 0.5f).toInt().coerceIn(0, 255)
            val gByte = (outG * 255f + 0.5f).toInt().coerceIn(0, 255)
            val bByte = (outB * 255f + 0.5f).toInt().coerceIn(0, 255)
            pixels[i] = (0xFF shl 24) or (rByte shl 16) or (gByte shl 8) or bByte
        }
    }

    /** Applies this 3D LUT with trilinear interpolation to [src], returning a graded ARGB_8888 Bitmap. */
    fun applyToBitmap(src: Bitmap): Bitmap {
        val w = src.width
        val h = src.height
        val pixels = IntArray(w * h)
        src.getPixels(pixels, 0, w, 0, 0, w, h)
        applyInPlace(pixels)
        val out = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        out.setPixels(pixels, 0, w, 0, 0, w, h)
        return out
    }

    private fun trilinear(
        t: FloatArray,
        c000: Int, c100: Int, c010: Int, c110: Int,
        c001: Int, c101: Int, c011: Int, c111: Int,
        ch: Int,
        fr: Float, fg: Float, fb: Float
    ): Float {
        val x00 = t[c000 + ch] + (t[c100 + ch] - t[c000 + ch]) * fr
        val x10 = t[c010 + ch] + (t[c110 + ch] - t[c010 + ch]) * fr
        val x01 = t[c001 + ch] + (t[c101 + ch] - t[c001 + ch]) * fr
        val x11 = t[c011 + ch] + (t[c111 + ch] - t[c011 + ch]) * fr
        val y0 = x00 + (x10 - x00) * fg
        val y1 = x01 + (x11 - x01) * fg
        return y0 + (y1 - y0) * fb
    }

    companion object {
        fun parse(name: String, text: String): CubeLut3D {
            var dim = 0
            val values = ArrayList<Float>(33 * 33 * 33 * 3)
            for (rawLine in text.lineSequence()) {
                val line = rawLine.trim()
                if (line.isEmpty() || line.startsWith("#")) continue
                if (line.startsWith("LUT_3D_SIZE", ignoreCase = true)) {
                    dim = line.split(Regex("\\s+")).getOrNull(1)?.toIntOrNull() ?: 0
                    continue
                }
                if (line.startsWith("TITLE") || line.startsWith("DOMAIN_") || line.startsWith("LUT_1D_SIZE")) {
                    continue
                }
                val parts = line.split(Regex("\\s+"))
                if (parts.size >= 3) {
                    val r = parts[0].toFloatOrNull()
                    val g = parts[1].toFloatOrNull()
                    val b = parts[2].toFloatOrNull()
                    if (r != null && g != null && b != null) {
                        values.add(r.coerceIn(0f, 1f))
                        values.add(g.coerceIn(0f, 1f))
                        values.add(b.coerceIn(0f, 1f))
                    }
                }
            }
            require(dim in 2..65 && values.size >= dim * dim * dim * 3) {
                "无效的 .cube 3D LUT 文件（dimension=$dim, entries=${values.size / 3}）"
            }
            val arr = FloatArray(dim * dim * dim * 3) { values[it] }
            return CubeLut3D(name = name, dimension = dim, rgbTable = arr)
        }

        fun builtIn(look: BuiltInFilmLook, dim: Int = 17): CubeLut3D? {
            if (look == BuiltInFilmLook.NONE) return null
            val a6400Preset = when (look) {
                BuiltInFilmLook.PORTRA_400 -> 0
                BuiltInFilmLook.CINESTILL_800T -> 1
                BuiltInFilmLook.FUJI_PROVIA -> 2
                BuiltInFilmLook.KODAK_GOLD -> 3
                BuiltInFilmLook.TRI_X_400 -> 4
                BuiltInFilmLook.CLASSIC_CHROME -> 5
                BuiltInFilmLook.AGFA_ULTRA_100 -> 6
                BuiltInFilmLook.POLAROID_669 -> 7
                BuiltInFilmLook.FUJI_ACROS -> 8
                BuiltInFilmLook.POLAROID_PX680 -> 9
                else -> -1
            }
            if (a6400Preset >= 0) {
                return A6400FilmPresets.bakeCubeLut(look.label, a6400Preset, dim)
            }

            val table = FloatArray(dim * dim * dim * 3)
            val denom = (dim - 1).toFloat()
            var idx = 0
            for (bIdx in 0 until dim) {
                val b0 = bIdx / denom
                for (gIdx in 0 until dim) {
                    val g0 = gIdx / denom
                    for (rIdx in 0 until dim) {
                        val r0 = rIdx / denom
                        val luma = 0.2126f * r0 + 0.7152f * g0 + 0.0722f * b0
                        var rr: Float
                        var gg: Float
                        var bb: Float
                        when (look) {
                            BuiltInFilmLook.FL -> {
                                rr = luma + (r0 - luma) * 0.90f
                                gg = luma + (g0 - luma) * 0.90f
                                bb = luma + (b0 - luma) * 0.92f
                                rr = ((rr - 0.5f) * 1.12f + 0.5f + 0.025f * luma - 0.015f * (1f - luma)) * 0.94f + 0.03f
                                gg = ((gg - 0.5f) * 1.11f + 0.5f + 0.008f * luma) * 0.94f + 0.03f
                                bb = ((bb - 0.5f) * 1.10f + 0.5f - 0.018f * luma + 0.028f * (1f - luma)) * 0.95f + 0.03f
                            }
                            BuiltInFilmLook.FL2 -> {
                                rr = luma + (r0 - luma) * 0.84f
                                gg = luma + (g0 - luma) * 0.85f
                                bb = luma + (b0 - luma) * 0.82f
                                rr = ((rr - 0.5f) * 1.02f + 0.52f + 0.045f * luma) * 0.91f + 0.045f
                                gg = ((gg - 0.5f) * 1.01f + 0.51f + 0.018f * luma) * 0.91f + 0.042f
                                bb = ((bb - 0.5f) * 0.98f + 0.49f - 0.045f * luma + 0.020f * (1f - luma)) * 0.90f + 0.040f
                            }
                            BuiltInFilmLook.FL3 -> {
                                rr = luma + (r0 - luma) * 0.94f
                                gg = luma + (g0 - luma) * 0.96f
                                bb = luma + (b0 - luma) * 0.98f
                                rr = ((rr - 0.5f) * 1.14f + 0.52f - 0.022f * (1f - luma)) * 0.96f + 0.02f
                                gg = ((gg - 0.5f) * 1.14f + 0.53f + 0.012f * luma) * 0.96f + 0.02f
                                bb = ((bb - 0.5f) * 1.12f + 0.54f + 0.035f * luma + 0.015f * (1f - luma)) * 0.96f + 0.02f
                            }
                            else -> {
                                rr = r0; gg = g0; bb = b0
                            }
                        }
                        table[idx] = rr.coerceIn(0f, 1f)
                        table[idx + 1] = gg.coerceIn(0f, 1f)
                        table[idx + 2] = bb.coerceIn(0f, 1f)
                        idx += 3
                    }
                }
            }
            return CubeLut3D(name = look.label, dimension = dim, rgbTable = table)
        }
    }
}

/**
 * 10 film presets ported from PCIEARIA/A6400-Extra-Menu (`camera/author_film.c` & `camera/author_curves.h`,
 * PolyForm Noncommercial 1.0.0 — for personal noncommercial use only).
 */
private object A6400FilmPresets {
    private val filmCurveToe = intArrayOf(
        8,8,8,9,9,9,10,10,11,11,12,12,13,13,14,14,
        15,15,16,16,17,18,18,19,19,20,21,21,22,23,23,24,
        25,26,26,27,28,29,30,30,31,32,33,34,34,35,36,37,
        38,39,40,41,42,42,43,44,45,46,47,48,49,50,51,52,
        53,54,55,56,57,58,59,61,62,63,64,65,66,67,68,69,
        70,71,73,74,75,76,77,78,79,81,82,83,84,85,86,88,
        89,90,91,92,94,95,96,97,98,100,101,102,103,105,106,107,
        108,109,111,112,113,114,116,117,118,119,121,122,123,124,126,127,
        128,129,131,132,133,134,136,137,138,139,141,142,143,144,146,147,
        148,149,150,152,153,154,155,157,158,159,160,161,163,164,165,166,
        167,169,170,171,172,173,174,176,177,178,179,180,181,182,184,185,
        186,187,188,189,190,191,192,193,194,196,197,198,199,200,201,202,
        203,204,205,206,207,208,209,210,211,212,213,213,214,215,216,217,
        218,219,220,221,221,222,223,224,225,225,226,227,228,229,229,230,
        231,232,232,233,234,234,235,236,236,237,237,238,239,239,240,240,
        241,241,242,242,243,243,244,244,245,245,246,246,246,247,247,247
    )

    private val filmCurveShoulder = intArrayOf(
        6,6,6,6,7,7,7,7,7,8,8,8,8,8,9,9,
        9,10,10,10,10,11,11,11,12,12,12,13,13,13,14,14,
        14,15,15,16,16,17,17,18,18,19,19,20,20,21,21,22,
        22,23,24,24,25,26,26,27,28,28,29,30,31,32,32,33,
        34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,
        51,52,53,54,56,57,58,59,61,62,64,65,66,68,69,71,
        72,74,75,77,79,80,82,83,85,87,88,90,92,94,95,97,
        99,101,103,104,106,108,110,112,113,115,117,119,121,123,125,127,
        128,130,132,134,136,138,140,142,143,145,147,149,151,152,154,156,
        158,160,161,163,165,167,168,170,172,173,175,176,178,180,181,183,
        184,186,187,189,190,191,193,194,196,197,198,199,201,202,203,204,
        206,207,208,209,210,211,212,213,214,215,216,217,218,219,220,221,
        222,223,223,224,225,226,227,227,228,229,229,230,231,231,232,233,
        233,234,234,235,235,236,236,237,237,238,238,239,239,240,240,241,
        241,241,242,242,242,243,243,243,244,244,244,245,245,245,245,246,
        246,246,247,247,247,247,247,248,248,248,248,248,249,249,249,249
    )

    private val cubeCurves = arrayOf(
        // 0 -> preset 5: classic_chrome
        arrayOf(
            intArrayOf(3, 6, 19, 36, 57, 74, 96, 118, 138, 157, 174, 188, 201, 213, 224, 231, 246),
            intArrayOf(5, 5, 15, 35, 52, 73, 93, 114, 134, 152, 169, 182, 195, 206, 217, 227, 239),
            intArrayOf(0, 10, 26, 43, 58, 76, 93, 114, 133, 152, 169, 184, 199, 212, 223, 232, 244)
        ),
        // 1 -> preset 6: agfa_ultra_100
        arrayOf(
            intArrayOf(5, 15, 21, 32, 48, 70, 92, 112, 131, 149, 166, 182, 197, 213, 228, 241, 253),
            intArrayOf(1, 6, 11, 19, 36, 57, 80, 106, 129, 152, 172, 189, 205, 219, 233, 244, 252),
            intArrayOf(12, 21, 27, 37, 53, 70, 89, 109, 129, 148, 165, 180, 193, 206, 220, 238, 254)
        ),
        // 2 -> preset 7: polaroid_669
        arrayOf(
            intArrayOf(10, 23, 29, 41, 57, 77, 98, 115, 132, 150, 165, 180, 194, 208, 220, 232, 232),
            intArrayOf(36, 42, 45, 50, 60, 74, 91, 109, 125, 143, 161, 180, 197, 211, 226, 235, 247),
            intArrayOf(92, 92, 92, 92, 92, 92, 92, 105, 123, 144, 165, 185, 201, 215, 225, 231, 237)
        ),
        // 3 -> preset 9: polaroid_px680
        arrayOf(
            intArrayOf(58, 58, 58, 58, 58, 60, 83, 109, 133, 159, 178, 192, 203, 213, 221, 227, 234),
            intArrayOf(55, 55, 56, 58, 59, 64, 77, 104, 132, 155, 171, 184, 195, 204, 211, 216, 223),
            intArrayOf(57, 57, 57, 57, 59, 74, 94, 117, 135, 148, 160, 168, 174, 187, 195, 200, 204)
        )
    )

    private val cubeMatrix = arrayOf(
        intArrayOf(247, -27, 66, 46, 153, 78, 38, 17, 229, 19, 3205, 870),
        intArrayOf(218, 121, -72, -61, 311, -33, -6, 49, 225, -3929, 697, -5668),
        intArrayOf(233, 13, 29, 16, 162, 93, 6, -14, 234, -3579, 3262, 6106),
        intArrayOf(165, 18, 70, 52, 114, 57, 26, 24, 110, 9582, 12128, 9929)
    )

    private val acrosCurve = intArrayOf(
        4, 12, 31, 55, 79, 101, 122, 141, 158, 173, 187, 200, 213, 225, 236, 247, 252
    )

    private fun clamp255(v: Int): Int = if (v < 0) 0 else if (v > 255) 255 else v

    private fun interp17(k: IntArray, i: Int): Int {
        val idx = (i * 16) / 255
        if (idx >= 16) return k[16]
        val rem = (i * 16) % 255
        return (k[idx] * (255 - rem) + k[idx + 1] * rem + 127) / 255
    }

    private fun colorSlot(preset: Int): Int = when (preset) {
        5 -> 0
        6 -> 1
        7 -> 2
        9 -> 3
        else -> -1
    }

    fun bakeCubeLut(name: String, preset: Int, dim: Int): CubeLut3D {
        val red = IntArray(256)
        val green = IntArray(256)
        val blue = IntArray(256)
        val slot = colorSlot(preset)

        for (i in 0..255) {
            when {
                slot >= 0 -> {
                    red[i] = interp17(cubeCurves[slot][0], i)
                    green[i] = interp17(cubeCurves[slot][1], i)
                    blue[i] = interp17(cubeCurves[slot][2], i)
                }
                preset == 8 -> {
                    val v = interp17(acrosCurve, i)
                    red[i] = v; green[i] = v; blue[i] = v
                }
                preset == 0 -> {
                    red[i] = filmCurveToe[clamp255(((i * 276) shr 8) + 6)]
                    green[i] = filmCurveToe[clamp255(((i * 261) shr 8) + 2)]
                    blue[i] = filmCurveToe[clamp255(((i * 241) shr 8) + 4)]
                }
                preset == 1 -> {
                    red[i] = filmCurveToe[clamp255((i * 243) shr 8)]
                    green[i] = filmCurveToe[clamp255((i * 251) shr 8)]
                    blue[i] = filmCurveToe[clamp255(((i * 286) shr 8) + 5)]
                }
                preset == 2 -> {
                    val s = filmCurveShoulder[i]
                    red[i] = clamp255((s * 246) shr 8)
                    green[i] = clamp255((s * 271) shr 8)
                    blue[i] = clamp255((s * 276) shr 8)
                }
                preset == 3 -> {
                    red[i] = filmCurveToe[clamp255(((i * 294) shr 8) + 8)]
                    green[i] = filmCurveToe[clamp255(((i * 266) shr 8) + 4)]
                    blue[i] = filmCurveToe[clamp255((i * 225) shr 8)]
                }
                else -> {
                    val s = filmCurveShoulder[i]
                    red[i] = s; green[i] = s; blue[i] = s
                }
            }
        }

        val table = FloatArray(dim * dim * dim * 3)
        val maxIdx = dim - 1
        var outIdx = 0
        for (bIdx in 0 until dim) {
            val b0 = (bIdx * 255 + maxIdx / 2) / maxIdx
            for (gIdx in 0 until dim) {
                val g0 = (gIdx * 255 + maxIdx / 2) / maxIdx
                for (rIdx in 0 until dim) {
                    val r0 = (rIdx * 255 + maxIdx / 2) / maxIdx
                    var rOut: Int
                    var gOut: Int
                    var bOut: Int
                    when {
                        preset == 4 -> {
                            val lum = (77 * r0 + 150 * g0 + 29 * b0) shr 8
                            val c = red[lum]
                            rOut = c; gOut = c; bOut = c
                        }
                        preset == 8 -> {
                            val alum = clamp255((79 * r0 + 97 * g0 + 80 * b0) shr 8)
                            val c = red[alum]
                            rOut = c; gOut = c; bOut = c
                        }
                        slot >= 0 -> {
                            val m = cubeMatrix[slot]
                            val zr = clamp255((m[0] * r0 + m[1] * g0 + m[2] * b0 + m[9] + 128) shr 8)
                            val zg = clamp255((m[3] * r0 + m[4] * g0 + m[5] * b0 + m[10] + 128) shr 8)
                            val zb = clamp255((m[6] * r0 + m[7] * g0 + m[8] * b0 + m[11] + 128) shr 8)
                            rOut = red[zr]; gOut = green[zg]; bOut = blue[zb]
                        }
                        preset == 2 -> {
                            val r = red[r0]; val g = green[g0]; val b = blue[b0]
                            val l2 = (77 * r + 150 * g + 29 * b) shr 8
                            rOut = clamp255(l2 + (((r - l2) * 307) shr 8))
                            gOut = clamp255(l2 + (((g - l2) * 307) shr 8))
                            bOut = clamp255(l2 + (((b - l2) * 307) shr 8))
                        }
                        preset == 1 -> {
                            val lum = (77 * r0 + 150 * g0 + 29 * b0) shr 8
                            var r = red[r0]
                            if (lum > 195) r = clamp255(r + (((lum - 195) * 160) shr 8))
                            rOut = r; gOut = green[g0]; bOut = blue[b0]
                        }
                        else -> {
                            rOut = red[r0]; gOut = green[g0]; bOut = blue[b0]
                        }
                    }
                    table[outIdx] = rOut / 255f
                    table[outIdx + 1] = gOut / 255f
                    table[outIdx + 2] = bOut / 255f
                    outIdx += 3
                }
            }
        }
        return CubeLut3D(name = name, dimension = dim, rgbTable = table)
    }
}
