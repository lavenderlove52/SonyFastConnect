package com.sonyfastconnect.protocol

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.roundToInt

object SonyPropertyCode {
    const val F_NUMBER = 0x5007
    const val SHUTTER_SPEED = 0xD20D
    const val ISO = 0xD21E
    const val EXPOSURE_BIAS = 0x5010
    const val WHITE_BALANCE = 0x5005
    const val FOCUS_MODE = 0x500A
    const val DRIVE_MODE = 0x5013
    const val FOCUS_AREA = 0xD22C
    const val CREATIVE_LOOK = 0xD0FA
    const val LEGACY_CREATIVE_STYLE = 0xD21B
    const val PICTURE_PROFILE = 0xD24A
    const val BATTERY_LEVEL = 0xD218
    const val RECORDING_STATE = 0xD21D
    const val FOCUS_INDICATION = 0xD213
}

data class SonyDeviceProperty(
    val code: Int,
    val dataType: Int,
    val writable: Boolean,
    val enabled: Int,
    val currentInt: Long,
    val settableValues: List<Long>,
    val formFlag: Int = 0
) {
    val supportsStepControl: Boolean
        get() = code == SonyPropertyCode.F_NUMBER ||
            code == SonyPropertyCode.SHUTTER_SPEED ||
            code == SonyPropertyCode.ISO ||
            code == SonyPropertyCode.EXPOSURE_BIAS

    val isInteractive: Boolean
        get() = (enabled == 1 || (supportsStepControl && enabled != 0)) &&
            ((writable && settableValues.isNotEmpty()) || supportsStepControl)

    fun formattedCurrentValue(): String = format(code, currentInt)

    fun diagnosticLine(): String {
        val hex = code.toString(16).uppercase().padStart(4, '0')
        val typeHex = dataType.toString(16).uppercase().padStart(4, '0')
        return "0x$hex=${formattedCurrentValue()} (raw=$currentInt, t=0x$typeHex, w=$writable, en=$enabled, form=$formFlag, vals=${settableValues.size})"
    }

    companion object {
        fun format(code: Int, value: Long): String = when (code) {
            SonyPropertyCode.F_NUMBER -> {
                val f = value.toDouble() / 100.0
                if (f <= 0.0) "F--"
                else if (f == floor(f)) "F${f.toInt()}"
                else String.format("F%.1f", f)
            }
            SonyPropertyCode.SHUTTER_SPEED -> {
                val raw = value.toInt()
                if (raw == 0) "BULB"
                else {
                    val num = (raw ushr 16) and 0xFFFF
                    val den = raw and 0xFFFF
                    when {
                        den == 0 -> "--"
                        num == 1 && den > 1 -> "1/$den"
                        den == 1 -> "$num\""
                        else -> {
                            val sec = num.toDouble() / den.toDouble()
                            if (sec >= 1.0) String.format("%.1f\"", sec)
                            else "1/${(den.toDouble() / maxOf(num, 1)).roundToInt()}"
                        }
                    }
                }
            }
            SonyPropertyCode.ISO -> {
                val raw = value.toInt()
                val isoVal = raw and 0x00FF_FFFF
                if (isoVal == 0x00FF_FFFF || raw == -1) "AUTO" else "ISO $isoVal"
            }
            SonyPropertyCode.EXPOSURE_BIAS -> {
                val ev = value.toShort().toDouble() / 1000.0
                if (abs(ev) < 0.01) "0.0 EV" else String.format("%+.1f EV", ev)
            }
            SonyPropertyCode.WHITE_BALANCE -> when (value.toInt() and 0xFFFF) {
                0x0002 -> "AWB"
                0x0004 -> "日光"
                0x8011 -> "阴影"
                0x8010 -> "阴天"
                0x0006 -> "白炽灯"
                0x0007 -> "闪光灯"
                0x8012 -> "色温"
                else -> "0x${(value.toInt() and 0xFFFF).toString(16).uppercase()}"
            }
            SonyPropertyCode.FOCUS_MODE -> when (value.toInt() and 0xFFFF) {
                0x0001 -> "MF"
                0x0002 -> "AF-S"
                0x8004 -> "AF-C"
                0x8005 -> "DMF"
                0x8006 -> "AF-A"
                else -> "0x${(value.toInt() and 0xFFFF).toString(16).uppercase()}"
            }
            SonyPropertyCode.FOCUS_AREA -> when (value.toInt() and 0xFFFF) {
                0x0001 -> "广域"
                0x0002 -> "区"
                0x0003 -> "中间固定"
                0x0101 -> "点:S"
                0x0102 -> "点:M"
                0x0103 -> "点:L"
                0x0104 -> "扩展点"
                0x0105 -> "点:XS"
                0x0106 -> "点:XL"
                0x0201 -> "跟踪:广域"
                0x0202 -> "跟踪:区"
                0x0203 -> "跟踪:中间"
                0x0204 -> "跟踪:点S"
                0x0205 -> "跟踪:点M"
                0x0206 -> "跟踪:点L"
                0x0207 -> "跟踪:扩展"
                0x0208 -> "跟踪:XS"
                0x0209 -> "跟踪:XL"
                else -> "区域 0x${(value.toInt() and 0xFFFF).toString(16).uppercase()}"
            }
            SonyPropertyCode.DRIVE_MODE -> when (value.toInt()) {
                0x0000_0001 -> "单拍"
                0x0001_0001 -> "连拍 Hi+"
                0x0001_0002 -> "连拍 Hi"
                0x0001_0003 -> "连拍 Mid"
                0x0001_0004 -> "连拍 Lo"
                0x0004_0002 -> "自拍 2s"
                0x0004_0005 -> "自拍 5s"
                0x0004_000A -> "自拍 10s"
                else -> "驱动 0x${value.toInt().toString(16).uppercase()}"
            }
            SonyPropertyCode.CREATIVE_LOOK -> when (value.toInt() and 0xFFFF) {
                0x0001 -> "ST 标准"
                0x0002 -> "PT 人像"
                0x0003 -> "NT 中性"
                0x0004 -> "VV 鲜明"
                0x0005 -> "VV2 鲜明2"
                0x0006 -> "FL 胶片"
                0x0007 -> "IN 氛围"
                0x0008 -> "SH 柔和"
                0x0009 -> "BW 黑白"
                0x000A -> "SE 怀旧"
                0x000B -> "FL2"
                0x000C -> "FL3"
                in 0x0101..0x0106 -> "自定义 ${(value.toInt() and 0xFFFF) - 0x0100}"
                else -> "Look 0x${(value.toInt() and 0xFFFF).toString(16).uppercase()}"
            }
            SonyPropertyCode.LEGACY_CREATIVE_STYLE -> when (value.toInt() and 0xFFFF) {
                0x0001 -> "标准"
                0x0002 -> "生动"
                0x0003 -> "中性"
                0x0004 -> "清澈"
                0x0005 -> "深色"
                0x0006 -> "轻淡"
                0x0007 -> "肖像"
                0x0008 -> "风景"
                0x0009 -> "黄昏"
                0x000A -> "夜景"
                0x000B -> "秋叶"
                0x000C -> "黑白"
                0x000D -> "棕褐色"
                else -> "风格 0x${(value.toInt() and 0xFFFF).toString(16).uppercase()}"
            }
            SonyPropertyCode.PICTURE_PROFILE -> {
                val raw = value.toInt() and 0xFFFF
                when {
                    raw == 0 -> "关闭"
                    raw in 1..16 -> "PP$raw"
                    else -> "PP 0x${raw.toString(16).uppercase()}"
                }
            }
            else -> value.toString()
        }

        /** Encodes an integer property value into little-endian bytes matching its PTP [dataType]. */
        fun encodeValue(dataType: Int, value: Long): ByteArray = when (dataType) {
            0x0001, 0x0002 -> byteArrayOf(value.toByte())
            0x0003, 0x0004 -> ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN).putShort(value.toShort()).array()
            0x0005, 0x0006 -> ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(value.toInt()).array()
            0x0007, 0x0008 -> ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(value).array()
            else -> ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(value.toInt()).array()
        }

        /**
         * Parses Sony 0x9209 extended property list payload (verified on A7M5 `0x12C` & α6400 `0xC8`).
         * - Protocol `0x12C` (BIONZ XR / A7M5): `formFlag == 0x02` has TWO consecutive UInt16-prefixed arrays
         *   (`settableValues[]` + `readableValues[]`).
         * - Protocol `0xC8` (BIONZ X / α6400): `formFlag == 0x02` has ONLY ONE UInt16-prefixed array (`values[]`).
         * Automatically falls back to the alternate layout if the primary parse aborts early.
         */
        fun parseAllFrom9209(data: ByteArray, dualEnumArrays: Boolean = true): Map<Int, SonyDeviceProperty> {
            val primary = parseAllFrom9209WithLayout(data, dualEnumArrays)
            if (primary.size >= 8) return primary
            val fallback = parseAllFrom9209WithLayout(data, !dualEnumArrays)
            return if (fallback.size > primary.size) fallback else primary
        }

        private fun parseAllFrom9209WithLayout(data: ByteArray, dualEnumArrays: Boolean): Map<Int, SonyDeviceProperty> {
            if (data.size < 8) return emptyMap()
            val buf = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
            val rawCount = buf.long
            if (rawCount <= 0L) return emptyMap()
            val count = rawCount.coerceIn(0L, 2048L).toInt()
            val result = LinkedHashMap<Int, SonyDeviceProperty>(count)

            for (i in 0 until count) {
                if (buf.remaining() < 7) break
                val code = buf.short.toInt() and 0xFFFF
                val dataType = buf.short.toInt() and 0xFFFF
                val getSet = buf.get().toInt() and 0xFF
                val enabled = buf.get().toInt() and 0xFF

                val factoryDefault = readTypedValue(buf, dataType) ?: break
                val current = readTypedValue(buf, dataType) ?: break
                if (buf.remaining() < 1) break
                val formFlag = buf.get().toInt() and 0xFF

                val settable = ArrayList<Long>()
                when (formFlag) {
                    0x01 -> {
                        // Range: min, max, step
                        val min = readTypedValue(buf, dataType) ?: break
                        val max = readTypedValue(buf, dataType) ?: break
                        val step = readTypedValue(buf, dataType) ?: break
                        if (step > 0 && max >= min && (max - min) / step <= 256) {
                            var v = min
                            while (v <= max) {
                                settable.add(v)
                                v += step
                            }
                        }
                    }
                    0x02 -> {
                        if (buf.remaining() < 2) break
                        val setCount = buf.short.toInt() and 0xFFFF
                        var ok = true
                        for (j in 0 until setCount) {
                            val v = readTypedValue(buf, dataType)
                            if (v == null) { ok = false; break }
                            settable.add(v)
                        }
                        if (!ok) break
                        if (dualEnumArrays && buf.remaining() >= 2) {
                            val readCount = buf.short.toInt() and 0xFFFF
                            for (j in 0 until readCount) {
                                if (readTypedValue(buf, dataType) == null) { ok = false; break }
                            }
                            if (!ok) break
                        }
                    }
                }
                @Suppress("UNUSED_VARIABLE")
                val _unused = factoryDefault

                result[code] = SonyDeviceProperty(
                    code = code,
                    dataType = dataType,
                    writable = (getSet and 0x01) != 0,
                    enabled = enabled,
                    currentInt = current,
                    settableValues = settable,
                    formFlag = formFlag
                )
            }
            return result
        }

        private fun scalarByteSize(baseType: Int): Int = when (baseType) {
            0x0001, 0x0002 -> 1
            0x0003, 0x0004 -> 2
            0x0005, 0x0006 -> 4
            0x0007, 0x0008 -> 8
            0x0009, 0x000A -> 16
            else -> 0
        }

        private fun readTypedValue(buf: ByteBuffer, dataType: Int): Long? {
            // PTP Array types (0x4000 flag): [count: UInt32][elements...]
            if ((dataType and 0x4000) != 0) {
                if (buf.remaining() < 4) return null
                val elemCount = buf.int.toLong() and 0xFFFF_FFFFL
                if (elemCount > 4096L) return null
                val elemSize = scalarByteSize(dataType and 0x3FFF)
                if (elemSize <= 0) return null
                val totalBytes = (elemCount * elemSize).toInt()
                if (buf.remaining() < totalBytes) return null
                buf.position(buf.position() + totalBytes)
                return 0L
            }
            return when (dataType) {
                0x0001 -> if (buf.remaining() >= 1) buf.get().toLong() else null
                0x0002 -> if (buf.remaining() >= 1) (buf.get().toInt() and 0xFF).toLong() else null
                0x0003 -> if (buf.remaining() >= 2) buf.short.toLong() else null
                0x0004 -> if (buf.remaining() >= 2) (buf.short.toInt() and 0xFFFF).toLong() else null
                0x0005 -> if (buf.remaining() >= 4) buf.int.toLong() else null
                0x0006 -> if (buf.remaining() >= 4) (buf.int.toLong() and 0xFFFF_FFFFL) else null
                0x0007 -> if (buf.remaining() >= 8) buf.long else null
                0x0008 -> if (buf.remaining() >= 8) buf.long else null
                0x0009, 0x000A -> {
                    if (buf.remaining() < 16) return null
                    buf.position(buf.position() + 16)
                    0L
                }
                0xFFFF -> {
                    // PTP UTF-16LE string: [charCount: UInt8][UTF-16LE chars]
                    if (buf.remaining() < 1) return null
                    val chars = buf.get().toInt() and 0xFF
                    val bytes = chars * 2
                    if (buf.remaining() < bytes) return null
                    buf.position(buf.position() + bytes)
                    0L
                }
                else -> null
            }
        }
    }
}
